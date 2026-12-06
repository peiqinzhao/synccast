import Foundation

/// One AirPlay receiver as discovered over Bonjour (`_raop._tcp`, correlated with `_airplay._tcp`).
public struct AirPlayDevice: Identifiable, Hashable, Sendable {
    /// Stable id: the 12-hex prefix of the `_raop` service name (the receiver's hardware address).
    public let id: String
    /// Part of the service name after '@'.
    public let name: String
    public let hostName: String
    public let port: Int
    /// `_raop._tcp` TXT record.
    public let txt: [String: String]
    /// `am` / `ramach` / `_airplay` `model`.
    public let model: String?
    public let requiresPassword: Bool
    /// Can be driven by the classic RAOP implementation.
    public let supportsClassicRAOP: Bool
    /// Advertises AirPlay 2 features (HomePod, Apple TV, macOS receiver, …).
    public let isAirPlay2: Bool
    /// Can be driven by the AirPlay 2 implementation (HomeKit-style pairing, realtime ALAC
    /// stream). `AirPlaySink` uses it for devices that do not support classic RAOP.
    public let supportsAirPlay2Audio: Bool
    /// What pairing an AirPlay 2 receiver asks for before it accepts audio.
    public let airPlay2Pairing: AirPlay2PairingRequirement
    /// Port of the `_airplay._tcp` service (AirPlay 2 control connection), if advertised.
    public let airplayPort: Int?
    /// Status flags (`sf` / `flags`).
    public let statusFlags: UInt64
    /// Every address mDNS reported for the receiver's host, on every interface: plain IPv4 /
    /// IPv6 strings without scope suffix, de-duplicated, IPv4 first. May be empty briefly after
    /// discovery (address lookups run after the service resolves); see `resolveAddresses()`.
    public let networkAddresses: [String]
    /// Served by this host.
    public let isThisMac: Bool

    // ---- extras ------------------------------------------------------------------------
    /// `_airplay._tcp` TXT record of the same device, if advertised.
    public let airplayTXT: [String: String]
    /// Receiver family used to pick timing constants.
    public let kind: AirPlayReceiverKind
    /// Encryption types from `et` (0 none, 1 RSA/AES, 3 FairPlay, 4 MFi, 5 FairPlay SAPv2.5).
    public let encryptionTypes: [Int]
    /// Codecs from `cn` (0 PCM, 1 ALAC, 2 AAC, 3 AAC-ELD).
    public let codecs: [Int]
    /// 64-bit AirPlay feature flags (`ft` / `features`), 0 if not advertised.
    public let features: UInt64
    /// One-line human-readable classification ("classic RAOP · unencrypted", "AirPlay 2 only (pairing required)").
    public let classification: String

    public init(id: String, name: String, hostName: String, port: Int, txt: [String: String],
                airplayTXT: [String: String] = [:], isThisMac: Bool = false, airplayPort: Int? = nil,
                networkAddresses: [String] = []) {
        self.id = id
        self.name = name
        self.hostName = hostName
        self.port = port
        self.txt = txt
        self.airplayTXT = airplayTXT
        self.isThisMac = isThisMac
        self.airplayPort = airplayPort
        self.networkAddresses = networkAddresses

        let c = Self.classify(txt: txt, airplayTXT: airplayTXT)
        model = c.model
        requiresPassword = c.requiresPassword
        supportsClassicRAOP = c.supportsClassic
        isAirPlay2 = c.isAirPlay2
        kind = c.kind
        encryptionTypes = c.et
        codecs = c.cn
        features = c.features
        classification = c.summary
        supportsAirPlay2Audio = c.supportsAirPlay2
        airPlay2Pairing = c.pairing
        statusFlags = c.flags
    }

    /// Port for the AirPlay 2 control connection: the `_airplay._tcp` port, else the RAOP one.
    public var airPlay2ControlPort: Int { airplayPort ?? port }

    /// Lowest `requiredDelay` the sender supports for this receiver (SyncCast Satellite 0.10 s,
    /// everything else 0.25 s — see `AirPlayLatency`); nil when this build cannot play to it.
    /// A connected `AirPlaySink` may raise it further (`AirPlaySink.minimumRequiredDelay`, e.g.
    /// from the receiver's stated arrival-to-render latency).
    public var minimumRequiredDelay: Double? {
        guard supportsClassicRAOP || supportsAirPlay2Audio else { return nil }
        return AirPlayLatency.floor(kind: kind, airPlay2: !supportsClassicRAOP)
    }

    /// Suggested `requiredDelay` for this receiver over `path` (nil: path unknown, treated as
    /// wireless); nil when this build cannot play to it.
    public func recommendedRequiredDelay(path: AirPlayNetworkPath? = nil) -> Double? {
        guard supportsClassicRAOP || supportsAirPlay2Audio else { return nil }
        return AirPlayLatency.recommended(kind: kind, airPlay2: !supportsClassicRAOP, path: path)
    }

    /// `networkAddresses` plus whatever resolving `hostName` returns now (getaddrinfo over mDNS;
    /// blocks up to a few seconds — call off the main thread). Same format and order rules.
    public func resolveAddresses() -> [String] {
        var out = networkAddresses
        if let resolved = try? SocketAddress.resolve(host: hostName, port: port) {
            for a in resolved.map(\.ipString) where a != "?" && !out.contains(a) { out.append(a) }
        }
        return out.filter { !$0.contains(":") } + out.filter { $0.contains(":") }
    }

    /// A receiver given by address only (no Bonjour data): assumed to be a plain classic receiver.
    public static func manual(host: String, port: Int = 5000, name: String? = nil) -> AirPlayDevice {
        let id = "MANUAL-\(host):\(port)"
        return AirPlayDevice(id: id, name: name ?? host, hostName: host, port: port,
                             txt: ["et": "0", "cn": "0,1", "txtvers": "1"])
    }

    /// UI subtitle, e.g. "AirPlay · AirPort Express" or "AirPlay 2 · HomePod".
    public var detail: String {
        let proto = supportsClassicRAOP ? "AirPlay" : "AirPlay 2"
        let what: String
        switch kind {
        case .airportExpress: what = "AirPort Express"
        case .appleTV: what = "Apple TV"
        case .homePod: what = "HomePod"
        case .macReceiver: what = "Mac"
        case .shairportSync: what = "Shairport Sync"
        case .syncCastSatellite: what = "SyncCast Satellite"
        case .afsReceiver, .unknown: what = model ?? ""
        }
        return what.isEmpty ? proto : "\(proto) · \(what)"
    }

    // MARK: - Classification

    struct Classification {
        var model: String?
        var requiresPassword: Bool
        var supportsClassic: Bool
        var isAirPlay2: Bool
        var kind: AirPlayReceiverKind
        var et: [Int]
        var cn: [Int]
        var features: UInt64
        var summary: String
        var supportsAirPlay2 = false
        var pairing = AirPlay2PairingRequirement.none
        var flags: UInt64 = 0
    }

    static func parseIntList(_ s: String?) -> [Int] {
        guard let s else { return [] }
        return s.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    }

    /// "0x4A7FCFD5,0x38174FDE" → low | high << 32; also accepts a single hex/decimal value.
    static func parseFeatures(_ s: String?) -> UInt64 {
        guard let s, !s.isEmpty else { return 0 }
        func num(_ t: Substring) -> UInt64 {
            let x = t.trimmingCharacters(in: .whitespaces)
            if x.lowercased().hasPrefix("0x") { return UInt64(x.dropFirst(2), radix: 16) ?? 0 }
            return UInt64(x) ?? 0
        }
        let parts = s.split(separator: ",")
        if parts.count >= 2 { return num(parts[0]) | (num(parts[1]) << 32) }
        return num(parts[0])
    }

    static func parseFlags(_ s: String?) -> UInt64 {
        guard let s else { return 0 }
        if s.lowercased().hasPrefix("0x") { return UInt64(s.dropFirst(2), radix: 16) ?? 0 }
        return UInt64(s) ?? 0
    }

    static func classify(txt: [String: String], airplayTXT: [String: String]) -> Classification {
        let et = parseIntList(txt["et"])
        let cn = parseIntList(txt["cn"])
        let features = parseFeatures(txt["ft"] ?? airplayTXT["features"])
        let flags = parseFlags(txt["sf"] ?? airplayTXT["flags"])
        let model = txt["am"] ?? txt["ramach"] ?? airplayTXT["model"] ?? txt["model"]

        let f = AirPlayFeatures(rawValue: features)
        let hasPK = txt["pk"] != nil || airplayTXT["pk"] != nil
        let hapPairing = f.contains(.coreUtilsPairingAndEncryption) || f.contains(.homeKitPairingAndAccessControl)
            || f.contains(.systemPairing)
        let isAirPlay2 = f.contains(.bufferedAudio) || hapPairing || hasPK

        // Status flags: 0x8 PIN required, 0x80 password required, 0x200 one-time pairing required.
        let requiresPassword = txt["pw"]?.lowercased() == "true" || flags & 0x80 != 0
        let pinRequired = flags & 0x8 != 0 || flags & 0x200 != 0

        let etAllowsClassic = et.isEmpty || et.contains(0) || et.contains(1)
        let alacOK = cn.isEmpty || cn.contains(1)
        // AirPlay 2 devices list et=0 too, but Apple's (HomePod, Apple TV, macOS) require HAP
        // pairing for audio. Those that still advertise the RSA scheme (et=1) — AirPort Express
        // with AirPlay 2 firmware, many third-party receivers — still accept classic RAOP.
        let supportsClassic = etAllowsClassic && alacOK && !pinRequired && (!isAirPlay2 || et.contains(1))
        let supportsAirPlay2 = isAirPlay2 && (hapPairing || hasPK) && alacOK
        let pairing: AirPlay2PairingRequirement
        // `act` (access control type) 2 = "Allow AirPlay for: Current User" on a Mac (pyatv's
        // reading; matches what the MacBook Air here does: 403 to transient pairing and to
        // /pair-pin-start) — only devices signed in to the owner's Apple Account get in.
        let accessType = Int(airplayTXT["act"] ?? txt["act"] ?? "")
        if !supportsAirPlay2 { pairing = .none }
        else if accessType == 2 { pairing = .ownerAccountOnly }
        else if pinRequired { pairing = .onScreenCode }
        else if requiresPassword { pairing = .password }
        else { pairing = .transient }

        let m = (model ?? "").lowercased()
        let kind: AirPlayReceiverKind
        if txt["rast"] == "afs" { kind = .afsReceiver }
        else if m.hasPrefix("shairportsync") || m.contains("shairport") { kind = .shairportSync }
        else if m.hasPrefix("synccast") { kind = .syncCastSatellite }
        else if m.hasPrefix("airport") { kind = .airportExpress }
        else if m.hasPrefix("appletv") { kind = .appleTV }
        else if m.hasPrefix("audioaccessory") { kind = .homePod }
        else if (m.hasPrefix("mac") || m.hasPrefix("imac")) && isAirPlay2 { kind = .macReceiver }
        else { kind = .unknown }

        var summary: String
        if supportsClassic {
            summary = "classic RAOP"
            if et.contains(0) || et.isEmpty { summary += " · unencrypted" } else { summary += " · RSA/AES" }
            if isAirPlay2 { summary += " · also AirPlay 2" }
        } else if supportsAirPlay2 {
            switch pairing {
            case .onScreenCode: summary = "AirPlay 2 · one-time pairing code"
            case .password: summary = "AirPlay 2 · password pairing"
            case .ownerAccountOnly: summary = "AirPlay 2 · owner's Apple Account only (act=2)"
            case .transient, .none: summary = "AirPlay 2 · transient pairing"
            }
            if f.contains(.ptp) { summary += " · PTP" }
        } else if isAirPlay2 {
            summary = "AirPlay 2 only (no usable pairing method)"
        } else if !alacOK {
            summary = "unsupported codecs \(cn)"
        } else {
            summary = "unsupported encryption \(et)"
        }
        if requiresPassword { summary += " · password" }
        return Classification(model: model, requiresPassword: requiresPassword, supportsClassic: supportsClassic,
                              isAirPlay2: isAirPlay2, kind: kind, et: et, cn: cn, features: features, summary: summary,
                              supportsAirPlay2: supportsAirPlay2, pairing: pairing, flags: flags)
    }
}

/// How an AirPlay 2 receiver wants to be paired before it accepts audio (from its status flags).
public enum AirPlay2PairingRequirement: String, Sendable, Hashable {
    /// Not an AirPlay 2 receiver this build can drive.
    case none
    /// No credential: "transient" pair-setup with the fixed setup code.
    case transient
    /// The receiver is password protected: pair-setup with the password.
    case password
    /// One-time pairing: the receiver shows a code on its own screen, the user types it here once.
    case onScreenCode
    /// The receiver only admits devices signed in to its owner's Apple Account (a Mac whose
    /// AirPlay Receiver allows "Current User"); a third-party sender cannot pair.
    case ownerAccountOnly
}

/// AirPlay feature bits (`features` / `ft`) this code looks at. Names follow the public
/// write-ups of the protocol (Emanuele Cozzi's notes, openairplay).
public struct AirPlayFeatures: OptionSet, Sendable, Hashable {
    public let rawValue: UInt64
    public init(rawValue: UInt64) { self.rawValue = rawValue }

    public static let audio = AirPlayFeatures(rawValue: 1 << 9)
    /// FairPlay authentication (`fp-setup`) — never used by SyncCast.
    public static let fairPlayAuthentication = AirPlayFeatures(rawValue: 1 << 14)
    public static let rsaAuthentication = AirPlayFeatures(rawValue: 1 << 23)
    /// MFi authentication — never used by SyncCast.
    public static let mfiAuthentication = AirPlayFeatures(rawValue: 1 << 26)
    public static let legacyPairing = AirPlayFeatures(rawValue: 1 << 27)
    public static let unifiedMediaControl = AirPlayFeatures(rawValue: 1 << 38)
    public static let bufferedAudio = AirPlayFeatures(rawValue: 1 << 40)
    public static let ptp = AirPlayFeatures(rawValue: 1 << 41)
    public static let systemPairing = AirPlayFeatures(rawValue: 1 << 43)
    public static let homeKitPairingAndAccessControl = AirPlayFeatures(rawValue: 1 << 46)
    public static let coreUtilsPairingAndEncryption = AirPlayFeatures(rawValue: 1 << 48)
    public static let unifiedPairSetupAndMFi = AirPlayFeatures(rawValue: 1 << 51)
    public static let audioStreamConnectionSetup = AirPlayFeatures(rawValue: 1 << 59)
}
