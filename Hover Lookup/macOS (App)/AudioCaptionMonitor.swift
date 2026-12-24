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
    private let bufferDurationSeconds = 10
    private lazy var ringBuffer = AudioRingBuffer(capacity: Int(sampleRate) * bufferDurationSeconds)
    private lazy var streamOutput = AudioStreamOutput(buffer: ringBuffer)
    private let audioQueue = DispatchQueue(label: "com.local.JitendexHoverLookup.audio", qos: .utility)

    private var stream: SCStream?
    private var liveTimer: Timer?
    private var recognitionTask: SFSpeechRecognitionTask?
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ja-JP"))
    private var isTranscribing = false
    private(set) var lastTranscript: String = ""

    var isEnabled: Bool = true {
        didSet {
            if isEnabled {
                start()
            } else {
                stop()
            }
        }
    }

    var onTranscriptUpdate: ((String) -> Void)?
    var onLiveCaption: ((String) -> Void)?

    func start() {
        guard isEnabled, stream == nil else { return }
        guard CGPreflightScreenCaptureAccess() else {
            onTranscriptUpdate?("Captions: Needs Screen Recording")
            return
        }

        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                guard let display = content.displays.first else {
                    self.onTranscriptUpdate?("Captions: No display found")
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
                self.startLiveTimer()
                self.onTranscriptUpdate?("Captions: Buffering last 10s…")
            } catch {
                self.onTranscriptUpdate?("Captions: Audio capture failed")
            }
        }
    }

    private func startLiveTimer() {
        liveTimer?.invalidate()
        liveTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self = self, self.isEnabled else { return }
            self.transcribeLast15Seconds(silent: true)
        }
        liveTimer?.tolerance = 0.2
    }

    func stop() {
        liveTimer?.invalidate()
        liveTimer = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        isTranscribing = false
        lastTranscript = ""
        let currentStream = stream
        stream = nil
        ringBuffer.clear()
        if let s = currentStream {
            Task {
                try? await s.stopCapture()
            }
        }
        onTranscriptUpdate?("Captions: Off")
        onLiveCaption?("")
    }

    func transcribeLast15Seconds(silent: Bool = false) {
        guard isEnabled else {
            if !silent { onTranscriptUpdate?("Captions: Off") }
            return
        }
        guard !isTranscribing else { return }

        let authStatus = SFSpeechRecognizer.authorizationStatus()
        if authStatus == .notDetermined {
            if silent { return }
            onTranscriptUpdate?("Captions: Requesting Speech access…")
            SFSpeechRecognizer.requestAuthorization { [weak self] status in
                DispatchQueue.main.async {
                    if status == .authorized {
                        self?.transcribeLast15Seconds(silent: false)
                    } else {
                        self?.onTranscriptUpdate?("Captions: Speech permission denied")
                    }
                }
            }
            return
        }
        guard authStatus == .authorized else {
            if !silent { onTranscriptUpdate?("Captions: Speech permission required") }
            return
        }
        guard let recognizer = recognizer, recognizer.isAvailable else {
            if !silent { onTranscriptUpdate?("Captions: Speech recognizer unavailable") }
            return
        }

        let samples = ringBuffer.snapshot()
        guard samples.count >= Int(sampleRate * 0.3) else {
            if !silent { onTranscriptUpdate?("Captions: No audio buffered yet") }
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
            onTranscriptUpdate?("Captions: Buffer error")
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
        if !silent {
            onTranscriptUpdate?("Captions: Transcribing last 10s…")
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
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
                        self.onTranscriptUpdate?("Captions: \(text)")
                        self.onLiveCaption?(text)
                    }
                    if result.isFinal {
                        self.isTranscribing = false
                    }
                } else if error != nil {
                    self.isTranscribing = false
                    if self.lastTranscript.isEmpty {
                        self.onTranscriptUpdate?("Captions: No speech detected")
                    }
                }
            }
        }
    }
}
