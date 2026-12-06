import AppKit
import Observation
import SwiftUI
import SyncCastCore

struct LaunchOptions {
    var forceMock = false
    var snapshotDirectory: URL?
    /// `--snapshot <dir> --live`: snapshots of the live backend on this Mac.
    var liveSnapshot = false
    /// `--no-network`: no AirPlay discovery (local speakers only).
    var noNetwork = false
    var resetState = false

    init(arguments: [String]) {
        forceMock = arguments.contains("--mock")
        resetState = arguments.contains("--reset")
        liveSnapshot = arguments.contains("--live")
        noNetwork = arguments.contains("--no-network")
        if let i = arguments.firstIndex(of: "--snapshot"), i + 1 < arguments.count {
            snapshotDirectory = URL(fileURLWithPath: arguments[i + 1], isDirectory: true)
        }
    }
}

/// Window that can be laid out off-screen and drawn as key (snapshot mode only).
final class AppWindow: NSWindow {
    static var snapshotMode = false

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        Self.snapshotMode ? frameRect : super.constrainFrameRect(frameRect, to: screen)
    }
    override var isKeyWindow: Bool { Self.snapshotMode || super.isKeyWindow }
    override var isMainWindow: Bool { Self.snapshotMode || super.isMainWindow }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let options: LaunchOptions
    private(set) var model: AppModel!
    private(set) var sourceMenuBuilder: SourceMenuBuilder!
    private(set) var menuController: MainMenuController!
    private(set) var mainWindow: AppWindow!
    private(set) var effectsWindow: AppWindow?
    private(set) var advancedWindow: AppWindow?
    private(set) var settingsWindow: AppWindow?
    private var statusItem: StatusItemController?
    private var statisticsTimer: Timer?
    private var terminating = false
    private var pendingMainHeight: CGFloat?
    private var mainResizeScheduled = false
    private var mainSized = false
    private var snapshotDriver: SnapshotDriver?

    var isSnapshot: Bool { options.snapshotDirectory != nil }

    init(options: LaunchOptions) {
        self.options = options
        super.init()
    }

    // MARK: - Launch

    func applicationDidFinishLaunching(_ notification: Notification) {
        let defaults: UserDefaults
        if isSnapshot {
            let suite = "app.synccast.SyncCast.snapshot"
            UserDefaults.standard.removePersistentDomain(forName: suite)
            defaults = UserDefaults(suiteName: suite)!
            AppWindow.snapshotMode = true
        } else if options.forceMock {
            // The demo keeps its own settings: simulated speakers and sources never end up in (or
            // disturb) the real app's saved state. `--reset` clears the demo's state only.
            let suite = "app.synccast.SyncCast.mock"
            if options.resetState { UserDefaults.standard.removePersistentDomain(forName: suite) }
            defaults = UserDefaults(suiteName: suite)!
        } else {
            defaults = .standard
            if options.resetState, let id = Bundle.main.bundleIdentifier {
                defaults.removePersistentDomain(forName: id)
            }
        }

        let backend: Backend
        if isSnapshot {
            backend = options.liveSnapshot ? LiveBackend() : MockBackend(configuration: .snapshot)
        } else {
            backend = BackendFactory.make(mock: options.forceMock)
            if options.noNetwork { (backend as? LiveBackend)?.networkDiscovery = false }
        }
        let passwords: PasswordStore = (isSnapshot || backend is MockBackend) ? InMemoryPasswordStore() : KeychainPasswordStore()
        model = AppModel(backend: backend, prefs: Preferences(defaults: defaults), passwords: passwords)
        model.passwordPrompt = { [weak self] speaker in await self?.askPassword(for: speaker) }
        model.pairingCodePrompt = { [weak self] speaker, request in await self?.askPairingCode(request) }

        sourceMenuBuilder = SourceMenuBuilder(model: model)
        sourceMenuBuilder.chooseApplication = { [weak self] in self?.chooseApplication() }
        menuController = MainMenuController(app: self)
        NSApp.mainMenu = menuController.build()
        if let icon = Self.bundledIcon() { NSApp.applicationIconImage = icon }

        buildMainWindow()
        if backend is MockBackend { addDemoBadge(to: mainWindow) }

        if let dir = options.snapshotDirectory {
            let driver = SnapshotDriver(app: self, directory: dir)
            snapshotDriver = driver
            Task { options.liveSnapshot ? await driver.runLive() : await driver.run() }
            return
        }

        model.start(restore: true)
        mainWindow.makeKeyAndOrderFront(nil)
        for name in model.prefs.openWindows {
            switch name {
            case "effects": showEffects()
            case "advanced": showAdvanced()
            case "settings": showSettings()
            default: break
            }
        }
        mainWindow.makeKeyAndOrderFront(nil)
        NSApp.activate()
        observeForStatusItem()
        Log.info("app", "launched (\(model.backend.name) backend)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let w = self?.mainWindow, let model = self?.model else { return }
            Log.info("app", "main window: visible=\(w.isVisible) onScreen=\(w.occlusionState.contains(.visible)) "
                     + "frame=\(NSStringFromRect(w.frame)) speakers=\(model.speakers.count) source=\(model.source?.name ?? "none")")
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showMainWindow() }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminating else { return .terminateLater }
        terminating = true
        if !isSnapshot {
            var open: [String] = []
            if effectsWindow?.isVisible == true { open.append("effects") }
            if advancedWindow?.isVisible == true { open.append("advanced") }
            if settingsWindow?.isVisible == true { open.append("settings") }
            model.prefs.openWindows = open
        }
        Log.info("app", "quitting")
        Task {
            await model.shutdown()
            statusItem?.remove()
            Log.flush()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    // MARK: - Windows

    private func makeWindow<V: View>(title: String, autosave: String, resizable: Bool = false, sizedByContent: Bool = true,
                                     content: V) -> AppWindow {
        let hosting = NSHostingController(rootView: content)
        hosting.sizingOptions = resizable ? [.minSize] : (sizedByContent ? [.preferredContentSize] : [])
        var style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        if resizable { style.insert(.resizable) }
        let window = AppWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: style,
                               backing: .buffered, defer: false)
        window.contentViewController = hosting
        window.title = title
        window.titlebarAppearsTransparent = true
        window.backgroundColor = Theme.nsWindowBackground
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.tabbingMode = .disallowed
        if !isSnapshot { window.setFrameAutosaveName(autosave) }
        return window
    }

    private func buildMainWindow() {
        var actions = MainActions()
        actions.showSourceMenu = { [weak self] view in self?.popUpSourceMenu(from: view) }
        actions.openEffects = { [weak self] in self?.showEffects() }
        actions.openAdvanced = { [weak self] in self?.showAdvanced() }
        actions.openSettings = { [weak self] in self?.showSettings() }
        actions.openPrivacySettings = { [weak self] kind in self?.openPrivacySettings(kind) }
        actions.idealHeightChanged = { [weak self] height in self?.mainContentHeightChanged(height) }
        let window = makeWindow(title: "SyncCast", autosave: "MainWindow", sizedByContent: false,
                                content: MainView(model: model, actions: actions))
        window.setContentSize(NSSize(width: Theme.mainWidth, height: 560))
        window.collectionBehavior.insert(.fullScreenNone)
        window.isExcludedFromWindowsMenu = true          // Window ▸ SyncCast (⌘0) covers it
        window.standardWindowButton(.zoomButton)?.isEnabled = false
        if window.frameAutosaveName.isEmpty || !window.setFrameUsingName("MainWindow") {
            window.center()
        }
        mainWindow = window
        NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateMeterRunning() }
        }
    }

    private func updateMeterRunning() {
        guard let mainWindow else { return }
        model.setMeterRunning(mainWindow.occlusionState.contains(.visible) && !mainWindow.isMiniaturized)
    }

    func showMainWindow() {
        mainWindow.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func showEffects() {
        if effectsWindow == nil {
            let w = makeWindow(title: "Effects", autosave: "EffectsWindow", content: EffectsView(effects: model.effects))
            if !w.setFrameUsingName("EffectsWindow") { position(w, nextTo: mainWindow) }
            effectsWindow = w
        }
        effectsWindow?.makeKeyAndOrderFront(nil)
    }

    func showAdvanced() {
        if advancedWindow == nil {
            let view = AdvancedView(model: model) { [weak self] in self?.copyStatistics() }
            let w = makeWindow(title: "Advanced Speaker Options", autosave: "AdvancedWindow", resizable: true, content: view)
            w.setContentSize(NSSize(width: 580, height: 560))
            if !w.setFrameUsingName("AdvancedWindow") { position(w, nextTo: mainWindow) }
            advancedWindow = w
            NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: w, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateStatisticsTimer() }
            }
        }
        model.refreshStatistics()
        advancedWindow?.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async { [weak self] in self?.advancedWindow?.makeFirstResponder(nil) }
    }

    func showSettings() {
        if settingsWindow == nil {
            let w = makeWindow(title: "SyncCast Settings", autosave: "SettingsWindow", content: SettingsView(model: model))
            w.titlebarAppearsTransparent = false
            w.backgroundColor = .windowBackgroundColor
            if !w.setFrameUsingName("SettingsWindow") { w.center() }
            settingsWindow = w
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
        model.remote.setSettingsVisible(true)       // remote-control pairing only while shown
        if !isSnapshot { NSApp.activate() }          // snapshots never take focus from the user
    }

    /// Snapshots: the delay details (normally a popover from the footer) in a window of its own.
    func makeDelayDetailsWindow() -> AppWindow {
        let view = DelayDetailsView(model: model, openSettings: {}, openAdvanced: {}).background(Theme.windowBackground)
        let w = makeWindow(title: "Delay", autosave: "DelayDetailsSnapshot", content: view)
        w.styleMask.remove(.fullSizeContentView)
        w.titlebarAppearsTransparent = false
        return w
    }

    func showAbout() {
        let credits = NSAttributedString(string: "Plays any audio on many speakers at once, in sync.",
                                         attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])
        NSApp.orderFrontStandardAboutPanel(options: [.applicationName: "SyncCast", .credits: credits])
        NSApp.activate()
    }

    private func position(_ window: NSWindow, nextTo anchor: NSWindow) {
        let a = anchor.frame
        var origin = NSPoint(x: a.maxX + 16, y: a.maxY - window.frame.height)
        if let screen = anchor.screen?.visibleFrame, origin.x + window.frame.width > screen.maxX {
            origin.x = max(screen.minX, a.minX - 16 - window.frame.width)
        }
        window.setFrameOrigin(origin)
    }

    private func updateStatisticsTimer() {
        let visible = advancedWindow.map { $0.isVisible && $0.occlusionState.contains(.visible) } ?? false
        if visible, statisticsTimer == nil {
            model.refreshStatistics()
            let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.model.refreshStatistics() }
            }
            RunLoop.main.add(t, forMode: .common)
            statisticsTimer = t
        } else if !visible {
            statisticsTimer?.invalidate()
            statisticsTimer = nil
        }
    }

    private func addDemoBadge(to window: NSWindow) {
        let label = NSTextField(labelWithString: "DEMO")
        label.font = .systemFont(ofSize: 9.5, weight: .bold)
        label.textColor = .secondaryLabelColor
        label.toolTip = "Simulated speakers and audio (mock backend). Nothing is sent to real devices."
        let box = NSView()
        box.wantsLayer = true
        box.layer?.cornerRadius = 4
        box.layer?.borderWidth = 1
        box.layer?.borderColor = NSColor.tertiaryLabelColor.cgColor
        label.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(label)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 52, height: 28))
        box.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(box)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 5),
            label.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -5),
            label.topAnchor.constraint(equalTo: box.topAnchor, constant: 1),
            label.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -1),
            box.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            box.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
        ])
        let accessory = NSTitlebarAccessoryViewController()
        accessory.view = container
        accessory.layoutAttribute = .trailing
        window.addTitlebarAccessoryViewController(accessory)
    }

    func windowWillClose(_ notification: Notification) {
        if (notification.object as? NSWindow) === advancedWindow {
            statisticsTimer?.invalidate()
            statisticsTimer = nil
        }
        if (notification.object as? NSWindow) === settingsWindow {
            model.remote.setSettingsVisible(false)
        }
    }

    /// Sizes the main window to its content (top edge fixed; kept on screen). Runs after the
    /// current layout pass, never inside it.
    private func mainContentHeightChanged(_ contentHeight: CGFloat) {
        pendingMainHeight = contentHeight
        guard !mainResizeScheduled else { return }
        mainResizeScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.mainWindow, let height = self.pendingMainHeight else { return }
            self.mainResizeScheduled = false
            let titleBar = window.frame.height - window.contentLayoutRect.height
            var frame = window.frame
            let newHeight = (height + titleBar).rounded()
            guard abs(frame.height - newHeight) >= 1 || !self.mainSized else { return }
            frame.origin.y += frame.height - newHeight
            frame.size.height = newHeight
            if !self.isSnapshot, let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
                frame.size.height = min(frame.height, visible.height)
                if frame.maxY > visible.maxY { frame.origin.y = visible.maxY - frame.height }
                if frame.minY < visible.minY { frame.origin.y = visible.minY }
            }
            self.mainSized = true
            window.setFrame(frame, display: true, animate: false)
        }
    }

    func windowDidMiniaturize(_ notification: Notification) {
        updateMeterRunning()
        if (notification.object as? NSWindow) === settingsWindow { model.remote.setSettingsVisible(false) }
    }
    func windowDidDeminiaturize(_ notification: Notification) {
        updateMeterRunning()
        if (notification.object as? NSWindow) === settingsWindow { model.remote.setSettingsVisible(true) }
    }

    // MARK: - Status item

    private func observeForStatusItem() {
        observe({ [weak self] in self?.model.showStatusItem ?? false }) { [weak self] show in
            guard let self else { return }
            if show, self.statusItem == nil {
                self.statusItem = StatusItemController(app: self)
                self.statusItem?.setActive(self.model.playingCount > 0)
            } else if !show, let item = self.statusItem {
                item.remove()
                self.statusItem = nil
            }
        }
        observe({ [weak self] in (self?.model.playingCount ?? 0) > 0 }) { [weak self] active in
            self?.statusItem?.setActive(active)
        }
        // ⌘1…⌘9 live in the Speakers menu: keep it current even while it is closed.
        observe({ [weak self] in
            self?.model.visibleSpeakers.map { "\($0.id)|\($0.name)|\($0.phase)|\($0.isAvailable)" } ?? []
        }) { [weak self] _ in
            self?.menuController.populateSpeakers()
        }
    }

    /// Calls `apply` with the current value now and after every change of what `value` reads.
    private func observe<T: Equatable>(_ value: @escaping () -> T, apply: @escaping (T) -> Void) {
        apply(withObservationTracking { value() } onChange: { [weak self] in
            DispatchQueue.main.async { self?.observe(value, apply: apply) }
        })
    }

    // MARK: - Actions

    func popUpSourceMenu(from view: NSView) {
        let menu = NSMenu(title: "Source")
        sourceMenuBuilder.populate(menu, withShortcuts: false)
        let y = view.isFlipped ? view.bounds.height + 4 : -4
        menu.minimumWidth = view.bounds.width
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: y), in: view)
    }

    func chooseApplication() {
        let panel = NSOpenPanel()
        panel.title = "Choose an Application"
        panel.message = "SyncCast will capture the audio this application plays."
        panel.prompt = "Capture"
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.selectApplication(at: url)
        }
        if mainWindow.isVisible {
            panel.beginSheetModal(for: mainWindow, completionHandler: handle)
        } else {
            handle(panel.runModal())
        }
    }

    private func selectApplication(at url: URL) {
        guard let bundleID = Bundle(url: url)?.bundleIdentifier else {
            let alert = NSAlert()
            alert.messageText = "“\(url.lastPathComponent)” can't be captured"
            alert.informativeText = "SyncCast can only capture applications with a bundle identifier."
            alert.runModal()
            return
        }
        let name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        model.selectSource(SourceSelection(spec: .application(bundleID: bundleID), name: name, appPath: url.path))
    }

    func openPrivacySettings(_ kind: CapturePermissionKind) {
        let anchor = kind == .systemAudio ? "Privacy_AudioCapture" : "Privacy_Microphone"
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }

    func copyStatistics() {
        let report = model.statisticsReport()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
        Log.info("app", "statistics copied (\(report.count) chars)")
    }

    /// Password sheet for protected speakers. Returns nil when cancelled.
    func askPassword(for speaker: SpeakerModel) async -> PasswordReply? {
        let alert = makePasswordAlert(for: speaker)
        let field = (alert.accessoryView?.subviews.first as? NSSecureTextField)
        let remember = (alert.accessoryView?.subviews.last as? NSButton)
        let response: NSApplication.ModalResponse
        if mainWindow.isVisible {
            response = await withCheckedContinuation { continuation in
                alert.beginSheetModal(for: mainWindow) { continuation.resume(returning: $0) }
                alert.window.makeFirstResponder(field)
            }
        } else {
            NSApp.activate()
            response = alert.runModal()
        }
        guard response == .alertFirstButtonReturn, let password = field?.stringValue, !password.isEmpty else { return nil }
        return PasswordReply(password: password, remember: remember?.state == .on)
    }

    func makePasswordAlert(for speaker: SpeakerModel) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Enter the password for “\(speaker.name)”"
        alert.informativeText = "This speaker only accepts audio from devices that know its password."
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Cancel")
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 30, width: 240, height: 24))
        field.placeholderString = "Password"
        let remember = NSButton(checkboxWithTitle: "Remember this password", target: nil, action: nil)
        remember.state = .on
        remember.frame = NSRect(x: 0, y: 0, width: 240, height: 20)
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 56))
        accessory.addSubview(field)
        accessory.addSubview(remember)
        alert.accessoryView = accessory
        if let symbol = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 40, weight: .regular)) {
            alert.icon = symbol
        }
        alert.window.initialFirstResponder = field
        return alert
    }

    /// Prompt for the code a speaker shows on its own screen (AirPlay 2 pairing). Digits only, no
    /// "remember" option: the code is used once and never stored. Returns nil when cancelled.
    func askPairingCode(_ request: PairingCodeRequest) async -> String? {
        let alert = makePairingCodeAlert(request)
        let field = alert.accessoryView?.subviews.first as? NSTextField
        let response: NSApplication.ModalResponse
        if mainWindow.isVisible {
            response = await withCheckedContinuation { continuation in
                alert.beginSheetModal(for: mainWindow) { continuation.resume(returning: $0) }
                alert.window.makeFirstResponder(field)
            }
        } else {
            NSApp.activate()
            response = alert.runModal()
        }
        let code = (field?.stringValue ?? "").filter(\.isNumber)
        guard response == .alertFirstButtonReturn, !code.isEmpty else { return nil }
        return code
    }

    func makePairingCodeAlert(_ request: PairingCodeRequest) -> NSAlert {
        let alert = NSAlert()
        let name = request.speakerName
        alert.messageText = request.isTelevision ? "Enter the code shown on your TV for “\(name)”" : "Enter the code shown on “\(name)”"
        var info = request.isRetry ? "The first code expired; a new one is shown now. " : ""
        info += "SyncCast pairs with this speaker once; the code is on its screen now."
        if let note = request.experimentalNote { info += "\n\n" + note }
        if let hint = request.hint { info += "\n\n" + hint }
        alert.informativeText = info
        alert.addButton(withTitle: "Pair")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 140, height: 30))
        field.formatter = DigitsOnlyFormatter(maxLength: 8)
        field.placeholderString = "Code"
        field.font = .monospacedDigitSystemFont(ofSize: 18, weight: .medium)
        field.alignment = .center
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 140, height: 30))
        accessory.addSubview(field)
        alert.accessoryView = accessory
        let symbol = request.isTelevision ? "appletv.fill" : "key.fill"
        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 40, weight: .regular)) {
            alert.icon = image
        }
        alert.window.initialFirstResponder = field
        return alert
    }

    private static func bundledIcon() -> NSImage? {
        guard let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns") else { return nil }
        return NSImage(contentsOf: url)
    }
}

/// Accepts only ASCII digits, up to `maxLength` of them (pairing-code field).
final class DigitsOnlyFormatter: Formatter {
    let maxLength: Int

    init(maxLength: Int) {
        self.maxLength = maxLength
        super.init()
    }

    required init?(coder: NSCoder) {
        maxLength = 8
        super.init(coder: coder)
    }

    override func string(for obj: Any?) -> String? { obj as? String }

    override func getObjectValue(_ obj: AutoreleasingUnsafeMutablePointer<AnyObject?>?, for string: String,
                                 errorDescription error: AutoreleasingUnsafeMutablePointer<NSString?>?) -> Bool {
        obj?.pointee = string as NSString
        return true
    }

    override func isPartialStringValid(_ partialString: String, newEditingString newString: AutoreleasingUnsafeMutablePointer<NSString?>?,
                                       errorDescription error: AutoreleasingUnsafeMutablePointer<NSString?>?) -> Bool {
        Self.isValid(partialString, maxLength: maxLength)
    }

    static func isValid(_ s: String, maxLength: Int) -> Bool {
        s.count <= maxLength && s.unicodeScalars.allSatisfy { $0.value >= 0x30 && $0.value <= 0x39 }
    }
}
