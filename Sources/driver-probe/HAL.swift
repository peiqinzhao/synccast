import CoreAudio
import Foundation

struct HALError: Error, CustomStringConvertible {
    let status: OSStatus
    let what: String
    var description: String { "\(what): \(fourCC(status))" }
}

func fourCC(_ v: OSStatus) -> String {
    let u = UInt32(bitPattern: v)
    let bytes = [UInt8(u >> 24 & 0xFF), UInt8(u >> 16 & 0xFF), UInt8(u >> 8 & 0xFF), UInt8(u & 0xFF)]
    if bytes.allSatisfy({ $0 >= 32 && $0 < 127 }) { return "'" + String(decoding: bytes, as: UTF8.self) + "' (\(v))" }
    return "\(v)"
}

/// Thin, typed wrappers over the HAL client API (read/write properties on audio objects).
enum HAL {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func address(_ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: element)
    }

    static func has(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                    _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> Bool {
        var a = address(sel, scope, element)
        return AudioObjectHasProperty(obj, &a)
    }

    static func get<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                       _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain, as initial: T) throws -> T {
        var a = address(sel, scope, element)
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let err = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(obj, &a, 0, nil, &size, $0) }
        guard err == noErr else { throw HALError(status: err, what: "get \(fourCC(OSStatus(bitPattern: sel)))") }
        return value
    }

    static func u32(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                    _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> UInt32? {
        try? get(obj, sel, scope, element, as: UInt32(0))
    }

    static func f64(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> Double? {
        try? get(obj, sel, scope, as: Float64(0))
    }

    static func f32(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                    _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> Float? {
        try? get(obj, sel, scope, element, as: Float32(0))
    }

    static func array<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                         of: T.Type, zero: T) -> [T] {
        var a = address(sel, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(obj, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var out = [T](repeating: zero, count: Int(size) / MemoryLayout<T>.stride)
        let err = out.withUnsafeMutableBytes { AudioObjectGetPropertyData(obj, &a, 0, nil, &size, $0.baseAddress!) }
        guard err == noErr else { return [] }
        return Array(out.prefix(Int(size) / MemoryLayout<T>.stride))
    }

    static func string(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> String? {
        var a = address(sel, scope)
        var ref: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &ref) == noErr, let ref else { return nil }
        return ref.takeRetainedValue() as String
    }

    static func propertyList(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) throws -> CFPropertyList? {
        var a = address(sel)
        var ref: Unmanaged<CFPropertyList>?
        var size = UInt32(MemoryLayout<Unmanaged<CFPropertyList>?>.size)
        let err = AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &ref)
        guard err == noErr else { throw HALError(status: err, what: "get \(fourCC(OSStatus(bitPattern: sel)))") }
        return ref?.takeRetainedValue()
    }

    static func set<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ value: T,
                       _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) throws {
        var a = address(sel, scope)
        var v = value
        let err = withUnsafePointer(to: &v) { AudioObjectSetPropertyData(obj, &a, 0, nil, UInt32(MemoryLayout<T>.size), $0) }
        guard err == noErr else { throw HALError(status: err, what: "set \(fourCC(OSStatus(bitPattern: sel)))") }
    }

    static func setPropertyList(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ value: CFPropertyList) throws {
        var a = address(sel)
        var v: CFPropertyList = value
        let err = withUnsafePointer(to: &v) {
            AudioObjectSetPropertyData(obj, &a, 0, nil, UInt32(MemoryLayout<CFPropertyList>.size), $0)
        }
        guard err == noErr else { throw HALError(status: err, what: "set \(fourCC(OSStatus(bitPattern: sel)))") }
    }

    static var devices: [AudioObjectID] {
        array(system, kAudioHardwarePropertyDevices, of: AudioObjectID.self, zero: 0)
    }

    /// The device with this UID, or nil when the HAL does not know it.
    static func device(uid: String) -> AudioObjectID? {
        var a = address(kAudioHardwarePropertyTranslateUIDToDevice)
        var qualifier = uid as CFString
        var dev = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let err = withUnsafePointer(to: &qualifier) {
            AudioObjectGetPropertyData(system, &a, UInt32(MemoryLayout<CFString>.size), $0, &size, &dev)
        }
        if err == noErr, dev != kAudioObjectUnknown { return dev }
        return devices.first { string($0, kAudioDevicePropertyDeviceUID) == uid }
    }

    static var defaultOutput: AudioObjectID { u32(system, kAudioHardwarePropertyDefaultOutputDevice) ?? 0 }
    static var defaultSystemOutput: AudioObjectID { u32(system, kAudioHardwarePropertyDefaultSystemOutputDevice) ?? 0 }
}
