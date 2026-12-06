import Darwin
import Foundation

/// An IPv4 or IPv6 host address, normalised for comparison: IPv4-mapped IPv6 addresses become
/// IPv4, and the interface index the kernel embeds in link-local IPv6 addresses (bytes 2–3,
/// KAME style, as `proc_pidfdinfo` reports them) is cleared — the same host seen through
/// getaddrinfo (scope in `sin6_scope_id`) and through a socket table must compare equal.
public struct IPAddress: Hashable, Sendable, CustomStringConvertible, Comparable {
    public let isV6: Bool
    /// Network byte order; IPv4 uses the first 4 bytes of `high`.
    let high: UInt64
    let low: UInt64

    public init(v4 a: in_addr) {
        isV6 = false
        high = UInt64(UInt32(bigEndian: a.s_addr)) << 32
        low = 0
    }

    public init(v6 a: in6_addr) {
        var b = a.__u6_addr.__u6_addr8
        let bytes = withUnsafeBytes(of: &b) { Array($0) }
        // ::ffff:a.b.c.d
        if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
            isV6 = false
            high = UInt64(bytes[12]) << 56 | UInt64(bytes[13]) << 48 | UInt64(bytes[14]) << 40 | UInt64(bytes[15]) << 32
            low = 0
            return
        }
        var normalized = bytes
        if normalized[0] == 0xFE && normalized[1] & 0xC0 == 0x80 {      // fe80::/10
            normalized[2] = 0; normalized[3] = 0
        }
        isV6 = true
        high = normalized[0..<8].reduce(0) { $0 << 8 | UInt64($1) }
        low = normalized[8..<16].reduce(0) { $0 << 8 | UInt64($1) }
    }

    /// Parses "192.168.1.5", "fe80::1%en0", "::ffff:10.0.0.1", "[2001:db8::1]".
    public init?(_ string: String) {
        var s = string.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("[") && s.hasSuffix("]") { s = String(s.dropFirst().dropLast()) }
        if let pct = s.firstIndex(of: "%") { s = String(s[..<pct]) }
        var a4 = in_addr()
        if inet_pton(AF_INET, s, &a4) == 1 { self.init(v4: a4); return }
        var a6 = in6_addr()
        if inet_pton(AF_INET6, s, &a6) == 1 { self.init(v6: a6); return }
        return nil
    }

    init?(sockaddr p: UnsafePointer<sockaddr>) {
        switch Int32(p.pointee.sa_family) {
        case AF_INET:
            let a = p.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            self.init(v4: a)
        case AF_INET6:
            let a = p.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
            self.init(v6: a)
        default:
            return nil
        }
    }

    public var isUnspecified: Bool { high == 0 && low == 0 }
    public var isLoopback: Bool {
        isV6 ? (high == 0 && low == 1) : (high >> 56) == 127
    }
    public var isLinkLocal: Bool {
        isV6 ? (high >> 54) == (0xFE80 >> 6) : (high >> 48) == 0xA9FE      // fe80::/10, 169.254/16
    }

    public var description: String {
        if !isV6 {
            let v = UInt32(truncatingIfNeeded: high >> 32)
            return "\(v >> 24).\((v >> 16) & 0xFF).\((v >> 8) & 0xFF).\(v & 0xFF)"
        }
        var a = in6_addr()
        withUnsafeMutableBytes(of: &a) { raw in
            for i in 0..<8 { raw[i] = UInt8(truncatingIfNeeded: high >> (56 - 8 * UInt64(i))) }
            for i in 0..<8 { raw[8 + i] = UInt8(truncatingIfNeeded: low >> (56 - 8 * UInt64(i))) }
        }
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        inet_ntop(AF_INET6, &a, &buf, socklen_t(buf.count))
        return String(cString: buf)
    }

    public static func < (a: IPAddress, b: IPAddress) -> Bool {
        (a.isV6 ? 1 : 0, a.high, a.low) < (b.isV6 ? 1 : 0, b.high, b.low)
    }
}

/// Network facts about local processes and hosts.
public enum ProcessNetwork {

    /// Remote addresses of `pid`'s connected TCP sockets (any state but LISTEN / CLOSED) and
    /// connected UDP sockets. Unspecified addresses are dropped; loopback is kept. Works for
    /// processes of the same user (others: empty). Costs a few µs per socket.
    public static func remoteAddresses(ofPID pid: pid_t) -> Set<IPAddress> {
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        // Room for sockets opened between the two calls.
        let capacity = Int(bytes) / stride + 16
        let fds = UnsafeMutablePointer<proc_fdinfo>.allocate(capacity: capacity)
        defer { fds.deallocate() }
        let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, fds, Int32(capacity * stride))
        guard got > 0 else { return [] }
        var result = Set<IPAddress>()
        var info = socket_fdinfo()
        let infoSize = Int32(MemoryLayout<socket_fdinfo>.size)
        for i in 0..<(Int(got) / stride) where fds[i].proc_fdtype == PROX_FDTYPE_SOCKET {
            guard proc_pidfdinfo(pid, fds[i].proc_fd, PROC_PIDFDSOCKETINFO, &info, infoSize) == infoSize else { continue }
            let family = info.psi.soi_family
            guard family == AF_INET || family == AF_INET6 else { continue }
            let ini: in_sockinfo
            switch info.psi.soi_kind {
            case Int32(SOCKINFO_TCP):
                let state = info.psi.soi_proto.pri_tcp.tcpsi_state
                guard state != TSI_S_LISTEN, state != TSI_S_CLOSED else { continue }
                ini = info.psi.soi_proto.pri_tcp.tcpsi_ini
            case Int32(SOCKINFO_IN):
                ini = info.psi.soi_proto.pri_in
            default:
                continue
            }
            let address: IPAddress
            if ini.insi_vflag & UInt8(INI_IPV4) != 0 {
                address = IPAddress(v4: ini.insi_faddr.ina_46.i46a_addr4)
            } else if ini.insi_vflag & UInt8(INI_IPV6) != 0 {
                address = IPAddress(v6: ini.insi_faddr.ina_6)
            } else {
                continue
            }
            if !address.isUnspecified { result.insert(address) }
        }
        return result
    }

    /// Every address `host` resolves to (A and AAAA; mDNS for `.local`). Blocks while resolving:
    /// call it off the main thread.
    public static func resolve(host: String) -> [IPAddress] {
        if let literal = IPAddress(host) { return [literal] }
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &list) == 0, let first = list else { return [] }
        defer { freeaddrinfo(first) }
        var seen = Set<IPAddress>()
        var ordered: [IPAddress] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let ai = cursor {
            if let sa = ai.pointee.ai_addr, let a = IPAddress(sockaddr: sa), seen.insert(a).inserted { ordered.append(a) }
            cursor = ai.pointee.ai_next
        }
        return ordered
    }
}

// TCP states from <netinet/tcp_fsm.h> as reported in `tcp_sockinfo.tcpsi_state`.
private let TSI_S_CLOSED: Int32 = 0
private let TSI_S_LISTEN: Int32 = 1
