import CoreAudio
import Darwin
import Foundation
import SyncCastCore

/// `SyncCast --verify-helper --port P --device UID [--dbfs D] [--freq F] [--seconds S]`
///
/// Stand-in for a remote-desktop app in the feedback-guard simulation (`--verify-live`): holds a
/// TCP connection to 127.0.0.1:P — its "remote host" — and plays a quiet sine on an output device.
/// When the other end closes the connection it closes its socket too (the connection is gone
/// from the socket table), and keeps playing. Exits after S seconds.
enum VerifyHelper {
    private final class ToneState: @unchecked Sendable {
        var phase = 0.0
        var increment = 0.0
        var amplitude: Float = 0
    }

    static func run(_ arguments: [String]) -> Int32 {
        func value(_ flag: String) -> String? {
            guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
            return arguments[i + 1]
        }
        guard let port = value("--port").flatMap(UInt16.init), let uid = value("--device") else { return 2 }
        let dbfs = value("--dbfs").flatMap(Double.init) ?? -70
        let freq = value("--freq").flatMap(Double.init) ?? 1000
        let seconds = value("--seconds").flatMap(Double.init) ?? 10

        // Connection to the "remote host".
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        } == 0
        guard connected else { return 3 }
        Thread.detachNewThread {
            var byte: UInt8 = 0
            while read(fd, &byte, 1) > 0 {}
            close(fd)
        }

        // Tone.
        guard let device = deviceID(uid) else { return 4 }
        let state = ToneState()
        state.increment = 2 * Double.pi * freq / max(8000, nominalRate(device))
        state.amplitude = Float(pow(10, dbfs / 20))
        var proc: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&proc, device, nil) { _, _, _, output, _ in
            let list = UnsafeMutableAudioBufferListPointer(output)
            guard list.count > 0, list[0].mNumberChannels > 0, let data = list[0].mData else { return }
            let ch = Int(list[0].mNumberChannels)
            let frames = Int(list[0].mDataByteSize) / (4 * ch)
            let p = data.assumingMemoryBound(to: Float.self)
            for i in 0..<frames {
                let v = Float(sin(state.phase)) * state.amplitude
                state.phase += state.increment
                if state.phase > 2 * Double.pi { state.phase -= 2 * Double.pi }
                for c in 0..<ch { p[i * ch + c] = v }
            }
        }
        guard status == noErr, let proc, AudioDeviceStart(device, proc) == noErr else { return 5 }
        Thread.sleep(forTimeInterval: seconds)
        AudioDeviceStop(device, proc)
        AudioDeviceDestroyIOProcID(device, proc)
        return 0
    }

    private static func deviceID(_ uid: String) -> AudioObjectID? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return nil }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / 4)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return nil }
        for id in ids {
            var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID, mScope: kAudioObjectPropertyScopeGlobal,
                                               mElement: kAudioObjectPropertyElementMain)
            var s: Unmanaged<CFString>?
            var sz = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            let st = withUnsafeMutablePointer(to: &s) { AudioObjectGetPropertyData(id, &a, 0, nil, &sz, $0) }
            if st == noErr, let s, (s.takeRetainedValue() as String) == uid { return id }
        }
        return nil
    }

    private static func nominalRate(_ device: AudioObjectID) -> Double {
        var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal,
                                           mElement: kAudioObjectPropertyElementMain)
        var v = 0.0
        var size = UInt32(8)
        AudioObjectGetPropertyData(device, &a, 0, nil, &size, &v)
        return v
    }
}
