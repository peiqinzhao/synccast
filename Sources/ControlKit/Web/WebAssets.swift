import CoreGraphics
import CryptoKit
import Foundation
import ImageIO

/// An in-memory static file. The server has no filesystem access; these are all it can serve.
struct WebAsset {
    var body: Data
    var contentType: String
    var etag: String
    var cacheControl: String
    var contentSecurityPolicy: String?

    init(body: Data, contentType: String, cacheControl: String = "no-cache", contentSecurityPolicy: String? = nil) {
        self.body = body
        self.contentType = contentType
        self.cacheControl = cacheControl
        self.contentSecurityPolicy = contentSecurityPolicy
        etag = "\"" + Secure.base64url(Array(SHA256.hash(data: body)).prefix(12).map { $0 }) + "\""
    }
}

enum WebRemote {
    static func sha256Base64(_ s: String) -> String {
        Data(SHA256.hash(data: Data(s.utf8))).base64EncodedString()
    }

    private static let pageCache = LockedBox<(name: String, asset: WebAsset)?>(nil)

    /// The web remote. The sender name is injected (HTML-escaped) into a `<meta>` tag so the inline
    /// script — and with it its CSP hash — never changes.
    static func page(senderName: String) -> WebAsset {
        if let cached = pageCache.value, cached.name == senderName { return cached.asset }
        let html = WebRemotePage.html(senderName: htmlEscape(senderName))
        let csp = [
            "default-src 'none'",
            "script-src 'sha256-\(sha256Base64(WebRemotePage.script))'",
            "style-src 'sha256-\(sha256Base64(WebRemotePage.style))'",
            "img-src 'self' data:",
            "connect-src 'self'",
            "manifest-src 'self'",
            "base-uri 'none'",
            "form-action 'none'",
            "frame-ancestors 'none'",
        ].joined(separator: "; ")
        let asset = WebAsset(body: Data(html.utf8), contentType: "text/html; charset=utf-8", contentSecurityPolicy: csp)
        pageCache.value = (senderName, asset)
        return asset
    }

    static let manifest: WebAsset = {
        let json = """
        {"name":"SyncCast Remote","short_name":"SyncCast","start_url":"/","scope":"/","display":"standalone",\
        "background_color":"#F3F2F7","theme_color":"#5B3FE6",\
        "icons":[{"src":"/apple-touch-icon.png","sizes":"180x180","type":"image/png"},\
        {"src":"/icon.svg","sizes":"any","type":"image/svg+xml"}]}
        """
        return WebAsset(body: Data(json.utf8), contentType: "application/manifest+json")
    }()

    /// The SyncCast mark (a source dot casting three arcs that end on one shared line) on the brand
    /// gradient, as in the app icon.
    static let iconSVG: WebAsset = {
        let svg = """
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024">\
        <defs><linearGradient id="g" x1="0.2" y1="0" x2="0.8" y2="1">\
        <stop offset="0" stop-color="#6A46F2"/><stop offset="1" stop-color="#B0339A"/></linearGradient></defs>\
        <rect x="100" y="100" width="824" height="824" rx="185" fill="url(#g)"/>\
        <circle cx="345" cy="512" r="62" fill="#fff"/>\
        <g fill="none" stroke="#fff" stroke-width="50" stroke-linecap="round">\
        <path d="M417 380.4A150 150 0 0 1 417 643.6"/><path d="M417 277.8A245 245 0 0 1 417 746.2"/>\
        <path d="M417 179.7A340 340 0 0 1 417 844.3"/></g></svg>
        """
        return WebAsset(body: Data(svg.utf8), contentType: "image/svg+xml", cacheControl: "max-age=86400")
    }()

    /// 180 px full-bleed PNG for "Add to Home Screen" (iOS applies its own corner mask).
    static let touchIcon: WebAsset = {
        WebAsset(body: renderTouchIcon(pixels: 180) ?? Data(), contentType: "image/png", cacheControl: "max-age=86400")
    }()

    private static func renderTouchIcon(pixels: Int) -> Data? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        func color(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
            CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                    blue: CGFloat(hex & 0xFF) / 255, alpha: a)
        }
        // Draw in the 1024 icon canvas, cropped to the 824 pt body (full bleed).
        let scale = CGFloat(pixels) / 824
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -100, y: -100)
        if let g = CGGradient(colorsSpace: space, colors: [color(0x6A46F2), color(0xB0339A)] as CFArray, locations: nil) {
            ctx.drawLinearGradient(g, start: CGPoint(x: 220, y: 924), end: CGPoint(x: 804, y: 100),
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        if let glow = CGGradient(colorsSpace: space, colors: [color(0x9C8CFF, 0.55), color(0xFFFFFF, 0)] as CFArray, locations: nil) {
            ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 330, y: 760), startRadius: 0,
                                   endCenter: CGPoint(x: 330, y: 760), endRadius: 560, options: [])
        }
        let c = CGPoint(x: 345, y: 512)
        ctx.setFillColor(color(0xFFFFFF))
        ctx.fillEllipse(in: CGRect(x: c.x - 62, y: c.y - 62, width: 124, height: 124))
        ctx.setStrokeColor(color(0xFFFFFF))
        ctx.setLineWidth(50)
        ctx.setLineCap(.round)
        for r in [150.0, 245.0, 340.0] as [CGFloat] {
            let half = acos(min(72 / r, 1))
            ctx.addArc(center: c, radius: r, startAngle: -half, endAngle: half, clockwise: false)
            ctx.strokePath()
        }
        guard let image = ctx.makeImage() else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    static func htmlEscape(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s.unicodeScalars {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&#39;"
            default:
                if ch.value < 0x20 || ch.value == 0x7F { continue }
                out.unicodeScalars.append(ch)
            }
        }
        return out
    }
}
