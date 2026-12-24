import Cocoa
import Carbon.HIToolbox
import CoreGraphics
import SafariServices
import ScreenCaptureKit

private var hotKeyDelegateRef: AppDelegate?

private func hotKeyHandler(
    _ nextHandler: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    DispatchQueue.main.async {
        hotKeyDelegateRef?.toggleEnabledFromHotkey()
    }
    return noErr
}

final class CaptionHoverView: NSView {
    private let textView = NSTextView()
    private let padX: CGFloat = 14
    private let padY: CGFloat = 8
    private let menuWidth: CGFloat = 420

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: menuWidth, height: 32))

        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        addSubview(textView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func segmentWords(in text: String) -> [LookupMatch] {
        let chars = Array(text)
        var results: [LookupMatch] = []
        var seen = Set<String>()
        var i = 0
        while i < chars.count {
            let ch = String(chars[i])
            if !JapaneseText.containsJapanese(ch) {
                i += 1
                continue
            }
            if let match = JitendexStore.shared.lookupLongestMatch(in: text, cursor: i) {
                let end = max(i + 1, match.startOffset + match.matchLength)
                let key = "\(match.expression)|\(match.reading)"
                if !seen.contains(key) {
                    seen.insert(key)
                    results.append(match)
                }
                i = end
            } else {
                i += 1
            }
        }
        return results
    }

    func update(text: String, accentColor: NSColor) {
        let attr = NSMutableAttributedString()
        let wordFont = NSFont.systemFont(ofSize: 13.5, weight: .semibold)
        let readingFont = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        let defFont = NSFont.systemFont(ofSize: 12.5, weight: .regular)

        let words = segmentWords(in: text)
        if !words.isEmpty {
            let rowPara = NSMutableParagraphStyle()
            rowPara.lineSpacing = 2
            rowPara.lineBreakMode = .byTruncatingTail

            for (idx, match) in words.enumerated() {
                if idx > 0 {
                    attr.append(NSAttributedString(string: "\n", attributes: [.font: defFont]))
                }
                let displayWord = match.surface
                attr.append(NSAttributedString(string: displayWord, attributes: [
                    .font: wordFont,
                    .foregroundColor: NSColor.labelColor,
                    .paragraphStyle: rowPara
                ]))
                if !match.reading.isEmpty && match.reading != displayWord {
                    attr.append(NSAttributedString(string: "  \(match.reading)", attributes: [
                        .font: readingFont,
                        .foregroundColor: accentColor,
                        .paragraphStyle: rowPara
                    ]))
                }
                if let firstSense = match.senses.first {
                    let defText = firstSense.prefix(2).joined(separator: "; ")
                    if !defText.isEmpty {
                        attr.append(NSAttributedString(string: " — \(defText)", attributes: [
                            .font: defFont,
                            .foregroundColor: NSColor.secondaryLabelColor,
                            .paragraphStyle: rowPara
                        ]))
                    }
                }
            }
        }

        textView.textStorage?.setAttributedString(attr)
        let innerWidth = menuWidth - padX * 2
        textView.frame = NSRect(x: padX, y: padY, width: innerWidth, height: 1200)
        if let container = textView.textContainer, let layout = textView.layoutManager {
            layout.ensureLayout(for: container)
            let used = layout.usedRect(for: container)
            let h = ceil(max(24, used.height))
            textView.frame = NSRect(x: padX, y: padY, width: innerWidth, height: h)
            setFrameSize(NSSize(width: menuWidth, height: h + padY * 2))
        }
    }
}

@main
class AppDelegate: NSObject, NSApplicationDelegate {
    private static var sharedDelegate: AppDelegate?

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        sharedDelegate = delegate
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        app.run()
    }

    private var statusItem: NSStatusItem!
    private let popup = PopupController()
    private lazy var monitor = ScreenOcrHoverMonitor(popup: popup)
    private let audioCaptions = AudioCaptionMonitor()

    private var enabledItem: NSMenuItem!
    private var audioCaptionsItem: NSMenuItem!
    private var captionTextItem: NSMenuItem!
    private var captionHoverSeparator: NSMenuItem!
    private var captionHoverItem: NSMenuItem!
    private lazy var captionHoverView = CaptionHoverView()
    private var pauseInSafariItem: NSMenuItem!
    private var langCorrectionItem: NSMenuItem!
    private var liquidGlassItem: NSMenuItem!
    private var ocrStatusItem: NSMenuItem!
    private var permStatusItem: NSMenuItem!
    private var colorItems: [NSMenuItem] = []
    private var hotKeyRef: EventHotKeyRef?

    func applicationDidFinishLaunching(_ notification: Notification) {
        hotKeyDelegateRef = self
        NSApp.setActivationPolicy(.accessory)
        setupStatusBar()
        registerToggleHotKey()
        monitor.onStatusChange = { [weak self] text in
            self?.ocrStatusItem.title = text
        }
        audioCaptions.onTranscriptUpdate = { [weak self] text in
            self?.captionTextItem.title = text
        }
        audioCaptions.onLiveCaption = { [weak self] text in
            guard let self = self, let button = self.statusItem?.button else { return }
            if text.isEmpty {
                button.title = ""
                self.updateStatusIconColor()
                self.captionHoverSeparator.isHidden = true
                self.captionHoverItem.isHidden = true
            } else {
                button.title = String(text.suffix(20))
                button.image = nil
                self.captionHoverView.update(text: text, accentColor: AppTheme.color(for: self.popup.accentHex))
                self.captionHoverSeparator.isHidden = false
                self.captionHoverItem.isHidden = false
            }
        }
        if !CGPreflightScreenCaptureAccess() {
            requestScreenRecordingPermission()
        }
        monitor.start()
        audioCaptions.start()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
        }
        monitor.stop()
        audioCaptions.stop()
    }

    private func registerToggleHotKey() {
        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        InstallEventHandler(GetApplicationEventTarget(), hotKeyHandler, 1, &eventSpec, nil, nil)

        // Option + Space (global hotkey, no Input Monitoring permission needed).
        let hotKeyID = EventHotKeyID(signature: OSType(0x4A445848), id: 1) // 'JDXH'
        RegisterEventHotKey(
            UInt32(kVK_Space),
            UInt32(optionKey),
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
    }

    private func updateStatusIconColor() {
        guard let button = statusItem?.button else { return }
        if !button.title.isEmpty {
            button.image = nil
            button.contentTintColor = nil
            return
        }
        if let baseImg = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Jitendex Hover Lookup") {
            if monitor.isEnabled {
                let config = NSImage.SymbolConfiguration(paletteColors: [AppTheme.color(for: popup.accentHex)])
                let colored = baseImg.withSymbolConfiguration(config) ?? baseImg
                colored.isTemplate = false
                button.image = colored
            } else {
                baseImg.isTemplate = true
                button.image = baseImg
            }
        }
        button.contentTintColor = nil
    }

    func toggleEnabledFromHotkey() {
        toggleEnabled()
    }

    private func requestScreenRecordingPermission() {
        CGRequestScreenCaptureAccess()
        Task {
            _ = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        }
    }

    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.imagePosition = .imageLeft
            button.title = ""
            if let img = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Jitendex Hover Lookup") {
                img.isTemplate = true
                button.image = img
            } else {
                button.title = "辞"
            }
        }

        let menu = NSMenu()
        menu.delegate = self

        enabledItem = NSMenuItem(title: "OCR Enabled (⌥Space)", action: #selector(toggleEnabled), keyEquivalent: "e")
        enabledItem.state = .on
        menu.addItem(enabledItem)

        menu.addItem(NSMenuItem(title: "Rescan Screen Now", action: #selector(rescanNow), keyEquivalent: "r"))

        pauseInSafariItem = NSMenuItem(title: "Pause OCR in Safari", action: #selector(togglePauseInSafari), keyEquivalent: "")
        pauseInSafariItem.state = monitor.pauseInSafari ? .on : .off
        menu.addItem(pauseInSafariItem)

        langCorrectionItem = NSMenuItem(title: "OCR Language Correction", action: #selector(toggleLanguageCorrection), keyEquivalent: "")
        langCorrectionItem.state = monitor.useLanguageCorrection ? .on : .off
        menu.addItem(langCorrectionItem)

        liquidGlassItem = NSMenuItem(title: "Liquid Glass (off = Frosted)", action: #selector(toggleLiquidGlass), keyEquivalent: "")
        liquidGlassItem.state = popup.liquidGlass ? .on : .off
        menu.addItem(liquidGlassItem)

        let colorMenu = NSMenu()
        for preset in AppTheme.presets {
            let item = NSMenuItem(title: "\(preset.name) (\(preset.hex))", action: #selector(selectColor(_:)), keyEquivalent: "")
            item.representedObject = preset.hex
            item.state = preset.hex == popup.accentHex ? .on : .off
            colorMenu.addItem(item)
            colorItems.append(item)
        }
        let colorRoot = NSMenuItem(title: "Accent Color", action: nil, keyEquivalent: "")
        colorRoot.submenu = colorMenu
        menu.addItem(colorRoot)

        menu.addItem(.separator())

        menu.addItem(NSMenuItem(title: "Open Safari Extension Settings…", action: #selector(openSafariExtensionSettings), keyEquivalent: ""))

        ocrStatusItem = NSMenuItem(title: "OCR: Starting…", action: nil, keyEquivalent: "")
        ocrStatusItem.isEnabled = false
        menu.addItem(ocrStatusItem)

        menu.addItem(.separator())

        audioCaptionsItem = NSMenuItem(title: "Capture Last 10s Audio", action: #selector(toggleAudioCaptions), keyEquivalent: "")
        audioCaptionsItem.state = audioCaptions.isEnabled ? .on : .off
        menu.addItem(audioCaptionsItem)

        captionTextItem = NSMenuItem(title: "Captions: Buffering last 10s…", action: #selector(copyLastCaption), keyEquivalent: "")
        menu.addItem(captionTextItem)

        permStatusItem = NSMenuItem(title: "Screen Recording: Checking…", action: #selector(openScreenRecordingSettings), keyEquivalent: "")
        menu.addItem(permStatusItem)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Jitendex Hover Lookup", action: #selector(quitApp), keyEquivalent: "q"))

        captionHoverSeparator = .separator()
        captionHoverSeparator.isHidden = true
        menu.addItem(captionHoverSeparator)

        captionHoverItem = NSMenuItem()
        captionHoverItem.view = captionHoverView
        captionHoverItem.isHidden = true
        menu.addItem(captionHoverItem)

        statusItem.menu = menu
        updateStatusIconColor()
    }

    @objc private func toggleEnabled() {
        monitor.isEnabled.toggle()
        enabledItem.state = monitor.isEnabled ? .on : .off
        updateStatusIconColor()
    }

    @objc private func rescanNow() {
        monitor.rescanNow()
    }

    @objc private func togglePauseInSafari() {
        monitor.pauseInSafari.toggle()
        pauseInSafariItem.state = monitor.pauseInSafari ? .on : .off
    }

    @objc private func toggleLanguageCorrection() {
        monitor.useLanguageCorrection.toggle()
        langCorrectionItem.state = monitor.useLanguageCorrection ? .on : .off
    }

    @objc private func toggleLiquidGlass() {
        popup.liquidGlass.toggle()
        liquidGlassItem.state = popup.liquidGlass ? .on : .off
    }

    @objc private func selectColor(_ sender: NSMenuItem) {
        guard let hex = sender.representedObject as? String else { return }
        popup.accentHex = hex
        for item in colorItems {
            item.state = (item.representedObject as? String) == hex ? .on : .off
        }
        updateStatusIconColor()
    }

    @objc private func toggleAudioCaptions() {
        audioCaptions.isEnabled.toggle()
        audioCaptionsItem.state = audioCaptions.isEnabled ? .on : .off
    }

    @objc private func copyLastCaption() {
        let text = audioCaptions.lastTranscript
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func openSafariExtensionSettings() {
        SFSafariApplication.showPreferencesForExtension(withIdentifier: extensionBundleIdentifier) { _ in }
    }

    @objc private func openScreenRecordingSettings() {
        if !CGPreflightScreenCaptureAccess() {
            requestScreenRecordingPermission()
            let alert = NSAlert()
            alert.messageText = "Screen Recording Permission Needed"
            alert.informativeText = "Enable \"Jitendex Hover Lookup\" in System Settings → Privacy & Security → Screen Recording, then quit and reopen the app.\n\nApp path:\n\(Bundle.main.bundlePath)"
            alert.addButton(withTitle: "Open System Settings")
            alert.addButton(withTitle: "Reveal App in Finder")
            alert.addButton(withTitle: "Cancel")
            let resp = alert.runModal()
            if resp == .alertFirstButtonReturn {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                    NSWorkspace.shared.open(url)
                }
            } else if resp == .alertSecondButtonReturn {
                NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
            }
            return
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

extension AppDelegate: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        let granted = CGPreflightScreenCaptureAccess()
        permStatusItem.title = granted
            ? "Screen Recording: Granted ✓"
            : "Screen Recording: Required (Click to Open)"
        if audioCaptions.isEnabled {
            audioCaptions.transcribeLast15Seconds()
        }
        let current = audioCaptions.lastTranscript
        if current.isEmpty {
            captionHoverSeparator.isHidden = true
            captionHoverItem.isHidden = true
        } else {
            captionHoverView.update(text: current, accentColor: AppTheme.color(for: popup.accentHex))
            captionHoverSeparator.isHidden = false
            captionHoverItem.isHidden = false
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        popup.hide()
    }
}
