import Foundation
import Observation
import SyncCastCore

/// Master volume, balance and EQ as shown in the Effects window; pushes every change to the
/// backend's `EffectsControl` and persists it.
@MainActor
@Observable
final class EffectsModel {
    static let gainRange: ClosedRange<Float> = -12...12

    @ObservationIgnored private let control: EffectsControl
    @ObservationIgnored private let prefs: Preferences

    let bandFrequencies: [Double]
    let presets: [EQPresetInfo]

    var masterVolume: Float {
        didSet { control.masterVolume = masterVolume; save() }
    }
    var balance: Float {
        didSet { control.balance = balance; save() }
    }
    var eqEnabled: Bool {
        didSet { control.eqEnabled = eqEnabled; save() }
    }
    private(set) var gains: [Float]

    init(control: EffectsControl, prefs: Preferences) {
        self.control = control
        self.prefs = prefs
        bandFrequencies = control.bandFrequencies
        presets = control.presets
        let saved = prefs.effects
        masterVolume = min(max(saved.masterVolume, 0), 1)
        balance = min(max(saved.balance, -1), 1)
        eqEnabled = saved.eqEnabled
        var g = saved.gains
        if g.count != control.bandFrequencies.count {
            g = Array(repeating: 0, count: control.bandFrequencies.count)
        }
        gains = g.map { min(max($0, Self.gainRange.lowerBound), Self.gainRange.upperBound) }
        control.masterVolume = masterVolume
        control.balance = balance
        control.eqGains = gains
        control.eqEnabled = eqEnabled
    }

    /// The preset whose gains match the current curve, or nil for a custom curve.
    var matchingPreset: EQPresetInfo? {
        presets.first { preset in
            preset.gains.count == gains.count && zip(preset.gains, gains).allSatisfy { abs($0 - $1) < 0.05 }
        }
    }

    var isFlat: Bool { gains.allSatisfy { abs($0) < 0.05 } }

    func setGain(_ band: Int, _ dB: Float) {
        guard gains.indices.contains(band) else { return }
        let snapped = (min(max(dB, Self.gainRange.lowerBound), Self.gainRange.upperBound) * 2).rounded() / 2
        guard gains[band] != snapped else { return }
        gains[band] = snapped
        control.eqGains = gains
        if !eqEnabled { eqEnabled = true }
        save()
    }

    func apply(_ preset: EQPresetInfo) {
        guard preset.gains.count == gains.count else { return }
        gains = preset.gains
        control.eqGains = gains
        eqEnabled = !isFlat
        save()
    }

    func resetEQ() {
        gains = Array(repeating: 0, count: gains.count)
        control.eqGains = gains
        save()
    }

    private func save() {
        prefs.effects = EffectsPrefs(masterVolume: masterVolume, balance: balance, eqEnabled: eqEnabled, gains: gains)
    }

    static func formatFrequency(_ hz: Double) -> String {
        hz >= 1000 ? (hz.truncatingRemainder(dividingBy: 1000) == 0 ? "\(Int(hz / 1000))k" : String(format: "%.1fk", hz / 1000)) : "\(Int(hz))"
    }

    static func formatGain(_ dB: Float) -> String {
        if abs(dB) < 0.05 { return "0" }
        return String(format: "%+.1f", dB)
    }

    static func formatBalance(_ b: Float) -> String {
        let pct = Int((abs(b) * 100).rounded())
        if pct == 0 { return "Centered" }
        return b < 0 ? "\(pct)% Left" : "\(pct)% Right"
    }
}
