import dnssd
import Darwin
import Foundation
import SyncCastCore

/// Bonjour discovery of AirPlay receivers: browses `_raop._tcp` (the classic audio service) and
/// `_airplay._tcp` (names / features of AirPlay 2 devices), resolves host, port and TXT records
/// over mDNS only (no connections are made), and classifies each device. While a service is
/// present its TXT and SRV records are watched with long-lived queries (a resolve answers once
/// and does not report later changes), so a receiver changing its settings — TXT, port, host —
/// updates the device and fires `onChange`.
public final class AirPlayBrowser {
    /// Current devices, sorted by name. Updated on the main queue.
    public private(set) var devices: [AirPlayDevice] = []
    /// Invoked on the main queue after `devices` changed.
    public var onChange: (([AirPlayDevice]) -> Void)?

    private let queue = DispatchQueue(label: "synccast.airplay.browser")

    // State below is confined to `queue`.
    private var browseRefs: [DNSServiceRef] = []
    private var raop: [String: ServiceRecord] = [:]      // key: instance name
    private var airplay: [String: ServiceRecord] = [:]   // key: instance name
    /// Initial resolve per present service (key: `resolverKey`; its ref is released after the
    /// first answer, the entry stays as "being followed").
    private var resolvers: [String: Resolver] = [:]
    /// Long-lived TXT and SRV queries per present service (key: `resolverKey` + "|txt" / "|srv").
    private var queries: [String: RecordQuery] = [:]
    /// Addresses of each resolved host (key: lower-cased host name), on every interface.
    private var hostAddresses: [String: [String]] = [:]
    private var addressLookups: [String: AddressLookup] = [:]
    private var running = false
    private let localHardwareAddresses = Net.localHardwareAddresses()
    private let localHostName = Net.localBonjourHostName()?.lowercased()
    private let loopbackIndex = if_nametoindex("lo0")

    fileprivate struct ServiceRecord {
        var name: String
        var type: String
        var domain: String
        var interfaces: Set<UInt32> = []
        var hostName: String?
        var port: Int?
        var txt: [String: String] = [:]
    }

    private static func resolverKey(_ isRAOP: Bool, _ name: String) -> String { (isRAOP ? "raop|" : "airplay|") + name }

    /// DNSService references currently held (browses, resolves, address lookups) — tests.
    var openServiceRefs: Int {
        queue.sync {
            browseRefs.count + resolvers.values.filter { $0.ref != nil }.count + queries.values.filter { $0.ref != nil }.count
                + addressLookups.values.filter { $0.ref != nil }.count
        }
    }

    /// Services currently followed whose instance name contains `fragment` — tests.
    func followedServices(matching fragment: String) -> Int {
        queue.sync { resolvers.keys.filter { $0.contains(fragment) }.count + queries.keys.filter { $0.contains(fragment) }.count }
    }

    public init() {}

    deinit {
        let refs = browseRefs
        let resolverRefs = resolvers.values.compactMap(\.ref) + queries.values.compactMap(\.ref)
        for r in refs { DNSServiceRefDeallocate(r) }
        for r in resolverRefs { DNSServiceRefDeallocate(r) }
        for l in addressLookups.values { if let r = l.ref { DNSServiceRefDeallocate(r) } }
    }

    public func start() {
        queue.async { [self] in
            guard !running else { return }
            running = true
            for type in ["_raop._tcp", "_airplay._tcp"] {
                var ref: DNSServiceRef?
                let err = DNSServiceBrowse(&ref, 0, 0, type, nil, browseCallback,
                                           Unmanaged.passUnretained(self).toOpaque())
                if err == kDNSServiceErr_NoError, let ref {
                    DNSServiceSetDispatchQueue(ref, queue)
                    browseRefs.append(ref)
                } else {
                    Log.error("airplay", "DNSServiceBrowse(\(type)) failed: \(err)")
                }
            }
        }
    }

    public func stop() {
        queue.sync {
            guard running else { return }
            running = false
            for r in browseRefs { DNSServiceRefDeallocate(r) }
            browseRefs.removeAll()
            for res in resolvers.values { if let r = res.ref { DNSServiceRefDeallocate(r) }; res.ref = nil }
            resolvers.removeAll()
            for q in queries.values { if let r = q.ref { DNSServiceRefDeallocate(r) }; q.ref = nil }
            queries.removeAll()
            for l in addressLookups.values { if let r = l.ref { DNSServiceRefDeallocate(r) }; l.ref = nil }
            addressLookups.removeAll()
            hostAddresses.removeAll()
            raop.removeAll()
            airplay.removeAll()
        }
        DispatchQueue.main.async { [self] in
            devices = []
            onChange?([])
        }
    }

    // MARK: - Callbacks (on `queue`)

    fileprivate func handleBrowse(flags: DNSServiceFlags, interface: UInt32, error: DNSServiceErrorType,
                                  name: String, type: String, domain: String) {
        guard running, error == kDNSServiceErr_NoError else { return }
        let isRAOP = type.lowercased().hasPrefix("_raop")
        let add = flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0
        let key = Self.resolverKey(isRAOP, name)
        var table = isRAOP ? raop : airplay
        if add {
            var rec = table[name] ?? ServiceRecord(name: name, type: type, domain: domain)
            rec.interfaces.insert(interface)
            table[name] = rec
            if resolvers[key] == nil {
                startResolve(name: name, type: type, domain: domain, interface: interface, isRAOP: isRAOP)
            }
        } else if var rec = table[name] {
            rec.interfaces.remove(interface)
            if rec.interfaces.isEmpty {
                table[name] = nil
                stopResolver(key)
            } else {
                table[name] = rec
                // Still present elsewhere: keep following it on an interface that remains.
                if let r = resolvers[key], r.interface == interface, let other = rec.interfaces.first {
                    stopResolver(key)
                    startResolve(name: name, type: type, domain: domain, interface: other, isRAOP: isRAOP)
                }
            }
        }
        if isRAOP { raop = table } else { airplay = table }
        if !add { pruneAddressLookups() }
        if flags & DNSServiceFlags(kDNSServiceFlagsMoreComing) == 0 { publish() }
    }

    private func startResolve(name: String, type: String, domain: String, interface: UInt32, isRAOP: Bool) {
        let resolver = Resolver(browser: self, name: name, isRAOP: isRAOP, interface: interface)
        var ref: DNSServiceRef?
        let err = DNSServiceResolve(&ref, 0, interface, name, type, domain, resolveCallback,
                                    Unmanaged.passUnretained(resolver).toOpaque())
        guard err == kDNSServiceErr_NoError, let ref else {
            Log.warn("airplay", "DNSServiceResolve(\(name)) failed: \(err)")
            return
        }
        resolver.ref = ref
        let key = Self.resolverKey(isRAOP, name)
        resolvers[key] = resolver
        DNSServiceSetDispatchQueue(ref, queue)
        var full = [CChar](repeating: 0, count: 1009)   // kDNSServiceMaxDomainName
        guard DNSServiceConstructFullName(&full, name, type, domain) == kDNSServiceErr_NoError else { return }
        for (suffix, rrtype) in [("|txt", kDNSServiceType_TXT), ("|srv", kDNSServiceType_SRV)] {
            let q = RecordQuery(browser: self, name: name, isRAOP: isRAOP, rrtype: UInt16(rrtype))
            var qref: DNSServiceRef?
            let qerr = DNSServiceQueryRecord(&qref, 0, interface, full, UInt16(rrtype), UInt16(kDNSServiceClass_IN), recordCallback,
                                             Unmanaged.passUnretained(q).toOpaque())
            guard qerr == kDNSServiceErr_NoError, let qref else {
                Log.warn("airplay", "DNSServiceQueryRecord(\(name), \(rrtype)) failed: \(qerr)")
                continue
            }
            q.ref = qref
            queries[key + suffix] = q
            DNSServiceSetDispatchQueue(qref, queue)
        }
    }

    private func stopResolver(_ key: String) {
        if let r = resolvers.removeValue(forKey: key) {
            if let ref = r.ref { DNSServiceRefDeallocate(ref) }
            r.ref = nil
        }
        for suffix in ["|txt", "|srv"] {
            guard let q = queries.removeValue(forKey: key + suffix) else { continue }
            if let ref = q.ref { DNSServiceRefDeallocate(ref) }
            q.ref = nil
        }
    }

    /// The resolve's (first) answer; later changes arrive through `handleRecord`.
    fileprivate func handleResolve(_ resolver: Resolver, error: DNSServiceErrorType, host: String, port: UInt16,
                                   txt: [String: String]) {
        guard running, error == kDNSServiceErr_NoError,
              resolvers[Self.resolverKey(resolver.isRAOP, resolver.name)] === resolver else { return }
        if let ref = resolver.ref {
            DNSServiceRefDeallocate(ref)
            resolver.ref = nil
        }
        update(name: resolver.name, isRAOP: resolver.isRAOP, host: host, port: Int(port), txt: txt)
    }

    /// A TXT or SRV record answer from the long-lived queries (added records only: an update is
    /// a removal of the old record plus an addition of the new one).
    fileprivate func handleRecord(_ q: RecordQuery, flags: DNSServiceFlags, error: DNSServiceErrorType, rdata: [UInt8]) {
        let key = Self.resolverKey(q.isRAOP, q.name) + (q.rrtype == UInt16(kDNSServiceType_TXT) ? "|txt" : "|srv")
        guard running, error == kDNSServiceErr_NoError, queries[key] === q,
              flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0 else { return }
        guard let rec = q.isRAOP ? raop[q.name] : airplay[q.name], let host = rec.hostName, let port = rec.port else { return }
        if q.rrtype == UInt16(kDNSServiceType_TXT) {
            let txt = rdata.withUnsafeBytes { Self.parseTXT($0) }
            update(name: q.name, isRAOP: q.isRAOP, host: host, port: port, txt: txt)
        } else if rdata.count > 7, let target = Self.parseDNSName(Array(rdata[6...])) {
            update(name: q.name, isRAOP: q.isRAOP, host: target, port: Int(UInt16(rdata[4]) << 8 | UInt16(rdata[5])), txt: rec.txt)
        }
    }

    /// Uncompressed wire-format name ("\u{5}Mac-a\u{5}local\0") → "Mac-a.local.".
    static func parseDNSName(_ b: [UInt8]) -> String? {
        var labels: [String] = []
        var i = 0
        while i < b.count {
            let n = Int(b[i])
            if n == 0 { return labels.isEmpty ? nil : labels.joined(separator: ".") + "." }
            guard n < 64, i + 1 + n <= b.count else { return nil }
            labels.append(String(decoding: b[(i + 1)..<(i + 1 + n)], as: UTF8.self))
            i += 1 + n
        }
        return nil
    }

    private func update(name: String, isRAOP: Bool, host: String, port: Int, txt: [String: String]) {
        startAddressLookup(host: host)
        guard var rec = isRAOP ? raop[name] : airplay[name] else { return }
        if rec.hostName == host && rec.port == port && rec.txt == txt { return }
        if rec.hostName != nil {
            let keys = Set(txt.keys).union(rec.txt.keys).sorted().filter { txt[$0] != rec.txt[$0] }
            let diff = keys.map { "\($0): \(rec.txt[$0] ?? "–") → \(txt[$0] ?? "–")" }
            Log.info("airplay", "\(name) (\(isRAOP ? "_raop" : "_airplay")) advertisement changed: " + diff.joined(separator: ", ")
                     + (rec.port != port ? " port \(rec.port ?? 0) → \(port)" : "") + (rec.hostName != host ? " host → \(host)" : ""))
        }
        rec.hostName = host; rec.port = port; rec.txt = txt
        if isRAOP { raop[name] = rec } else { airplay[name] = rec }
        pruneAddressLookups()
        publish()
    }

    /// Stops address lookups for hosts no present service uses any more.
    private func pruneAddressLookups() {
        let hosts = Set((Array(raop.values) + Array(airplay.values)).compactMap { $0.hostName?.lowercased() })
        for (host, lookup) in addressLookups where !hosts.contains(host) {
            if let r = lookup.ref { DNSServiceRefDeallocate(r) }
            lookup.ref = nil
            addressLookups[host] = nil
            hostAddresses[host] = nil
        }
    }

    /// Follows every address of `host` on every interface (mDNS only; kept running while
    /// browsing, so interfaces coming and going are reflected).
    private func startAddressLookup(host: String) {
        let key = host.lowercased()
        guard addressLookups[key] == nil, !host.isEmpty else { return }
        let lookup = AddressLookup(browser: self, host: key)
        var ref: DNSServiceRef?
        let err = DNSServiceGetAddrInfo(&ref, 0, 0, DNSServiceProtocol(kDNSServiceProtocol_IPv4 | kDNSServiceProtocol_IPv6),
                                        host, addressCallback, Unmanaged.passUnretained(lookup).toOpaque())
        guard err == kDNSServiceErr_NoError, let ref else {
            Log.warn("airplay", "DNSServiceGetAddrInfo(\(host)) failed: \(err)")
            return
        }
        lookup.ref = ref
        addressLookups[key] = lookup
        DNSServiceSetDispatchQueue(ref, queue)
    }

    fileprivate func handleAddress(_ lookup: AddressLookup, flags: DNSServiceFlags, error: DNSServiceErrorType, address: String?) {
        guard running, error == kDNSServiceErr_NoError, let address, addressLookups[lookup.host] === lookup else { return }
        var list = hostAddresses[lookup.host] ?? []
        if flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0 {
            if !list.contains(address) { list.append(address) }
        } else {
            list.removeAll { $0 == address }
        }
        // IPv4 first, then IPv6; arrival order otherwise.
        hostAddresses[lookup.host] = list.filter { !$0.contains(":") } + list.filter { $0.contains(":") }
        if flags & DNSServiceFlags(kDNSServiceFlagsMoreComing) == 0 { publish() }
    }

    private func publish() {
        // Correlate _airplay records by hardware address (deviceid=AA:BB:…) with _raop ids.
        // One record per service instance whatever the number of interfaces it was seen on
        // (a multi-homed Mac sees a wired + Wi-Fi receiver twice): records are keyed by name.
        var airplayByID: [String: ServiceRecord] = [:]
        for rec in airplay.values {
            if let did = rec.txt["deviceid"] {
                airplayByID[did.replacingOccurrences(of: ":", with: "").uppercased()] = rec
            }
        }
        var list: [AirPlayDevice] = []
        for rec in raop.values {
            guard let host = rec.hostName, let port = rec.port else { continue }
            let parts = rec.name.split(separator: "@", maxSplits: 1)
            let id = parts.count == 2 ? String(parts[0]).uppercased() : rec.name
            let displayName = parts.count == 2 ? String(parts[1]) : rec.name
            let thisMac = localHardwareAddresses.contains(id)
                || (localHostName != nil && host.lowercased() == localHostName)
                || rec.interfaces.contains(loopbackIndex)
                || rec.interfaces.contains(UInt32(truncatingIfNeeded: kDNSServiceInterfaceIndexLocalOnly))
            let ap = airplayByID[id]
            var addresses = hostAddresses[host.lowercased()] ?? []
            if let apHost = ap?.hostName?.lowercased(), apHost != host.lowercased() {
                for a in hostAddresses[apHost] ?? [] where !addresses.contains(a) { addresses.append(a) }
            }
            list.append(AirPlayDevice(id: id, name: displayName, hostName: host, port: port, txt: rec.txt,
                                      airplayTXT: ap?.txt ?? [:], isThisMac: thisMac, airplayPort: ap?.port,
                                      networkAddresses: addresses))
        }
        list.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        DispatchQueue.main.async { [self] in
            guard list != devices else { return }
            devices = list
            onChange?(list)
        }
    }

    /// Parses a DNS TXT record (length-prefixed "key=value" strings).
    static func parseTXT(_ bytes: UnsafeRawBufferPointer) -> [String: String] {
        var out: [String: String] = [:]
        var i = 0
        while i < bytes.count {
            let len = Int(bytes[i]); i += 1
            guard len > 0, i + len <= bytes.count else { i += len; continue }
            let entry = String(decoding: bytes[i..<(i + len)], as: UTF8.self)
            i += len
            if let eq = entry.firstIndex(of: "=") {
                out[String(entry[..<eq]).lowercased()] = String(entry[entry.index(after: eq)...])
            } else {
                out[entry.lowercased()] = ""
            }
        }
        return out
    }
}

fileprivate final class RecordQuery {
    weak var browser: AirPlayBrowser?
    let name: String
    let isRAOP: Bool
    let rrtype: UInt16
    var ref: DNSServiceRef?
    init(browser: AirPlayBrowser, name: String, isRAOP: Bool, rrtype: UInt16) {
        self.browser = browser; self.name = name; self.isRAOP = isRAOP; self.rrtype = rrtype
    }
}

private func recordCallback(_ ref: DNSServiceRef?, _ flags: DNSServiceFlags, _ interface: UInt32, _ error: DNSServiceErrorType,
                            _ fullName: UnsafePointer<CChar>?, _ rrtype: UInt16, _ rrclass: UInt16, _ rdlen: UInt16,
                            _ rdata: UnsafeRawPointer?, _ ttl: UInt32, _ context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    let q = Unmanaged<RecordQuery>.fromOpaque(context).takeUnretainedValue()
    let bytes = rdata.map { Array(UnsafeRawBufferPointer(start: $0, count: Int(rdlen))) } ?? []
    q.browser?.handleRecord(q, flags: flags, error: error, rdata: bytes)
}

fileprivate final class AddressLookup {
    weak var browser: AirPlayBrowser?
    let host: String
    var ref: DNSServiceRef?
    init(browser: AirPlayBrowser, host: String) {
        self.browser = browser; self.host = host
    }
}

private func addressCallback(_ ref: DNSServiceRef?, _ flags: DNSServiceFlags, _ interface: UInt32, _ error: DNSServiceErrorType,
                             _ host: UnsafePointer<CChar>?, _ address: UnsafePointer<sockaddr>?, _ ttl: UInt32,
                             _ context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    let lookup = Unmanaged<AddressLookup>.fromOpaque(context).takeUnretainedValue()
    let text = address.flatMap { SocketAddress(pointer: $0) }.map(\.ipString)
    lookup.browser?.handleAddress(lookup, flags: flags, error: error, address: text == "?" ? nil : text)
}

fileprivate final class Resolver {
    weak var browser: AirPlayBrowser?
    let name: String
    let isRAOP: Bool
    let interface: UInt32
    var ref: DNSServiceRef?
    init(browser: AirPlayBrowser, name: String, isRAOP: Bool, interface: UInt32) {
        self.browser = browser; self.name = name; self.isRAOP = isRAOP; self.interface = interface
    }
}

private func browseCallback(_ ref: DNSServiceRef?, _ flags: DNSServiceFlags, _ interface: UInt32,
                            _ error: DNSServiceErrorType, _ name: UnsafePointer<CChar>?,
                            _ type: UnsafePointer<CChar>?, _ domain: UnsafePointer<CChar>?,
                            _ context: UnsafeMutableRawPointer?) {
    guard let context, let name, let type, let domain else { return }
    let browser = Unmanaged<AirPlayBrowser>.fromOpaque(context).takeUnretainedValue()
    browser.handleBrowse(flags: flags, interface: interface, error: error, name: String(cString: name),
                         type: String(cString: type), domain: String(cString: domain))
}

private func resolveCallback(_ ref: DNSServiceRef?, _ flags: DNSServiceFlags, _ interface: UInt32,
                             _ error: DNSServiceErrorType, _ fullName: UnsafePointer<CChar>?,
                             _ host: UnsafePointer<CChar>?, _ port: UInt16, _ txtLen: UInt16,
                             _ txt: UnsafePointer<UInt8>?, _ context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    let resolver = Unmanaged<Resolver>.fromOpaque(context).takeUnretainedValue()
    let hostName = host.map { String(cString: $0) } ?? ""
    let record: [String: String]
    if let txt, txtLen > 0 {
        record = AirPlayBrowser.parseTXT(UnsafeRawBufferPointer(start: txt, count: Int(txtLen)))
    } else {
        record = [:]
    }
    resolver.browser?.handleResolve(resolver, error: error, host: hostName, port: UInt16(bigEndian: port), txt: record)
}
