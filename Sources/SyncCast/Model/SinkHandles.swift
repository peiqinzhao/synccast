import Foundation
import os
import SyncCastCore

// `SyncEngine` is main-actor isolated, so the app calls it directly; the old FIFO driver is gone.
// What still matters is that no engine call ever blocks the main actor on a device: Core Audio
// can park a device start or a tap teardown for minutes. Sinks and sources are therefore handed
// to the engine wrapped in these handles, whose start/stop only *launch* the real work.

/// What the app registers with `SyncEngine` in place of a backend sink: forwards everything to
/// the real sink, except that `start` only launches the real `start` and returns, and `stop` only
/// launches the real `stop`. The outcome of the real start is reported once via `onConnectResult`:
/// nil (connected), its error, or `StartTimeout` if it has not returned within `startTimeout`.
final class ManagedSink: AudioSink, SinkFailureCause, CredentialRequesting, NetworkBufferAdjustable, StreamHealthReporting,
                         @unchecked Sendable {
    struct StartTimeout: LocalizedError {
        let name: String
        var errorDescription: String? { "\(name) is not responding." }
    }

    let inner: AudioSink
    let startTimeout: Double

    /// Main-actor callback with the outcome of the real `start` (nil = connected). Not called if
    /// the sink was stopped before it was started.
    var onConnectResult: (@MainActor (Error?) -> Void)?

    private struct Tasks {
        var connect: Task<Void, Never>?
        var stop: Task<Void, Never>?
        var reported = false
    }
    private let tasks = OSAllocatedUnfairLock(initialState: Tasks())

    init(inner: AudioSink, startTimeout: Double) {
        self.inner = inner
        self.startTimeout = startTimeout
    }

    var descriptor: SinkDescriptor { inner.descriptor }
    var state: SinkState { inner.state }
    var onStateChange: ((SinkState) -> Void)? {
        get { inner.onStateChange }
        set { inner.onStateChange = newValue }
    }
    var volume: Float {
        get { inner.volume }
        set { inner.volume = newValue }
    }
    var syncOffset: Double {
        get { inner.syncOffset }
        set { inner.syncOffset = newValue }
    }
    var requiredDelay: Double { inner.requiredDelay }
    var statistics: String { inner.statistics }
    var failureCause: Error? { (inner as? SinkFailureCause)?.failureCause }
    var credentialRequest: SpeakerCredential? { (inner as? CredentialRequesting)?.credentialRequest }
    var networkBuffer: Double? {
        get { (inner as? NetworkBufferAdjustable)?.networkBuffer }
        set { (inner as? NetworkBufferAdjustable)?.networkBuffer = newValue }
    }
    var streamHealth: StreamHealth? { (inner as? StreamHealthReporting)?.streamHealth }

    func start(context: PlaybackContext) async throws {
        let inner = self.inner
        let callback = onConnectResult
        let timeout = startTimeout
        let name = descriptor.name
        tasks.withLock { t in
            guard t.stop == nil, t.connect == nil else { return }
            t.connect = Task.detached { [weak self] in
                var failure: Error?
                do { try await inner.start(context: context) } catch { failure = error }
                if self?.claimReport() ?? false, let callback { await callback(failure) }
            }
            Task.detached { [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                if self?.claimReport() ?? false, let callback { await callback(StartTimeout(name: name)) }
            }
        }
    }

    private func claimReport() -> Bool {
        tasks.withLock { t in
            if t.reported || t.stop != nil { return false }
            t.reported = true
            return true
        }
    }

    func stop() async {
        beginStop()
    }

    /// Starts tearing down the real sink (idempotent) and returns the teardown task at once. A
    /// teardown queued behind a hung start finishes only when that start returns.
    @discardableResult
    func beginStop() -> Task<Void, Never> {
        let inner = self.inner
        return tasks.withLock { t in
            if let existing = t.stop { return existing }
            t.connect?.cancel()
            let task = Task.detached { await inner.stop() }
            t.stop = task
            return task
        }
    }
}

/// What the app hands to `SyncEngine.setSource` in place of a backend source. `stop()` returns at
/// once: it closes the delivery gate — after it returns, not one more buffer reaches the engine,
/// so the timeline keeps exactly one writer — and tears the real source down in the background.
final class GatedSource: AudioSource, @unchecked Sendable {
    /// Retained by the delivery closure, so it outlives this handle while the real source winds down.
    private final class Gate: @unchecked Sendable {
        let lock: UnsafeMutablePointer<os_unfair_lock_s>
        var open = false                     // guarded by `lock`

        init() {
            lock = .allocate(capacity: 1)
            lock.initialize(to: os_unfair_lock_s())
        }

        deinit {
            lock.deinitialize(count: 1)
            lock.deallocate()
        }

        func set(_ value: Bool) {
            os_unfair_lock_lock(lock)
            open = value
            os_unfair_lock_unlock(lock)
        }
    }

    let inner: AudioSource
    private let gate = Gate()
    private let stopLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    init(_ inner: AudioSource) {
        self.inner = inner
    }

    var displayName: String { inner.displayName }
    var onFailure: ((Error) -> Void)? {
        get { inner.onFailure }
        set { inner.onFailure = newValue }
    }

    func start(deliver: @escaping AudioDeliveryHandler) throws {
        let gate = self.gate
        gate.set(true)
        // Real-time thread: one uncontended unfair lock around the engine's own handler; stop()
        // takes it only to flip `open`.
        try inner.start { buffer, frames, hostTime in
            os_unfair_lock_lock(gate.lock)
            if gate.open { deliver(buffer, frames, hostTime) }
            os_unfair_lock_unlock(gate.lock)
        }
    }

    func stop() {
        gate.set(false)
        let inner = self.inner
        stopLock.withLock { task in
            if task == nil { task = Task.detached { inner.stop() } }
        }
    }

    /// The background teardown once `stop` ran.
    var stopped: Task<Void, Never>? { stopLock.withLock { $0 } }
}
