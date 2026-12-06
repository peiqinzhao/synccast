import CoreAudio
import Foundation
import LocalOutputKit

/// A private aggregate device wrapping one real output-only device, used to simulate a local
/// speaker being unplugged and plugged back in (destroy / re-create with the same UID). Private:
/// visible only inside this process; never changes any system setting.
@MainActor
final class TestAggregate {
    let uid: String
    let name: String
    let sub: OutputDevice
    private(set) var deviceID: AudioObjectID = 0

    init(wrapping sub: OutputDevice, uid: String = "app.synccast.verify.unplug", name: String = "SyncCast Verify Device") {
        self.sub = sub
        self.uid = uid
        self.name = name
    }

    var exists: Bool { deviceID != 0 }

    @discardableResult
    func create() -> Bool {
        guard deviceID == 0 else { return true }
        let desc: [String: Any] = [
            kAudioAggregateDeviceUIDKey: uid,
            kAudioAggregateDeviceNameKey: name,
            kAudioAggregateDeviceIsPrivateKey: 1,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: sub.uid]],
            kAudioAggregateDeviceMainSubDeviceKey: sub.uid,
        ]
        var id = AudioObjectID(0)
        guard AudioHardwareCreateAggregateDevice(desc as CFDictionary, &id) == noErr, id != 0 else { return false }
        deviceID = id
        return true
    }

    func destroy() {
        guard deviceID != 0 else { return }
        AudioHardwareDestroyAggregateDevice(deviceID)
        deviceID = 0
    }

    /// The aggregate as an `OutputDevice` while it exists (for `LiveBackend.Hooks.extraLocalDevices`).
    /// It reports the wrapped device's transport: it stands in for that physical device.
    var outputDevices: [OutputDevice] {
        guard deviceID != 0, let id = Self.translate(uid) else { return [] }
        return [OutputDevice(uid: uid, deviceID: id, name: name, transport: sub.transport, isDefaultOutput: false,
                             nominalSampleRate: sub.nominalSampleRate, outputChannels: sub.outputChannels)]
    }

    static func translate(_ uid: String) -> AudioObjectID? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var cfUID = uid as CFString
        var id = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &cfUID) { uidPtr in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                       UInt32(MemoryLayout<CFString>.size), uidPtr, &size, &id)
        }
        return status == noErr && id != 0 ? id : nil
    }
}
