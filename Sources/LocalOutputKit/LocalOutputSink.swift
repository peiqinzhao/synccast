import Accelerate
import CoreAudio
import Foundation
import os
import SyncCastCore

public enum LocalOutputError: Error, CustomStringConvertible {
    case deviceNotFound(String)
    case unsupportedFormat(String)
    case coreAudio(String, OSStatus)

    public var description: String {
        switch self {
        case .deviceNotFound(let uid): return "output device not found (\(uid))"
        case .unsupportedFormat(let why): return "unsupported device format: \(why)"
        case .coreAudio(let what, let status): return "\(what) failed (\(CAProp.fourCC(UInt32(bitPattern: status))))"
        }
    }
}

/// Volume slider → linear gain. Cubic taper: 0.5 → −18 dB, 0.25 → −36 dB, 0.1 → −60 dB, 0 → mute.
public enum VolumeTaper {
    @inline(__always) public static func gain(_ slider: Float) -> Float {
        let v = min(max(slider, 0), 1)
        return v * v * v
    }
}

/// Plays the shared timeline on one Core Audio output device, sample-accurately aligned to the
/// timeline mapping and drift-locked to it (see `DriftLockedRenderer`).
///
/// The device is driven with a HAL IOProc. For every IO buffer the frame that must be heard
/// when the buffer's first frame becomes audible is
///
///     mapping.frame(atHostTime: outputTime.mHostTime + presentationLatency − presentationDelay − syncOffset)
///
/// with `presentationLatency = (kAudioDevicePropertyLatency + kAudioStreamPropertyLatency) / rate`
/// (see `OutputLatency` for why the safety offset is *not* added).
public final class LocalOutputSink: AudioSink, @unchecked Sendable {
    public let device: OutputDevice
    public let descriptor: SinkDescriptor

    public var onStateChange: ((SinkState) -> Void)? {
        get { callbackLock.withLock { $0 } }
        set { callbackLock.withLock { $0 = newValue } }
    }

    public var state: SinkState { stateLock.withLock { $0 } }

    /// 0…1 slider position; software gain with `VolumeTaper`, smoothed on the IO thread.
    public var volume: Float {
        get { Float(params.load(Param.volume)) }
        set { params.store(Param.volume, Double(min(max(newValue, 0), 1))) }
    }

    /// Seconds; positive = this speaker plays later.
    public var syncOffset: Double {
        get { params.load(Param.syncOffset) }
        set { params.store(Param.syncOffset, newValue.isFinite ? newValue : 0) }
    }

    /// Monotonic playback (default true): when `presentationDelay` or `syncOffset` grows, the
    /// sink pauses for the difference instead of replaying programme it already played (within
    /// one mapping epoch). Set false to get the previous behaviour (re-lock straight back).
    /// Adjustable while playing, from any thread.
    public var preventReplay: Bool {
        get { params.load(Param.allowReplay) == 0 }
        set {
            params.store(Param.allowReplay, newValue ? 0 : 1)
            infoLock.withLock { $0.renderer }?.preventReplay = newValue
        }
    }

    /// Diagnostics capture of the rendered signal (assign before `start`).
    public var outputTap: OutputTap?
    /// Per-chunk control trace (assign before `start`).
    public var trace: RenderTrace?

    /// Extra margin on top of the device's reported latency in `requiredDelay` (IO scheduling
    /// slack and timeline-read jitter; the engine adds its capture allowance on top).
    public static let baseHeadroom = 0.020
    /// Additional margin for wireless transports whose latency reports are unreliable.
    public static let wirelessHeadroom = 0.040

    // MARK: Private state

    private typealias Param = SinkParam
    private let params = SharedWords(count: SinkParam.count)
    private let controlQueue: DispatchQueue
    private let stateLock = OSAllocatedUnfairLock(initialState: SinkState.idle)
    private let callbackLock = OSAllocatedUnfairLock<((SinkState) -> Void)?>(initialState: nil)
    private let infoLock = OSAllocatedUnfairLock(initialState: Info())

    private struct Info {
        var latency: OutputLatency?
        var lookahead: Double = 0.001
        var renderer: DriftLockedRenderer?
        var io: IOContext?
        var restarts = 0
        var deviceRate: Double = 0
        var channelsDescription = ""
    }

    // Control-queue-only state.
    private var context: PlaybackContext?
    private var deviceID: AudioDeviceID
    private var procID: AudioDeviceIOProcID?
    private var io: IOContext?
    private var listeners: [(AudioObjectID, AudioObjectPropertyAddress, CAListenerBlock)] = []
    /// Bumped whenever listeners are (re)installed or removed; a notification already queued for
    /// an older installation (another device ID / IOProc) is ignored.
    private var listenerGeneration = 0
    private var watchdog: DispatchSourceTimer?
    private var lastWatchCallbacks = -1
    private var lastWatchProgress = 0.0
    private var lastWatchTick = 0.0
    private var runningSince = 0.0

    public init(device: OutputDevice) {
        self.device = device
        deviceID = device.deviceID
        descriptor = SinkDescriptor(id: device.uid, name: device.name, kind: .local, detail: device.transport.displayName)
        controlQueue = DispatchQueue(label: "synccast.localoutput.\(device.uid)")
        params.store(Param.volume, 1)
        let lat = device.queryLatency()
        infoLock.withLock { $0.latency = lat }
    }

    public convenience init?(deviceUID: String) {
        guard let device = OutputDevice.lookup(uid: deviceUID) else { return nil }
        self.init(device: device)
    }

    deinit {
        // Best effort if the owner forgot to stop: never leave an IOProc running.
        if let procID {
            AudioDeviceStop(deviceID, procID)
            AudioDeviceDestroyIOProcID(deviceID, procID)
        }
        for (object, addr, block) in listeners {
            var a = addr
            CAListener.remove(object, &a, controlQueue, block)
        }
        watchdog?.cancel()
    }

    // MARK: AudioSink

    public var requiredDelay: Double {
        let (lat, lookahead) = infoLock.withLock { ($0.latency, $0.lookahead) }
        var d = Self.baseHeadroom + lookahead
        if let lat { d += min(lat.ioLeadSeconds, 0.5) + Self.usableLatency(lat, transport: device.transport) } else { d += 0.030 }
        if device.transport == .bluetooth || device.transport == .airplay { d += Self.wirelessHeadroom }
        d += max(0, -syncOffset)
        return d
    }

    public var lockStatus: LockStatus? { infoLock.withLock { $0.renderer }?.status }

    /// Latency components currently used for timing.
    public var latency: OutputLatency? { infoLock.withLock { $0.latency } }

    /// Measured `outputTime − now` of the IOProc in device frames (evidence for the latency model).
    public var measuredIOLeadFrames: Double? { infoLock.withLock { $0.io }?.ioLeadFrames }

    /// Fraction of one core spent in this sink's IOProc since it started (resampling, control,
    /// gain, buffer writes).
    public var ioThreadLoad: Double? { infoLock.withLock { $0.io }?.load }

    /// Device nominal sample rate currently driven (0 when not running).
    public var deviceSampleRate: Double { infoLock.withLock { $0.deviceRate } }

    /// Forces a fade/jump re-lock (e.g. a "resync" button).
    public func resync() { infoLock.withLock { $0.renderer }?.requestRelock() }

    public var statistics: String {
        let s = state
        switch s {
        case .idle: return "idle"
        case .connecting: return "starting…"
        case .failed(let why): return "failed: \(why)"
        case .playing: break
        }
        let (renderer, lat, rate, restarts) = infoLock.withLock { ($0.renderer, $0.latency, $0.deviceRate, $0.restarts) }
        guard let st = renderer?.status else { return "playing" }
        func fmt(_ sec: Double) -> String {
            let a = abs(sec)
            return a < 0.001 ? String(format: "%.0f µs", a * 1e6) : String(format: "%.2f ms", a * 1e3)
        }
        var parts: [String] = []
        if st.isLocked {
            parts.append("lock ±\(fmt(st.meanAbsErrorSeconds)) (peak \(fmt(st.peakAbsErrorSeconds)))")
            parts.append(String(format: "rate %+.1f ppm", st.ratePPM))
        } else {
            // No fresh measurements yet (start, re-lock, IO restart): don't show reset values as data.
            parts.append(st.mode == .holding ? "re-locking (holding, no replay)…" : "locking…")
        }
        parts.append("relocks \(st.relocks + restarts)")
        parts.append("underruns \(st.underruns)")
        let overloads = Int(params.load(Param.overloads))
        if overloads > 0 { parts.append("overloads \(overloads)") }
        if st.holds > 0 { parts.append(String(format: "replay avoided %.2f s", st.heldSeconds)) }
        parts.append(String(format: "%.1f kHz", rate / 1000))
        if lat != nil { parts.append(String(format: "latency %.1f ms", params.load(Param.latency) * 1000)) }
        return parts.joined(separator: " · ")
    }

    public func start(context: PlaybackContext) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            controlQueue.async {
                do {
                    try self.startOnQueue(context: context)
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    public func stop() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            controlQueue.async {
                self.teardown()
                self.setState(.idle)
                cont.resume()
            }
        }
    }

    // MARK: Lifecycle (control queue)

    private func setState(_ s: SinkState) {
        let changed = stateLock.withLock { old -> Bool in
            if old == s { return false }
            old = s
            return true
        }
        if changed {
            if case .failed(let why) = s { Log.warn("output", "\(device.name): failed — \(why)") }
            onStateChange?(s)
        }
    }

    private func startOnQueue(context: PlaybackContext) throws {
        if case .playing = state, self.context === context, procID != nil { return }
        teardown()
        self.context = context
        setState(.connecting)
        do {
            guard let id = CAProp.deviceID(forUID: device.uid) else { throw LocalOutputError.deviceNotFound(device.uid) }
            deviceID = id
            try startIO()
            installListeners()
            startWatchdog()
            setState(.playing)
            let (lat, rate, ch) = infoLock.withLock { ($0.latency, $0.deviceRate, $0.channelsDescription) }
            Log.info("output", String(format: "%@: playing at %.0f Hz, %@, presentation latency %.2f ms, io lead %.2f ms",
                                      device.name, rate, ch, (lat?.presentationSeconds ?? 0) * 1000, (lat?.ioLeadSeconds ?? 0) * 1000))
        } catch {
            teardown()
            setState(.failed(String(describing: error)))
            throw error
        }
    }

    /// Creates the renderer + IOProc for the device's current format and starts IO.
    private func startIO() throws {
        guard let context else { return }
        let alive = CAProp.u32(deviceID, kAudioDevicePropertyDeviceIsAlive) ?? 0
        guard alive != 0 else { throw LocalOutputError.deviceNotFound(device.uid) }
        guard let rate = CAProp.f64(deviceID, kAudioDevicePropertyNominalSampleRate), rate >= 4000 else {
            throw LocalOutputError.unsupportedFormat("no nominal sample rate")
        }
        let layout = try Self.channelLayout(deviceID)
        let lat = OutputLatency.query(deviceID)
        params.store(Param.latency, Self.usableLatency(lat, transport: device.transport))

        let renderer = DriftLockedRenderer(inputRate: context.timeline.sampleRate, outputRate: rate)
        renderer.trace = trace
        renderer.preventReplay = params.load(Param.allowReplay) == 0
        let ctx = IOContext(renderer: renderer, context: context, params: params, nominalRate: rate,
                            leftChannel: layout.left, rightChannel: layout.right, mono: layout.mono, tap: outputTap)
        var newProc: AudioDeviceIOProcID?
        var status = AudioDeviceCreateIOProcID(deviceID, outputIOProc, Unmanaged.passUnretained(ctx).toOpaque(), &newProc)
        guard status == noErr, let newProc else { throw LocalOutputError.coreAudio("AudioDeviceCreateIOProcID", status) }
        Self.disableInputStreams(deviceID, procID: newProc)
        status = AudioDeviceStart(deviceID, newProc)
        guard status == noErr else {
            AudioDeviceDestroyIOProcID(deviceID, newProc)
            throw LocalOutputError.coreAudio("AudioDeviceStart", status)
        }
        procID = newProc
        io = ctx
        runningSince = HostClock.now()
        let desc = layout.mono ? "mono" : "channels \(layout.left + 1)/\(layout.right + 1) of \(layout.total)"
        infoLock.withLock {
            $0.latency = lat
            $0.lookahead = renderer.lookaheadSeconds
            $0.renderer = renderer
            $0.io = ctx
            $0.deviceRate = rate
            $0.channelsDescription = desc
        }
    }

    private func stopIO() {
        if let procID {
            AudioDeviceStop(deviceID, procID)
            AudioDeviceDestroyIOProcID(deviceID, procID)
        }
        procID = nil
        io = nil
        infoLock.withLock { $0.io = nil }
    }

    private func teardown() {
        listenerGeneration += 1
        watchdog?.cancel()
        watchdog = nil
        for (object, addr, block) in listeners {
            var a = addr
            CAListener.remove(object, &a, controlQueue, block)
        }
        listeners.removeAll()
        stopIO()
    }

    private func fail(_ reason: String) {
        teardown()
        setState(.failed(reason))
    }

    /// Format/rate/layout change: rebuild the renderer for the new format and restart IO.
    private func restartIO(reason: String) {
        guard procID != nil else { return }
        Log.info("output", "\(device.name): restarting IO (\(reason))")
        stopIO()
        do {
            try startIO()
            infoLock.withLock { $0.restarts += 1 }
        } catch {
            fail("restart after \(reason) failed: \(error)")
        }
    }

    private func refreshLatency() {
        let lat = OutputLatency.query(deviceID)
        params.store(Param.latency, Self.usableLatency(lat, transport: device.transport))
        infoLock.withLock { $0.latency = lat }
    }

    // MARK: Listeners / watchdog (control queue)

    /// Installs a listener whose handler runs only while the installation it belongs to is
    /// current: same listener generation, IO running on the device it was installed for.
    private func listen(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        _ handler: @escaping (_ device: AudioDeviceID) -> Void) {
        var addr = CAProp.address(selector, scope, kAudioObjectPropertyElementMain)
        let generation = listenerGeneration
        let device = deviceID
        let block: CAListenerBlock = { [weak self] _, _ in
            guard let self, self.listenerGeneration == generation, self.procID != nil, self.deviceID == device else { return }
            handler(device)
        }
        if CAListener.add(object, &addr, controlQueue, block) == noErr {
            listeners.append((object, addr, block))
        }
    }

    private func installListeners() {
        listenerGeneration += 1
        let out = kAudioObjectPropertyScopeOutput
        listen(deviceID, kAudioDevicePropertyNominalSampleRate) { [weak self] device in
            guard let self else { return }
            let rate = CAProp.f64(device, kAudioDevicePropertyNominalSampleRate) ?? 0
            let current = self.infoLock.withLock { $0.deviceRate }
            if rate > 0 && rate != current { self.restartIO(reason: String(format: "sample rate %.0f → %.0f", current, rate)) }
        }
        listen(deviceID, kAudioDevicePropertyStreamConfiguration, out) { [weak self] device in
            guard let self else { return }
            if CAProp.channelCount(device, scope: out) == 0 { self.fail("device has no output channels any more"); return }
            self.restartIO(reason: "stream configuration changed")
        }
        listen(deviceID, kAudioDevicePropertyDeviceIsAlive) { [weak self] device in
            if (CAProp.u32(device, kAudioDevicePropertyDeviceIsAlive) ?? 0) == 0 { self?.fail("device disconnected") }
        }
        for selector in [kAudioDevicePropertyLatency, kAudioDevicePropertySafetyOffset, kAudioDevicePropertyBufferFrameSize] {
            listen(deviceID, selector, out) { [weak self] _ in self?.refreshLatency() }
        }
        listen(deviceID, kAudioDeviceProcessorOverload) { [weak self] _ in
            self?.params.increment(Param.overloads)
        }
        listen(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices) { [weak self] device in
            if !CAProp.deviceIDs().contains(device) { self?.fail("device disconnected") }
        }
    }

    private func startWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: controlQueue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        lastWatchCallbacks = -1
        lastWatchTick = HostClock.now()
        lastWatchProgress = lastWatchTick
        timer.setEventHandler { [weak self] in self?.watchdogTick() }
        timer.resume()
        watchdog = timer
    }

    private func watchdogTick() {
        guard procID != nil, let renderer = infoLock.withLock({ $0.renderer }) else { return }
        let now = HostClock.now()
        defer { lastWatchTick = now }
        let callbacks = renderer.status.callbacks
        if callbacks != lastWatchCallbacks || now - lastWatchTick > 1.5 {
            // Progress, or this process itself was suspended (sleep): restart the stall clock.
            lastWatchCallbacks = callbacks
            lastWatchProgress = now
            return
        }
        // Wireless devices can take a while to deliver the first IO cycle.
        let grace = callbacks == 0 ? 5.0 : 2.0
        if now - lastWatchProgress > grace {
            fail(callbacks == 0 ? "device did not start IO" : "device stopped delivering IO")
        }
    }

    // MARK: Format helpers

    /// Presentation latency actually used for timing. Reports beyond a plausible bound for the
    /// transport are treated as bogus and capped (seen with some Bluetooth stacks); whatever a
    /// device under-reports is trimmed by the user with `syncOffset`.
    static func usableLatency(_ lat: OutputLatency?, transport: OutputDevice.Transport) -> Double {
        guard let lat else { return 0 }
        let cap: Double
        switch transport {
        case .airplay: cap = 4.0
        case .bluetooth: cap = 0.5
        default: cap = 1.0
        }
        let v = lat.presentationSeconds
        return v.isFinite ? min(max(v, 0), cap) : 0
    }

    /// Devices with input streams (USB headsets, interfaces, aggregates) would otherwise run input
    /// IO for this IOProc too — wasted work, and input IO is what the microphone privacy check
    /// guards. Output-only use must never need that permission.
    static func disableInputStreams(_ device: AudioDeviceID, procID: AudioDeviceIOProcID) {
        guard CAProp.channelCount(device, scope: kAudioObjectPropertyScopeInput) > 0 else { return }
        var addr = CAProp.address(kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr, size >= 12 else { return }
        // AudioHardwareIOProcStreamUsage: { void *mIOProc; UInt32 mNumberStreams; UInt32 mStreamIsOn[]; }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 8)
        defer { raw.deallocate() }
        memset(raw, 0, Int(size))
        raw.storeBytes(of: unsafeBitCast(procID, to: UnsafeMutableRawPointer.self), as: UnsafeMutableRawPointer.self)
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, raw) == noErr else { return }
        let streams = Int(raw.load(fromByteOffset: 8, as: UInt32.self))
        guard streams > 0, 12 + streams * 4 <= Int(size) else { return }
        for i in 0..<streams { raw.storeBytes(of: UInt32(0), toByteOffset: 12 + i * 4, as: UInt32.self) }
        let status = AudioObjectSetPropertyData(device, &addr, 0, nil, size, raw)
        if status != noErr { Log.warn("output", "could not disable input streams (\(status))") }
    }

    struct ChannelLayout { var left: Int; var right: Int; var mono: Bool; var total: Int }

    static func channelLayout(_ device: AudioDeviceID) throws -> ChannelLayout {
        let out = kAudioObjectPropertyScopeOutput
        let total = CAProp.channelCount(device, scope: out)
        guard total > 0 else { throw LocalOutputError.unsupportedFormat("no output channels") }
        for stream in CAProp.array(device, kAudioDevicePropertyStreams, out, of: AudioStreamID.self) {
            guard let fmt = CAProp.scalar(stream, kAudioStreamPropertyVirtualFormat, as: AudioStreamBasicDescription.self) else { continue }
            let isFloat = fmt.mFormatID == kAudioFormatLinearPCM && (fmt.mFormatFlags & kAudioFormatFlagIsFloat) != 0 && fmt.mBitsPerChannel == 32
            if !isFloat {
                throw LocalOutputError.unsupportedFormat(String(format: "stream virtual format %@ flags 0x%x %u-bit",
                                                                 CAProp.fourCC(fmt.mFormatID), fmt.mFormatFlags, fmt.mBitsPerChannel))
            }
        }
        if total == 1 { return ChannelLayout(left: 0, right: 0, mono: true, total: 1) }
        var left = 0, right = 1
        let preferred = CAProp.array(device, kAudioDevicePropertyPreferredChannelsForStereo, out, of: UInt32.self)
        if preferred.count == 2, preferred[0] >= 1, preferred[1] >= 1, Int(preferred[0]) <= total, Int(preferred[1]) <= total,
           preferred[0] != preferred[1] {
            left = Int(preferred[0]) - 1
            right = Int(preferred[1]) - 1
        }
        return ChannelLayout(left: left, right: right, mono: false, total: total)
    }
}

// MARK: - IO thread

/// Slots of the sink's lock-free parameter block (control thread → IO thread, and counters back).
enum SinkParam {
    static let volume = 0, syncOffset = 1, latency = 2, overloads = 3, allowReplay = 4
    static let count = 5
}

/// Everything the IOProc touches. Created on the control queue, then read-only except for the
/// IO-thread-owned fields below.
final class IOContext: @unchecked Sendable {
    let renderer: DriftLockedRenderer
    let context: PlaybackContext
    let timeline: AudioTimeline
    let params: SharedWords
    let nominalRate: Double
    let leftChannel: Int
    let rightChannel: Int
    let mono: Bool
    let tap: OutputTap?
    static let scratchFrames = 8192
    let scratchL: UnsafeMutablePointer<Float>
    let scratchR: UnsafeMutablePointer<Float>
    /// [0] EMA of outputTime − now (frames), [1] seconds spent inside the IOProc, [2] host time of first callback.
    let shared = SharedWords(count: 3)

    // IO-thread-only.
    var gain: Float = -1

    init(renderer: DriftLockedRenderer, context: PlaybackContext, params: SharedWords, nominalRate: Double,
         leftChannel: Int, rightChannel: Int, mono: Bool, tap: OutputTap?) {
        self.renderer = renderer
        self.context = context
        timeline = context.timeline
        self.params = params
        self.nominalRate = nominalRate
        self.leftChannel = leftChannel
        self.rightChannel = rightChannel
        self.mono = mono
        self.tap = tap
        scratchL = .allocate(capacity: Self.scratchFrames)
        scratchR = .allocate(capacity: Self.scratchFrames)
        scratchL.initialize(repeating: 0, count: Self.scratchFrames)
        scratchR.initialize(repeating: 0, count: Self.scratchFrames)
    }

    deinit {
        scratchL.deallocate()
        scratchR.deallocate()
    }

    var ioLeadFrames: Double { shared.load(0) }

    /// Fraction of wall time the IO thread spends in this sink's IOProc.
    var load: Double {
        let first = shared.load(2)
        guard first > 0 else { return 0 }
        let wall = HostClock.now() - first
        return wall > 0 ? shared.load(1) / wall : 0
    }

    @inline(__always)
    func render(now: UnsafePointer<AudioTimeStamp>, output: UnsafeMutablePointer<AudioBufferList>, outputTime: UnsafePointer<AudioTimeStamp>) {
        let entered = HostClock.nowTicks()
        defer {
            let spent = HostClock.seconds(HostClock.nowTicks() &- entered)
            shared.store(1, shared.load(1) + spent)
        }
        if shared.load(2) == 0 { shared.store(2, HostClock.seconds(entered)) }
        let abl = UnsafeMutableAudioBufferListPointer(output)
        var frames = 0
        for buffer in abl {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
            if frames == 0 && buffer.mNumberChannels > 0 {
                frames = Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * Int(buffer.mNumberChannels))
            }
        }
        guard frames > 0 else { return }

        let ts = outputTime.pointee
        guard ts.mFlags.contains(.hostTimeValid) else { return }
        var rateScalar = ts.mFlags.contains(.rateScalarValid) ? ts.mRateScalar : 1.0
        if !(rateScalar > 0.98 && rateScalar < 1.02) { rateScalar = 1.0 }
        let fps = nominalRate * rateScalar
        let hostOut = HostClock.seconds(ts.mHostTime)

        let nowTS = now.pointee
        if nowTS.mFlags.contains(.sampleTimeValid) && ts.mFlags.contains(.sampleTimeValid) {
            let lead = ts.mSampleTime - nowTS.mSampleTime
            let prev = shared.load(0)
            shared.store(0, prev == 0 ? lead : prev + 0.02 * (lead - prev))
        }

        let latency = params.load(SinkParam.latency)
        let delay = context.presentationDelay + params.load(SinkParam.syncOffset)
        let targetGain = VolumeTaper.gain(Float(params.load(SinkParam.volume)))
        if gain < 0 { gain = targetGain }

        var offset = 0
        while offset < frames {
            let n = min(Self.scratchFrames, frames - offset)
            let t = hostOut + Double(offset) / fps
            renderer.render(frames: n, outputHostTime: t, deviceFramesPerSecond: fps, presentationLatency: latency,
                            timeline: timeline, delay: delay, left: scratchL, right: scratchR)
            tap?.record(scratchL, frames: n, outputHostTime: t, audibleHostTime: t + latency, framesPerSecond: fps)

            // Gain: one-pole approach (τ ≈ 15 ms) evaluated per block, linear ramp inside it.
            let g0 = gain
            var g1 = targetGain + (g0 - targetGain) * Float(exp(-Double(n) / (0.015 * fps)))
            if abs(g1 - targetGain) < 1e-5 { g1 = targetGain }
            gain = g1
            write(abl, offset: offset, frames: n, g0: g0, g1: g1)
            offset += n
        }
    }

    @inline(__always)
    private func write(_ abl: UnsafeMutableAudioBufferListPointer, offset: Int, frames n: Int, g0: Float, g1: Float) {
        OutputChannelMapper.write(left: scratchL, right: scratchR, frames: n, into: abl, frameOffset: offset,
                                  leftChannel: leftChannel, rightChannel: rightChannel, mono: mono, gainStart: g0, gainEnd: g1)
    }
}

/// Writes planar stereo into a HAL output buffer list of any layout: one interleaved buffer with
/// N channels, one buffer per channel (non-interleaved), or several multi-channel streams.
/// Channels are numbered across buffers in order; `leftChannel`/`rightChannel` are 0-based.
/// Mono devices get (L + R) / 2. Applies a linear gain ramp. Assumes the buffers were zeroed.
/// Real-time safe. Public for tests.
public enum OutputChannelMapper {
    public static func write(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames n: Int,
                             into abl: UnsafeMutableAudioBufferListPointer, frameOffset: Int,
                             leftChannel: Int, rightChannel: Int, mono: Bool, gainStart g0: Float, gainEnd g1: Float) {
        if mono {
            var half: Float = 0.5
            vDSP_vasm(left, 1, right, 1, &half, left, 1, vDSP_Length(n))   // left := (L + R) / 2
        }
        var base = 0
        for buffer in abl {
            let nch = Int(buffer.mNumberChannels)
            guard nch > 0, let raw = buffer.mData else { continue }
            let data = raw.assumingMemoryBound(to: Float.self)
            if mono {
                if base == 0 { ramp(left, to: data + frameOffset * nch, stride: nch, n: n, g0: g0, g1: g1) }
            } else {
                if leftChannel >= base && leftChannel < base + nch {
                    ramp(left, to: data + frameOffset * nch + (leftChannel - base), stride: nch, n: n, g0: g0, g1: g1)
                }
                if rightChannel >= base && rightChannel < base + nch {
                    ramp(right, to: data + frameOffset * nch + (rightChannel - base), stride: nch, n: n, g0: g0, g1: g1)
                }
            }
            base += nch
        }
    }

    @inline(__always)
    static func ramp(_ src: UnsafePointer<Float>, to dst: UnsafeMutablePointer<Float>, stride: Int, n: Int, g0: Float, g1: Float) {
        if g0 == g1 {
            if g0 == 0 { return }     // buffers are already zeroed
            var g = g0
            vDSP_vsmul(src, 1, &g, dst, vDSP_Stride(stride), vDSP_Length(n))
        } else {
            var start = g0
            var inc = (g1 - g0) / Float(n)
            vDSP_vrampmul(src, 1, &start, &inc, dst, vDSP_Stride(stride), vDSP_Length(n))
        }
    }
}

/// HAL IOProc trampoline. `clientData` is an unretained `IOContext` kept alive by the sink
/// until after `AudioDeviceDestroyIOProcID`.
private func outputIOProc(_ device: AudioObjectID,
                          _ now: UnsafePointer<AudioTimeStamp>,
                          _ inputData: UnsafePointer<AudioBufferList>,
                          _ inputTime: UnsafePointer<AudioTimeStamp>,
                          _ outputData: UnsafeMutablePointer<AudioBufferList>,
                          _ outputTime: UnsafePointer<AudioTimeStamp>,
                          _ clientData: UnsafeMutableRawPointer?) -> OSStatus {
    guard let clientData else { return noErr }
    Unmanaged<IOContext>.fromOpaque(clientData).takeUnretainedValue()
        .render(now: now, output: outputData, outputTime: outputTime)
    return noErr
}
