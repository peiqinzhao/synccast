import Darwin
import Foundation
import SystemConfiguration

/// Addresses a phone on the LAN can use to reach this Mac.
enum HostInfo {
    /// Bonjour host name, e.g. `Mac-mini.local` (resolvable by Apple devices, most desktops and
    /// recent Android versions).
    static func localHostName() -> String? {
        guard let name = SCDynamicStoreCopyLocalHostName(nil) as String?, !name.isEmpty else { return nil }
        return name + ".local"
    }

    /// Non-loopback IPv4 addresses of interfaces that are up (Wi-Fi/Ethernet first).
    static func ipv4Addresses() -> [String] {
        var result: [(name: String, addr: String)] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let p = cursor {
            defer { cursor = p.pointee.ifa_next }
            let flags = Int32(p.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_RUNNING) != 0, (flags & IFF_LOOPBACK) == 0,
                  let sa = p.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: p.pointee.ifa_name)
            // Skip tunnels / link-local helper interfaces nobody on the LAN can reach.
            guard name.hasPrefix("en") || name.hasPrefix("bridge") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let addr = String(cString: host)
                if !addr.hasPrefix("169.254.") { result.append((name, addr)) }
            }
        }
        return result.sorted { $0.name < $1.name }.map { $0.addr }
    }

    /// `Host` header check (DNS-rebinding defence): IP literals, `localhost`, `*.local` and the
    /// configured extra names are accepted.
    static func isAllowedHost(_ hostHeader: String, extra: [String]) -> Bool {
        var host = hostHeader.lowercased()
        if host.hasPrefix("[") {
            guard let close = host.firstIndex(of: "]") else { return false }
            var literal = String(host[host.index(after: host.startIndex)..<close])
            if let zone = literal.firstIndex(of: "%") { literal = String(literal[..<zone]) }
            let rest = host[host.index(after: close)...]
            guard rest.isEmpty || (rest.first == ":" && rest.dropFirst().allSatisfy(\.isNumber) && rest.count > 1) else { return false }
            var addr6 = in6_addr()
            return inet_pton(AF_INET6, literal, &addr6) == 1
        }
        if let colon = host.lastIndex(of: ":") {
            let port = host[host.index(after: colon)...]
            guard !port.isEmpty, port.allSatisfy(\.isNumber) else { return false }
            host = String(host[..<colon])
        }
        if host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty, host.utf8.count <= 253 else { return false }
        var addr4 = in_addr()
        if inet_pton(AF_INET, host, &addr4) == 1 { return true }
        if host == "localhost" { return true }
        if host.hasSuffix(".local"), host.utf8.allSatisfy({ isHostByte($0) }) { return true }
        return extra.contains { $0.lowercased() == host }
    }

    private static func isHostByte(_ b: UInt8) -> Bool {
        (b >= 48 && b <= 57) || (b >= 97 && b <= 122) || b == 45 || b == 46
    }
}
