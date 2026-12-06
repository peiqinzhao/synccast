import AppKit
import SwiftUI

/// Same visual language as the SyncCast sender (ultraviolet accent, magenta highlight, cool
/// neutral surfaces, cards). Executable targets cannot share code, so the palette is duplicated
/// here; keep the values in step with `Sources/SyncCast/UI/Theme.swift`.
enum Theme {
    private static func dynamic(_ light: UInt32, _ dark: UInt32, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return isDark ? NSColor(hex: dark, alpha: darkAlpha) : NSColor(hex: light, alpha: lightAlpha)
        }
    }

    static let nsAccent = dynamic(0x5B3FE6, 0x9D8CFF)
    static let nsWindowBackground = dynamic(0xF3F2F7, 0x1C1B21)

    static let accent = Color(nsColor: nsAccent)
    static let accent2 = Color(nsColor: dynamic(0xC2369A, 0xEE6CC0))
    static let accentSoft = Color(nsColor: dynamic(0x5B3FE6, 0x9D8CFF, lightAlpha: 0.11, darkAlpha: 0.20))
    static let danger = Color(nsColor: dynamic(0xC92A3D, 0xFF6D7C))
    static let dangerSoft = Color(nsColor: dynamic(0xC92A3D, 0xFF6D7C, lightAlpha: 0.11, darkAlpha: 0.18))
    static let warning = Color(nsColor: dynamic(0xA75F00, 0xF5B14C))
    static let warningSoft = Color(nsColor: dynamic(0xF2A33A, 0xF5B14C, lightAlpha: 0.16, darkAlpha: 0.14))

    static let windowBackground = Color(nsColor: nsWindowBackground)
    static let card = Color(nsColor: dynamic(0xFFFFFF, 0x2A2930))
    static let cardStroke = Color(nsColor: dynamic(0x000000, 0xFFFFFF, lightAlpha: 0.07, darkAlpha: 0.07))
    static let separator = Color(nsColor: dynamic(0x000000, 0xFFFFFF, lightAlpha: 0.08, darkAlpha: 0.08))
    static let track = Color(nsColor: dynamic(0x16131F, 0xFFFFFF, lightAlpha: 0.10, darkAlpha: 0.13))
    static let inactiveFill = Color(nsColor: dynamic(0x16131F, 0xFFFFFF, lightAlpha: 0.30, darkAlpha: 0.38))
    static let controlFill = Color(nsColor: dynamic(0x16131F, 0xFFFFFF, lightAlpha: 0.06, darkAlpha: 0.09))
    static let headerTop = Color(nsColor: dynamic(0xECE8FF, 0x2C2550))
    static let headerBottom = Color(nsColor: dynamic(0xF6EEFB, 0x261F3C))
    static let headerStroke = Color(nsColor: dynamic(0x5B3FE6, 0x9D8CFF, lightAlpha: 0.16, darkAlpha: 0.22))
    /// Pale tile behind the Satellite mark (the app icon's field).
    static let markTile = Color(nsColor: dynamic(0xFFFFFF, 0x3A3260, lightAlpha: 0.85, darkAlpha: 0.75))

    static let accentGradient = LinearGradient(colors: [accent, accent2], startPoint: .topLeading, endPoint: .bottomTrailing)
    static let headerGradient = LinearGradient(colors: [headerTop, headerBottom], startPoint: .topLeading, endPoint: .bottomTrailing)

    static let cardRadius: CGFloat = 12
    static let mainWidth: CGFloat = 380
}

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}

struct CardBackground: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).fill(Theme.card))
            .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).strokeBorder(Theme.cardStroke, lineWidth: 1))
    }
}

/// The tinted gradient card used for the "hero" area (same as the sender's source card).
struct HeaderCardBackground: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.headerGradient))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.headerStroke, lineWidth: 1))
    }
}

extension View {
    func card() -> some View { modifier(CardBackground()) }
    func headerCard() -> some View { modifier(HeaderCardBackground()) }
}

/// Small-caps section label ("OUTPUT").
struct SectionLabel<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 6) {
            Text(title.uppercased())
                .font(.system(size: 10.5, weight: .semibold))
                .tracking(0.7)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            trailing
        }
        .padding(.horizontal, 4)
    }
}

extension SectionLabel where Trailing == EmptyView {
    init(_ title: String) {
        self.title = title
        trailing = EmptyView()
    }
}

extension OutputDeviceSymbol {
    /// First symbol that exists on this system.
    static func resolve(_ candidates: [String]) -> String {
        candidates.first { NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil } ?? "speaker.wave.2.fill"
    }
}

/// SF Symbol for an output device, by transport and name.
enum OutputDeviceSymbol {
    static func name(transport: String, deviceName: String) -> String {
        let lower = deviceName.lowercased()
        if lower.contains("airpods") { return resolve(["airpodspro", "headphones"]) }
        if lower.contains("headphone") { return resolve(["headphones"]) }
        switch transport {
        case "builtIn":
            if lower.contains("macbook") { return resolve(["laptopcomputer"]) }
            if lower.contains("mac mini") { return resolve(["macmini.fill", "desktopcomputer"]) }
            if lower.contains("imac") { return resolve(["desktopcomputer"]) }
            return resolve(["hifispeaker.fill"])
        case "hdmi", "displayPort": return resolve(["display"])
        case "bluetooth": return resolve(["hifispeaker.fill"])
        case "usb": return resolve(["cable.connector.horizontal", "hifispeaker"])
        case "airplay": return resolve(["airplayaudio"])
        case "virtual": return resolve(["waveform.circle", "waveform"])
        case "aggregate": return resolve(["square.stack.3d.up", "hifispeaker.2.fill"])
        default: return resolve(["hifispeaker.fill"])
        }
    }
}
