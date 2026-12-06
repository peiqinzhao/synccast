import Foundation
import Observation
import SyncCastCore

/// Display state of the stereo level meter, fed from `SyncEngine.meter` at ~30 Hz.
@MainActor
@Observable
final class MeterModel {
    static let floorDB: Float = -60

    /// 0…1 bar positions (linear in dB between `floorDB` and 0 dBFS).
    private(set) var left: Float = 0
    private(set) var right: Float = 0
    /// Peak-hold markers, same scale.
    private(set) var holdLeft: Float = 0
    private(set) var holdRight: Float = 0

    @ObservationIgnored private var holdAgeLeft: Double = 0
    @ObservationIgnored private var holdAgeRight: Double = 0

    private let releasePerSecond: Float = 0.45
    private let holdSeconds = 1.2
    private let holdFallPerSecond: Float = 0.6

    static func position(forLinear peak: Float) -> Float {
        guard peak > 0 else { return 0 }
        let dB = 20 * log10(peak)
        return min(max((dB - floorDB) / -floorDB, 0), 1)
    }

    func ingest(peakLeft: Float, peakRight: Float, dt: Double) {
        left = Self.ballistics(current: left, target: Self.position(forLinear: peakLeft), dt: dt, release: releasePerSecond)
        right = Self.ballistics(current: right, target: Self.position(forLinear: peakRight), dt: dt, release: releasePerSecond)
        (holdLeft, holdAgeLeft) = hold(holdLeft, holdAgeLeft, left, dt)
        (holdRight, holdAgeRight) = hold(holdRight, holdAgeRight, right, dt)
    }

    /// Shows a fixed level (snapshots / previews).
    func set(left: Float, right: Float, holdLeft: Float, holdRight: Float) {
        self.left = left; self.right = right
        self.holdLeft = holdLeft; self.holdRight = holdRight
    }

    func reset() {
        set(left: 0, right: 0, holdLeft: 0, holdRight: 0)
    }

    private static func ballistics(current: Float, target: Float, dt: Double, release: Float) -> Float {
        target >= current ? target : max(target, current - release * Float(dt))
    }

    private func hold(_ value: Float, _ age: Double, _ level: Float, _ dt: Double) -> (Float, Double) {
        if level >= value { return (level, 0) }
        let newAge = age + dt
        if newAge < holdSeconds { return (value, newAge) }
        return (max(level, value - holdFallPerSecond * Float(dt)), newAge)
    }
}
