import CoreAudio
import Foundation

/// Thin, non-real-time helpers around `AudioObjectGetPropertyData`.
enum CAProp {
    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    static func has(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                    _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> Bool {
        var addr = address(selector, scope)
        return AudioObjectHasProperty(object, &addr)
    }

    static func scalar<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                          _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                          element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
                          as: T.Type) -> T? {
        var addr = address(selector, scope, element)
        guard AudioObjectHasProperty(object, &addr) else { return nil }
        let size = MemoryLayout<T>.size
        let raw = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: MemoryLayout<T>.alignment)
        defer { raw.deallocate() }
        var ioSize = UInt32(size)
        let status = AudioObjectGetPropertyData(object, &addr, 0, nil, &ioSize, raw)
        guard status == noErr, ioSize == UInt32(size) else { return nil }
        return raw.load(as: T.self)
    }

    static func u32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                    _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
        scalar(object, selector, scope, as: UInt32.self)
    }

    static func f64(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                    _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> Double? {
        scalar(object, selector, scope, as: Float64.self)
    }

    static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                       _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> String? {
        var addr = address(selector, scope)
        guard AudioObjectHasProperty(object, &addr) else { return nil }
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &addr, 0, nil, &size, $0)
        }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    static func dictionary(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> [String: Any]? {
        var addr = address(selector)
        guard AudioObjectHasProperty(object, &addr) else { return nil }
        var value: Unmanaged<CFDictionary>?
        var size = UInt32(MemoryLayout<Unmanaged<CFDictionary>?>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &addr, 0, nil, &size, $0)
        }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as? [String: Any]
    }

    static func array<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                         _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, of: T.Type) -> [T] {
        var addr = address(selector, scope)
        guard AudioObjectHasProperty(object, &addr) else { return [] }
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<T>.stride
        guard count > 0 else { return [] }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<T>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, raw) == noErr else { return [] }
        let typed = raw.bindMemory(to: T.self, capacity: count)
        return Array(UnsafeBufferPointer(start: typed, count: Int(size) / MemoryLayout<T>.stride))
    }

    /// Total channel count of the device's streams in `scope` (from the stream configuration).
    static func channelCount(_ device: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var addr = address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return abl.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func deviceIDs() -> [AudioDeviceID] {
        array(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices, of: AudioDeviceID.self)
    }

    static func defaultOutputDevice() -> AudioDeviceID? {
        guard let id = u32(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice),
              id != kAudioObjectUnknown else { return nil }
        return id
    }

    static func deviceID(forUID uid: String) -> AudioDeviceID? {
        for id in deviceIDs() where string(id, kAudioDevicePropertyDeviceUID) == uid { return id }
        return nil
    }

    static func fourCC(_ v: UInt32) -> String {
        let bytes = [UInt8((v >> 24) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)]
        if bytes.allSatisfy({ $0 >= 32 && $0 < 127 }) { return String(bytes: bytes, encoding: .ascii) ?? "\(v)" }
        return "\(v)"
    }
}

/// `AudioObjectAddPropertyListenerBlock` / `AudioObjectRemovePropertyListenerBlock` called with
/// the block passed through unchanged. Calling the SDK functions directly from Swift wraps the
/// closure in a new block on every call, so the remove never matches: it returns noErr and the
/// listener keeps firing (verified on macOS 15 — removed device-list and IsAlive listeners still
/// ran). Going through a C-typed pointer whose parameter is `@convention(block)` keeps one block.
typealias CAListenerBlock = @convention(block) (UInt32, UnsafePointer<AudioObjectPropertyAddress>) -> Void

enum CAListener {
    private typealias Fn = @convention(c) (AudioObjectID, UnsafePointer<AudioObjectPropertyAddress>, DispatchQueue?, CAListenerBlock) -> OSStatus
    private static let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
    private static let addFn = unsafeBitCast(dlsym(rtldDefault, "AudioObjectAddPropertyListenerBlock"), to: Fn.self)
    private static let removeFn = unsafeBitCast(dlsym(rtldDefault, "AudioObjectRemovePropertyListenerBlock"), to: Fn.self)

    @discardableResult
    static func add(_ object: AudioObjectID, _ address: inout AudioObjectPropertyAddress, _ queue: DispatchQueue?,
                    _ block: CAListenerBlock) -> OSStatus {
        addFn(object, &address, queue, block)
    }

    @discardableResult
    static func remove(_ object: AudioObjectID, _ address: inout AudioObjectPropertyAddress, _ queue: DispatchQueue?,
                       _ block: CAListenerBlock) -> OSStatus {
        removeFn(object, &address, queue, block)
    }
}
