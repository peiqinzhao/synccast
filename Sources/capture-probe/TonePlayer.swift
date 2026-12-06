import CoreAudio
import Foundation
import SyncCastCore

/// Plays a quiet test signal on an output device through a raw IOProc and records exactly when
/// (host time, from the IOProc's output time stamp) each click frame is handed to the device.
/// Tone phase follows the device's own frame counter, so its frequency is exact in device frames.
final class TonePlayer {
    struct Config {
        var deviceUID: String? = nil          // nil = default output device
        var frequency = 1000.0
        var amplitude: Float = 0.00316        // −50 dBFS
        var clickHostTimes: [Double] = []     // absolute host times of single-sample clicks
        var clickAmplitude: Float = 0.01      // −40 dBFS
        var startHost = 0.0                   // tone starts (with fade) at this host time
        var endHost = Double.infinity
    }

    private struct RT {
        var frame: Int64 = 0
        var rate = 48_000.0
        var phaseInc = 0.0
        var phase = 0.0
        var amplitude: Float = 0
        var clickAmplitude: Float = 0
        var startHost = 0.0
        var endHost = 0.0
        var clickCount = 0
        var firstSampleTime = -1.0, firstHost = 0.0
        var lastSampleTime = 0.0, lastHost = 0.0
        var cycles: Int64 = 0
    }

    let device: AudioObjectID
    let deviceName: String
    let config: Config
    private let rt: UnsafeMutablePointer<RT>
    private let clickTimes: UnsafeMutablePointer<Double>
    private let clickPlayed: UnsafeMutablePointer<Double>
    private var procID: AudioDeviceIOProcID?

    init(_ config: Config) throws {
        self.config = config
        if let uid = config.deviceUID {
            guard let d = CA2.device(uid: uid) else { throw ProbeError("no device \(uid)") }
            device = d
        } else {
            device = CA2.defaultOutput()
        }
        deviceName = CA2.name(device)
        rt = .allocate(capacity: 1)
        rt.initialize(to: RT())
        let n = max(1, config.clickHostTimes.count)
        clickTimes = .allocate(capacity: n)
        clickPlayed = .allocate(capacity: n)
        for (i, t) in config.clickHostTimes.enumerated() { clickTimes[i] = t; clickPlayed[i] = 0 }
        rt.pointee.rate = CA2.nominalRate(device)
        rt.pointee.phaseInc = 2 * Double.pi * config.frequency / rt.pointee.rate
        rt.pointee.amplitude = config.amplitude
        rt.pointee.clickAmplitude = config.clickAmplitude
        rt.pointee.startHost = config.startHost
        rt.pointee.endHost = config.endHost
        rt.pointee.clickCount = config.clickHostTimes.count
    }

    deinit {
        stop()
        rt.deallocate(); clickTimes.deallocate(); clickPlayed.deallocate()
    }

    var sampleRate: Double { rt.pointee.rate }

    func start() throws {
        let rtp = rt, times = clickTimes, played = clickPlayed
        var proc: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&proc, device, nil) { _, _, _, outputData, outputTime in
            Self.render(rtp, times, played, outputData, outputTime)
        }
        guard status == noErr, let proc else { throw ProbeError("IOProc on \(deviceName): \(status)") }
        procID = proc
        let s = AudioDeviceStart(device, proc)
        guard s == noErr else { throw ProbeError("AudioDeviceStart \(deviceName): \(s)") }
    }

    func stop() {
        guard let procID else { return }
        AudioDeviceStop(device, procID)
        AudioDeviceDestroyIOProcID(device, procID)
        self.procID = nil
    }

    /// Host times at which each click frame was handed to the device (0 = not played).
    var playedClicks: [Double] { (0..<config.clickHostTimes.count).map { clickPlayed[$0] } }

    /// Device frames per host second measured over the run.
    var measuredDeviceRate: Double? {
        let r = rt.pointee
        guard r.firstSampleTime >= 0, r.lastHost > r.firstHost + 0.5 else { return nil }
        return (r.lastSampleTime - r.firstSampleTime) / (r.lastHost - r.firstHost)
    }

    var outputLatencyFrames: UInt32 {
        CA2.u32(device, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput)
            + CA2.u32(device, kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeOutput)
    }

    private static func render(_ rt: UnsafeMutablePointer<RT>, _ times: UnsafeMutablePointer<Double>,
                               _ played: UnsafeMutablePointer<Double>,
                               _ out: UnsafeMutablePointer<AudioBufferList>, _ ts: UnsafePointer<AudioTimeStamp>) {
        let list = UnsafeMutableAudioBufferListPointer(out)
        guard list.count > 0, list[0].mNumberChannels > 0 else { return }
        let ch0 = Int(list[0].mNumberChannels)
        let frames = Int(list[0].mDataByteSize) / (4 * ch0)
        let host0 = HostClock.seconds(ts.pointee.mHostTime)
        let scalar = ts.pointee.mFlags.contains(.rateScalarValid) && ts.pointee.mRateScalar > 0 ? ts.pointee.mRateScalar : 1
        let spf = 1.0 / (rt.pointee.rate * scalar)
        if rt.pointee.firstSampleTime < 0 { rt.pointee.firstSampleTime = ts.pointee.mSampleTime; rt.pointee.firstHost = host0 }
        rt.pointee.lastSampleTime = ts.pointee.mSampleTime
        rt.pointee.lastHost = host0
        rt.pointee.cycles += 1

        let fadeSeconds = 0.010
        for i in 0..<frames {
            let t = host0 + Double(i) * spf
            var gain: Double = 0
            if t >= rt.pointee.startHost && t < rt.pointee.endHost {
                gain = min(1, (t - rt.pointee.startHost) / fadeSeconds, (rt.pointee.endHost - t) / fadeSeconds)
            }
            var v = Float(sin(rt.pointee.phase) * gain) * rt.pointee.amplitude
            rt.pointee.phase += rt.pointee.phaseInc
            if rt.pointee.phase > 2 * Double.pi { rt.pointee.phase -= 2 * Double.pi }
            for c in 0..<rt.pointee.clickCount where played[c] == 0 {
                let ct = times[c]
                if ct >= t - spf / 2 && ct < t + spf / 2 {
                    v += rt.pointee.clickAmplitude
                    played[c] = t
                }
            }
            for b in 0..<list.count {
                guard let data = list[b].mData else { continue }
                let ch = Int(list[b].mNumberChannels)
                let p = data.assumingMemoryBound(to: Float.self)
                for c in 0..<ch { p[i * ch + c] = v }
            }
        }
        rt.pointee.frame += Int64(frames)
    }
}

struct ProbeError: Error, CustomStringConvertible {
    let description: String
    init(_ s: String) { description = s }
}

/// Minimal Core Audio helpers for the probe (CaptureKit keeps its own internal).
enum CA2 {
    static func addr(_ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: s, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
    static func u32(_ obj: AudioObjectID, _ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32 {
        var a = addr(s, scope); var v: UInt32 = 0; var size = UInt32(4)
        return AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &v) == noErr ? v : 0
    }
    static func defaultOutput() -> AudioObjectID {
        var a = addr(kAudioHardwarePropertyDefaultOutputDevice); var v = AudioObjectID(0); var size = UInt32(4)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &v)
        return v
    }
    static func string(_ obj: AudioObjectID, _ s: AudioObjectPropertySelector) -> String? {
        var a = addr(s); var v: Unmanaged<CFString>?; var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let st = withUnsafeMutablePointer(to: &v) { AudioObjectGetPropertyData(obj, &a, 0, nil, &size, $0) }
        guard st == noErr, let v else { return nil }
        return v.takeRetainedValue() as String
    }
    static func name(_ obj: AudioObjectID) -> String { string(obj, kAudioObjectPropertyName) ?? "#\(obj)" }
    static func uid(_ obj: AudioObjectID) -> String { string(obj, kAudioDevicePropertyDeviceUID) ?? "" }
    static func nominalRate(_ obj: AudioObjectID) -> Double {
        var a = addr(kAudioDevicePropertyNominalSampleRate); var v = 0.0; var size = UInt32(8)
        AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &v)
        return v
    }
    static func devices() -> [AudioObjectID] {
        var a = addr(kAudioHardwarePropertyDevices); var size: UInt32 = 0
        AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size)
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / 4)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &ids)
        return ids
    }
    static func device(uid: String) -> AudioObjectID? { devices().first { self.uid($0) == uid } }
    static func outputChannels(_ obj: AudioObjectID) -> Int {
        var a = addr(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput); var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(obj, &a, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16); defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(obj, &a, 0, nil, &size, raw) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self)).reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}
