import Darwin
import Foundation
import os
import SyncCastCore

/// End-to-end AirPlay 2 self-test against `AirPlay2LoopbackReceiver` (same author as the sender:
/// a self-consistency check, not proof of interoperability).
public enum AirPlay2LoopbackTest {
    /// Feeds a timeline like a capture source: 512-frame chunks of self-describing pattern frames
    /// stamped with the host time of their first frame.
    final class PatternFeeder {
        let timeline: AudioTimeline
        private let stopFlag = OSAllocatedUnfairLock(initialState: false)
        private let done = DispatchSemaphore(value: 0)
        init(timeline: AudioTimeline) { self.timeline = timeline }

        static func frame(_ f: Int64) -> (Int16, Int16) {
            (Int16(bitPattern: UInt16(truncatingIfNeeded: f)), Int16(bitPattern: 0x4000 | UInt16(truncatingIfNeeded: (f >> 16) & 0x3FFF)))
        }

        func start() {
            let t = Thread { [self] in
                defer { done.signal() }
                let chunk = 512
                let buf = UnsafeMutablePointer<Float>.allocate(capacity: chunk * 2)
                defer { buf.deallocate() }
                let t0 = HostClock.now()
                var produced: Int64 = 0
                while !stopFlag.withLock({ $0 }) {
                    mach_wait_until(HostClock.ticks(t0 + Double(produced + Int64(chunk)) / 44_100))
                    let first = t0 + Double(produced) / 44_100
                    let head = timeline.appendPosition(forHostTime: first)
                    for i in 0..<chunk {
                        let (l, r) = Self.frame(head + Int64(i))
                        buf[2 * i] = Float(l) / 32768; buf[2 * i + 1] = Float(r) / 32768
                    }
                    timeline.append(buf, frameCount: chunk, hostTime: first)
                    produced += Int64(chunk)
                }
            }
            t.name = "ap2-loop.feeder"
            t.start()
        }

        func stop() { stopFlag.withLock { $0 = true }; done.wait() }
    }

    final class Box<T>: @unchecked Sendable { var value: T; init(_ v: T) { value = v } }

    /// Runs `start`/`stop` synchronously (the sink is async).
    static func blocking<T>(_ body: @escaping @Sendable () async throws -> T) -> Result<T, Error> {
        let box = Box<Result<T, Error>?>(nil)
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            do { box.value = .success(try await body()) } catch { box.value = .failure(error) }
            sem.signal()
        }
        sem.wait()
        return box.value!
    }

    static func start(_ sink: AirPlaySink, _ ctx: PlaybackContext) -> Error? {
        if case .failure(let e) = blocking({ try await sink.start(context: ctx) }) { return e }
        return nil
    }

    static func stop(_ sink: AirPlaySink) { _ = blocking { await sink.stop() } }

    public static func run(_ check: (Bool, String) -> Void, _ info: (String) -> Void) {
        let store = AirPlayMemoryPairingStore()
        let receiver: AirPlay2LoopbackReceiver
        do { receiver = try AirPlay2LoopbackReceiver() } catch { check(false, "loopback receiver: \(error)"); return }
        defer { receiver.stop() }
        let device = receiver.device
        check(device.supportsAirPlay2Audio && !device.supportsClassicRAOP && device.airPlay2Pairing == .onScreenCode,
              "loopback receiver classified as AirPlay 2 with code pairing (\(device.classification))")

        let timeline = AudioTimeline(sampleRate: 44_100)
        let ctx = PlaybackContext(timeline: timeline, presentationDelay: 1.0)
        let feeder = PatternFeeder(timeline: timeline)
        feeder.start()
        defer { feeder.stop() }

        func makeSink() -> AirPlaySink {
            let s = AirPlaySink(device: device)
            s.pairingStore = store
            s.volume = 0
            s.timingProfile.requiredDelay = 1.0
            s.timingProfile.maxSendAhead = 1.0
            return s
        }

        // 1) No pairing yet: the receiver is asked to show a code; start throws authenticationRequired.
        let s1 = makeSink()
        let e1 = start(s1, ctx)
        check((e1 as? SinkError) == .authenticationRequired && s1.requestedCredential == .onScreenCode
              && receiver.snapshot({ $0.displayedCodesStore.count }) == 1
              && AirPlaySink.pendingPairingKind(deviceID: device.id) == .onScreenCode,
              "first start: receiver shows a code, start throws authenticationRequired(.onScreenCode), connection parked")
        check(s1.state == .failed("Enter the code shown on \(device.name)."), "state text says what is wanted: \(s1.state)")
        // A start without a code keeps the connection parked (no new code shown).
        let e1b = start(s1, ctx)
        check((e1b as? SinkError) == .authenticationRequired && receiver.snapshot({ $0.displayedCodesStore.count }) == 1
              && AirPlaySink.pendingPairingKind(deviceID: device.id) == .onScreenCode,
              "start again without a code: still waiting on the same displayed code")

        // 2) Wrong code → authenticationFailed (one failed attempt on the receiver).
        let shown = receiver.snapshot { $0.displayedCodesStore.last! }
        s1.pairingCode = String(format: "%04d", (Int(shown)! + 1) % 10_000)
        let e2 = start(s1, ctx)
        check((e2 as? SinkError) == .authenticationFailed && receiver.snapshot({ $0.pairSetupFailuresStore }) == 1,
              "wrong code → authenticationFailed, receiver counted 1 failure")
        stop(s1)

        // 3) The next start shows a fresh code; a *new* sink object (as the app creates) takes it.
        let e3 = start(makeSink(), ctx)
        let code2 = receiver.snapshot { $0.displayedCodesStore.last! }
        check((e3 as? SinkError) == .authenticationRequired && receiver.snapshot({ $0.displayedCodesStore.count }) == 2,
              "after a wrong code the next start shows a new code")
        let s2 = makeSink()
        s2.pairingCode = code2
        let t0 = HostClock.now()
        let e4 = start(s2, ctx)
        check(e4 == nil && s2.state == .playing && store.receiver(deviceID: device.id) != nil,
              String(format: "new sink + entered code → paired, encrypted session playing in %.0f ms (%@)", (HostClock.now() - t0) * 1000, s2.pairingMethod))
        for l in s2.pairingLog { info("pairing: \(l)") }

        // 4) Stream, with a packet loss, a delay change (FLUSH) and a sync offset.
        let streamStart = HostClock.now()
        Thread.sleep(forTimeInterval: 2.5)
        s2.simulatePacketLoss(count: 3)
        Thread.sleep(forTimeInterval: 1.0)
        ctx.presentationDelay = 1.3
        Thread.sleep(forTimeInterval: 1.5)
        s2.syncOffset = 0.050
        Thread.sleep(forTimeInterval: 2.0)
        let packets = s2.recentPackets()
        let syncsSent = s2.recentSyncPackets()
        let stats = s2.streamStatistics ?? AirPlayStreamStatistics()
        let notes = s2.sessionNotes
        info("statistics: \(s2.statistics)")
        info("notes: \(notes.joined(separator: "; "))")
        stop(s2)
        Thread.sleep(forTimeInterval: 0.3)

        let audio = receiver.snapshot { $0.audio }
        let syncs = receiver.snapshot { $0.syncs }
        let (decryptFail, decodeFail) = receiver.snapshot { ($0.decryptFailuresStore, $0.decodeFailuresStore) }
        check(audio.count > 300 && decryptFail == 0 && decodeFail == 0,
              "receiver decrypted (CryptoKit) and decoded (AudioToolbox ALAC) \(audio.count) packets, \(decryptFail) decrypt / \(decodeFail) decode failures")
        // Bit-exact: every packet's PCM equals what the timeline held for its frames.
        var byRTP: [UInt32: AirPlayPacketRecord] = [:]
        for p in packets { byRTP[p.rtp] = p }
        var compared = 0, mismatched = 0, patternPackets = 0
        for a in audio {
            guard let rec = byRTP[a.rtp] else { continue }
            compared += 1
            var ok = true
            for i in 0..<352 {
                let expected: (Int16, Int16) = rec.fromTimeline ? PatternFeeder.frame(rec.frame + Int64(i)) : (0, 0)
                if a.pcm[2 * i] != expected.0 || a.pcm[2 * i + 1] != expected.1 {
                    // Frames past the timeline head of a late-filled packet are silence.
                    if !(a.pcm[2 * i] == 0 && a.pcm[2 * i + 1] == 0) { ok = false }
                }
            }
            if rec.fromTimeline { patternPackets += 1 }
            if !ok { mismatched += 1 }
        }
        check(compared > 300 && patternPackets > 300 && mismatched == 0,
              "audio bit-exact after encrypt → decrypt → ALAC decode: \(compared) packets compared (\(patternPackets) with programme), \(mismatched) mismatches")
        let resent = audio.filter(\.resent).count
        check(stats.packetsSimulatedLost == 3 && receiver.snapshot({ $0.resendRequestsSent }) >= 1 && resent >= 3,
              "3 withheld packets: receiver requested \(receiver.snapshot { $0.resendRequestsSent })×, \(resent) resent packets decrypted")
        // Timing: the frame each received sync packet anchors (rtlt − K) at its NTP time must be
        // the intended audible time of that frame under the anchor in force when it was sent
        // (taken from the first audio packet sent after it; RTP continues across re-anchors, so
        // older packets with the same RTP belong to a flushed schedule).
        var worst = 0.0, matched = 0
        for s in syncs {
            guard let sent = syncsSent.first(where: { $0.rtpLessLatency == s.rtpLessLatency && $0.ntp == s.ntp }),
                  let rec = packets.first(where: { $0.sentAt >= sent.sentAt }) else { continue }
            let g = s.rtpLessLatency &- UInt32(AirPlayTimingProfile.classicDefault.renderOffsetFrames)
            let intended = rec.audibleAt + Double(Int32(bitPattern: g &- rec.rtp)) / 44_100
            worst = max(worst, abs(NTPClock.hostSeconds(ntp: s.ntp) - intended))
            matched += 1
        }
        check(matched >= 4 && matched == syncs.count && worst < 1e-6,
              String(format: "%d/%d sync packets: anchored frame's NTP time = intended audible time (worst %.0f ns)", matched, syncs.count, worst * 1e9))
        check(syncs.first?.first == true, "first sync packet carries the stream-start marker (0x90)")
        let lastSync = syncsSent.last
        let mapping = timeline.mapping
        if let lastPkt = packets.last(where: \.fromTimeline), let lastSync {
            let trim = lastPkt.audibleAt - (mapping.hostTime(atFrame: Double(lastPkt.frame)) + ctx.presentationDelay)
            check(abs(trim - 0.050) < 0.002, String(format: "syncOffset +50 ms applied: packets aimed %.1f ms after mapping + delay (last sync rtp %u)",
                                                    trim * 1000, lastSync.anchorRTP))
        }
        let timingSamples = receiver.snapshot { $0.timingSamples }
        let offsets = timingSamples.map(\.offset).sorted()
        check(offsets.count >= 5 && abs(offsets[offsets.count / 2]) < 0.0005,
              String(format: "receiver's NTP timing exchange with the sender: %d samples, median offset %+.1f µs (same host clock → 0)",
                     offsets.count, (offsets.isEmpty ? 0 : offsets[offsets.count / 2]) * 1e6))
        let (vols, flushes, feedbacks, teardowns, events) = receiver.snapshot { ($0.volumesStore, $0.flushes, $0.feedbacks, $0.teardownsStore, $0.eventReplies) }
        check(vols.first == -144, "volume 0 → SET_PARAMETER volume −144 (mute) before audio")
        check(flushes.count >= 2, "presentation delay and sync offset changes → FLUSH (\(flushes.count))")
        check(feedbacks >= 2, "POST /feedback keep-alives: \(feedbacks) in \(String(format: "%.0f", HostClock.now() - streamStart)) s")
        check(teardowns.suffix(2) == ["stream", "session"], "stop → TEARDOWN of the stream, then the session (\(teardowns))")
        check(events.first == "RTSP/1.0 200 OK", "event channel (HAP-encrypted, reverse direction) answered the receiver's request")
        let setup = receiver.snapshot { ($0.sessionSetup, $0.streamSetup) }
        check(setup.0["timingProtocol"] as? String == "NTP" && AirPlay2ControlSession.int(setup.1["type"]) == 96
              && AirPlay2ControlSession.int(setup.1["ct"]) == 2 && (setup.1["shk"] as? Data)?.count == 32,
              "SETUP: timingProtocol NTP; stream type 96, ct 2 (ALAC), 32-byte shk, latencyMin \(AirPlay2ControlSession.int(setup.1["latencyMin"]) ?? -1)")

        // 5) Reconnect with stored credentials: no code.
        receiver.resetMedia()
        let codesBefore = receiver.snapshot { $0.displayedCodesStore.count }
        let s3 = makeSink()
        let t1 = HostClock.now()
        let e5 = start(s3, ctx)
        check(e5 == nil && s3.state == .playing && s3.pairingMethod.hasPrefix("pair-verify with stored keys")
              && receiver.snapshot({ $0.displayedCodesStore.count }) == codesBefore,
              String(format: "reconnect with stored pairing: pair-verify, playing in %.0f ms, no code shown", (HostClock.now() - t1) * 1000))
        Thread.sleep(forTimeInterval: 1.0)
        check(receiver.snapshot({ $0.audio.count }) > 50 && receiver.snapshot({ $0.decryptFailuresStore }) == 0, "audio flows on the verified session")
        let peer = s3.connectedAddress
        stop(s3)
        check(peer == "127.0.0.1" && s3.connectedAddress == nil, "connectedAddress: \(peer ?? "nil") while playing, nil after stop")

        // 6) The receiver forgot us: pair-verify refused → keys dropped → a new code is requested.
        if let id = try? store.identity().identifier { receiver.forget(controller: Data(id.utf8)) }
        let s4 = makeSink()
        let e6 = start(s4, ctx)
        check((e6 as? SinkError) == .authenticationRequired && s4.requestedCredential == .onScreenCode
              && store.receiver(deviceID: device.id) == nil && receiver.snapshot({ $0.displayedCodesStore.count }) == codesBefore + 1,
              "receiver forgot this Mac → stored keys dropped, a new code is shown, authenticationRequired")
        // An unattended start never makes the receiver show a code.
        AirPlaySink.cancelPendingPairing(deviceID: device.id)
        let s5 = makeSink()
        s5.allowsPairingPrompt = false
        let t5 = HostClock.now()
        let e7 = start(s5, ctx)
        let dt5 = HostClock.now() - t5
        check(dt5 < 0.05 && s5.pairingLog.first?.hasPrefix("not paired yet") == true,
              String(format: "unattended attempt on an unpaired code receiver fails without connecting (%.1f ms)", dt5 * 1000))
        check((e7 as? SinkError) == .authenticationRequired && receiver.snapshot({ $0.displayedCodesStore.count }) == codesBefore + 1,
              "allowsPairingPrompt = false → authenticationRequired without showing a code")

        check(s5.state == .failed("\(device.name) needs to be paired: it will show a code to enter here."),
              "unattended attempt's state text: \(s5.state)")
        check((AirPlaySink.sinkError(for: AirPlayError.pairingBlocked("x")) as? SinkError).map { if case .unsupported = $0 { return true } else { return false } } == true,
              "pairingBlocked → SinkError.unsupported (not a network error, so not retried)")

        // 8) Unexpected answers surface as clear, typed, non-retried errors (and are logged).
        for (status, expect) in [(401, "authenticationRequired"), (403, "unsupported")] {
            do {
                // Transient, so the session SETUP is the first encrypted request.
                let r = try AirPlay2LoopbackReceiver(config: .init(statusFlags: 0x4, allowTransient: true, name: "Loopback \(status)",
                                                                   setupSessionStatus: status))
                defer { r.stop() }
                let sx = AirPlaySink(device: r.device)
                sx.pairingStore = AirPlayMemoryPairingStore()
                sx.volume = 0
                let ex = start(sx, ctx)
                let kind: String
                switch ex as? SinkError {
                case .authenticationRequired?: kind = "authenticationRequired"
                case .unsupported(let why)?: kind = "unsupported"; info("403 → \(why)")
                default: kind = "\(String(describing: ex))"
                }
                check(kind == expect && (status != 401 || sx.requestedCredential == .password)
                      && (status != 403 || sx.pairingLog.contains { $0.contains("403") }),
                      "SETUP answered \(status) → \(kind)\(status == 401 ? " (requestedCredential .password; challenge logged)" : " (logged: \(sx.pairingLog.last ?? "-"))")")
                stop(sx)
            } catch {
                check(false, "receiver for status \(status): \(error)")
            }
        }

        // 9) A slow session SETUP (a macOS receiver takes ≈ 10 s): the attempt waits, says so, succeeds.
        do {
            let r = try AirPlay2LoopbackReceiver(config: .init(statusFlags: 0x4, allowTransient: true, name: "Loopback slow",
                                                               setupSessionDelay: 4))
            defer { r.stop() }
            let sx = AirPlaySink(device: r.device)
            sx.pairingStore = AirPlayMemoryPairingStore()
            sx.volume = 0
            let noteBox = Box<String?>(nil)
            let watcher = Thread {
                let t0 = HostClock.now()
                while HostClock.now() - t0 < 15 {
                    if let n = sx.connectingNote { noteBox.value = n; break }
                    Thread.sleep(forTimeInterval: 0.1)
                }
            }
            watcher.start()
            let ex = start(sx, ctx)
            let setupS = sx.lastConnectDiagnostics?.setupSessionSeconds ?? -1
            check(ex == nil && sx.state == .playing && setupS > 3.9 && (noteBox.value?.contains("slow to answer") ?? false),
                  String(format: "session SETUP answered after %.1f s → still connects; while waiting: \"%@\"", setupS, noteBox.value ?? "-"))
            stop(sx)
        } catch {
            check(false, "slow receiver: \(error)")
        }
        // 10) Our attempt times out mid-SETUP: the receiver still gets a TEARDOWN for the session it
        //     is creating (after answering the stale SETUP), instead of a vanished sender.
        do {
            let r = try AirPlay2LoopbackReceiver(config: .init(statusFlags: 0x4, allowTransient: true, name: "Loopback slower",
                                                               setupSessionDelay: 3))
            defer { r.stop() }
            let saved = AirPlayTuning.airPlay2SetupTimeout
            AirPlayTuning.airPlay2SetupTimeout = 1.5
            defer { AirPlayTuning.airPlay2SetupTimeout = saved }
            let sx = AirPlaySink(device: r.device)
            sx.pairingStore = AirPlayMemoryPairingStore()
            sx.volume = 0
            let ex = start(sx, ctx)
            let returned = HostClock.now() - (sx.lastConnectDiagnostics?.setupSessionSentAt ?? 0)
            var torn = false
            let deadline = HostClock.now() + 5
            while HostClock.now() < deadline && !torn {
                torn = r.teardowns.contains("session")
                Thread.sleep(forTimeInterval: 0.1)
            }
            check(ex != nil && torn && returned < 1.5 + AirPlayTuning.teardownWait + 0.5,
                  String(format: "SETUP timed out (1.5 s) → start returned %.1f s after sending it (teardown waits ≤ %.1f s); the receiver then got TEARDOWN (session) for the half-made session",
                         returned, AirPlayTuning.teardownWait))
        } catch {
            check(false, "slower receiver: \(error)")
        }

        // 7) Transient-pairing receiver: no code at all.
        do {
            var cfg = AirPlay2LoopbackReceiver.Config()
            cfg.statusFlags = 0x4
            cfg.allowTransient = true
            cfg.name = "SyncCast Loopback AP2 transient"
            let r2 = try AirPlay2LoopbackReceiver(config: cfg)
            defer { r2.stop() }
            let s6 = AirPlaySink(device: r2.device)
            s6.pairingStore = AirPlayMemoryPairingStore()
            s6.volume = 0
            s6.timingProfile.requiredDelay = 1.0
            s6.timingProfile.maxSendAhead = 1.0
            let e8 = start(s6, ctx)
            Thread.sleep(forTimeInterval: 1.0)
            check(e8 == nil && s6.pairingMethod.hasPrefix("transient") && r2.snapshot({ $0.audio.count }) > 50
                  && r2.snapshot({ $0.decryptFailuresStore }) == 0 && r2.snapshot({ $0.displayedCodesStore.isEmpty }),
                  "transient receiver (sf=0x4): transient pair-setup, encrypted session, audio decrypts, no code")
            stop(s6)
        } catch {
            check(false, "transient receiver: \(error)")
        }
    }
}

extension AirPlay2LoopbackTest {
    /// AirPlay 2 at several `requiredDelay` values against the loopback receiver (transient
    /// pairing): per value, how early packets arrive before their intended audible time (the
    /// receiver's whole buffer), resend recovery of withheld packets, sync correctness; then a
    /// live change of the delay on one session. Self-consistency only (same author).
    public static func latencySweep(delays: [Double], seconds: Double, _ check: (Bool, String) -> Void, _ info: (String) -> Void) {
        let receiver: AirPlay2LoopbackReceiver
        do { receiver = try AirPlay2LoopbackReceiver(config: .init(statusFlags: 0x4, allowTransient: true, name: "Loopback AP2 latency")) } catch {
            check(false, "loopback receiver: \(error)"); return
        }
        defer { receiver.stop() }
        info("required  sendAhead  packets  lead min/p5/median ms   withheld→resent  too-late  sync worst  decrypt-fail")
        for d in delays {
            receiver.resetMedia()
            let timeline = AudioTimeline(sampleRate: 44_100)
            let ctx = PlaybackContext(timeline: timeline, presentationDelay: d + 0.06)
            let feeder = PatternFeeder(timeline: timeline)
            feeder.start()
            let sink = AirPlaySink(device: receiver.device)
            sink.pairingStore = AirPlayMemoryPairingStore()
            sink.volume = 0
            sink.timingProfile.requiredDelay = d
            if let e = start(sink, ctx) { check(false, "start at \(d): \(e)"); feeder.stop(); continue }
            Thread.sleep(forTimeInterval: 2)
            sink.simulatePacketLoss(count: 3)
            Thread.sleep(forTimeInterval: max(1, seconds - 2))
            let packets = sink.recentPackets(), syncsSent = sink.recentSyncPackets()
            let st = sink.streamStatistics ?? AirPlayStreamStatistics()
            stop(sink)
            feeder.stop()
            let (audio, syncs, fails) = receiver.snapshot { ($0.audio, $0.syncs, $0.decryptFailuresStore) }
            var byRTP: [UInt32: AirPlayPacketRecord] = [:]
            for p in packets { byRTP[p.rtp] = p }
            let leads = audio.filter { !$0.resent }.compactMap { a in byRTP[a.rtp].map { $0.audibleAt - a.receivedAt } }.sorted()
            var worst = 0.0
            for s in syncs {
                guard let sent = syncsSent.first(where: { $0.rtpLessLatency == s.rtpLessLatency && $0.ntp == s.ntp }),
                      let rec = packets.first(where: { $0.sentAt >= sent.sentAt }) else { continue }
                let g = s.rtpLessLatency &- UInt32(AirPlayTimingProfile.classicDefault.renderOffsetFrames)
                worst = max(worst, abs(NTPClock.hostSeconds(ntp: s.ntp) - (rec.audibleAt + Double(Int32(bitPattern: g &- rec.rtp)) / 44_100)))
            }
            func q(_ p: Double) -> Double { leads.isEmpty ? .nan : leads[min(leads.count - 1, Int(Double(leads.count - 1) * p))] }
            let resentOK = audio.filter(\.resent).count
            info(String(format: "%5.2f s   %5.0f ms  %7d   %6.1f / %6.1f / %6.1f        %d→%d          %d     %5.0f ns   %d",
                        d, st.sendAhead * 1000, audio.count, q(0) * 1000, q(0.05) * 1000, q(0.5) * 1000,
                        st.packetsSimulatedLost, resentOK, st.resendsTooLate, worst * 1e9, fails))
            check(audio.count > 100 && fails == 0 && resentOK >= 3 && worst < 1e-6 && q(0) > 0.02,
                  String(format: "AirPlay 2 at requiredDelay %.2f s: packets arrive ≥ %.0f ms before they are due, withheld packets recovered, sync exact", d, q(0) * 1000))
        }

        // Live change on one session: 0.5 → 0.25 → 1.0 s, as the app does through the engine.
        receiver.resetMedia()
        let timeline = AudioTimeline(sampleRate: 44_100)
        let ctx = PlaybackContext(timeline: timeline, presentationDelay: 0.56)
        let feeder = PatternFeeder(timeline: timeline)
        feeder.start()
        defer { feeder.stop() }
        let sink = AirPlaySink(device: receiver.device)
        sink.pairingStore = AirPlayMemoryPairingStore()
        sink.volume = 0
        sink.timingProfile.requiredDelay = 0.5
        if let e = start(sink, ctx) { check(false, "start: \(e)"); return }
        Thread.sleep(forTimeInterval: 2)

        sink.timingProfile.requiredDelay = 0.25
        ctx.presentationDelay = sink.requiredDelay + 0.06       // what SyncEngine.refreshPresentationDelay() does
        Thread.sleep(forTimeInterval: 2)

        sink.timingProfile.requiredDelay = 1.0
        ctx.presentationDelay = sink.requiredDelay + 0.06
        Thread.sleep(forTimeInterval: 2.5)
        let packets = sink.recentPackets()
        let st = sink.streamStatistics ?? AirPlayStreamStatistics()
        let flushes = receiver.snapshot { $0.flushes.count }
        stop(sink)
        // What the listener gets at each change: the FLUSH stops the old schedule at tc (the
        // first packet sent under the new delay); the receiver had heard up to frame H, resumes at
        // R with frame F. Decrease by Δ: ideally F − H = |Δ| + (R − tc) (programme skipped = |Δ|)
        // with little silence; increase: F ≥ H (nothing replayed), silence ≈ Δ.
        let mapping = timeline.mapping
        let real = packets.filter(\.fromTimeline)
        func change(from old: Double, to new: Double) -> (silence: Double, skipped: Double, replayed: Bool)? {
            guard let i = real.firstIndex(where: { abs($0.audibleAt - mapping.hostTime(atFrame: Double($0.frame)) - new) < 0.002 }) else { return nil }
            let first = real[i]
            let tc = first.sentAt
            let heard = mapping.frame(atHostTime: tc - old)
            let jump = (Double(first.frame) - heard) / 44_100
            let silence = first.audibleAt - tc
            return (silence, jump - silence, jump < -0.001)
        }
        let down = change(from: 0.56, to: 0.31), up = change(from: 0.31, to: 1.06)
        info(String(format: "live change 0.50 → 0.25 s: silence %.0f ms, programme skipped %.0f ms (the decrease is 250); "
                    + "0.25 → 1.00 s: silence %.0f ms (the increase is 750), replayed: %@; FLUSHes %d, re-anchors %d",
                    (down?.silence ?? -1) * 1000, (down?.skipped ?? -1) * 1000, (up?.silence ?? -1) * 1000,
                    up.map { $0.replayed ? "yes" : "no" } ?? "?", flushes, st.reanchors))
        check(st.reanchors == 2 && flushes >= 2 && sink.state == .idle
              && (down.map { $0.silence < 0.13 && abs($0.skipped - 0.25) < 0.03 } ?? false)
              && (up.map { !$0.replayed && abs($0.silence - 0.80) < 0.06 } ?? false),
              "requiredDelay changed while playing: same session, FLUSH + re-anchor; decrease skips ≈ Δ with ≤ 0.13 s silence, increase inserts ≈ Δ of silence, nothing replayed")
    }
}
