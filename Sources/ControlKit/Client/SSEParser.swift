import Foundation

/// One Server-Sent Event.
public struct SSEEvent: Equatable, Sendable {
    public var event: String
    public var id: String?
    public var data: String
}

/// Incremental `text/event-stream` parser (comments are reported via `commentCount`). Bounded:
/// an event larger than `maxEventBytes` makes `feed` throw.
public struct SSEParser {
    public enum ParseError: Error { case eventTooLarge }

    private var buffer: [UInt8] = []
    public private(set) var commentCount = 0
    public var maxEventBytes = 4 * 1024 * 1024

    public init() {}

    public mutating func feed<S: Sequence>(_ bytes: S) throws -> [SSEEvent] where S.Element == UInt8 {
        buffer.append(contentsOf: bytes)
        var events: [SSEEvent] = []
        var start = 0
        var i = 0
        while i + 1 < buffer.count {
            if buffer[i] == 10 && buffer[i + 1] == 10 {
                if let e = parseBlock(buffer[start..<i]) { events.append(e) }
                i += 2
                start = i
            } else if buffer[i] == 13 {
                // Normalise CRLF / CR line endings to LF in place.
                if buffer[i + 1] == 10 { buffer.remove(at: i) } else { buffer[i] = 10 }
            } else {
                i += 1
            }
        }
        if start > 0 { buffer.removeFirst(start) }
        if buffer.count > maxEventBytes { throw ParseError.eventTooLarge }
        return events
    }

    private mutating func parseBlock(_ block: ArraySlice<UInt8>) -> SSEEvent? {
        var event = "message"
        var id: String?
        var data: [String] = []
        var sawField = false
        for line in block.split(separator: 10, omittingEmptySubsequences: true) {
            if line.first == UInt8(ascii: ":") { commentCount += 1; continue }
            let text = String(decoding: line, as: UTF8.self)
            let field: Substring
            var value: Substring
            if let colon = text.firstIndex(of: ":") {
                field = text[..<colon]
                value = text[text.index(after: colon)...]
                if value.first == " " { value = value.dropFirst() }
            } else {
                field = text[...]
                value = ""
            }
            switch field {
            case "event": event = String(value); sawField = true
            case "data": data.append(String(value)); sawField = true
            case "id": id = String(value); sawField = true
            default: break
            }
        }
        guard sawField, !data.isEmpty else { return nil }
        return SSEEvent(event: event, id: id, data: data.joined(separator: "\n"))
    }
}
