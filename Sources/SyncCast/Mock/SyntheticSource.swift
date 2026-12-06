import Foundation
import os
import SyncCastCore

struct SyntheticSourceFailure: LocalizedError {
    var errorDescription: String? { "The captured application stopped producing audio." }
}

/// Generates quiet programme-like material (a chord pad, a soft kick and off-beat hats, with a
/// slow phrase envelope; peaks around −14 dBFS) and delivers it in real time, with contiguous
/// host timestamps, like a capture source. Used by the mock backend and, in place of a process
/// tap, by the live verification (whose sinks play it at volume 0 or into a pipe).
/// Records "mute original" switches like a capture source would apply them.
final class SyntheticSource: AudioSource, MuteSwitchable, @unchecked Sendable {
    let displayName: String
    var onFailure: ((Error) -> Void)?
    /// Main-actor status reports (`.running` once started); set before `start`.
    var statusHandler: (@MainActor (SourceStatus) -> Void)?

    private let failAfter: Double?
    private let queue = DispatchQueue(label: "synccast.mock.source", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private let chunk = 256
    private let buffer: UnsafeMutablePointer<Float>
    private var startHost: Double = 0
    private var delivered: Int64 = 0
    private var rng: UInt32 = 0x9E37_79B9
    private var phases = [Double](repeating: 0, count: 4)
    /// I–vi–IV–V in A, two seconds per chord.
    private let chords: [[Double]] = [[220.0, 277.18, 329.63], [185.0, 220.0, 277.18], [146.83, 185.0, 220.0], [164.81, 207.65, 246.94]]
    private var failed = false
    private let running = OSAllocatedUnfairLock(initialState: false)
    private let mute: OSAllocatedUnfairLock<(current: Bool, switches: [Bool])>

    init(displayName: String, failAfter: Double? = nil, muteOriginal: Bool = false) {
        self.displayName = displayName
        self.failAfter = failAfter
        mute = OSAllocatedUnfairLock(initialState: (muteOriginal, []))
        buffer = .allocate(capacity: 256 * 2)
        buffer.initialize(repeating: 0, count: 256 * 2)
    }

    deinit {
        timer?.cancel()
        buffer.deallocate()
    }

    var isRunning: Bool { running.withLock { $0 } }
    var framesDelivered: Int64 { queue.sync { delivered } }
    var muteOriginal: Bool { mute.withLock { $0.current } }
    /// Live switches applied via `setMuteOriginal`, oldest first.
    var muteSwitches: [Bool] { mute.withLock { $0.switches } }

    func setMuteOriginal(_ value: Bool) {
        mute.withLock { m in
            guard m.current != value else { return }
            m.current = value
            m.switches.append(value)
        }
    }

    /// Reports a condition as a capture source would (self-test).
    func simulateStatus(_ status: SourceStatus) {
        guard let handler = statusHandler else { return }
        Task { @MainActor in handler(status) }
    }

    func start(deliver: @escaping AudioDeliveryHandler) throws {
        queue.sync {
            startHost = HostClock.now()
            delivered = 0
            failed = false
            let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            t.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .milliseconds(1))
            t.setEventHandler { [weak self] in self?.tick(deliver) }
            timer = t
            t.resume()
        }
        running.withLock { $0 = true }
        simulateStatus(.running)
    }

    func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
        }
        running.withLock { $0 = false }
    }

    private func tick(_ deliver: AudioDeliveryHandler) {
        let now = HostClock.now()
        if let failAfter, !failed, now - startHost > failAfter {
            failed = true
            timer?.cancel()
            timer = nil
            running.withLock { $0 = false }
            let handler = onFailure
            DispatchQueue.global().async { handler?(SyntheticSourceFailure()) }
            return
        }
        let sr = MasterFormat.sampleRate
        var due = Int64((now - startHost) * sr) - delivered
        while due >= Int64(chunk) {
            render(frames: chunk, from: delivered)
            deliver(buffer, chunk, startHost + Double(delivered) / sr)
            delivered += Int64(chunk)
            due -= Int64(chunk)
        }
    }

    private func noise() -> Float {
        rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5
        return Float(rng) / Float(UInt32.max) * 2 - 1
    }

    private func render(frames: Int, from start: Int64) {
        let sr = MasterFormat.sampleRate
        for i in 0..<frames {
            let t = Double(start + Int64(i)) / sr
            let chord = chords[Int(t / 2) % chords.count]
            let phrase = 0.7 + 0.3 * sin(2 * .pi * t / 8)
            var pad = 0.0
            for (n, f) in chord.enumerated() {
                phases[n] += 2 * .pi * f / sr
                if phases[n] > 2 * .pi { phases[n] -= 2 * .pi }
                pad += sin(phases[n])
            }
            pad *= 0.022 * phrase

            let beat = t.truncatingRemainder(dividingBy: 0.5)
            let kickEnv = exp(-beat * 18)
            phases[3] += 2 * .pi * (48 + 60 * kickEnv) / sr
            if phases[3] > 2 * .pi { phases[3] -= 2 * .pi }
            let kick = sin(phases[3]) * kickEnv * 0.11 * phrase

            let offBeat = (t + 0.25).truncatingRemainder(dividingBy: 0.5)
            let hat = Double(noise()) * exp(-offBeat * 60) * 0.035

            buffer[i * 2] = Float(pad * 1.15 + kick + hat * 0.6)
            buffer[i * 2 + 1] = Float(pad * 0.85 + kick + hat * 1.2)
        }
    }
}
