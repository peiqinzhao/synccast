import Foundation

/// Wire-protocol constants shared by the server, the native client and the web remote.
///
///     GET  /                      web remote shell (no credential)
///     GET  /manifest.webmanifest, /apple-touch-icon.png, /icon.svg   (no credential)
///     POST /api/pair              {"code":"123456"} or {"ticket":"…"}, optional "name" → {"token":…}
///     GET  /api/state             RemoteState
///     POST /api/command           RemoteCommand → {"ok":true}
///     GET  /api/events[?levels=1] text/event-stream: `state`, `levels`, `revoked` events
///     POST /api/unpair            revokes the presented token
///
/// Every `/api/*` route except `/api/pair` needs `Authorization: Bearer <token>`.
public enum ControlProtocol {
    public static let version = 1
    /// Bonjour service type (declared in the apps' `NSBonjourServices`).
    public static let serviceType = "_synccast._tcp"

    /// TXT record keys.
    public enum TXT {
        public static let protocolVersion = "v"
        public static let senderID = "id"
        public static let model = "model"
    }

    public enum Path {
        public static let page = "/"
        public static let manifest = "/manifest.webmanifest"
        public static let touchIcon = "/apple-touch-icon.png"
        public static let iconSVG = "/icon.svg"
        public static let pair = "/api/pair"
        public static let state = "/api/state"
        public static let command = "/api/command"
        public static let events = "/api/events"
        public static let unpair = "/api/unpair"
    }

    /// SSE event names.
    public enum Event {
        public static let state = "state"
        public static let levels = "levels"
        public static let revoked = "revoked"
    }

    /// Machine-readable `error` values in JSON error bodies (`{"error":"…","message":"…"}`).
    public enum ErrorCode {
        public static let unauthorized = "unauthorized"
        public static let invalidCode = "invalid_code"
        public static let pairingLocked = "pairing_locked"
        public static let pairingClosed = "pairing_closed"
        public static let badRequest = "bad_request"
        public static let unknownCommand = "unknown_command"
        public static let unknownSpeaker = "unknown_speaker"
        public static let unsupported = "unsupported"
        public static let notFound = "not_found"
        public static let methodNotAllowed = "method_not_allowed"
        public static let tooManyStreams = "too_many_streams"
        public static let forbidden = "forbidden"
        public static let unavailable = "unavailable"
    }
}

/// `POST /api/pair` request body.
struct PairRequest: Codable {
    var code: String?
    var ticket: String?
    var name: String?
}

/// `POST /api/pair` success body.
public struct PairResponse: Codable, Sendable {
    public var token: String
    public var senderID: String
    public var senderName: String
    public var protocolVersion: Int
}

/// JSON error body.
public struct ControlErrorBody: Codable, Sendable {
    public var error: String
    public var message: String
    /// Seconds until pairing may be retried (with `pairing_locked`).
    public var retryAfter: Int?
}

enum ControlJSON {
    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()

    static func encode<T: Encodable>(_ value: T) -> Data {
        // The model contains only strings, numbers and bools: encoding cannot fail.
        (try? encoder.encode(value)) ?? Data("{}".utf8)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try JSONDecoder().decode(type, from: data)
    }
}
