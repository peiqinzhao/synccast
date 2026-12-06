import ControlKit
import Foundation
import SyncCastCore

/// `control-probe serve [port] [statedir]`: a server with a realistic fake sender for trying the
/// web remote and Satellite by hand. Credentials persist in `<statedir>/serve-credentials.json`.
/// Ctrl-C to quit.
@MainActor
enum Serve {
    static var keep: [AnyObject] = []

    static func run(port: UInt16, stateDir: String) async {
        let delegate = DemoDelegate()
        // File-backed storage (an example of a custom hook): paired phones survive restarts.
        let file = URL(fileURLWithPath: stateDir).appendingPathComponent("serve-credentials.json")
        try? FileManager.default.createDirectory(atPath: stateDir, withIntermediateDirectories: true)
        let storage = ControlCredentialStorage(load: { try? Data(contentsOf: file) },
                                               save: { try? $0.write(to: file, options: .atomic) })
        let server = ControlServer(configuration: ControlServerConfiguration(
            name: "SyncCast Demo (\(Host.current().localizedName ?? "Mac"))", port: port == 0 ? 47_474 : port, storage: storage,
            publishesLevels: true))
        server.delegate = delegate
        delegate.server = server
        do { try server.start() } catch {
            print("could not start: \(error.localizedDescription)")
            exit(1)
        }
        delegate.startAnimations()
        keep = [server, delegate]

        func printInfo() {
            print("""

            SyncCast remote-control demo server
              name:          \(server.advertisedName)
              port:          \(server.port ?? 0)   (Bonjour: \(ControlProtocol.serviceType))
              pairing code:  \(server.pairingCode.prefix(3)) \(server.pairingCode.suffix(3))
              QR / one-tap:  \(server.webRemoteURL?.absoluteString ?? "-")
              by address:    \(server.webRemoteAddressURLs.map(\.absoluteString).joined(separator: "\n                 "))
              bookmark:      \(server.webRemoteBaseURL?.absoluteString ?? "-")
              paired:        \(server.pairedRemotes.count)    connected: \(server.connectedRemoteCount)
            """)
        }
        server.onPairingChange = { printInfo() }
        server.onRemotesChange = {
            print("  remotes: \(server.connectedRemotes.map { "\($0.name) (\($0.address))" }.joined(separator: ", "))")
        }
        printInfo()
        let sig = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        signal(SIGINT, SIG_IGN)
        sig.setEventHandler {
            server.stop()
            print("\nstopped")
            Log.flush()
            exit(0)
        }
        sig.resume()
        keep.append(sig)
    }
}
