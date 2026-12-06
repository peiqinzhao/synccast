import AppKit
import ControlKit
import LocalOutputKit
import ReceiverKit
import SyncCastCore

/// `SyncCastSatellite --snapshot <dir>`: renders every window in every interesting state (preview
/// model: nothing real runs), light and dark:
///   *@2x.png — the window server's composite of our own window (what is on screen);
///   *@1x.png — the same window drawn at 1x via `cacheDisplay`.
/// Plus the status-item menu as text and as a captured popup, and a glyph sheet.
@MainActor
final class SnapshotDriver {
    private unowned let app: AppDelegate
    private let directory: URL
    private var model: SatelliteModel { app.model }
    private var offscreenX: CGFloat = -8000

    static let previewDevices: [OutputDevice] = [
        OutputDevice(uid: "builtin", deviceID: 1, name: "Mac mini Speakers", transport: .builtIn, isDefaultOutput: true,
                     nominalSampleRate: 48_000, outputChannels: 2),
        OutputDevice(uid: "lg", deviceID: 2, name: "LG UltraFine Display", transport: .displayPort, isDefaultOutput: false,
                     nominalSampleRate: 48_000, outputChannels: 2),
        OutputDevice(uid: "airpods", deviceID: 3, name: "AirPods Pro", transport: .bluetooth, isDefaultOutput: false,
                     nominalSampleRate: 48_000, outputChannels: 2),
        OutputDevice(uid: "usb", deviceID: 4, name: "Scarlett 2i2 USB", transport: .usb, isDefaultOutput: false,
                     nominalSampleRate: 44_100, outputChannels: 2),
        OutputDevice(uid: "loopback", deviceID: 5, name: "Loopback Audio", transport: .virtual, isDefaultOutput: false,
                     nominalSampleRate: 48_000, outputChannels: 2),
    ]

    init(app: AppDelegate, directory: URL) {
        self.app = app
        self.directory = directory
    }

    private func device(_ uid: String) -> OutputDevice { Self.previewDevices.first { $0.uid == uid }! }

    func run() async {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        Log.info("snapshot", "writing to \(directory.path)")
        let main = app.mainWindow!
        park(main)
        model.refreshPreviewDevices()

        let waiting: (SatelliteModel) -> Void = { m in
            m.receiverPhase = .running
            m.isAdvertised = true
            m.advertisedName = "Mac mini"
            m.port = 51_843
            m.deviceID = "02AB34CD56EF"
            m.session = nil
            m.track = .init()
            m.volume = 0.62
            m.localNetwork = .granted
            m.lock = nil
            m.nameConflicts = []
            m.autoRenamedFrom = nil
            m.clockMissing = false
            m.receiverStatistics = "idle"
            m.sinkStatistics = "idle"
        }
        let idleOutput = OutputController.Status(phase: .idle, device: device("builtin"))

        // 1. Waiting for a sender.
        model.preview(waiting)
        model.previewOutput(idleOutput)
        await capture(main, "01-waiting")

        // 2. Receiving with artwork + metadata.
        model.selectOutput(.device(uid: "lg", name: "LG UltraFine Display"))
        model.setTrim(ms: 20)
        model.preview { m in
            waiting(m)
            m.session = .init(senderName: "Alex's iPhone", product: nil, address: "192.168.1.23", rawName: "Alex's iPhone",
                              startedAt: Date(), serial: 1)
            m.playback = .playing
            m.track = .init(title: "Midnight City", artist: "M83", album: "Hurry Up, We're Dreaming", artworkData: nil,
                            artwork: Self.artwork())
            m.lock = SyncLock(isLocked: true, meanAbsErrorSeconds: 0.000012, ratePPM: -2.4)
            m.lastVolumeOrigin = .sender
            m.volume = 0.7
            m.receiverStatistics = "pkts 14211 lost 0 resent 3/3 late 0 reord 1 dup 0 | clock +2.1µs drift -1.80ppm rtt 3.42ms resid 38µs n=128 steps 0 | jitter 1.12ms | latency 77175 fr | fps 44099.921 epochs 1 sync-reanchors 0 restarts 0"
            m.sinkStatistics = "lock ±12 µs (peak 41 µs) · rate -2.4 ppm · relocks 1 · underruns 0 · 48.0 kHz · latency 1.8 ms"
        }
        model.previewOutput(.init(phase: .playing, device: device("lg"), hasSession: true))
        await capture(main, "02-receiving-artwork")

        // 3. Metadata without artwork.
        model.preview { m in
            m.track = .init(title: "Teardrop", artist: "Massive Attack", album: "Mezzanine")
        }
        await capture(main, "03-receiving-no-artwork")

        // 4. No metadata at all (SyncCast sends none).
        model.preview { m in
            m.session = .init(senderName: "SyncCast on Studio iMac", product: "SyncCast", address: "192.168.1.40", rawName: "SyncCast/1.0",
                              startedAt: Date(), serial: 2)
            m.track = .init()
        }
        await capture(main, "04-receiving-no-metadata", appearances: [.aqua, .darkAqua])

        // 5. Very long title/artist/album, long sender name, paused.
        model.preview { m in
            m.session = .init(senderName: "Alexandra's iPad Pro (12.9-inch, 6th generation)", product: nil, address: "192.168.1.77",
                              rawName: "Alexandra's iPad Pro (12.9-inch, 6th generation)", startedAt: Date(), serial: 3)
            m.track = .init(title: "Symphony No. 9 in D minor, Op. 125 “Choral”: IV. Presto — Allegro assai — Andante maestoso — Allegro energico, sempre ben marcato",
                            artist: "Berliner Philharmoniker, Herbert von Karajan, Gundula Janowitz, Hilde Rössel-Majdan",
                            album: "Beethoven: The 9 Symphonies (Remastered 2023 Complete Edition)", artworkData: nil,
                            artwork: Self.artwork(hue: 0.08))
            m.playback = .paused
        }
        await capture(main, "05-receiving-long-paused")

        // 6. Output fell back (chosen device unplugged).
        model.selectOutput(.device(uid: "airpods", name: "AirPods Pro"))
        model.preview { m in
            waiting(m)
            m.session = .init(senderName: "Alex's iPhone", product: nil, address: "192.168.1.23", rawName: "Alex's iPhone",
                              startedAt: Date(), serial: 4)
            m.playback = .playing
            m.track = .init(title: "Midnight City", artist: "M83", album: "Hurry Up, We're Dreaming", artworkData: nil, artwork: Self.artwork())
            m.lock = SyncLock(isLocked: true, meanAbsErrorSeconds: 0.000009, ratePPM: 0.8)
        }
        model.previewOutput(.init(phase: .playing, device: device("builtin"),
                                  fallback: .init(wantedName: "AirPods Pro", reason: "is disconnected"), hasSession: true))
        await capture(main, "06-output-fallback")

        // 7. Output device failed to start (stuck Core Audio) and nothing else works.
        model.selectOutput(.device(uid: "usb", name: "Scarlett 2i2 USB"))
        model.preview { m in m.lock = nil }
        model.previewOutput(.init(phase: .failed("didn't respond within 6 seconds"), device: device("usb"), hasSession: true))
        await capture(main, "07-problem-output-failed")

        // 8. Local Network access missing.
        model.selectOutput(.systemDefault)
        model.setTrim(ms: 0)
        model.preview { m in
            waiting(m)
            m.localNetwork = .denied
        }
        model.previewOutput(idleOutput)
        await capture(main, "08-problem-local-network")
        // Prompt not answered yet: Bonjour silent, nothing denied.
        model.preview { m in
            m.localNetwork = .unknown
            m.isAdvertised = false
            m.advertisementOverdue = true
        }
        await capture(main, "08b-problem-local-network-pending", appearances: [.aqua])

        // 9. Session without timing replies.
        model.preview { m in
            m.isAdvertised = true
            m.advertisementOverdue = false
            m.localNetwork = .unknown
            m.session = .init(senderName: "Kitchen iPad", product: nil, address: "192.168.1.51", rawName: "Kitchen iPad",
                              startedAt: Date(), serial: 5)
            m.playback = .playing
            m.clockMissing = true
        }
        model.previewOutput(.init(phase: .playing, device: device("builtin"), hasSession: true))
        await capture(main, "09-problem-no-clock", appearances: [.aqua])

        // 10. Fixed port in use.
        model.settings.port = 5000
        model.preview { m in
            waiting(m)
            m.receiverPhase = .failed("Port 5000 is already used by another app.")
        }
        model.previewOutput(idleOutput)
        await capture(main, "10-problem-port-in-use")
        model.settings.port = 0

        // 11. Name taken: renamed automatically / custom name flagged.
        model.preview { m in
            waiting(m)
            m.advertisedName = "Mac mini (SyncCast)"
            m.autoRenamedFrom = "Mac mini"
            m.nameConflicts = ["AABBCCDDEEFF@Mac mini"]
        }
        await capture(main, "11-name-auto-renamed", appearances: [.aqua])
        model.settings.customName = "Living Room"
        model.preview { m in
            m.advertisedName = "Living Room"
            m.autoRenamedFrom = nil
            m.nameConflicts = ["A1B2C3D4E5F6@Living Room"]
        }
        await capture(main, "12-name-conflict")

        // 13. Starting.
        model.settings.customName = nil
        model.preview { m in
            waiting(m)
            m.receiverPhase = .starting
            m.isAdvertised = false
        }
        await capture(main, "13-starting", appearances: [.aqua])

        // Settings window.
        model.preview { m in
            waiting(m)
            m.advertisedName = "Mac mini (SyncCast)"
            m.autoRenamedFrom = "Mac mini"
        }
        model.settings.requirePassword = true
        model.secrets.setSecret("preview", for: SecretAccount.receiverPassword)
        app.showSettings()
        if let w = app.settingsWindow {
            park(w)
            await capture(w, "20-settings")
        }
        model.settings.requirePassword = false
        await settle(0.3)

        // Diagnostics window (receiving).
        model.selectOutput(.device(uid: "lg", name: "LG UltraFine Display"))
        model.setTrim(ms: 20)
        model.preview { m in
            waiting(m)
            m.session = .init(senderName: "Alex's iPhone", product: nil, address: "192.168.1.23", rawName: "AirPlay/550.10",
                              startedAt: Date(), serial: 6)
            m.playback = .playing
            m.lock = SyncLock(isLocked: true, meanAbsErrorSeconds: 0.000012, ratePPM: -2.4)
            m.lastVolumeOrigin = .sender
            m.receiverStatistics = "pkts 14211 lost 0 resent 3/3 late 0 reord 1 dup 0 | clock +2.1µs drift -1.80ppm rtt 3.42ms resid 38µs n=128 steps 0 | jitter 1.12ms | latency 77175 fr | fps 44099.921 epochs 1 sync-reanchors 0 restarts 0"
            m.sinkStatistics = "lock ±12 µs (peak 41 µs) · rate -2.4 ppm · relocks 1 · underruns 0 · 48.0 kHz · latency 1.8 ms"
        }
        model.previewOutput(.init(phase: .playing, device: device("lg"), hasSession: true))
        app.showDiagnostics()
        if let w = app.diagnosticsWindow {
            park(w)
            await capture(w, "21-diagnostics")
        }

        // Status-item menu + output popup.
        await captureMenus()

        // Remote pane.
        model.settings.lastTab = MainTab.remote.rawValue
        let studio = ControlEndpoint(host: "192.168.1.40", port: 47_474, name: "Studio iMac", id: "sender-studio")
        let office = ControlEndpoint(host: "192.168.1.41", port: 47_474, name: "Office MacBook Pro", id: "sender-office")
        model.remote.preview(senders: [], selected: nil, connection: .disconnected, state: nil)
        await capture(main, "30-remote-searching")
        model.remote.preview(senders: [studio, office], selected: "sender-office", connection: .needsPairing, state: nil,
                             pairingError: "That code is not correct.", paired: ["sender-studio"])
        await capture(main, "31-remote-pairing")
        model.remote.ownSpeakerID = "02AB34CD56EF"
        model.remote.preview(senders: [studio], selected: "sender-studio", connection: .connected, state: Self.remoteState(),
                             paired: ["sender-studio"])
        await capture(main, "32-remote-paired")
        model.remote.preview(senders: [studio, office], selected: "sender-studio", connection: .reconnecting(attempt: 2),
                             state: Self.remoteState(), paired: ["sender-studio"])
        await capture(main, "33-remote-reconnecting-two-senders", appearances: [.darkAqua])
        model.settings.lastTab = MainTab.speaker.rawValue

        writeGlyphSheet()
        Log.info("snapshot", "done")
        Log.flush()
        print("snapshots written to \(directory.path)")
        exit(0)
    }

    // MARK: - Preview data

    static func remoteState() -> RemoteState {
        RemoteState(senderID: "sender-studio", senderName: "Studio iMac", sourceName: "Music", sourceDetail: "Application audio",
                    sourceIcon: "app", isCapturing: true, masterVolume: 0.8, speakers: [
                        RemoteSpeaker(id: "BuiltInSpeakerDevice", name: "iMac Speakers", kind: .local, detail: "Built-in", icon: "desktop",
                                      isActive: true, state: .playing, volume: 0.55),
                        RemoteSpeaker(id: "AirPods", name: "AirPods Pro", kind: .local, detail: "not connected", icon: "airpods",
                                      isActive: true, state: .reconnecting, volume: 0.4, isAvailable: false),
                        RemoteSpeaker(id: "02AB34CD56EF", name: "Mac mini", kind: .airplay, detail: "SyncCast Satellite", icon: "satellite",
                                      isActive: true, state: .playing, volume: 0.7),
                        RemoteSpeaker(id: "homepod", name: "Living Room", kind: .airplay, detail: "AirPlay 2 · HomePod", icon: "homepod",
                                      isActive: true, state: .connecting, volume: 0.65),
                        RemoteSpeaker(id: "garage", name: "Garage", kind: .airplay, detail: "AirPlay", icon: "speaker",
                                      isActive: false, state: .failed, failure: "The speaker is busy — another device is already streaming to it.",
                                      volume: 0.5),
                        RemoteSpeaker(id: "0A1B2C3D4E5F", name: "Patio", kind: .airplay, detail: "Not available — will connect when it appears",
                                      icon: "homepodMini", isActive: true, state: .waiting, volume: 0.6, isAvailable: false),
                    ])
    }

    /// Abstract album art (no real artwork is shipped or copied).
    static func artwork(hue: CGFloat = 0.62) -> NSImage {
        NSImage(size: NSSize(width: 300, height: 300), flipped: false) { rect in
            let c1 = NSColor(hue: hue, saturation: 0.65, brightness: 0.35, alpha: 1)
            let c2 = NSColor(hue: hue + 0.18, saturation: 0.75, brightness: 0.85, alpha: 1)
            NSGradient(colors: [c1, c2])!.draw(in: rect, angle: 60)
            NSColor(hue: hue + 0.35, saturation: 0.6, brightness: 1, alpha: 0.85).setFill()
            NSBezierPath(ovalIn: NSRect(x: 150, y: 140, width: 110, height: 110)).fill()
            NSColor.white.withAlphaComponent(0.18).setFill()
            for i in 0..<6 {
                NSBezierPath(rect: NSRect(x: 0, y: CGFloat(i) * 22 + 20, width: 300, height: 6)).fill()
            }
            return true
        }
    }

    // MARK: - Helpers

    private func park(_ window: NSWindow) {
        window.orderFrontRegardless()
        window.setFrameOrigin(NSPoint(x: offscreenX, y: 200))
        offscreenX += window.frame.width + 200
    }

    private func settle(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

    private func capture(_ window: NSWindow, _ name: String, appearances: [NSAppearance.Name] = [.aqua, .darkAqua]) async {
        for appearance in appearances {
            let suffix = appearance == .darkAqua ? "dark" : "light"
            NSApp.appearance = NSAppearance(named: appearance)
            window.makeFirstResponder(nil)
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
        Log.info("snapshot", "\(name): \(Int(window.frame.width))×\(Int(window.frame.height)) pt")
    }

    private func write(_ rep: NSBitmapImageRep, _ file: String) {
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        try? data.write(to: directory.appendingPathComponent(file))
    }

    private func captureMenus() async {
        let status = NSMenu()
        StatusItemController.populate(status, app: app)
        var text = "== Status item ==\n" + MenuDump.dump(status) + "\n\n"
        let output = NSMenu()
        OutputMenuBuilder.populate(output, model: model)
        text += "== Output popup ==\n" + MenuDump.dump(output) + "\n\n"
        if let main = NSApp.mainMenu {
            for item in main.items {
                if let sub = item.submenu { text += "== \(item.title) ==\n" + MenuDump.dump(sub) + "\n\n" }
            }
        }
        try? text.write(to: directory.appendingPathComponent("22-menus.txt"), atomically: true, encoding: .utf8)

        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let point = NSPoint(x: screen.minX + 80, y: screen.maxY - 40)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            NSApp.appearance = NSAppearance(named: appearance)
            let suffix = appearance == .darkAqua ? "dark" : "light"
            let menu = NSMenu()
            StatusItemController.populate(menu, app: app)
            popUpAndCapture(menu, at: point, file: "22-status-menu-\(suffix)@2x.png")
            await settle(0.3)
            let out = NSMenu()
            OutputMenuBuilder.populate(out, model: model)
            out.minimumWidth = 300
            popUpAndCapture(out, at: point, file: "22-output-menu-\(suffix)@2x.png")
            await settle(0.3)
        }
    }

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
                   let image = WindowCapture.image(of: number), !SnapshotDriver.isBlank(image) {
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

    /// A capture of a uniformly filled image (pop-up menus while the screen is locked).
    static func isBlank(_ image: CGImage) -> Bool {
        let rep = NSBitmapImageRep(cgImage: image)
        guard rep.pixelsWide > 4, rep.pixelsHigh > 4, let first = rep.colorAt(x: 2, y: 2) else { return true }
        for y in stride(from: 0, to: rep.pixelsHigh, by: max(1, rep.pixelsHigh / 24)) {
            for x in stride(from: 0, to: rep.pixelsWide, by: max(1, rep.pixelsWide / 24)) {
                if rep.colorAt(x: x, y: y) != first { return false }
            }
        }
        Log.warn("snapshot", "menu capture is blank (screen locked?) — skipped; see 22-menus.txt")
        return true
    }

    private func writeGlyphSheet() {
        let size = NSSize(width: 200, height: 72)
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 4, pixelsHigh: Int(size.height) * 4,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor(white: 0.93, alpha: 1).setFill()
        NSRect(x: 0, y: 36, width: 200, height: 36).fill()
        NSColor(white: 0.16, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: 200, height: 36).fill()
        let states: [SatelliteGlyph.State] = [.idle, .receiving, .problem]
        for (row, color) in [(1, NSColor.black), (0, NSColor.white)] {
            for (i, state) in states.enumerated() {
                let img = SatelliteGlyph.statusImage(state)
                let tinted = NSImage(size: img.size, flipped: false) { r in
                    img.draw(in: r)
                    color.set()
                    r.fill(using: .sourceAtop)
                    return true
                }
                tinted.draw(in: NSRect(x: 16 + CGFloat(i) * 40, y: CGFloat(row) * 36 + 9, width: 18, height: 18))
            }
            if let ctx = NSGraphicsContext.current?.cgContext {
                SatelliteGlyph.draw(in: ctx, rect: CGRect(x: 150, y: CGFloat(row) * 36 + 3, width: 30, height: 30), state: .receiving,
                                    color: NSColor(hex: 0x5B3FE6).cgColor)
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        write(rep, "40-status-glyph@4x.png")
    }
}

/// Window-server image of one of our own windows (no screen-recording permission needed for
/// windows the process owns). Looked up dynamically: `CGWindowListCreateImage` is deprecated.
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
