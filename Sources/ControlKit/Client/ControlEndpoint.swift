import Foundation
import Network

/// A SyncCast sender a remote can connect to: discovered over Bonjour, or entered by address.
public struct ControlEndpoint: Identifiable, Hashable, Sendable {
    public enum Address: Hashable, Sendable {
        /// A Bonjour service; resolved on every (re)connect, so a sender that comes back on a
        /// different port or address is still found.
        case service(name: String, type: String, domain: String)
        case host(String, port: UInt16)
    }

    /// The sender's stable id (Bonjour TXT `id`) when known — use it to key stored tokens.
    /// Falls back to an address-derived id.
    public var id: String
    public var name: String
    public var address: Address
    /// Protocol version from the TXT record, if discovered over Bonjour.
    public var protocolVersion: Int?

    public init(id: String, name: String, address: Address, protocolVersion: Int? = nil) {
        self.id = id; self.name = name; self.address = address; self.protocolVersion = protocolVersion
    }

    /// Manual endpoint, e.g. `ControlEndpoint(host: "192.168.1.20", port: 7655)`.
    public init(host: String, port: UInt16, name: String? = nil, id: String? = nil) {
        self.init(id: id ?? "\(host):\(port)", name: name ?? host, address: .host(host, port: port))
    }

    var nwEndpoint: NWEndpoint {
        switch address {
        case .service(let name, let type, let domain):
            return .service(name: name, type: type, domain: domain, interface: nil)
        case .host(let host, let port):
            return .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? .any)
        }
    }

    init?(result: NWBrowser.Result) {
        guard case .service(let name, let type, let domain, _) = result.endpoint else { return nil }
        var senderID: String?
        var version: Int?
        if case .bonjour(let txt) = result.metadata {
            senderID = txt[ControlProtocol.TXT.senderID]
            version = txt[ControlProtocol.TXT.protocolVersion].flatMap { Int($0) }
        }
        self.init(id: senderID ?? "bonjour:\(name)", name: name,
                  address: .service(name: name, type: type, domain: domain), protocolVersion: version)
    }
}
