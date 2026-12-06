import AppKit
import SwiftUI

/// SyncCast's visual language: an ultraviolet accent with a magenta highlight, neutral cool
/// surfaces, and cards. Every colour adapts to light/dark through dynamic `NSColor`s so AppKit
/// and SwiftUI resolve them identically (also when a window is rendered for snapshots).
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
    /// Second gradient stop (magenta).
    static let accent2 = Color(nsColor: dynamic(0xC2369A, 0xEE6CC0))
    static let accentSoft = Color(nsColor: dynamic(0x5B3FE6, 0x9D8CFF, lightAlpha: 0.11, darkAlpha: 0.20))
    static let hot = Color(nsColor: dynamic(0xF07A2E, 0xFF9150))
    static let clip = Color(nsColor: dynamic(0xE0283F, 0xFF5468))
    static let danger = Color(nsColor: dynamic(0xC92A3D, 0xFF6D7C))
    static let dangerSoft = Color(nsColor: dynamic(0xC92A3D, 0xFF6D7C, lightAlpha: 0.11, darkAlpha: 0.18))
    static let warning = Color(nsColor: dynamic(0xA75F00, 0xF5B14C))
    static let warningSoft = Color(nsColor: dynamic(0xF2A33A, 0xF5B14C, lightAlpha: 0.16, darkAlpha: 0.14))
    /// Feedback guard: a calm teal that stands apart from the violet header and the amber warnings.
    static let guardTint = Color(nsColor: dynamic(0x0B7A86, 0x56D0DA))
    static let guardSoft = Color(nsColor: dynamic(0x0B9AA8, 0x56D0DA, lightAlpha: 0.13, darkAlpha: 0.16))
    static let guardStroke = Color(nsColor: dynamic(0x0B9AA8, 0x56D0DA, lightAlpha: 0.45, darkAlpha: 0.45))

    static let windowBackground = Color(nsColor: nsWindowBackground)
    static let card = Color(nsColor: dynamic(0xFFFFFF, 0x2A2930))
    static let cardStroke = Color(nsColor: dynamic(0x000000, 0xFFFFFF, lightAlpha: 0.07, darkAlpha: 0.07))
    static let separator = Color(nsColor: dynamic(0x000000, 0xFFFFFF, lightAlpha: 0.08, darkAlpha: 0.08))
    /// Unlit slider tracks and meter segments.
    static let track = Color(nsColor: dynamic(0x16131F, 0xFFFFFF, lightAlpha: 0.10, darkAlpha: 0.13))
    /// Filled part of sliders that are not live (speaker off).
    static let inactiveFill = Color(nsColor: dynamic(0x16131F, 0xFFFFFF, lightAlpha: 0.30, darkAlpha: 0.38))
    /// Neutral control fill (off toggles, icon tiles).
    static let controlFill = Color(nsColor: dynamic(0x16131F, 0xFFFFFF, lightAlpha: 0.06, darkAlpha: 0.09))
    static let headerTop = Color(nsColor: dynamic(0xECE8FF, 0x2C2550))
    static let headerBottom = Color(nsColor: dynamic(0xF6EEFB, 0x261F3C))
    static let headerStroke = Color(nsColor: dynamic(0x5B3FE6, 0x9D8CFF, lightAlpha: 0.16, darkAlpha: 0.22))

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

/// White-ish rounded card with a hairline border.
struct CardBackground: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).fill(Theme.card))
            .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).strokeBorder(Theme.cardStroke, lineWidth: 1))
    }
}

extension View {
    func card() -> some View { modifier(CardBackground()) }
}

/// Small-caps section label ("THIS MAC").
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

/// SF Symbol names per speaker icon, with fallbacks for symbols missing on older systems.
extension SpeakerIcon {
    var symbolName: String {
        let candidates: [String]
        switch self {
        case .laptop: candidates = ["laptopcomputer"]
        case .desktop: candidates = ["desktopcomputer"]
        case .display: candidates = ["display"]
        case .usb: candidates = ["cable.connector.horizontal", "hifispeaker"]
        case .bluetooth: candidates = ["wave.3.right"]
        case .headphones: candidates = ["headphones"]
        case .airpods: candidates = ["airpodspro", "headphones"]
        case .speaker: candidates = ["hifispeaker.fill"]
        case .airplay: candidates = ["airplayaudio"]
        case .homepod: candidates = ["homepod.fill", "hifispeaker.fill"]
        case .homepodMini: candidates = ["homepodmini.fill", "hifispeaker.fill"]
        case .appleTV: candidates = ["appletv.fill", "tv"]
        case .airportExpress: candidates = ["airport.express", "wifi.router"]
        case .mac: candidates = ["macmini.fill", "desktopcomputer"]
        case .satellite: candidates = ["macmini.fill", "desktopcomputer"]
        }
        return candidates.first { NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil } ?? "speaker.wave.2.fill"
    }
}
