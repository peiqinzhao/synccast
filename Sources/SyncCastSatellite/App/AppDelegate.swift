import AppKit
import Observation
import SwiftUI
import SyncCastCore

struct LaunchOptions {
    var snapshotDirectory: URL?
    var resetState = false

    init(arguments: [String]) {
        resetState = arguments.contains("--reset")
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

/// Window-level actions the SwiftUI views cannot perform themselves.
@MainActor
struct MainActions {
    var showOutputMenu: (NSView) -> Void = { _ in }
    var openSettings: () -> Void = {}
    var openDiagnostics: () -> Void = {}
    var openLocalNetworkSettings: () -> Void = {}
    var idealHeightChanged: (CGFloat) -> Void = { _ in }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let options: LaunchOptions
    private(set) var model: SatelliteModel!
    private(set) var mainWindow: AppWindow!
    private(set) var settingsWindow: AppWindow?
    private(set) var diagnosticsWindow: AppWindow?
    private(set) var statusItem: StatusItemController?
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

    // MARK: Launch

    func applicationDidFinishLaunching(_ notification: Notification) {
        let environment: SatelliteEnvironment
        if isSnapshot {
            let suite = "app.synccast.Satellite.snapshot"
            UserDefaults.standard.removePersistentDomain(forName: suite)
            environment = .preview(defaults: UserDefaults(suiteName: suite)!, devices: SnapshotDriver.previewDevices)
            AppWindow.snapshotMode = true
        } else {
            if options.resetState, let id = Bundle.main.bundleIdentifier {
                UserDefaults.standard.removePersistentDomain(forName: id)
            }
            environment = .live()
        }
        model = SatelliteModel(environment: environment)
        NSApp.mainMenu = MainMenu.build(app: self)
        if let icon = Self.bundledIcon() { NSApp.applicationIconImage = icon }
        buildMainWindow()

        if let dir = options.snapshotDirectory {
            let driver = SnapshotDriver(app: self, directory: dir)
            snapshotDriver = driver
            Task { await driver.run() }
            return
        }

        let atLogin = LoginItem.launchedAsLoginItem
        model.start()
        observeForStatusItem()
        if atLogin && model.settings.showInMenuBar {
            // Opened by loginwindow: stay in the menu bar.
            NSApp.setActivationPolicy(.accessory)
        } else {
            showMainWindow()
        }
        Log.info("app", "launched\(atLogin ? " at login" : "") — bundle \(Bundle.main.bundleIdentifier ?? "none"), pid \(getpid())")
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showMainWindow() }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminating else { return .terminateLater }
        terminating = true
        Log.info("app", "quitting")
        Task {
            await model.shutdown()
            statusItem?.remove()
            Log.info("app", "bye")
            Log.flush()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    // MARK: Windows

    private func makeWindow<V: View>(title: String, autosave: String, sizedByContent: Bool = true, fullSizeContent: Bool = true,
                                     content: V) -> AppWindow {
        let hosting = NSHostingController(rootView: content)
        hosting.sizingOptions = sizedByContent ? [.preferredContentSize] : []
        var style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable]
        // An opaque title bar over full-size content feeds the safe-area inset back into the
        // hosting view's preferred size (AppKit's layout-loop guard then throws), so plain
        // windows (Settings) keep their content below the title bar.
        if fullSizeContent { style.insert(.fullSizeContentView) }
        let window = AppWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: style,
                               backing: .buffered, defer: false)
        window.contentViewController = hosting
        window.title = title
        window.titlebarAppearsTransparent = fullSizeContent
        window.backgroundColor = fullSizeContent ? Theme.nsWindowBackground : .windowBackgroundColor
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.tabbingMode = .disallowed
        if !isSnapshot { window.setFrameAutosaveName(autosave) }
        return window
    }

    private func buildMainWindow() {
        var actions = MainActions()
        actions.showOutputMenu = { [weak self] view in self?.popUpOutputMenu(from: view) }
        actions.openSettings = { [weak self] in self?.showSettings() }
        actions.openDiagnostics = { [weak self] in self?.showDiagnostics() }
        actions.openLocalNetworkSettings = { AppDelegate.openLocalNetworkSettings() }
        actions.idealHeightChanged = { [weak self] height in self?.mainContentHeightChanged(height) }
        let window = makeWindow(title: "SyncCast Satellite", autosave: "MainWindow", sizedByContent: false,
                                content: MainView(model: model, actions: actions))
        window.setContentSize(NSSize(width: Theme.mainWidth, height: 480))
        window.collectionBehavior.insert(.fullScreenNone)
        window.isExcludedFromWindowsMenu = true
        window.standardWindowButton(.zoomButton)?.isEnabled = false
        if window.frameAutosaveName.isEmpty || !window.setFrameUsingName("MainWindow") {
            window.center()
        }
        mainWindow = window
    }

    /// Dock icon while a window is open (never in snapshot mode).
    private func becomeRegular() {
        if !isSnapshot { NSApp.setActivationPolicy(.regular) }
    }

    func showMainWindow() {
        becomeRegular()
        mainWindow.makeKeyAndOrderFront(nil)
        NSApp.activate()
        // onAppear does not fire again when a closed window is shown again.
        if model.settings.lastTab == MainTab.remote.rawValue { model.remote.setActive(true) }
        // No text field should grab focus (and a caret) just because the window opened.
        DispatchQueue.main.async { [weak self] in self?.mainWindow.makeFirstResponder(nil) }
    }

    func showSettings() {
        if settingsWindow == nil {
            let w = makeWindow(title: "Satellite Settings", autosave: "SettingsWindow", fullSizeContent: false,
                               content: SettingsView(model: model))
            if !w.setFrameUsingName("SettingsWindow") { w.center() }
            settingsWindow = w
        }
        model.refreshLoginItem()
        becomeRegular()
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func showDiagnostics() {
        if diagnosticsWindow == nil {
            let view = DiagnosticsView(model: model) { [weak self] in self?.copyDiagnostics() }
            let w = makeWindow(title: "Diagnostics", autosave: "DiagnosticsWindow", content: view)
            if !w.setFrameUsingName("DiagnosticsWindow") { position(w, nextTo: mainWindow) }
            diagnosticsWindow = w
        }
        model.refreshStatistics()
        startStatisticsTimer()
        becomeRegular()
        diagnosticsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func showAbout() {
        let credits = NSAttributedString(string: "Turns this Mac into a speaker for SyncCast, iPhone, iPad and other Macs.",
                                         attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])
        NSApp.orderFrontStandardAboutPanel(options: [.applicationName: "SyncCast Satellite", .credits: credits])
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

    private func startStatisticsTimer() {
        guard statisticsTimer == nil else { return }
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.model.refreshStatistics() }
        }
        RunLoop.main.add(t, forMode: .common)
        statisticsTimer = t
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === diagnosticsWindow {
            statisticsTimer?.invalidate()
            statisticsTimer = nil
        }
        if window === mainWindow { model.remote.setActive(false) }
        // With the menu-bar item present, closing the last window hides the Dock icon: the
        // receiver keeps running and the window comes back from the menu bar.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isSnapshot, self.model.settings.showInMenuBar else { return }
            let open = [self.mainWindow, self.settingsWindow, self.diagnosticsWindow].contains { $0?.isVisible == true }
            if !open { NSApp.setActivationPolicy(.accessory) }
        }
    }

    /// Sizes the main window to its content (top edge fixed; kept on screen).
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

    // MARK: Status item

    private func observeForStatusItem() {
        observe({ [weak self] in self?.model.settings.showInMenuBar ?? false }) { [weak self] show in
            guard let self else { return }
            if show, self.statusItem == nil {
                self.statusItem = StatusItemController(app: self)
            } else if !show, let item = self.statusItem {
                item.remove()
                self.statusItem = nil
                NSApp.setActivationPolicy(.regular)
            }
        }
        observe({ [weak self] () -> String in
            guard let m = self?.model else { return "" }
            return "\(m.session?.senderName ?? "-")|\(m.playback)|\(m.problems.map(\.id))|\(m.receiverPhase)"
        }) { [weak self] _ in
            self?.statusItem?.update()
        }
    }

    /// Calls `apply` with the current value now and after every change of what `value` reads.
    private func observe<T: Equatable>(_ value: @escaping () -> T, apply: @escaping (T) -> Void) {
        apply(withObservationTracking { value() } onChange: { [weak self] in
            DispatchQueue.main.async { self?.observe(value, apply: apply) }
        })
    }

    // MARK: Actions

    func popUpOutputMenu(from view: NSView) {
        let menu = NSMenu(title: "Output")
        OutputMenuBuilder.populate(menu, model: model)
        menu.minimumWidth = view.bounds.width
        let y = view.isFlipped ? view.bounds.height + 4 : -4
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: y), in: view)
    }

    static func openLocalNetworkSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") {
            NSWorkspace.shared.open(url)
        }
    }

    func copyDiagnostics() {
        let report = model.diagnosticsReport()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
        Log.info("app", "diagnostics copied (\(report.count) chars)")
    }

    static func bundledIcon() -> NSImage? {
        guard let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns") else { return nil }
        return NSImage(contentsOf: url)
    }
}
