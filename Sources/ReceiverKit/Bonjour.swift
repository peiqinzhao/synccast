import CryptoKit
import Foundation
import SyncCastCore
import dnssd

/// `_raop._tcp` advertisement via the DNS-SD C API (no run loop needed). Registration failures
/// (transient daemon errors, mDNSResponder restarts) never stop the receiver: `maintain()`
/// (called periodically) re-registers until the daemon confirms.
final class BonjourAdvertiser {
    private var ref: DNSServiceRef?
    private let queue = DispatchQueue(label: "receiver.bonjour")
    private let lock = NSLock()
    private var params: (name: String, port: UInt16, txt: [(String, String)])?
    private var confirmed = false
    private var failed = false
    private var lastAttempt = 0.0

    var isRegistered: Bool { lock.withLock { confirmed } }
    /// The name mDNSResponder registered (it renames on a conflict), once confirmed.
    var registeredName: String? { lock.withLock { confirmed ? actualName : nil } }
    /// Called on the advertiser's queue with the registered name after each confirmation.
    var onRegistered: ((String) -> Void)?
    private var actualName: String?

    func register(name: String, port: UInt16, txt: [(String, String)]) {
        lock.withLock { params = (name, port, txt) }
        for attempt in 0..<3 {
            if attempt > 0 { usleep(150_000) }
            if attemptRegistration() { return }
        }
        Log.warn("receiver", "Bonjour registration failed; will keep retrying")
    }

    /// Re-registers after a failure (at most every 5 s).
    func maintain() {
        let retry = lock.withLock { failed && HostClock.now() - lastAttempt > 5 }
        if retry { _ = attemptRegistration() }
    }

    private func attemptRegistration() -> Bool {
        tearDown()
        guard let p = lock.withLock({ params }) else { return false }
        lock.withLock { lastAttempt = HostClock.now(); failed = false; confirmed = false }
        var record = TXTRecordRef()
        TXTRecordCreate(&record, 0, nil)
        defer { TXTRecordDeallocate(&record) }
        for (k, v) in p.txt {
            let bytes = Array(v.utf8)
            _ = bytes.withUnsafeBytes { TXTRecordSetValue(&record, k, UInt8(bytes.count), $0.baseAddress) }
        }
        var newRef: DNSServiceRef?
        let context = Unmanaged.passUnretained(self).toOpaque()
        let err = DNSServiceRegister(&newRef, 0, 0, p.name, "_raop._tcp", nil, nil, p.port.bigEndian,
                                     TXTRecordGetLength(&record), TXTRecordGetBytesPtr(&record),
                                     { _, _, error, name, _, _, context in
                                         guard let context else { return }
                                         let me = Unmanaged<BonjourAdvertiser>.fromOpaque(context).takeUnretainedValue()
                                         me.registrationReply(error: error, name: name.map { String(cString: $0) } ?? "?")
                                     }, context)
        guard err == kDNSServiceErr_NoError, let newRef else {
            Log.warn("receiver", "Bonjour: DNSServiceRegister error \(err)")
            lock.withLock { failed = true }
            return false
        }
        let e2 = DNSServiceSetDispatchQueue(newRef, queue)
        guard e2 == kDNSServiceErr_NoError else {
            DNSServiceRefDeallocate(newRef)
            lock.withLock { failed = true }
            return false
        }
        lock.withLock { ref = newRef }
        return true
    }

    private func registrationReply(error: DNSServiceErrorType, name: String) {
        if error == kDNSServiceErr_NoError {
            let requested = lock.withLock { () -> String? in confirmed = true; actualName = name; return params?.name }
            Log.info("receiver", "Bonjour: registered \"\(name)\"" + (requested != nil && requested != name ? " (renamed from \"\(requested!)\" after a name conflict)" : ""))
            onRegistered?(name)
        } else {
            // e.g. kDNSServiceErr_ServiceNotRunning after an mDNSResponder restart.
            lock.withLock { failed = true; confirmed = false }
            Log.warn("receiver", "Bonjour: registration of \"\(name)\" failed (\(error)); will retry")
        }
    }

    private func tearDown() {
        guard let r = lock.withLock({ () -> DNSServiceRef? in let r = ref; ref = nil; return r }) else { return }
        // Deallocate on the callback queue so no callback runs concurrently with it.
        queue.sync { DNSServiceRefDeallocate(r) }
    }

    func stop() {
        lock.withLock { params = nil; failed = false; confirmed = false; actualName = nil }
        tearDown()
    }

    deinit { stop() }
}

enum DeviceIdentity {
    /// 6 bytes, stable for this Mac, locally-administered unicast. Derived from the host UUID so
    /// it never collides with the Mac's real MAC (which other receivers on this Mac may use).
    static func defaultDeviceID() -> [UInt8] {
        var uuid = [UInt8](repeating: 0, count: 16)
        var wait = timespec(tv_sec: 1, tv_nsec: 0)
        var seed = Data()
        if uuid.withUnsafeMutableBufferPointer({ gethostuuid($0.baseAddress!, &wait) }) == 0 {
            seed.append(contentsOf: uuid)
        } else {
            seed.append(contentsOf: Array(ProcessInfo.processInfo.hostName.utf8))
        }
        seed.append(contentsOf: Array("SyncCast Satellite RAOP".utf8))
        var id = Array(SHA256.hash(data: seed).prefix(6))
        id[0] = (id[0] & 0xFC) | 0x02
        return id
    }

    static func parse(_ hex: String) -> [UInt8]? {
        let clean = hex.filter { $0.isHexDigit }
        guard clean.count == 12 else { return nil }
        var out: [UInt8] = []
        var idx = clean.startIndex
        for _ in 0..<6 {
            let next = clean.index(idx, offsetBy: 2)
            guard let b = UInt8(clean[idx..<next], radix: 16) else { return nil }
            out.append(b)
            idx = next
        }
        return out
    }

    static func hex(_ id: [UInt8]) -> String { id.map { String(format: "%02X", $0) }.joined() }
}

enum RAOPAdvertisement {
    /// TXT record of a classic AirPlay 1 receiver (shairport-sync bonjour_strings.c, classic
    /// branch; AirPort Express values for vs/vn). et=0,1: unencrypted and RSA (no FairPlay).
    static func txt(passwordProtected: Bool, model: String) -> [(String, String)] {
        [("txtvers", "1"), ("ch", "2"), ("cn", "0,1"), ("et", "0,1"), ("ek", "1"),
         ("sr", "44100"), ("ss", "16"), ("tp", "UDP"), ("vn", "65537"), ("vs", "105.1"),
         ("md", "0,1,2"), ("pw", passwordProtected ? "true" : "false"), ("sv", "false"),
         ("da", "true"), ("sf", "0x4"), ("am", model)]
    }
}
