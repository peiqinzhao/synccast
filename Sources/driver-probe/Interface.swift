import CoreAudio
import Foundation

/// The SyncCast virtual output device's interface, mirrored from
/// Drivers/VirtualOutput/src/SyncCastVirtualOutput.h (Swift cannot include the C header;
/// `driver-probe selftest` checks that both agree).
enum VirtualOutput {
    static let bundleID = "app.synccast.VirtualOutput"
    static let deviceUID = "app.synccast.VirtualOutput.Device"
    static let modelUID = "app.synccast.VirtualOutput.Model"
    static let deviceName = "SyncCast"
    static let manufacturer = "SyncCast"
    static let modelName = "SyncCast Virtual Output"
    static let installedPath = "/Library/Audio/Plug-Ins/HAL/SyncCast.driver"

    /// 'SCLt': CFPropertyList. Set a CFNumber (seconds) or {latency, lease}; get a CFNumber.
    static let propertyLatency: AudioObjectPropertySelector = 0x5343_4C74
    /// 'SCst': CFDictionary, read-only.
    static let propertyStatus: AudioObjectPropertySelector = 0x5343_7374

    static let keyLatency = "latency"
    static let keyLease = "lease"

    static let maxLatencySeconds = 10.0
    static let defaultLeaseSeconds = 5.0
    static let minLeaseSeconds = 0.1
    static let maxLeaseSeconds = 60.0
    static let minChangeInterval = 1.0
    static let volumeMinDB: Float = -96
    static let volumeMaxDB: Float = 0
    static let zeroTimeStampPeriod: UInt32 = 16384

    enum StatusKey {
        static let version = "version"
        static let latencySeconds = "latencySeconds"
        static let latencyFrames = "latencyFrames"
        static let changePending = "changePending"
        static let leaseRemaining = "leaseRemaining"
        static let controllerPID = "controllerPID"
        static let sampleRate = "sampleRate"
        static let ioRunning = "ioRunning"
        static let clients = "clients"
        static let ioCycles = "ioCycles"
        static let ioFrames = "ioFrames"
        static let sinceAudio = "secondsSinceAudio"
        static let latencyChanges = "latencyChanges"
        static let leaseExpiries = "leaseExpiries"
        static let volume = "volume"
        static let mute = "mute"
    }

    /// The value to set on 'SCLt'. Without a lease the driver applies its default (5 s).
    static func latencyValue(seconds: Double, lease: Double? = nil) -> CFPropertyList {
        guard let lease else { return NSNumber(value: seconds) }
        return [keyLatency: NSNumber(value: seconds), keyLease: NSNumber(value: lease)] as NSDictionary
    }

    /// The driver's volume taper: gain = scalar², dB = 40·log10(scalar), floored at −96 dB.
    static func scalarToDB(_ s: Float) -> Float {
        guard s > 0 else { return volumeMinDB }
        if s >= 1 { return volumeMaxDB }
        return max(volumeMinDB, 40 * log10f(s))
    }

    static func dbToScalar(_ db: Float) -> Float {
        guard db > volumeMinDB else { return 0 }
        if db >= volumeMaxDB { return 1 }
        return powf(10, db / 40)
    }
}

/// The driver's status dictionary ('SCst'), decoded.
struct DriverStatus: Equatable {
    var version = ""
    var latencySeconds = 0.0
    var latencyFrames = 0
    var changePending = false
    var leaseRemaining = 0.0
    var controllerPID = 0
    var sampleRate = 0.0
    var ioRunning = 0
    var clients = 0
    var ioCycles = 0
    var ioFrames = 0
    var secondsSinceAudio = -1.0
    var latencyChanges = 0
    var leaseExpiries = 0
    var volume = 0.0
    var mute = false

    init() {}

    init?(_ plist: CFPropertyList?) {
        guard let d = plist as? [String: Any] else { return nil }
        typealias K = VirtualOutput.StatusKey
        func num(_ k: String) -> Double? { (d[k] as? NSNumber)?.doubleValue }
        version = d[K.version] as? String ?? ""
        latencySeconds = num(K.latencySeconds) ?? 0
        latencyFrames = Int(num(K.latencyFrames) ?? 0)
        changePending = (d[K.changePending] as? NSNumber)?.boolValue ?? false
        leaseRemaining = num(K.leaseRemaining) ?? 0
        controllerPID = Int(num(K.controllerPID) ?? 0)
        sampleRate = num(K.sampleRate) ?? 0
        ioRunning = Int(num(K.ioRunning) ?? 0)
        clients = Int(num(K.clients) ?? 0)
        ioCycles = Int(num(K.ioCycles) ?? 0)
        ioFrames = Int(num(K.ioFrames) ?? 0)
        secondsSinceAudio = num(K.sinceAudio) ?? -1
        latencyChanges = Int(num(K.latencyChanges) ?? 0)
        leaseExpiries = Int(num(K.leaseExpiries) ?? 0)
        volume = num(K.volume) ?? 0
        mute = (d[K.mute] as? NSNumber)?.boolValue ?? false
    }

    var lines: [String] {
        let audio = secondsSinceAudio < 0 ? "never" : String(format: "%.1f s ago", secondsSinceAudio)
        return [
            "driver version        \(version)",
            String(format: "requested latency     %.3f s (lease %@)", latencySeconds,
                   leaseRemaining > 0 ? String(format: "%.1f s left, pid %d", leaseRemaining, controllerPID) : "none"),
            "applied latency       \(latencyFrames) frames\(changePending ? " (change pending)" : "")",
            String(format: "sample rate           %.0f Hz", sampleRate),
            "IO                    \(ioRunning) client(s) running, \(clients) client(s) attached, \(ioCycles) cycles, \(ioFrames) frames discarded",
            "last non-silent audio \(audio)",
            "since load            \(latencyChanges) latency change(s), \(leaseExpiries) lease expiry(ies)",
            String(format: "volume                %.3f (%.1f dB)%@", volume, VirtualOutput.scalarToDB(Float(volume)), mute ? ", muted" : ""),
        ]
    }
}
