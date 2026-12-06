import AppKit
import ControlKit
import Darwin
import Foundation
import LocalOutputKit
import ReceiverKit
import SyncCastCore

/// `SyncCastSatellite --selftest`: drives the real `SatelliteModel` headlessly and exits non-zero
/// if any check fails.
///
///   logic    output-controller fallback/timeout/switch logic (fake sinks), volume policy, naming
///   live     the real receiver on a spare port with a test name and test device id, real output
///            sinks at volume 0 on two output-only devices that are not the current default
///            output (chosen automatically, or `--devices`; skipped with a note if there are not
///            two), streams from airplay-probe and pyatv
///   names    restart / rename / password / deferred restart / name collision re-advertising
///   remote   pairing and live control of an in-process SyncCast control server
///   shutdown clean quit: no advertisement, no listener, no child processes
///
/// Options: --only logic,live,names,remote  --python <venv python>  --devices "Name A,Name B"  --verbose
@MainActor
final class SelfTest {
    private var passes = 0
    private var failures = 0
    private var notes: [String] = []
    private let only: Set<String>?
    private let python: String
    private let devices: [String]?
    private let suite = "app.synccast.Satellite.selftest"
    private var children: [ChildProcess] = []
    private let workDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("satellite-selftest-\(getpid())")

    static let testName = "SyncCast Satellite Test"
    static let testDeviceID = "02C0FFEE5A7E"

    init(arguments: [String]) {
        func value(_ name: String) -> String? {
            guard let i = arguments.firstIndex(of: name), i + 1 < arguments.count else { return nil }
            return arguments[i + 1]
        }
        only = value("--only").map { Set($0.split(separator: ",").map(String.init)) }
        python = value("--python") ?? ProcessInfo.processInfo.environment["SATELLITE_PYATV_PYTHON"]
            ?? "/usr/bin/python3"
        devices = (value("--devices") ?? ProcessInfo.processInfo.environment["SATELLITE_TEST_DEVICES"])
            .map { $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
    }

    static func run(arguments: [String]) async -> Bool {
        let t = SelfTest(arguments: arguments)
        let started = HostClock.now()
        await t.runAll()
        t.cleanup()
        print("\nmeasurements:")
        for n in t.notes { print("  \(n)") }
        print(String(format: "\nselftest: %d passed, %d failed (%.0f s)", t.passes, t.failures, HostClock.now() - started))
        return t.failures == 0
    }

    // MARK: Harness

    private func wants(_ part: String) -> Bool { only?.contains(part) ?? true }

    private func check(_ condition: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
        if condition {
            passes += 1
            print("  ✓ \(name)")
        } else {
            failures += 1
            let d = detail()
            print("  ✗ \(name)\(d.isEmpty ? "" : " — \(d)")")
            Log.error("selftest", "FAILED: \(name) \(d)")
        }
    }

    private func note(_ text: String) {
        notes.append(text)
        print("    · \(text)")
    }

    private func section(_ title: String) { print("\n\(title)") }

    @discardableResult
    private func waitUntil(_ timeout: Double, _ condition: () -> Bool) async -> Bool {
        let deadline = HostClock.now() + timeout
        while HostClock.now() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    /// Seconds until `condition` holds, or nil after `timeout`.
    private func measure(_ timeout: Double, _ condition: () -> Bool) async -> Double? {
        let t0 = HostClock.now()
        return await waitUntil(timeout, condition) ? HostClock.now() - t0 : nil
    }

    private func sleep(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }

    private func spawn(_ child: ChildProcess) -> Bool {
        do {
            try child.start()
            children.append(child)
            return true
        } catch {
            check(false, "launch \(child.process.executableURL?.lastPathComponent ?? "?")", "\(error)")
            return false
        }
    }

    private func cleanup() {
        for c in children { c.terminate() }
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: workDir)
    }

    private static func ms(_ s: Double?) -> String { s.map { String(format: "%.0f ms", $0 * 1000) } ?? "timeout" }

    // MARK: Run

    private func runAll() async {
        if wants("logic") {
            await outputLogic()
            volumePolicy()
            naming()
            persistence()
            problems()
        }
        guard wants("live") || wants("names") || wants("remote") else { return }
        await liveSuite()
    }

    // MARK: - Logic (no hardware, no network)

    private func outputLogic() async {
        section("Output controller (fake sinks)")
        let a = fakeDevice("dev-a", "Desk Speakers", transport: .usb)
        let b = fakeDevice("dev-b", "Built-in Speakers", isDefault: true)
        let v = fakeDevice("dev-v", "Loopback Audio", transport: .virtual)
        let provider = StaticDeviceProvider([a, b, v])
        let factory = FakeSinkFactory()
        let c = OutputController(provider: provider) { factory.make($0) }
        c.startTimeout = 0.4
        c.retryBase = 0.6
        c.volume = 0.7
        c.syncOffset = 0.012
        c.start()
        check(c.status.phase == .idle && c.status.device?.uid == "dev-b", "idle: system default resolved, nothing started",
              "\(c.status.phase) \(c.status.device?.name ?? "-")")
        check(factory.created.isEmpty, "no sink without a session")
        check(!c.pickerDevices.contains { $0.uid == "dev-v" }, "virtual devices hidden by default")
        c.includeVirtual = true
        check(c.pickerDevices.contains { $0.uid == "dev-v" }, "virtual devices shown when enabled")
        c.includeVirtual = false

        // Session on the system default.
        let proxy = ProxySink(controller: c, shared: c.shared)
        let context = PlaybackContext(timeline: AudioTimeline(), presentationDelay: 0)
        try? await proxy.start(context: context)
        await waitUntil(2) { c.status.phase == .playing }
        check(c.activeDevice?.uid == "dev-b" && proxy.state == .playing, "session plays on the default", "\(c.status.phase)")
        let sinkB = factory.sinks(for: "dev-b").last
        check(sinkB?.volume == 0.7 && sinkB?.syncOffset == 0.012, "sink gets volume and trim")

        // Switch: old keeps playing until the new one runs.
        factory.behaviours["dev-a"] = .init(startDelay: 0.25)
        c.selection = .device(uid: "dev-a", name: "Desk Speakers")
        await sleep(0.1)
        check(sinkB?.state == .playing && c.status.phase == .switching(from: "Built-in Speakers"),
              "while switching the old device keeps playing", "\(String(describing: sinkB?.state)) \(c.status.phase)")
        await waitUntil(2) { c.activeDevice?.uid == "dev-a" }
        await waitUntil(1) { sinkB?.state == .idle }
        check(c.activeDevice?.uid == "dev-a" && sinkB?.state == .idle && c.switchCount == 1, "switch completes, old sink stopped")
        check(proxy.state == .playing, "the receiver's sink never left .playing during the switch")

        // Device failure while playing → fallback, then retry with backoff → back.
        let sinkA = factory.sinks(for: "dev-a").last
        sinkA?.simulateFailure("device stopped delivering IO")
        await waitUntil(2) { c.activeDevice?.uid == "dev-b" }
        check(c.activeDevice?.uid == "dev-b" && c.status.fallback?.wantedName == "Desk Speakers",
              "a failing device falls back to the default", "\(c.status.fallback.map { "\($0.wantedName) \($0.reason)" } ?? "none")")
        check(c.status.fallback?.reason == "stopped responding", "fallback reason is human-readable", c.status.fallback?.reason ?? "-")
        let back = await measure(4) { c.activeDevice?.uid == "dev-a" }
        check(back != nil && c.status.fallback == nil, "retried after backoff and taken back", Self.ms(back))

        // Unplug → fallback; replug → recover immediately.
        provider.list = [b, v]
        await waitUntil(2) { c.activeDevice?.uid == "dev-b" }
        check(c.activeDevice?.uid == "dev-b" && c.status.fallback?.reason == "is disconnected", "unplugged device → default",
              c.status.fallback?.reason ?? "-")
        provider.list = [a, b, v]
        let recovered = await measure(2) { c.activeDevice?.uid == "dev-a" }
        check(recovered != nil, "replugged device is taken back", Self.ms(recovered))

        // A start that hangs (stuck coreaudiod) times out, falls back, and is not retried by itself.
        c.selection = .systemDefault
        await waitUntil(2) { c.activeDevice?.uid == "dev-b" }
        factory.behaviours["dev-a"] = .init(startDelay: 3)
        let createdBefore = factory.sinks(for: "dev-a").count
        c.selection = .device(uid: "dev-a", name: "Desk Speakers")
        await waitUntil(2) { c.failureReason(for: "dev-a") != nil }
        check(c.failureReason(for: "dev-a")?.hasPrefix("didn't respond within") == true && c.activeDevice?.uid == "dev-b",
              "hanging start times out; the default keeps playing", c.failureReason(for: "dev-a") ?? "-")
        await sleep(1.5)
        check(factory.sinks(for: "dev-a").count == createdBefore + 1, "a timed-out device is not retried automatically")
        await waitUntil(3) { factory.sinks(for: "dev-a").last?.state == .idle }
        check(factory.sinks(for: "dev-a").last?.state == .idle, "the late-starting sink is stopped when it finally starts")
        // Picking it again is an explicit retry.
        factory.behaviours["dev-a"] = .init()
        c.selection = .systemDefault
        c.selection = .device(uid: "dev-a", name: "Desk Speakers")
        await waitUntil(2) { c.activeDevice?.uid == "dev-a" }
        check(c.activeDevice?.uid == "dev-a", "re-selecting a timed-out device tries it again")

        // Nothing works: the status names the failing device instead of claiming there is none.
        factory.behaviours["dev-b"] = .init(failure: "AudioDeviceStart failed")
        provider.list = [b, v]
        let failedShown = await waitUntil(3) { if case .failed = c.status.phase { return c.status.device?.uid == "dev-b" }; return false }
        check(failedShown, "no working device → failed status naming the device", "\(c.status.phase) \(c.status.device?.name ?? "-")")
        factory.behaviours["dev-b"] = .init()
        provider.list = [a, b, v]
        await waitUntil(2) { c.activeDevice?.uid == "dev-a" }

        // Levels follow while playing; session end stops everything.
        c.volume = 0.3
        c.syncOffset = -0.02
        let live = factory.sinks(for: "dev-a").last
        check(live?.volume == 0.3 && live?.syncOffset == -0.02 && proxy.volume == 0.3, "volume/trim changes reach the playing sink")
        c.forceSilent = true
        check(live?.volume == 0 && proxy.volume == 0.3, "forceSilent mutes the device but keeps the requested volume")
        await proxy.stop()
        check(factory.created.allSatisfy { $0.state == .idle }, "session end stops every sink",
              factory.created.map { "\($0.descriptor.name):\($0.state)" }.joined(separator: ", "))
        check(c.status.phase == .idle && proxy.state == .idle, "status idle after the session")
        await c.shutdown()
    }

    private func previewModel(_ name: String) -> SatelliteModel {
        let defaults = UserDefaults(suiteName: suite + "." + name)!
        defaults.removePersistentDomain(forName: suite + "." + name)
        return SatelliteModel(environment: .preview(defaults: defaults, devices: [fakeDevice("x", "Speakers", isDefault: true)]))
    }

    private func volumePolicy() {
        section("Volume policy (sender vs. this Mac)")
        let m = previewModel("volume")
        m.senderVolumeChanged(0.5)
        check(m.volume == 0.5 && m.output.volume == 0.5 && m.lastVolumeOrigin == .sender, "sender request applies")
        m.setVolume(0.8)
        check(m.volume == 0.8 && m.output.volume == 0.8 && m.lastVolumeOrigin == .local, "local change applies")
        m.senderVolumeChanged(0.3)
        check(m.volume == 0.8, "a sender request right after a local change is held off (\(SatelliteModel.userHoldSeconds) s)")
        m.setVolumeAdjusting(true)
        m.senderVolumeChanged(0.2)
        check(m.volume == 0.8, "a sender request while the slider is dragged is ignored")
        m.setVolumeAdjusting(false)
        check(m.ignoredSenderVolumes == 2, "ignored requests counted", "\(m.ignoredSenderVolumes)")
        m.settings.volume = 0.8
    }

    private func problems() {
        section("Problems (what the user is told)")
        let m = previewModel("problems")
        m.receiverPhase = .running
        check(m.problems.isEmpty, "healthy idle receiver: no problem")
        m.advertisementOverdue = true
        check(m.problems.first?.kind == .localNetwork && m.problems.first?.title == "Allow Local Network access",
              "Bonjour silent and no network evidence → asks for Local Network access", m.problems.first?.title ?? "-")
        m.localNetwork = .granted
        check(m.problems.first?.kind == .notAdvertised, "network works but registration overdue → 'not visible yet'")
        m.advertisementOverdue = false
        m.localNetwork = .denied
        check(m.problems.first?.title == "Local Network access is off", "browse refused by policy → access is off")
        m.localNetwork = .granted
        m.session = .init(senderName: "Kitchen iPad", product: nil, address: "192.168.1.5", rawName: "Kitchen iPad", startedAt: Date(), serial: 1)
        m.clockMissing = true
        check(m.problems.first?.kind == .noClock && m.problems.first?.title == "No timing from Kitchen iPad", "session without timing replies explained")
        m.clockMissing = false
        m.session = nil
        m.settings.port = 5000
        m.receiverPhase = .failed("Port 5000 is already used by another app.")
        check(m.problems.first?.kind == .portInUse, "fixed port taken → offers the automatic port")
        m.settings.port = 0
        m.receiverPhase = .running
        m.outputStatus = .init(phase: .failed("didn't respond within 6 seconds"), device: fakeDevice("u", "Scarlett 2i2 USB"))
        check(m.problems.first?.message == "Scarlett 2i2 USB didn't respond within 6 seconds. Choose another output, or reconnect it.",
              "stuck output device explained", m.problems.first?.message ?? "-")
        m.outputStatus = .init(phase: .noDevice)
        check(m.problems.first?.kind == .noOutput, "no output device explained")
    }

    private func naming() {
        section("Sender names")
        let cases: [(String, String, String?, String)] = [
            ("SyncCast/1.0", "127.0.0.1", nil, "SyncCast on this Mac"),
            ("AirPlay/550.10", "127.0.0.1", nil, "This Mac"),
            ("AirPlay/550.10", "192.168.1.20", "Alexs iPhone", "Alexs iPhone"),
            ("iTunes/12.8 (Macintosh; OS X 10.14)", "192.168.1.30", "Studio iMac", "iTunes on Studio iMac"),
            ("Kitchen iPad", "192.168.1.40", nil, "Kitchen iPad"),
            ("192.168.1.50", "192.168.1.50", nil, "192.168.1.50"),
        ]
        for (raw, address, host, expected) in cases {
            let d = SenderNaming.describe(senderName: raw, address: address, hostName: host)
            check(d.name == expected, "“\(raw)” from \(address) → “\(expected)”", d.name)
        }
    }

    private func persistence() {
        section("Settings persistence")
        let name = suite + ".persist"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        defer { defaults.removePersistentDomain(forName: name) }
        let a = SatelliteSettings(defaults: defaults)
        check(a.customName == nil && a.output == .systemDefault && a.volume == SatelliteSettings.defaultVolume && a.showInMenuBar,
              "defaults on first run")
        a.customName = "Kitchen Satellite"
        a.requirePassword = true
        a.allowTakeover = true
        a.output = .device(uid: "uid-123", name: "Desk Speakers")
        a.showVirtualDevices = true
        a.volume = 0.42
        a.syncTrimMs = -37
        a.port = 6011
        a.lastBoundPort = 51_234
        a.showInMenuBar = false
        a.selectedRemoteSender = "sender-1"
        let b = SatelliteSettings(defaults: defaults)
        check(b.customName == "Kitchen Satellite" && b.requirePassword && b.allowTakeover
              && b.output == .device(uid: "uid-123", name: "Desk Speakers") && b.showVirtualDevices && b.volume == 0.42
              && b.syncTrimMs == -37 && b.port == 6011 && b.lastBoundPort == 51_234 && !b.showInMenuBar
              && b.selectedRemoteSender == "sender-1", "every setting round-trips through UserDefaults")
    }

    // MARK: - Live

    private final class NameBox { var value = "SyncCast Satellite Test" }

    private func liveSuite() async {
        section("Live: receiver + real output (volume 0, output-only devices)")
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let provider = SafeTestDeviceProvider(requested: devices)
        let safeNames = provider.safeNames
        let nameBox = NameBox()
        var sinks: [LocalOutputSink] = []
        var unsafeAttempts: [String] = []
        var env = SatelliteEnvironment(defaults: defaults, secrets: InMemorySecretStore(), deviceProvider: provider)
        env.makeSink = { device in
            guard safeNames.contains(device.name) else {
                unsafeAttempts.append(device.name)
                return FakeSink(device: device, startDelay: 0, startFailure: "unsafe device refused by the self-test")
            }
            let s = LocalOutputSink(device: device)
            sinks.append(s)
            return s
        }
        env.forceSilentOutput = true
        env.deviceID = Self.testDeviceID
        env.computerName = { nameBox.value }
        let model = SatelliteModel(environment: env)

        model.start()
        let up = await measure(10) { model.receiverPhase == .running && model.isAdvertised }
        check(up != nil, "receiver listening and advertised", "\(model.receiverPhase) advertised=\(model.isAdvertised)")
        note("receiver up and Bonjour-confirmed after \(Self.ms(up)) on port \(model.port)")
        check(model.port != 0 && model.port != 5000, "spare port (not 5000, the usual RAOP port)", "\(model.port)")
        check(model.advertisedName == Self.testName, "test name advertised", model.advertisedName)
        let instance = "\(Self.testDeviceID)@\(Self.testName)"
        let browsed = await DNSSDCheck.browse()
        check(browsed.contains(instance), "dns-sd -B sees “\(instance)”", browsed.sorted().joined(separator: ", "))
        note("local network access as seen by the browse: \(model.localNetwork)")

        await waitUntil(5) { provider.allSafeDevices().count == safeNames.count }
        let primary = provider.allSafeDevices().first { $0.name == safeNames.first }
        let secondary = provider.allSafeDevices().first { $0.name == safeNames.dropFirst().first }
        if let primary, let secondary {
            note("test devices: \(primary.name) (pretend default) and \(secondary.name); not used: "
                 + (provider.rejected.isEmpty ? "-" : provider.rejected.joined(separator: ", ")))
            check(model.outputStatus.phase == .idle && model.outputStatus.device?.name == primary.name && sinks.isEmpty,
                  "idle: no device opened before a sender connects", "\(model.outputStatus.phase)")
        } else {
            note("SKIPPED the live output-device tests (sessions from airplay-probe and pyatv, device switch and loss): "
                 + "they need two output-only devices (built-in, USB, DisplayPort or HDMI) that are neither the current "
                 + "default output nor headphones; usable: \(safeNames.isEmpty ? "none" : safeNames.joined(separator: ", ")); "
                 + "not used: \(provider.rejected.isEmpty ? "-" : provider.rejected.joined(separator: ", ")). "
                 + "Pick two with --devices \"Name A,Name B\".")
            check(sinks.isEmpty, "no device opened before a sender connects")
        }

        if wants("live"), let primary, let secondary {
            await airplayProbeSession(model, sinks: { sinks }, primary: primary, secondary: secondary)
            await pyatvSession(model, provider: provider, sinks: { sinks }, primary: primary, secondary: secondary)
        }
        if wants("names") {
            await reAdvertising(model, nameBox: nameBox)
        }
        if wants("remote") {
            await remoteControl(model)
        }

        section("Shutdown")
        let finalInstance = "\(model.deviceID)@\(model.advertisedName)"
        let port = model.port
        let t0 = HostClock.now()
        await model.shutdown()
        note(String(format: "shutdown took %.0f ms", (HostClock.now() - t0) * 1000))
        check(model.receiver == nil && model.receiverPhase == .stopped, "receiver stopped")
        check(!Self.canConnect(port: port), "nothing listens on port \(port) any more")
        let after = await DNSSDCheck.browse()
        check(!after.contains(finalInstance) && !after.contains { $0.hasPrefix(Self.testDeviceID + "@") },
              "advertisement gone (dns-sd -B)", after.filter { $0.hasPrefix(Self.testDeviceID) }.joined(separator: ", "))
        await waitUntil(3) { sinks.allSatisfy(Self.released) }
        check(sinks.allSatisfy(Self.released), "every output sink released (\(sinks.count) opened in total)",
              sinks.map { "\($0.device.name):\($0.state)" }.joined(separator: ", "))
        for c in children { c.terminate() }
        await waitUntil(3) { self.children.allSatisfy { !$0.isRunning } }
        check(children.allSatisfy { !$0.isRunning }, "no test sender process left running")
        check(unsafeAttempts.isEmpty, "never asked to open a device outside the safe list", unsafeAttempts.joined(separator: ", "))
        check(sinks.allSatisfy { $0.volume == 0 }, "every real sink stayed at volume 0")
        defaults.removePersistentDomain(forName: suite)
    }

    private static func canConnect(port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        return rc == 0
    }

    /// The sink no longer runs IO. (Its `state` alone is not enough: LocalOutputSink's Core Audio
    /// listeners survive `stop()`, so a stopped sink can later flip to `.failed` when its device
    /// disappears.)
    private static func released(_ s: LocalOutputSink?) -> Bool {
        guard let s else { return false }
        return s.state != .playing && s.state != .connecting && s.ioThreadLoad == nil
    }

    /// True while some real sink is playing (to prove device switches leave no gap).
    private static func anyPlaying(_ sinks: [LocalOutputSink]) -> Bool { sinks.contains { $0.state == .playing } }

    private func lockedOn(_ model: SatelliteModel, _ name: String) -> Bool {
        model.output.activeDevice?.name == name && model.output.lockStatus?.isLocked == true
    }

    private func airplayProbeSession(_ model: SatelliteModel, sinks: () -> [LocalOutputSink], primary: OutputDevice, secondary: OutputDevice) async {
        section("Live: our sender (airplay-probe, digital silence)")
        model.selectOutput(.systemDefault)
        let starts = model.sessionStarts, ends = model.sessionEnds, volumeEvents = model.senderVolumeEvents
        let probe = TestSenders.airplayProbe(port: model.port, seconds: 10, volume: 0.4)
        guard spawn(probe) else { return }
        let t0 = HostClock.now()
        let sessionAt = await measure(8) { model.session != nil }
        check(sessionAt != nil, "session reaches the model", probe.output.suffix(3).joined(separator: " | "))
        check(model.session?.senderName == "SyncCast on this Mac", "sender shown as “SyncCast on this Mac”", model.session?.senderName ?? "-")
        await waitUntil(5) { model.senderVolumeEvents > volumeEvents }
        check(model.senderVolumeEvents > volumeEvents && model.lastSenderVolume != nil && model.volume == model.lastSenderVolume,
              "sender volume reaches the model and moves the slider", "events \(model.senderVolumeEvents - volumeEvents) volume \(model.volume)")
        note(String(format: "airplay-probe volume 0.40 arrived as %.3f", model.lastSenderVolume ?? -1))
        let locked = await measure(8) { self.lockedOn(model, primary.name) }
        check(locked != nil, "output sink locks on the default (\(primary.name))", model.sinkStatistics)
        note(String(format: "first lock %.0f ms after launching the sender (session %.0f ms)",
                    (HostClock.now() - t0) * 1000, (sessionAt ?? 0) * 1000))
        model.refreshStatistics()
        check(model.sinkStatistics.contains("lock ±"), "sink statistics line", model.sinkStatistics)
        check(model.receiverStatistics.hasPrefix("pkts"), "receiver statistics line", model.receiverStatistics)
        note("sink: \(model.sinkStatistics)")
        if let s = model.output.activeSink as? LocalOutputSink {
            check(s.volume == 0 && model.output.shared.volume == model.volume, "device at volume 0 (test safety), requested volume kept",
                  "device \(s.volume) requested \(model.output.shared.volume)")
        }
        model.setTrim(ms: 25)
        check((model.output.activeSink as? LocalOutputSink)?.syncOffset == 0.025, "sync trim reaches the sink's syncOffset")

        // Seamless device switch mid-stream.
        let serial = model.session?.serial
        var gaps = 0, samples = 0
        let t1 = HostClock.now()
        model.selectOutput(.device(uid: secondary.uid, name: secondary.name))
        while HostClock.now() - t1 < 8, !lockedOn(model, secondary.name) {
            samples += 1
            if !Self.anyPlaying(sinks()) { gaps += 1 }
            try? await Task.sleep(for: .milliseconds(5))
        }
        let switchTime = HostClock.now() - t1
        check(lockedOn(model, secondary.name), "switch to \(secondary.name) mid-stream re-locks", model.sinkStatistics)
        check(gaps == 0, "no moment without a playing sink during the switch", "\(gaps)/\(samples) samples")
        check(model.session?.serial == serial && model.sessionEnds == ends && model.sessionStarts == starts + 1,
              "the receiver's session continued through the switch")
        let old = sinks().last { $0.device.name == primary.name }
        await waitUntil(2) { Self.released(old) }
        check(Self.released(old), "previous device released after the switch")
        check((model.output.activeSink as? LocalOutputSink)?.syncOffset == 0.025 && (model.output.activeSink as? LocalOutputSink)?.volume == 0,
              "new sink inherits trim and (silent) volume")
        note(String(format: "device switch: re-locked on %@ in %.0f ms, %d samples, 0 gaps required (got %d)",
                    secondary.name as NSString, switchTime * 1000, samples, gaps))

        await sleep(2.5)
        model.refreshStatistics()
        note("sink on \(secondary.name) 2.5 s after the switch: \(model.sinkStatistics)")
        let code = await probe.waitForExit(timeout: 20)
        check(code == 0, "airplay-probe finished cleanly", "exit \(code.map(String.init) ?? "running") — \(probe.output.suffix(2).joined(separator: " | "))")
        await waitUntil(5) { model.session == nil }
        check(model.session == nil && model.sessionEnds == ends + 1, "session end reaches the model")
        await waitUntil(3) { sinks().allSatisfy(Self.released) && model.outputStatus.phase == .idle }
        check(sinks().allSatisfy(Self.released) && model.outputStatus.phase == .idle, "output released when the sender stops")
    }

    private func pyatvSession(_ model: SatelliteModel, provider: SafeTestDeviceProvider, sinks: () -> [LocalOutputSink],
                              primary: OutputDevice, secondary: OutputDevice) async {
        section("Live: pyatv (metadata, artwork, volume interplay, device loss)")
        guard FileManager.default.isExecutableFile(atPath: python) else {
            check(false, "pyatv python available", python)
            return
        }
        let ends = model.sessionEnds
        let child: ChildProcess
        do {
            child = try TestSenders.pyatv(python: python, workDir: workDir, port: model.port, deviceID: model.deviceID, seconds: 45,
                                          volumePercent: 50, title: "Satellite Test Title", artist: "Test Artist", album: "Test Album")
        } catch {
            check(false, "prepare pyatv", "\(error)")
            return
        }
        guard spawn(child) else { return }
        let sessionAt = await measure(20) { model.session != nil }
        check(sessionAt != nil, "pyatv session reaches the model", child.output.suffix(3).joined(separator: " | "))
        guard sessionAt != nil else { child.terminate(); return }
        note("pyatv sender shown as “\(model.session?.senderName ?? "-")” (raw “\(model.session?.rawName ?? "-")”)")
        await waitUntil(8) { model.track.title != nil && model.track.artwork != nil }
        check(model.track.title == "Satellite Test Title" && model.track.artist == "Test Artist" && model.track.album == "Test Album",
              "track title/artist/album reach the model", "\(model.track)")
        check((model.track.artwork?.size.width ?? 0) > 0, "artwork reaches the model as an image", "\(model.track.artworkData?.count ?? 0) bytes")
        check(abs(model.volume - 0.5) < 0.01 && model.lastVolumeOrigin == .sender, "pyatv's 50 % arrives as 0.50", "\(model.volume)")
        let locked = await measure(10) { self.lockedOn(model, secondary.name) }
        check(locked != nil, "plays and locks on the chosen device (\(secondary.name), persisted)", model.sinkStatistics)
        let serial = model.session?.serial

        // Device loss → fallback → recovery.
        let t1 = HostClock.now()
        provider.simulateUnplug(secondary.uid)
        let fell = await measure(8) { self.lockedOn(model, primary.name) }
        check(fell != nil, "chosen device unplugged → falls back to the default and re-locks", model.sinkStatistics)
        check(model.outputStatus.fallback == .init(wantedName: secondary.name, reason: "is disconnected"), "fallback explained in the UI state",
              "\(String(describing: model.outputStatus.fallback))")
        note(String(format: "device loss: playing on %@ again after %.0f ms", primary.name as NSString, (HostClock.now() - t1) * 1000))
        let t2 = HostClock.now()
        provider.simulateReplug(secondary.uid)
        let rec = await measure(8) { self.lockedOn(model, secondary.name) }
        check(rec != nil && model.outputStatus.fallback == nil, "device returns → taken back and re-locked", model.sinkStatistics)
        note(String(format: "recovery: re-locked on %@ %.0f ms after it returned", secondary.name as NSString, (HostClock.now() - t2) * 1000))
        check(model.session?.serial == serial && model.sessionEnds == ends, "session survived loss and recovery")

        // Volume interplay with a real sender.
        func senderSends(_ pct: Int) async -> Bool {
            let before = model.senderVolumeEvents
            child.send("volume \(pct)")
            return await waitUntil(6) { model.senderVolumeEvents > before }
        }
        model.setVolume(0.8)
        check(model.volume == 0.8 && model.lastVolumeOrigin == .local, "local change while receiving")
        await sleep(SatelliteModel.userHoldSeconds + 0.3)
        let a = await senderSends(50)
        check(a && model.volume == 0.8, "sender repeating its old 50 % does not undo the local change", "\(model.volume)")
        let b = await senderSends(20)
        check(b && abs(model.volume - 0.2) < 0.01 && model.lastVolumeOrigin == .sender, "a new sender value (20 %) wins", "\(model.volume)")
        model.setVolumeAdjusting(true)
        model.setVolume(0.6)
        let c = await senderSends(70)
        check(c && model.volume == 0.6, "sender change while the user drags is ignored", "\(model.volume)")
        model.setVolumeAdjusting(false)
        await sleep(SatelliteModel.userHoldSeconds + 0.3)
        let d = await senderSends(0)
        check(d && model.volume == 0, "sender mute applies afterwards", "\(model.volume)")
        check((model.output.activeSink as? LocalOutputSink)?.volume == 0, "device stayed at volume 0 throughout (test safety)")
        model.setTrim(ms: 40)
        check((model.output.activeSink as? LocalOutputSink)?.syncOffset == 0.040, "trim change applies while playing")

        model.refreshStatistics()
        note("sink after ~\(Int(Date().timeIntervalSince(model.session?.startedAt ?? Date()))) s of pyatv: \(model.sinkStatistics)")
        let report = model.diagnosticsReport()
        check(report.contains("pkts ") && report.contains("lock ±"),
              "diagnostics report has both statistics lines")
        note("receiver: \(model.receiverStatistics)")

        child.send("stop")
        await waitUntil(8) { model.session == nil }
        check(model.session == nil && model.track.title == nil, "pyatv stop ends the session; track cleared")
        _ = await child.waitForExit(timeout: 8)
        child.terminate()
        let errors = child.output.filter { $0.contains("\"error\"") }
        check(errors.isEmpty, "pyatv reported no errors", errors.joined(separator: " | "))
        await waitUntil(3) { sinks().allSatisfy(Self.released) }
        check(sinks().allSatisfy(Self.released), "output released after pyatv stopped")
        model.setVolume(0.75)
        model.setTrim(ms: 0)
    }

    private func reAdvertising(_ model: SatelliteModel, nameBox: NameBox) async {
        section("Restart, rename, password, collisions")
        // Restart keeps name and port.
        let port = model.port
        let starts = model.receiverStarts
        model.restartReceiver()
        await model.waitForReceiverOps()
        let up = await measure(10) { model.isAdvertised }
        check(model.receiverStarts == starts + 1 && model.port == port && up != nil, "restart re-advertises on the same port",
              "port \(model.port) (was \(port))")
        note("restart: advertised again after \(Self.ms(up))")
        var browsed = await DNSSDCheck.browse()
        check(browsed.contains("\(Self.testDeviceID)@\(Self.testName)"), "dns-sd sees it after the restart")

        // Rename.
        let renamed = "SyncCast Satellite Test Renamed"
        model.setName(renamed)
        await model.waitForReceiverOps()
        await waitUntil(10) { model.isAdvertised }
        browsed = await DNSSDCheck.browse()
        check(model.advertisedName == renamed && browsed.contains("\(Self.testDeviceID)@\(renamed)")
              && !browsed.contains("\(Self.testDeviceID)@\(Self.testName)"), "rename: new name advertised, old one gone",
              browsed.filter { $0.hasPrefix(Self.testDeviceID) }.joined(separator: ", "))

        // Password.
        model.setPassword(enabled: true, password: "pa55")
        await model.waitForReceiverOps()
        await waitUntil(10) { model.isAdvertised }
        var txt = await DNSSDCheck.lookup("\(Self.testDeviceID)@\(renamed)")
        check(model.hasPassword && txt.contains("pw=true"), "password: TXT pw=true", txt.split(separator: "\n").last.map(String.init) ?? "")
        let sessionsBefore = model.sessionStarts
        let refused = TestSenders.airplayProbe(port: model.port, seconds: 3, volume: 0.3)
        if spawn(refused) {
            let code = await refused.waitForExit(timeout: 15)
            check(code != 0 && model.sessionStarts == sessionsBefore, "a sender without the password is refused",
                  "exit \(code.map(String.init) ?? "-")")
        }
        let accepted = TestSenders.airplayProbe(port: model.port, seconds: 6, volume: 0.3, password: "pa55")
        if spawn(accepted) {
            let ok = await waitUntil(8) { model.session != nil }
            check(ok, "a sender with the password plays")
            // Deferred restart: a rename during a session waits for it to end.
            let deferredName = "SyncCast Satellite Test Deferred"
            let startsNow = model.receiverStarts
            model.setName(deferredName)
            check(model.pendingRestart && model.receiverStarts == startsNow && model.advertisedName == renamed && model.session != nil,
                  "rename during a session is deferred (session keeps playing)")
            _ = await accepted.waitForExit(timeout: 15)
            await waitUntil(5) { model.session == nil }
            await model.waitForReceiverOps()
            await waitUntil(10) { model.isAdvertised }
            check(!model.pendingRestart && model.advertisedName == deferredName && model.receiverStarts == startsNow + 1,
                  "deferred rename applied when the session ended", model.advertisedName)
        }
        model.setPassword(enabled: false, password: nil)
        await model.waitForReceiverOps()
        await waitUntil(10) { model.isAdvertised }
        txt = await DNSSDCheck.lookup("\(Self.testDeviceID)@\(model.advertisedName)")
        check(!model.hasPassword && txt.contains("pw=false"), "password off: TXT pw=false")

        // Collision with another receiver using the default (computer) name.
        let collideName = "SyncCast Satellite Collide"
        let other = RAOPReceiver(configuration: ReceiverConfiguration(name: collideName, port: 0, deviceID: "0A1B2C3D4E5F")) {
            FakeSink(device: fakeDevice("none", "none"), startDelay: 0, startFailure: "not used")
        }
        do { try other.start() } catch { check(false, "start the colliding receiver", "\(error)") }
        await waitUntil(10) { other.isAdvertised }
        let seen = await measure(10) { !model.otherSpeakers(named: collideName).isEmpty }
        check(seen != nil, "the other speaker is seen by Satellite's browse")
        nameBox.value = collideName
        model.setName("")
        await model.waitForReceiverOps()
        await waitUntil(10) { model.isAdvertised }
        check(model.advertisedName == "\(collideName) (SyncCast)" && model.autoRenamedFrom == collideName,
              "default name taken → advertised as “\(collideName) (SyncCast)”", model.advertisedName)
        browsed = await DNSSDCheck.browse()
        check(browsed.contains("\(Self.testDeviceID)@\(collideName) (SyncCast)"), "dns-sd sees the adjusted name")
        // An explicit custom name is used as typed, even when it collides; the collision is flagged.
        nameBox.value = Self.testName
        model.setName(collideName)
        await model.waitForReceiverOps()
        await waitUntil(10) { model.isAdvertised }
        await waitUntil(5) { !model.nameConflicts.isEmpty }
        check(model.advertisedName == collideName && model.nameConflicts.count == 1, "a custom name that collides is kept but flagged",
              "\(model.advertisedName) conflicts \(model.nameConflicts)")
        other.stop()
        await waitUntil(5) { model.nameConflicts.isEmpty }
        check(model.nameConflicts.isEmpty, "flag clears when the other speaker leaves")
        // The same full service name registered first by someone else: mDNSResponder renames ours,
        // and the registration callback (not a browse) tells the model.
        let dupName = "SyncCast Satellite Dup"
        let twin = RAOPReceiver(configuration: ReceiverConfiguration(name: dupName, port: 0, deviceID: Self.testDeviceID)) {
            FakeSink(device: fakeDevice("none", "none"), startDelay: 0, startFailure: "not used")
        }
        do { try twin.start() } catch { check(false, "start the twin receiver", "\(error)") }
        await waitUntil(10) { twin.isAdvertised }
        nameBox.value = Self.testName
        model.setName(dupName)
        await model.waitForReceiverOps()
        let bonjourRenamed = await measure(10) { model.registeredNameIfDifferent != nil }
        check(model.advertisedName == dupName && model.registeredNameIfDifferent?.hasPrefix(dupName + " (") == true,
              "full service name taken → shown as the name Bonjour registered", "\(model.registeredNameIfDifferent ?? "nil") after \(Self.ms(bonjourRenamed))")
        twin.stop()
        model.setName("")
        await model.waitForReceiverOps()
        await waitUntil(10) { model.isAdvertised }
        check(model.advertisedName == Self.testName, "back to the test name")
        await waitUntil(5) { model.registeredName == Self.testName }
        check(model.registeredNameIfDifferent == nil && model.registeredName == Self.testName, "registered as requested again")
    }

    private func remoteControl(_ model: SatelliteModel) async {
        section("Remote control (in-process SyncCast control server)")
        let senderName = "SyncCast Satellite Test Sender"
        let delegate = FakeSenderDelegate()
        let server = ControlServer(configuration: ControlServerConfiguration(name: senderName, storage: .inMemory()))
        server.delegate = delegate
        delegate.server = server
        do { try server.start() } catch {
            check(false, "control server starts", "\(error)")
            return
        }
        defer { server.stop() }
        let remote = model.remote
        remote.resolveEndpoint = loopbackEndpoint
        remote.setActive(true)
        let found = await measure(15) { remote.senders.contains { $0.name == senderName } }
        check(found != nil, "sender discovered over Bonjour", remote.senders.map(\.name).joined(separator: ", "))
        note("remote: sender found after \(Self.ms(found)); also visible: \(remote.senders.filter { $0.name != senderName }.map(\.name))")
        guard let endpoint = remote.senders.first(where: { $0.name == senderName }) else { remote.setActive(false); return }
        remote.select(endpoint.id)
        await waitUntil(8) { remote.connection == .needsPairing }
        check(remote.connection == .needsPairing && !remote.isPaired(endpoint.id), "unpaired sender asks for the code")
        await remote.pair(code: "000000")
        check(remote.pairingError == "That code is not correct." && remote.connection == .needsPairing,
              "wrong code is rejected with a message", remote.pairingError ?? "-")
        let t0 = HostClock.now()
        await remote.pair(code: server.pairingCode)
        let connected = await waitUntil(8) { remote.connection == .connected && remote.state?.speakers.count == 3 }
        check(connected && remote.pairingError == nil, "pairing with the right code connects and shows 3 speakers",
              "\(remote.connection) \(remote.pairingError ?? "")")
        note(String(format: "remote: paired and live after %.0f ms", (HostClock.now() - t0) * 1000))
        check(remote.isPaired(endpoint.id), "token stored (keyed by sender id \(endpoint.id))")
        check(remote.supports(RemoteCapability.speakerActive) && remote.supports(RemoteCapability.masterVolume), "capabilities read")

        remote.setSpeakerActive("kitchen", true)
        check(remote.state?.speaker("kitchen")?.isActive == true, "toggle shows immediately (local value)")
        await waitUntil(5) { delegate.speaker("kitchen")?.isActive == true }
        check(delegate.speaker("kitchen")?.state == .playing, "toggle reaches the sender")
        for step in stride(from: Float(0.5), through: 0.3, by: -0.02) { remote.setSpeakerVolume("garage", step); try? await Task.sleep(for: .milliseconds(8)) }
        await waitUntil(5) { abs((delegate.speaker("garage")?.volume ?? 0) - 0.3) < 0.011 }
        check(abs((delegate.speaker("garage")?.volume ?? 0) - 0.3) < 0.011, "speaker volume drag reaches the sender (coalesced)",
              "requested \(remote.client?.statistics.commandsRequested ?? 0) sent \(remote.client?.statistics.commandsSent ?? 0)")
        note("remote: \(remote.client?.statistics.commandsRequested ?? 0) commands requested, \(remote.client?.statistics.commandsSent ?? 0) sent")
        remote.setMasterVolume(0.55)
        await waitUntil(5) { abs(delegate.state.masterVolume - 0.55) < 0.001 }
        check(abs(delegate.state.masterVolume - 0.55) < 0.001, "master volume reaches the sender")
        await sleep(1.8)   // past the client's hold-after-ack
        delegate.state.speakers[0].volume = 0.9
        delegate.state.speakers[0].state = .failed
        delegate.state.speakers[0].failure = "Test failure"
        server.stateDidChange()
        await waitUntil(5) { remote.state?.speaker("builtin")?.volume == 0.9 }
        check(remote.state?.speaker("builtin")?.volume == 0.9 && remote.state?.speaker("builtin")?.state == .failed,
              "changes made on the sender appear live")
        delegate.state.speakers[1].state = .reconnecting
        delegate.state.speakers[1].isActive = true
        delegate.state.speakers[1].isAvailable = false
        delegate.state.speakers[2].state = .waiting
        delegate.state.speakers[2].isActive = true
        delegate.state.speakers[2].isAvailable = false
        server.stateDidChange()
        await waitUntil(5) { remote.state?.speaker("kitchen")?.state == .reconnecting && remote.state?.speaker("garage")?.state == .waiting }
        check(remote.state?.speaker("kitchen")?.state == .reconnecting && remote.state?.speaker("garage")?.state == .waiting
              && remote.state?.speaker("garage")?.isActive == true, "reconnecting / waiting speakers arrive as such (still switched on)")

        // A fresh controller (relaunch) reconnects with the stored token.
        remote.setActive(false)
        let relaunched = RemoteController(secrets: model.secrets, settings: model.settings, live: true)
        relaunched.resolveEndpoint = loopbackEndpoint
        relaunched.setActive(true)
        let again = await measure(15) { relaunched.connection == .connected && relaunched.state != nil }
        check(again != nil && relaunched.selectedID == endpoint.id, "after a relaunch it reconnects without pairing", "\(relaunched.connection)")
        await relaunched.unpair()
        await waitUntil(5) { relaunched.connection == .needsPairing }
        check(relaunched.connection == .needsPairing && !relaunched.isPaired(endpoint.id), "unpair forgets the token")
        await waitUntil(3) { server.pairedRemotes.isEmpty }
        check(server.pairedRemotes.isEmpty, "the sender revoked it too")
        relaunched.setActive(false)
    }
}
