import AirPlayKit
import SyncCastCore

// `--verify-live` drives the app's AirPlay 2 path (code prompt, pairing, playback, forget,
// latency) against AirPlayKit's in-process loopback receiver — an AirPlay 2 accessory on
// 127.0.0.1 written by the sender's author, whose displayed code the test can read. Nothing real
// is ever contacted.

/// Thin view of `AirPlay2LoopbackReceiver` (one-time code pairing, like a Mac receiver: sf=0x200).
/// Its accessors take the receiver's lock themselves.
final class LoopbackAirPlay2Receiver {
    private let receiver: AirPlay2LoopbackReceiver

    static func make() throws -> LoopbackAirPlay2Receiver? { try LoopbackAirPlay2Receiver() }

    private init() throws {
        receiver = try AirPlay2LoopbackReceiver()
    }

    var device: AirPlayDevice { receiver.device }
    /// Every code the receiver displayed, oldest first.
    var codesShown: [String] { receiver.displayedCodes }
    var pairSetupFailures: Int { receiver.pairSetupFailures }
    var audioPackets: Int { receiver.audioPacketCount }
    var decryptFailures: Int { receiver.decryptFailures }
    var decodeFailures: Int { receiver.decodeFailures }
    var volumes: [Double] { receiver.volumes }
    var teardowns: [String] { receiver.teardowns }

    func resetMedia() { receiver.resetMedia() }
    func stop() { receiver.stop() }
}
