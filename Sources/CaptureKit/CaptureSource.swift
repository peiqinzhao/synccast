import AppKit
import CoreAudio
import Foundation
import os
import SyncCastCore

/// Observable condition of a running `CaptureSource`.
public enum CaptureState: Equatable, Sendable {
    case idle
    case starting
    /// IO is running and delivering captured audio.
    case running
    /// Delivering silence while waiting for something external (app not running, device unplugged).
    case waiting(String)
    /// Rebuilding the capture graph after a device / format / wake event; delivering silence meanwhile.
    case recovering(String)
    case failed(String)
}

/// Counters for diagnostics ("Advanced" panel, probes). Snapshot; cheap to take.
public struct CaptureStatistics: Sendable {
    public var deliveredFrames: Int64 = 0
    /// Silence synthesised while no IO was running (start-up, rebuilds, idle devices).
    public var synthesizedFrames: Int64 = 0
    /// Silence inserted to close a gap when IO resumed.
    public var gapFillFrames: Int64 = 0
    public var gapFills: Int64 = 0
    /// Frames dropped because a new IO session started before the end of what was already delivered.
    public var trimmedFrames: Int64 = 0
    /// Discontinuities handed to the timeline (gaps > 1 s, e.g. sleep).
    public var discontinuities: Int64 = 0
    public var rebuilds: Int = 0
    public var ioCycles: Int64 = 0
    public var inputFrames: Int64 = 0
    public var sampleTimeGaps: Int64 = 0
    public var overloads: Int64 = 0
    public var nativeSampleRate: Double = 0
    public var nativeChannels: Int = 0
    public var ioBufferFrames: Int = 0
    /// Max deviation (s) between a buffer's timestamp and the end of the previous one, within tolerance.
    public var maxTimestampError: Double = 0
    /// Any non-zero sample seen since start. Taps deliver exact zeros when TCC denies capture.
    public var hasSeenSignal = false
    public var tappedPIDs: [pid_t] = []
    public var graph: String = ""
    /// Mute behaviour of the tap currently delivering (nil: input device or no graph yet).
    public var tapMuted: Bool?
}

/// Captures system-wide audio, one application's audio (all of its processes), or an input
/// device, and delivers 44.1 kHz stereo Float32 with host timestamps (see `AudioSource`).
///
/// * System / app capture use a Core Audio process tap (macOS 14.2+) hosted in a private aggregate
///   device. With `muteOriginal` the tapped audio is not sent to its original device while we read
///   the tap (SyncCast re-plays it, aligned, on the selected speakers).
/// * Delivery is continuous from `start` until `stop`: when IO is not running (app not launched,
///   device switch, sleep) silence is synthesised with host-clock-consistent timestamps.
/// * Rebuilds itself on default-output changes, device loss, format changes and wake; `onFailure`
///   is called only when it repeatedly cannot rebuild.
public final class CaptureSource: AudioSource, @unchecked Sendable {
    public let spec: CaptureSourceSpec
    /// Whether tapped audio is kept off its original device while captured (see `setMuteOriginal`).
    public var muteOriginal: Bool { muteLock.withLock { $0 } }
    /// Apps never captured by `.systemWide` (receivers on this Mac that would feed back).
    public let excludedBundleIDs: Set<String>
    /// Extra processes kept out of the capture, changeable while running (`setExclusions`):
    /// excluded from a `.systemWide` tap, removed from an `.application` tap.
    public var exclusions: ProcessSelection { exclusionLock.withLock { $0 } }
    /// Set before `start`. See `CaptureClockMode`. Default `.outputDevice`: measured on macOS 15,
    /// a tap-only aggregate runs on a synthetic host-time clock (exactly nominal rate), decoupled
    /// from the hardware clock the tapped processes render to; clocking the aggregate from the
    /// output device keeps IO, timestamps and the captured audio on one clock.
    public var clockMode: CaptureClockMode = .outputDevice
    /// `.outputDevice` mode: clock the capture from this device instead of following the audio
    /// (falls back if it is missing). Set before `start`.
    public var clockDeviceUID: String?
    /// Verification seam: when set, only processes it accepts are captured (`.systemWide`: all
    /// others are excluded; `.application`: others are dropped). Lets tests run real taps on
    /// their own child processes without capturing — or muting — anything the user is playing.
    /// Set before `start`.
    public var processFilter: (@Sendable (_ pid: pid_t) -> Bool)?

    public static let defaultExcludedBundleIDs: Set<String> = [
        "app.synccast.Satellite",            // SyncCast Satellite receiving from us on the same Mac
        "com.rogueamoeba.AirfoilSpeakers",   // Airfoil Satellite (an AirPlay receiver)
    ]

    public private(set) var displayName: String
    public var onFailure: ((Error) -> Void)?
    /// Invoked on an arbitrary queue.
    public var onStateChange: ((CaptureState) -> Void)?

    public var state: CaptureState { stateLock.withLock { $0 } }

    private let stateLock = OSAllocatedUnfairLock(initialState: CaptureState.idle)
    private let muteLock: OSAllocatedUnfairLock<Bool>
    private let exclusionLock: OSAllocatedUnfairLock<ProcessSelection>
    private let queue = DispatchQueue(label: "synccast.capture.control", qos: .userInitiated)
    private let tickQueue = DispatchQueue(label: "synccast.capture.tick", qos: .userInteractive)
    private let queueKey = DispatchSpecificKey<Bool>()

    // Control-queue state.
    private var gate: DeliveryGate?
    private var graph: CaptureGraph?
    private var retiring: [CaptureGraph] = []
    private var sessionCounter = 0
    private var tickTimer: DispatchSourceTimer?
    private var healthTimer: DispatchSourceTimer?
    private var systemListeners: [PropertyListener] = []
    private var graphListeners: [PropertyListener] = []
    private var wakeObserver: NSObjectProtocol?
    private var tappedProcesses: [AudioObjectID] = []
    private var tappedPIDs: [pid_t] = []
    private var audioOwner: String?
    private var rebuilds = 0
    private var overloads: Int64 = 0
    private var consecutiveFailures = 0
    private var nextRetry: Double = 0
    private var pendingRebuildReason: String?
    private var processRefreshScheduled = false
    private var lastIOTicks: UInt64 = 0
    private var started = false
    private var clockMismatchChecks = 0
    private var inPlaceRetapRefused = false
    private var failedClockDevices = Set<String>()
    private var healthTicks = 0

    public init(spec: CaptureSourceSpec, muteOriginal: Bool = true,
                excludedBundleIDs: Set<String> = CaptureSource.defaultExcludedBundleIDs,
                exclusions: ProcessSelection = .none) {
        self.spec = spec
        muteLock = OSAllocatedUnfairLock(initialState: muteOriginal)
        exclusionLock = OSAllocatedUnfairLock(initialState: exclusions)
        self.excludedBundleIDs = excludedBundleIDs
        displayName = Self.name(for: spec)
        queue.setSpecific(key: queueKey, value: true)
    }

    deinit { stop() }

    public static func name(for spec: CaptureSourceSpec) -> String {
        switch spec {
        case .systemWide:
            return "System-Wide Audio"
        case let .application(bundleID):
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                let bundle = Bundle(url: url)
                if let n = bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String, !n.isEmpty { return n }
                if let n = bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String, !n.isEmpty { return n }
                return url.deletingPathExtension().lastPathComponent
            }
            return NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == bundleID }?.localizedName ?? bundleID
        case let .inputDevice(uid):
            return CA.device(forUID: uid).flatMap { CA.name($0) } ?? uid
        }
    }

    // MARK: AudioSource

    /// Returns immediately (throws only for an unsupported OS, a missing input device or a second
    /// start). `deliver` starts receiving silence at once and captured audio as soon as the IO
    /// graph runs (≈150–250 ms; longer while the system-audio permission prompt is pending).
    /// Build failures are retried with backoff; `onFailure` fires after 8 consecutive failures.
    public func start(deliver: @escaping AudioDeliveryHandler) throws {
        try onQueue {
            guard !started else { throw CaptureError.alreadyStarted }
            switch spec {
            case .systemWide, .application:
                guard #available(macOS 14.2, *) else { throw CaptureError.unsupportedOS }
            case let .inputDevice(uid):
                guard CA.device(forUID: uid) != nil else { throw CaptureError.deviceNotFound(uid) }
            }
            let gate = DeliveryGate(deliver: deliver)
            self.gate = gate
            started = true
            consecutiveFailures = 0
            rebuilds = 0
            overloads = 0
            setState(.starting)
            startTimers(gate: gate)
            installSystemListeners()
            if case let .application(bundleID) = spec {
                audioOwner = ProcessResolver.audioOwnerBundleID(for: bundleID)
                if audioOwner != bundleID {
                    Log.info("capture", "\(bundleID) is a web-app shim; capturing its browser \(audioOwner!)")
                }
            }
            // The graph is built asynchronously: creating a tap can block for as long as the
            // system-audio permission prompt is on screen (coreaudiod waits for the answer), and
            // `start` is typically called from the main thread. Silence flows meanwhile.
            pendingRebuildReason = "start"
            queue.async { [weak self] in self?.performPendingRebuild() }
        }
    }

    public func stop() {
        onQueueSync { teardown() }
    }

    /// Switches muting of the original output while running (no-op for input devices). Returns
    /// at once; the tap is rebuilt make-before-break like after a device change, so delivery and
    /// the timeline continue without a gap. Before `start` it only sets the initial value.
    public func setMuteOriginal(_ mute: Bool) {
        let changed = muteLock.withLock { current -> Bool in
            defer { current = mute }
            return current != mute
        }
        guard changed else { return }
        queue.async { [weak self] in
            guard let self, self.started, self.isTapSpec else { return }
            self.requestRebuild(mute ? "mute original on" : "mute original off")
        }
    }

    /// Replaces `exclusions` (no-op for input devices). Returns at once; the tap follows within
    /// milliseconds — retapped in place, or rebuilt make-before-break — and every later rebuild
    /// keeps applying it.
    public func setExclusions(_ selection: ProcessSelection) {
        let changed = exclusionLock.withLock { current -> Bool in
            defer { current = selection }
            return current != selection
        }
        guard changed else { return }
        queue.async { [weak self] in
            guard let self, self.started, self.isTapSpec else { return }
            self.refreshProcesses()
        }
    }

    /// Snapshot of counters (thread-safe).
    public func statistics() -> CaptureStatistics {
        onQueueSync { collectStatistics() }
    }

    /// Forces the same rebuild path a device / format change takes (diagnostics and tests).
    public func simulateDeviceChange() {
        queue.async { self.requestRebuild("simulated device change") }
    }

    /// Tests only: destroys the device the current IOProc runs on (tap mode: our private aggregate;
    /// input mode: stops the IOProc) without telling the source, which must notice and recover.
    public func simulateDeviceLoss() {
        queue.async {
            guard let g = self.graph else { return }
            if #available(macOS 14.2, *), let tg = g as? TapGraph {
                tg.destroyAggregateBehindOurBack()
            } else if let ig = g as? InputDeviceGraph {
                ig.stopBehindOurBack()
            }
        }
    }

    // MARK: Graph lifecycle (control queue)

    private func buildGraph(reason: String) throws {
        guard let gate else { return }
        sessionCounter += 1
        let session = sessionCounter
        let newGraph: CaptureGraph
        switch spec {
        case let .inputDevice(uid):
            newGraph = try InputDeviceGraph(session: session, uid: uid, gate: gate)
        case .systemWide, .application:
            guard #available(macOS 14.2, *) else { throw CaptureError.unsupportedOS }
            let (processes, pids) = currentTapProcesses()
            var modes = [clockMode]
            if clockMode == .outputDevice { modes.append(.tapOnly) }     // e.g. default output cannot be aggregated
            var built: CaptureGraph?
            var lastError: Error?
            for mode in modes {
                do {
                    let g = try TapGraph(session: session, description: makeTapDescription(processes: processes),
                                         clockMode: mode, clockDeviceUID: preferredClockDeviceUID(processes), gate: gate)
                    gate.prefer(session: session)
                    try g.start()
                    built = g
                    break
                } catch {
                    lastError = error
                    if mode == .outputDevice, let uid = preferredClockDeviceUID(processes) { failedClockDevices.insert(uid) }
                    Log.warn("capture", "[\(displayName)] \(mode.rawValue) graph failed: \(error)")
                }
            }
            guard let built else { throw lastError ?? CaptureError.unrecoverable("no capture graph") }
            newGraph = built
            tappedProcesses = processes
            tappedPIDs = pids
        }
        if newGraph is InputDeviceGraph {
            gate.prefer(session: session)
            do {
                try newGraph.start()
            } catch {
                newGraph.stop()
                throw error
            }
        }
        if let old = graph { retiring.append(old) }
        graph = newGraph
        lastIOTicks = mach_absolute_time()
        installGraphListeners(newGraph)
        if reason != "start" { rebuilds += 1 }
        Log.info("capture", "[\(displayName)] session \(session) (\(reason)): \(newGraph.summary); tapping \(tappedPIDs.count) process(es) \(tappedPIDs)")
        updateWaitingState()
    }

    private func teardown(finalState: CaptureState = .idle) {
        guard started else { return }
        started = false
        tickTimer?.cancel(); tickTimer = nil
        healthTimer?.cancel(); healthTimer = nil
        systemListeners.forEach { $0.cancel() }; systemListeners.removeAll()
        graphListeners.forEach { $0.cancel() }; graphListeners.removeAll()
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
        retiring.forEach { $0.stop() }; retiring.removeAll()
        graph?.stop(); graph = nil
        tickQueue.sync {}            // no tick in flight after this point
        gate = nil
        tappedProcesses = []
        tappedPIDs = []
        setState(finalState)
    }

    private func requestRebuild(_ reason: String) {
        guard started else { return }
        pendingRebuildReason = reason
        let now = HostClock.now()
        if now < nextRetry { return }      // health timer picks it up after the backoff
        performPendingRebuild()
    }

    private func performPendingRebuild() {
        guard started, let reason = pendingRebuildReason else { return }
        if case let .inputDevice(uid) = spec, CA.device(forUID: uid) == nil {
            // Nothing to rebuild on; the device-list listener (or the health check) resumes us.
            pendingRebuildReason = nil
            if graph != nil {
                graphListeners.forEach { $0.cancel() }; graphListeners.removeAll()
                graph?.stop(); graph = nil
            }
            setState(.waiting("input device unavailable"))
            return
        }
        pendingRebuildReason = nil
        if reason != "start" { setState(.recovering(reason)) }
        do {
            try buildGraph(reason: reason)
            consecutiveFailures = 0
        } catch {
            consecutiveFailures += 1
            let backoff = min(4.0, 0.25 * pow(2.0, Double(consecutiveFailures - 1)))
            nextRetry = HostClock.now() + backoff
            pendingRebuildReason = reason
            Log.warn("capture", "[\(displayName)] rebuild failed (\(consecutiveFailures)): \(error); retry in \(backoff) s")
            if case let .inputDevice(uid) = spec, CA.device(forUID: uid) == nil {
                setState(.waiting("input device unavailable"))
                return
            }
            // While the system-audio permission prompt is unanswered, coreaudiod holds tap IO
            // starts and they time out (MACH_RCV_TIMED_OUT after ~3 min): keep waiting, not a failure.
            if isTapSpec && CaptureAuthorization.systemAudioStatus() == .undetermined {
                consecutiveFailures = min(consecutiveFailures, 3)
                setState(.waiting("waiting for permission to capture system audio"))
                return
            }
            if consecutiveFailures >= 8 {
                fail(error)
            }
        }
    }

    private func fail(_ error: Error) {
        Log.error("capture", "[\(displayName)] giving up: \(error)")
        let handler = onFailure
        teardown(finalState: .failed("\(error)"))
        DispatchQueue.global().async { handler?(error) }
    }

    // MARK: Clock device

    /// The device to clock an `.outputDevice` graph from: the explicit `clockDeviceUID`, else for
    /// `.application` the single output device the tapped processes are playing to (if it is not
    /// the default output), else nil (= default output device).
    private func preferredClockDeviceUID(_ processes: [AudioObjectID]) -> String? {
        if let uid = clockDeviceUID, CA.device(forUID: uid) != nil { return uid }
        guard case .application = spec else { return nil }
        var devices = Set<AudioObjectID>()
        for obj in processes where (CA.uint32(obj, kAudioProcessPropertyIsRunningOutput) ?? 0) != 0 {
            for d in CA.array(obj, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput, of: AudioObjectID.self)
            where CA.isAlive(d) && CA.channelCount(d, kAudioObjectPropertyScopeOutput) > 0 {
                devices.insert(d)
            }
        }
        guard devices.count == 1, let d = devices.first, d != CA.defaultOutputDevice,
              let uid = CA.deviceUID(d), !failedClockDevices.contains(uid) else { return nil }
        return uid
    }

    /// Rebuild when the device the captured audio plays to is not the one clocking us (stable for ~1 s).
    private func checkClockDevice() {
        guard #available(macOS 14.2, *), let tg = graph as? TapGraph, tg.clockMode == .outputDevice else { return }
        let want = preferredClockDeviceUID(tappedProcesses) ?? CA.defaultOutputDevice.nonZero.flatMap { CA.deviceUID($0) }
        if let want, want != tg.mainDeviceUID {
            clockMismatchChecks += 1
            if clockMismatchChecks >= 4 {
                clockMismatchChecks = 0
                requestRebuild("audio now plays on \(want)")
            }
        } else {
            clockMismatchChecks = 0
        }
    }

    // MARK: Tap composition

    private func makeTapDescription(processes: [AudioObjectID]) -> CATapDescription {
        let desc: CATapDescription
        switch spec {
        case .systemWide:
            desc = CATapDescription(stereoGlobalTapButExcludeProcesses: processes)
        default:
            desc = CATapDescription(stereoMixdownOfProcesses: processes)
        }
        desc.name = "SyncCast \(displayName)"
        desc.isPrivate = true
        desc.muteBehavior = muteOriginal ? .mutedWhenTapped : .unmuted
        return desc
    }

    /// For `.systemWide`: processes to exclude (this process + excluded apps).
    /// For `.application`: processes to include.
    private func currentTapProcesses() -> ([AudioObjectID], [pid_t]) {
        let all = ProcessResolver.audioProcesses()
        switch spec {
        case .systemWide:
            var list: [AudioProcess] = []
            let me = getpid()
            if let own = all.first(where: { $0.pid == me }) {
                list.append(own)
            } else if let id = ProcessResolver.ownProcessObject {
                list.append(AudioProcess(objectID: id, pid: me, bundleID: "", isRunningOutput: false, isRunningInput: false))
            }
            for owner in excludedBundleIDs {
                list += ProcessResolver.processObjects(belongingTo: owner, in: all)
            }
            let extra = exclusions
            if !extra.isEmpty { list += all.filter { $0.pid != me && extra.matches($0) } }
            if let accept = processFilter { list += all.filter { $0.pid != me && !accept($0.pid) } }
            let unique = Array(Set(list))
            return (unique.map(\.objectID).sorted(), unique.map(\.pid).sorted())
        case .application:
            guard let owner = audioOwner else { return ([], []) }
            let extra = exclusions
            let accept = processFilter
            let matched = ProcessResolver.processObjects(belongingTo: owner, in: all)
                .filter { !extra.matches($0) && (accept?($0.pid) ?? true) }
            return (matched.map(\.objectID).sorted(), matched.map(\.pid).sorted())
        case .inputDevice:
            return ([], [])
        }
    }

    private func refreshProcesses() {
        processRefreshScheduled = false
        guard started, #available(macOS 14.2, *) else { return }
        switch spec {
        case .systemWide, .application: break
        case .inputDevice: return
        }
        let (processes, pids) = currentTapProcesses()
        guard processes != tappedProcesses else { return }
        let before = tappedPIDs
        if let tapGraph = graph as? TapGraph, !inPlaceRetapRefused {
            do {
                try tapGraph.update(processes: processes)
                tappedProcesses = processes
                tappedPIDs = pids
                Log.info("capture", "[\(displayName)] retapped in place: \(before) → \(pids)")
            } catch {
                // Observed on macOS 15 (without a TCC grant): setting the tap description fails
                // with kAudioDevicePermissionsError; fall back to a make-before-break rebuild.
                inPlaceRetapRefused = true
                Log.info("capture", "[\(displayName)] in-place retap refused (\(error)); rebuilding instead")
                requestRebuild("process list changed")
            }
        } else {
            requestRebuild("process list changed")
        }
        updateWaitingState()
    }

    private func updateWaitingState() {
        if case let .application(bundleID) = spec, tappedProcesses.isEmpty {
            let running = NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == bundleID || $0.bundleIdentifier == audioOwner }
            setState(.waiting(running ? "\(displayName) has no audio processes yet" : "\(displayName) is not running"))
        } else if graph != nil {
            setState(.running)
        }
    }

    // MARK: Listeners & timers

    private func installSystemListeners() {
        let system = AudioObjectID(kAudioObjectSystemObject)
        func listen(_ selector: AudioObjectPropertySelector, _ handler: @escaping () -> Void) {
            if let l = PropertyListener(object: system, selector: selector, queue: queue, handler: handler) {
                systemListeners.append(l)
            }
        }
        switch spec {
        case .systemWide, .application:
            listen(kAudioHardwarePropertyProcessObjectList) { [weak self] in self?.scheduleProcessRefresh() }
            listen(kAudioHardwarePropertyDevices) { [weak self] in self?.tapDevicesChanged() }
            listen(kAudioHardwarePropertyDefaultOutputDevice) { [weak self] in
                guard let self, self.clockMode == .outputDevice else { return }
                self.requestRebuild("default output device changed")
            }
        case .inputDevice:
            listen(kAudioHardwarePropertyDevices) { [weak self] in self?.inputDevicesChanged() }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.queue.asyncAfter(deadline: .now() + 0.5) { self.requestRebuild("wake from sleep") }
        }
    }

    private func installGraphListeners(_ g: CaptureGraph) {
        graphListeners.forEach { $0.cancel() }
        graphListeners.removeAll()
        let device = g.ioDevice
        let session = g.session
        func listen(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ handler: @escaping () -> Void) {
            if let l = PropertyListener(object: object, selector: selector, queue: queue, handler: handler) {
                graphListeners.append(l)
            }
        }
        listen(device, kAudioDevicePropertyDeviceIsAlive) { [weak self] in
            guard let self, self.graph?.session == session, !CA.isAlive(device) else { return }
            self.requestRebuild("capture device died")
        }
        listen(device, kAudioDevicePropertyNominalSampleRate) { [weak self] in
            guard let self, self.graph?.session == session else { return }
            let rate = CA.nominalSampleRate(device) ?? 0
            if abs(rate - g.processor.inputRate) > 0.5 { self.requestRebuild("sample rate changed to \(rate)") }
        }
        listen(device, kAudioDeviceProcessorOverload) { [weak self] in self?.overloads += 1 }
        if #available(macOS 14.2, *), let tg = g as? TapGraph {
            listen(tg.tapID, kAudioTapPropertyFormat) { [weak self] in
                guard let self, self.graph?.session == session else { return }
                let fmt = try? CA.get(tg.tapID, kAudioTapPropertyFormat, initial: AudioStreamBasicDescription())
                if let fmt, abs(fmt.mSampleRate - g.processor.inputRate) > 0.5 || fmt.mChannelsPerFrame != tg.tapFormat.mChannelsPerFrame {
                    self.requestRebuild("tap format changed to \(fmt.mSampleRate) Hz × \(fmt.mChannelsPerFrame)")
                }
            }
        }
    }

    private func scheduleProcessRefresh() {
        guard !processRefreshScheduled else { return }
        processRefreshScheduled = true
        queue.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.refreshProcesses() }
    }

    /// Device list changed: rebuild if our aggregate or its clock device is gone.
    private func tapDevicesChanged() {
        guard started, #available(macOS 14.2, *), let tg = graph as? TapGraph else { return }
        let devices = Set(CA.allDevices)
        if !devices.contains(tg.aggregateID) || !CA.isAlive(tg.aggregateID) {
            requestRebuild("capture aggregate disappeared")
        } else if let main = tg.mainDeviceUID, CA.device(forUID: main) == nil {
            requestRebuild("clock device \(main) disappeared")
        }
    }

    private func inputDevicesChanged() {
        guard started, case let .inputDevice(uid) = spec else { return }
        let present = CA.device(forUID: uid)
        if let g = graph as? InputDeviceGraph, present == g.device, CA.isAlive(g.device) { return }
        if present == nil {
            if graph != nil {
                graphListeners.forEach { $0.cancel() }; graphListeners.removeAll()
                graph?.stop(); graph = nil
                Log.warn("capture", "[\(displayName)] input device \(uid) disappeared; waiting")
            }
            setState(.waiting("input device unavailable"))
        } else {
            nextRetry = 0
            requestRebuild("input device appeared")
        }
    }

    private func startTimers(gate: DeliveryGate) {
        let tick = DispatchSource.makeTimerSource(flags: .strict, queue: tickQueue)
        tick.schedule(deadline: .now() + .milliseconds(10), repeating: .milliseconds(10), leeway: .milliseconds(2))
        tick.setEventHandler { [weak gate] in gate?.tick() }
        tick.resume()
        tickTimer = tick

        let health = DispatchSource.makeTimerSource(queue: queue)
        health.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250), leeway: .milliseconds(50))
        health.setEventHandler { [weak self] in self?.healthCheck() }
        health.resume()
        healthTimer = health
    }

    private func healthCheck() {
        guard started, let gate else { return }
        // Retire old graphs once the new session delivers (make-before-break), or after 1 s.
        if let g = graph, !retiring.isEmpty {
            let since = HostClock.now() - HostClock.seconds(lastIOTicks)
            if gate.isActive(session: g.session) || since > 1.0 {
                retiring.forEach { $0.stop() }
                retiring.removeAll()
            }
        }
        if pendingRebuildReason != nil, HostClock.now() >= nextRetry {
            performPendingRebuild()
            return
        }
        if graph == nil, case let .inputDevice(uid) = spec, CA.device(forUID: uid) != nil {
            requestRebuild("input device available")
            return
        }
        healthTicks += 1
        // Media helpers join or leave an app by network links, which raise no Core Audio
        // notification: re-check them once a second.
        if healthTicks % 4 == 0, case let .application(bundleID) = spec,
           !ProcessInspector.mediaHelpers(of: audioOwner ?? bundleID).isEmpty {
            scheduleProcessRefresh()
        }
        guard let g = graph else { return }
        let c = g.processor.counters.pointee
        let now = HostClock.now()
        let last = c.cycles > 0 ? HostClock.seconds(c.lastCycleTicks) : HostClock.seconds(lastIOTicks)
        if c.cycles > 0 { lastIOTicks = c.lastCycleTicks }
        if c.rateMismatches > 0 {
            requestRebuild("stream rate no longer \(Int(g.processor.inputRate)) Hz")
        } else if now - last > 1.5 {
            requestRebuild(c.cycles > 0 ? "IO stalled" : "IO never started")
        } else if c.cycles > 0, state != .running, !(stateIsWaiting) {
            setState(.running)
        }
        checkClockDevice()
    }

    private var isTapSpec: Bool {
        if case .inputDevice = spec { return false }
        return true
    }

    private var stateIsWaiting: Bool {
        if case .waiting = state { return true }
        return false
    }

    private func collectStatistics() -> CaptureStatistics {
        var s = CaptureStatistics()
        if let gs = gate?.stats() {
            s.deliveredFrames = gs.deliveredFrames
            s.synthesizedFrames = gs.synthesizedFrames
            s.gapFillFrames = gs.gapFillFrames
            s.gapFills = gs.gapFills
            s.trimmedFrames = gs.trimmedFrames
            s.discontinuities = gs.jumps
            s.maxTimestampError = gs.maxAbsErrorWithinTolerance
        }
        s.rebuilds = rebuilds
        s.overloads = overloads
        if let g = graph {
            let c = g.processor.counters.pointee
            s.ioCycles = c.cycles
            s.inputFrames = c.inputFrames
            s.sampleTimeGaps = c.sampleTimeGaps
            s.hasSeenSignal = c.nonSilentCycles > 0
            s.nativeSampleRate = g.processor.inputRate
            s.ioBufferFrames = c.maxCycleFrames > 0 ? Int(c.maxCycleFrames) : 0
            s.graph = g.summary
            if #available(macOS 14.2, *), let tg = g as? TapGraph {
                s.nativeChannels = Int(tg.tapFormat.mChannelsPerFrame)
                s.tapMuted = tg.tapDescription.muteBehavior == .mutedWhenTapped
            } else {
                s.nativeChannels = CA.channelCount(g.ioDevice, kAudioObjectPropertyScopeInput)
            }
        }
        s.tappedPIDs = tappedPIDs
        return s
    }

    // MARK: Helpers

    private func setState(_ new: CaptureState) {
        let changed = stateLock.withLock { st -> Bool in
            if st == new { return false }
            st = new
            return true
        }
        if changed {
            let handler = onStateChange
            DispatchQueue.global().async { handler?(new) }
        }
    }

    private func onQueue<T>(_ body: () throws -> T) throws -> T {
        if DispatchQueue.getSpecific(key: queueKey) == true { return try body() }
        return try queue.sync(execute: body)
    }

    private func onQueueSync<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueKey) == true { return body() }
        return queue.sync(execute: body)
    }
}
