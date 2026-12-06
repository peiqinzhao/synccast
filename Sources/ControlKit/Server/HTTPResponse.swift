import Foundation

struct HTTPResponse {
    var status: Int
    var headers: [(String, String)] = []
    var body: Data = Data()
    /// Close the connection after this response even if the client asked for keep-alive.
    var forceClose = false

    init(status: Int, headers: [(String, String)] = [], body: Data = Data(), forceClose: Bool = false) {
        self.status = status; self.headers = headers; self.body = body; self.forceClose = forceClose
    }

    static func json<T: Encodable>(_ status: Int, _ value: T, extraHeaders: [(String, String)] = []) -> HTTPResponse {
        HTTPResponse(status: status,
                     headers: [("Content-Type", "application/json; charset=utf-8"), ("Cache-Control", "no-store")] + extraHeaders,
                     body: ControlJSON.encode(value))
    }

    static func error(_ status: Int, _ code: String, _ message: String, retryAfter: Int? = nil,
                      extraHeaders: [(String, String)] = [], forceClose: Bool = false) -> HTTPResponse {
        var r = json(status, ControlErrorBody(error: code, message: message, retryAfter: retryAfter), extraHeaders: extraHeaders)
        if let retryAfter { r.headers.append(("Retry-After", String(retryAfter))) }
        r.forceClose = forceClose
        return r
    }

    /// Serializes status line, headers and body. `keepAlive` decides the `Connection` header.
    func serialized(keepAlive: Bool) -> Data {
        var head = "HTTP/1.1 \(status) \(HTTPResponse.reason(status))\r\n"
        for (k, v) in headers { head += "\(k): \(v)\r\n" }
        if status != 204 && status != 304 { head += "Content-Length: \(body.count)\r\n" }
        head += keepAlive ? "Connection: keep-alive\r\nKeep-Alive: timeout=30\r\n" : "Connection: close\r\n"
        head += HTTPResponse.commonSecurityHeaders
        head += "\r\n"
        var data = Data(head.utf8)
        data.append(body)
        return data
    }

    /// Sent on every response. No `Access-Control-Allow-*` header is ever emitted: the API is
    /// same-origin only, so browsers refuse cross-origin reads and preflights fail.
    static let commonSecurityHeaders =
        "X-Content-Type-Options: nosniff\r\n" +
        "Referrer-Policy: no-referrer\r\n" +
        "X-Frame-Options: DENY\r\n" +
        "Cross-Origin-Resource-Policy: same-origin\r\n"

    static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 202: return "Accepted"
        case 204: return "No Content"
        case 304: return "Not Modified"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 408: return "Request Timeout"
        case 409: return "Conflict"
        case 411: return "Length Required"
        case 413: return "Content Too Large"
        case 414: return "URI Too Long"
        case 415: return "Unsupported Media Type"
        case 421: return "Misdirected Request"
        case 422: return "Unprocessable Content"
        case 429: return "Too Many Requests"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        case 501: return "Not Implemented"
        case 503: return "Service Unavailable"
        case 505: return "HTTP Version Not Supported"
        default: return "Status"
        }
    }
}
