import CoreAudio
import Foundation
import SyncCastCore

/// A Core Audio device that can play audio.
public struct OutputDevice: Identifiable, Hashable, Sendable {
    public enum Transport: String, Hashable, Sendable, CaseIterable {
        case builtIn, usb, bluetooth, hdmi, displayPort, airplay, virtual, aggregate, other

        public var displayName: String {
            switch self {
            case .builtIn: return "Built-in"
            case .usb: return "USB"
            case .bluetooth: return "Bluetooth"
            case .hdmi: return "HDMI"
            case .displayPort: return "DisplayPort"
            case .airplay: return "AirPlay"
            case .virtual: return "Virtual"
            case .aggregate: return "Aggregate"
            case .other: return "Other"
            }
        }
    }

    public var id: String { uid }
    public let uid: String
    public let deviceID: UInt32
    public let name: String
    public let transport: Transport
    public let isDefaultOutput: Bool
    public let nominalSampleRate: Double
    public let outputChannels: Int

    public init(uid: String, deviceID: UInt32, name: String, transport: Transport, isDefaultOutput: Bool,
                nominalSampleRate: Double, outputChannels: Int) {
        self.uid = uid; self.deviceID = deviceID; self.name = name; self.transport = transport
        self.isDefaultOutput = isDefaultOutput; self.nominalSampleRate = nominalSampleRate
        self.outputChannels = outputChannels
    }

    /// Raw Core Audio transport four-char code (for diagnostics).
    public var rawTransportCode: String {
        CAProp.fourCC(CAProp.u32(deviceID, kAudioDevicePropertyTransportType) ?? 0)
    }

    /// Current output latency components as reported by the device (nil if it is gone).
    public func queryLatency() -> OutputLatency? { OutputLatency.query(deviceID) }

    /// Re-reads the device by UID (its AudioDeviceID can change across reconnects).
    public static func lookup(uid: String) -> OutputDevice? {
        guard let id = CAProp.deviceID(forUID: uid) else { return nil }
        return OutputDeviceCatalog.makeDevice(id, defaultOutput: CAProp.defaultOutputDevice())
    }
}

/// Output-side latency components reported by Core Audio, in device frames.
///
/// Timing model (verified by `output-probe --list`/sink runs: `outputTime − now` measured in the
/// IOProc ≈ `bufferFrames + safetyOffsetFrames`): the IOProc's `inOutputTime` is the moment the
/// hardware *consumes* the first frame of the buffer. The safety offset is the margin between
/// the IOProc and that moment, so it is already inside `inOutputTime`; what still has to be
/// added to get the moment the frame is *audible* is the presentation latency
/// `deviceFrames + streamFrames`.
public struct OutputLatency: Sendable, Equatable {
    public let deviceFrames: UInt32
    public let streamFrames: UInt32
    public let safetyOffsetFrames: UInt32
    public let bufferFrames: UInt32
    public let sampleRate: Double

    /// Seconds from `inOutputTime` (hardware consumes the frame) to audible.
    public var presentationSeconds: Double { (Double(deviceFrames) + Double(streamFrames)) / sampleRate }
    /// Seconds from the IOProc being called to `inOutputTime`.
    public var ioLeadSeconds: Double { (Double(bufferFrames) + Double(safetyOffsetFrames)) / sampleRate }
    /// Seconds from the IOProc being called to the first frame being audible.
    public var totalSeconds: Double { presentationSeconds + ioLeadSeconds }

    static func query(_ device: AudioDeviceID) -> OutputLatency? {
        let out = kAudioObjectPropertyScopeOutput
        guard let rate = CAProp.f64(device, kAudioDevicePropertyNominalSampleRate), rate > 0 else { return nil }
        let deviceLatency = CAProp.u32(device, kAudioDevicePropertyLatency, out) ?? 0
        let safety = CAProp.u32(device, kAudioDevicePropertySafetyOffset, out) ?? 0
        let buffer = CAProp.u32(device, kAudioDevicePropertyBufferFrameSize, out) ?? 512
        var streamLatency: UInt32 = 0
        let streams = CAProp.array(device, kAudioDevicePropertyStreams, out, of: AudioStreamID.self)
        if let first = streams.first {
            streamLatency = CAProp.u32(first, kAudioStreamPropertyLatency) ?? 0
        }
        return OutputLatency(deviceFrames: deviceLatency, streamFrames: streamLatency, safetyOffsetFrames: safety,
                             bufferFrames: buffer, sampleRate: rate)
    }
}

/// Enumerates output devices and reports changes.
public final class OutputDeviceCatalog {
    /// Called on the main queue when the device list, the default output, or a device's nominal
    /// sample rate changes.
    public var onChange: (() -> Void)?

    private var monitoring = false
    private var systemListener: CAListenerBlock?
    private var rateListeners: [AudioDeviceID: CAListenerBlock] = [:]

    public init() {}

    deinit { stopMonitoring() }

    /// Devices with output channels, in Core Audio order; hidden devices and SyncCast's own
    /// (private) aggregate devices are excluded.
    public func devices() -> [OutputDevice] {
        let defaultID = CAProp.defaultOutputDevice()
        return CAProp.deviceIDs().compactMap { Self.makeDevice($0, defaultOutput: defaultID) }
    }

    public func startMonitoring() {
        guard !monitoring else { return }
        monitoring = true
        let block: CAListenerBlock = { [weak self] _, _ in
            self?.refreshRateListeners()
            self?.onChange?()
        }
        systemListener = block
        let system = AudioObjectID(kAudioObjectSystemObject)
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice] {
            var addr = CAProp.address(selector)
            CAListener.add(system, &addr, DispatchQueue.main, block)
        }
        refreshRateListeners()
    }

    public func stopMonitoring() {
        guard monitoring else { return }
        monitoring = false
        let system = AudioObjectID(kAudioObjectSystemObject)
        if let block = systemListener {
            for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice] {
                var addr = CAProp.address(selector)
                CAListener.remove(system, &addr, DispatchQueue.main, block)
            }
        }
        systemListener = nil
        for (id, block) in rateListeners {
            var addr = CAProp.address(kAudioDevicePropertyNominalSampleRate)
            CAListener.remove(id, &addr, DispatchQueue.main, block)
        }
        rateListeners.removeAll()
    }

    private func refreshRateListeners() {
        guard monitoring else { return }
        let current = Set(devices().map { AudioDeviceID($0.deviceID) })
        for (id, block) in rateListeners where !current.contains(id) {
            var addr = CAProp.address(kAudioDevicePropertyNominalSampleRate)
            CAListener.remove(id, &addr, DispatchQueue.main, block)
            rateListeners[id] = nil
        }
        for id in current where rateListeners[id] == nil {
            let block: CAListenerBlock = { [weak self] _, _ in self?.onChange?() }
            var addr = CAProp.address(kAudioDevicePropertyNominalSampleRate)
            if CAListener.add(id, &addr, DispatchQueue.main, block) == noErr {
                rateListeners[id] = block
            }
        }
    }

    // MARK: - Classification

    static func makeDevice(_ id: AudioDeviceID, defaultOutput: AudioDeviceID?) -> OutputDevice? {
        let channels = CAProp.channelCount(id, scope: kAudioObjectPropertyScopeOutput)
        guard channels > 0, let uid = CAProp.string(id, kAudioDevicePropertyDeviceUID) else { return nil }
        if (CAProp.u32(id, kAudioDevicePropertyIsHidden) ?? 0) != 0 { return nil }
        let transportCode = CAProp.u32(id, kAudioDevicePropertyTransportType) ?? 0
        if isOwnPrivateAggregate(id, uid: uid, transportCode: transportCode) { return nil }
        let name = CAProp.string(id, kAudioObjectPropertyName) ?? uid
        return OutputDevice(uid: uid, deviceID: id, name: name,
                            transport: classify(id, transportCode: transportCode),
                            isDefaultOutput: id == defaultOutput,
                            nominalSampleRate: CAProp.f64(id, kAudioDevicePropertyNominalSampleRate) ?? 0,
                            outputChannels: channels)
    }

    static func isOwnPrivateAggregate(_ id: AudioDeviceID, uid: String, transportCode: UInt32) -> Bool {
        let lowered = uid.lowercased()
        if lowered.hasPrefix("app.synccast") || lowered.contains("synccast") { return true }
        guard transportCode == kAudioDeviceTransportTypeAggregate else { return false }
        // Private aggregates (process-tap graphs etc.) are only visible inside the process that made
        // them, i.e. they are ours by definition.
        if let composition = CAProp.dictionary(id, kAudioAggregateDevicePropertyComposition),
           let isPrivate = composition[kAudioAggregateDeviceIsPrivateKey] as? NSNumber, isPrivate.boolValue {
            return true
        }
        return false
    }

    static func classify(_ id: AudioDeviceID, transportCode: UInt32) -> OutputDevice.Transport {
        switch transportCode {
        case kAudioDeviceTransportTypeBuiltIn: return .builtIn
        case kAudioDeviceTransportTypeUSB: return .usb
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return .bluetooth
        case kAudioDeviceTransportTypeHDMI: return .hdmi
        case kAudioDeviceTransportTypeDisplayPort: return .displayPort
        case kAudioDeviceTransportTypeAirPlay: return .airplay
        case kAudioDeviceTransportTypeVirtual: return .virtual
        case kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeAutoAggregate: return .aggregate
        case kAudioDeviceTransportTypeUnknown:
            // Third-party AudioServerPlugIns (Loopback, Background Music, …) frequently leave the
            // transport unset. A device served by a non-Apple HAL plug-in with no transport is a
            // software device.
            if let plugin = owningPluginBundleID(id), !plugin.hasPrefix("com.apple.") { return .virtual }
            return .other
        default:
            return .other
        }
    }

    static func owningPluginBundleID(_ id: AudioDeviceID) -> String? {
        guard let plugin = CAProp.u32(id, kAudioObjectPropertyOwner), plugin != kAudioObjectUnknown,
              plugin != AudioObjectID(kAudioObjectSystemObject) else { return nil }
        return CAProp.string(plugin, kAudioPlugInPropertyBundleID)
    }
}
