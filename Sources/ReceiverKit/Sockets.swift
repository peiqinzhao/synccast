import Darwin
import Foundation
import SyncCastCore

enum SocketError: Error, CustomStringConvertible {
    case system(String, Int32)
    case address(String)

    var description: String {
        switch self {
        case .system(let what, let err): return "\(what): \(String(cString: strerror(err)))"
        case .address(let s): return "bad address \(s)"
        }
    }
}

/// A sockaddr_in / sockaddr_in6 value.
struct SocketAddress: CustomStringConvertible {
    var storage = sockaddr_storage()
    var length: socklen_t = 0

    init() {}

    init(storage: sockaddr_storage, length: socklen_t) {
        self.storage = storage
        self.length = length
    }

    var family: Int32 { Int32(storage.ss_family) }

    var port: UInt16 {
        get {
            withUnsafeBytes(of: storage) { raw in
                switch family {
                case AF_INET: return UInt16(bigEndian: raw.load(as: sockaddr_in.self).sin_port)
                case AF_INET6: return UInt16(bigEndian: raw.load(as: sockaddr_in6.self).sin6_port)
                default: return 0
                }
            }
        }
        set {
            let fam = family
            withUnsafeMutableBytes(of: &storage) { raw in
                switch fam {
                case AF_INET:
                    var a = raw.load(as: sockaddr_in.self); a.sin_port = newValue.bigEndian
                    raw.storeBytes(of: a, as: sockaddr_in.self)
                case AF_INET6:
                    var a = raw.load(as: sockaddr_in6.self); a.sin6_port = newValue.bigEndian
                    raw.storeBytes(of: a, as: sockaddr_in6.self)
                default: break
                }
            }
        }
    }

    /// IPv4-mapped IPv6 addresses (::ffff:a.b.c.d from a dual-stack listener) become plain IPv4.
    func unmapped() -> SocketAddress {
        guard family == AF_INET6 else { return self }
        let a6 = withUnsafeBytes(of: storage) { $0.load(as: sockaddr_in6.self) }
        let b = withUnsafeBytes(of: a6.sin6_addr) { Array($0) }
        guard b[0..<10].allSatisfy({ $0 == 0 }), b[10] == 0xFF, b[11] == 0xFF else { return self }
        var a4 = sockaddr_in()
        a4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a4.sin_family = sa_family_t(AF_INET)
        a4.sin_port = a6.sin6_port
        withUnsafeMutableBytes(of: &a4.sin_addr) { $0.copyBytes(from: b[12..<16]) }
        var out = SocketAddress()
        withUnsafeMutableBytes(of: &out.storage) { $0.storeBytes(of: a4, as: sockaddr_in.self) }
        out.length = socklen_t(MemoryLayout<sockaddr_in>.size)
        return out
    }

    /// Raw address bytes (4 for IPv4, 16 for IPv6), used by the Apple-Challenge response.
    var addressBytes: [UInt8] {
        withUnsafeBytes(of: storage) { raw in
            switch family {
            case AF_INET:
                var a = raw.load(as: sockaddr_in.self).sin_addr
                return withUnsafeBytes(of: &a) { Array($0) }
            case AF_INET6:
                var a = raw.load(as: sockaddr_in6.self).sin6_addr
                return withUnsafeBytes(of: &a) { Array($0) }
            default: return []
            }
        }
    }

    var ipString: String {
        var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        var copy = storage
        let len = length
        let rc = withUnsafePointer(to: &copy) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getnameinfo($0, len, &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST)
            }
        }
        return rc == 0 ? String(cString: buf) : "?"
    }

    var description: String {
        family == AF_INET6 ? "[\(ipString)]:\(port)" : "\(ipString):\(port)"
    }

    func withSockaddr<R>(_ body: (UnsafePointer<sockaddr>, socklen_t) -> R) -> R {
        var copy = storage
        let len = length
        return withUnsafePointer(to: &copy) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, len) }
        }
    }
}

/// Blocking UDP socket with kernel receive timestamps in `mach_absolute_time` ticks
/// (`SO_TIMESTAMP_MONOTONIC`), so timing replies are stamped before any scheduling delay.
final class UDPSocket {
    let fd: Int32
    let family: Int32
    private(set) var localPort: UInt16 = 0
    private let controlBuffer: UnsafeMutableRawPointer
    private let controlCapacity = 256

    init(family: Int32, receiveTimeout: Double = 0.1) throws {
        self.family = family
        fd = socket(family, SOCK_DGRAM, IPPROTO_UDP)
        controlBuffer = .allocate(byteCount: controlCapacity, alignment: 8)
        guard fd >= 0 else { throw SocketError.system("socket", errno) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_TIMESTAMP_MONOTONIC, &one, socklen_t(MemoryLayout<Int32>.size))
        var rcvbuf: Int32 = 1 << 20
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvbuf, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: Int(receiveTimeout), tv_usec: Int32((receiveTimeout - floor(receiveTimeout)) * 1e6))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        // DSCP EF: Wi-Fi WMM maps it to the voice queue (less queueing jitter for timing packets).
        var tos: Int32 = 0xB8
        if family == AF_INET6 {
            setsockopt(fd, IPPROTO_IPV6, IPV6_TCLASS, &tos, socklen_t(MemoryLayout<Int32>.size))
        } else {
            setsockopt(fd, IPPROTO_IP, IP_TOS, &tos, socklen_t(MemoryLayout<Int32>.size))
        }

        var rc: Int32
        if family == AF_INET6 {
            var zero: Int32 = 0
            setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &zero, socklen_t(MemoryLayout<Int32>.size))
            var a = sockaddr_in6()
            a.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            a.sin6_family = sa_family_t(AF_INET6)
            a.sin6_addr = in6addr_any
            rc = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
        } else {
            var a = sockaddr_in()
            a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            a.sin_family = sa_family_t(AF_INET)
            a.sin_addr.s_addr = INADDR_ANY.bigEndian
            rc = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        }
        guard rc == 0 else {
            let e = errno
            Darwin.close(fd)
            throw SocketError.system("bind", e)
        }
        var ss = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        _ = withUnsafeMutablePointer(to: &ss) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        localPort = SocketAddress(storage: ss, length: len).port
    }

    deinit {
        controlBuffer.deallocate()
    }

    func close() {
        Darwin.close(fd)
    }

    /// Receives one datagram. Returns (bytes, sender, kernel receive time in host seconds) or nil
    /// on timeout/error. The receive time falls back to `HostClock.now()` if no timestamp came.
    func receive(into buffer: UnsafeMutableRawPointer, capacity: Int) -> (count: Int, from: SocketAddress, time: Double)? {
        var from = sockaddr_storage()
        var iov = iovec(iov_base: buffer, iov_len: capacity)
        var msg = msghdr()
        let n: Int = withUnsafeMutablePointer(to: &from) { fromPtr in
            withUnsafeMutablePointer(to: &iov) { iovPtr in
                msg.msg_name = UnsafeMutableRawPointer(fromPtr)
                msg.msg_namelen = socklen_t(MemoryLayout<sockaddr_storage>.size)
                msg.msg_iov = iovPtr
                msg.msg_iovlen = 1
                msg.msg_control = controlBuffer
                msg.msg_controllen = socklen_t(controlCapacity)
                return recvmsg(fd, &msg, 0)
            }
        }
        guard n >= 0 else { return nil }
        var time = 0.0
        // Walk the control messages (CMSG_* macros are not imported into Swift).
        let hdrSize = MemoryLayout<cmsghdr>.size
        var offset = 0
        let total = Int(msg.msg_controllen)
        while offset + hdrSize <= total {
            let hdr = controlBuffer.load(fromByteOffset: offset, as: cmsghdr.self)
            let len = Int(hdr.cmsg_len)
            if len < hdrSize { break }
            if hdr.cmsg_level == SOL_SOCKET, hdr.cmsg_type == SCM_TIMESTAMP_MONOTONIC, len >= hdrSize + 8 {
                let dataOffset = offset + ((hdrSize + 3) & ~3)
                let ticks = controlBuffer.loadUnaligned(fromByteOffset: dataOffset, as: UInt64.self)
                time = HostClock.seconds(ticks)
            }
            offset += (len + 3) & ~3
        }
        if time == 0 { time = HostClock.now() }
        return (n, SocketAddress(storage: from, length: msg.msg_namelen), time)
    }

    @discardableResult
    func send(_ bytes: UnsafeRawPointer, count: Int, to address: SocketAddress) -> Bool {
        let n = address.withSockaddr { sendto(fd, bytes, count, 0, $0, $1) }
        return n == count
    }

    @discardableResult
    func send(_ data: [UInt8], to address: SocketAddress) -> Bool {
        data.withUnsafeBytes { send($0.baseAddress!, count: $0.count, to: address) }
    }
}
