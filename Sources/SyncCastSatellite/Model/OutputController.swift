import Foundation
import LocalOutputKit
import os
import SyncCastCore

/// Values the receiver-facing proxy reads on receiver threads.
final class OutputShared: @unchecked Sendable {
    private struct Values {
        var volume: Float = 1
        var syncOffset: Double = 0
        var statistics = "idle"
    }
    private let lock = OSAllocatedUnfairLock(initialState: Values())

    var volume: Float {
        get { lock.withLock { $0.volume } }
        set { lock.withLock { $0.volume = newValue } }
    }
    var syncOffset: Double {
        get { lock.withLock { $0.syncOffset } }
        set { lock.withLock { $0.syncOffset = newValue } }
    }
    var statistics: String {
        get { lock.withLock { $0.statistics } }
        set { lock.withLock { $0.statistics = newValue } }
    }
}

/// The one `AudioSink` the receiver gets per session (`makeSink`). It owns no device: it hands
/// the session's timeline to `OutputController`, which plays it on whichever device is right at
/// the moment and can swap that device underneath without ending the session.
///
/// The receiver calls `start`/`stop` from detached tasks and writes `volume` itself on the main
/// queue; both are fine here (all state is lock-protected or forwarded to the main actor).
final class ProxySink: AudioSink, @unchecked Sendable {
    let descriptor = SinkDescriptor(id: "app.synccast.satellite.output", name: "Satellite output", kind: .local)

    private let shared: OutputShared
    private weak var controller: OutputController?
    private let lock = NSLock()
    private var _state: SinkState = .idle
    private var _onStateChange: ((SinkState) -> Void)?

    init(controller: OutputController, shared: OutputShared) {
        self.controller = controller
        self.shared = shared
    }

    var state: SinkState { lock.withLock { _state } }

    var onStateChange: ((SinkState) -> Void)? {
        get { lock.withLock { _onStateChange } }
        set { lock.withLock { _onStateChange = newValue } }
    }

    /// Owned by `SatelliteModel`'s volume policy: the receiver's own `sink.volume = <sender
    /// volume>` writes are ignored here; the same value reaches the model via `onVolumeChange`
    /// and is applied (or deliberately not) from there.
    var volume: Float {
        get { shared.volume }
        set {}
    }

    /// The user's trim from Settings; the receiver never sets it.
    var syncOffset: Double {
        get { shared.syncOffset }
        set {}
    }

    var requiredDelay: Double { 0 }
    var statistics: String { shared.statistics }

    func start(context: PlaybackContext) async throws {
        report(.connecting)
        guard let controller else { throw SinkError.unreachable("SyncCast Satellite is shutting down.") }
        await controller.attach(self, context: context)
    }

    func stop() async {
        if let controller { await controller.detach(self) }
        report(.idle)
    }

    func report(_ newState: SinkState) {
        let callback: ((SinkState) -> Void)? = lock.withLock {
            guard _state != newState else { return nil }
            _state = newState
            return _onStateChange
        }
        callback?(newState)
    }
}

/// One-shot flag (first claimer wins), for racing a start against its timeout.
final class OnceFlag: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: false)
    func claim() -> Bool { lock.withLock { done in if done { return false }; done = true; return true } }
}

/// Chooses the output device, plays the receiver's timeline on it, and keeps doing so as the
/// world changes:
///
///  * **Selection**: "System Default" follows the default output; a specific device is used
///    whenever it is present and working.
///  * **Switching** (selection change, default change, recovery): the new device's sink is
///    started on the *same* `PlaybackContext` first and the old one is stopped only once the new
///    one runs, so the receiver's session never notices and there is no gap.
///  * **Fallback**: a chosen device that is unplugged or fails is replaced by the system default
///    (or the first non-virtual device); the chosen one is retried with backoff and taken back as
///    soon as it reappears. A device whose start does not return within `startTimeout`
///    (coreaudiod stuck) is abandoned for the rest of the run unless the user picks it again.
@MainActor
final class OutputController {
    struct Fallback: Equatable {
        /// The device the user asked for (or the system default that failed).
        var wantedName: String
        /// Completes "<wantedName> …", e.g. "is disconnected".
        var reason: String
    }

    struct Status: Equatable {
        enum Phase: Equatable {
            case idle
            case starting
            case switching(from: String)
            case playing
            case failed(String)
            case noDevice
        }
        var phase: Phase = .idle
        /// The device that plays — or would play once a sender connects.
        var device: OutputDevice?
        var fallback: Fallback?
        var hasSession = false
    }

    final class Running {
        let device: OutputDevice
        let sink: AudioSink
        init(device: OutputDevice, sink: AudioSink) { self.device = device; self.sink = sink }
    }

    struct Failure {
        var reason: String
        var retryAt: Double
        var attempts: Int
        var blocked: Bool
    }

    enum StartOutcome { case started, failed(String), timedOut }

    let provider: DeviceProvider
    let shared = OutputShared()
    var makeSink: (OutputDevice) -> AudioSink
    var startTimeout: Double = 6
    var retryBase: Double = 8
    /// Main queue; `status` or the device list changed.
    var onChange: (() -> Void)?

    private(set) var status = Status() {
        didSet { if status != oldValue { onChange?() } }
    }
    private(set) var devices: [OutputDevice] = []

    var selection: OutputSelection = .systemDefault {
        didSet {
            guard selection != oldValue else { return }
            // Picking a device again is the user's way of saying "try it now".
            if let uid = selection.uid { failures[uid] = nil }
            reconcile()
        }
    }
    var includeVirtual = false {
        didSet { if includeVirtual != oldValue { onChange?(); reconcile() } }
    }
    var volume: Float = 1 { didSet { applyLevels() } }
    var syncOffset: Double = 0 { didSet { applyLevels() } }
    /// Self-test safety: real sinks always play at volume 0 whatever `volume` says.
    var forceSilent = false { didSet { applyLevels() } }

    private var proxy: ProxySink?
    private var context: PlaybackContext?
    private var current: Running?
    private var pending: Running?
    private var failures: [String: Failure] = [:]
    private var retryWork: DispatchWorkItem?
    private var monitoring = false

    /// Completed device switches (diagnostics / tests).
    private(set) var switchCount = 0
    private(set) var startAttempts = 0

    init(provider: DeviceProvider, makeSink: @escaping (OutputDevice) -> AudioSink) {
        self.provider = provider
        self.makeSink = makeSink
    }

    var activeSink: AudioSink? { current?.sink }
    var activeDevice: OutputDevice? { current?.device }
    var startingDevice: OutputDevice? { pending?.device }
    var lockStatus: LockStatus? { (current?.sink as? LocalOutputSink)?.lockStatus }
    var hasSession: Bool { context != nil }

    /// Devices the picker offers: virtual ones only when allowed (or currently chosen).
    var pickerDevices: [OutputDevice] {
        devices.filter { includeVirtual || !$0.isVirtual || $0.uid == selection.uid }
    }

    func failureReason(for uid: String) -> String? { failures[uid]?.reason }

    // MARK: Lifecycle

    func start() {
        guard !monitoring else { return }
        monitoring = true
        provider.onChange = { [weak self] in self?.devicesChanged() }
        provider.start()
        devicesChanged()
    }

    func devicesChanged() {
        let list = provider.devices()
        let present = Set(list.map(\.uid))
        // A device that went away and came back starts with a clean slate.
        for uid in failures.keys where !present.contains(uid) { failures[uid] = nil }
        let changed = list != devices
        devices = list
        if changed { onChange?() }
        reconcile()
    }

    /// A session began (called by its proxy).
    func attach(_ proxy: ProxySink, context: PlaybackContext) {
        if let old = self.proxy, old !== proxy {
            Log.info("output", "a new session replaces the previous one")
            retire(current); retire(pending)
            current = nil; pending = nil
        }
        self.proxy = proxy
        self.context = context
        reconcile()
    }

    /// The session ended. Waits (bounded) for the device to be released.
    func detach(_ proxy: ProxySink) async {
        guard self.proxy === proxy else { return }
        self.proxy = nil
        context = nil
        let sinks = [current?.sink, pending?.sink].compactMap { $0 }
        current = nil
        pending = nil
        reconcile()
        await Self.stop(sinks, timeout: 3)
    }

    func shutdown() async {
        retryWork?.cancel()
        retryWork = nil
        let sinks = [current?.sink, pending?.sink].compactMap { $0 }
        proxy = nil
        context = nil
        current = nil
        pending = nil
        if monitoring {
            provider.stop()
            provider.onChange = nil
            monitoring = false
        }
        status = Status(phase: .idle, device: status.device)
        await Self.stop(sinks, timeout: 3)
    }

    // MARK: Resolution

    struct Resolution {
        var device: OutputDevice?
        var fallback: Fallback?
        /// The wanted device is present but failing (as opposed to absent).
        var wantedFailure: (OutputDevice, String)?
    }

    func resolve(now: Double = HostClock.now()) -> Resolution {
        func usable(_ d: OutputDevice) -> Bool {
            guard let f = failures[d.uid] else { return true }
            return !f.blocked && now >= f.retryAt
        }
        let candidates = devices.filter(usable)
        func fallback(_ uid: String?) -> OutputDevice? {
            let pool = candidates.filter { $0.uid != uid }
            let real = pool.filter { !$0.isVirtual }
            return real.first(where: \.isDefaultOutput)
                ?? (includeVirtual ? pool.first(where: \.isDefaultOutput) : nil)
                ?? real.first
                ?? (includeVirtual ? pool.first : nil)
        }
        var r = resolveSelection(candidates: candidates, fallback: fallback)
        if r.device == nil, r.wantedFailure == nil,
           let failing = devices.first(where: { !$0.isVirtual && failures[$0.uid] != nil }) ?? devices.first(where: { failures[$0.uid] != nil }) {
            // Devices exist but none works right now: say which one failed rather than "no device".
            r.wantedFailure = (failing, failures[failing.uid]?.reason ?? "is not responding")
        }
        return r
    }

    private func resolveSelection(candidates: [OutputDevice], fallback: (String?) -> OutputDevice?) -> Resolution {
        switch selection {
        case .device(let uid, let name):
            if let d = candidates.first(where: { $0.uid == uid }) { return Resolution(device: d) }
            if let present = devices.first(where: { $0.uid == uid }) {
                let reason = failures[uid]?.reason ?? "is not responding"
                return Resolution(device: fallback(uid), fallback: Fallback(wantedName: present.name, reason: reason),
                                  wantedFailure: (present, reason))
            }
            return Resolution(device: fallback(uid), fallback: Fallback(wantedName: name, reason: "is disconnected"))
        case .systemDefault:
            // The user's system default is honoured even when it is a virtual device.
            if let d = candidates.first(where: \.isDefaultOutput) { return Resolution(device: d) }
            if let def = devices.first(where: \.isDefaultOutput) {
                let reason = failures[def.uid]?.reason ?? "is not responding"
                return Resolution(device: fallback(def.uid), fallback: Fallback(wantedName: def.name, reason: reason),
                                  wantedFailure: (def, reason))
            }
            return Resolution(device: fallback(nil))
        }
    }

    // MARK: Reconciliation

    func reconcile() {
        let r = resolve()
        guard let context, proxy != nil else {
            if let (dev, reason) = r.wantedFailure, r.device == nil {
                status = Status(phase: .failed(reason), device: dev, fallback: nil, hasSession: false)
            } else {
                status = Status(phase: r.device == nil ? .noDevice : .idle, device: r.device, fallback: r.fallback, hasSession: false)
            }
            return
        }
        guard let target = r.device else {
            retire(current); retire(pending)
            current = nil; pending = nil
            if let (dev, reason) = r.wantedFailure {
                status = Status(phase: .failed(reason), device: dev, fallback: nil, hasSession: true)
                proxy?.report(.failed("\(dev.name) \(reason)"))
            } else {
                status = Status(phase: .noDevice, device: nil, fallback: r.fallback, hasSession: true)
                proxy?.report(.failed("No audio output device"))
            }
            return
        }
        if let cur = current, cur.device.uid == target.uid {
            if let p = pending { retire(p); pending = nil }
            status = Status(phase: .playing, device: target, fallback: r.fallback, hasSession: true)
            return
        }
        if let p = pending {
            if p.device.uid == target.uid { return }
            retire(p)
            pending = nil
        }
        launch(target, context: context, fallback: r.fallback)
    }

    private var effectiveVolume: Float { forceSilent ? 0 : volume }

    private func applyLevels() {
        shared.volume = volume
        shared.syncOffset = syncOffset
        for run in [current, pending] {
            run?.sink.volume = effectiveVolume
            run?.sink.syncOffset = syncOffset
        }
    }

    private func launch(_ device: OutputDevice, context: PlaybackContext, fallback: Fallback?) {
        let sink = makeSink(device)
        sink.volume = effectiveVolume
        sink.syncOffset = syncOffset
        let run = Running(device: device, sink: sink)
        sink.onStateChange = { [weak self, weak run] state in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let run else { return }
                    self.sinkStateChanged(run, state)
                }
            }
        }
        pending = run
        startAttempts += 1
        if let cur = current {
            status = Status(phase: .switching(from: cur.device.name), device: device, fallback: fallback, hasSession: true)
        } else {
            status = Status(phase: .starting, device: device, fallback: fallback, hasSession: true)
        }
        Log.info("output", "starting \(device.name)\(current.map { " (switching from \($0.device.name))" } ?? "")")
        let timeout = startTimeout
        Task { [weak self] in
            let outcome = await OutputController.startSink(sink, context: context, timeout: timeout)
            self?.launchFinished(run, outcome: outcome)
        }
    }

    private func launchFinished(_ run: Running, outcome: StartOutcome) {
        guard pending === run else {
            // Superseded while starting (another device, session ended): make sure it is silent.
            if case .started = outcome { retire(run) }
            return
        }
        pending = nil
        switch outcome {
        case .started:
            let old = current
            current = run
            failures[run.device.uid] = nil
            if let old {
                switchCount += 1
                retire(old)
                Log.info("output", "switched \(old.device.name) → \(run.device.name)")
            }
            proxy?.report(.playing)
            reconcile()
        case .failed(let why):
            Log.warn("output", "\(run.device.name) failed to start: \(why)")
            recordFailure(run.device, reason: Self.friendly(why), blocked: false)
            retire(run)
            if current == nil { proxy?.report(.connecting) }
            reconcile()
        case .timedOut:
            let seconds = startTimeout >= 1 ? "\(Int(startTimeout.rounded())) seconds" : String(format: "%.1f seconds", startTimeout)
            let reason = "didn't respond within \(seconds)"
            Log.warn("output", "\(run.device.name) \(reason); not trying it again automatically")
            recordFailure(run.device, reason: reason, blocked: true)
            retire(run)
            if current == nil { proxy?.report(.connecting) }
            reconcile()
        }
    }

    private func sinkStateChanged(_ run: Running, _ state: SinkState) {
        guard current === run, case .failed(let why) = state else { return }
        Log.warn("output", "\(run.device.name) stopped: \(why)")
        current = nil
        recordFailure(run.device, reason: Self.friendly(why), blocked: false)
        retire(run)
        proxy?.report(.connecting)
        reconcile()
    }

    private func recordFailure(_ device: OutputDevice, reason: String, blocked: Bool) {
        let attempts = (failures[device.uid]?.attempts ?? 0) + 1
        let delay = min(retryBase * pow(2, Double(attempts - 1)), 60)
        failures[device.uid] = Failure(reason: reason, retryAt: blocked ? .infinity : HostClock.now() + delay,
                                       attempts: attempts, blocked: blocked)
        scheduleRetry()
    }

    private func scheduleRetry() {
        retryWork?.cancel()
        retryWork = nil
        guard let next = failures.values.filter({ !$0.blocked }).map(\.retryAt).min() else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.retryWork = nil
                self?.reconcile()
                self?.scheduleRetry()
            }
        }
        retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, next - HostClock.now()), execute: work)
    }

    /// Stops a sink without waiting (its start may still be in flight; a sink's own queue orders
    /// the stop after it).
    private func retire(_ run: Running?) {
        guard let sink = run?.sink else { return }
        sink.onStateChange = nil
        Task.detached { await sink.stop() }
    }

    func refreshStatistics() {
        if let cur = current {
            shared.statistics = cur.sink.statistics
        } else if let p = pending {
            shared.statistics = "starting \(p.device.name)…"
        } else {
            shared.statistics = "idle"
        }
    }

    // MARK: Helpers

    /// Starts `sink`, giving up after `timeout` (a stuck coreaudiod can hold `start` for minutes).
    /// A sink that starts after the deadline is stopped again so nothing plays unowned.
    nonisolated static func startSink(_ sink: AudioSink, context: PlaybackContext, timeout: Double) async -> StartOutcome {
        let once = OnceFlag()
        return await withCheckedContinuation { (cont: CheckedContinuation<StartOutcome, Never>) in
            Task.detached {
                do {
                    try await sink.start(context: context)
                    if once.claim() { cont.resume(returning: .started) } else { await sink.stop() }
                } catch {
                    if once.claim() { cont.resume(returning: .failed(String(describing: error))) }
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if once.claim() { cont.resume(returning: .timedOut) }
            }
        }
    }

    /// Stops sinks, waiting at most `timeout`.
    nonisolated static func stop(_ sinks: [AudioSink], timeout: Double) async {
        guard !sinks.isEmpty else { return }
        let once = OnceFlag()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            Task.detached {
                for s in sinks { await s.stop() }
                if once.claim() { cont.resume() }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if once.claim() { cont.resume() }
            }
        }
    }

    /// Sink failure text → phrase completing "<device> …".
    static func friendly(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("disconnected") || lower.contains("not found") { return "is disconnected" }
        if lower.contains("did not start io") { return "didn't start playing" }
        if lower.contains("stopped delivering io") { return "stopped responding" }
        if lower.contains("no output channels") { return "has no output channels" }
        if lower.contains("unsupported") { return "uses an audio format Satellite can't play" }
        return "failed (\(raw))"
    }
}
