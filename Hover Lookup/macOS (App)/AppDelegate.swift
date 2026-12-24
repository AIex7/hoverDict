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
    private let captionServer = CaptionHTTPServer(port: 8767)

    private var enabledItem: NSMenuItem!
    private var pauseInSafariItem: NSMenuItem!
    private var langCorrectionItem: NSMenuItem!
    private var liquidGlassItem: NSMenuItem!
    private var ocrStatusItem: NSMenuItem!
    private var permStatusItem: NSMenuItem!
    private var colorItems: [NSMenuItem] = []
    private var hotKeyRef: EventHotKeyRef?
    private var appSwitchCaptionObserver: NSObjectProtocol?

    private func isSafariFrontmost() -> Bool {
        guard let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else {
            return false
        }
        return bundleID == "com.apple.Safari" || bundleID == "com.apple.SafariTechnologyPreview"
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        hotKeyDelegateRef = self
        NSApp.setActivationPolicy(.accessory)
        setupStatusBar()
        registerToggleHotKey()
        monitor.onStatusChange = { [weak self] text in
            self?.ocrStatusItem.title = text
        }
        if !CGPreflightScreenCaptureAccess() {
            requestScreenRecordingPermission()
        }
        monitor.start()

        // Start local caption HTTP server for the Safari extension droplet (audio capture starts on demand).
        captionServer.isAllowedToCapture = { [weak self] in
            self?.isSafariFrontmost() ?? false
        }
        captionServer.onStartRequested = { [weak self] in
            guard let self = self, self.isSafariFrontmost() else { return }
            self.audioCaptions.start()
        }
        captionServer.onStopRequested = { [weak self] in
            self?.audioCaptions.stop()
        }
        captionServer.stateProvider = { [weak self] in
            guard let self = self else { return ("", "Unavailable", false) }
            return (self.audioCaptions.lastTranscript, self.audioCaptions.statusText, self.audioCaptions.isActive)
        }
        captionServer.start()

        appSwitchCaptionObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            if !self.isSafariFrontmost() && self.audioCaptions.isActive {
                self.audioCaptions.stop()
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
        }
        if let obs = appSwitchCaptionObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            appSwitchCaptionObserver = nil
        }
        captionServer.stop()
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
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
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

        permStatusItem = NSMenuItem(title: "Screen Recording: Checking…", action: #selector(openScreenRecordingSettings), keyEquivalent: "")
        menu.addItem(permStatusItem)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Jitendex Hover Lookup", action: #selector(quitApp), keyEquivalent: "q"))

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
    }
}
