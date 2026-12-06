import Accelerate
import Foundation
import os

/// Peak level meter fed from the real-time capture thread and polled by the UI.
public final class LevelMeter: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: (left: Float(0), right: Float(0)))

    public init() {}

    /// RT thread: folds a buffer's peaks into the held maximum.
    public func process(_ buffer: UnsafePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        var l: Float = 0, r: Float = 0
        vDSP_maxmgv(buffer, 2, &l, vDSP_Length(frameCount))
        vDSP_maxmgv(buffer + 1, 2, &r, vDSP_Length(frameCount))
        let peakLeft = l, peakRight = r
        lock.withLock { held in
            if peakLeft > held.left { held.left = peakLeft }
            if peakRight > held.right { held.right = peakRight }
        }
    }

    /// UI thread: returns the peak (linear, 0…1+) since the previous call and resets the hold.
    public func takePeak() -> (left: Float, right: Float) {
        lock.withLock { held in
            let v = held
            held = (0, 0)
            return v
        }
    }
}

/// Owns the sender-side pipeline: one source → effects → meter → timeline → N sinks, and the
/// global presentation delay all sinks align to.
///
/// Configuration is main-actor isolated. `activate`/`deactivate` suspend while a sink connects
/// (the main actor is free meanwhile), so calls for different speakers may overlap; state is
/// only touched between suspension points. Audio delivery runs on the source's real-time thread
/// and touches nothing but the `nonisolated` members.
@MainActor
public final class SyncEngine {
    public nonisolated let timeline: AudioTimeline
    public nonisolated let context: PlaybackContext
    public nonisolated let meter: LevelMeter

    /// Applied in place to captured audio before it enters the timeline. Set before `setSource`.
    public var effects: AudioEffect?

    /// Lower bound for the presentation delay.
    public var baseDelay: Double = 0.080 { didSet { refreshPresentationDelay() } }

    /// How long after its mapped host time captured audio can take to reach the timeline
    /// (tap IO latency + conversion + scheduling). A sink's `requiredDelay` assumes the audio is
    /// already in the timeline, so the engine adds this on top. Measured for CaptureKit:
    /// 24–40 ms typical, 60 ms around splices.
    public var captureAllowance: Double = 0.060 { didSet { refreshPresentationDelay() } }

    public private(set) var source: AudioSource?
    public private(set) var activeSinks: [String: AudioSink] = [:]

    public init() {
        let timeline = AudioTimeline(sampleRate: MasterFormat.sampleRate)
        self.timeline = timeline
        context = PlaybackContext(timeline: timeline, presentationDelay: 0.080)
        meter = LevelMeter()
    }

    // MARK: Source

    /// Replaces the current source (pass nil to stop capturing).
    public func setSource(_ newSource: AudioSource?) throws {
        source?.stop()
        source = nil
        timeline.reset()
        guard let newSource else { return }
        try newSource.start(deliver: Self.makeDeliveryHandler(timeline: timeline, meter: meter, effects: effects))
        source = newSource
    }

    /// Built in a nonisolated context on purpose: the handler runs on a real-time audio thread
    /// and must not inherit main-actor isolation.
    private nonisolated static func makeDeliveryHandler(timeline: AudioTimeline, meter: LevelMeter,
                                                        effects: AudioEffect?) -> AudioDeliveryHandler {
        // After `process`, the first frame of the buffer is audio that entered the effect
        // `latencyFrames` earlier, i.e. was captured that much before `hostTime`.
        let effectLatency = Double(effects?.latencyFrames ?? 0) / MasterFormat.sampleRate
        return { buffer, frameCount, hostTime in
            effects?.process(buffer, frameCount: frameCount)
            meter.process(buffer, frameCount: frameCount)
            timeline.append(buffer, frameCount: frameCount, hostTime: hostTime - effectLatency)
        }
    }

    // MARK: Sinks

    public func isActive(_ id: String) -> Bool { activeSinks[id] != nil }

    /// Starts a sink and includes it in the delay calculation. The delay is raised *before* the
    /// sink starts so a network sink never begins with less buffering than it needs.
    /// Throws what the sink throws (see `SinkError`); the sink is then no longer registered.
    public func activate(_ sink: AudioSink) async throws {
        let id = sink.descriptor.id
        if let existing = activeSinks[id] {
            if existing === sink { return }
            activeSinks[id] = nil
            await existing.stop()
        }
        activeSinks[id] = sink
        refreshPresentationDelay()
        do {
            try await sink.start(context: context)
        } catch {
            if activeSinks[id] === sink { activeSinks[id] = nil }
            refreshPresentationDelay()
            throw error
        }
        // A sink may only learn its real requirement while connecting (e.g. receiver latency).
        refreshPresentationDelay()
    }

    public func deactivate(id: String) async {
        guard let sink = activeSinks.removeValue(forKey: id) else { return }
        refreshPresentationDelay()
        await sink.stop()
    }

    public func deactivateAll() async {
        let sinks = activeSinks
        activeSinks.removeAll()
        refreshPresentationDelay()
        for sink in sinks.values { await sink.stop() }
    }

    /// Recomputes the global delay from the active sinks' `requiredDelay`. Called automatically
    /// on activation changes; call it yourself when a playing sink's requirement changes.
    public func refreshPresentationDelay() {
        let required = activeSinks.values.map(\.requiredDelay).max() ?? 0
        let target = max(baseDelay, required + captureAllowance)
        if abs(context.presentationDelay - target) > 0.0005 {
            context.presentationDelay = target
            Log.info("engine", String(format: "presentation delay → %.0f ms", target * 1000))
        }
    }
}
