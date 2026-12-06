import CoreAudio
import Foundation
import SyncCastCore

/// Which clock drives the private aggregate device hosting the tap.
public enum CaptureClockMode: String, Sendable, CaseIterable {
    /// Aggregate contains only the tap. Measured on macOS 15: its IO and timestamps then run on a
    /// synthetic host-time clock at exactly the nominal rate, not on the hardware clock the tapped
    /// processes render to. Used as the fallback.
    case tapOnly
    /// The output device the captured audio plays on (default output, or the app's own output
    /// device) is the aggregate's main sub-device and clock; the tap is attached with drift
    /// compensation. Devices with input streams are never used (they would start microphone IO).
    case outputDevice
}

/// Something that runs one capture IOProc and feeds a `StreamProcessor`.
protocol CaptureGraph: AnyObject {
    var session: Int { get }
    var processor: StreamProcessor { get }
    /// Device whose liveness / rate the owner should watch.
    var ioDevice: AudioObjectID { get }
    var summary: String { get }
    func start() throws
    func stop()
}

private let captureIOProc: AudioDeviceIOProc = { _, _, inputData, inputTime, _, _, clientData in
    guard let clientData else { return noErr }
    Unmanaged<StreamProcessor>.fromOpaque(clientData).takeUnretainedValue().process(inputData, inputTime)
    return noErr
}

/// UID prefix of SyncCast's private aggregate devices (hidden from device lists).
let aggregateUIDPrefix = "app.synccast.capture."

/// Process tap + private aggregate device + IOProc. Created and destroyed on the control queue.
@available(macOS 14.2, *)
final class TapGraph: CaptureGraph {

    let session: Int
    let processor: StreamProcessor
    let clockMode: CaptureClockMode
    let tapFormat: AudioStreamBasicDescription
    let mainDeviceUID: String?
    private(set) var tapID = AudioObjectID(kAudioObjectUnknown)
    private(set) var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var running = false
    private(set) var tapDescription: CATapDescription

    var ioDevice: AudioObjectID { aggregateID }

    var summary: String {
        String(format: "tap %u + aggregate %u (%@%@), %.0f Hz × %u ch → 44100 Hz (L/M %d/%d, %d taps/phase, delay %.2f in-frames), buffer #%d",
               tapID, aggregateID, clockMode.rawValue, mainDeviceUID.map { " main=\($0)" } ?? "",
               processor.inputRate, tapFormat.mChannelsPerFrame, processor.resampler.up, processor.resampler.down,
               processor.resampler.tapsPerPhase, processor.resampler.delayInputFrames, processor.firstBuffer)
    }

    /// - clockDeviceUID: for `.outputDevice`, the device to use as clock (nil = default output).
    init(session: Int, description: CATapDescription, clockMode: CaptureClockMode, clockDeviceUID: String? = nil,
         gate: DeliveryGate) throws {
        self.session = session
        self.clockMode = clockMode
        self.tapDescription = description

        var tap = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateProcessTap(description, &tap), "AudioHardwareCreateProcessTap")
        var agg = AudioObjectID(kAudioObjectUnknown)
        do {
            let format = try CA.get(tap, kAudioTapPropertyFormat, initial: AudioStreamBasicDescription())
            let tapUID = CA.string(tap, kAudioTapPropertyUID) ?? description.uuid.uuidString

            var main: String?
            if clockMode == .outputDevice {
                var device = AudioObjectID(kAudioObjectUnknown)
                if let want = clockDeviceUID, let dev = CA.device(forUID: want), CA.isAlive(dev) {
                    device = dev
                    main = want
                } else {
                    device = CA.defaultOutputDevice
                    guard device != kAudioObjectUnknown, let uid = CA.deviceUID(device) else {
                        throw CaptureError.unrecoverable("no default output device")
                    }
                    main = uid
                }
                // A sub-device with input streams (USB headset, audio interface) would make the
                // aggregate run that device's input: microphone TCC + the orange privacy indicator
                // for what is a system-audio capture. Such devices are not used as the clock.
                if CA.channelCount(device, kAudioObjectPropertyScopeInput) > 0 {
                    throw CaptureError.unsupportedFormat("clock device \(main ?? "?") has input streams")
                }
            }

            var dict: [String: Any] = [
                kAudioAggregateDeviceNameKey: "SyncCast Capture",
                kAudioAggregateDeviceUIDKey: aggregateUIDPrefix + UUID().uuidString,
                kAudioAggregateDeviceIsPrivateKey: 1,
                kAudioAggregateDeviceIsStackedKey: 0,
                kAudioAggregateDeviceTapAutoStartKey: 0,
                kAudioAggregateDeviceTapListKey: [[
                    kAudioSubTapUIDKey: tapUID,
                    kAudioSubTapDriftCompensationKey: clockMode == .outputDevice ? 1 : 0,
                ] as [String: Any]],
            ]
            if let main {
                dict[kAudioAggregateDeviceMainSubDeviceKey] = main
                dict[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: main]]
            }
            try check(AudioHardwareCreateAggregateDevice(dict as CFDictionary, &agg), "AudioHardwareCreateAggregateDevice")

            // The tap's stream is listed after any sub-device input streams.
            let inputStreams = CA.array(agg, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput, of: AudioObjectID.self)
            let firstBuffer = max(0, inputStreams.count - 1)
            var rate = format.mSampleRate
            if let last = inputStreams.last,
               let fmt = try? CA.get(last, kAudioStreamPropertyVirtualFormat, initial: AudioStreamBasicDescription()),
               fmt.mSampleRate > 0 {
                rate = fmt.mSampleRate
                guard fmt.mFormatID == kAudioFormatLinearPCM, fmt.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                      fmt.mBitsPerChannel == 32 else {
                    throw CaptureError.unsupportedFormat("tap stream \(fmt)")
                }
            }
            guard rate >= 8000 else { throw CaptureError.unsupportedFormat("tap sample rate \(rate)") }

            let processor = StreamProcessor(session: session, inputRate: rate, firstBuffer: firstBuffer, gate: gate)
            var proc: AudioDeviceIOProcID?
            try check(AudioDeviceCreateIOProcID(agg, captureIOProc, Unmanaged.passUnretained(processor).toOpaque(), &proc),
                      "AudioDeviceCreateIOProcID")
            self.tapFormat = format
            self.mainDeviceUID = main
            self.processor = processor
            self.tapID = tap
            self.aggregateID = agg
            self.procID = proc
        } catch {
            if agg != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(agg) }
            AudioHardwareDestroyProcessTap(tap)
            throw error
        }
    }

    func start() throws {
        guard let procID, !running else { return }
        try check(AudioDeviceStart(aggregateID, procID), "AudioDeviceStart(aggregate)")
        running = true
    }

    /// Changes the tapped process list in place (no new tap / aggregate, IO keeps running).
    func update(processes: [AudioObjectID]) throws {
        let desc = tapDescription
        desc.processes = processes
        var addr = CA.address(kAudioTapPropertyDescription)
        var ref: CATapDescription = desc
        let status = withUnsafeMutablePointer(to: &ref) {
            AudioObjectSetPropertyData(tapID, &addr, 0, nil, UInt32(MemoryLayout<CATapDescription>.size), $0)
        }
        try check(status, "set tap description")
        tapDescription = desc
    }

    /// Tests only (see `CaptureSource.simulateDeviceLoss`).
    func destroyAggregateBehindOurBack() {
        AudioHardwareDestroyAggregateDevice(aggregateID)
    }

    func stop() {
        if let procID {
            if running { AudioDeviceStop(aggregateID, procID) }
            AudioDeviceDestroyIOProcID(aggregateID, procID)
            self.procID = nil
        }
        running = false
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    deinit { stop() }
}

/// IOProc directly on an input device (no aggregate needed).
final class InputDeviceGraph: CaptureGraph {
    let session: Int
    let processor: StreamProcessor
    let device: AudioObjectID
    let uid: String
    private var procID: AudioDeviceIOProcID?
    private var running = false

    var ioDevice: AudioObjectID { device }
    var summary: String {
        String(format: "input device %u '%@', %.0f Hz, %d ch → 44100 Hz (L/M %d/%d)", device, uid,
               processor.inputRate, CA.channelCount(device, kAudioObjectPropertyScopeInput),
               processor.resampler.up, processor.resampler.down)
    }

    init(session: Int, uid: String, gate: DeliveryGate) throws {
        guard let device = CA.device(forUID: uid), CA.channelCount(device, kAudioObjectPropertyScopeInput) > 0 else {
            throw CaptureError.deviceNotFound(uid)
        }
        self.session = session
        self.device = device
        self.uid = uid
        guard let fmt = CA.inputStreamFormat(device), fmt.mFormatID == kAudioFormatLinearPCM,
              fmt.mFormatFlags & kAudioFormatFlagIsFloat != 0, fmt.mBitsPerChannel == 32 else {
            throw CaptureError.unsupportedFormat("input device \(uid) is not Float32 PCM")
        }
        let rate = CA.nominalSampleRate(device) ?? fmt.mSampleRate
        guard rate >= 8000 else { throw CaptureError.unsupportedFormat("input rate \(rate)") }
        processor = StreamProcessor(session: session, inputRate: rate, firstBuffer: 0, gate: gate)
        var proc: AudioDeviceIOProcID?
        try check(AudioDeviceCreateIOProcID(device, captureIOProc, Unmanaged.passUnretained(processor).toOpaque(), &proc),
                  "AudioDeviceCreateIOProcID(input)")
        procID = proc
    }

    func start() throws {
        guard let procID, !running else { return }
        try check(AudioDeviceStart(device, procID), "AudioDeviceStart(input)")
        running = true
    }

    /// Tests only (see `CaptureSource.simulateDeviceLoss`).
    func stopBehindOurBack() {
        if let procID, running { AudioDeviceStop(device, procID) }
    }

    func stop() {
        if let procID {
            if running { AudioDeviceStop(device, procID) }
            AudioDeviceDestroyIOProcID(device, procID)
            self.procID = nil
        }
        running = false
    }

    deinit { stop() }
}
