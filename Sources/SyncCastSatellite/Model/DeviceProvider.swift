import Foundation
import LocalOutputKit

/// Source of output devices for `OutputController`: the real Core Audio catalog in the app, a
/// filtered/simulating wrapper in the self-test, a fixed list in snapshots.
@MainActor
protocol DeviceProvider: AnyObject {
    /// Called on the main queue when the list or the default output changes.
    var onChange: (() -> Void)? { get set }
    func start()
    func stop()
    /// Every device that can play (virtual ones included; the controller filters).
    func devices() -> [OutputDevice]
}

@MainActor
final class CoreAudioDeviceProvider: DeviceProvider {
    var onChange: (() -> Void)?
    private let catalog = OutputDeviceCatalog()

    func start() {
        catalog.onChange = { [weak self] in
            MainActor.assumeIsolated { self?.onChange?() }
        }
        catalog.startMonitoring()
    }

    func stop() {
        catalog.stopMonitoring()
        catalog.onChange = nil
    }

    func devices() -> [OutputDevice] { catalog.devices() }
}

/// Fixed list (snapshots, logic tests).
@MainActor
final class StaticDeviceProvider: DeviceProvider {
    var onChange: (() -> Void)?
    var list: [OutputDevice] { didSet { onChange?() } }

    init(_ list: [OutputDevice]) { self.list = list }
    func start() {}
    func stop() {}
    func devices() -> [OutputDevice] { list }
}

extension OutputDevice {
    /// Copy with a different default flag (test providers that pretend another default).
    func withDefault(_ isDefault: Bool) -> OutputDevice {
        OutputDevice(uid: uid, deviceID: deviceID, name: name, transport: transport, isDefaultOutput: isDefault,
                     nominalSampleRate: nominalSampleRate, outputChannels: outputChannels)
    }

    var isVirtual: Bool { transport == .virtual }

    var symbolName: String { OutputDeviceSymbol.name(transport: transport.rawValue, deviceName: name) }
}
