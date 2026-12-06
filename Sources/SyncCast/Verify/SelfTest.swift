import AirPlayKit
import AppKit
import ControlKit
import CoreImage
import SyncCastCore

/// `SyncCast --selftest`: drives the real `AppModel` + `SyncEngine` against `MockBackend`
/// headlessly and exits non-zero if any check fails.
@MainActor
final class SelfTest {
    private var failures = 0
    private var passes = 0
    private let suiteName = "app.synccast.SyncCast.selftest"
    /// Mock connects and retry / poll timing run at this fraction of real time.
    private let timeScale = 0.05

    static func run() async -> Bool {
        let test = SelfTest()
        await test.runAll()
        print("\nselftest: \(test.passes) passed, \(test.failures) failed")
        return test.failures == 0
    }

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

    private func section(_ title: String) {
        print("\n\(title)")
    }

    /// Polls `condition` on the main actor until it holds or `timeout` passes.
    @discardableResult
    private func waitUntil(_ timeout: Double = 3, _ condition: () -> Bool) async -> Bool {
        let deadline = HostClock.now() + timeout
        while HostClock.now() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    private func sleep(_ seconds: Double) async {
        try? await Task.sleep(for: .seconds(seconds))
    }

    private func makeModel(_ defaults: UserDefaults, _ config: MockBackend.Configuration,
                           passwords: PasswordStore? = nil, pairing: MockPairing = MockPairing()) -> (AppModel, MockBackend) {
        let backend = MockBackend(configuration: config, pairing: pairing)
        let model = AppModel(backend: backend, prefs: Preferences(defaults: defaults), passwords: passwords ?? InMemoryPasswordStore())
        model.retryPolicy.timeScale = timeScale
        return (model, backend)
    }

    private func sink(_ backend: MockBackend, _ id: String) -> MockSink? {
        backend.createdSinks.last { $0.descriptor.id == id }
    }

    private func sinkCount(_ backend: MockBackend, _ id: String) -> Int {
        backend.createdSinks.filter { $0.descriptor.id == id }.count
    }

    private func active(_ model: AppModel) -> Set<String> { Set(model.engine.activeSinks.keys) }

    private func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 1e-6 }

    private func runAll() async {
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            check(false, "open isolated defaults suite")
            return
        }
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var config = MockBackend.Configuration.selftest
        // Long enough to switch it off mid-connect (20 s × timeScale 0.05 = 1 s).
        config.behaviorOverrides[MockBackend.slowID] = .init(connectDelay: 20, requiredDelay: 2.0)
        config.behaviorOverrides[MockBackend.satelliteID] = .init(connectDelay: 0.8, requiredDelay: MockBackend.satelliteRequiredDelay, dropAfter: 0.25)
        // Needs a password without advertising one.
        config.behaviorOverrides[MockBackend.longNameID] = .init(connectDelay: 0.8, requiredDelay: 2.0, expectedPassword: "zone2")
        let passwords = InMemoryPasswordStore()
        let (model, backend) = makeModel(defaults, config, passwords: passwords)
        let base = model.engine.baseDelay
        let allowance = model.engine.captureAllowance
        let localDelay = max(base, 0.03 + allowance)
        // Network speakers buffer what the latency preset says (default Low), not their own 2 s.
        let networkDelay = max(base, NetworkLatency.default.buffer(for: .otherAirPlay) + allowance)

        section("Discovery")
        model.start(restore: true)
        check(model.localSpeakers.count == 4, "local speakers listed immediately (virtual device hidden)", "got \(model.localSpeakers.count)")
        await waitUntil { model.speakers.count == 13 }
        check(model.speakers.count == 13, "network speakers discovered", "got \(model.speakers.count)")
        check(model.speakers.prefix(4).allSatisfy(\.isLocal) && model.speakers.first?.id == MockBackend.builtInID,
              "local devices first, default output at the top")
        check(model.speaker(id: MockBackend.virtualID) == nil, "virtual devices hidden by default")
        check(model.speakers.last?.id == MockBackend.unsupportedID, "unsupported (owner-only AirPlay 2) speaker listed last")
        check(model.retryPolicy.networkStartTimeout >= 15, "network start timeout leaves room for pairing",
              String(format: "%.0f s", model.retryPolicy.networkStartTimeout))
        check(near(model.presentationDelay, base), "idle presentation delay = base", "\(model.presentationDelay)")

        section("Source")
        model.selectSource(.systemWide)
        await waitUntil { model.sourceState == .capturing }
        check(model.sourceState == .capturing, "system-wide source capturing", "\(model.sourceState)")
        _ = model.engine.meter.takePeak()
        await sleep(0.3)
        let head = model.engine.timeline.head
        let peak = model.engine.meter.takePeak()
        check(head > Int64(MasterFormat.sampleRate * 0.2), "synthetic audio flows into the timeline", "head \(head)")
        check(max(peak.left, peak.right) > 0.01, "meter sees programme level while no speaker plays",
              String(format: "peak %.3f / %.3f", peak.left, peak.right))
        print(String(format: "    measured: timeline head %lld frames, meter peak %.1f dBFS", head,
                     20 * log10(max(peak.left, peak.right, 1e-9))))
        let sourcesBefore = backend.createdSources.count
        model.selectSource(.systemWide)
        await sleep(0.05)
        check(backend.createdSources.count == sourcesBefore && model.sourceState == .capturing,
              "re-selecting the active source keeps capturing without a restart")
        check(backend.lastMuteOriginal == false && !model.originalMuted,
              "with no speaker playing, capture starts un-muted (the user still hears the source)")
        model.muteOriginal = false
        model.muteOriginal = true
        await sleep(0.05)
        check(backend.createdSources.count == sourcesBefore && backend.muteSwitches.isEmpty,
              "toggling the setting while nothing plays neither restarts capture nor switches muting")

        guard let builtIn = model.speaker(id: MockBackend.builtInID),
              let homePod = model.speaker(id: MockBackend.homePodID),
              let failing = model.speaker(id: MockBackend.failingID),
              let slow = model.speaker(id: MockBackend.slowID),
              let studio = model.speaker(id: MockBackend.passwordID),
              let kitchen = model.speaker(id: MockBackend.expressID),
              let bluetooth = model.speaker(id: MockBackend.bluetoothID),
              let satellite = model.speaker(id: MockBackend.satelliteID),
              let hallway = model.speaker(id: MockBackend.longNameID),
              let unsupported = model.speaker(id: MockBackend.unsupportedID) else {
            check(false, "all mock speakers present")
            return
        }

        section("Activation, delay and muting")
        model.turnOn(builtIn)
        check(builtIn.phase == .connecting, "toggle shows connecting immediately")
        check(!model.originalMuted && backend.muteSwitches.isEmpty, "still un-muted while the first speaker connects")
        await waitUntil { builtIn.phase == .playing }
        check(builtIn.phase == .playing, "local speaker plays", "\(builtIn.phase)")
        check(active(model) == [MockBackend.builtInID], "engine has exactly the local sink", "\(active(model))")
        check(near(model.presentationDelay, localDelay), "local-only delay = required + capture allowance",
              "\(model.presentationDelay)")
        check(backend.muteSwitches == [true] && model.originalMuted && backend.createdSources.count == sourcesBefore,
              "first playing speaker mutes the original live (no capture restart)", "\(backend.muteSwitches)")
        let framesBefore = sink(backend, MockBackend.builtInID)?.framesPlayed ?? 0
        await sleep(0.3)
        let framesRead = (sink(backend, MockBackend.builtInID)?.framesPlayed ?? 0) - framesBefore
        check(framesRead > Int64(MasterFormat.sampleRate * 0.2), "sink pulls the timeline in real time",
              "\(framesRead) frames in 0.3 s")

        model.turnOn(homePod)
        await waitUntil { homePod.phase == .playing }
        check(homePod.phase == .playing, "network speaker plays", "\(homePod.phase)")
        let delayAtStart = sink(backend, MockBackend.homePodID)?.delayAtStart ?? -1
        check(delayAtStart >= networkDelay - 1e-6, "delay raised before the network sink started",
              String(format: "%.3f s at start", delayAtStart))
        check(near(model.presentationDelay, networkDelay) && near(model.engine.context.presentationDelay, networkDelay),
              "presentation delay = network requirement + capture allowance", "\(model.presentationDelay)")
        check(backend.muteSwitches == [true], "a second speaker does not switch muting again")
        print(String(format: "    measured: presentation delay %.0f ms idle → %.0f ms local → %.0f ms with a network speaker",
                     base * 1000, localDelay * 1000, model.presentationDelay * 1000))

        section("Failure handling")
        model.turnOn(failing)
        await waitUntil { failing.isReconnecting }
        check(failing.reconnectReason == SinkError.busy.errorDescription, "busy speaker shows the reason and keeps trying",
              "\(failing.phase)")
        // The engine removal runs in its own task right after the phase change.
        await waitUntil(1) { !self.active(model).contains(MockBackend.failingID) }
        check(!active(model).contains(MockBackend.failingID), "failed sink removed from engine", "\(active(model))")
        check(homePod.phase == .playing && builtIn.phase == .playing, "other speakers unaffected")
        check(near(model.presentationDelay, networkDelay), "delay unchanged by the failure")
        await sleep(model.retryPolicy.delay(attempt: 3, busy: false))
        check(sinkCount(backend, MockBackend.failingID) == 1, "busy is retried slowly (no retry within the normal backoff)",
              "\(sinkCount(backend, MockBackend.failingID)) attempts")
        await waitUntil(2) { self.sinkCount(backend, MockBackend.failingID) >= 2 }
        check(sinkCount(backend, MockBackend.failingID) >= 2 && failing.isReconnecting, "busy speaker retried later",
              "\(sinkCount(backend, MockBackend.failingID)) attempts")
        model.turnOff(failing)

        model.turnOn(slow)
        await sleep(0.15)
        check(slow.phase == .connecting, "slow speaker still connecting", "\(slow.phase)")
        model.turnOff(slow)
        check(slow.phase == .off, "switching off while connecting is immediate")
        await sleep(1.3)
        let slowSink = sink(backend, MockBackend.slowID)
        check(slow.phase == .off && !active(model).contains(MockBackend.slowID), "cancelled speaker never comes back",
              "phase \(slow.phase), active \(active(model))")
        check((slowSink?.stopCount ?? 0) >= 1 && slowSink?.state == .idle, "cancelled sink was stopped",
              "stops \(slowSink?.stopCount ?? -1), state \(String(describing: slowSink?.state))")

        model.turnOn(satellite)
        await waitUntil { satellite.phase == .playing }
        check(satellite.phase == .playing, "satellite plays")
        await waitUntil { satellite.isReconnecting }
        check(satellite.reconnectReason == "Connection lost", "mid-play drop shows Reconnecting with the reason", "\(satellite.phase)")
        let droppedSink = sink(backend, MockBackend.satelliteID)
        await waitUntil { !model.engine.activeSinks.values.contains { ($0 as? ManagedSink)?.inner === droppedSink } }
        check(!model.engine.activeSinks.values.contains { ($0 as? ManagedSink)?.inner === droppedSink },
              "dropped sink removed from engine")
        check(satellite.wantsTransmit, "a drop keeps the user's intent")
        await waitUntil { self.sinkCount(backend, MockBackend.satelliteID) >= 2 && satellite.phase == .playing }
        check(sinkCount(backend, MockBackend.satelliteID) >= 2, "dropped speaker reconnected by itself",
              "\(sinkCount(backend, MockBackend.satelliteID)) attempts, \(satellite.phase)")
        model.turnOff(satellite)
        let satelliteAttempts = sinkCount(backend, MockBackend.satelliteID)
        await sleep(0.5)
        check(sinkCount(backend, MockBackend.satelliteID) == satelliteAttempts && !active(model).contains(MockBackend.satelliteID),
              "switched off: no further reconnect attempts")

        section("Auto-reconnect")
        // Local device unplugged while playing, then plugged back in.
        model.turnOn(bluetooth)
        await waitUntil { bluetooth.phase == .playing }
        backend.simulateUnplug(MockBackend.bluetoothID)
        await waitUntil { bluetooth.isReconnecting }
        check(bluetooth.isReconnecting && !bluetooth.isAvailable && model.speaker(id: MockBackend.bluetoothID) != nil,
              "unplugged device: row stays, Reconnecting…", "\(bluetooth.phase)")
        check(!active(model).contains(MockBackend.bluetoothID), "unplugged sink left the engine")
        let unpluggedAttempts = sinkCount(backend, MockBackend.bluetoothID)
        await sleep(0.4)
        check(sinkCount(backend, MockBackend.bluetoothID) == unpluggedAttempts, "no attempts while the device is gone")
        let t0 = HostClock.now()
        backend.simulateAppear(MockBackend.localSpeakers.first { $0.id == MockBackend.bluetoothID }!)
        await waitUntil { bluetooth.phase == .playing }
        check(bluetooth.phase == .playing && bluetooth.isAvailable, "re-activated as soon as it reappears",
              String(format: "%.0f ms", (HostClock.now() - t0) * 1000))
        model.turnOff(bluetooth)

        // Network speaker that fails a few times before connecting: backoff grows.
        backend.flakyAttempts[MockBackend.expressID] = 3
        let createdBefore = backend.createdSinks.count
        var attemptTimes: [Double] = []
        model.turnOn(kitchen)
        while attemptTimes.count < 4 && HostClock.now() < t0 + 10 {
            let n = backend.createdSinks[createdBefore...].filter { $0.descriptor.id == MockBackend.expressID }.count
            if n > attemptTimes.count { attemptTimes.append(HostClock.now()) }
            try? await Task.sleep(for: .milliseconds(5))
        }
        await waitUntil { kitchen.phase == .playing }
        let gaps = zip(attemptTimes.dropFirst(), attemptTimes).map { $0 - $1 }
        check(kitchen.phase == .playing && attemptTimes.count == 4, "unreachable speaker retried until it connects",
              "\(attemptTimes.count) attempts, \(kitchen.phase)")
        check(gaps.count == 3 && gaps[0] < gaps[1] && gaps[1] < gaps[2], "retry backoff grows",
              gaps.map { String(format: "%.0f ms", $0 * 1000) }.joined(separator: ", "))
        print("    measured: retry gaps " + gaps.map { String(format: "%.0f ms", $0 * 1000) }.joined(separator: " → ")
              + String(format: " (policy %.0f/%.0f/%.0f ms at this time scale)", model.retryPolicy.delay(attempt: 1, busy: false) * 1000,
                       model.retryPolicy.delay(attempt: 2, busy: false) * 1000, model.retryPolicy.delay(attempt: 3, busy: false) * 1000))
        model.turnOff(kitchen)

        // Muting follows speakers: a speaker that has played holds the mute while it is away.
        let builtInInfo = MockBackend.localSpeakers.first { $0.id == MockBackend.builtInID }!
        model.turnOff(homePod)
        await waitUntil { model.playingCount == 1 }
        let switchesBefore = backend.muteSwitches.count
        backend.simulateUnplug(MockBackend.builtInID)
        await waitUntil { builtIn.isReconnecting }
        await sleep(0.3)
        check(model.originalMuted && backend.muteSwitches.count == switchesBefore,
              "the only speaker drops out (device gone) → the Mac stays muted", "\(backend.muteSwitches)")
        check(model.mutedWhileReconnecting.map(\.id) == [MockBackend.builtInID] && model.playingCount == 0,
              "…and the model can say why the Mac is silent")
        backend.simulateAppear(builtInInfo)
        await waitUntil { builtIn.phase == .playing }
        check(builtIn.phase == .playing && backend.muteSwitches.count == switchesBefore && model.originalMuted,
              "back → plays, no mute switch at all")
        backend.simulateSinkFailure(MockBackend.builtInID, .unreachable("Glitch"))
        await waitUntil { builtIn.isReconnecting }
        check(model.originalMuted, "a transient failure keeps the Mac muted")
        model.turnOff(builtIn)
        check(!model.originalMuted && backend.muteSwitches.last == false && backend.muteSwitches.count == switchesBefore + 1,
              "user switches the reconnecting speaker off → un-muted at once")
        model.turnOn(builtIn)
        await waitUntil { builtIn.phase == .playing }
        backend.simulateSinkFailure(MockBackend.builtInID, .unsupported("Unsupported stream format"))
        await waitUntil { builtIn.failureReason != nil }
        check(!model.originalMuted && backend.muteSwitches.count == switchesBefore + 3,
              "every wanted speaker failed for good → un-muted", "\(builtIn.phase), \(backend.muteSwitches)")
        model.turnOff(builtIn)
        model.turnOn(failing)
        await waitUntil { failing.isReconnecting }
        await sleep(0.2)
        check(!model.originalMuted && backend.muteSwitches.count == switchesBefore + 3,
              "a speaker that never played does not mute the Mac while it retries")
        model.turnOff(failing)
        model.muteOriginal = false
        model.turnOn(builtIn)
        await waitUntil { builtIn.phase == .playing }
        check(!model.originalMuted && backend.muteSwitches.count == switchesBefore + 3,
              "with the setting off, playing never mutes")
        model.muteOriginal = true
        check(model.originalMuted && backend.muteSwitches.last == true, "turning the setting on while playing mutes live")
        check(backend.createdSources.count == sourcesBefore, "all mute switches were live (one source the whole time)",
              "\(backend.createdSources.count - sourcesBefore) restarts")

        section("Password")
        var prompts = 0
        model.passwordPrompt = { _ in prompts += 1; return nil }
        model.turnOn(studio)
        await waitUntil { studio.phase == .off && prompts == 1 }
        check(studio.phase == .off && !studio.wantsTransmit, "cancelled password prompt leaves speaker off")
        model.passwordPrompt = { _ in prompts += 1; return PasswordReply(password: "nope", remember: false) }
        model.turnOn(studio)
        await waitUntil { studio.failureReason != nil }
        check(studio.failureReason == SinkError.authenticationFailed.errorDescription, "wrong password fails on the row (no retry)",
              "\(studio.phase)")
        check(passwords.password(for: studio.id) == nil, "rejected password is forgotten")
        model.passwordPrompt = { _ in prompts += 1; return PasswordReply(password: MockBackend.mockPassword, remember: true) }
        model.turnOn(studio)
        await waitUntil { studio.phase == .playing }
        check(studio.phase == .playing, "correct password plays", "\(studio.phase)")
        check(prompts == 3, "prompted once per attempt", "\(prompts) prompts")
        model.turnOff(studio)
        await waitUntil { studio.phase == .off }
        backend.flakyAttempts[MockBackend.passwordID] = 1
        model.turnOn(studio)
        await waitUntil { studio.phase == .playing }
        check(studio.phase == .playing && prompts == 3, "remembered password reused, also by the automatic retry")
        check(passwords.password(for: studio.id) == MockBackend.mockPassword, "a network failure does not forget the password")
        model.turnOff(studio)
        model.passwordPrompt = { _ in prompts += 1; return PasswordReply(password: "zone2", remember: false) }
        model.turnOn(hallway)
        await waitUntil { hallway.phase == .playing }
        check(hallway.phase == .playing && prompts == 4, "speaker that needs an unadvertised password: asked once, then plays",
              "\(hallway.phase), \(prompts) prompts")
        model.turnOff(hallway)

        section("Unsupported and virtual speakers")
        check(!unsupported.isActivatable && unsupported.info.unsupportedReason == SpeakerText.ownerOnly(isMac: true)
              && unsupported.detail.contains(SpeakerText.ownerOnlyTag),
              "owner-only AirPlay 2 Mac is listed (with how to fix it) but not activatable", unsupported.detail)
        let sinksBefore = backend.createdSinks.count
        model.turnOn(unsupported)
        await sleep(0.1)
        check(unsupported.phase == .off && backend.createdSinks.count == sinksBefore, "switching it on does nothing")
        model.showVirtualDevices = true
        let loopback = model.speaker(id: MockBackend.virtualID)
        check(loopback != nil && model.localSpeakers.count == 5, "setting shows virtual devices")
        if let loopback {
            model.turnOn(loopback)
            await waitUntil { loopback.phase == .playing }
            model.showVirtualDevices = false
            await waitUntil { !self.active(model).contains(MockBackend.virtualID) }
            check(loopback.phase == .off && model.speaker(id: MockBackend.virtualID) == nil
                  && !active(model).contains(MockBackend.virtualID), "hiding virtual devices switches them off")
        }

        section("Volume, sync trim, hiding")
        model.turnOn(homePod)
        await waitUntil { homePod.phase == .playing }
        model.setVolume(homePod, 0.3)
        model.setSyncOffset(homePod, 0.12)
        let homeSink = sink(backend, MockBackend.homePodID)
        check(homeSink?.volume == 0.3 && homeSink?.syncOffset == 0.12, "volume and trim reach the live sink")
        model.setSyncOffset(builtIn, 5)
        check(builtIn.syncOffset == AppModel.syncOffsetRange.upperBound, "trim is clamped", "\(builtIn.syncOffset)")
        model.setSyncOffset(builtIn, 0)
        model.setHidden(kitchen, true)
        check(!model.visibleSpeakers.contains { $0 === kitchen }, "hidden speaker leaves the list")
        model.turnOn(bluetooth)
        await waitUntil { bluetooth.phase == .playing }
        model.setHidden(bluetooth, true)
        check(bluetooth.phase == .off, "hiding a playing speaker turns it off")
        model.setHidden(bluetooth, false)

        section("Delay follows the active set")
        await waitUntil { self.near(model.presentationDelay, networkDelay) }
        model.turnOff(homePod)
        await waitUntil { self.near(model.presentationDelay, localDelay) }
        check(near(model.presentationDelay, localDelay), "delay drops back once no network speaker plays",
              "\(model.presentationDelay)")
        sink(backend, MockBackend.builtInID)?.setRequiredDelay(0.5)
        await waitUntil(2) { self.near(model.presentationDelay, 0.5 + allowance) }
        check(near(model.presentationDelay, 0.5 + allowance), "a playing sink's changed requirement is picked up",
              "\(model.presentationDelay)")
        sink(backend, MockBackend.builtInID)?.setRequiredDelay(0.03)
        await waitUntil(2) { self.near(model.presentationDelay, localDelay) }
        model.turnOn(homePod)
        await waitUntil { homePod.phase == .playing }
        check(near(model.presentationDelay, networkDelay), "and rises again with the network speaker")

        section("Effects")
        let bass = model.effects.presets.first { $0.name == "Bass Boost" }!
        model.effects.apply(bass)
        model.effects.masterVolume = 0.5
        model.effects.balance = -0.25
        check(backend.effects.eqGains == bass.gains && backend.effects.eqEnabled, "preset reaches the effect chain")
        check(backend.effects.masterVolume == 0.5 && backend.effects.balance == -0.25, "volume and balance reach the chain")
        check(model.effects.matchingPreset?.name == "Bass Boost", "preset recognised")
        model.effects.setGain(9, 3)
        check(model.effects.matchingPreset == nil, "editing a band makes it custom")
        model.effects.apply(bass)

        section("Shutdown")
        let disappearing = model.speaker(id: MockBackend.longNameID)
        backend.simulateDisappear(MockBackend.longNameID)
        check(model.speaker(id: MockBackend.longNameID) == nil && disappearing != nil, "idle speaker that vanished is removed")
        backend.simulateDisappear(MockBackend.homePodID)
        check(model.speaker(id: MockBackend.homePodID)?.isAvailable == false, "active speaker that vanished stays listed")
        backend.simulateAppear(MockBackend.networkSpeakers.first { $0.id == MockBackend.homePodID }!)
        check(model.speaker(id: MockBackend.homePodID)?.isAvailable == true, "and is available again when it returns")

        await model.shutdown()
        check(active(model).isEmpty, "no sinks left in the engine", "\(active(model))")
        await waitUntil { backend.createdSources.allSatisfy { !$0.isRunning } }
        check(backend.createdSources.allSatisfy { !$0.isRunning }, "capture stopped")
        check(backend.createdSinks.allSatisfy { $0.state != .playing && $0.state != .connecting },
              "every mock sink stopped")
        let saved = Preferences(defaults: defaults)
        check(saved.speakers[MockBackend.builtInID]?.transmitting == true && saved.speakers[MockBackend.homePodID]?.transmitting == true,
              "transmitting speakers remembered at quit")
        check(saved.speakers[MockBackend.slowID]?.transmitting != true, "switched-off speaker not remembered as on")

        section("Restore on relaunch")
        let (model2, backend2) = makeModel(defaults, .selftest)
        model2.start(restore: true)
        await waitUntil { model2.sourceState == .capturing }
        check(model2.source?.spec == .systemWide && model2.sourceState == .capturing, "source restored",
              "\(String(describing: model2.source)) \(model2.sourceState)")
        let home2 = { model2.speaker(id: MockBackend.homePodID) }
        let built2 = { model2.speaker(id: MockBackend.builtInID) }
        await waitUntil { home2()?.phase == .playing && built2()?.phase == .playing }
        check(home2()?.phase == .playing && built2()?.phase == .playing, "transmitting speakers re-activated (incl. late-discovered network one)")
        check(home2()?.volume == 0.3 && home2()?.syncOffset == 0.12, "volume and trim restored")
        let homeSink2 = sink(backend2, MockBackend.homePodID)
        check(homeSink2?.volume == 0.3 && homeSink2?.syncOffset == 0.12, "restored values applied to the new sink")
        check(model2.speaker(id: MockBackend.expressID)?.hidden == true, "hidden flag restored")
        check(model2.speaker(id: MockBackend.slowID)?.phase == .off, "speakers that were off stay off")
        check(model2.effects.matchingPreset?.name == "Bass Boost" && model2.effects.masterVolume == 0.5
              && model2.effects.balance == -0.25, "effects restored")
        check(backend2.effects.eqGains == bass.gains && backend2.effects.masterVolume == 0.5, "restored effects pushed to the chain")
        check(near(model2.presentationDelay, networkDelay), "restored delay matches the active set")
        check(model2.originalMuted && backend2.lastMuteOriginal == false && backend2.muteSwitches == [true],
              "restored capture starts un-muted and mutes once a restored speaker plays", "\(backend2.muteSwitches)")

        await remoteControl(model2, backend2, defaults)

        section("Source status, failure and permissions")
        backend2.createdSources.last?.simulateStatus(.waiting("Music is not running"))
        await waitUntil { model2.sourceState == .waiting("Music is not running") }
        check(model2.sourceState == .waiting("Music is not running"), "waiting condition shown", "\(model2.sourceState)")
        backend2.createdSources.last?.simulateStatus(.running)
        await waitUntil { model2.sourceState == .capturing }
        check(model2.sourceState == .capturing, "and cleared when audio flows")
        backend2.configuration.sourceFailsAfter = 0.2
        let music = SourceSelection(spec: .application(bundleID: "com.apple.Music"), name: "Music",
                                    appPath: "/System/Applications/Music.app")
        let sources2 = backend2.createdSources.count
        model2.selectSource(music)
        await waitUntil { backend2.createdSources.count == sources2 + 1 && model2.sourceState == .capturing }
        check(model2.recents.first == music, "application added to recents")
        check(backend2.lastMuteOriginal == true, "a new source starts muted while speakers play")
        await waitUntil { if case .failed = model2.sourceState { return true }; return false }
        check({ if case .failed = model2.sourceState { return true }; return false }(), "source failure surfaces",
              "\(model2.sourceState)")
        backend2.configuration.sourceFailsAfter = nil
        model2.retryCapture()
        await waitUntil { model2.sourceState == .capturing }
        check(model2.sourceState == .capturing, "retry recovers")

        backend2.configuration.systemAudioAuthorization = .denied
        model2.selectSource(.systemWide)
        await waitUntil { model2.sourceState == .needsPermission(.systemAudio, canAsk: false) }
        check(model2.sourceState == .needsPermission(.systemAudio, canAsk: false), "denied permission sends the user to System Settings")
        backend2.configuration.systemAudioAuthorization = .undetermined
        backend2.configuration.promptAnswer = .authorized
        let requestsBefore = backend2.authorizationRequests
        model2.selectSource(.systemWide)
        check(model2.sourceState == .requestingPermission || model2.sourceState == .needsPermission(.systemAudio, canAsk: false),
              "choosing a source with undetermined permission shows the prompt")
        await waitUntil { model2.sourceState == .capturing }
        check(model2.sourceState == .capturing && backend2.authorizationRequests == requestsBefore + 1,
              "granted permission starts capture")
        model2.selectSource(nil)
        check(model2.sourceState == .none && model2.source == nil, "stop capturing")

        let report = model2.statisticsReport()
        check(report.contains("Living Room") && report.contains("packets sent"), "statistics report lists speakers")

        await model2.shutdown()
        await waitUntil { backend2.createdSources.allSatisfy { !$0.isRunning } }
        check(active(model2).isEmpty && backend2.createdSources.allSatisfy { !$0.isRunning }, "second instance shuts down cleanly")

        section("Launch never prompts for permission")
        let prefs3 = Preferences(defaults: defaults)
        prefs3.source = .systemWide
        var config3 = MockBackend.Configuration.selftest
        config3.systemAudioAuthorization = .undetermined
        config3.promptAnswer = .denied
        let (model3, backend3) = makeModel(defaults, config3)
        model3.start(restore: true)
        await waitUntil { model3.sourceState == .needsPermission(.systemAudio, canAsk: true) }
        check(model3.sourceState == .needsPermission(.systemAudio, canAsk: true),
              "restored source with undetermined permission → call to action", "\(model3.sourceState)")
        await sleep(0.3)
        check(backend3.authorizationRequests == 0 && backend3.createdSources.isEmpty, "no prompt, no capture started")
        backend3.configuration.systemAudioAuthorization = .authorized       // the user answered the dialog
        await waitUntil { model3.sourceState == .capturing }
        check(model3.sourceState == .capturing && backend3.authorizationRequests == 0,
              "a grant made elsewhere starts capture without another click", "\(model3.sourceState)")
        await model3.shutdown()

        await wantedAcrossLaunches(defaults)
        feedbackGuardRules()
        defaults.removePersistentDomain(forName: suiteName)
        await feedbackGuardModel(defaults)
        await sourceNotesAndDelays(defaults)
        defaults.removePersistentDomain(forName: suiteName)
        await networkLatency(defaults)
        defaults.removePersistentDomain(forName: suiteName)
        await airPlay2Pairing(defaults)
        liveSpeakerRows()
        pairingCodeField()
        streamTroubleRules()
    }

    private func streamTroubleRules() {
        section("Latency hint rules (stream counters over the window)")
        let a = StreamHealth(packetsSent: 1000, packetsResent: 5, unrecovered: 0, lateFilled: 0)
        func t(_ sent: Int, resent: Int = 5, unrecovered: Int = 0, late: Int = 0, noise: Bool = false) -> AppModel.StreamTrouble? {
            AppModel.streamTrouble(from: a, to: StreamHealth(packetsSent: 1000 + sent, packetsResent: resent, unrecovered: unrecovered,
                                                              lateFilled: late, resendsAreNoise: noise))
        }
        check(t(2500) == nil && t(2500, resent: 14) == nil, "a clean stream, or a few resends: nothing")
        check(t(2500, resent: 45) == .loss && t(2500, resent: 45, noise: true) == nil,
              "a burst of resends (≥ 10 and ≥ 1 %) → packet loss; not for receivers that re-request everything")
        check(t(2500, unrecovered: 1) == .gaps && t(2500, late: 3) == .gaps && t(2500, late: 2) == nil,
              "an unrecovered packet or ≥ 3 late-filled packets → gaps")
    }

    // MARK: - Network speaker latency

    private func networkLatency(_ defaults: UserDefaults) async {
        section("Network speaker latency (presets, per-speaker buffers, who sets the delay, gap hint)")
        var config = MockBackend.Configuration.selftest
        // Asks for at least 0.75 s whatever buffer it is given (like a receiver reporting its latency).
        config.behaviorOverrides[MockBackend.longNameID] = .init(connectDelay: 0.8, requiredDelay: 2.0, minimumBuffer: 0.75)
        let (model, backend) = makeModel(defaults, config)
        let table: [(NetworkLatency, NetworkSpeakerClass, Double)] = [
            (.standard, .satellite, 0.50), (.standard, .otherAirPlay, 2.0), (.low, .satellite, 0.25),
            (.low, .otherAirPlay, 0.50), (.lowest, .satellite, 0.15), (.lowest, .otherAirPlay, 0.30)]
        check(table.allSatisfy { abs($0.0.buffer(for: $0.1) - $0.2) < 1e-9 } && model.networkLatency == .low,
              "preset table (Standard 0.50/2.0, Low 0.25/0.50, Lowest 0.15/0.30 s) and the default is Low")
        model.start(restore: false)
        await waitUntil { model.speakers.count == 13 }
        model.selectSource(.systemWide)
        await waitUntil { model.sourceState == .capturing }
        guard let office = model.speaker(id: MockBackend.satelliteID), let living = model.speaker(id: MockBackend.homePodID),
              let hallway = model.speaker(id: MockBackend.longNameID), let airpods = model.speaker(id: MockBackend.bluetoothID),
              let builtIn = model.speaker(id: MockBackend.builtInID) else {
            check(false, "mock speakers present")
            await model.shutdown()
            return
        }
        func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 1e-6 }
        func sinks(_ id: String) -> Int { self.sinkCount(backend, id) }

        // Satellite alone at Low, then every preset while it plays.
        model.turnOn(office)
        await waitUntil { office.phase == .playing }
        check(near(model.presentationDelay, 0.31) && model.delaySource?.speakerID == office.id && model.delaySource?.cause == .preset(.low)
              && sink(backend, office.id)?.networkBuffer == 0.25,
              "Satellite at Low → buffer 0.25 s, delay 0.31 s, set by it (network buffer, Low)",
              String(format: "%.0f ms, %@", model.presentationDelay * 1000, model.delaySource?.causeText ?? "-"))
        let officeSink = sink(backend, office.id)
        model.networkLatency = .lowest
        check(near(model.presentationDelay, 0.21) && officeSink?.networkBuffer == 0.15 && sinks(office.id) == 1 && office.phase == .playing,
              "Lowest while playing → 0.21 s at once, same sink (no restart)", String(format: "%.0f ms", model.presentationDelay * 1000))
        model.networkLatency = .standard
        check(near(model.presentationDelay, 0.56) && sinks(office.id) == 1 && Preferences(defaults: defaults).networkLatency == .standard,
              "Standard → 0.56 s, persisted", String(format: "%.0f ms", model.presentationDelay * 1000))

        // An AirPlay speaker joins: it sets the delay — and says so.
        model.turnOn(living)
        await waitUntil { living.phase == .playing }
        check(near(model.presentationDelay, 2.06) && model.delaySource?.speakerName == "Living Room"
              && model.delayEntries.map(\.id) == [living.id, office.id],
              "an AirPlay speaker at Standard → 2.06 s, set by Living Room (entries largest first)",
              String(format: "%.0f ms by %@", model.presentationDelay * 1000, model.delaySource?.speakerName ?? "-"))
        model.networkLatency = .low
        check(near(model.presentationDelay, 0.56) && model.delaySource?.speakerID == living.id, "Low → 0.56 s, still set by Living Room")

        // Per-speaker buffer.
        model.setNetworkBuffer(living, 1.2)
        check(near(model.presentationDelay, 1.26) && model.delaySource?.cause == .speakerSetting && sink(backend, living.id)?.networkBuffer == 1.2
              && Preferences(defaults: defaults).speakers[living.id]?.networkBuffer == 1.2,
              "own buffer 1.2 s → 1.26 s (its own setting), applied live and persisted")
        model.setNetworkBuffer(living, 5)
        let high = living.networkBufferOverride
        model.setNetworkBuffer(living, 0.01)
        check(high == 2.0 && living.networkBufferOverride == 0.10, "own buffer clamped to 0.10–2.0 s", "\(high ?? -1), \(living.networkBufferOverride ?? -1)")
        model.setNetworkBuffer(living, nil)
        check(near(model.presentationDelay, 0.56) && model.delaySource?.cause == .preset(.low) && Preferences(defaults: defaults).speakers[living.id]?.networkBuffer == nil,
              "Use Default → back to the preset")

        // A speaker that asks for more than its buffer.
        model.turnOn(hallway)
        await waitUntil { hallway.phase == .playing }
        check(near(model.presentationDelay, 0.81) && model.delaySource?.speakerID == hallway.id
              && model.delaySource?.cause == .speakerMinimum(configured: 0.5),
              "a speaker asking for 0.75 s → 0.81 s, set by it (“\(model.delaySource?.causeText ?? "-")”)")
        model.turnOff(hallway)
        model.turnOff(living)
        await waitUntil { self.near(model.presentationDelay, 0.31) }

        // Bluetooth latency dominates once the network buffers are small.
        model.networkLatency = .lowest
        model.turnOn(airpods)
        model.turnOn(builtIn)
        await waitUntil { airpods.phase == .playing && builtIn.phase == .playing }
        check(near(model.presentationDelay, 0.31) && model.delaySource?.speakerID == airpods.id
              && model.delaySource?.causeText == "Bluetooth latency",
              "Satellite at Lowest + AirPods → the AirPods' own 0.25 s sets it (“Bluetooth latency”)",
              "\(model.delaySource?.speakerName ?? "-"): \(model.delaySource?.causeText ?? "-")")
        model.turnOff(airpods)
        model.turnOff(builtIn)

        // Gap hint: Living Room loses packets below 0.4 s. Nothing changes by itself.
        model.turnOn(living)
        await waitUntil { living.phase == .playing }
        let hinted = await waitUntil(3) { living.latencyHint != nil }
        check(hinted && living.latencyHint == "Gaps at a 0.30 s buffer — try a higher latency" && office.latencyHint == nil,
              "gaps at Lowest → a quiet note on that row only", living.latencyHint ?? "no hint")
        check(model.networkLatency == .lowest && living.networkBufferOverride == nil && sink(backend, living.id)?.networkBuffer == 0.30,
              "…and nothing is changed automatically")
        model.networkLatency = .low
        check(living.latencyHint == nil, "a new latency clears the note")
        await sleep(1.5)
        check(living.latencyHint == nil && (sink(backend, living.id)?.streamHealth?.unrecovered ?? -1) > 0,
              "at Low the stream is clean: the note stays away (earlier gaps are not held against it)")
        model.setNetworkBuffer(living, 0.2)
        await waitUntil(3) { living.latencyHint != nil }
        let atOwn = living.latencyHint
        model.setNetworkBuffer(living, 2.0)
        await sleep(1.0)
        check(atOwn != nil && living.latencyHint == nil, "its own buffer counts too; at the highest buffer there is nothing to suggest")
        model.setNetworkBuffer(living, nil)
        check(model.statisticsReport().contains("network speaker latency: Low"), "statistics report names the preset and who sets the delay")
        await model.shutdown()

        // Relaunch: preset and per-speaker buffer restored, applied to the new sinks.
        Preferences(defaults: defaults).updateSpeaker(MockBackend.homePodID) { $0.networkBuffer = 0.9 }
        let (model2, backend2) = makeModel(defaults, .selftest)
        model2.start(restore: true)
        await waitUntil { model2.speaker(id: MockBackend.homePodID)?.phase == .playing }
        check(model2.networkLatency == .low && model2.speaker(id: MockBackend.homePodID)?.networkBufferOverride == 0.9
              && sink(backend2, MockBackend.homePodID)?.networkBuffer == 0.9 && near(model2.presentationDelay, 0.96),
              "relaunch: preset and per-speaker buffer restored onto the new sink (0.96 s)", String(format: "%.0f ms", model2.presentationDelay * 1000))
        await model2.shutdown()
    }

    // MARK: - AirPlay 2 pairing (mock Apple TV, owner-only Mac)

    private func airPlay2Pairing(_ defaults: UserDefaults) async {
        section("AirPlay 2 pairing (mock Apple TV that shows a code; owner-only Mac)")
        let passwords = InMemoryPasswordStore()
        let (model, backend) = makeModel(defaults, .selftest, passwords: passwords)
        let pairing = backend.pairing
        let id = MockBackend.pairingTVID
        var prompts: [PairingCodeRequest] = []
        var passwordPrompts = 0
        var answer: () -> String? = { nil }
        model.passwordPrompt = { _ in passwordPrompts += 1; return nil }
        model.pairingCodePrompt = { _, request in prompts.append(request); return answer() }
        model.start(restore: false)
        await waitUntil { model.speakers.count == 13 }
        model.selectSource(.systemWide)
        await waitUntil { model.sourceState == .capturing }
        guard let den = model.speaker(id: id), let study = model.speaker(id: MockBackend.unsupportedID) else {
            check(false, "AirPlay 2 mock speakers present")
            await model.shutdown()
            return
        }
        func sinks() -> [MockSink] { backend.createdSinks.filter { $0.descriptor.id == id } }

        check(den.isActivatable && den.info.usesAirPlay2 && den.info.isTelevision && !den.info.requiresPassword,
              "AirPlay 2 Apple TV is offered (no password sheet)")
        check(den.detail == "AirPlay 2 · Apple TV · experimental" && den.info.experimentalNote == AirPlay2Status.note,
              "…and marked experimental in its detail line and note", den.detail)
        check(!study.isActivatable && study.info.unsupportedReason?.contains("“Anyone on the Same Network”") == true,
              "owner-only Mac: not activatable, the reason says which setting to change", study.info.unsupportedReason ?? "-")
        let sinksBefore = backend.createdSinks.count
        model.turnOn(study)
        await sleep(0.1)
        check(study.phase == .off && backend.createdSinks.count == sinksBefore, "switching it on does nothing (no connection)")

        // 1. Unattended attempts (restore, reconnect, remote) never put a code on the TV.
        model.turnOn(den, mayPrompt: false)
        await waitUntil { den.isPairingNeeded }
        check(den.failureReason == SpeakerModel.pairingNeededText && pairing.codesShown(id).isEmpty && prompts.isEmpty && passwordPrompts == 0
              && sinks().allSatisfy { !$0.options.mayShowPairingCode },
              "unattended attempt → Pairing needed: no code on the TV, no prompt, no password sheet", den.phaseDescription)
        await sleep(0.3)
        check(sinks().count == 1 && !model.originalMuted, "not retried by itself, does not mute the Mac")

        // 2. Click → the TV shows a code → prompt → wrong code.
        answer = { pairing.pendingCode(id).flatMap(Int.init).map { String(format: "%04d", ($0 + 1) % 10_000) } }
        model.turnOn(den)
        await waitUntil { den.failureReason == SpeakerModel.codeRejectedText }
        let firstCode = pairing.codesShown(id).first ?? "?"
        check(den.failureReason == SpeakerModel.codeRejectedText && pairing.codesShown(id).count == 1 && prompts.count == 1
              && pairing.failedAttempts(id) == 1 && pairing.pendingCode(id) == nil,
              "click → a code on the TV → prompt; a wrong code → “\(SpeakerModel.codeRejectedText)”", den.phaseDescription)
        check(prompts.first == PairingCodeRequest(speakerName: "Den", isTelevision: true, experimentalNote: AirPlay2Status.experimentalNote,
                                                  isRetry: false, hint: "Demo: the simulated TV shows \(firstCode)."),
              "prompt: TV wording, the experimental note, the demo hint", "\(prompts.first.map { "\($0)" } ?? "none")")
        check(sinks().filter(\.options.mayShowPairingCode).count == 2 && sinks().last?.options.pairingCode != nil,
              "the click's attempts may show a code; the second one carries the typed code")
        let afterWrong = sinks().count
        await sleep(0.3)
        check(sinks().count == afterWrong && pairing.codesShown(id).count == 1 && passwords.password(for: id) == nil,
              "a wrong code is not retried by itself (the TV counts failures), nothing stored as a password")

        // 3. Click → new code → Cancel: the TV stops showing it.
        answer = { nil }
        model.turnOn(den)
        await waitUntil { den.phase == .off && prompts.count == 2 }
        check(den.phase == .off && !den.wantsTransmit && pairing.codesShown(id).count == 2 && pairing.pendingCode(id) == nil,
              "next click shows a new code; Cancel → off, the TV stops showing it")

        // 4. Click → the code expires before it is typed → a new code, asked again → plays.
        var expireFirst = true
        answer = {
            if expireFirst {
                expireFirst = false
                backend.expirePairingCode(id)
                return "0000"
            }
            return pairing.pendingCode(id)
        }
        model.turnOn(den)
        await waitUntil { den.phase == .playing }
        check(den.phase == .playing && pairing.isPaired(id) && den.hasStoredPairing && pairing.codesShown(id).count == 4
              && prompts.count == 4 && prompts.last?.isRetry == true && pairing.failedAttempts(id) == 1,
              "a code that expired before it was typed → a new code, prompt says so, then paired and playing",
              "\(den.phaseDescription); codes \(pairing.codesShown(id).count), prompts \(prompts.count)")
        check(passwords.password(for: id) == nil && sinks().last?.options.pairingCode != nil
              && sinks().dropLast().filter { $0.options.pairingCode == sinks().last?.options.pairingCode }.isEmpty,
              "the code went to exactly one sink and is stored nowhere")

        // 5. A dropout reconnects with the stored pairing: no code, no prompt.
        backend.simulateSinkFailure(id, .unreachable("Wi-Fi glitch"))
        await waitUntil { den.isReconnecting }
        await waitUntil(3) { den.phase == .playing }
        check(den.phase == .playing && pairing.codesShown(id).count == 4 && prompts.count == 4 && sinks().last?.options.mayShowPairingCode == false,
              "a dropout reconnects by itself with the stored pairing (no code, no prompt)", den.phaseDescription)

        // 5b. A reply the sender does not expect is shown on the row, never retried against the device.
        model.turnOff(den)
        backend.configuration.behaviorOverrides[id] = .init(connectDelay: 0.8, requiredDelay: 2.0, failure: MockProtocolError(), pairsWithCode: true)
        let beforeProtocol = sinks().count
        model.turnOn(den, mayPrompt: false)
        await waitUntil { den.failureReason != nil }
        await sleep(0.4)
        check(den.failureReason == MockProtocolError().errorDescription && sinks().count == beforeProtocol + 1 && !den.wantsTransmit,
              "an unexpected reply from an AirPlay 2 speaker → shown on the row, not retried by itself", den.phaseDescription)
        backend.configuration.behaviorOverrides[id] = nil
        model.turnOn(den)
        await waitUntil { den.phase == .playing }
        check(den.phase == .playing && prompts.count == 4 && pairing.codesShown(id).count == 4, "Try Again plays (already paired: no code)")

        // 5c. Pairing lost while playing (the sink's own reconnect cannot say which credential):
        // Pairing needed — no code on the TV by itself, never the password sheet.
        backend.simulateSinkFailure(id, .authenticationRequired)
        await waitUntil { den.failureReason != nil }
        await sleep(0.3)
        check(den.failureReason == SpeakerModel.pairingNeededText && pairing.codesShown(id).count == 4 && prompts.count == 4
              && passwordPrompts == 0 && !den.needsPassword,
              "pairing lost while playing → Pairing needed: no code shown by itself, no password sheet", den.phaseDescription)
        await model.shutdown()

        // 6. Relaunch: the paired TV is restored and plays without a code.
        let (model2, backend2) = makeModel(defaults, .selftest, pairing: pairing)
        model2.pairingCodePrompt = { _, request in prompts.append(request); return nil }
        model2.start(restore: true)
        await waitUntil { model2.speaker(id: id)?.phase == .playing }
        check(model2.speaker(id: id)?.phase == .playing && pairing.codesShown(id).count == 4 && prompts.count == 4,
              "relaunch: the paired TV is restored and plays without a code")
        if let den2 = model2.speaker(id: id) {
            model2.refreshStatistics()
            check(den2.hasStoredPairing && model2.statisticsReport().contains("AirPlay 2, paired"), "Advanced options know it is paired")
            model2.forgetPairing(den2)
            check(den2.phase == .off && !pairing.isPaired(id) && !den2.hasStoredPairing, "Forget Pairing: stops it and forgets the pairing")
        }
        await model2.shutdown()
        _ = backend2

        // 7. Relaunch with an unpaired TV remembered as on: Pairing needed, no code, no prompt.
        Preferences(defaults: defaults).updateSpeaker(id) { $0.transmitting = true; $0.name = "Den"; $0.kind = .airplay }
        let (model3, backend3) = makeModel(defaults, .selftest, pairing: pairing)
        var rounds: [PairingCodeRequest] = []
        model3.pairingCodePrompt = { _, request in
            rounds.append(request)
            backend3.expirePairingCode(id)          // every code times out before it is typed
            return "1111"
        }
        model3.start(restore: true)
        await waitUntil { model3.speaker(id: id)?.isPairingNeeded == true }
        check(model3.speaker(id: id)?.isPairingNeeded == true && pairing.codesShown(id).count == 4 && rounds.isEmpty
              && backend3.createdSinks.allSatisfy { !$0.options.mayShowPairingCode },
              "relaunch with an unpaired TV remembered as on → Pairing needed: no code, no prompt",
              model3.speaker(id: id)?.phaseDescription ?? "no row")

        // 8. Codes that keep expiring end after a bounded number of rounds, with no code left on the TV.
        if let den3 = model3.speaker(id: id) {
            model3.toggle(den3)
            await waitUntil { den3.failureReason == SpeakerModel.pairingUnfinishedText }
            check(den3.failureReason == SpeakerModel.pairingUnfinishedText && rounds.count == AppModel.maxPairingRounds
                  && pairing.pendingCode(id) == nil,
                  "codes that keep expiring → “\(SpeakerModel.pairingUnfinishedText)” after \(AppModel.maxPairingRounds) prompts, no code left on the TV",
                  "\(den3.phaseDescription), \(rounds.count) prompts")
        }
        await model3.shutdown()
    }

    /// `LiveBackend`'s mapping of real receivers onto rows — no network involved. The TXT records
    /// are shaped like those real receivers advertise (protocol fields verbatim; identifiers,
    /// names and keys fictional).
    private func liveSpeakerRows() {
        section("Live rows for AirPlay receivers (LiveBackend mapping of recorded TXT records)")
        let atv = AirPlayDevice(id: "AABBCCDDEE02", name: "Apple TV", hostName: "Apple-TV.local.", port: 7000,
                                txt: ["cn": "0,1,2,3", "et": "0,3,5", "sf": "0x644", "tp": "UDP", "vs": "845.6.1"],
                                airplayTXT: ["acl": "0", "features": "0x5A7FDFD5,0xBC175FDE", "flags": "0x644", "model": "AppleTV5,3",
                                             "protovers": "1.1", "srcvers": "845.6.1"], airplayPort: 7000)
        let tv = LiveBackend.speakerInfo(network: atv)
        check(tv.isActivatable && tv.usesAirPlay2 && tv.pairsWithCode && tv.isTelevision && !tv.requiresPassword && tv.icon == .appleTV
              && tv.descriptor.detail == "AirPlay 2 · Apple TV · experimental" && tv.experimentalNote == AirPlay2Status.note,
              "Apple TV (one-time code) → offered: “\(tv.descriptor.detail)”, TV wording, experimental note")
        let mbaTXT = ["cn": "0,1,2,3", "da": "true", "et": "0,3,5", "ft": "0x4A7FCFD5,0x38174FDE", "sf": "0x204", "md": "0,1,2",
                      "am": "Mac14,2", "pk": "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff",
                      "tp": "UDP", "vn": "65537", "vs": "1005.13.5", "vv": "0"]
        let mba = LiveBackend.speakerInfo(network: AirPlayDevice(id: "AABBCCDDEE03", name: "MacBook Air", hostName: "MacBook-Air.local.",
                                                                 port: 7000, txt: mbaTXT))
        check(mba.isActivatable && mba.usesAirPlay2 && !mba.isTelevision && mba.descriptor.detail == "AirPlay 2 · Mac · experimental"
              && mba.icon == .laptop, "macOS receiver (code pairing) → offered: “\(mba.descriptor.detail)”")
        let owner = LiveBackend.speakerInfo(network: AirPlayDevice(id: "AABBCCDDEE03", name: "MacBook Air", hostName: "MacBook-Air.local.",
                                                                   port: 7000, txt: mbaTXT, airplayTXT: ["act": "2"]))
        check(!owner.isActivatable && owner.unsupportedReason == SpeakerText.ownerOnly(isMac: true)
              && owner.descriptor.detail == "AirPlay 2 · Mac · \(SpeakerText.ownerOnlyTag)" && owner.experimentalNote == nil,
              "macOS receiver allowing only its owner (act=2) → not offered; says “\(owner.unsupportedReason ?? "-")”")
        let homePod = LiveBackend.speakerInfo(network: AirPlayDevice(id: "AABBCCDDEEFF", name: "Kitchen", hostName: "Kitchen.local.", port: 7000,
                                                                     txt: ["et": "0,4", "ft": "0x4A7FFFF7,0xE", "am": "AudioAccessory5,1",
                                                                           "pk": "00", "sf": "0x4", "cn": "0,1,2,3"]))
        check(homePod.isActivatable && homePod.usesAirPlay2 && !homePod.pairsWithCode && !homePod.requiresPassword && homePod.descriptor.detail == "AirPlay 2 · HomePod · experimental",
              "HomePod (transient pairing) → offered, no password, experimental", homePod.descriptor.detail)
        let locked = LiveBackend.speakerInfo(network: AirPlayDevice(id: "AABBCCDDEE00", name: "Den", hostName: "Den.local.", port: 7000,
                                                                    txt: ["et": "0,4", "ft": "0x4A7FFFF7,0xE", "am": "AudioAccessory5,1",
                                                                          "pk": "00", "sf": "0x84", "cn": "0,1,2,3"]))
        check(locked.isActivatable && locked.requiresPassword && locked.descriptor.detail.contains("Password"),
              "password-protected AirPlay 2 receiver → the password sheet (pairing password)", locked.descriptor.detail)
        let both = LiveBackend.speakerInfo(network: AirPlayDevice(id: "AABBCCDDEE01", name: "Den", hostName: "Den.local.", port: 7000,
                                                                  txt: ["et": "0,4", "ft": "0x4A7FFFF7,0xE", "am": "AudioAccessory5,1",
                                                                        "pk": "00", "sf": "0x284", "cn": "0,1,2,3"]))
        check(both.isActivatable && !both.requiresPassword && both.pairsWithCode, "code pairing wins over a password flag (no password sheet)")
        let afs = LiveBackend.speakerInfo(network: AirPlayDevice(id: "AABBCCDDEE04", name: "Mac mini", hostName: "Mac-mini.local.", port: 5000,
                                                                 txt: ["et": "0,1", "ek": "1", "ss": "16", "rast": "afs", "txtvers": "1",
                                                                       "ramach": "Mac14,3", "sr": "44100", "ch": "2", "cn": "0,1", "pw": "false"]))
        check(afs.isActivatable && !afs.usesAirPlay2 && afs.experimentalNote == nil && afs.descriptor.detail == "AirPlay · Mac",
              "classic receiver unchanged: “\(afs.descriptor.detail)”, not experimental")
        let normalized = LiveBackend.normalizedAddresses(["::ffff:192.0.2.15", "192.0.2.15", "fe80::4a1:22ff:fe33:4455%en0",
                                                          "FE80::4A1:22FF:FE33:4455", "?", ""])
        check(normalized == ["192.0.2.15", "fe80::4a1:22ff:fe33:4455"],
              "AirPlayKit addresses normalised like the process table's peers (mapped IPv4, scope, case)", "\(normalized.sorted())")
    }

    private func pairingCodeField() {
        section("Pairing-code field")
        check(DigitsOnlyFormatter.isValid("0123", maxLength: 8) && DigitsOnlyFormatter.isValid("", maxLength: 8)
              && !DigitsOnlyFormatter.isValid("12a4", maxLength: 8) && !DigitsOnlyFormatter.isValid("１２", maxLength: 8)
              && !DigitsOnlyFormatter.isValid("123456789", maxLength: 8) && !DigitsOnlyFormatter.isValid("12 4", maxLength: 8),
              "digits only (ASCII), at most 8")
    }

    // MARK: - Feedback guard: matching rules (fake process / peer / speaker tables)

    /// The tables mirror what was measured on the development Mac: Screen Sharing.app holds the
    /// TCP control connection, avconferenced receives and plays the audio over UDP, and the
    /// remote Mac is reachable on two interfaces (wired + Wi-Fi) and over IPv6.
    static let airAddresses: Set<String> = ["192.0.2.15", "198.51.100.15", "fe80::4a1:22ff:fe33:4455",
                                            "fe80::4a1:22ff:fe33:6677", "2001:db8:42::a1b2:c3d4"]
    static func screenSharing(_ peers: Set<String>) -> ProcessFact {
        ProcessFact(pid: 852, bundleID: "com.apple.ScreenSharing", isHelper: false, isAudioClient: false, addresses: peers)
    }
    static func avconferenced(_ peers: Set<String>) -> ProcessFact {
        ProcessFact(pid: 1047, bundleID: "com.apple.avconferenced", isHelper: true, isAudioClient: true, addresses: peers)
    }

    private func feedbackGuardRules() {
        section("Feedback guard rules (fake tables)")
        let ss = RemoteDesktopApp.screenSharing
        let air = GuardedSpeaker(id: "AIR", name: "MacBook Air", addresses: Self.airAddresses)
        let pasteboard = ProcessFact(pid: 48031, bundleID: ss.bundleID, isHelper: false, isAudioClient: false, addresses: [])
        func decide(_ procs: [ProcessFact], speakers: [GuardedSpeaker] = [air], apps: [RemoteDesktopApp] = [ss],
                    source: String? = nil) -> FeedbackDecision {
            FeedbackGuard.decide(speakers: speakers, apps: apps, processes: procs, sourceBundleID: source)
        }

        let d1 = decide([Self.screenSharing(["192.0.2.15"]), pasteboard, Self.avconferenced(["192.0.2.15"])])
        check(d1.links.map(\.id) == ["com.apple.ScreenSharing|AIR"] && d1.suppressed == ProcessSet(bundleIDs: [ss.bundleID], pids: [1047])
              && d1.conflicts.isEmpty,
              "Screen Sharing connected to the speaker's host → Screen Sharing and its avconferenced paused", "\(d1)")
        let d2 = decide([Self.screenSharing(["198.51.100.15"]), Self.avconferenced(["198.51.100.15"])])
        check(d2.suppressed.pids == [1047] && d2.links.count == 1,
              "multi-homed host: Screen Sharing on the Wi-Fi address, speaker reached on the wired one → still matched")
        let d3 = decide([Self.screenSharing(["fe80::4a1:22ff:fe33:4455"]), Self.avconferenced(["fe80::4a1:22ff:fe33:4455"])])
        check(d3.links.count == 1 && d3.suppressed.pids == [1047], "IPv6 link-local connection matched")
        let chrome = ProcessFact(pid: 1603, bundleID: "com.google.Chrome", isHelper: false, isAudioClient: true, addresses: ["192.0.2.15"])
        check(decide([chrome]) == FeedbackDecision() && decide([chrome, Self.avconferenced(["192.0.2.15"])]) == FeedbackDecision(),
              "a browser with a connection to that host is never paused (not a remote-desktop app)")
        check(decide([Self.screenSharing([]), Self.avconferenced(["192.0.2.15"])]) == FeedbackDecision(),
              "avconferenced talking to the host while Screen Sharing is not → nothing paused (e.g. a FaceTime call)")
        let d6 = decide([Self.screenSharing(["192.0.2.15"]), Self.avconferenced(["203.0.113.7"])])
        check(d6.suppressed == ProcessSet(bundleIDs: [ss.bundleID]) && d6.links.count == 1,
              "Screen Sharing connected, avconferenced busy with another host → only Screen Sharing itself paused")
        check(decide([Self.screenSharing(["192.168.1.20"]), Self.avconferenced(["192.168.1.20"])]) == FeedbackDecision(),
              "Screen Sharing showing a different Mac → nothing paused")
        check(decide([Self.screenSharing(["192.0.2.15"])], speakers: [GuardedSpeaker(id: "X", name: "X", addresses: [])]) == FeedbackDecision(),
              "speaker whose host is unknown → nothing matched")
        let d9 = decide([Self.screenSharing(["192.0.2.15"]), Self.avconferenced(["192.0.2.15"])], source: ss.bundleID)
        check(d9.conflicts.map(\.speakerID) == ["AIR"] && d9.suppressed.isEmpty && d9.links.isEmpty,
              "source = Screen Sharing showing the speaker's Mac → that speaker is refused, nothing paused")
        let custom = RemoteDesktopApp(bundleID: "com.example.RemoteDesk", name: "RemoteDesk")
        let d10 = decide([ProcessFact(pid: 900, bundleID: custom.bundleID, isHelper: false, isAudioClient: true,
                                      addresses: ["2001:db8:42::a1b2:c3d4"])], apps: [ss, custom])
        check(d10.suppressed == ProcessSet(bundleIDs: [custom.bundleID]) && d10.links.first?.appName == "RemoteDesk",
              "a user-added remote-desktop app connected over IPv6 → paused")
        let other = GuardedSpeaker(id: "TV", name: "Den", addresses: ["192.0.2.40"])
        let d11 = decide([Self.screenSharing(["192.0.2.15"])], speakers: [air, other])
        check(d11.links.map(\.speakerID) == ["AIR"], "two speakers, Screen Sharing shows one of them → one link")
        check(FeedbackGuard.isValidBundleID("com.example.App") && !FeedbackGuard.isValidBundleID("App")
              && !FeedbackGuard.isValidBundleID("com..x") && !FeedbackGuard.isValidBundleID("com.ex ample"),
              "bundle id validation for the settings lists")
        check(FeedbackGuard.notice(d1.links[0], problem: nil) == "Screen Sharing audio is paused: it carries MacBook Air’s sound, which is playing this stream.",
              "notice text", FeedbackGuard.notice(d1.links[0], problem: nil))
    }

    // MARK: - Feedback guard: the model's behaviour

    private func feedbackGuardModel(_ defaults: UserDefaults) async {
        section("Feedback guard in the model (mock backend)")
        var config = MockBackend.Configuration.selftest
        config.hostAddresses[MockBackend.homePodID] = Self.airAddresses
        let (model, backend) = makeModel(defaults, config)
        check(model.preventFeedback, "on by default")
        model.start(restore: false)
        await waitUntil { model.speakers.count >= 13 }
        model.selectSource(.systemWide)
        await waitUntil { model.sourceState == .capturing }
        guard let living = model.speaker(id: MockBackend.homePodID), let builtIn = model.speaker(id: MockBackend.builtInID) else {
            check(false, "speakers present")
            await model.shutdown()
            return
        }
        let linked = [Self.screenSharing(["192.0.2.15"]), Self.avconferenced(["192.0.2.15"])]
        let paused = ProcessSet(bundleIDs: ["com.apple.ScreenSharing"], pids: [1047])

        // 1. Link already present when the speaker is switched on.
        backend.configuration.processes = linked
        model.turnOn(living)
        await waitUntil { living.phase == .playing }
        let firstPause = backend.suppressions.first { $0.set == paused }?.time
        let sinkAt = model.sinkCreatedAt[living.id]
        check(living.phase == .playing && backend.currentSuppression == paused, "speaker on another host, Screen Sharing connected to it → paused",
              "\(backend.currentSuppression)")
        check(firstPause != nil && sinkAt != nil && firstPause! < sinkAt!,
              "the pause is in place before the speaker's sink even exists",
              String(format: "pause %.1f ms before the sink", ((sinkAt ?? 0) - (firstPause ?? 0)) * 1000))
        check(backend.exclusionChanges.last == paused, "…and kept out of the running capture", "\(backend.exclusionChanges)")
        check(model.feedbackLinks.map(\.speakerName) == ["Living Room"] && model.feedbackProblem == nil,
              "the notice names the app and the speaker")
        if let link = model.feedbackLink(for: living) {
            check(FeedbackGuard.bannerTitle(link, problem: nil) == "Screen Sharing is muted on this Mac"
                  && FeedbackGuard.bannerText(link, problem: nil).contains("Living Room’s sound back here")
                  && FeedbackGuard.rowMark(link, problem: nil) == "Screen Sharing muted on this Mac while this plays"
                  && model.feedbackLink(for: builtIn) == nil,
                  "banner in the source card and a mark on Living Room's row (no other row)", FeedbackGuard.rowMark(link, problem: nil))
        } else {
            check(false, "the affected speaker's row is marked")
        }
        let music = SourceSelection(spec: .application(bundleID: "com.apple.Music"), name: "Music", appPath: nil)
        model.selectSource(music)
        await waitUntil { model.sourceState == .capturing && backend.createdSources.count >= 2 }
        check(backend.sourceExclusions.last == paused && backend.currentSuppression == paused,
              "a new source starts with the exclusion (it survives source changes), the pause stays")
        model.selectSource(.systemWide)
        await waitUntil { model.sourceState == .capturing }

        // 2. Speaker off → everything back to normal by itself.
        model.turnOff(living)
        await waitUntil { backend.currentSuppression.isEmpty && model.feedbackLinks.isEmpty }
        check(backend.currentSuppression.isEmpty && model.feedbackLinks.isEmpty && backend.exclusionChanges.last == ProcessSet(),
              "speaker off → pause and exclusion lifted, notice gone")

        // 3. The connection appears while the speaker is already playing, and goes away again.
        backend.configuration.processes = []
        model.turnOn(living)
        await waitUntil { living.phase == .playing }
        await sleep(0.1)
        check(backend.currentSuppression.isEmpty, "no remote-desktop connection → nothing paused")
        let t0 = HostClock.now()
        backend.configuration.processes = linked
        await waitUntil { backend.currentSuppression == paused }
        let noticed = HostClock.now() - t0
        check(backend.currentSuppression == paused, "Screen Sharing connects later → noticed and paused",
              String(format: "%.0f ms at poll %.0f ms (×20 in real time)", noticed * 1000, model.retryPolicy.feedbackPoll * model.retryPolicy.timeScale * 1000))
        print(String(format: "    measured: late connection paused after %.0f ms (poll period %.0f ms at this time scale)", noticed * 1000,
                     model.retryPolicy.feedbackPoll * model.retryPolicy.timeScale * 1000))
        backend.configuration.processes = []
        await waitUntil { backend.currentSuppression.isEmpty }
        check(backend.currentSuppression.isEmpty && living.phase == .playing, "the connection disappears → pause lifted, speaker keeps playing")

        // 4. Setting off / on.
        backend.configuration.processes = linked
        await waitUntil { backend.currentSuppression == paused }
        model.preventFeedback = false
        await waitUntil { backend.currentSuppression.isEmpty }
        check(backend.currentSuppression.isEmpty && model.feedbackLinks.isEmpty, "Prevent feedback off → nothing paused")
        model.preventFeedback = true
        await waitUntil { backend.currentSuppression == paused }
        check(backend.currentSuppression == paused, "…and on again → paused again")
        check(Preferences(defaults: defaults).preventFeedback, "the setting is persisted")

        // 5. Cannot mute (no permission): say so.
        backend.configuration.suppressionProblem = "no permission to capture system audio"
        model.preventFeedback = false
        await waitUntil { backend.currentSuppression.isEmpty }
        model.preventFeedback = true
        await waitUntil { model.feedbackProblem != nil }
        check(model.feedbackLinks.first.map { FeedbackGuard.notice($0, problem: model.feedbackProblem) }?.contains("cannot pause") == true,
              "when the app cannot be muted the notice says so (never silent)")
        backend.configuration.suppressionProblem = nil
        model.turnOff(living)
        await waitUntil { backend.currentSuppression.isEmpty }

        // 6. Local speakers and receivers on this Mac are out of scope.
        model.turnOn(builtIn)
        await waitUntil { builtIn.phase == .playing }
        await sleep(0.1)
        check(backend.currentSuppression.isEmpty, "a local speaker never pauses anything")
        model.turnOff(builtIn)
        let thisMac = SpeakerInfo(descriptor: SinkDescriptor(id: "mock.airplay.thismac", name: "This Mac Satellite", kind: .airplay,
                                                             detail: "AirPlay · On this Mac"), icon: .satellite, isThisMac: true)
        backend.configuration.hostAddresses[thisMac.id] = Self.airAddresses
        backend.simulateAppear(thisMac)
        if let local = model.speaker(id: thisMac.id) {
            model.turnOn(local)
            await waitUntil { local.phase == .playing }
            await sleep(0.1)
            check(local.phase == .playing && backend.currentSuppression.isEmpty, "a receiver on this Mac is out of scope")
            model.turnOff(local)
        }

        // 7. The source is Screen Sharing itself, showing the speaker's Mac: refuse the speaker.
        let screenSharing = SourceSelection(spec: .application(bundleID: "com.apple.ScreenSharing"), name: "Screen Sharing", appPath: nil)
        model.turnOn(living)
        await waitUntil { living.phase == .playing && backend.currentSuppression == paused }
        model.selectSource(screenSharing)
        await waitUntil { living.failureReason != nil }
        check(living.failureReason?.hasPrefix("Screen Sharing is the source and shows Living Room") == true && !living.wantsTransmit
              && !model.engine.isActive(living.id),
              "source switched to Screen Sharing → that speaker stops with the reason on its row", living.phaseDescription)
        await waitUntil { backend.currentSuppression.isEmpty }
        check(backend.currentSuppression.isEmpty, "…and nothing stays paused")
        let sinksBefore = sinkCount(backend, living.id)
        model.turnOn(living)
        await waitUntil { living.failureReason != nil }
        check(living.failureReason != nil && sinkCount(backend, living.id) == sinksBefore,
              "switching it on again is refused before any connection is made")
        model.selectSource(.systemWide)
        await waitUntil { model.sourceState == .capturing }

        // 8. Never-capture list (System-Wide Audio only).
        check(model.addNeverCaptureApp("com.example.Noisy") && !model.addNeverCaptureApp("com.example.Noisy") && !model.addNeverCaptureApp("bad"),
              "never-capture list accepts a new bundle id once, rejects junk")
        check(backend.exclusionChanges.last?.bundleIDs.contains("com.example.Noisy") == true, "…and the running system-wide capture excludes it")
        model.selectSource(music)
        await waitUntil { backend.createdSources.count >= 1 && model.source == music && model.sourceState == .capturing }
        check(backend.sourceExclusions.last?.bundleIDs.contains("com.example.Noisy") == false, "an application source is not affected")
        model.removeNeverCaptureApp("com.example.Noisy")
        check(model.addRemoteDesktopApp("com.example.RemoteDesk") && model.remoteDesktopApps.map(\.bundleID) == ["com.apple.ScreenSharing", "com.example.RemoteDesk"]
              && Preferences(defaults: defaults).remoteDesktopApps == ["com.example.RemoteDesk"] && !model.addRemoteDesktopApp("com.apple.ScreenSharing"),
              "remote-desktop list: user additions persisted, built-in not duplicated")
        model.removeRemoteDesktopApp("com.example.RemoteDesk")
        await model.shutdown()
        check(backend.currentSuppression.isEmpty, "shutdown lifts every pause")
    }

    // MARK: - Source notes, Satellite delay

    private func sourceNotesAndDelays(_ defaults: UserDefaults) async {
        section("Web-app source note, Satellite delay")
        let (model, backend) = makeModel(defaults, .selftest)
        model.start(restore: false)
        await waitUntil { model.speakers.count >= 12 }
        let webApp = backend.runningApplications().first { $0.bundleID == MockBackend.webAppID }
        check(webApp?.audioHostName == "Google Chrome" && backend.runningApplications().first { $0.bundleID == "com.apple.Music" }?.audioHostName == nil,
              "the catalog marks a web-app shim with the browser that plays its audio")
        model.selectSource(SourceSelection(spec: .application(bundleID: MockBackend.webAppID), name: "Web Radio", appPath: nil))
        check(model.sourceAudioHost == "Google Chrome", "selected: the model knows it shares Chrome's audio")
        let menu = SourceMenuBuilder(model: model).runningApplicationsMenu(current: model.source?.spec)
        let item = menu.items.first { $0.title == "Web Radio" }
        check(item?.toolTip?.contains("everything Google Chrome plays") == true, "the source menu says so where the source is chosen", item?.toolTip ?? "no item")
        model.selectSource(SourceSelection(spec: .application(bundleID: "com.apple.Music"), name: "Music", appPath: nil))
        check(model.sourceAudioHost == nil, "an ordinary app has no such note")
        model.selectSource(.systemWide)
        await waitUntil { model.sourceState == .capturing }
        if let satellite = model.speaker(id: MockBackend.satelliteID) {
            model.turnOn(satellite)
            await waitUntil { satellite.phase == .playing }
            let want = max(model.engine.baseDelay, NetworkLatency.low.buffer(for: .satellite) + model.engine.captureAllowance)
            check(abs(model.presentationDelay - want) < 1e-6 && abs(want - 0.31) < 1e-9,
                  "a SyncCast Satellite alone at Low: 0.25 s + capture allowance = 0.31 s", String(format: "%.0f ms", model.presentationDelay * 1000))
            model.networkLatency = .standard
            check(abs(model.presentationDelay - (MockBackend.satelliteRequiredDelay + model.engine.captureAllowance)) < 1e-6
                  && abs(NetworkLatency.standard.buffer(for: .satellite) - MockBackend.satelliteRequiredDelay) < 1e-9,
                  "…and at Standard it gets AirPlayKit's own Satellite default (0.5 s)", String(format: "%.0f ms", model.presentationDelay * 1000))
        }
        await model.shutdown()
    }

    // MARK: - Wanted speakers across launches

    private func wantedAcrossLaunches(_ defaults: UserDefaults) async {
        section("Wanted speakers survive relaunch")
        // Only Kitchen and a speaker that no longer exists were on at quit; Kitchen is away.
        let prefs = Preferences(defaults: defaults)
        prefs.source = .systemWide
        for id in prefs.speakers.keys { prefs.updateSpeaker(id) { $0.transmitting = false } }
        prefs.updateSpeaker(MockBackend.expressID) { $0.transmitting = true; $0.hidden = false; $0.name = "Kitchen"; $0.kind = .airplay }
        prefs.updateSpeaker("mock.airplay.gone") { $0.transmitting = true; $0.name = "Old Porch Speaker"; $0.kind = .airplay; $0.icon = .speaker }
        var config = MockBackend.Configuration.selftest
        config.withheld = [MockBackend.expressID]
        let (model, backend) = makeModel(defaults, config)
        model.start(restore: true)
        await waitUntil { model.sourceState == .capturing && model.speakers.count >= 11 }
        guard let kitchen = model.speaker(id: MockBackend.expressID), let gone = model.speaker(id: "mock.airplay.gone") else {
            check(false, "placeholder rows for remembered speakers", model.speakers.map(\.name).joined(separator: ", "))
            await model.shutdown()
            return
        }
        check(kitchen.isWaiting && !kitchen.isAvailable && kitchen.detail == SpeakerModel.waitingText && kitchen.name == "Kitchen",
              "remembered speaker not seen yet → placeholder row", "\(kitchen.phaseDescription)")
        check(gone.isWaiting && gone.name == "Old Porch Speaker" && !gone.isLocal, "remembered name and kind shown")
        check(!model.originalMuted && backend.muteSwitches.isEmpty, "placeholders do not mute the Mac")
        check(sinkCount(backend, MockBackend.expressID) == 0, "nothing is attempted while it is away")
        await sleep(0.5)
        check(kitchen.isWaiting && model.speaker(id: MockBackend.expressID) === kitchen, "still wanted later (no give-up timer)")
        backend.simulateAppear(MockBackend.networkSpeakers.first { $0.id == MockBackend.expressID }!)
        await waitUntil { kitchen.phase == .playing }
        check(kitchen.phase == .playing && kitchen.isAvailable && model.speaker(id: MockBackend.expressID) === kitchen,
              "it appears → connects and plays (same row)", "\(kitchen.phase)")
        check(model.originalMuted && backend.muteSwitches == [true], "the first mute comes when it actually plays")
        model.toggle(gone)
        check(model.speaker(id: "mock.airplay.gone") == nil, "toggling a placeholder gives up on it (row removed)")
        check(Preferences(defaults: defaults).speakers["mock.airplay.gone"]?.transmitting == false, "…and it is no longer remembered as on")
        await model.shutdown()

        let (model2, _) = makeModel(defaults, .selftest)
        model2.start(restore: true)
        await waitUntil { model2.speaker(id: MockBackend.expressID)?.phase == .playing }
        check(model2.speaker(id: "mock.airplay.gone") == nil && model2.speaker(id: MockBackend.expressID)?.phase == .playing,
              "next launch: the given-up speaker stays gone, the wanted one plays")
        await model2.shutdown()

        section("No password sheet without a click")
        let prefs3 = Preferences(defaults: defaults)
        for id in prefs3.speakers.keys { prefs3.updateSpeaker(id) { $0.transmitting = false } }
        prefs3.updateSpeaker(MockBackend.passwordID) { $0.transmitting = true; $0.hidden = false; $0.name = "Studio"; $0.kind = .airplay }
        prefs3.updateSpeaker(MockBackend.longNameID) { $0.transmitting = true; $0.hidden = false; $0.name = "Upstairs Hallway"; $0.kind = .airplay }
        var config3 = MockBackend.Configuration.selftest
        config3.withheld = [MockBackend.longNameID]
        config3.behaviorOverrides[MockBackend.longNameID] = .init(connectDelay: 0.8, requiredDelay: 2.0, expectedPassword: "zone2")
        let (model3, backend3) = makeModel(defaults, config3)
        var prompts = 0
        model3.passwordPrompt = { _ in prompts += 1; return PasswordReply(password: MockBackend.mockPassword, remember: false) }
        model3.start(restore: true)
        await waitUntil { model3.speaker(id: MockBackend.passwordID)?.isPasswordNeeded == true }
        let studio = model3.speaker(id: MockBackend.passwordID)
        check(studio?.isPasswordNeeded == true && prompts == 0 && sinkCount(backend3, MockBackend.passwordID) == 0,
              "restored speaker needing an unknown password → Password needed: no sheet, nothing attempted", studio?.phaseDescription ?? "no row")
        backend3.simulateAppear(MockBackend.networkSpeakers.first { $0.id == MockBackend.longNameID }!)
        await waitUntil { model3.speaker(id: MockBackend.longNameID)?.isPasswordNeeded == true }
        check(model3.speaker(id: MockBackend.longNameID)?.isPasswordNeeded == true && prompts == 0,
              "a remembered speaker that turns out to need a password when it appears → Password needed, no sheet")
        await sleep(0.4)
        check(sinkCount(backend3, MockBackend.longNameID) == 1 && !model3.originalMuted,
              "not retried by itself, and it does not mute the Mac")
        if let studio { model3.toggle(studio) }      // the user clicks the lock
        await waitUntil { studio?.phase == .playing }
        check(prompts == 1 && studio?.phase == .playing, "a click on its toggle asks for the password; then it plays", "\(prompts) prompts")
        await model3.shutdown()
    }

    // MARK: - Remote control

    /// Listens on `port` the way an unrelated app would (no SO_REUSEPORT). Returns the socket or -1.
    private static func occupy(port: UInt16) -> Int32 {
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        var off: Int32 = 0, on: Int32 = 1
        setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &off, socklen_t(MemoryLayout<Int32>.size))
        // Like most servers: SO_REUSEADDR (ignores TIME_WAIT left by our own stopped listener), but
        // not SO_REUSEPORT, so a second wildcard listener on the port is refused.
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var a = sockaddr_in6()
        a.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        a.sin6_family = sa_family_t(AF_INET6)
        a.sin6_port = port.bigEndian
        a.sin6_addr = in6addr_any
        let ok = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
        } == 0 && listen(fd, 4) == 0
        if !ok { close(fd); return -1 }
        return fd
    }

    private func remoteControl(_ model: AppModel, _ backend: MockBackend, _ defaults: UserDefaults) async {
        section("Remote control (ControlKit server ↔ real ControlClient over loopback)")
        let remote = model.remote!
        remote.advertise = false
        remote.isEnabled = true
        check(remote.isRunning && remote.port != nil, "server starts when enabled", "port \(remote.port.map(String.init) ?? "-") \(remote.problem ?? "")")
        guard let port = remote.port else { return }
        check(model.prefs.remoteControlPort == port, "port remembered for bookmarks", "\(port)")
        check(remote.pairingURL?.fragment?.hasPrefix("t=") == true && remote.pageURL?.fragment == nil && remote.qrImage != nil,
              "QR URL carries a ticket; the shown page URL does not", remote.pageURL?.absoluteString ?? "-")
        if let qr = remote.qrImage, let url = remote.pairingURL {
            let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
            let decoded = (detector?.features(in: CIImage(cgImage: qr)).first as? CIQRCodeFeature)?.messageString
            check(decoded == url.absoluteString, "the settings QR code decodes to the pairing URL", "\(qr.width)×\(qr.height) px")
        }
        let client = ControlClient(endpoint: ControlEndpoint(host: "127.0.0.1", port: port), clientName: "SelfTest Remote")
        defer { client.disconnect() }
        client.connect()
        check(client.connectionState == .needsPairing, "a new remote needs pairing")
        var closedRefusal = false
        do { try await client.pair(code: remote.pairingCode) } catch ControlClient.PairingError.closed { closedRefusal = true } catch {}
        check(closedRefusal, "pairing is refused while the settings are not on screen")
        remote.setSettingsVisible(true)
        await waitUntil { remote.isPairingOpen }
        var paired = false
        do { try await client.pair(code: remote.pairingCode); paired = true } catch { print("    pair: \(error)") }
        await waitUntil { client.connectionState == .connected && client.serverState != nil }
        check(paired && client.connectionState == .connected, "pairs with the code and connects")
        await waitUntil { remote.pairedCount == 1 && remote.connectedCount == 1 }
        check(remote.pairedCount == 1 && remote.connectedCount == 1, "settings show 1 paired, 1 connected")
        // Pushes are asynchronous (coalesced ≥ 50 ms apart): wait for the remote to converge.
        let converged = await waitUntil { client.serverState?.speakers.map(\.id) == model.visibleSpeakers.map(\.id) }
        guard let state = client.serverState else { return }
        _ = converged
        let visible = model.visibleSpeakers.map(\.id)
        check(state.speakers.map(\.id) == visible, "remote lists exactly the visible speakers, in order",
              "remote \(state.speakers.map(\.name)) vs visible \(model.visibleSpeakers.map(\.name))")
        check(state.speaker(MockBackend.expressID) == nil, "hidden speaker not exposed")
        check(state.speaker(MockBackend.unsupportedID)?.isAvailable == false, "owner-only AirPlay 2 speaker exposed as unavailable")
        check(state.speaker(MockBackend.homePodID)?.state == .playing && state.speaker(MockBackend.homePodID)?.icon == SpeakerIcon.speaker.rawValue,
              "speaker state and icon mapped")
        check(state.sourceName == "System-Wide Audio" && state.sourceIcon == "system" && state.isCapturing
              && abs(state.masterVolume - model.effects.masterVolume) < 1e-6, "source and master volume mapped")
        check(Set(RemoteCapability.standard + [RemoteCapability.levels]).isSubset(of: Set(state.capabilities)),
              "capabilities include speaker on/off, volumes and the level meter", "\(state.capabilities)")

        // Commands go through the same paths as the UI.
        let t0 = HostClock.now()
        client.send(.setSpeakerActive(id: MockBackend.bluetoothID, active: true))
        await waitUntil { model.speaker(id: MockBackend.bluetoothID)?.phase == .playing }
        let applied = HostClock.now() - t0
        await waitUntil { client.serverState?.speaker(MockBackend.bluetoothID)?.state == .playing }
        let pushed = HostClock.now() - t0
        check(model.speaker(id: MockBackend.bluetoothID)?.phase == .playing && client.serverState?.speaker(MockBackend.bluetoothID)?.state == .playing,
              "remote switches a speaker on; the push comes back", String(format: "playing after %.0f ms, pushed after %.0f ms", applied * 1000, pushed * 1000))
        print(String(format: "    measured: remote command → speaker playing %.0f ms → state pushed back %.0f ms", applied * 1000, pushed * 1000))
        check(Preferences(defaults: defaults).speakers[MockBackend.bluetoothID]?.transmitting == true, "remote switch-on is persisted like a click")
        client.send(.setSpeakerVolume(id: MockBackend.homePodID, volume: 0.42))
        client.send(.setMasterVolume(0.33))
        await waitUntil { model.speaker(id: MockBackend.homePodID)?.volume == 0.42 && abs(model.effects.masterVolume - 0.33) < 1e-6 }
        check(model.speaker(id: MockBackend.homePodID)?.volume == 0.42 && sink(backend, MockBackend.homePodID)?.volume == 0.42,
              "speaker volume reaches the model and the live sink")
        check(abs(backend.effects.masterVolume - 0.33) < 1e-6, "master volume reaches the effect chain")
        if let bt = model.speaker(id: MockBackend.bluetoothID) { model.turnOff(bt) }
        await waitUntil { client.serverState?.speaker(MockBackend.bluetoothID)?.state == .off }
        check(client.serverState?.speaker(MockBackend.bluetoothID)?.state == .off, "a change made on the Mac is pushed to the remote")
        client.send(.setSpeakerActive(id: MockBackend.unsupportedID, active: true))
        await sleep(0.3)
        check(model.speaker(id: MockBackend.unsupportedID)?.phase == .off, "remote cannot switch on an unsupported speaker")
        var prompted = false
        model.passwordPrompt = { _ in prompted = true; return nil }
        model.passwords.removeAll()
        client.send(.setSpeakerActive(id: MockBackend.passwordID, active: true))
        await waitUntil { model.speaker(id: MockBackend.passwordID)?.failureReason != nil }
        check(!prompted && model.speaker(id: MockBackend.passwordID)?.isPasswordNeeded == true,
              "a remote never brings up the password sheet; the speaker waits in Password needed", "\(model.speaker(id: MockBackend.passwordID)?.phase ?? .off)")
        await waitUntil { client.serverState?.speaker(MockBackend.passwordID)?.state == .failed }
        check(client.serverState?.speaker(MockBackend.passwordID)?.failure == "Password needed — enter it on the Mac",
              "the remote is told to enter it on the Mac")
        if let studio = model.speaker(id: MockBackend.passwordID) { model.turnOff(studio) }

        // A remote never makes a pairing code appear on a TV (it could only be typed on the Mac).
        var codePrompted = false
        model.pairingCodePrompt = { _, _ in codePrompted = true; return nil }
        let tvID = MockBackend.pairingTVID
        client.send(.setSpeakerActive(id: tvID, active: true))
        await waitUntil { model.speaker(id: tvID)?.failureReason != nil }
        check(model.speaker(id: tvID)?.isPairingNeeded == true && backend.pairing.codesShown(tvID).isEmpty && !codePrompted
              && backend.createdSinks.filter { $0.descriptor.id == tvID }.allSatisfy { !$0.options.mayShowPairingCode },
              "a remote switching on an unpaired AirPlay 2 TV: no code on the TV, no prompt; it waits in Pairing needed",
              model.speaker(id: tvID)?.phaseDescription ?? "-")
        await waitUntil { client.serverState?.speaker(tvID)?.state == .failed }
        check(client.serverState?.speaker(tvID)?.failure == "Pairing needed — pair it on the Mac",
              "the remote is told to pair it on the Mac (existing failed state, no new remote state)")
        if let tv = model.speaker(id: tvID) { model.turnOff(tv) }
        model.pairingCodePrompt = nil

        // Richer states reach the remote: a speaker that played and is unplugged is "reconnecting".
        if let bt = model.speaker(id: MockBackend.bluetoothID) {
            model.turnOn(bt)
            await waitUntil { bt.phase == .playing }
            backend.simulateUnplug(MockBackend.bluetoothID)
            await waitUntil { client.serverState?.speaker(MockBackend.bluetoothID)?.state == .reconnecting }
            let r = client.serverState?.speaker(MockBackend.bluetoothID)
            check(r?.state == .reconnecting && r?.isActive == true && r?.isAvailable == false && r?.detail == "not connected",
                  "a reconnecting speaker is sent as reconnecting (active, unavailable, \"not connected\")", r.map { "\($0.state) \($0.detail)" } ?? "-")
            model.turnOff(bt)
            backend.simulateAppear(MockBackend.localSpeakers.first { $0.id == MockBackend.bluetoothID }!)
        }

        // Level stream only while subscribed.
        client.wantsLevels = true
        await waitUntil(3) { (client.levels.map { max($0.left, $0.right) } ?? 0) > 0.001 }
        let level = client.levels.map { max($0.left, $0.right) } ?? 0
        check(level > 0.001, "level stream delivers the meter while subscribed", String(format: "peak %.3f", level))
        print(String(format: "    measured: level stream peak %.1f dBFS (master volume 0.33), %d level events", 20 * log10(max(level, 1e-9)), client.statistics.levelEvents))
        client.wantsLevels = false

        // Restart: same port, same pairing.
        remote.isEnabled = false
        check(!remote.isRunning, "switching it off stops the server")
        await waitUntil { client.connectionState != .connected }
        remote.isEnabled = true
        check(remote.port == port, "restarts on the remembered port", "\(remote.port.map(String.init) ?? "-")")
        await waitUntil(8) { client.connectionState == .connected }
        check(client.connectionState == .connected, "the paired remote reconnects with its stored token")

        // The remembered port is taken: visible notice, new port remembered.
        remote.isEnabled = false
        var squatter: Int32 = -1
        let squatDeadline = HostClock.now() + 3
        while squatter < 0 && HostClock.now() < squatDeadline {       // the old listener lets go asynchronously
            squatter = Self.occupy(port: port)
            if squatter < 0 { await sleep(0.05) }
        }
        remote.isEnabled = true
        check(squatter >= 0 && remote.isRunning && remote.port != port && remote.notice != nil && model.prefs.remoteControlPort == remote.port,
              "port taken by another app → moves to a free port and says so",
              "squatter fd \(squatter), now port \(remote.port.map(String.init) ?? "-"): \(remote.notice ?? "no notice")")
        if squatter >= 0 { close(squatter) }

        // Revocation.
        remote.isEnabled = false
        model.prefs.remoteControlPort = port
        remote.isEnabled = true
        await waitUntil(8) { client.connectionState == .connected }
        remote.revokeAll()
        await waitUntil { client.connectionState == .needsPairing }
        check(client.connectionState == .needsPairing && remote.pairedCount == 0, "Revoke All Remotes: the remote must pair again")
        remote.setSettingsVisible(false)
        remote.isEnabled = false
        model.effects.masterVolume = 0.5
    }
}
