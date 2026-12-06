import Foundation
import Network

/// One accepted TCP connection. All state is confined to the server queue.
final class ServerConnection {
    enum Phase {
        /// Waiting for (more of) a request.
        case reading
        /// A complete request is being handled; no further bytes are read until it is answered
        /// (pipelined requests wait in `buffer`, which bounds memory and keeps responses in order).
        case processing
        /// An open `/api/events` stream.
        case streaming
        /// Final response queued; the connection closes once it is sent.
        case closing
        case closed
    }

    let id: Int
    let nw: NWConnection
    let address: String
    let openedAt: Double

    var phase: Phase = .reading
    var buffer: [UInt8] = []
    var isReceiving = false
    /// The peer finished sending (half-close or error): answer what is buffered, then close.
    var peerClosed = false
    var wasStream = false
    var lastActivity: Double
    /// Arrival time of the first byte of the request currently being read.
    var requestStartedAt: Double?
    var requestsServed = 0
    var pendingSendBytes = 0
    /// Set once the connection presented a valid credential (or paired). Such connections are
    /// never evicted to make room for newcomers.
    var remoteID: String?
    // Event-stream state.
    var wantsLevels = false
    var lastSendAt: Double
    var lastSentRevision: UInt64 = 0
    /// A state push was skipped because the reader is behind; send the latest once it drains.
    var stateBacklogged = false
    var lastSendProgressAt: Double = 0
    var ignoredStreamBytes = 0

    init(id: Int, nw: NWConnection, now: Double) {
        self.id = id
        self.nw = nw
        openedAt = now
        lastActivity = now
        lastSendAt = now
        switch nw.endpoint {
        case .hostPort(let host, _):
            switch host {
            case .ipv4(let a): address = "\(a)"
            case .ipv6(let a): address = "\(a)"
            case .name(let n, _): address = n
            @unknown default: address = "?"
            }
        default: address = "\(nw.endpoint)"
        }
    }
}

/// An open remote UI (one `/api/events` stream).
public struct ConnectedRemote: Identifiable, Equatable, Sendable {
    /// Connection id (unique for this server's lifetime).
    public var id: Int
    /// The paired remote this stream authenticated as (`PairedRemote.id`).
    public var remoteID: String
    public var name: String
    public var address: String
    public var connectedAt: Date
    public var receivesLevels: Bool
}

public struct ControlServerStatistics: Sendable, Equatable {
    public var connectionsAccepted = 0
    public var connectionsOpen = 0
    /// Unauthenticated connections closed to make room for newer ones.
    public var connectionsEvicted = 0
    /// Connections refused because every slot was held by an authenticated client.
    public var connectionsRefused = 0
    public var requestsServed = 0
    /// Requests refused for framing/limit reasons (4xx before routing), incl. timeouts.
    public var requestsRejected = 0
    public var timeouts = 0
    public var unauthorized = 0
    /// Commands accepted over the network.
    public var commandsReceived = 0
    /// Commands dropped because a newer one for the same control arrived first.
    public var commandsCoalesced = 0
    /// Delegate `perform` calls.
    public var commandsApplied = 0
    /// Delegate `currentState` reads.
    public var stateReads = 0
    /// Distinct states broadcast (each one is sent to every subscriber).
    public var statePushes = 0
    /// Events written to subscribers (state + levels).
    public var eventsDelivered = 0
    public var pairingSuccesses = 0
    public var pairingFailures = 0
    /// Event-stream readers dropped because they stopped reading.
    public var slowConsumersDropped = 0
}
