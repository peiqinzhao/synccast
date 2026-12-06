import CoreAudio
import Foundation

/// Thin typed wrappers over the AudioObject property API. Control-thread only (they allocate).
enum CA {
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

    static func get<T: BitwiseCopyable>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                       _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                       initial: T) throws -> T {
        var addr = address(selector, scope)
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value)
        guard status == noErr else { throw CaptureError.coreAudio("get '\(fourCC(selector))'", status) }
        return value
    }

    static func get<T: BitwiseCopyable, Q: BitwiseCopyable>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                          qualifier: Q, initial: T) throws -> T {
        var addr = address(selector)
        var value = initial
        var q = qualifier
        var size = UInt32(MemoryLayout<T>.size)
        let status = AudioObjectGetPropertyData(object, &addr, UInt32(MemoryLayout<Q>.size), &q, &size, &value)
        guard status == noErr else { throw CaptureError.coreAudio("get '\(fourCC(selector))'", status) }
        return value
    }

    static func uint32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                       _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
        try? get(object, selector, scope, initial: UInt32(0))
    }

    static func float64(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> Float64? {
        try? get(object, selector, scope, initial: Float64(0))
    }

    static func array<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                         _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                         of _: T.Type) -> [T] {
        var addr = address(selector, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<T>.stride
        guard count > 0 else { return [] }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<T>.alignment)
        defer { buffer.deallocate() }
        guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, buffer) == noErr else { return [] }
        let typed = buffer.bindMemory(to: T.self, capacity: count)
        return Array(UnsafeBufferPointer(start: typed, count: Int(size) / MemoryLayout<T>.stride))
    }

    static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                       _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> String? {
        var addr = address(selector, scope)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &addr, 0, nil, &size, $0)
        }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    static func fourCC(_ v: UInt32) -> String {
        let bytes = [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
        if bytes.allSatisfy({ $0 >= 32 && $0 < 127 }) { return String(decoding: bytes, as: UTF8.self) }
        return String(v)
    }

    // MARK: Devices

    static var defaultOutputDevice: AudioObjectID {
        (try? get(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice,
                  initial: AudioObjectID(kAudioObjectUnknown))) ?? AudioObjectID(kAudioObjectUnknown)
    }

    static var defaultInputDevice: AudioObjectID {
        (try? get(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice,
                  initial: AudioObjectID(kAudioObjectUnknown))) ?? AudioObjectID(kAudioObjectUnknown)
    }

    static var allDevices: [AudioObjectID] {
        array(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices, of: AudioObjectID.self)
    }

    static func deviceUID(_ device: AudioObjectID) -> String? { string(device, kAudioDevicePropertyDeviceUID) }
    static func name(_ object: AudioObjectID) -> String? { string(object, kAudioObjectPropertyName) }

    static func device(forUID uid: String) -> AudioObjectID? {
        allDevices.first { deviceUID($0) == uid }
    }

    static func channelCount(_ device: AudioObjectID, _ scope: AudioObjectPropertyScope) -> Int {
        var addr = address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func nominalSampleRate(_ device: AudioObjectID) -> Double? {
        float64(device, kAudioDevicePropertyNominalSampleRate)
    }

    static func isAlive(_ device: AudioObjectID) -> Bool {
        (uint32(device, kAudioDevicePropertyDeviceIsAlive) ?? 0) != 0
    }

    static func transportType(_ device: AudioObjectID) -> UInt32 {
        uint32(device, kAudioDevicePropertyTransportType) ?? 0
    }

    /// Format of the first input stream (virtual format, as delivered to IOProcs).
    static func inputStreamFormat(_ device: AudioObjectID) -> AudioStreamBasicDescription? {
        let streams = array(device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput, of: AudioObjectID.self)
        guard let first = streams.first else { return nil }
        return try? get(first, kAudioStreamPropertyVirtualFormat, initial: AudioStreamBasicDescription())
    }

    /// Sum of device + stream + safety-offset latency for one direction, in frames.
    static func latencyFrames(_ device: AudioObjectID, _ scope: AudioObjectPropertyScope) -> UInt32 {
        let dev = uint32(device, kAudioDevicePropertyLatency, scope) ?? 0
        let safety = uint32(device, kAudioDevicePropertySafetyOffset, scope) ?? 0
        let streams = array(device, kAudioDevicePropertyStreams, scope, of: AudioObjectID.self)
        let stream = streams.first.flatMap { uint32($0, kAudioStreamPropertyLatency) } ?? 0
        return dev + safety + stream
    }
}

extension AudioObjectID {
    /// nil for kAudioObjectUnknown.
    var nonZero: AudioObjectID? { self == kAudioObjectUnknown ? nil : self }
}

/// A Core Audio property listener registered with a block on a given queue; removed on `cancel()`.
final class PropertyListener {
    private let object: AudioObjectID
    private var addr: AudioObjectPropertyAddress
    private let queue: DispatchQueue
    private var block: CAListenerBlock?

    init?(object: AudioObjectID, selector: AudioObjectPropertySelector,
          scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
          queue: DispatchQueue, handler: @escaping () -> Void) {
        self.object = object
        self.addr = CA.address(selector, scope)
        self.queue = queue
        let block: CAListenerBlock = { _, _ in handler() }
        guard CAListener.add(object, &addr, queue, block) == noErr else { return nil }
        self.block = block
    }

    func cancel() {
        guard let block else { return }
        CAListener.remove(object, &addr, queue, block)
        self.block = nil
    }

    deinit { cancel() }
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
