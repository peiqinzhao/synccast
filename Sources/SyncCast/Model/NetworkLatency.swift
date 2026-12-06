import Foundation

// =====================================================================================
// Network speaker latency.
//
// Every speaker plays frame f at capture time + presentation delay, and the engine sets that
// delay to the largest `requiredDelay` of the active speakers (+ the capture allowance). A
// network speaker's requirement is the buffer it gets to ride out network hiccups — a choice,
// not a property of the device: more buffer is more robust, less is more responsive. The user
// picks a preset; a speaker can override it. What a receiver really tolerates at low buffers is
// only known by listening, so nothing here changes automatically.
// =====================================================================================

/// Which column of the preset table a network speaker uses.
enum NetworkSpeakerClass: String, Codable, Sendable, Hashable {
    /// SyncCast Satellite (our receiver; measured loss-free down to 0.20 s on impaired networks).
    case satellite
    /// Every other AirPlay receiver, classic and AirPlay 2.
    case otherAirPlay
}

/// The "Network speaker latency" setting.
enum NetworkLatency: String, Codable, Sendable, CaseIterable, Identifiable {
    case standard
    case low
    case lowest

    static let `default` = NetworkLatency.low

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: return "Standard"
        case .low: return "Low"
        case .lowest: return "Lowest"
        }
    }

    var subtitle: String {
        switch self {
        case .standard: return "most robust"
        case .low: return "recommended"
        case .lowest: return "may drop out on a busy network"
        }
    }

    /// The buffer (the sink's `requiredDelay`, seconds) this preset gives a speaker class.
    /// THE table — every other place reads it from here.
    func buffer(for kind: NetworkSpeakerClass) -> Double {
        switch (self, kind) {
        case (.standard, .satellite): return 0.50
        case (.standard, .otherAirPlay): return 2.0
        case (.low, .satellite): return 0.25
        case (.low, .otherAirPlay): return 0.50
        case (.lowest, .satellite): return 0.15
        case (.lowest, .otherAirPlay): return 0.30
        }
    }

    /// Per-speaker override range (seconds).
    static let overrideRange: ClosedRange<Double> = 0.10...2.0

    /// Delays and buffers: "0.31 s", "0.50 s", "2.06 s", "2.0 s".
    static func format(_ seconds: Double) -> String {
        let cs = (seconds * 100).rounded()
        if seconds >= 1 && cs.truncatingRemainder(dividingBy: 10) == 0 { return String(format: "%.1f s", cs / 100) }
        return String(format: "%.2f s", cs / 100)
    }

    static func milliseconds(_ seconds: Double) -> String { String(format: "%.0f ms", seconds * 1000) }
}

/// Why the presentation delay is what it is: the speaker with the largest requirement.
struct DelaySource: Equatable, Sendable {
    enum Cause: Equatable, Sendable {
        /// Its network buffer from the preset.
        case preset(NetworkLatency)
        /// Its own per-speaker buffer setting.
        case speakerSetting
        /// The speaker asks for more than its configured buffer (e.g. its reported latency).
        case speakerMinimum(configured: Double)
        /// A local device's own output latency (Bluetooth, USB, display, …).
        case deviceLatency(transport: String)
    }

    var speakerID: String
    var speakerName: String
    /// The speaker's `requiredDelay`, seconds.
    var required: Double
    var cause: Cause

    /// "network buffer, Low", "Bluetooth latency", …
    var causeText: String {
        switch cause {
        case .preset(let p): return "network buffer \(NetworkLatency.format(required)), \(p.title)"
        case .speakerSetting: return "its own buffer setting, \(NetworkLatency.format(required))"
        case .speakerMinimum: return "the speaker asks for \(NetworkLatency.format(required))"
        case .deviceLatency(let transport):
            if transport == "Bluetooth" { return "Bluetooth latency" }
            return transport.isEmpty ? "its output latency" : "output latency (\(transport))"
        }
    }
}

/// One active speaker's share of the delay (the details popover lists them).
struct DelayEntry: Equatable, Sendable, Identifiable {
    var source: DelaySource
    var id: String { source.speakerID }
}
