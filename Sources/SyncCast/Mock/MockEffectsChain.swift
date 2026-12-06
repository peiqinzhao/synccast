import Foundation
import os
import SyncCastCore

/// Mock of EffectsKit's `EffectsChain`: applies master volume and balance for real (so the meter
/// responds); the EQ parameters are stored but not applied.
final class MockEffectsChain: EffectsControl, AudioEffect, @unchecked Sendable {
    private struct Params {
        var masterVolume: Float = 1
        var balance: Float = 0
        var eqEnabled = false
        var eqGains: [Float] = Array(repeating: 0, count: 10)
    }
    private let params = OSAllocatedUnfairLock(initialState: Params())

    var audioEffect: AudioEffect { self }

    var masterVolume: Float {
        get { params.withLock { $0.masterVolume } }
        set { params.withLock { $0.masterVolume = newValue } }
    }
    var balance: Float {
        get { params.withLock { $0.balance } }
        set { params.withLock { $0.balance = newValue } }
    }
    var eqEnabled: Bool {
        get { params.withLock { $0.eqEnabled } }
        set { params.withLock { $0.eqEnabled = newValue } }
    }
    var eqGains: [Float] {
        get { params.withLock { $0.eqGains } }
        set { params.withLock { $0.eqGains = newValue } }
    }

    let bandFrequencies: [Double] = [32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]

    let presets: [EQPresetInfo] = [
        EQPresetInfo(name: "Flat", gains: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]),
        EQPresetInfo(name: "Bass Boost", gains: [6, 5, 4, 2.5, 1, 0, 0, 0, 0, 0]),
        EQPresetInfo(name: "Bass Reducer", gains: [-6, -5, -4, -2.5, -1, 0, 0, 0, 0, 0]),
        EQPresetInfo(name: "Treble Boost", gains: [0, 0, 0, 0, 0, 1, 2.5, 4, 5, 6]),
        EQPresetInfo(name: "Vocal Boost", gains: [-2, -1.5, -1, 1, 3.5, 3.5, 3, 1.5, 0, -1]),
        EQPresetInfo(name: "Loudness", gains: [6, 4, 0, 0, -2, 0, -1, -4, 5, 1]),
        EQPresetInfo(name: "Acoustic", gains: [5, 5, 4, 1, 1.5, 1, 3, 3.5, 3, 2]),
        EQPresetInfo(name: "Electronic", gains: [4.5, 4, 1, 0, -2, 2, 1, 1, 4, 5]),
        EQPresetInfo(name: "Classical", gains: [4.5, 3.5, 3, 2.5, -1.5, -1.5, 0, 2, 3, 3.5]),
        EQPresetInfo(name: "Spoken Word", gains: [-3.5, -1, 0, 0.5, 3.5, 4.5, 4.5, 4, 2, 0]),
    ]

    func process(_ buffer: UnsafeMutablePointer<Float>, frameCount: Int) {
        let (volume, balance) = params.withLock { ($0.masterVolume, $0.balance) }
        let gain = volume * volume
        let left = gain * min(1, 1 - balance)
        let right = gain * min(1, 1 + balance)
        if left == 1 && right == 1 { return }
        for i in 0..<frameCount {
            buffer[i * 2] *= left
            buffer[i * 2 + 1] *= right
        }
    }
}
