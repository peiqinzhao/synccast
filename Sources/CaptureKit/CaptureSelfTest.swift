import Darwin
import Foundation
import SyncCastCore

/// Offline checks of the converter and the delivery gate (no devices, no permissions).
public enum CaptureSelfTest {
    public static func run() -> (passed: Bool, lines: [String]) {
        var lines: [String] = []
        var ok = true
        func check(_ cond: Bool, _ msg: String) {
            lines.append((cond ? "PASS " : "FAIL ") + msg)
            if !cond { ok = false }
        }

        for rate in [48_000, 44_100, 96_000, 88_200, 24_000, 16_000, 32_000, 192_000] {
            let r = PolyphaseResampler(inputRate: rate, maxInputFrames: 4096)
            // Tone gain at 1 kHz and 18 kHz (passband), 23.5 kHz leakage (stopband, if representable).
            // Returns the output amplitude and the timing error (s) of the output against the input
            // sine evaluated at the time-stamp position τ(k) of each output frame.
            func measure(_ hz: Double) -> (amplitude: Double, timeError: Double) {
                r.reset()
                let total = rate * 2 / 4096 * 4096
                var out = [Float](repeating: 0, count: (r.maxOutputFrames(forInput: total) + 16) * 2)
                var l = [Float](repeating: 0, count: 4096), rr = [Float](repeating: 0, count: 4096)
                var produced = 0
                var n = 0
                while n < total {
                    for i in 0..<4096 { l[i] = Float(sin(2 * Double.pi * hz * Double(n + i) / Double(rate))); rr[i] = l[i] }
                    produced += out.withUnsafeMutableBufferPointer { o in
                        r.process(left: l, right: rr, frameCount: 4096, output: o.baseAddress! + produced * 2)
                    }
                    n += 4096
                }
                // Steady state (second half): amplitude and phase against sin(2πf·τ(k)/rate).
                var sum = 0.0, sp = 0.0, cp = 0.0
                let from = produced / 2
                for k in from..<produced {
                    let y = Double(out[k * 2])
                    sum += y * y
                    let phi = 2 * Double.pi * hz * r.inputPosition(ofOutputFrame: Int64(k)) / Double(rate)
                    sp += y * sin(phi); cp += y * cos(phi)
                }
                return ((2 * sum / Double(produced - from)).squareRoot(), atan2(cp, sp) / (2 * Double.pi * hz))
            }
            func gain(_ hz: Double) -> Double { measure(hz).amplitude }
            let m1k = measure(1000)
            let g1k = 20 * log10(m1k.amplitude)
            check(abs(g1k) < 0.01, String(format: "%6d Hz: 1 kHz gain %+.4f dB (L/M %d/%d, %d taps/phase, delay %.3f in-frames)",
                                          rate, g1k, r.up, r.down, r.tapsPerPhase, r.delayInputFrames))
            let m7k = measure(min(7000, Double(min(rate, 44_100)) * 0.3))
            check(abs(m1k.timeError) < 1e-7 && abs(m7k.timeError) < 1e-7,
                  String(format: "%6d Hz: output timing vs τ(k) (sine phase): %+.4f µs @1 kHz, %+.4f µs @%.0f Hz",
                         rate, m1k.timeError * 1e6, m7k.timeError * 1e6, min(7000, Double(min(rate, 44_100)) * 0.3)))
            if !r.isPassthrough {
                let passEdge = min(Double(rate), 44_100) / 2 * 0.86
                let gp = 20 * log10(gain(passEdge))
                check(abs(gp) < 0.05, String(format: "%6d Hz: %.0f Hz (passband) gain %+.4f dB", rate, passEdge, gp))
                if rate > 44_100 {
                    let stop = min(Double(rate) / 2 - 500, 23_500)
                    let gs = 20 * log10(max(gain(stop), 1e-12))
                    check(gs < -90, String(format: "%6d Hz: %.0f Hz (stopband, would alias) gain %.1f dB", rate, stop, gs))
                }
            }

            // Impulse timing: an impulse at input frame N0 must come out at the output frame whose
            // input position τ(k) equals N0.
            r.reset()
            let n0 = 1000 + rate % 7
            var l = [Float](repeating: 0, count: 4096), rr = [Float](repeating: 0, count: 4096)
            l[n0] = 1; rr[n0] = 1
            var out = [Float](repeating: 0, count: r.maxOutputFrames(forInput: 4096) * 2)
            let produced = out.withUnsafeMutableBufferPointer { r.process(left: l, right: rr, frameCount: 4096, output: $0.baseAddress!) }
            var best = 0
            for k in 0..<produced where abs(out[k * 2]) > abs(out[best * 2]) { best = k }
            // Parabolic refinement of the peak, then convert to input position.
            let a = Double(out[max(0, best - 1) * 2]), b = Double(out[best * 2]), c = Double(out[min(produced - 1, best + 1) * 2])
            let delta = (a - 2 * b + c) != 0 ? 0.5 * (a - c) / (a - 2 * b + c) : 0
            let tauA = r.inputPosition(ofOutputFrame: Int64(best))
            let tauB = r.inputPosition(ofOutputFrame: Int64(best + 1))
            let tau = tauA + delta * (tauB - tauA)
            let errUS = (tau - Double(n0)) / Double(rate) * 1e6
            // Parabolic peak picking on a band-limited pulse is only good to a few µs; the sine-phase
            // check above is the precise one.
            check(abs(errUS) < 5.0, String(format: "%6d Hz: impulse peak position error %+.3f µs", rate, errUS))
        }

        // Delivery gate: gaps are filled, overlaps trimmed, timeline stays continuous.
        do {
            var deliveredFrames = 0
            var maxErr = 0.0
            var expected = -1.0
            let spf = 1.0 / 44_100
            let gate = DeliveryGate { _, n, t in
                if expected >= 0 { maxErr = max(maxErr, abs(t - expected)) }
                expected = t + Double(n) * spf
                deliveredFrames += n
            }
            gate.prefer(session: 1)
            let buf = UnsafeMutablePointer<Float>.allocate(capacity: 2048 * 2)
            buf.initialize(repeating: 0, count: 4096)
            defer { buf.deallocate() }
            var t = 1000.0
            for _ in 0..<10 { gate.submit(session: 1, buffer: buf, frames: 512, hostTime: t, secondsPerFrame: spf); t += 512 * spf }
            t += 0.050                                       // 50 ms gap → filled
            gate.submit(session: 1, buffer: buf, frames: 512, hostTime: t, secondsPerFrame: spf); t += 512 * spf
            gate.prefer(session: 2)
            gate.submit(session: 1, buffer: buf, frames: 512, hostTime: t, secondsPerFrame: spf)  // old session still accepted
            t += 512 * spf
            gate.submit(session: 2, buffer: buf, frames: 512, hostTime: t - 0.004, secondsPerFrame: spf)  // overlaps 4 ms → trimmed
            gate.submit(session: 1, buffer: buf, frames: 512, hostTime: t + 512 * spf, secondsPerFrame: spf)  // retired → ignored
            let s = gate.stats()
            check(maxErr < spf, String(format: "gate: continuity max error %.2f µs over gaps/overlaps/switch", maxErr * 1e6))
            check(s.gapFills == 1 && abs(Double(s.gapFillFrames) - 0.050 * 44_100) <= 1,
                  "gate: 50 ms gap filled with \(s.gapFillFrames) frames")
            check(s.trims == 1 && abs(Double(s.trimmedFrames) - 0.004 * 44_100) <= 1, "gate: 4 ms overlap trimmed \(s.trimmedFrames) frames")
            check(s.ignoredBuffers == 1 && s.sessionSwitches == 1, "gate: retired session ignored after switch")
        }
        networkChecks(check)
        return (ok, lines)
    }

    /// Address normalisation and the socket-table reader (on this process's own loopback socket).
    private static func networkChecks(_ check: (Bool, String) -> Void) {
        let v4 = IPAddress("192.0.2.15"), mapped = IPAddress("::ffff:192.0.2.15")
        check(v4 != nil && v4 == mapped && v4?.isV6 == false && v4?.description == "192.0.2.15",
              "address: IPv4-mapped IPv6 equals IPv4 (\(mapped?.description ?? "nil"))")
        // The same link-local host as getaddrinfo spells it (scope in sin6_scope_id) and as the
        // kernel's socket table does (KAME: interface index in bytes 2–3).
        let scoped = IPAddress("fe80::4a1:22ff:fe33:4455%en0"), kame = IPAddress("fe80:b::4a1:22ff:fe33:4455")
        check(scoped != nil && scoped == kame && scoped?.isLinkLocal == true,
              "address: link-local with and without embedded scope compare equal (\(kame?.description ?? "nil"))")
        check(IPAddress("fe80::1") != IPAddress("fe80::2") && IPAddress("2001:db8::1")?.isLinkLocal == false
              && IPAddress("127.0.0.1")?.isLoopback == true && IPAddress("::1")?.isLoopback == true && IPAddress("nonsense") == nil,
              "address: distinct hosts differ; loopback / link-local classified; garbage rejected")
        check(ProcessNetwork.resolve(host: "10.1.2.3") == [IPAddress("10.1.2.3")!], "resolve: a literal resolves to itself without a lookup")
        let sel = ProcessSelection(bundleIDs: ["a"]).union(ProcessSelection(pids: [7]))
        check(sel.bundleIDs == ["a"] && sel.pids == [7] && !sel.isEmpty && ProcessSelection.none.isEmpty, "process selection: union / empty")

        // Own socket table: listen on loopback, connect to it, find the peer.
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        let client = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(listener); close(client) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, len) } } == 0
        _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &len) } }
        let connected = bound && listen(listener, 1) == 0
            && withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(client, $0, len) } } == 0
        let t0 = HostClock.now()
        let peers = ProcessNetwork.remoteAddresses(ofPID: getpid())
        let dt = HostClock.now() - t0
        check(connected && peers.contains(IPAddress("127.0.0.1")!),
              String(format: "socket table: own pid's peers include the loopback connection (%d peer(s), %.0f µs)", peers.count, dt * 1e6))
    }
}
