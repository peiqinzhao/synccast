import AppKit
import SwiftUI

// MARK: - Horizontal slider (same control as the sender's)

/// Thin custom slider. Click anywhere to jump, drag to adjust, arrow keys / VoiceOver adjust in
/// `step` increments.
struct LineSlider: View {
    @Binding var value: Double
    var range: ClosedRange<Double> = 0...1
    /// Fill the track from this value (sync trim fills from the centre).
    var fillOrigin: Double?
    var active = true
    var step: Double = 0.05
    var accessibilityLabel: String = "Volume"
    var accessibilityValue: String?
    var onEditingChanged: (Bool) -> Void = { _ in }

    @State private var dragging = false
    private let knob: CGFloat = 15
    private let trackHeight: CGFloat = 4

    private func fraction(_ v: Double) -> CGFloat {
        CGFloat((min(max(v, range.lowerBound), range.upperBound) - range.lowerBound) / (range.upperBound - range.lowerBound))
    }

    var body: some View {
        GeometryReader { geo in
            let usable = max(geo.size.width - knob, 1)
            let x = fraction(value) * usable
            let originX = fraction(fillOrigin ?? range.lowerBound) * usable
            let fillStart = min(x, originX)
            let fillWidth = abs(x - originX)
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.track)
                    .frame(height: trackHeight)
                    .padding(.horizontal, knob / 2 - 2)
                Capsule()
                    .fill(active ? AnyShapeStyle(Theme.accentGradient) : AnyShapeStyle(Theme.inactiveFill))
                    .frame(width: fillWidth + (fillOrigin == nil ? 2 : 0), height: trackHeight)
                    .offset(x: fillStart + knob / 2 - (fillOrigin == nil ? 2 : 0))
                if let fillOrigin {
                    Capsule().fill(Color.secondary.opacity(0.5))
                        .frame(width: 2, height: 10)
                        .offset(x: fraction(fillOrigin) * usable + knob / 2 - 1)
                }
                Circle()
                    .fill(Color.white)
                    .overlay(Circle().strokeBorder(Color.black.opacity(0.12), lineWidth: 0.5))
                    .shadow(color: .black.opacity(dragging ? 0.30 : 0.22), radius: dragging ? 2.5 : 1.5, y: 0.5)
                    .frame(width: knob, height: knob)
                    .offset(x: x)
            }
            .frame(height: geo.size.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        if !dragging { dragging = true; onEditingChanged(true) }
                        let f = min(max((g.location.x - knob / 2) / usable, 0), 1)
                        value = range.lowerBound + Double(f) * (range.upperBound - range.lowerBound)
                    }
                    .onEnded { _ in dragging = false; onEditingChanged(false) }
            )
        }
        .frame(height: 18)
        .accessibilityElement()
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(accessibilityValue ?? "\(Int((fraction(value) * 100).rounded())) percent")
        .accessibilityAdjustableAction { direction in
            let delta = (range.upperBound - range.lowerBound) * step
            switch direction {
            case .increment: value = min(value + delta, range.upperBound)
            case .decrement: value = max(value - delta, range.lowerBound)
            @unknown default: break
            }
        }
    }
}

/// Volume row: speaker glyphs either side of a `LineSlider`.
struct VolumeRow: View {
    @Binding var value: Double
    var active = true
    var label = "Volume"
    var trailingPercent = false
    var onEditingChanged: (Bool) -> Void = { _ in }

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "speaker.fill")
                .font(.system(size: 9.5))
                .foregroundStyle(.tertiary)
                .frame(width: 12)
            LineSlider(value: $value, active: active, accessibilityLabel: label, onEditingChanged: onEditingChanged)
            Image(systemName: "speaker.wave.3.fill")
                .font(.system(size: 9.5))
                .foregroundStyle(.tertiary)
                .frame(width: 16)
            if trailingPercent {
                Text("\(Int((value * 100).rounded()))%")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 34, alignment: .trailing)
            }
        }
    }
}

struct PressableStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.75 : 1)
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// Rotating three-quarter ring.
struct SpinnerArc: View {
    var color: Color
    var lineWidth: CGFloat = 2
    @State private var spinning = false

    var body: some View {
        Circle()
            .trim(from: 0.08, to: 0.78)
            .stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
            .rotationEffect(.degrees(spinning ? 360 : 0))
            .animation(.linear(duration: 0.9).repeatForever(autoreverses: false), value: spinning)
            .onAppear { spinning = true }
    }
}

/// Status dot that breathes gently while waiting (static in snapshots/when reduced motion is on).
struct StatusDot: View {
    var color: Color
    var pulsing = false
    @State private var phase = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if pulsing && !reduceMotion {
                Circle().fill(color.opacity(0.35))
                    .frame(width: 12, height: 12)
                    .scaleEffect(phase ? 1 : 0.5)
                    .opacity(phase ? 0 : 0.9)
                    .animation(.easeOut(duration: 1.6).repeatForever(autoreverses: false), value: phase)
            }
            Circle().fill(color).frame(width: 6, height: 6)
        }
        .frame(width: 12, height: 12)
        .onAppear { phase = true }
    }
}

// MARK: - Tiles

/// Rounded tile with a symbol; accent gradient when active.
struct SymbolTile: View {
    let symbol: String
    var active = false
    var soft = false
    var size: CGFloat = 32

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.25, style: .continuous)
            .fill(active ? AnyShapeStyle(Theme.accentGradient) : (soft ? AnyShapeStyle(Theme.accentSoft) : AnyShapeStyle(Theme.controlFill)))
            .overlay(
                Image(systemName: symbol)
                    .font(.system(size: size * 0.47, weight: .medium))
                    .foregroundStyle(active ? AnyShapeStyle(Color.white) : AnyShapeStyle(Color.primary.opacity(0.72)))
            )
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// The Satellite mark (ring + dot receiving three arcs), drawn like the app icon.
struct SatelliteMark: View {
    /// 0…3 arcs drawn at full strength; the rest are faint (waiting).
    var litArcs = 3
    var gradient = true

    var body: some View {
        Canvas { context, size in
            let s = min(size.width, size.height)
            let box = CGRect(x: 288, y: 118, width: 520, height: 788)   // mark bounds in icon space
            let scale = s / max(box.width, box.height)
            let ox = (size.width - box.width * scale) / 2 - box.minX * scale
            let oy = (size.height - box.height * scale) / 2 - box.minY * scale
            func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * scale, y: oy + (1024 - y) * scale) }
            let c = p(682, 512)
            let shading: GraphicsContext.Shading = gradient
                ? .linearGradient(Gradient(colors: [Theme.accent, Theme.accent2]), startPoint: p(300, 900), endPoint: p(800, 140))
                : .color(.primary)
            var ring = Path()
            ring.addEllipse(in: CGRect(x: c.x - 88 * scale, y: c.y - 88 * scale, width: 176 * scale, height: 176 * scale))
            context.stroke(ring, with: shading, lineWidth: 36 * scale)
            var dot = Path()
            dot.addEllipse(in: CGRect(x: c.x - 36 * scale, y: c.y - 36 * scale, width: 72 * scale, height: 72 * scale))
            context.fill(dot, with: shading)
            for (i, r) in ([195, 285, 375] as [CGFloat]).enumerated() {
                let half = acos(min(112 / r, 1))
                var arc = Path()
                arc.addArc(center: c, radius: r * scale, startAngle: .radians(Double.pi - half), endAngle: .radians(Double.pi + half), clockwise: false)
                var ctx = context
                if i >= litArcs { ctx.opacity = 0.28 }
                ctx.stroke(arc, with: shading, style: StrokeStyle(lineWidth: 46 * scale, lineCap: .round))
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Callout

struct CalloutAction {
    var title: String
    var action: () -> Void
}

/// Inline warning / error with up to two actions.
struct Callout: View {
    enum Kind { case warning, danger, info }
    let kind: Kind
    let icon: String
    let title: String?
    let text: String
    var primary: CalloutAction?
    var secondary: CalloutAction?

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 16)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 6) {
                if let title {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(text)
                    .font(.system(size: 11.5))
                    .foregroundStyle(title == nil ? AnyShapeStyle(Color.primary) : AnyShapeStyle(Color.secondary))
                    .fixedSize(horizontal: false, vertical: true)
                if primary != nil || secondary != nil {
                    HStack(spacing: 8) {
                        if let primary {
                            Button(primary.title, action: primary.action)
                                .controlSize(.small)
                                .buttonStyle(.borderedProminent)
                                .tint(Theme.accent)
                        }
                        if let secondary {
                            Button(secondary.title, action: secondary.action)
                                .controlSize(.small)
                        }
                    }
                    .padding(.top, 2)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(background))
        .accessibilityElement(children: .contain)
    }

    private var tint: Color {
        switch kind {
        case .warning: return Theme.warning
        case .danger: return Theme.danger
        case .info: return Theme.accent
        }
    }

    private var background: Color {
        switch kind {
        case .warning: return Theme.warningSoft
        case .danger: return Theme.dangerSoft
        case .info: return Theme.accentSoft
        }
    }
}

// MARK: - Tab switcher

/// Two-segment capsule switch under the title bar ("Speaker" / "Remote").
struct TabSwitcher<Tab: Hashable>: View {
    @Binding var selection: Tab
    let tabs: [(Tab, String, String)]   // value, title, symbol

    var body: some View {
        HStack(spacing: 2) {
            ForEach(tabs, id: \.0) { tab in
                let selected = tab.0 == selection
                Button {
                    selection = tab.0
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: tab.2).font(.system(size: 10.5, weight: .semibold))
                        Text(tab.1).font(.system(size: 12, weight: selected ? .semibold : .medium))
                    }
                    .foregroundStyle(selected ? AnyShapeStyle(Color.primary) : AnyShapeStyle(Color.secondary))
                    .frame(maxWidth: .infinity)
                    .frame(height: 24)
                    .background(
                        Capsule().fill(selected ? Theme.card : Color.clear)
                            .shadow(color: .black.opacity(selected ? 0.10 : 0), radius: 1.5, y: 0.5)
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab.1)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(Capsule().fill(Theme.controlFill))
        .overlay(Capsule().strokeBorder(Theme.cardStroke, lineWidth: 1))
        .frame(width: 220)
    }
}

// MARK: - Transmit toggle (remote pane)

/// Remote speaker on/off control; same looks as the sender's.
struct TransmitButton: View {
    enum Phase: Equatable { case off, connecting, playing, reconnecting, waiting, failed(String) }
    let phase: Phase
    let speakerName: String
    var enabled = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                background
                content
            }
            .frame(width: 50, height: 28)
            .contentShape(Capsule())
        }
        .buttonStyle(PressableStyle())
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.5)
        .help(help)
        .accessibilityLabel("Play on \(speakerName)")
        .accessibilityValue(accessibilityState)
    }

    @ViewBuilder private var background: some View {
        switch phase {
        case .off:
            Capsule().fill(Theme.controlFill).overlay(Capsule().strokeBorder(Theme.cardStroke, lineWidth: 1))
        case .connecting:
            Capsule().fill(Theme.accentSoft).overlay(Capsule().strokeBorder(Theme.accent.opacity(0.55), lineWidth: 1.2))
        case .reconnecting:
            Capsule().fill(Theme.warningSoft).overlay(Capsule().strokeBorder(Theme.warning.opacity(0.55), lineWidth: 1.2))
        case .waiting:
            Capsule().fill(Theme.controlFill)
                .overlay(Capsule().strokeBorder(Theme.accent.opacity(0.5), style: StrokeStyle(lineWidth: 1.2, dash: [3, 2.5])))
        case .playing:
            Capsule().fill(Theme.accentGradient).shadow(color: Theme.accent.opacity(0.35), radius: 3, y: 1)
        case .failed:
            Capsule().fill(Theme.dangerSoft).overlay(Capsule().strokeBorder(Theme.danger.opacity(0.45), lineWidth: 1))
        }
    }

    @ViewBuilder private var content: some View {
        switch phase {
        case .off:
            Image(systemName: "dot.radiowaves.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
        case .connecting:
            SpinnerArc(color: Theme.accent).frame(width: 13, height: 13)
        case .reconnecting:
            SpinnerArc(color: Theme.warning).frame(width: 13, height: 13)
        case .waiting:
            Image(systemName: "hourglass").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.accent.opacity(0.8))
        case .playing:
            Image(systemName: "dot.radiowaves.right").font(.system(size: 13, weight: .bold)).foregroundStyle(.white)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.danger)
        }
    }

    private var help: String {
        switch phase {
        case .off: return "Play on \(speakerName)"
        case .connecting: return "Connecting — click to cancel"
        case .reconnecting: return "Reconnecting — click to stop"
        case .waiting: return "Connects when \(speakerName) appears — click to stop waiting"
        case .playing: return "Playing — click to stop"
        case .failed(let reason): return "\(reason)\nClick to try again."
        }
    }

    private var accessibilityState: String {
        switch phase {
        case .off: return "Off"
        case .connecting: return "Connecting"
        case .reconnecting: return "Reconnecting"
        case .waiting: return "Waiting for the speaker to appear"
        case .playing: return "Playing"
        case .failed(let reason): return "Failed: \(reason)"
        }
    }
}

// MARK: - AppKit anchors (for NSMenu popups)

@MainActor
final class ViewAnchor {
    weak var view: NSView?
}

struct AnchorRepresentable: NSViewRepresentable {
    let anchor: ViewAnchor
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        anchor.view = v
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) { anchor.view = nsView }
}
