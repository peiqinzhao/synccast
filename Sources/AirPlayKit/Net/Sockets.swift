import Darwin
import Foundation
import SyncCastCore
import SystemConfiguration

/// Errors raised by the AirPlay sender. `description` is what ends up in `SinkState.failed`.
public enum AirPlayError: Error, CustomStringConvertible, Equatable {
    case resolveFailed(String)
    case connectFailed(String)
    case timeout(String)
    case connectionClosed(String)
    case protocolError(String)
    case rejected(method: String, status: Int, reason: String)
    case passwordRequired
    case authenticationFailed
    case receiverBusy
    case unsupportedDevice(String)
    case socketError(String)
    case cancelled
    /// AirPlay 2: the receiver needs pairing and the credential of this kind was not supplied.
    case pairingRequired(AirPlayCredentialKind)
    /// AirPlay 2: the receiver rejected the code / password, or no longer accepts our pairing.
    case pairingRefused(String)
    /// AirPlay 2: the receiver refuses pairing attempts for now (back-off, attempt limit).
    case pairingBlocked(String)

    public var description: String {
        switch self {
        case .resolveFailed(let s): return "Could not resolve \(s)"
        case .connectFailed(let s): return "Could not connect: \(s)"
        case .timeout(let s): return "Timed out: \(s)"
        case .connectionClosed(let s): return "Connection closed: \(s)"
        case .protocolError(let s): return "Protocol error: \(s)"
        case .rejected(let m, let st, let r): return "\(m) rejected: \(st) \(r)"
        case .passwordRequired: return "Speaker requires a password"
        case .authenticationFailed: return "Wrong password"
        case .receiverBusy: return "Speaker is busy (in use by another sender)"
        case .unsupportedDevice(let s): return "Unsupported speaker: \(s)"
        case .socketError(let s): return "Network error: \(s)"
        case .cancelled: return "Cancelled"
        case .pairingRequired(let k): return k == .password ? "Speaker requires a password" : "Speaker requires its pairing code"
        case .pairingRefused(let s): return "Pairing refused: \(s)"
        case .pairingBlocked(let s): return "Pairing blocked: \(s)"
        }
    }
}

@inline(__always) func errnoString(_ code: Int32 = errno) -> String {
    String(cString: strerror(code))
}

/// A BSD socket address (IPv4 or IPv6).
struct SocketAddress: CustomStringConvertible {
    var storage = sockaddr_storage()

    init(storage: sockaddr_storage) { self.storage = storage }

    init?(pointer: UnsafePointer<sockaddr>) {
        switch Int32(pointer.pointee.sa_family) {
        case AF_INET:
            pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { p in
                withUnsafeMutableBytes(of: &storage) { $0.storeBytes(of: p.pointee, as: sockaddr_in.self) }
            }
        case AF_INET6:
            pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { p in
                withUnsafeMutableBytes(of: &storage) { $0.storeBytes(of: p.pointee, as: sockaddr_in6.self) }
            }
        default:
            return nil
        }
    }

    var family: Int32 { Int32(storage.ss_family) }
    var isIPv6: Bool { family == AF_INET6 }

    var length: socklen_t {
        socklen_t(isIPv6 ? MemoryLayout<sockaddr_in6>.size : MemoryLayout<sockaddr_in>.size)
    }

    var port: UInt16 {
        get {
            withUnsafeBytes(of: storage) { raw in
                isIPv6 ? UInt16(bigEndian: raw.load(as: sockaddr_in6.self).sin6_port)
                       : UInt16(bigEndian: raw.load(as: sockaddr_in.self).sin_port)
            }
        }
        set {
            let v6 = isIPv6
            withUnsafeMutableBytes(of: &storage) { raw in
                if v6 {
                    var a = raw.load(as: sockaddr_in6.self); a.sin6_port = newValue.bigEndian
                    raw.storeBytes(of: a, as: sockaddr_in6.self)
                } else {
                    var a = raw.load(as: sockaddr_in.self); a.sin_port = newValue.bigEndian
                    raw.storeBytes(of: a, as: sockaddr_in.self)
                }
            }
        }
    }

    /// Raw address bytes (4 for IPv4, 16 for IPv6), as used by the Apple-Challenge signature.
    var addressBytes: [UInt8] {
        withUnsafeBytes(of: storage) { raw in
            if isIPv6 {
                var a = raw.load(as: sockaddr_in6.self).sin6_addr
                return withUnsafeBytes(of: &a) { Array($0) }
            } else {
                var a = raw.load(as: sockaddr_in.self).sin_addr
                return withUnsafeBytes(of: &a) { Array($0) }
            }
        }
    }

    /// Numeric host string without port or scope ("192.0.2.5", "fe80::1").
    var ipString: String {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let rc = withSockAddr { sa, len in
            getnameinfo(sa, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
        }
        guard rc == 0 else { return "?" }
        let s = String(cString: host)
        if let pct = s.firstIndex(of: "%") { return String(s[..<pct]) }
        return s
    }

    var description: String { isIPv6 ? "[\(ipString)]:\(port)" : "\(ipString):\(port)" }

    func withSockAddr<R>(_ body: (UnsafePointer<sockaddr>, socklen_t) throws -> R) rethrows -> R {
        var copy = storage
        let len = length
        return try withUnsafePointer(to: &copy) { p in
            try p.withMemoryRebound(to: sockaddr.self, capacity: 1) { try body($0, len) }
        }
    }

    /// Resolves `host` (DNS, mDNS `.local.` names or numeric) — IPv4 results first.
    static func resolve(host: String, port: Int) throws -> [SocketAddress] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        var result: UnsafeMutablePointer<addrinfo>?
        let rc = getaddrinfo(host, String(port), &hints, &result)
        guard rc == 0, let first = result else {
            throw AirPlayError.resolveFailed("\(host): \(String(cString: gai_strerror(rc)))")
        }
        defer { freeaddrinfo(first) }
        var v4: [SocketAddress] = [], v6: [SocketAddress] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let ai = cursor {
            if let sa = ai.pointee.ai_addr, let addr = SocketAddress(pointer: sa) {
                if addr.isIPv6 { v6.append(addr) } else { v4.append(addr) }
            }
            cursor = ai.pointee.ai_next
        }
        let all = v4 + v6
        guard !all.isEmpty else { throw AirPlayError.resolveFailed(host) }
        return all
    }
}

/// One TCP connect attempt made by `Net.connectFirst` (for logs and diagnostics).
struct ConnectAttempt: CustomStringConvertible {
    var address: SocketAddress
    var outcome: String
    /// Seconds from this attempt's start to its outcome.
    var duration: Double
    /// errno of a failed attempt (nil: connected, abandoned, timed out, cancelled).
    var errorCode: Int32? = nil
    var description: String { String(format: "%@ %@ after %.0f ms", "\(address)", outcome, duration * 1000) }
}

extension SocketAddress {
    /// 127.0.0.1 and ::1 on `port`.
    static func loopback(port: Int) -> [SocketAddress] {
        var out: [SocketAddress] = []
        var v4 = sockaddr_in()
        v4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        v4.sin_family = sa_family_t(AF_INET)
        v4.sin_port = UInt16(port).bigEndian
        v4.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        var st4 = sockaddr_storage()
        withUnsafeMutableBytes(of: &st4) { $0.storeBytes(of: v4, as: sockaddr_in.self) }
        out.append(SocketAddress(storage: st4))
        var v6 = sockaddr_in6()
        v6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        v6.sin6_family = sa_family_t(AF_INET6)
        v6.sin6_port = UInt16(port).bigEndian
        v6.sin6_addr = in6addr_loopback
        var st6 = sockaddr_storage()
        withUnsafeMutableBytes(of: &st6) { $0.storeBytes(of: v6, as: sockaddr_in6.self) }
        out.append(SocketAddress(storage: st6))
        return out
    }

    func sameEndpoint(_ other: SocketAddress) -> Bool {
        family == other.family && port == other.port && addressBytes == other.addressBytes
    }
}

enum Net {
    /// Happy-eyeballs style TCP connect (RFC 8305 spirit) over several candidate addresses of one
    /// receiver. Candidates start `stagger` apart (the next one at once when an attempt is
    /// refused); attempts run concurrently; the first to connect wins and the others are closed.
    /// While another candidate is still pending, refused ones are tried again every `retryRefused`
    /// seconds, so a receiver that comes back meanwhile is picked up within that interval; when
    /// every candidate has been refused and none is pending, the call fails at once. One
    /// black-holed address (a firewall in stealth mode drops SYNs to closed ports silently, an
    /// unreachable IPv6 scope, …) therefore costs `stagger`, not the whole timeout.
    /// Returns a blocking fd with SO_NOSIGPIPE and TCP_NODELAY, or throws the most telling
    /// failure; `attempts` receives every attempt's outcome either way.
    static func connectFirst(_ candidates: [SocketAddress], timeout: Double, stagger: Double = 0.25,
                             retryRefused: Double = 0.5, isCancelled: () -> Bool,
                             attempts: inout [ConnectAttempt]) throws -> (fd: Int32, address: SocketAddress) {
        precondition(!candidates.isEmpty)
        struct InFlight { var fd: Int32; var index: Int; var started: Double }
        var inflight: [InFlight] = []
        var refusedAt: [Int: Double] = [:]
        var next = 0
        let start = HostClock.now()
        let deadline = start + timeout
        var nextStart = start
        var lastError: AirPlayError = .timeout("connecting to \(candidates[0])")

        func closeAll(_ outcome: String) {
            let now = HostClock.now()
            for f in inflight {
                Darwin.close(f.fd)
                attempts.append(ConnectAttempt(address: candidates[f.index], outcome: outcome, duration: now - f.started))
            }
            inflight.removeAll()
        }
        func failed(_ f: InFlight, _ code: Int32) {
            let now = HostClock.now()
            Darwin.close(f.fd)
            attempts.append(ConnectAttempt(address: candidates[f.index], outcome: "failed (\(errnoString(code)))", duration: now - f.started,
                                           errorCode: code))
            lastError = .connectFailed("\(candidates[f.index]): \(errnoString(code))")
            refusedAt[f.index] = now
            nextStart = now   // move on to the next candidate at once
        }
        func begin(_ index: Int) -> (Int32, SocketAddress)? {
            let addr = candidates[index]
            let now = HostClock.now()
            let fd = socket(addr.family, SOCK_STREAM, IPPROTO_TCP)
            guard fd >= 0 else {
                attempts.append(ConnectAttempt(address: addr, outcome: "socket: \(errnoString())", duration: 0))
                lastError = .socketError("socket: \(errnoString())")
                return nil
            }
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
            let flags = fcntl(fd, F_GETFL, 0)
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            let rc = addr.withSockAddr { Darwin.connect(fd, $0, $1) }
            if rc == 0 {
                _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
                attempts.append(ConnectAttempt(address: addr, outcome: "connected", duration: HostClock.now() - now))
                return (fd, addr)
            }
            if errno != EINPROGRESS {
                failed(InFlight(fd: fd, index: index, started: now), errno)
                return nil
            }
            inflight.append(InFlight(fd: fd, index: index, started: now))
            return nil
        }

        while true {
            if isCancelled() { closeAll("cancelled"); throw AirPlayError.cancelled }
            let now = HostClock.now()
            if now >= deadline {
                closeAll("no answer")
                throw lastError   // .connectFailed if anything refused, else .timeout
            }
            // Every candidate answered with a refusal and nothing is pending: the receiver is not
            // listening — fail now and leave retrying to the caller's schedule.
            if inflight.isEmpty && next >= candidates.count { throw lastError }
            // Next fresh candidate: on schedule, or at once when nothing is in flight.
            if next < candidates.count && (now >= nextStart || inflight.isEmpty) {
                let i = next
                next += 1
                nextStart = now + stagger
                if let won = begin(i) { closeAll("abandoned (\(won.1) won)"); return won }
                continue
            }
            // Refused ones again, once the fresh candidates are exhausted or in flight.
            for (i, t) in refusedAt where now - t >= retryRefused && !inflight.contains(where: { $0.index == i }) {
                refusedAt[i] = nil
                if let won = begin(i) { closeAll("abandoned (\(won.1) won)"); return won }
            }
            var wake = deadline
            if next < candidates.count { wake = min(wake, nextStart) }
            for t in refusedAt.values { wake = min(wake, t + retryRefused) }
            let waitMs = Int32(max(1, min(50, (wake - HostClock.now()) * 1000)))
            guard !inflight.isEmpty else { usleep(UInt32(waitMs) * 1000); continue }
            var pfds = inflight.map { pollfd(fd: $0.fd, events: Int16(POLLOUT), revents: 0) }
            let n = poll(&pfds, nfds_t(pfds.count), waitMs)
            guard n > 0 else { continue }
            var remaining: [InFlight] = []
            var winner: (Int32, SocketAddress)?
            for (k, f) in inflight.enumerated() {
                guard winner == nil, pfds[k].revents != 0 else { remaining.append(f); continue }
                var soErr: Int32 = 0
                var len = socklen_t(MemoryLayout<Int32>.size)
                getsockopt(f.fd, SOL_SOCKET, SO_ERROR, &soErr, &len)
                if soErr == 0 && pfds[k].revents & Int16(POLLHUP) == 0 {
                    let flags = fcntl(f.fd, F_GETFL, 0)
                    _ = fcntl(f.fd, F_SETFL, flags & ~O_NONBLOCK)
                    attempts.append(ConnectAttempt(address: candidates[f.index], outcome: "connected", duration: HostClock.now() - f.started))
                    winner = (f.fd, candidates[f.index])
                } else {
                    failed(f, soErr != 0 ? soErr : ECONNREFUSED)
                }
            }
            inflight = remaining
            if let won = winner { closeAll("abandoned (\(won.1) won)"); return won }
        }
    }

    /// Kind of local interface a destination is reached through.
    enum PathKind: Int, Comparable, CustomStringConvertible {
        case loopback = 0, wired = 1, other = 2, wifi = 3
        /// The kernel has no route to it right now (tried last).
        case noRoute = 4
        static func < (a: PathKind, b: PathKind) -> Bool { a.rawValue < b.rawValue }
        var description: String {
            switch self {
            case .loopback: return "loopback"
            case .wired: return "wired"
            case .other: return "other"
            case .wifi: return "Wi-Fi"
            case .noRoute: return "no route"
            }
        }
    }

    /// BSD names of this Mac's Wi-Fi interfaces (e.g. "en1").
    static func wifiInterfaceNames() -> Set<String> {
        guard let all = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else { return [] }
        var out = Set<String>()
        for i in all {
            if let type = SCNetworkInterfaceGetInterfaceType(i), type == kSCNetworkInterfaceTypeIEEE80211,
               let name = SCNetworkInterfaceGetBSDName(i) {
                out.insert(name as String)
            }
        }
        return out
    }

    /// The local interface the kernel would use for `destination` (a UDP socket is connected,
    /// which sends nothing, and its local address is looked up among the interfaces).
    static func outgoingInterface(to destination: SocketAddress) -> String? {
        let fd = socket(destination.family, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var dst = destination
        if dst.port == 0 { dst.port = 9 }
        guard dst.withSockAddr({ Darwin.connect(fd, $0, $1) }) == 0, let local = localAddress(of: fd) else { return nil }
        let localBytes = local.addressBytes
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(first) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let ifa = cursor {
            if let sa = ifa.pointee.ifa_addr, Int32(sa.pointee.sa_family) == destination.family,
               let a = SocketAddress(pointer: sa), a.addressBytes == localBytes {
                return String(cString: ifa.pointee.ifa_name)
            }
            cursor = ifa.pointee.ifa_next
        }
        return nil
    }

    static func pathKind(interface: String?, wifi: Set<String>) -> PathKind {
        guard let interface else { return .noRoute }
        if interface.hasPrefix("lo") { return .loopback }
        if wifi.contains(interface) { return .wifi }
        if interface.hasPrefix("en") { return .wired }
        return .other
    }

    /// Orders a receiver's addresses for a timing-critical stream: loopback, then wired
    /// interfaces, then anything else, then Wi-Fi, then unroutable; IPv4 before IPv6 and `preferred` (the last
    /// address that worked) first within a class; otherwise the resolver's order is kept.
    /// A receiver seen on Ethernet and on Wi-Fi is thus reached — and its timing exchange runs —
    /// over the cable, as long as the wired address answers within `connectFirst`'s stagger.
    static func rankForStreaming(_ list: [SocketAddress], preferred: SocketAddress? = nil) -> [(address: SocketAddress, path: PathKind, interface: String?)] {
        let wifi = wifiInterfaceNames()
        let annotated = list.enumerated().map { (i, a) -> (Int, SocketAddress, PathKind, String?) in
            let ifname = outgoingInterface(to: a)
            return (i, a, pathKind(interface: ifname, wifi: wifi), ifname)
        }
        let sorted = annotated.sorted { x, y in
            if x.2 != y.2 { return x.2 < y.2 }
            let xp = preferred.map { x.1.sameEndpoint($0) } ?? false, yp = preferred.map { y.1.sameEndpoint($0) } ?? false
            if xp != yp { return xp }
            if x.1.isIPv6 != y.1.isIPv6 { return !x.1.isIPv6 }
            return x.0 < y.0
        }
        return sorted.map { (address: $0.1, path: $0.2, interface: $0.3) }
    }

    typealias ConnectFunction = ([SocketAddress], Double, () -> Bool, inout [ConnectAttempt]) throws -> (fd: Int32, address: SocketAddress)

    /// True when every attempt failed at once with "No route to host": what macOS's local
    /// network privacy does to an app whose executable it has not (yet) matched to its rule —
    /// the kernel drops the SYN (`tcp drop outgoing`) while nehelper refreshes its per-binary
    /// UUID cache (seen for a freshly built SyncCast.app; the next try a few seconds later
    /// connects). A receiver that is merely off answers more slowly than this.
    static func failedInstantlyWithNoRoute(_ attempts: [ConnectAttempt]) -> Bool {
        !attempts.isEmpty && attempts.allSatisfy { $0.errorCode == EHOSTUNREACH && $0.duration < 0.05 }
    }

    /// `connectFirst`, retried for up to `grace` seconds (0.25 s, 0.5 s, then every 1 s) while
    /// every candidate fails instantly with EHOSTUNREACH — inside the same connect attempt, so
    /// callers see one (slower) attempt instead of a failure. `retries` counts the extra rounds.
    static func connectFirstRidingOutPolicy(_ candidates: [SocketAddress], timeout: Double, grace: Double,
                                            isCancelled: @escaping () -> Bool, attempts: inout [ConnectAttempt], retries: inout Int,
                                            connect: ConnectFunction = { try Net.connectFirst($0, timeout: $1, isCancelled: $2, attempts: &$3) })
        throws -> (fd: Int32, address: SocketAddress) {
        let start = HostClock.now()
        var delay = 0.25
        retries = 0
        while true {
            var round: [ConnectAttempt] = []
            do {
                let won = try connect(candidates, timeout, isCancelled, &round)
                attempts += round
                return won
            } catch {
                attempts += round
                let next = HostClock.now() + delay
                guard failedInstantlyWithNoRoute(round), next - start <= grace, !isCancelled() else { throw error }
                retries += 1
                Log.info("airplay", String(format: "every address refused at once with 'No route to host' (local network policy "
                                                  + "for this executable not in place yet?); trying again in %.2f s (round %d)", delay, retries))
                while HostClock.now() < next {
                    if isCancelled() { throw AirPlayError.cancelled }
                    usleep(20_000)
                }
                delay = min(delay * 2, 1.0)
            }
        }
    }

    /// Connects a TCP socket with a timeout; returns a blocking fd with SO_NOSIGPIPE and TCP_NODELAY.
    static func tcpConnect(_ addr: SocketAddress, timeout: Double) throws -> Int32 {
        let fd = socket(addr.family, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { throw AirPlayError.socketError("socket: \(errnoString())") }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let rc = addr.withSockAddr { Darwin.connect(fd, $0, $1) }
        if rc != 0 && errno != EINPROGRESS {
            let e = errno
            Darwin.close(fd)
            throw AirPlayError.connectFailed("\(addr): \(errnoString(e))")
        }
        if rc != 0 {
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let n = poll(&pfd, 1, Int32(timeout * 1000))
            if n <= 0 {
                Darwin.close(fd)
                throw AirPlayError.timeout("connecting to \(addr)")
            }
            var soErr: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len)
            if soErr != 0 {
                Darwin.close(fd)
                throw AirPlayError.connectFailed("\(addr): \(errnoString(soErr))")
            }
        }
        _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
        return fd
    }

    /// Opens a UDP socket bound to an ephemeral port on all interfaces of `family`.
    static func udpSocket(family: Int32) throws -> (fd: Int32, port: UInt16) {
        let fd = socket(family, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw AirPlayError.socketError("udp socket: \(errnoString())") }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var bufSize: Int32 = 1 << 20
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
        var storage = sockaddr_storage()
        if family == AF_INET6 {
            var a = sockaddr_in6()
            a.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            a.sin6_family = sa_family_t(AF_INET6)
            a.sin6_addr = in6addr_any
            a.sin6_port = 0
            withUnsafeMutableBytes(of: &storage) { $0.storeBytes(of: a, as: sockaddr_in6.self) }
        } else {
            var a = sockaddr_in()
            a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            a.sin_family = sa_family_t(AF_INET)
            a.sin_addr.s_addr = INADDR_ANY
            a.sin_port = 0
            withUnsafeMutableBytes(of: &storage) { $0.storeBytes(of: a, as: sockaddr_in.self) }
        }
        let addr = SocketAddress(storage: storage)
        let rc = addr.withSockAddr { bind(fd, $0, $1) }
        guard rc == 0 else {
            let e = errno
            Darwin.close(fd)
            throw AirPlayError.socketError("udp bind: \(errnoString(e))")
        }
        guard let local = localAddress(of: fd) else {
            Darwin.close(fd)
            throw AirPlayError.socketError("getsockname failed")
        }
        return (fd, local.port)
    }

    static func localAddress(of fd: Int32) -> SocketAddress? {
        var storage = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let rc = withUnsafeMutablePointer(to: &storage) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        return rc == 0 ? SocketAddress(storage: storage) : nil
    }

    static func peerAddress(of fd: Int32) -> SocketAddress? {
        var storage = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let rc = withUnsafeMutablePointer(to: &storage) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(fd, $0, &len) }
        }
        return rc == 0 ? SocketAddress(storage: storage) : nil
    }

    /// Hardware addresses of this Mac's interfaces as 12 uppercase hex digits (the RAOP id format).
    static func localHardwareAddresses() -> Set<String> {
        var result = Set<String>()
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return result }
        defer { freeifaddrs(first) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let ifa = cursor {
            if let sa = ifa.pointee.ifa_addr, Int32(sa.pointee.sa_family) == AF_LINK {
                sa.withMemoryRebound(to: sockaddr_dl.self, capacity: 1) { dl in
                    let nlen = Int(dl.pointee.sdl_nlen), alen = Int(dl.pointee.sdl_alen)
                    // sdl_data is variable-length (name then address), longer than the declared tuple.
                    if alen == 6, let dataOffset = MemoryLayout<sockaddr_dl>.offset(of: \sockaddr_dl.sdl_data) {
                        let base = UnsafeRawPointer(dl) + dataOffset + nlen
                        let bytes = (0..<6).map { base.load(fromByteOffset: $0, as: UInt8.self) }
                        if bytes.contains(where: { $0 != 0 }) {
                            result.insert(bytes.map { String(format: "%02X", $0) }.joined())
                        }
                    }
                }
            }
            cursor = ifa.pointee.ifa_next
        }
        return result
    }

    /// This Mac's Bonjour host name, e.g. "My-Mac.local.".
    static func localBonjourHostName() -> String? {
        guard let name = SCDynamicStoreCopyLocalHostName(nil) as String? else { return nil }
        return name + ".local."
    }

    static func randomBytes(_ count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        if SecRandomCopyBytes(kSecRandomDefault, count, &bytes) != errSecSuccess {
            for i in 0..<count { bytes[i] = UInt8.random(in: 0...255) }
        }
        return bytes
    }
}

// MARK: - Big-endian helpers

@inline(__always) func putBE16(_ v: UInt16, _ p: UnsafeMutablePointer<UInt8>) {
    p[0] = UInt8(v >> 8); p[1] = UInt8(v & 0xff)
}

@inline(__always) func putBE32(_ v: UInt32, _ p: UnsafeMutablePointer<UInt8>) {
    p[0] = UInt8(v >> 24); p[1] = UInt8((v >> 16) & 0xff); p[2] = UInt8((v >> 8) & 0xff); p[3] = UInt8(v & 0xff)
}

@inline(__always) func putBE64(_ v: UInt64, _ p: UnsafeMutablePointer<UInt8>) {
    putBE32(UInt32(v >> 32), p); putBE32(UInt32(v & 0xffff_ffff), p + 4)
}

@inline(__always) func getBE16(_ p: UnsafePointer<UInt8>) -> UInt16 {
    UInt16(p[0]) << 8 | UInt16(p[1])
}

@inline(__always) func getBE32(_ p: UnsafePointer<UInt8>) -> UInt32 {
    UInt32(p[0]) << 24 | UInt32(p[1]) << 16 | UInt32(p[2]) << 8 | UInt32(p[3])
}

@inline(__always) func getBE64(_ p: UnsafePointer<UInt8>) -> UInt64 {
    UInt64(getBE32(p)) << 32 | UInt64(getBE32(p + 4))
}

extension Array where Element == UInt8 {
    /// Base64 without '=' padding — the form iTunes-era receivers expect in SDP / Apple-Challenge.
    var base64NoPadding: String {
        var s = Data(self).base64EncodedString()
        while s.hasSuffix("=") { s.removeLast() }
        return s
    }

    init?(base64Lenient s: String) {
        var t = s.trimmingCharacters(in: .whitespaces)
        while t.count % 4 != 0 { t.append("=") }
        guard let d = Data(base64Encoded: t) else { return nil }
        self = Array(d)
    }
}
