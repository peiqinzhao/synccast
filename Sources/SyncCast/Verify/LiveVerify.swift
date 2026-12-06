import AirPlayKit
import AppKit
import CaptureKit
import ControlKit
import CoreAudio
import LocalOutputKit
import SyncCastCore

/// `SyncCast --verify-live [--with-capture] [--workdir DIR] [--verbose]`
///
/// Runs the real `LiveBackend` + `AppModel` + `SyncEngine` headlessly against this Mac:
/// real device / app enumeration, real Bonjour discovery, a real `LocalOutputSink` on an
/// output-only, non-default device at volume 0 (digital silence), and a real `AirPlaySink` to a
/// private shairport-sync whose audio comes back through a pipe. The source is synthetic (no
/// process tap, no permission involved) unless `--with-capture` is given *and* this process
/// already holds the system-audio grant (run it inside the signed app via `open`). Real taps only
/// ever capture this process's own children (`LiveBackend.Hooks.processFilter`): nothing the user
/// is playing is captured or muted, and test tones are ≤ −70 dBFS.
///
/// Never touches: the default output device, virtual devices, receivers other than its own, the
/// real app's settings (its own defaults suite).
@MainActor
final class LiveVerify {
    private var failures = 0
    private var passes = 0
    private var measured: [String] = []
    private let suite = "app.synccast.SyncCast.verify"
    private let workdir: URL
    private let withCapture: Bool
    private let receiver: TestReceiver

    private var fakeAuth: CaptureAuthorization = .authorized
    private var syntheticSources: [SyntheticSource] = []
    private var backends: [LiveBackend] = []
    private var aggregate: TestAggregate?
    private var aggregateUID: String { aggregate?.uid ?? "" }

    static func run(_ arguments: [String]) async -> Bool {
        func value(_ flag: String) -> String? {
            guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
            return arguments[i + 1]
        }
        let dir = value("--workdir").map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("synccast-verify", isDirectory: true)
        // AirPlay 2 pairings made here live in the work directory, never in the user's store.
        let pairingFile = dir.appendingPathComponent("airplay-pairings.json")
        try? FileManager.default.removeItem(at: pairingFile)
        LiveBackend.isolatePairings(file: pairingFile)
        let realStore = Self.fileStamp(AirPlayFilePairingStore.defaultURL)
        let v = LiveVerify(workdir: dir, withCapture: arguments.contains("--with-capture"))
        await v.runAll()
        v.check(Self.fileStamp(AirPlayFilePairingStore.defaultURL) == realStore,
                "the user's AirPlay pairing store was not touched", AirPlayFilePairingStore.defaultURL.path)
        try? FileManager.default.removeItem(at: pairingFile)
        print("\nmeasured:")
        for line in v.measured { print("  " + line) }
        print("\nverify-live: \(v.passes) passed, \(v.failures) failed")
        return v.failures == 0
    }

    private init(workdir: URL, withCapture: Bool) {
        self.workdir = workdir
        self.withCapture = withCapture
        receiver = TestReceiver(workdir: workdir)
    }

    // MARK: - Helpers

    private func check(_ condition: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
        let d = detail()
        if condition {
            passes += 1
            print("  ✓ \(name)\(d.isEmpty ? "" : " — \(d)")")
        } else {
            failures += 1
            print("  ✗ \(name)\(d.isEmpty ? "" : " — \(d)")")
            Log.error("verify", "FAILED: \(name) \(d)")
        }
    }

    private func note(_ s: String) { print("    · \(s)") }

    /// Size and modification date of a file ("absent" if there is none).
    private static func fileStamp(_ url: URL) -> String {
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.path) else { return "absent" }
        return "\(a[.size] ?? "?") bytes, \(a[.modificationDate] ?? "?")"
    }

    private func measure(_ s: String) {
        measured.append(s)
        print("    measured: \(s)")
    }

    private func section(_ title: String) {
        print("\n\(title)")
        Log.info("verify", "== \(title)")
    }

    /// Polls on the main actor; returns the seconds it took, or nil on timeout.
    @discardableResult
    private func waitUntil(_ timeout: Double, _ condition: () -> Bool) async -> Double? {
        let start = HostClock.now()
        while HostClock.now() - start < timeout {
            if condition() { return HostClock.now() - start }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition() ? HostClock.now() - start : nil
    }

    private func sleep(_ seconds: Double) async {
        try? await Task.sleep(for: .seconds(seconds))
    }

    private func ms(_ seconds: Double?) -> String {
        guard let seconds else { return "timeout" }
        return String(format: "%.0f ms", seconds * 1000)
    }

    private func makeBackend(syntheticCapture: Bool = true) -> LiveBackend {
        let b = LiveBackend()
        b.hooks.recordSinks = true
        let me = getpid()
        b.hooks.processFilter = { ProcessInspector.isDescendant($0, of: me) }
        if syntheticCapture {
            b.hooks.makeSource = { [unowned self] _, mute in
                MainActor.assumeIsolated {
                    let s = SyntheticSource(displayName: "Synthetic test signal", muteOriginal: mute)
                    self.syntheticSources.append(s)
                    return s
                }
            }
            b.hooks.authorization = { [unowned self] _ in MainActor.assumeIsolated { self.fakeAuth } }
        }
        b.hooks.extraLocalDevices = { [unowned self] in MainActor.assumeIsolated { self.extraDevices() } }
        backends.append(b)
        return b
    }

    private func makeModel(_ backend: LiveBackend, _ defaults: UserDefaults) -> AppModel {
        AppModel(backend: backend, prefs: Preferences(defaults: defaults), passwords: InMemoryPasswordStore())
    }

    private func localSink(_ s: SpeakerModel?) -> LocalOutputSink? { s?.handle?.inner as? LocalOutputSink }
    private func airplaySink(_ s: SpeakerModel?) -> AirPlaySink? { s?.handle?.inner as? AirPlaySink }

    /// Output-only, physical, non-default devices (never the user's current output, never a
    /// device with inputs or a virtual driver).
    private func testDevices() -> [OutputDevice] {
        let inputs = Set(CaptureCatalog.inputDevices().map(\.uid))
        let usable = OutputDeviceCatalog().devices().filter { !$0.isDefaultOutput && !inputs.contains($0.uid) }
        // Built-in first: a display's audio endpoint can vanish while the display sleeps.
        let order: [OutputDevice.Transport] = [.builtIn, .usb, .displayPort, .hdmi]
        return order.flatMap { t in usable.filter { $0.transport == t } }
    }

    private func translate(_ uid: String) -> AudioObjectID? { TestAggregate.translate(uid) }
    private func createAggregate() -> Bool { aggregate?.create() ?? false }
    private func destroyAggregate() { aggregate?.destroy() }
    private func extraDevices() -> [OutputDevice] { aggregate?.outputDevices ?? [] }

    // MARK: - Run

    private func runAll() async {
        guard let defaults = UserDefaults(suiteName: suite) else { check(false, "isolated defaults"); return }
        defaults.removePersistentDomain(forName: suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            receiver.stop()
            destroyAggregate()
        }

        let realAuth = CaptureKit.CaptureAuthorization.systemAudioStatus()
        print("SyncCast live verification — pid \(getpid()), bundle \(Bundle.main.bundleIdentifier ?? "none (bare executable: TCC is attributed to the terminal)")")
        print("system-audio permission as seen by this process: \(realAuth)")

        let devices = testDevices()
        guard let mainDevice = devices.first else {
            check(false, "an output-only, non-default physical device to test on")
            return
        }
        aggregate = TestAggregate(wrapping: mainDevice)
        print("test devices: \(mainDevice.name) (sink, volume 0; also wrapped by a private aggregate for the unplug simulation)")

        // ------------------------------------------------------------------------------------
        section("Enumeration (real apps, devices and Bonjour discovery)")
        let backend = makeBackend()
        let model = makeModel(backend, defaults)
        model.start(restore: false)
        let apps = backend.runningApplications()
        let inputs = backend.inputDevices()
        check(!apps.isEmpty, "running applications enumerated", "\(apps.count) apps, \(apps.filter(\.isPlayingAudio).count) playing audio")
        note("input devices: " + inputs.map(\.name).joined(separator: ", "))
        await waitUntil(8) { model.networkSpeakers.count >= 2 }
        await sleep(1)
        for s in model.speakers {
            note(String(format: "%-8@ %-28@ %@%@%@", s.isLocal ? "local" : "network", s.name as NSString, s.detail,
                        s.isActivatable ? "" : "  [not activatable]", s.info.isThisMac ? "  [this Mac]" : ""))
        }
        let hiddenVirtual = backend.speakers.filter(\.isVirtual)
        note("hidden virtual devices: " + hiddenVirtual.map(\.descriptor.name).joined(separator: ", "))
        let firstNetwork = model.speakers.firstIndex { !$0.isLocal } ?? model.speakers.count
        check(model.speakers.prefix(firstNetwork).allSatisfy(\.isLocal) && model.speakers.dropFirst(firstNetwork).allSatisfy { !$0.isLocal },
              "local outputs first, then network speakers")
        if let defaultOut = model.localSpeakers.first(where: \.info.isDefaultOutput) {
            check(model.localSpeakers.first === defaultOut, "default output listed first", defaultOut.name)
        }
        check(!hiddenVirtual.isEmpty ? model.speakers.allSatisfy { !$0.info.isVirtual } : true,
              "virtual devices hidden by default", "\(hiddenVirtual.count) hidden")
        check(model.speaker(id: mainDevice.uid) != nil, "test device listed", mainDevice.name)
        let unsupported = model.networkSpeakers.filter { !$0.isActivatable }
        if unsupported.isEmpty {
            note("no unsupported receiver visible right now (not checked)")
        } else {
            check(unsupported.allSatisfy { !($0.info.unsupportedReason ?? "").isEmpty },
                  "unsupported receivers listed with their reason",
                  unsupported.map { "\($0.name): \($0.info.unsupportedReason ?? "-")" }.joined(separator: "; "))
            let before = backend.createdSinks.count
            for s in unsupported { model.turnOn(s) }
            await sleep(0.3)
            check(unsupported.allSatisfy { $0.phase == .off } && backend.createdSinks.count == before,
                  "switching one on is refused before any connection is attempted")
        }
        // Real AirPlay 2 receivers (Macs, Apple TVs, HomePods on the network): listed, never
        // switched on by this verification.
        let airPlay2 = model.networkSpeakers.filter { $0.info.usesAirPlay2 && $0.isActivatable }
        if airPlay2.isEmpty {
            note("no usable AirPlay 2 receiver visible right now (not checked)")
        } else {
            check(airPlay2.allSatisfy { !AirPlay2Status.isExperimental || ($0.detail.contains(AirPlay2Status.detailTag) && $0.info.experimentalNote != nil) },
                  "AirPlay 2 receivers offered and marked experimental (not switched on here)",
                  airPlay2.map { "\($0.name): \($0.detail)" }.joined(separator: "; "))
        }
        let thisMac = model.networkSpeakers.filter(\.info.isThisMac)
        if thisMac.isEmpty {
            note("no receiver on this Mac visible right now (not checked)")
        } else {
            check(thisMac.allSatisfy { $0.detail.contains("On this Mac") }, "receivers on this Mac say “On this Mac”",
                  thisMac.map { "\($0.name): \($0.detail)" }.joined(separator: "; "))
        }

        // ------------------------------------------------------------------------------------
        section("Private AirPlay receiver (shairport-sync, loopback-only mDNS, pipe output)")
        do { try receiver.start() } catch {
            check(false, "start shairport-sync", "\(error)")
            await model.shutdown()
            return
        }
        let found = await waitUntil(10) { model.networkSpeakers.contains { $0.name == self.receiver.name } }
        check(found != nil, "discovered over Bonjour like any speaker", ms(found))
        guard let rcv = model.networkSpeakers.first(where: { $0.name == receiver.name }) else {
            await model.shutdown()
            return
        }
        let rcvID = rcv.id
        note("row: \(rcv.name) — \(rcv.detail) [\(rcv.id)]")
        check(rcv.isActivatable && rcv.info.isThisMac, "classic receiver: activatable, on this Mac")

        // ------------------------------------------------------------------------------------
        section("Source (synthetic test signal — no process tap)")
        fakeAuth = .authorized
        model.selectSource(.systemWide)
        await waitUntil(3) { model.sourceState == .capturing }
        check(model.sourceState == .capturing, "capturing", "\(model.sourceState)")
        check(model.muteHistory == [false] && syntheticSources.last?.muteOriginal == false,
              "no speaker on → source runs un-muted", "\(model.muteHistory)")
        await sleep(0.3)
        check(model.engine.timeline.head > 4_410, "audio reaches the timeline", "head \(model.engine.timeline.head)")

        // ------------------------------------------------------------------------------------
        section("Local speaker: \(mainDevice.name) at volume 0")
        guard let local = model.speaker(id: mainDevice.uid) else { check(false, "local row"); return }
        model.setVolume(local, 0)
        model.turnOn(local)
        let localUp = await waitUntil(15) { local.phase == .playing }
        check(localUp != nil, "plays", "\(ms(localUp)) to playing, \(local.phase)")
        let localRequired = local.handle?.requiredDelay ?? 0
        let localDelay = max(model.engine.baseDelay, localRequired + model.engine.captureAllowance)
        await waitUntil(2) { abs(model.presentationDelay - localDelay) < 0.001 }
        check(abs(model.presentationDelay - localDelay) < 0.001 && model.presentationDelay < 0.2,
              "presentation delay = local requirement + capture allowance",
              String(format: "%.1f ms (required %.1f ms)", model.presentationDelay * 1000, localRequired * 1000))
        measure(String(format: "delay local only: %.1f ms (sink requiredDelay %.1f ms + allowance %.0f ms); start→playing %@",
                       model.presentationDelay * 1000, localRequired * 1000, model.engine.captureAllowance * 1000, ms(localUp)))
        check(model.muteHistory == [false, true] && syntheticSources.last?.muteSwitches == [true],
              "first playing speaker → source switched to muted, live", "\(model.muteHistory)")
        await sleep(3)
        if let st = localSink(local)?.lockStatus {
            check(st.isLocked && st.meanAbsErrorSeconds < 0.0005 && st.underruns == 0, "drift lock healthy",
                  localSink(local)?.statistics ?? "")
            measure(String(format: "local lock: mean |error| %.1f µs, peak %.1f µs, rate %+.1f ppm, %d callbacks, %d underruns",
                           st.meanAbsErrorSeconds * 1e6, st.peakAbsErrorSeconds * 1e6, st.ratePPM, st.callbacks, st.underruns))
        } else {
            check(false, "local lock status available")
        }

        // ------------------------------------------------------------------------------------
        section("AirPlay speaker joins")
        receiver.resetCounters()
        model.setVolume(rcv, 0.5)
        let relocksBefore = localSink(local)?.lockStatus?.relocks ?? 0
        model.turnOn(rcv)
        let rcvUp = await waitUntil(20) { rcv.phase == .playing }
        check(rcvUp != nil, "plays", "\(ms(rcvUp)) to playing, \(rcv.phase)")
        let networkDelay = max(model.engine.baseDelay, (rcv.handle?.requiredDelay ?? 2.0) + model.engine.captureAllowance)
        let presetDelay = NetworkLatency.default.buffer(for: .otherAirPlay) + model.engine.captureAllowance
        check(abs(model.presentationDelay - networkDelay) < 0.001 && abs(networkDelay - presetDelay) < 0.001,
              "delay rises to the AirPlay buffer of the latency preset (\(NetworkLatency.default.title)) + allowance",
              String(format: "%.1f ms (set by %@)", model.presentationDelay * 1000, model.delaySource?.speakerName ?? "-"))
        check(model.muteHistory == [false, true], "no extra mute switch for the second speaker")
        await sleep(4.5)
        if let st = airplaySink(rcv)?.streamStatistics {
            check(st.packetsSent > 300 && st.lockedToTimeline, "AirPlay stream healthy", airplaySink(rcv)?.statistics ?? "")
            measure("AirPlay: \(airplaySink(rcv)?.statistics ?? "")")
        } else {
            check(false, "AirPlay statistics available")
        }
        let pcm = receiver.pcm
        check(pcm.nonSilentFrames > 22_050, "programme audio arrives at the receiver",
              String(format: "%d non-silent frames of %d, RMS %.1f dBFS", pcm.nonSilentFrames, pcm.frames, pcm.rmsDBFS))
        if let st = localSink(local)?.lockStatus {
            check(st.relocks > relocksBefore && st.isLocked, "local speaker re-locked to the new delay",
                  "relocks \(relocksBefore) → \(st.relocks); \(localSink(local)?.statistics ?? "")")
        }
        measure(String(format: "delay with AirPlay: %.1f ms; AirPlay start→playing %@; receiver got %.2f s of programme (RMS %.1f dBFS)",
                       model.presentationDelay * 1000, ms(rcvUp), Double(pcm.nonSilentFrames) / 44_100, pcm.rmsDBFS))

        // ------------------------------------------------------------------------------------
        section("AirPlay speaker leaves")
        model.turnOff(rcv)
        let back = await waitUntil(3) { abs(model.presentationDelay - localDelay) < 0.001 }
        check(back != nil, "delay back to local-only", String(format: "%.1f ms after %@", model.presentationDelay * 1000, ms(back)))
        await sleep(2.5)
        if let st = localSink(local)?.lockStatus {
            check(st.isLocked && st.meanAbsErrorSeconds < 0.0005, "local speaker locked again", localSink(local)?.statistics ?? "")
        }
        check(model.muteHistory == [false, true], "still muted (local speaker plays)")

        // ------------------------------------------------------------------------------------
        section("Muting follows speakers; AirPlay receiver crashes and comes back")
        model.turnOff(local)
        await waitUntil(1) { !model.originalMuted }
        check(!model.originalMuted && model.muteHistory.last == false, "last speaker off → un-muted", "\(model.muteHistory)")
        model.turnOn(rcv)
        await waitUntil(20) { rcv.phase == .playing }
        check(rcv.phase == .playing && model.originalMuted, "AirPlay alone playing → muted", "\(rcv.phase)")
        await sleep(2)
        receiver.kill()
        let killedAt = HostClock.now()
        let dropped = await waitUntil(20) { rcv.isReconnecting }
        check(dropped != nil, "crash detected → Reconnecting…", "\(ms(dropped)): \(rcv.phase)")
        let switchesAtCrash = model.muteHistory.count
        await waitUntil(8) { !rcv.isAvailable }
        check(model.originalMuted && model.muteHistory.count == switchesAtCrash
              && model.mutedWhileReconnecting.map(\.id) == [rcvID],
              "the only speaker (it played) is away → the Mac stays muted, and the model says why", "\(model.muteHistory)")
        note("after crash: \(rcv.phaseDescription), available \(rcv.isAvailable), sink \(airplaySink(rcv)?.state.description ?? "none")")
        await sleep(2)
        receiver.resetCounters()
        do { try receiver.start() } catch { check(false, "restart shairport-sync", "\(error)") }
        let restartedAt = HostClock.now()
        let recovered = await waitUntil(30) { rcv.phase == .playing }
        check(recovered != nil, "back on its own once the receiver reappears",
              "\(ms(recovered)) after restart (\(String(format: "%.1f s", HostClock.now() - killedAt)) after the crash)")
        check(model.speaker(id: rcvID) === rcv && model.speakers.filter { $0.name == receiver.name }.count == 1,
              "same row (same device id after restart)")
        check(model.originalMuted && model.muteHistory.count == switchesAtCrash, "playing again: muted throughout, no switch",
              "\(model.muteHistory)")
        await sleep(3.5)
        check(receiver.pcm.nonSilentFrames > 0, "audio flows again", "\(receiver.pcm.nonSilentFrames) non-silent frames")
        measure(String(format: "AirPlay crash → Reconnecting %@; restart → playing %@", ms(dropped), ms(recovered)))
        _ = restartedAt

        // ------------------------------------------------------------------------------------
        section("Local device unplugged and plugged back in (private aggregate around \(mainDevice.name))")
        if createAggregate() {
            let appeared = await waitUntil(3) { model.speaker(id: self.aggregateUID) != nil }
            if appeared == nil {
                note("device-list notification did not arrive within 3 s; refreshing explicitly")
                backend.refreshLocalDevices()
            }
            if let dev = model.speaker(id: aggregateUID) {
                model.setVolume(dev, 0)
                model.turnOn(dev)
                await waitUntil(15) { dev.phase == .playing }
                check(dev.phase == .playing, "plays", "\(dev.phase)")
                await sleep(1)
                destroyAggregate()
                let lost = await waitUntil(6) { dev.isReconnecting }
                let gone = await waitUntil(4) { !dev.isAvailable }
                check(lost != nil && gone != nil, "unplug → Reconnecting…, row kept as unavailable",
                      "\(ms(lost)) / \(ms(gone)): \(dev.phaseDescription)")
                await sleep(1)
                _ = createAggregate()
                let replug = await waitUntil(15) { dev.phase == .playing }
                check(replug != nil && dev.isAvailable, "plugged back in → plays again", "\(ms(replug))")
                measure("local unplug → Reconnecting \(ms(lost)); replug → playing \(ms(replug))")
                model.turnOff(dev)
                await sleep(0.5)
                let devSinks = backend.createdSinks.filter { $0.id == aggregateUID }.map(\.sink)
                check(devSinks.allSatisfy { $0.state == .idle }, "its sinks are idle after switching off",
                      devSinks.map { "\($0.state)" }.joined(separator: ", "))
                destroyAggregate()
                await waitUntil(3) { model.speaker(id: self.aggregateUID) == nil }
                check(model.speaker(id: aggregateUID) == nil, "switched off + gone → row removed")
            } else {
                check(false, "aggregate device listed")
                destroyAggregate()
            }
        } else {
            check(false, "create a private aggregate device")
        }

        // ------------------------------------------------------------------------------------
        section("Persistence and restore")
        model.turnOn(local)
        await waitUntil(15) { local.phase == .playing && rcv.phase == .playing }
        model.setVolume(rcv, 0.6)
        model.setSyncOffset(rcv, 0.02)
        check(local.phase == .playing && rcv.phase == .playing, "two speakers playing before quit")
        let sinks1 = backend.createdSinks.map(\.sink)
        let quitStart = HostClock.now()
        await model.shutdown()
        let quitTime = HostClock.now() - quitStart
        check(model.engine.activeSinks.isEmpty, "engine empty after shutdown", String(format: "shutdown took %.0f ms", quitTime * 1000))
        await waitUntil(3) { sinks1.allSatisfy { $0.state == .idle } }
        check(sinks1.allSatisfy { $0.state == .idle }, "every kit sink idle", sinks1.map { "\($0.descriptor.name): \($0.state)" }.joined(separator: ", "))
        await waitUntil(3) { self.syntheticSources.allSatisfy { !$0.isRunning } }
        check(syntheticSources.allSatisfy { !$0.isRunning }, "source stopped")
        let saved = Preferences(defaults: defaults)
        check(saved.speakers[mainDevice.uid]?.transmitting == true && saved.speakers[rcvID]?.transmitting == true
              && saved.source?.spec == .systemWide, "source and transmitting speakers remembered")

        // The receiver is away at the next launch: its row is a placeholder until it appears.
        receiver.stop()
        await sleep(1)
        let backend2 = makeBackend()
        let model2 = makeModel(backend2, defaults)
        model2.start(restore: true)
        await waitUntil(15) { model2.sourceState == .capturing && model2.speaker(id: mainDevice.uid)?.phase == .playing }
        await sleep(1.5)
        let placeholder = model2.speaker(id: rcvID)
        check(placeholder?.isWaiting == true && placeholder?.isAvailable == false && placeholder?.name == receiver.name
              && placeholder?.detail == SpeakerModel.waitingText,
              "relaunch: local speaker plays, the away receiver is a placeholder row", placeholder?.phaseDescription ?? "no row")
        check(backend2.createdSinks.filter { $0.id == rcvID }.isEmpty, "nothing is attempted while it is away")
        receiver.resetCounters()
        do { try receiver.start() } catch { check(false, "restart shairport-sync", "\(error)") }
        let restored = await waitUntil(20) { model2.speaker(id: rcvID)?.phase == .playing }
        check(restored != nil && model2.speaker(id: rcvID) === placeholder, "it appears → connects (same row)", ms(restored))
        let rcv2 = model2.speaker(id: rcvID)
        check(rcv2?.volume == 0.6 && rcv2?.syncOffset == 0.02 && airplaySink(rcv2)?.syncOffset == 0.02,
              "per-speaker volume and trim restored onto the new sink")
        check(abs(model2.presentationDelay - networkDelay) < 0.001 && model2.originalMuted, "restored delay and muting",
              String(format: "%.1f ms, muted %@", model2.presentationDelay * 1000, model2.originalMuted ? "yes" : "no"))
        measure(String(format: "relaunch with the receiver away → placeholder; receiver back → playing in %@; shutdown %.0f ms",
                       ms(restored), quitTime * 1000))
        await remotePass(model2, local: mainDevice.uid)
        await model2.shutdown()

        fakeAuth = .undetermined
        let sourcesBefore = syntheticSources.count
        let backend3 = makeBackend()
        let model3 = makeModel(backend3, defaults)
        model3.start(restore: true)
        await waitUntil(3) { model3.sourceState == .needsPermission(.systemAudio, canAsk: true) }
        check(model3.sourceState == .needsPermission(.systemAudio, canAsk: true),
              "restore with permission undetermined → call to action", "\(model3.sourceState)")
        await sleep(0.5)
        check(backend3.authorizationRequests == 0 && syntheticSources.count == sourcesBefore,
              "no permission request, no capture started at launch")
        fakeAuth = .authorized          // the user answers the system dialog
        let granted = await waitUntil(6) { model3.sourceState == .capturing }
        check(granted != nil && backend3.authorizationRequests == 0, "grant noticed → capture starts without a click", ms(granted))
        await model3.shutdown()

        await airPlay2Pass()
        await latencyPass(device: mainDevice)

        if withCapture {
            await capturePass(defaults: defaults, device: mainDevice)
            await feedbackPass(defaults: defaults, device: mainDevice)
        }

        // ------------------------------------------------------------------------------------
        section("Clean shutdown")
        receiver.stop()
        destroyAggregate()
        let allSinks = backends.flatMap { $0.createdSinks.map(\.sink) }
        await waitUntil(3) { allSinks.allSatisfy { $0.state == .idle || { if case .failed = $0.state { return true }; return false }($0) } }
        let stillActive = allSinks.filter { $0.state == .playing || $0.state == .connecting }
        check(stillActive.isEmpty, "no sink left running", "\(allSinks.count) sinks made in total")
        check(!receiver.isRunning, "test receiver stopped")
        check(translate(aggregateUID) == nil, "test aggregate device removed")
        await waitUntil(3) { self.syntheticSources.allSatisfy { !$0.isRunning } }
        check(syntheticSources.allSatisfy { !$0.isRunning }, "no source left running")
    }

    // MARK: - AirPlay 2 through the app, against AirPlayKit's loopback receiver

    /// The app's whole AirPlay 2 path — unattended attempts, code prompt, wrong code, cancel,
    /// pairing, playback, pair-verify on the next start, Forget Pairing — with a real `AirPlaySink`
    /// and an in-process receiver on 127.0.0.1 (no Bonjour in this pass, so no real receiver is
    /// even listed). The receiver decodes in memory; nothing reaches any audio device.
    private func airPlay2Pass() async {
        section("AirPlay 2 through the app (AirPlayKit's loopback receiver on 127.0.0.1 — no real speaker)")
        let receiverOrNil: LoopbackAirPlay2Receiver?
        do { receiverOrNil = try LoopbackAirPlay2Receiver.make() } catch { check(false, "loopback AirPlay 2 receiver", "\(error)"); return }
        guard let ap2 = receiverOrNil else { check(false, "loopback AirPlay 2 receiver"); return }
        defer { ap2.stop() }
        let suiteName = suite + ".airplay2"
        guard let defaults = UserDefaults(suiteName: suiteName) else { check(false, "isolated defaults"); return }
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let backend = makeBackend()
        backend.networkDiscovery = false
        backend.pairingStoreOverride = AirPlaySink.defaultPairingStore          // the work-directory file
        let device = ap2.device
        backend.hooks.extraNetworkDevices = { [device] in [device] }
        let model = makeModel(backend, defaults)
        var prompts: [PairingCodeRequest] = []
        var answer: () -> String? = { nil }
        model.pairingCodePrompt = { _, request in
            prompts.append(request)
            try? await Task.sleep(for: .milliseconds(300))          // a person reading the TV
            return answer()
        }
        model.start(restore: false)
        backend.refreshNetworkDevices()
        await waitUntil(3) { model.speaker(id: device.id) != nil }
        guard let s = model.speaker(id: device.id) else { check(false, "loopback receiver listed"); await model.shutdown(); return }
        note("row: \(s.name) — \(s.detail) [\(s.id)]")
        check(s.isActivatable && s.info.usesAirPlay2 && !s.info.requiresPassword
              && (!AirPlay2Status.isExperimental || (s.detail.contains(AirPlay2Status.detailTag) && s.info.experimentalNote != nil)),
              "listed as an AirPlay 2 speaker: activatable, no password sheet, marked experimental", s.detail)
        fakeAuth = .authorized
        model.selectSource(.systemWide)
        await waitUntil(3) { model.sourceState == .capturing }
        model.setVolume(s, 0)
        func ap2Sinks() -> [AirPlaySink] { backend.createdSinks.filter { $0.id == device.id }.compactMap { $0.sink as? AirPlaySink } }

        // 1. Unattended (launch restore, auto-reconnect, remote command): never a code on screen.
        model.turnOn(s, mayPrompt: false)
        await waitUntil(10) { s.isPairingNeeded }
        check(s.isPairingNeeded && ap2.codesShown.isEmpty && prompts.isEmpty && !backend.isAwaitingPairingCode(s.info)
              && ap2Sinks().allSatisfy { !$0.allowsPairingPrompt },
              "unattended attempt → “Pairing needed”: the receiver showed no code, no prompt", s.phaseDescription)

        // 2. Click → code shown → prompt → wrong code.
        answer = { ap2.codesShown.last.flatMap(Int.init).map { String(format: "%04d", ($0 + 1) % 10_000) } }
        model.turnOn(s)
        await waitUntil(15) { s.failureReason == SpeakerModel.codeRejectedText }
        check(s.failureReason == SpeakerModel.codeRejectedText && ap2.codesShown.count == 1 && prompts.count == 1
              && ap2.pairSetupFailures == 1 && !backend.isAwaitingPairingCode(s.info),
              "click → the receiver shows a code, the prompt asks for it; a wrong code → “\(SpeakerModel.codeRejectedText)”, nothing retried",
              "\(s.phaseDescription); codes \(ap2.codesShown.count), prompts \(prompts.count), failures \(ap2.pairSetupFailures)")
        check(prompts.first.map { !$0.isTelevision && !$0.isRetry && $0.speakerName == s.name && $0.hint == nil
                                  && $0.experimentalNote == s.info.experimentalNote } == true,
              "prompt request: speaker name, not a TV, experimental note, no hint")

        // 3. Click → new code → Cancel: the waiting connection is closed.
        answer = { nil }
        model.turnOn(s)
        await waitUntil(15) { s.phase == .off && prompts.count == 2 }
        await waitUntil(2) { !backend.isAwaitingPairingCode(s.info) }
        check(s.phase == .off && !s.wantsTransmit && ap2.codesShown.count == 2 && !backend.isAwaitingPairingCode(s.info),
              "next click shows a new code; Cancel → off, the receiver's code connection closed", "codes \(ap2.codesShown.count)")

        // 4. Click → code → right code: paired, encrypted session, audio decoded at the receiver.
        answer = { ap2.codesShown.last }
        let t0 = HostClock.now()
        model.turnOn(s)
        let up = await waitUntil(25) { s.phase == .playing }
        check(up != nil && ap2.codesShown.count == 3 && prompts.count == 3 && backend.hasStoredPairing(s.info) && s.hasStoredPairing,
              "right code → paired (stored in the work-directory store) and playing",
              String(format: "%.0f ms from click to playing incl. 300 ms “typing”; %@", (HostClock.now() - t0) * 1000, s.phaseDescription))
        let startTimeout = s.handle?.startTimeout ?? 0
        check(startTimeout >= 15, "network start timeout leaves room for pairing", String(format: "%.0f s", startTimeout))
        ap2.resetMedia()
        await sleep(2.5)
        let packets = ap2.audioPackets
        check(packets > 150 && ap2.decryptFailures == 0 && ap2.decodeFailures == 0,
              "the receiver decrypts (ChaCha20-Poly1305) and decodes (ALAC) the stream",
              "\(packets) packets in 2.5 s, \(ap2.decryptFailures) decrypt / \(ap2.decodeFailures) decode failures")
        check(ap2.volumes.first == -144, "volume 0 → SET_PARAMETER −144 (mute) before any audio", "\(ap2.volumes.prefix(3))")
        let sink = airplaySink(s)
        check(sink?.connectedAddress == "127.0.0.1", "sink reports its connected address", sink?.connectedAddress ?? "nil")
        let addresses = await backend.resolveAddresses(of: s.info)
        check(addresses.contains("127.0.0.1"), "feedback-guard addresses come from AirPlayKit (incl. the connected address)", "\(addresses.sorted())")
        measure(String(format: "AirPlay 2 loopback: click → playing %.0f ms (code typed after 300 ms); %d packets / 2.5 s; %@",
                       (up ?? 0) * 1000, packets, sink?.statistics ?? ""))
        if let sink { for line in sink.pairingLog { note("pairing: \(line)") } }

        // 5. Off, then an unattended start: pair-verify with the stored keys, no code, no prompt.
        model.turnOff(s)
        await waitUntil(3) { s.phase == .off }
        model.turnOn(s, mayPrompt: false)
        let again = await waitUntil(15) { s.phase == .playing }
        check(again != nil && ap2.codesShown.count == 3 && prompts.count == 3
              && airplaySink(s)?.pairingMethod.hasPrefix("pair-verify with stored keys") == true,
              "unattended start with the stored pairing: pair-verify, plays, no code, no prompt", "\(ms(again)), \(airplaySink(s)?.pairingMethod ?? "-")")

        // 6. Forget Pairing: stops it; the next unattended attempt needs pairing again (no code).
        model.forgetPairing(s)
        check(s.phase == .off && !backend.hasStoredPairing(s.info) && !s.hasStoredPairing, "Forget Pairing stops the speaker and drops the keys")
        model.turnOn(s, mayPrompt: false)
        await waitUntil(10) { s.isPairingNeeded }
        check(s.isPairingNeeded && ap2.codesShown.count == 3, "after forgetting, an unattended attempt → “Pairing needed”, no code shown")
        model.turnOff(s)
        await model.shutdown()
        let sinks = ap2Sinks()
        await waitUntil(3) { sinks.allSatisfy { $0.state != .playing && $0.state != .connecting } }
        check(sinks.allSatisfy { $0.state != .playing && $0.state != .connecting } && !backend.isAwaitingPairingCode(s.info),
              "all \(sinks.count) AirPlay 2 sinks stopped, no code connection left")
    }

    // MARK: - Network speaker latency against loopback receivers

    /// The preset (and a per-speaker buffer) drive the real `AirPlaySink.requiredDelay`, the
    /// engine's presentation delay follows while the streams play, and the stream re-anchors to
    /// it without a restart. Receivers: the private shairport-sync addressed as a SyncCast
    /// Satellite (TXT am=SyncCastSatellite…, so the Satellite column and timing profile apply),
    /// and AirPlayKit's AirPlay 2 loopback receiver as an "other AirPlay" speaker. No Bonjour in
    /// this pass; nothing real is listed or contacted.
    private func latencyPass(device: OutputDevice) async {
        section("Network speaker latency (presets → engine delay, live; loopback receivers)")
        if !receiver.isRunning {
            do { try receiver.start() } catch { check(false, "start shairport-sync", "\(error)"); return }
        }
        let ap2: LoopbackAirPlay2Receiver?
        do { ap2 = try LoopbackAirPlay2Receiver.make() } catch { check(false, "loopback AirPlay 2 receiver", "\(error)"); return }
        defer { ap2?.stop() }
        let suiteName = suite + ".latency"
        guard let defaults = UserDefaults(suiteName: suiteName) else { check(false, "isolated defaults"); return }
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let satellite = AirPlayDevice(id: "5A7E111E0001", name: "Verify Satellite-kind", hostName: "localhost", port: receiver.port,
                                      txt: ["et": "0,1", "cn": "0,1", "am": "SyncCastSatellite1,1", "txtvers": "1", "vs": "1.0"],
                                      isThisMac: true)
        check(satellite.kind == .syncCastSatellite && satellite.supportsClassicRAOP, "Satellite-kind alias of the private receiver",
              satellite.classification)
        let backend = makeBackend()
        backend.networkDiscovery = false
        backend.pairingStoreOverride = AirPlaySink.defaultPairingStore
        let extras = [satellite] + (ap2.map { [$0.device] } ?? [])
        backend.hooks.extraNetworkDevices = { extras }
        let model = makeModel(backend, defaults)
        model.pairingCodePrompt = { _, _ in ap2?.codesShown.last }
        model.start(restore: false)
        backend.refreshNetworkDevices()
        await waitUntil(3) { model.speaker(id: satellite.id) != nil }
        guard let sat = model.speaker(id: satellite.id), let local = model.speaker(id: device.uid) else {
            check(false, "rows listed"); await model.shutdown(); return
        }
        check(sat.info.networkClass == .satellite && model.networkLatency == .low, "Satellite column, default preset Low")
        fakeAuth = .authorized
        model.selectSource(.systemWide)
        await waitUntil(3) { model.sourceState == .capturing }
        let allowance = model.engine.captureAllowance
        func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 0.001 }

        // 1. Satellite-kind at Low → 0.25 s buffer, 0.31 s total.
        model.setVolume(sat, 0.5)
        model.turnOn(sat, mayPrompt: false)
        let up = await waitUntil(20) { sat.phase == .playing }
        let sink = airplaySink(sat)
        check(up != nil && near(model.presentationDelay, 0.25 + allowance) && sink?.requiredDelay == 0.25 && model.delaySource?.speakerID == sat.id,
              "Satellite-kind at Low → AirPlaySink.requiredDelay 0.25 s, engine delay 0.31 s, set by it",
              String(format: "%.1f ms, %@", model.presentationDelay * 1000, model.delaySource?.causeText ?? "-"))
        await waitUntil(3) { self.near3(sink?.streamStatistics?.appliedDelay, model.presentationDelay) }
        receiver.resetCounters()
        await sleep(1.5)
        check(receiver.pcm.nonSilentFrames > 22_050, "programme reaches the receiver at 0.31 s", "\(receiver.pcm.nonSilentFrames) non-silent frames in 1.5 s")
        measure(String(format: "latency Low, Satellite-kind: engine delay %.1f ms, stream applied %.1f ms",
                       model.presentationDelay * 1000, (sink?.streamStatistics?.appliedDelay ?? 0) * 1000))

        // 2. Presets while it plays: the delay follows, the stream re-anchors, no restart, no replay.
        let reanchorsBefore = sink?.streamStatistics?.reanchors ?? 0
        for (preset, total) in [(NetworkLatency.lowest, 0.21), (.standard, 0.56), (.low, 0.31)] {
            let raising = total > model.presentationDelay
            let t0 = HostClock.now()
            model.networkLatency = preset
            let engineOK = near(model.presentationDelay, total) && sink?.requiredDelay == preset.buffer(for: .satellite)
            let followed = await waitUntil(4) { self.near3(sink?.streamStatistics?.appliedDelay, total) }
            var replay = "—"
            if raising, let records = sink?.recentPackets() {
                let heardEnd = records.filter { $0.fromTimeline && $0.audibleAt <= t0 }.map { $0.frame + 352 }.max() ?? 0
                let laterStart = records.filter { $0.fromTimeline && $0.sentAt > t0 }.map(\.frame).min() ?? Int64.max
                replay = laterStart >= heardEnd ? "none" : "\(heardEnd - laterStart) frames"
            }
            receiver.resetCounters()
            await sleep(1.5)
            let frames = receiver.pcm.nonSilentFrames
            check(engineOK && followed != nil && (!raising || replay == "none") && frames > 0 && airplaySink(sat) === sink,
                  "\(preset.title) while playing → engine \(NetworkLatency.format(total)), stream re-anchored, same sink" + (raising ? ", nothing heard is replayed" : ""),
                  String(format: "engine %.1f ms; stream followed in %@; replay %@; %d frames after", model.presentationDelay * 1000, ms(followed), replay, frames))
            measure(String(format: "latency %@: engine delay %.1f ms, stream re-anchored after %@", preset.title, model.presentationDelay * 1000, ms(followed)))
        }
        check(backend.createdSinks.filter { $0.id == sat.id }.count == 1 && (sink?.streamStatistics?.reanchors ?? 0) >= reanchorsBefore + 3,
              "no restart: one sink, \((sink?.streamStatistics?.reanchors ?? 0) - reanchorsBefore) re-anchors")

        // 3. A clean loopback stream: no latency hint.
        await sleep(4.5)
        check(sat.latencyHint == nil, "clean stream at Low: no latency hint")

        // 4. Per-speaker buffer.
        model.setNetworkBuffer(sat, 1.0)
        let own = near(model.presentationDelay, 1.0 + allowance) && sink?.requiredDelay == 1.0 && model.delaySource?.cause == .speakerSetting
        model.setNetworkBuffer(sat, nil)
        check(own && near(model.presentationDelay, 0.31) && sat.latencyHint == nil,
              "own buffer 1.0 s → 1.06 s while playing; Use Default → 0.31 s (and the note is cleared)")

        // 5. An AirPlay 2 speaker (other AirPlay column) joins and sets the delay.
        if let ap2, let rcv = model.speaker(id: ap2.device.id) {
            model.setVolume(rcv, 0)
            model.turnOn(rcv)               // a click: pairs with the code the receiver shows
            let joined = await waitUntil(25) { rcv.phase == .playing }
            check(joined != nil && near(model.presentationDelay, 0.50 + allowance) && model.delaySource?.speakerID == rcv.id
                  && airplaySink(rcv)?.requiredDelay == 0.5,
                  "an AirPlay 2 speaker joins at Low → 0.56 s, set by it", String(format: "%.1f ms by %@", model.presentationDelay * 1000, model.delaySource?.speakerName ?? "-"))
            // Withheld packets → the receiver asks for them → real resend counters → the note.
            await sleep(4)
            check(rcv.latencyHint == nil, "its clean stream: no note")
            let rcvSink = airplaySink(rcv)
            rcvSink?.simulatePacketLoss(count: 40)
            let hinted = await waitUntil(10) { rcv.latencyHint != nil }
            let st = rcvSink?.streamStatistics
            check(hinted != nil && rcv.latencyHint?.hasPrefix("Losing packets at 0.50 s") == true && sat.latencyHint == nil && model.networkLatency == .low && rcv.networkBufferOverride == nil
                  && rcvSink?.requiredDelay == 0.5,
                  "40 withheld packets → resends → a quiet note on that row only (packet loss, recovered); nothing changed by itself",
                  "\(rcv.latencyHint ?? "no note") after \(ms(hinted)); resend requests \(st?.resendRequests ?? 0), resent \(st?.packetsResent ?? 0), missed \(st?.resendMisses ?? 0)")
            model.networkLatency = .lowest
            let lowest = near(model.presentationDelay, 0.30 + allowance)
            ap2.resetMedia()
            await sleep(1.5)
            check(lowest && ap2.audioPackets > 50 && ap2.decryptFailures == 0 && airplaySink(rcv)?.requiredDelay == 0.30 && rcv.latencyHint == nil,
                  "Lowest → 0.36 s; the AirPlay 2 stream keeps decoding (the note is cleared by the change)", "\(ap2.audioPackets) packets in 1.5 s")
            model.networkLatency = .low
            model.turnOff(rcv)
            let back = await waitUntil(3) { self.near3(model.presentationDelay, 0.31) && model.delaySource?.speakerID == sat.id }
            check(back != nil, "AirPlay 2 speaker off → back to 0.31 s, set by the Satellite again", ms(back))
            measure(String(format: "latency: + AirPlay 2 loopback at Low 560 ms, at Lowest 360 ms; back to 310 ms in %@", ms(back)))
        } else {
            check(false, "AirPlay 2 loopback receiver listed")
        }

        // 6. A local speaker alone: its own output latency sets the delay.
        model.turnOff(sat)
        model.setVolume(local, 0)
        model.turnOn(local)
        await waitUntil(15) { local.phase == .playing }
        await waitUntil(3) { model.delaySource?.speakerID == local.id && model.delayEntries.count == 1 }
        check(model.delaySource?.speakerID == local.id, "\(local.name) alone → set by its output latency",
              String(format: "%.1f ms, %@", model.presentationDelay * 1000, model.delaySource?.causeText ?? "-"))
        model.turnOff(local)
        await model.shutdown()
        let sinks = backend.createdSinks.map(\.sink)
        await waitUntil(3) { sinks.allSatisfy { $0.state != .playing && $0.state != .connecting } }
        check(sinks.allSatisfy { $0.state != .playing && $0.state != .connecting }, "all \(sinks.count) sinks of this pass stopped")
    }

    private func near3(_ a: Double?, _ b: Double) -> Bool { a.map { abs($0 - b) < 0.002 } ?? false }

    // MARK: - Remote control against the live model

    private func remotePass(_ model: AppModel, local id: String) async {
        section("Remote control (ControlClient over loopback → live model)")
        let remote = model.remote!
        remote.advertise = false
        remote.isEnabled = true
        guard let port = remote.port else { check(false, "remote control server", remote.problem ?? ""); return }
        remote.setSettingsVisible(true)
        let client = ControlClient(endpoint: ControlEndpoint(host: "127.0.0.1", port: port), clientName: "Verify Remote")
        defer { client.disconnect() }
        client.connect()
        do { try await client.pair(code: remote.pairingCode) } catch { check(false, "pair", "\(error)") }
        let up = await waitUntil(5) { client.serverState?.speaker(id)?.state == .playing }
        check(up != nil, "paired; the remote sees the live local speaker playing", "port \(port)")
        let t0 = HostClock.now()
        client.send(.setSpeakerActive(id: id, active: false))
        let off = await waitUntil(5) { model.speaker(id: id)?.phase == .off && client.serverState?.speaker(id)?.state == .off }
        client.send(.setSpeakerActive(id: id, active: true))
        let on = await waitUntil(15) { model.speaker(id: id)?.phase == .playing && client.serverState?.speaker(id)?.state == .playing }
        check(off != nil && on != nil, "remote switches the real local speaker off and on",
              "off \(ms(off)), back playing \(ms(on.map { $0 }))")
        client.send(.setSpeakerVolume(id: id, volume: 0.02))
        await waitUntil(3) { abs((self.localSink(model.speaker(id: id))?.volume ?? 1) - 0.02) < 1e-4 }
        check(abs((localSink(model.speaker(id: id))?.volume ?? 1) - 0.02) < 1e-4, "remote volume reaches the LocalOutputSink")
        model.setVolume(model.speaker(id: id)!, 0)
        measure("remote command round trip: off+push \(ms(off)), on+playing+push \(ms(on)) (from \(String(format: "%.1f", HostClock.now() - t0)) s total)")
        remote.isEnabled = false
    }

    // MARK: - Real capture (only with the system-audio grant)

    private func capturePass(defaults: UserDefaults, device: OutputDevice) async {
        section("Real capture (process taps)")
        let auth = CaptureKit.CaptureAuthorization.systemAudioStatus()
        guard auth == .authorized else {
            note("skipped: system-audio permission is \(auth) for this process — no tap is started")
            return
        }
        defaults.removePersistentDomain(forName: suite)
        let tone = workdir.appendingPathComponent("verify-tone-1k.wav")
        do { try Self.writeTone(to: tone, hz: 1000, dbfs: -80, seconds: 8) } catch {
            check(false, "write test tone", "\(error)")
            return
        }
        let backend = makeBackend(syntheticCapture: false)
        let model = makeModel(backend, defaults)
        model.start(restore: false)
        await waitUntil(10) { model.speaker(id: device.uid) != nil && model.networkSpeakers.contains { $0.name == self.receiver.name } }
        if !receiver.isRunning { try? receiver.start() }
        await waitUntil(10) { model.networkSpeakers.contains { $0.name == self.receiver.name } }
        guard let local = model.speaker(id: device.uid) else { check(false, "local row"); await model.shutdown(); return }

        for (label, spec) in [("system-wide", SourceSpec.systemWide),
                              ("per-app (this app + its afplay child)", SourceSpec.application(bundleID: Bundle.main.bundleIdentifier ?? ""))] {
            print("  \(label):")
            model.setVolume(local, 0)
            model.turnOn(local)                 // first, so capture starts muted: the tone stays inaudible
            await waitUntil(15) { local.phase == .playing }
            model.selectSource(SourceSelection(spec: spec, name: label), userInitiated: false)   // can never prompt
            // Only this process's children are captured: per-app waits until afplay plays.
            let isApp: Bool = { if case .application = spec { return true }; return false }()
            await waitUntil(5) { model.sourceState == .capturing || (isApp && { if case .waiting = model.sourceState { return true }; return false }()) }
            let afplay = Process()
            afplay.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
            afplay.arguments = [tone.path]
            try? afplay.run()
            await waitUntil(5) { model.sourceState == .capturing }
            check(model.sourceState == .capturing && model.originalMuted, "capturing, original muted", "\(model.sourceState)")
            _ = model.engine.meter.takePeak()
            await sleep(2.5)
            let peak = model.engine.meter.takePeak()
            let peakDB = 20 * log10(max(peak.left, peak.right, 1e-9))
            check(peakDB > -90, "the tone reaches the timeline", String(format: "meter peak %.1f dBFS (tone −80 dBFS)", peakDB))
            if let rcv = model.networkSpeakers.first(where: { $0.name == receiver.name }) {
                receiver.resetCounters()
                model.turnOn(rcv)
                await waitUntil(20) { rcv.phase == .playing }
                await sleep(3)
                check(receiver.pcm.nonSilentFrames > 0, "and the AirPlay receiver",
                      String(format: "RMS %.1f dBFS", receiver.pcm.rmsDBFS))
                model.turnOff(rcv)
            }
            if let src = currentCaptureSource(model) {
                let st = src.statistics()
                check(st.hasSeenSignal && st.tapMuted == true, "tap delivers signal and is muted", "tap muted \(String(describing: st.tapMuted))")
            }
            afplay.terminate()
            await sleep(0.3)
            model.turnOff(local)
            await sleep(1.0)
            if let src = currentCaptureSource(model) {
                check(src.statistics().tapMuted == false && !model.originalMuted, "last speaker off → tap rebuilt un-muted")
            }
            model.selectSource(nil)
            await sleep(0.5)
        }
        await model.shutdown()
    }

    // MARK: - Feedback guard, simulated end to end (only with the system-audio grant)

    /// A stand-in "remote-desktop app" (a copy of this executable in its own bundle) holds a TCP
    /// connection to 127.0.0.1 — its "remote host" — and plays a −70 dBFS tone on the test device.
    /// The private receiver is treated as a speaker on that host. Real capture, real suppressor.
    private func feedbackPass(defaults: UserDefaults, device: OutputDevice) async {
        section("Feedback guard, simulated (stand-in remote-desktop app ↔ test receiver on “another host”)")
        guard CaptureKit.CaptureAuthorization.systemAudioStatus() == .authorized else { note("skipped: no system-audio permission"); return }
        defaults.removePersistentDomain(forName: suite)
        let standInID = "app.synccast.verify.remote-desktop-standin"
        guard let standIn = makeStandIn(id: standInID) else { check(false, "stand-in remote-desktop app bundle"); return }
        let listener = LoopbackListener()
        guard let port = listener.port else { check(false, "loopback listener"); return }

        let backend = makeBackend(syntheticCapture: false)
        let model = makeModel(backend, defaults)
        model.retryPolicy.feedbackPoll = 0.5
        model.muteOriginal = false            // only the guard may mute anything in this pass
        model.start(restore: false)
        if !receiver.isRunning { try? receiver.start() }
        await waitUntil(10) { model.networkSpeakers.contains { $0.name == self.receiver.name } }
        guard let rcvID = model.networkSpeakers.first(where: { $0.name == receiver.name })?.id else {
            check(false, "test receiver listed"); await model.shutdown(); return
        }
        backend.hooks.treatAsRemote = [rcvID]
        backend.hooks.hostAddresses[rcvID] = ["127.0.0.1"]
        backend.refreshLocalDevices()          // republish with the receiver on "another host"
        guard let rcv = model.speaker(id: rcvID), !rcv.info.isThisMac else { check(false, "receiver treated as remote"); await model.shutdown(); return }
        check(model.addRemoteDesktopApp(standInID), "stand-in added as a remote-desktop app")
        model.selectSource(.systemWide)
        await waitUntil(5) { model.sourceState == .capturing }

        let helper = Process()
        helper.executableURL = standIn
        helper.arguments = ["--verify-helper", "--port", "\(port)", "--device", device.uid, "--dbfs", "-70", "--seconds", "16"]
        do { try helper.run() } catch { check(false, "launch stand-in", "\(error)"); await model.shutdown(); return }
        defer { if helper.isRunning { helper.terminate() } }
        let accepted = await waitUntil(3) { listener.isConnected }
        check(accepted != nil, "stand-in (pid \(helper.processIdentifier)) connected to its “remote host” 127.0.0.1:\(port)")
        await sleep(0.4)
        _ = model.engine.meter.takePeak()
        await sleep(0.6)
        let before = peakDB(model)
        check(before > -75, "before the speaker is on: its tone is captured", String(format: "%.1f dBFS", before))

        receiver.resetCounters()
        model.setVolume(rcv, 0.5)
        model.turnOn(rcv)
        await waitUntil(20) { rcv.phase == .playing }
        let pausedAt = model.suppressionHistory.first { !$0.set.isEmpty }?.time
        let sinkAt = model.sinkCreatedAt[rcvID]
        check(rcv.phase == .playing && pausedAt != nil && sinkAt != nil && pausedAt! < sinkAt!,
              "speaker on → stand-in paused before the speaker's sink existed",
              String(format: "%.1f ms earlier", ((sinkAt ?? 0) - (pausedAt ?? 0)) * 1000))
        let muted = backend.suppressor.status
        check(muted.mutedPIDs == [helper.processIdentifier] && muted.problem == nil,
              "the stand-in is muted by the suppressor's tap", "\(muted.mutedPIDs) tap \(muted.tapID) \(muted.problem ?? "")")
        check(model.feedbackLinks.map(\.speakerID) == [rcvID] && model.feedbackLink(for: rcv) != nil,
              "the banner names it, and the speaker's row is marked",
              model.feedbackLinks.first.map { FeedbackGuard.bannerTitle($0, problem: model.feedbackProblem) + " / " + FeedbackGuard.rowMark($0, problem: model.feedbackProblem) } ?? "none")
        await sleep(0.5)
        _ = model.engine.meter.takePeak()
        await sleep(1.5)
        let during = peakDB(model)
        check(during < -120, "its audio is absent from the capture", String(format: "meter peak %.1f dBFS", during))
        // The receiver plays what was captured one presentation delay earlier: audio from before
        // the pause (the stand-in's tone, captured while no speaker was on) is still on its way.
        let pausedFor = HostClock.now() - (pausedAt ?? HostClock.now())
        await sleep(max(0, model.presentationDelay + 0.3 - pausedFor))
        receiver.resetCounters()
        await sleep(1.5)
        let pcm = receiver.pcm
        check(pcm.frames > 22_050 && pcm.nonSilentFrames == 0, "…and from what the speaker receives (audio captured after the pause)",
              "\(pcm.nonSilentFrames) non-silent of \(pcm.frames) frames")
        measure(String(format: "feedback guard: tone %.1f dBFS captured before; %.1f dBFS while paused; receiver %d non-silent frames; pause %.1f ms before the sink",
                       before, during, pcm.nonSilentFrames, ((sinkAt ?? 0) - (pausedAt ?? 0)) * 1000))

        // The "remote host" goes away: the stand-in's connection disappears.
        let dropAt = HostClock.now()
        listener.dropConnection()
        let lifted = await waitUntil(5) { model.appliedSuppression.isEmpty && model.feedbackLinks.isEmpty }
        check(lifted != nil && backend.suppressor.status.mutedPIDs.isEmpty, "connection gone → pause lifted by itself", ms(lifted))
        _ = dropAt
        await sleep(0.6)
        _ = model.engine.meter.takePeak()
        await sleep(0.8)
        let after = peakDB(model)
        check(after > -75, "its tone is captured again", String(format: "%.1f dBFS", after))
        measure("feedback guard: connection dropped → lifted after \(ms(lifted)) (poll 0.5 s)")
        model.turnOff(rcv)
        helper.terminate()
        listener.close()
        await model.shutdown()
        check(backend.suppressor.status.mutedPIDs.isEmpty && backend.suppressor.status.tapID == 0, "no suppressor tap left")
        try? FileManager.default.removeItem(at: standIn.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent())
    }

    private func peakDB(_ model: AppModel) -> Double {
        let p = model.engine.meter.takePeak()
        return 20 * log10(Double(max(p.left, p.right, 1e-12)))
    }

    /// A copy of this executable in a bundle of its own identity (ad-hoc signed), so process
    /// attribution sees a separate app. Returns its executable URL.
    private func makeStandIn(id: String) -> URL? {
        guard let exe = Bundle.main.executableURL else { return nil }
        let app = workdir.appendingPathComponent("RemoteDeskStandIn.app")
        let macos = app.appendingPathComponent("Contents/MacOS")
        try? FileManager.default.removeItem(at: app)
        do {
            try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
            // A plain read + write: `copyItem` clones, and cloning out of an iCloud-synced folder was
            // seen to block in the kernel for minutes.
            let target = macos.appendingPathComponent("SyncCast")
            try Data(contentsOf: exe).write(to: target)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
            let plist: [String: Any] = ["CFBundleIdentifier": id, "CFBundleExecutable": "SyncCast", "CFBundleName": "RemoteDeskStandIn",
                                        "CFBundlePackageType": "APPL", "LSUIElement": true]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: app.appendingPathComponent("Contents/Info.plist"))
        } catch {
            note("stand-in: \(error)")
            return nil
        }
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["-f", "-s", "-", app.path]
        sign.standardOutput = FileHandle.nullDevice
        sign.standardError = FileHandle.nullDevice
        try? sign.run()
        sign.waitUntilExit()
        return macos.appendingPathComponent("SyncCast")
    }

    private func currentCaptureSource(_ model: AppModel) -> CaptureSource? {
        (model.engine.source as? GatedSource)?.inner as? CaptureSource
    }

    /// 32-bit float mono WAV of a sine with 10 ms fades.
    static func writeTone(to url: URL, hz: Double, dbfs: Double, seconds: Double, rate: Int = 48_000) throws {
        let n = Int(Double(rate) * seconds)
        let amp = pow(10, dbfs / 20)
        let fade = Double(rate) * 0.01
        var samples = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let g = min(1, Double(i) / fade, Double(n - i) / fade)
            samples[i] = Float(sin(2 * Double.pi * hz * Double(i) / Double(rate)) * amp * g)
        }
        var data = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + n * 4)); data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(3); u16(1); u32(UInt32(rate)); u32(UInt32(rate * 4)); u16(4); u16(32)
        data.append(contentsOf: Array("data".utf8)); u32(UInt32(n * 4))
        samples.withUnsafeBufferPointer { data.append($0) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }
}

/// One-connection TCP listener on 127.0.0.1 (the stand-in's "remote host").
private final class LoopbackListener: @unchecked Sendable {
    private let fd: Int32
    private let lock = NSLock()
    private var client: Int32 = -1
    private(set) var port: UInt16?

    init() {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) } } == 0
            && listen(fd, 1) == 0
            && withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } } == 0
        guard ok else { return }
        port = UInt16(bigEndian: addr.sin_port)
        let listenFD = fd
        Thread.detachNewThread { [weak self] in
            let c = accept(listenFD, nil, nil)
            guard c >= 0 else { return }
            self?.lock.lock(); self?.client = c; self?.lock.unlock()
        }
    }

    var isConnected: Bool { lock.lock(); defer { lock.unlock() }; return client >= 0 }

    func dropConnection() {
        lock.lock(); defer { lock.unlock() }
        if client >= 0 { Darwin.close(client); client = -2 }
    }

    func close() {
        dropConnection()
        Darwin.close(fd)
    }
}

private extension SinkState {
    var description: String {
        switch self {
        case .idle: return "idle"
        case .connecting: return "connecting"
        case .playing: return "playing"
        case .failed(let why): return "failed (\(why))"
        }
    }
}
