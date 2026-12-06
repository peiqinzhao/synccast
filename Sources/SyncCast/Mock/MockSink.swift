import Foundation
import os
import SyncCastCore

/// A speaker that never touches hardware but honours the `AudioSink` contract: it connects
/// asynchronously, reads the timeline at `t(f) + presentationDelay + syncOffset` on its own
/// clock, re-locks on mapping epoch changes, and reports state changes and statistics.
final class MockSink: AudioSink, SinkFailureCause, CredentialRequesting, NetworkBufferAdjustable, StreamHealthReporting,
                      @unchecked Sendable {
    struct Behavior {
        var connectDelay: Double
        var requiredDelay: Double
        /// `start` throws this after `connectDelay`.
        var failure: Error?
        var expectedPassword: String?
        /// Fails with "Connection lost" (`SinkError.unreachable`) this long after it started playing.
        var dropAfter: Double?
        /// Pairs once with a code shown on its (simulated) screen, like an AirPlay 2 Apple TV:
        /// see `MockPairing`.
        var pairsWithCode = false
        /// Network speakers: the smallest buffer it accepts (its `requiredDelay` never goes below).
        var minimumBuffer: Double?
        /// Network speakers: with a buffer below this, the stream loses a packet now and then
        /// (counted as unrecovered in `streamHealth`).
        var gapsBelowBuffer: Double?
    }

    private struct Status {
        var state: SinkState = .idle
        var volume: Float = 1
        var syncOffset: Double = 0
        var stopRequested = false
        var framesPlayed: Int64 = 0
        var packets: Int = 0
        var relocks: Int = 0
        var underruns: Int = 0
        var lastRMS: Float = 0
        var delayAtStart: Double = -1
        var lastPresentationDelay: Double = 0
        var startCount = 0
        var stopCount = 0
        var requiredDelay: Double = 0
        var networkBuffer: Double?
        var unrecovered = 0
        var failureCause: Error?
        var credentialRequest: SpeakerCredential?
    }

    let descriptor: SinkDescriptor
    let behavior: Behavior
    let password: String?
    /// What the app passed to `makeSink` (tests check unattended attempts never show a code).
    let options: SinkOptions
    private let pairing: MockPairing?
    var onStateChange: ((SinkState) -> Void)?

    private let status = OSAllocatedUnfairLock(initialState: Status())
    private let queue: DispatchQueue
    private var timer: DispatchSourceTimer?
    private let chunkFrames = 352
    private let scratch: UnsafeMutablePointer<Float>
    private var cursor: Int64 = 0
    private var epoch: UInt64 = .max
    private var playStartHost: Double = 0

    init(descriptor: SinkDescriptor, behavior: Behavior, options: SinkOptions, pairing: MockPairing? = nil) {
        self.descriptor = descriptor
        self.behavior = behavior
        self.password = options.password
        self.options = options
        self.pairing = pairing
        queue = DispatchQueue(label: "synccast.mock.sink.\(descriptor.id)", qos: .userInitiated)
        scratch = .allocate(capacity: 8192 * 2)
        status.withLock {
            $0.networkBuffer = options.networkBuffer
            $0.requiredDelay = Self.required(behavior, options.networkBuffer)
        }
    }

    deinit {
        timer?.cancel()
        scratch.deallocate()
    }

    var state: SinkState { status.withLock { $0.state } }
    var volume: Float {
        get { status.withLock { $0.volume } }
        set { status.withLock { $0.volume = newValue } }
    }
    var syncOffset: Double {
        get { status.withLock { $0.syncOffset } }
        set { status.withLock { $0.syncOffset = newValue } }
    }
    var requiredDelay: Double { status.withLock { $0.requiredDelay } }

    private static func required(_ b: Behavior, _ buffer: Double?) -> Double {
        max(buffer ?? b.requiredDelay, b.minimumBuffer ?? 0)
    }

    var networkBuffer: Double? {
        get { status.withLock { $0.networkBuffer } }
        set {
            let b = behavior
            status.withLock {
                $0.networkBuffer = newValue
                $0.requiredDelay = Self.required(b, newValue)
            }
        }
    }

    var streamHealth: StreamHealth? {
        guard descriptor.kind != .local else { return nil }
        return status.withLock { s in
            s.state == .playing ? StreamHealth(packetsSent: s.packets, unrecovered: s.unrecovered) : nil
        }
    }
    var failureCause: Error? { status.withLock { $0.failureCause } }
    var credentialRequest: SpeakerCredential? { status.withLock { $0.credentialRequest } }

    /// Self-test: the sink's requirement changes while it plays (owner must refresh the delay).
    func setRequiredDelay(_ seconds: Double) { status.withLock { $0.requiredDelay = seconds } }

    /// Self-test: the device / connection goes away while playing.
    func simulateFailure(_ error: SinkError) {
        queue.sync {
            timer?.cancel()
            timer = nil
        }
        status.withLock { $0.failureCause = error }
        setState(.failed(error.errorDescription ?? "\(error)"))
    }

    /// The presentation delay in force when `start` began (self-test: must be ≥ requiredDelay).
    var delayAtStart: Double { status.withLock { $0.delayAtStart } }
    var startCount: Int { status.withLock { $0.startCount } }
    var stopCount: Int { status.withLock { $0.stopCount } }
    var framesPlayed: Int64 { status.withLock { $0.framesPlayed } }

    var statistics: String {
        let s = status.withLock { $0 }
        let level = s.lastRMS > 0 ? String(format: "%.0f dBFS", 20 * log10(s.lastRMS)) : "silence"
        let delay = String(format: "%.0f ms", (s.lastPresentationDelay + s.syncOffset) * 1000)
        if descriptor.kind == .local {
            return "\(s.packets.formatted()) buffers · \(s.underruns) underruns · \(s.relocks) re-locks · plays at +\(delay) · \(level)"
        }
        let lost = s.unrecovered > 0 ? " · \(s.unrecovered) lost" : ""
        return "\(s.packets.formatted()) packets sent · 0 resent\(lost) · \(s.relocks) re-locks · plays at +\(delay) · \(level)"
    }

    private func setState(_ new: SinkState) {
        let changed = status.withLock { s -> Bool in
            guard s.state != new else { return false }
            s.state = new
            return true
        }
        if changed { onStateChange?(new) }
    }

    func start(context: PlaybackContext) async throws {
        status.withLock {
            $0.stopRequested = false
            $0.startCount += 1
            $0.delayAtStart = context.presentationDelay
        }
        setState(.connecting)

        // Connect in small steps so `stop()` / cancellation abort promptly.
        let deadline = HostClock.now() + behavior.connectDelay
        while HostClock.now() < deadline {
            if status.withLock({ $0.stopRequested }) || Task.isCancelled {
                setState(.idle)
                throw CancellationError()
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        if let expected = behavior.expectedPassword, password != expected {
            let error: SinkError = password == nil ? .authenticationRequired : .authenticationFailed
            status.withLock { $0.failureCause = error; $0.credentialRequest = .password }
            setState(.failed(error.errorDescription!))
            throw error
        }
        if behavior.pairsWithCode, let pairing, !pairing.isPaired(descriptor.id) {
            try pair(pairing)
        }
        if let failure = behavior.failure {
            status.withLock { $0.failureCause = failure }
            setState(.failed(describeError(failure)))
            throw failure
        }
        if status.withLock({ $0.stopRequested }) {
            setState(.idle)
            throw CancellationError()
        }
        beginPulling(context)
        setState(.playing)
    }

    /// The AirPlay 2 one-time pairing as AirPlayKit does it: a code typed for the connection on
    /// which the speaker showed it pairs (or counts as a failed attempt); without one, the speaker
    /// is asked to show a code — only if the attempt may — and `start` throws
    /// `authenticationRequired` with `credentialRequest == .pairingCode`.
    private func pair(_ pairing: MockPairing) throws {
        let id = descriptor.id
        if let code = options.pairingCode, let shown = pairing.take(id) {
            if code == shown {
                pairing.pair(id)
                return
            }
            pairing.recordFailure(id)
            status.withLock { $0.failureCause = SinkError.authenticationFailed }
            setState(.failed("That code was not accepted."))
            throw SinkError.authenticationFailed
        }
        // No code, or nothing waits for it (it expired): still waiting → no new code; else show
        // one if allowed.
        if pairing.pendingCode(id) == nil && options.mayShowPairingCode { pairing.show(id) }
        status.withLock { $0.failureCause = SinkError.authenticationRequired; $0.credentialRequest = .pairingCode }
        setState(.failed("Pairing needed"))
        throw SinkError.authenticationRequired
    }

    func stop() async {
        status.withLock {
            $0.stopRequested = true
            $0.stopCount += 1
        }
        queue.sync {
            timer?.cancel()
            timer = nil
        }
        setState(.idle)
    }

    private func beginPulling(_ context: PlaybackContext) {
        queue.sync {
            playStartHost = HostClock.now()
            epoch = .max
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: .milliseconds(8))
            t.setEventHandler { [weak self] in self?.pull(context) }
            timer = t
            t.resume()
        }
    }

    /// Plays (reads) everything due by now: frame f is due at mapping.hostTime(f) + delay + offset.
    private func pull(_ context: PlaybackContext) {
        let (offset, delay) = status.withLock { ($0.syncOffset, context.presentationDelay) }
        let mapping = context.timeline.mapping
        let now = HostClock.now()
        if let drop = behavior.dropAfter, now - playStartHost > drop {
            timer?.cancel()
            timer = nil
            status.withLock { $0.failureCause = SinkError.unreachable("Connection lost") }
            setState(.failed("Connection lost"))
            return
        }
        guard mapping.isValid else {
            status.withLock { $0.lastPresentationDelay = delay; $0.lastRMS = 0 }
            return
        }
        let due = Int64(mapping.frame(atHostTime: now - delay - offset).rounded(.down))
        var relocked = false
        if mapping.epoch != epoch || abs(due - cursor) > Int64(MasterFormat.sampleRate * 0.25) {
            if epoch != .max { relocked = true }
            epoch = mapping.epoch
            cursor = due
        }
        var packets = 0
        var frames: Int64 = 0
        var sumSquares: Float = 0
        var underruns = 0
        var counted = 0
        while due - cursor >= Int64(chunkFrames) {
            let got = context.timeline.read(from: cursor, into: scratch, frameCount: chunkFrames)
            if got < chunkFrames { underruns += 1 }
            for i in 0..<(chunkFrames * 2) { sumSquares += scratch[i] * scratch[i] }
            counted += chunkFrames * 2
            cursor += Int64(chunkFrames)
            frames += Int64(chunkFrames)
            packets += 1
        }
        let rms: Float? = counted > 0 ? (sumSquares / Float(counted)).squareRoot() : nil
        let (newFrames, newPackets, newUnderruns, didRelock) = (frames, packets, underruns, relocked)
        let gapsBelow = behavior.gapsBelowBuffer
        status.withLock { s in
            s.framesPlayed += newFrames
            // Below its comfortable buffer the stream loses about one packet in 40.
            if let limit = gapsBelow, let buffer = s.networkBuffer, buffer < limit {
                let before = s.packets / 40
                if (s.packets + newPackets) / 40 > before { s.unrecovered += 1 }
            }
            s.packets += newPackets
            s.underruns += newUnderruns
            if didRelock { s.relocks += 1 }
            if let rms { s.lastRMS = rms }
            s.lastPresentationDelay = delay
        }
    }
}

/// Simulated AirPlay 2 one-time pairing of the demo speakers: which are paired, which show a code
/// right now (a connection waits for it), every code shown. Thread-safe (sinks start off the
/// main actor).
final class MockPairing: @unchecked Sendable {
    private let lock = NSLock()
    private var paired: Set<String> = []
    private var pending: [String: String] = [:]
    private var shown: [String: [String]] = [:]
    private var failures: [String: Int] = [:]

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    func isPaired(_ id: String) -> Bool { locked { paired.contains(id) } }
    /// The code on the speaker's screen while a connection waits for it.
    func pendingCode(_ id: String) -> String? { locked { pending[id] } }
    /// Every code the speaker was asked to show, oldest first.
    func codesShown(_ id: String) -> [String] { locked { shown[id] ?? [] } }
    func failedAttempts(_ id: String) -> Int { locked { failures[id] ?? 0 } }

    @discardableResult
    func show(_ id: String) -> String {
        let code = String(format: "%04d", Int.random(in: 0...9999))
        locked {
            pending[id] = code
            shown[id, default: []].append(code)
        }
        return code
    }

    /// The waiting connection, used up by the attempt that submits a code.
    func take(_ id: String) -> String? { locked { pending.removeValue(forKey: id) } }
    func cancel(_ id: String) { locked { _ = pending.removeValue(forKey: id) } }
    func pair(_ id: String) { locked { _ = paired.insert(id) } }
    func forget(_ id: String) { locked { _ = paired.remove(id) } }
    func recordFailure(_ id: String) { locked { failures[id, default: 0] += 1 } }
}
