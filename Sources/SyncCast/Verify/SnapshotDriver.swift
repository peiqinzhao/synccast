import AppKit
import LocalOutputKit
import SyncCastCore

/// `SyncCast --snapshot <dir>`: drives the real app (mock backend, isolated defaults) through its
/// states and writes every window as PNG, in light and dark appearance:
///   *@2x.png — the window server's composite of our own window (exactly what is on screen;
///              capturing one's own windows needs no screen-recording permission);
///   *@1x.png — the same window drawn at 1x via `cacheDisplay` of its frame view.
/// Menus are written as text trees plus window-server captures of the real popped-up menus.
/// Windows are laid out off-screen; only the menu captures flash on screen briefly.
@MainActor
final class SnapshotDriver {
    private unowned let app: AppDelegate
    private let directory: URL
    private var model: AppModel { app.model }
    private var mock: MockBackend { app.model.backend as! MockBackend }
    private var offscreenX: CGFloat = -8000

    init(app: AppDelegate, directory: URL) {
        self.app = app
        self.directory = directory
    }

    func run() async {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        Log.info("snapshot", "writing to \(directory.path); screen scale \(NSScreen.main?.backingScaleFactor ?? 0)")
        Log.info("snapshot", "app active: \(NSApp.isActive)")
        let main = app.mainWindow!
        park(main)

        // 1. First run: no source, network still being searched.
        mock.configuration.discoverySpread = 4
        model.start(restore: false)
        await settle(0.6)
        await capture(main, "01-main-first-run")

        await waitUntil(8) { self.model.speakers.count == 13 }

        // 2. Permission missing.
        mock.configuration.systemAudioAuthorization = .denied
        model.selectSource(.systemWide)
        await waitUntil { self.model.sourceState == .needsPermission(.systemAudio, canAsk: false) }
        await capture(main, "02-main-permission")

        // 3. Playing on several speakers in every state.
        mock.configuration.systemAudioAuthorization = .authorized
        model.selectSource(SourceSelection(spec: .application(bundleID: "com.apple.Music"), name: "Music",
                                           appPath: "/System/Applications/Music.app"))
        await waitUntil { self.model.sourceState == .capturing }
        let s = { (id: String) in self.model.speaker(id: id)! }
        model.setHidden(s(MockBackend.usbID), true)
        model.setHidden(s(MockBackend.expressID), true)
        model.setVolume(s(MockBackend.builtInID), 0.62)
        model.setVolume(s(MockBackend.homePodID), 0.8)
        model.setVolume(s(MockBackend.longNameID), 0.35)
        model.setVolume(s(MockBackend.slowID), 0.5)
        model.setVolume(s(MockBackend.bluetoothID), 0.45)
        for id in [MockBackend.builtInID, MockBackend.homePodID, MockBackend.satelliteID, MockBackend.longNameID,
                   MockBackend.slowID, MockBackend.failingID] {
            model.turnOn(s(id))
        }
        model.turnOn(s(MockBackend.passwordID), mayPrompt: false)      // → "Password needed" (no sheet)
        model.turnOn(s(MockBackend.pairingTVID), mayPrompt: false)     // → "Pairing needed" (no code on the TV)
        await waitUntil(5) {
            (self.model.speaker(id: MockBackend.failingID)?.isReconnecting ?? false)
                && self.model.speaker(id: MockBackend.longNameID)?.phase == .playing
                && (self.model.speaker(id: MockBackend.pairingTVID)?.isPairingNeeded ?? false)
        }
        model.setMeterRunning(false)
        model.meter.set(left: 0.74, right: 0.68, holdLeft: 0.83, holdRight: 0.77)
        await capture(main, "03-main-playing")

        // 3c. Source notes: a web-app source shares its browser's audio; the feedback guard has
        // paused Screen Sharing because it shows the Mac one of the speakers plays on.
        mock.configuration.hostAddresses[MockBackend.homePodID] = ["192.0.2.10"]
        mock.configuration.processes = [
            ProcessFact(pid: 852, bundleID: "com.apple.ScreenSharing", isHelper: false, isAudioClient: false, addresses: ["192.0.2.10"]),
            ProcessFact(pid: 1047, bundleID: "com.apple.avconferenced", isHelper: true, isAudioClient: true, addresses: ["192.0.2.10"]),
        ]
        model.selectSource(SourceSelection(spec: .application(bundleID: MockBackend.webAppID), name: "Web Radio", appPath: nil))
        await waitUntil(5) { !self.model.feedbackLinks.isEmpty && self.model.sourceState == .capturing }
        await settle(0.3)
        await capture(main, "03c-main-source-notes")
        mock.configuration.processes = []
        model.selectSource(SourceSelection(spec: .application(bundleID: "com.apple.Music"), name: "Music",
                                           appPath: "/System/Applications/Music.app"))
        await waitUntil(5) { self.model.feedbackLinks.isEmpty && self.model.sourceState == .capturing }

        // 3d. Delay details (the footer's popover) and the gap hint at Lowest: Living Room's
        // stream loses packets below 0.4 s.
        let details = app.makeDelayDetailsWindow()
        park(details)
        await settle(0.4)
        await capture(details, "11-delay-details")
        model.networkLatency = .lowest
        await waitUntil(12) { self.model.speaker(id: MockBackend.homePodID)?.latencyHint != nil }
        await capture(main, "12-main-latency-hint")
        await capture(details, "11b-delay-details-lowest", appearances: [.aqua])
        details.orderOut(nil)
        model.networkLatency = .low

        // 4. Menus.
        await captureMenus()

        // 5. Effects with a non-flat preset.
        app.showEffects()
        if let effects = app.effectsWindow {
            park(effects)
            model.effects.apply(model.effects.presets.first { $0.name == "Bass Boost" }!)
            model.effects.masterVolume = 0.85
            model.effects.balance = -0.2
            await capture(effects, "05-effects")
            model.effects.eqEnabled = false
            await capture(effects, "05b-effects-eq-off", appearances: [.aqua])
            model.effects.eqEnabled = true
        }
        // Main window again: the effects button now shows "active".
        await capture(main, "03b-main-effects-active", appearances: [.darkAqua])

        // 6. Advanced speaker options (the Apple TV now paired and playing: its pairing row;
        // Living Room with its own buffer).
        model.setNetworkBuffer(s(MockBackend.homePodID), 0.8)
        mock.pairing.pair(MockBackend.pairingTVID)
        model.turnOff(s(MockBackend.pairingTVID))
        model.turnOn(s(MockBackend.pairingTVID), mayPrompt: false)
        await waitUntil(5) { self.model.speaker(id: MockBackend.pairingTVID)?.phase == .playing }
        model.setSyncOffset(s(MockBackend.builtInID), 0.018)
        model.setSyncOffset(s(MockBackend.bluetoothID), -0.15)
        model.setSyncOffset(s(MockBackend.homePodID), 0.035)
        try? await Task.sleep(for: .seconds(1))
        app.showAdvanced()
        if let advanced = app.advancedWindow {
            advanced.setContentSize(NSSize(width: 580, height: 760))
            park(advanced)
            model.refreshStatistics()
            await capture(advanced, "06-advanced")
        }

        // 7. Settings, then with remote control on (code, QR code, addresses).
        app.showSettings()
        if let settings = app.settingsWindow {
            park(settings)
            await capture(settings, "07-settings")
            model.remote.advertise = false
            model.remote.isEnabled = true
            await waitUntil { self.model.remote.isRunning && self.model.remote.qrImage != nil }
            await settle(0.3)
            await capture(settings, "07b-settings-remote")
            // The same on a small laptop screen: capped to the screen, the form scrolls.
            SettingsView.screenHeightOverride = 760
            model.remote.isEnabled = false
            await settle(0.4)
            model.remote.isEnabled = true
            await waitUntil { self.model.remote.isRunning && self.model.remote.qrImage != nil }
            await settle(0.5)
            await capture(settings, "07c-settings-remote-small-screen", appearances: [.aqua])
            SettingsView.screenHeightOverride = nil
            model.remote.isEnabled = false
        }

        // 8. Password sheet.
        let alert = app.makePasswordAlert(for: s(MockBackend.passwordID))
        alert.beginSheetModal(for: main) { _ in }
        await settle(0.6)
        await capture(alert.window, "08-password-sheet", parkWindow: false)
        main.endSheet(alert.window)

        // 8b. Pairing-code sheet (AirPlay 2 Apple TV).
        let request = PairingCodeRequest(speakerName: s(MockBackend.pairingTVID).name, isTelevision: true,
                                         experimentalNote: AirPlay2Status.experimentalNote, isRetry: false, hint: nil)
        let codeAlert = app.makePairingCodeAlert(request)
        codeAlert.beginSheetModal(for: main) { _ in }
        await settle(0.6)
        await capture(codeAlert.window, "08b-pairing-code-sheet", parkWindow: false)
        main.endSheet(codeAlert.window)

        // 9. Icons rendered by the app (status item glyph).
        writeGlyphSheet()

        // 10. AirPlay 2 rows on their own: every Advanced card (tall window), then the main window
        // with only the Apple TV ("Pairing needed") and the owner-only Mac left visible.
        if let advanced = app.advancedWindow {
            advanced.setContentSize(NSSize(width: 580, height: 1900))
            model.refreshStatistics()
            await capture(advanced, "10-advanced-all-cards", appearances: [.aqua])
        }
        mock.pairing.forget(MockBackend.pairingTVID)
        model.turnOff(s(MockBackend.pairingTVID))
        model.turnOn(s(MockBackend.pairingTVID), mayPrompt: false)
        await waitUntil(5) { self.model.speaker(id: MockBackend.pairingTVID)?.isPairingNeeded ?? false }
        for speaker in model.speakers where ![MockBackend.builtInID, MockBackend.pairingTVID, MockBackend.unsupportedID].contains(speaker.id) {
            model.setHidden(speaker, true)
        }
        await settle(0.5)
        await capture(main, "10b-main-airplay2-rows")

        Log.info("snapshot", "done")
        Log.flush()
        print("snapshots written to \(directory.path)")
        exit(0)
    }

    // MARK: - Live

    private var liveAuthorization: CaptureAuthorization = .undetermined

    /// `--snapshot <dir> --live`: the live backend on this Mac (real devices, real Bonjour). The
    /// source is synthetic (no tap, no permission prompt); speakers are switched on only on an
    /// output-only, non-default device at volume 0 (plus a private aggregate around it, to show a
    /// local "Reconnecting…" row) and on a private shairport-sync (loopback-only mDNS, pipe output).
    func runLive() async {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let live = model.backend as? LiveBackend else { exit(2) }
        let inputs = Set(live.inputDevices().map(\.uid))
        let candidates = OutputDeviceCatalogSnapshot.outputOnlyNonDefault(excluding: inputs)
        guard let device = candidates.first else {
            print("no output-only, non-default device to use")
            exit(2)
        }
        let receiver = TestReceiver(workdir: directory.appendingPathComponent("receiver", isDirectory: true))
        let aggregate = TestAggregate(wrapping: device)
        live.hooks.makeSource = { _, mute in SyntheticSource(displayName: "Synthetic", muteOriginal: mute) }
        live.hooks.authorization = { [unowned self] _ in MainActor.assumeIsolated { self.liveAuthorization } }
        live.hooks.extraLocalDevices = { MainActor.assumeIsolated { aggregate.outputDevices } }
        let main = app.mainWindow!
        park(main)
        Log.info("snapshot", "live: test device \(device.name)")

        // 1. Real speakers after discovery, no source; plus a speaker remembered as on from an
        //    earlier session that is not around (placeholder row).
        model.prefs.updateSpeaker("0A1B2C3D4E5F") {
            $0.transmitting = true; $0.name = "Patio"; $0.kind = .airplay; $0.icon = .homepodMini
        }
        model.start(restore: true)
        await waitUntil(8) { self.model.networkSpeakers.count >= 2 }
        await settle(1.5)
        await capture(main, "L01-live-speakers")

        // 2. Restored source whose permission was never requested: call to action, no prompt.
        liveAuthorization = .undetermined
        model.selectSource(.systemWide, userInitiated: false)
        await waitUntil { self.model.sourceState == .needsPermission(.systemAudio, canAsk: true) }
        await capture(main, "L02-live-permission", appearances: [.aqua])

        // 3. Playing: the test device, a simulated second local device, the private receiver.
        do { try receiver.start() } catch { Log.error("snapshot", "shairport-sync: \(error)") }
        aggregate.create()
        live.refreshLocalDevices()
        await waitUntil(10) { self.model.networkSpeakers.contains { $0.name == receiver.name } }
        liveAuthorization = .authorized
        model.selectSource(.systemWide, restart: true, userInitiated: false)
        await waitUntil { self.model.sourceState == .capturing }
        for id in [device.uid, aggregate.uid] {
            if let s = model.speaker(id: id) {
                model.setVolume(s, 0)
                model.turnOn(s)
            }
        }
        if let r = model.networkSpeakers.first(where: { $0.name == receiver.name }) {
            model.setVolume(r, 0.6)
            model.turnOn(r)
        }
        await waitUntil(20) { self.model.playingCount == 3 }
        await settle(2.5)
        model.setMeterRunning(false)
        model.meter.set(left: 0.66, right: 0.61, holdLeft: 0.74, holdRight: 0.70)
        await capture(main, "L03-live-playing")

        // 4. Advanced options with real statistics.
        app.showAdvanced()
        if let advanced = app.advancedWindow {
            advanced.setContentSize(NSSize(width: 580, height: 760))
            park(advanced)
            model.refreshStatistics()
            await capture(advanced, "L04-live-advanced", appearances: [.aqua])
        }

        // 5. Only the receiver and the simulated device play; the receiver crashes and the device is
        //    unplugged: both reconnect and keep the Mac muted (the footer says why).
        if let s = model.speaker(id: device.uid) { model.turnOff(s) }
        receiver.kill()
        aggregate.destroy()
        await waitUntil(15) {
            let r = self.model.speakers.first { $0.name == receiver.name }
            let a = self.model.speaker(id: aggregate.uid)
            return (r?.isReconnecting ?? false) && !(r?.isAvailable ?? true) && (a?.isReconnecting ?? false)
        }
        await settle(0.5)
        await capture(main, "L05-live-reconnecting")

        // 6. Settings with remote control on (loopback-reachable here; not advertised).
        app.showSettings()
        if let settings = app.settingsWindow {
            park(settings)
            model.remote.advertise = false
            model.remote.isEnabled = true
            await waitUntil { self.model.remote.isRunning && self.model.remote.qrImage != nil }
            await settle(0.3)
            await capture(settings, "L06-live-settings")
            model.remote.isEnabled = false
        }

        // 7. Menus as text.
        var text = app.menuController.dumpMenus() + "\n\n"
        let status = NSMenu()
        StatusItemController.populate(status, app: app)
        text += "== Status item ==\n" + SourceMenuBuilder.dump(status) + "\n\n== Statistics ==\n" + model.statisticsReport() + "\n"
        try? text.write(to: directory.appendingPathComponent("L07-live-menus.txt"), atomically: true, encoding: .utf8)

        await model.shutdown()
        receiver.stop()
        aggregate.destroy()
        Log.info("snapshot", "live done")
        Log.flush()
        print("live snapshots written to \(directory.path)")
        exit(0)
    }

    // MARK: - Helpers

    private func park(_ window: NSWindow) {
        window.orderFrontRegardless()
        window.setFrameOrigin(NSPoint(x: offscreenX, y: 200))
        offscreenX += window.frame.width + 200
    }

    private func settle(_ seconds: Double) async {
        try? await Task.sleep(for: .seconds(seconds))
    }

    @discardableResult
    private func waitUntil(_ timeout: Double = 3, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        let ok = condition()
        if !ok { Log.warn("snapshot", "condition not reached within \(timeout) s") }
        return ok
    }

    private func capture(_ window: NSWindow, _ name: String, appearances: [NSAppearance.Name] = [.aqua, .darkAqua],
                         parkWindow: Bool = true) async {
        for appearance in appearances {
            let suffix = appearance == .darkAqua ? "dark" : "light"
            NSApp.appearance = NSAppearance(named: appearance)
            await settle(0.45)
            window.displayIfNeeded()
            if let image = WindowCapture.image(of: CGWindowID(window.windowNumber)) {
                write(NSBitmapImageRep(cgImage: image), "\(name)-\(suffix)@2x.png")
            } else {
                Log.warn("snapshot", "window-server capture failed for \(name)")
            }
            if let frameView = window.contentView?.superview {
                let size = frameView.bounds.size
                if let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                                              bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                              colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) {
                    rep.size = size
                    frameView.cacheDisplay(in: frameView.bounds, to: rep)
                    write(rep, "\(name)-\(suffix)@1x.png")
                }
            }
        }
        Log.info("snapshot", "\(name): \(Int(window.frame.width))×\(Int(window.frame.height)) pt, top edge y=\(Int(window.frame.maxY))")
    }

    private func write(_ rep: NSBitmapImageRep, _ file: String) {
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        try? data.write(to: directory.appendingPathComponent(file))
    }

    private func captureMenus() async {
        var text = "== Source popup ==\n"
        let popup = NSMenu(title: "Source")
        app.sourceMenuBuilder.populate(popup, withShortcuts: false)
        text += SourceMenuBuilder.dump(popup) + "\n\n"
        text += app.menuController.dumpMenus() + "\n\n"
        let status = NSMenu()
        StatusItemController.populate(status, app: app)
        text += "== Status item ==\n" + SourceMenuBuilder.dump(status) + "\n"
        try? text.write(to: directory.appendingPathComponent("04-menus.txt"), atomically: true, encoding: .utf8)

        // `--no-menu-shots`: skip the on-screen menu captures (they pop up real menus for a moment).
        if CommandLine.arguments.contains("--no-menu-shots") { return }
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let point = NSPoint(x: screen.minX + 80, y: screen.maxY - 40)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            NSApp.appearance = NSAppearance(named: appearance)
            let suffix = appearance == .darkAqua ? "dark" : "light"
            let menu = NSMenu(title: "Source")
            app.sourceMenuBuilder.populate(menu, withShortcuts: false)
            menu.minimumWidth = 300
            popUpAndCapture(menu, at: point, file: "04-menu-source-\(suffix)@2x.png")
            let running = app.sourceMenuBuilder.runningApplicationsMenu(current: model.source?.spec)
            popUpAndCapture(running, at: point, file: "04-menu-running-apps-\(suffix)@2x.png")
            await settle(0.2)
        }
    }

    /// Pops the menu up on screen, grabs our menu window from the window server while it tracks,
    /// then dismisses it.
    private func popUpAndCapture(_ menu: NSMenu, at point: NSPoint, file: String) {
        let pid = getpid()
        let box = UncheckedBox(menu)
        let timer = Timer(timeInterval: 0.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                let info = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
                let menus = info.filter {
                    ($0[kCGWindowOwnerPID as String] as? Int32) == pid
                        && (($0[kCGWindowLayer as String] as? Int) ?? 0) >= Int(CGWindowLevelForKey(.popUpMenuWindow))
                }
                if let entry = menus.first, let number = entry[kCGWindowNumber as String] as? CGWindowID,
                   let image = WindowCapture.image(of: number) {
                    self?.write(NSBitmapImageRep(cgImage: image), file)
                } else {
                    Log.warn("snapshot", "no menu window found for \(file)")
                }
                box.value.cancelTracking()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        menu.popUp(positioning: nil, at: point, in: nil)
    }

    private func writeGlyphSheet() {
        let size = NSSize(width: 120, height: 40)
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 4, pixelsHigh: Int(size.height) * 4,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.white.setFill()
        NSRect(origin: .zero, size: size).fill()
        BrandGlyph.statusImage(active: false).draw(in: NSRect(x: 11, y: 11, width: 18, height: 18))
        BrandGlyph.statusImage(active: true).draw(in: NSRect(x: 51, y: 11, width: 18, height: 18))
        if let ctx = NSGraphicsContext.current?.cgContext {
            BrandGlyph.draw(in: ctx, rect: CGRect(x: 84, y: 4, width: 32, height: 32), color: NSColor.systemIndigo.cgColor)
        }
        NSGraphicsContext.restoreGraphicsState()
        write(rep, "09-status-glyph@4x.png")
    }
}

/// Window-server image of one of our own windows (no screen-recording permission needed for
/// windows the process owns). `CGWindowListCreateImage` is deprecated in favour of
/// ScreenCaptureKit, which cannot capture off-screen windows; it is looked up dynamically to keep
/// the build warning-free.
enum WindowCapture {
    private typealias CreateImage = @convention(c) (CGRect, CGWindowListOption, CGWindowID, CGWindowImageOption) -> Unmanaged<CGImage>?
    private static let createImage: CreateImage? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return nil }
        return unsafeBitCast(symbol, to: CreateImage.self)
    }()

    static func image(of window: CGWindowID) -> CGImage? {
        createImage?(.null, .optionIncludingWindow, window, [.boundsIgnoreFraming, .bestResolution])?.takeRetainedValue()
    }
}

final class UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

/// Output-only, physical, non-default devices, built-in first (snapshot / verification targets).
enum OutputDeviceCatalogSnapshot {
    static func outputOnlyNonDefault(excluding inputUIDs: Set<String>) -> [OutputDevice] {
        let usable = OutputDeviceCatalog().devices().filter { !$0.isDefaultOutput && !inputUIDs.contains($0.uid) }
        let order: [OutputDevice.Transport] = [.builtIn, .usb, .displayPort, .hdmi]
        return order.flatMap { t in usable.filter { $0.transport == t } }
    }
}
