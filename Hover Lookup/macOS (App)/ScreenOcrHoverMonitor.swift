import AppKit
import CoreGraphics
import ScreenCaptureKit
import Vision

struct OcrLine {
    let text: String
    let lineRect: NSRect      // AppKit screen coordinates
    let charRects: [NSRect]   // One rect per Character in `text` (AppKit screen coordinates)
    let isVertical: Bool
}

final class ScreenOcrHoverMonitor {
    private let store: JitendexStore
    private let popup: PopupController

    private var cachedLines: [OcrLine] = []
    private let cacheLock = NSLock()
    private var isScanning = false
    private var pendingRescan = false
    private let scanInterval: TimeInterval = 2.0

    private var hoverTimer: Timer?
    private var autoScanTimer: Timer?
    private var rescanWorkItem: DispatchWorkItem?
    private var hideWorkItem: DispatchWorkItem?
    private var scrollMonitor: Any?
    private var appSwitchObserver: NSObjectProtocol?

    private var lastMouse: NSPoint = .zero
    private var lastWordScreenRect: NSRect?
    private var lastMatchKey: String = ""

    var onStatusChange: ((String) -> Void)?

    var useLanguageCorrection: Bool = true {
        didSet {
            if isEnabled {
                rescanNow()
            }
        }
    }

    var pauseInSafari: Bool = true {
        didSet {
            if pauseInSafari && isSafariFrontmost() {
                clearCacheAndHide()
                onStatusChange?("OCR: Paused (Safari active)")
            } else if isEnabled {
                scheduleRescan(delay: 0.1)
            }
        }
    }

    var isEnabled: Bool = true {
        didSet {
            restartAutoScanTimer()
            if isEnabled {
                scheduleRescan(delay: 0.1)
            } else {
                clearCacheAndHide()
            }
        }
    }

    init(store: JitendexStore = .shared, popup: PopupController) {
        self.store = store
        self.popup = popup
    }

    private func isSafariFrontmost() -> Bool {
        guard let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else {
            return false
        }
        return bundleID == "com.apple.Safari" || bundleID == "com.apple.SafariTechnologyPreview"
    }

    func start() {
        stop()

        // Fast in-memory hover hit-test (~33 Hz). Zero OCR while reading.
        hoverTimer = Timer.scheduledTimer(withTimeInterval: 0.03, repeats: true) { [weak self] _ in
            self?.tickHover()
        }
        hoverTimer?.tolerance = 0.01

        // Hide stale popup immediately when scrolling.
        scrollMonitor = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] _ in
            guard let self = self, self.isEnabled else { return }
            self.popup.hide()
            self.lastWordScreenRect = nil
            self.lastMatchKey = ""
        }

        // Hide stale popup and rescan when switching active app.
        appSwitchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self, self.isEnabled else { return }
            self.popup.hide()
            self.lastWordScreenRect = nil
            self.lastMatchKey = ""
            self.scheduleRescan(delay: 0.2)
        }

        restartAutoScanTimer()
        scheduleRescan(delay: 0.2)
    }

    private func restartAutoScanTimer() {
        autoScanTimer?.invalidate()
        autoScanTimer = nil
        guard isEnabled else { return }
        autoScanTimer = Timer.scheduledTimer(withTimeInterval: scanInterval, repeats: true) { [weak self] _ in
            guard let self = self, self.isEnabled else { return }
            self.runScan()
        }
        autoScanTimer?.tolerance = 0.1
    }

    func stop() {
        hoverTimer?.invalidate()
        hoverTimer = nil
        autoScanTimer?.invalidate()
        autoScanTimer = nil
        rescanWorkItem?.cancel()
        rescanWorkItem = nil
        hideWorkItem?.cancel()
        hideWorkItem = nil

        if let m = scrollMonitor { NSEvent.removeMonitor(m); scrollMonitor = nil }
        if let obs = appSwitchObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            appSwitchObserver = nil
        }

        clearCacheAndHide()
    }

    func rescanNow() {
        rescanWorkItem?.cancel()
        rescanWorkItem = nil
        runScan()
    }

    private func clearCacheAndHide() {
        cacheLock.lock()
        cachedLines.removeAll()
        cacheLock.unlock()
        popup.hide()
        lastWordScreenRect = nil
        lastMatchKey = ""
    }

    private func scheduleRescan(delay: TimeInterval) {
        rescanWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.runScan()
        }
        rescanWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func runScan() {
        guard isEnabled, CGPreflightScreenCaptureAccess() else {
            onStatusChange?("OCR: Needs Screen Recording")
            return
        }

        if isScanning {
            pendingRescan = true
            return
        }

        isScanning = true
        pendingRescan = false
        onStatusChange?("OCR: Scanning…")

        guard let frontApp = NSWorkspace.shared.frontmostApplication else {
            finishScan(lines: nil)
            return
        }
        if pauseInSafari && isSafariFrontmost() {
            clearCacheAndHide()
            isScanning = false
            pendingRescan = false
            onStatusChange?("OCR: Paused (Safari active)")
            return
        }
        let frontPID = frontApp.processIdentifier
        let myPID = ProcessInfo.processInfo.processIdentifier
        guard frontPID != myPID else {
            finishScan(lines: nil)
            return
        }

        let primaryHeight = NSScreen.screens.first?.frame.height ?? 900
        let langCorrection = useLanguageCorrection

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self = self else { return }
            let scanStart = CFAbsoluteTimeGetCurrent()
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                // SCShareableContent.windows is ordered front-to-back; pick the active app's frontmost main window.
                let matchingWindows = content.windows.filter { win in
                    win.owningApplication?.processID == frontPID &&
                    win.isOnScreen &&
                    win.frame.width >= 120 &&
                    win.frame.height >= 80 &&
                    win.windowLayer == 0
                }
                guard !matchingWindows.isEmpty else {
                    await self.finishScan(lines: [])
                    return
                }

                let filter: SCContentFilter
                let qFrame: CGRect
                if matchingWindows.count == 1, let targetWindow = matchingWindows.first {
                    filter = SCContentFilter(desktopIndependentWindow: targetWindow)
                    qFrame = targetWindow.frame
                } else {
                    // Multi-window app (e.g. Safari): capture the display containing the mouse cursor, excluding our own app.
                    let mouseAppKit = await MainActor.run { NSEvent.mouseLocation }
                    let mouseQuartz = CGPoint(x: mouseAppKit.x, y: primaryHeight - mouseAppKit.y)
                    guard let display = content.displays.first(where: { $0.frame.contains(mouseQuartz) }) ?? content.displays.first else {
                        await self.finishScan(lines: [])
                        return
                    }
                    let ownApps = content.applications.filter { $0.processID == myPID }
                    filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
                    qFrame = display.frame
                }

                // Convert Quartz top-left frame to AppKit bottom-left screen coordinates.
                let appKitWindowFrame = NSRect(
                    x: qFrame.origin.x,
                    y: primaryHeight - qFrame.origin.y - qFrame.size.height,
                    width: qFrame.size.width,
                    height: qFrame.size.height
                )
                let scale = await MainActor.run {
                    let screen = NSScreen.screens.first(where: { $0.frame.intersects(appKitWindowFrame) }) ?? NSScreen.main
                    return screen?.backingScaleFactor ?? 2.0
                }

                let config = SCStreamConfiguration()
                config.width = max(1, Int(qFrame.width * scale))
                config.height = max(1, Int(qFrame.height * scale))
                config.showsCursor = false

                let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                let lines = try await Self.performDocumentOcr(
                    on: cgImage,
                    screenFrame: appKitWindowFrame,
                    useLanguageCorrection: langCorrection
                )
                let elapsedMs = Int(round((CFAbsoluteTimeGetCurrent() - scanStart) * 1000))
                await self.finishScan(lines: lines, elapsedMs: elapsedMs)
            } catch {
                await self.finishScan(lines: nil)
            }
        }
    }

    private func finishScan(lines: [OcrLine]?, elapsedMs: Int? = nil) {
        if let lines = lines {
            cacheLock.lock()
            cachedLines = lines
            cacheLock.unlock()
            if let ms = elapsedMs {
                onStatusChange?("OCR: Ready (\(lines.count) JA lines · \(ms) ms)")
            } else {
                onStatusChange?("OCR: Ready (\(lines.count) JA lines)")
            }
        }

        isScanning = false
        if pendingRescan {
            pendingRescan = false
            scheduleRescan(delay: 0.1)
        }
    }

    private nonisolated static func performDocumentOcr(
        on cgImage: CGImage,
        screenFrame: NSRect,
        useLanguageCorrection: Bool
    ) async throws -> [OcrLine] {
        var request = RecognizeDocumentsRequest()
        request.textRecognitionOptions.recognitionLanguages = [Locale.Language(identifier: "ja")]
        request.textRecognitionOptions.useLanguageCorrection = useLanguageCorrection
        request.barcodeDetectionOptions.enabled = false

        let observations = try await request.perform(on: cgImage)
        var lines: [OcrLine] = []

        func visionRectToScreen(_ norm: CGRect) -> NSRect {
            // Vision normalized coordinates are bottom-left origin (same orientation as AppKit).
            return NSRect(
                x: screenFrame.minX + norm.origin.x * screenFrame.width,
                y: screenFrame.minY + norm.origin.y * screenFrame.height,
                width: norm.size.width * screenFrame.width,
                height: norm.size.height * screenFrame.height
            )
        }

        for obs in observations {
            for line in obs.document.text.lines {
                guard let candidate = line.topCandidates(1).first else { continue }
                let text = candidate.string
                guard JapaneseText.containsJapanese(text) else { continue }

                let lineRect = visionRectToScreen(line.boundingBox.cgRect)
                let isVertical: Bool
                if let direction = line.textDirection {
                    isVertical = (direction == .topToBottom)
                } else {
                    isVertical = lineRect.height > lineRect.width * 1.5
                }

                var rawRects: [NSRect?] = []
                rawRects.reserveCapacity(text.count)
                var idx = text.startIndex
                while idx < text.endIndex {
                    let nextIdx = text.index(after: idx)
                    let charRange = idx..<nextIdx
                    if let box = candidate.boundingBox(for: charRange) {
                        let r = visionRectToScreen(box.boundingBox.cgRect)
                        rawRects.append((r.width > 0 && r.height > 0) ? r : nil)
                    } else {
                        rawRects.append(nil)
                    }
                    idx = nextIdx
                }

                // Fill any missing char rects by interpolating between the nearest valid neighbors
                // (prevents drifting right around punctuation like 、 or 。).
                let count = rawRects.count
                var i = 0
                while i < count {
                    if rawRects[i] != nil {
                        i += 1
                        continue
                    }
                    let runStart = i
                    while i < count && rawRects[i] == nil {
                        i += 1
                    }
                    let runEnd = i // exclusive
                    let runLen = CGFloat(runEnd - runStart)
                    let prevRect = runStart > 0 ? rawRects[runStart - 1] : nil
                    let nextRect = runEnd < count ? rawRects[runEnd] : nil

                    if isVertical {
                        let gapTop = prevRect?.minY ?? lineRect.maxY
                        let gapBot = nextRect?.maxY ?? lineRect.minY
                        let span = max(1, gapTop - gapBot)
                        let step = span / runLen
                        let x = prevRect?.minX ?? nextRect?.minX ?? lineRect.minX
                        let w = prevRect?.width ?? nextRect?.width ?? lineRect.width
                        for k in 0..<(runEnd - runStart) {
                            rawRects[runStart + k] = NSRect(
                                x: x,
                                y: gapTop - step * CGFloat(k + 1),
                                width: w,
                                height: step
                            )
                        }
                    } else {
                        let gapLeft = prevRect?.maxX ?? lineRect.minX
                        let gapRight = nextRect?.minX ?? lineRect.maxX
                        let span = max(1, gapRight - gapLeft)
                        let step = span / runLen
                        let y = prevRect?.minY ?? nextRect?.minY ?? lineRect.minY
                        let h = prevRect?.height ?? nextRect?.height ?? lineRect.height
                        for k in 0..<(runEnd - runStart) {
                            rawRects[runStart + k] = NSRect(
                                x: gapLeft + step * CGFloat(k),
                                y: y,
                                width: step,
                                height: h
                            )
                        }
                    }
                }

                let charRects = rawRects.compactMap { $0 }

                if charRects.count == text.count && !text.isEmpty {
                    lines.append(OcrLine(text: text, lineRect: lineRect, charRects: charRects, isVertical: isVertical))
                }
            }
        }

        return lines
    }

    private func cancelHide() {
        hideWorkItem?.cancel()
        hideWorkItem = nil
    }

    private func scheduleHide() {
        if hideWorkItem != nil { return }
        let work = DispatchWorkItem { [weak self] in
            self?.hideWorkItem = nil
            self?.popup.hide()
            self?.lastWordScreenRect = nil
            self?.lastMatchKey = ""
        }
        hideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
    }

    private func unionRect(_ rects: ArraySlice<NSRect>) -> NSRect? {
        guard let first = rects.first else { return nil }
        return rects.dropFirst().reduce(first) { $0.union($1) }
    }

    private func tickHover() {
        guard isEnabled else { return }
        if pauseInSafari && isSafariFrontmost() {
            if lastWordScreenRect != nil || !lastMatchKey.isEmpty {
                clearCacheAndHide()
            }
            return
        }

        let mouse = NSEvent.mouseLocation
        // Anti-flicker: if still inside active word rect (+4px pad), keep popups steady.
        if let rect = lastWordScreenRect, rect.insetBy(dx: -4, dy: -4).contains(mouse) {
            cancelHide()
            return
        }

        if hypot(mouse.x - lastMouse.x, mouse.y - lastMouse.y) < 1.0 {
            return
        }
        lastMouse = mouse

        cacheLock.lock()
        let lines = cachedLines
        cacheLock.unlock()

        guard !lines.isEmpty else {
            scheduleHide()
            return
        }

        // Find the cached OCR line under the mouse cursor.
        guard let line = lines.first(where: { $0.lineRect.insetBy(dx: -4, dy: -4).contains(mouse) }) else {
            scheduleHide()
            return
        }

        // Find the exact character index under the cursor (or closest).
        var hitIndex: Int?
        for (idx, r) in line.charRects.enumerated() {
            if r.insetBy(dx: -2, dy: -4).contains(mouse) {
                hitIndex = idx
                break
            }
        }
        if hitIndex == nil {
            var bestIdx = 0
            var bestDist = CGFloat.greatestFiniteMagnitude
            for (idx, r) in line.charRects.enumerated() {
                let d = hypot(mouse.x - r.midX, mouse.y - r.midY)
                if d < bestDist {
                    bestDist = d
                    bestIdx = idx
                }
            }
            if bestDist <= 18 {
                hitIndex = bestIdx
            }
        }

        guard let cursor = hitIndex else {
            scheduleHide()
            return
        }

        let chars = Array(line.text)
        guard cursor >= 0 && cursor < chars.count,
              JapaneseText.containsJapanese(String(chars[cursor])) else {
            scheduleHide()
            return
        }

        let key = "\(Int(line.lineRect.minX)):\(Int(line.lineRect.minY)):\(cursor):\(line.text)"
        if key == lastMatchKey {
            cancelHide()
            return
        }

        guard let match = store.lookupLongestMatch(in: line.text, cursor: cursor) else {
            scheduleHide()
            return
        }

        let start = max(0, min(line.charRects.count - 1, match.startOffset))
        let end = max(start + 1, min(line.charRects.count, match.startOffset + match.matchLength))
        guard let wordScreenRect = unionRect(line.charRects[start..<end]) else {
            scheduleHide()
            return
        }

        var kanjiScreenRect: NSRect?
        if let kRange = JapaneseText.kanjiSubrange(in: match.surface) {
            let ks = max(start, min(end - 1, start + kRange.lowerBound))
            let ke = max(ks + 1, min(end, start + kRange.upperBound))
            kanjiScreenRect = unionRect(line.charRects[ks..<ke])
        }

        cancelHide()
        lastMatchKey = key
        lastWordScreenRect = wordScreenRect
        popup.show(
            match: match,
            wordScreenRect: wordScreenRect,
            kanjiScreenRect: kanjiScreenRect,
            isVertical: line.isVertical
        )
    }
}
