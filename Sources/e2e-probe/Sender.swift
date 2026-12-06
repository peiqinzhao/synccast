import AirPlayKit
import EffectsKit
import Foundation
import ReceiverKit
import SyncCastCore

/// The sender side exactly as the app wires it: synthetic capture → EffectsChain → SyncEngine
/// timeline → sinks registered with the engine (which owns the presentation delay).
@MainActor
final class SenderRig {
    let engine = SyncEngine()
    let effects: EffectsChain?
    let source: SyntheticCaptureSource
    /// (host time, presentationDelay) after every change made through this rig.
    private(set) var delayLog: [(t: Double, d: Double)] = []
    private(set) var events: [(t: Double, name: String)] = []
    let origin = HostClock.now()

    init(ppm: Double, useEffects: Bool) {
        source = SyntheticCaptureSource(ppm: ppm)
        effects = useEffects ? EffectsChain(sampleRate: 44_100) : nil
    }

    /// Delay the effects add to content relative to its capture timestamps that nobody
    /// compensates. Zero since `SyncEngine` shifts timestamps by `AudioEffect.latencyFrames`.
    var effectsLatency: Double { 0 }

    func startSource() throws {
        engine.effects = effects
        try engine.setSource(source)
        logDelay()
    }

    func activate(_ sink: AudioSink) throws {
        let engine = self.engine
        try pumpAwait { try await engine.activate(sink) }
        logDelay()
    }

    func deactivate(_ sink: AudioSink) {
        let engine = self.engine, id = sink.descriptor.id
        _ = try? pumpAwait { await engine.deactivate(id: id) }
        logDelay()
    }

    func deactivateAll() {
        let engine = self.engine
        _ = try? pumpAwait { await engine.deactivateAll() }
        logDelay()
    }

    func setBaseDelay(_ d: Double) {
        engine.baseDelay = d
        logDelay()
    }

    func stopSource() { try? engine.setSource(nil) }

    var presentationDelay: Double { engine.context.presentationDelay }

    func mark(_ name: String) {
        let t = HostClock.now()
        events.append((t, name))
        print(String(format: "  [%7.2f s] %@  (delay %.0f ms)", t - origin, name, presentationDelay * 1000))
    }

    private func logDelay() {
        let d = engine.context.presentationDelay
        if delayLog.last?.d != d { delayLog.append((HostClock.now(), d)) }
    }

    /// presentationDelay in effect for a marker audible at `t` (nil within `guardTime` after a change).
    func delay(atAudible t: Double, guardTime: Double = 0.15) -> Double? {
        guard let i = delayLog.lastIndex(where: { $0.t <= t }) else { return nil }
        if t - delayLog[i].t < guardTime { return nil }
        return delayLog[i].d
    }

    func makeAirPlaySink(_ device: AirPlayDevice, requiredDelay: Double? = nil, encrypt: Bool = false) -> AirPlaySink {
        let s = AirPlaySink(device: device)
        if let requiredDelay { s.timingProfile.requiredDelay = requiredDelay }
        if encrypt { s.options.encryption = .rsa }
        s.options.initialRTPTime = 1_000_000   // no 32-bit wrap during a run (MappingSampler)
        s.volume = 0     // AirPlay −144 dB: the receiver's sink is told to mute (and is pinned to 0 anyway)
        return s
    }
}
