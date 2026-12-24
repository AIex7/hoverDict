import AVFoundation
import AppKit
import CoreMedia
import ScreenCaptureKit
import Speech

private final class AudioRingBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float]
    private var writeIndex = 0
    private var filled = 0
    let capacity: Int

    init(capacity: Int) {
        self.capacity = max(1, capacity)
        self.samples = [Float](repeating: 0, count: self.capacity)
    }

    func append(_ newSamples: UnsafeBufferPointer<Float>) {
        guard !newSamples.isEmpty else { return }
        lock.lock()
        for sample in newSamples {
            samples[writeIndex] = sample
            writeIndex = (writeIndex + 1) % capacity
            if filled < capacity {
                filled += 1
            }
        }
        lock.unlock()
    }

    func snapshot() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        guard filled > 0 else { return [] }
        var out = [Float](repeating: 0, count: filled)
        let start = (writeIndex - filled + capacity) % capacity
        for i in 0..<filled {
            out[i] = samples[(start + i) % capacity]
        }
        return out
    }

    func clear() {
        lock.lock()
        writeIndex = 0
        filled = 0
        lock.unlock()
    }
}

private final class AudioStreamOutput: NSObject, SCStreamOutput, @unchecked Sendable {
    private let buffer: AudioRingBuffer

    init(buffer: AudioRingBuffer) {
        self.buffer = buffer
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sampleBuffer.isValid else { return }
        guard let formatDesc = sampleBuffer.formatDescription,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)?.pointee else {
            return
        }

        let numFrames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numFrames > 0 else { return }

        var blockBuffer: CMBlockBuffer?
        var bufferList = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: 0, mData: nil)
        )
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: &bufferList,
            bufferListSize: MemoryLayout<AudioBufferList>.size,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return }
        let audioBuf = bufferList.mBuffers
        guard let rawData = audioBuf.mData, audioBuf.mDataByteSize > 0 else { return }

        if asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0 {
            let count = Int(audioBuf.mDataByteSize) / MemoryLayout<Float>.size
            let ptr = rawData.bindMemory(to: Float.self, capacity: count)
            buffer.append(UnsafeBufferPointer(start: ptr, count: count))
        } else if asbd.mBitsPerChannel == 16 {
            let count = Int(audioBuf.mDataByteSize) / MemoryLayout<Int16>.size
            let ptr = rawData.bindMemory(to: Int16.self, capacity: count)
            var floats = [Float](repeating: 0, count: count)
            let scale: Float = 1.0 / Float(Int16.max)
            for i in 0..<count {
                floats[i] = Float(ptr[i]) * scale
            }
            floats.withUnsafeBufferPointer { buffer.append($0) }
        }
    }
}

final class AudioCaptionMonitor: NSObject {
    private let sampleRate: Double = 16_000
    private let bufferDurationSeconds = 15
    private lazy var ringBuffer = AudioRingBuffer(capacity: Int(sampleRate) * bufferDurationSeconds)
    private lazy var streamOutput = AudioStreamOutput(buffer: ringBuffer)
    private let audioQueue = DispatchQueue(label: "com.local.JitendexHoverLookup.audio", qos: .utility)

    private var stream: SCStream?
    private var liveTimer: Timer?
    private var recognitionTask: SFSpeechRecognitionTask?
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ja-JP"))
    private var isTranscribing = false
    private(set) var lastTranscript: String = ""
    private(set) var statusText: String = "Off"
    var isActive: Bool { stream != nil }

    func start() {
        guard stream == nil else { return }
        guard CGPreflightScreenCaptureAccess() else {
            statusText = "Needs Screen Recording permission"
            return
        }

        statusText = "Starting audio capture…"
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                guard let display = content.displays.first else {
                    self.statusText = "No display found"
                    return
                }
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let config = SCStreamConfiguration()
                config.capturesAudio = true
                config.excludesCurrentProcessAudio = true
                config.sampleRate = Int(self.sampleRate)
                config.channelCount = 1
                // Minimal video settings since SCStream requires a video configuration.
                config.width = 2
                config.height = 2
                config.minimumFrameInterval = CMTime(value: 1, timescale: 1)

                let newStream = SCStream(filter: filter, configuration: config, delegate: nil)
                try newStream.addStreamOutput(self.streamOutput, type: .audio, sampleHandlerQueue: self.audioQueue)
                try await newStream.startCapture()
                self.stream = newStream
                self.statusText = "Listening…"
                self.startLiveTimer()
            } catch {
                self.statusText = "Audio capture failed"
            }
        }
    }

    private func startLiveTimer() {
        liveTimer?.invalidate()
        liveTimer = Timer.scheduledTimer(withTimeInterval: 3.5, repeats: true) { [weak self] _ in
            guard let self = self, self.stream != nil else { return }
            self.transcribeLastWindow()
        }
        liveTimer?.tolerance = 0.25
    }

    func stop() {
        liveTimer?.invalidate()
        liveTimer = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        isTranscribing = false
        lastTranscript = ""
        statusText = "Off"
        let currentStream = stream
        stream = nil
        ringBuffer.clear()
        if let s = currentStream {
            Task {
                try? await s.stopCapture()
            }
        }
    }

    func transcribeLastWindow() {
        guard stream != nil, !isTranscribing else { return }

        let authStatus = SFSpeechRecognizer.authorizationStatus()
        if authStatus == .notDetermined {
            statusText = "Requesting Speech permission…"
            SFSpeechRecognizer.requestAuthorization { [weak self] status in
                DispatchQueue.main.async {
                    if status == .authorized {
                        self?.statusText = "Listening…"
                        self?.transcribeLastWindow()
                    } else {
                        self?.statusText = "Speech permission denied"
                    }
                }
            }
            return
        }
        guard authStatus == .authorized else {
            statusText = "Speech permission required"
            return
        }
        guard let recognizer = recognizer, recognizer.isAvailable else {
            statusText = "Speech recognizer unavailable"
            return
        }

        let samples = ringBuffer.snapshot()
        guard samples.count >= Int(sampleRate * 0.5) else {
            statusText = "Listening…"
            return
        }

        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ),
        let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
        let channelData = pcmBuffer.floatChannelData?[0] else {
            statusText = "Audio buffer error"
            return
        }

        pcmBuffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            if let base = src.baseAddress {
                channelData.update(from: base, count: samples.count)
            }
        }

        isTranscribing = true
        recognitionTask?.cancel()

        // Prioritize accuracy over instant partial updates.
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        request.append(pcmBuffer)
        request.endAudio()

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self = self else { return }
            DispatchQueue.main.async {
                if let result = result {
                    let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        self.lastTranscript = text
                        self.statusText = "Live"
                    }
                    if result.isFinal {
                        self.isTranscribing = false
                    }
                } else if error != nil {
                    self.isTranscribing = false
                }
            }
        }
    }
}
