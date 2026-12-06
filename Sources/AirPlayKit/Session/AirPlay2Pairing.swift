import Foundation
import SyncCastCore

/// Inputs and findings of the pairing part of one AirPlay 2 connect attempt.
final class AirPlay2PairingContext {
    let store: AirPlayPairingStore
    /// Speaker password (password-protected receivers).
    let password: String?
    /// Allowed to make the receiver display a code (false for automatic reconnects).
    let allowCodePrompt: Bool
    /// Try transient pairing even when the receiver's flags ask for a code (diagnostics).
    let forceTransientAttempt: Bool
    /// How long a parked pairing connection waits for the code.
    let codeTimeout: Double

    // Findings (read after connect, also after a failure).
    var method = ""
    var transientOutcome: String?
    var log: [String] = []

    init(store: AirPlayPairingStore, password: String?, allowCodePrompt: Bool, forceTransientAttempt: Bool,
         codeTimeout: Double) {
        self.store = store
        self.password = password
        self.allowCodePrompt = allowCodePrompt
        self.forceTransientAttempt = forceTransientAttempt
        self.codeTimeout = codeTimeout
    }

    func note(_ s: String) {
        log.append(s)
        Log.info("airplay", "pairing: \(s)")
    }
}

/// A connection on which the receiver was asked to display a pairing code (`/pair-pin-start`)
/// and which waits — idle, open — for the user to type that code. The receiver only accepts the
/// code it is showing, and shows it while this connection lives.
final class PendingPairing {
    let deviceID: String
    let stream: TCPByteStream
    let rtsp: RTSPClient
    let address: SocketAddress
    let info: [String: Any]
    let parkedAt: Double
    let expiresAt: Double
    private let lock = NSLock()
    private var code: String?
    private var closed = false

    init(deviceID: String, stream: TCPByteStream, rtsp: RTSPClient, address: SocketAddress, info: [String: Any], timeout: Double) {
        self.deviceID = deviceID
        self.stream = stream
        self.rtsp = rtsp
        self.address = address
        self.info = info
        parkedAt = HostClock.now()
        expiresAt = parkedAt + timeout
    }

    var submittedCode: String? {
        lock.lock(); defer { lock.unlock() }
        return code
    }

    func submit(code c: String) {
        lock.lock(); code = c; lock.unlock()
    }

    var isUsable: Bool {
        lock.lock(); let c = closed; lock.unlock()
        return !c && HostClock.now() < expiresAt && !stream.peerHasClosed()
    }

    func close() {
        lock.lock()
        let was = closed
        closed = true
        lock.unlock()
        if !was { stream.abort() }
    }
}

/// Process-wide parking lot for pending pairings, keyed by device id: the app may create a new
/// sink object for the second `start` (with the code), so the connection cannot live in the sink.
enum AirPlayPairingRegistry {
    private static let lock = NSLock()
    private static var parked: [String: PendingPairing] = [:]

    static func park(_ p: PendingPairing) {
        lock.lock()
        let old = parked[p.deviceID]
        parked[p.deviceID] = p
        lock.unlock()
        if let old, old !== p { old.close() }
        let delay = max(0, p.expiresAt - HostClock.now())
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak p] in
            guard let p else { return }
            lock.lock()
            let current = parked[p.deviceID] === p
            if current { parked[p.deviceID] = nil }
            lock.unlock()
            if current {
                Log.info("airplay", "pairing: code for \(p.deviceID) not entered within \(Int(p.expiresAt - p.parkedAt)) s; connection closed")
                p.close()
            }
        }
    }

    /// The parked connection for `deviceID`, if it is still usable (removed from the registry).
    static func take(_ deviceID: String) -> PendingPairing? {
        lock.lock()
        let p = parked.removeValue(forKey: deviceID)
        lock.unlock()
        guard let p else { return nil }
        if p.isUsable { return p }
        p.close()
        return nil
    }

    static func peek(_ deviceID: String) -> PendingPairing? {
        lock.lock(); defer { lock.unlock() }
        return parked[deviceID]
    }

    /// Puts a connection that was taken but not used back (the user has not typed the code yet).
    static func putBack(_ p: PendingPairing) {
        lock.lock()
        if parked[p.deviceID] == nil { parked[p.deviceID] = p } else if parked[p.deviceID] !== p {
            lock.unlock(); p.close(); return
        }
        lock.unlock()
    }

    static func cancel(_ deviceID: String) {
        lock.lock()
        let p = parked.removeValue(forKey: deviceID)
        lock.unlock()
        p?.close()
    }
}
