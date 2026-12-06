import AppKit
import SwiftUI

// MARK: - Horizontal slider

/// Thin custom slider used for speaker and master volume. Click anywhere to jump, drag to adjust,
/// arrow keys / VoiceOver adjust in 5 % steps.
struct LineSlider: View {
    @Binding var value: Double
    var range: ClosedRange<Double> = 0...1
    /// Fill the track from this value (balance and sync trim fill from the centre).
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

// MARK: - Transmit toggle

/// The per-speaker on/off control. Four clearly different looks: off (neutral), connecting
/// (accent outline + spinner), playing (filled gradient, animated waves), failed (red, warning).
struct TransmitButton: View {
    let phase: SpeakerModel.Phase
    let speakerName: String
    /// False for speakers this build cannot play to: a muted, disabled look.
    var supported = true
    /// Why it cannot be played to (shown as help).
    var unsupportedReason: String?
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
        .opacity(supported ? 1 : 0.45)
        .disabled(!supported)
        .help(help)
        .accessibilityLabel("Transmit to \(speakerName)")
        .accessibilityValue(accessibilityState)
        .accessibilityAddTraits(phase == .playing ? .isSelected : [])
    }

    @ViewBuilder private var background: some View {
        switch phase {
        case .off:
            Capsule().fill(Theme.controlFill)
                .overlay(Capsule().strokeBorder(Theme.cardStroke, lineWidth: 1))
        case .connecting:
            Capsule().fill(Theme.accentSoft)
                .overlay(Capsule().strokeBorder(Theme.accent.opacity(0.55), lineWidth: 1.2))
        case .reconnecting:
            Capsule().fill(Theme.warningSoft)
                .overlay(Capsule().strokeBorder(Theme.warning.opacity(0.55), lineWidth: 1.2))
        case .waiting:
            Capsule().fill(Theme.controlFill)
                .overlay(Capsule().strokeBorder(Theme.accent.opacity(0.5), style: StrokeStyle(lineWidth: 1.2, dash: [3, 2.5])))
        case .playing:
            Capsule().fill(Theme.accentGradient)
                .shadow(color: Theme.accent.opacity(0.35), radius: 3, y: 1)
        case .failed:
            Capsule().fill(Theme.dangerSoft)
                .overlay(Capsule().strokeBorder(Theme.danger.opacity(0.45), lineWidth: 1))
        case .passwordNeeded, .pairingNeeded:
            Capsule().fill(Theme.warningSoft)
                .overlay(Capsule().strokeBorder(Theme.warning.opacity(0.5), lineWidth: 1))
        }
    }

    @ViewBuilder private var content: some View {
        switch phase {
        case .off:
            Image(systemName: "dot.radiowaves.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
        case .connecting:
            SpinnerArc(color: Theme.accent)
                .frame(width: 13, height: 13)
        case .reconnecting:
            SpinnerArc(color: Theme.warning)
                .frame(width: 13, height: 13)
        case .waiting:
            Image(systemName: "hourglass")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.accent.opacity(0.8))
        case .playing:
            Image(systemName: "dot.radiowaves.right")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.white)
                .symbolEffect(.variableColor.iterative.reversing, options: .speed(0.6))
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.danger)
        case .passwordNeeded:
            Image(systemName: "lock.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.warning)
        case .pairingNeeded:
            Image(systemName: "key.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.warning)
        }
    }

    private var help: String {
        if !supported { return unsupportedReason ?? "\(speakerName) is not supported yet" }
        switch phase {
        case .off: return "Play on \(speakerName)"
        case .connecting: return "Connecting — click to cancel"
        case .reconnecting(let reason): return "Reconnecting (\(reason)) — click to stop"
        case .waiting: return "Connects when \(speakerName) appears — click to stop waiting"
        case .playing: return "Playing — click to stop"
        case .failed(let reason): return "\(reason)\nClick to try again."
        case .passwordNeeded(let reason): return "\(reason)\nClick to enter the password."
        case .pairingNeeded(let reason): return "\(reason)\nClick to pair: \(speakerName) shows a code to type here."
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
        case .passwordNeeded: return "Password needed"
        case .pairingNeeded(let reason): return reason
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

// MARK: - Icons

/// Rounded tile with the speaker's symbol; filled with the accent gradient while it plays.
struct SpeakerIconTile: View {
    let icon: SpeakerIcon
    let phase: SpeakerModel.Phase

    var body: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(fill)
            .overlay(
                Image(systemName: icon.symbolName)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(phase == .playing ? AnyShapeStyle(Color.white) : AnyShapeStyle(Color.primary.opacity(0.72)))
            )
            .frame(width: 32, height: 32)
    }

    private var fill: AnyShapeStyle {
        switch phase {
        case .playing: return AnyShapeStyle(Theme.accentGradient)
        case .connecting: return AnyShapeStyle(Theme.accentSoft)
        case .reconnecting: return AnyShapeStyle(Theme.warningSoft)
        default: return AnyShapeStyle(Theme.controlFill)
        }
    }
}

/// Icon for the current source: the application's own icon, or a symbol tile.
struct SourceIconView: View {
    let selection: SourceSelection?
    var size: CGFloat = 40

    var body: some View {
        Group {
            if let selection {
                switch selection.spec {
                case .application:
                    Image(nsImage: AppIcons.icon(path: selection.appPath, bundleID: bundleID))
                        .resizable()
                        .interpolation(.high)
                        .frame(width: size, height: size)
                case .systemWide:
                    symbolTile("waveform", gradient: true)
                case .inputDevice:
                    symbolTile("mic.fill", gradient: false)
                }
            } else {
                RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                    .strokeBorder(Theme.accent.opacity(0.55), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                    .overlay(Image(systemName: "plus").font(.system(size: size * 0.38, weight: .semibold)).foregroundStyle(Theme.accent))
                    .frame(width: size, height: size)
            }
        }
        .accessibilityHidden(true)
    }

    private var bundleID: String? {
        if case .application(let id) = selection?.spec { return id }
        return nil
    }

    private func symbolTile(_ name: String, gradient: Bool) -> some View {
        RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
            .fill(gradient ? AnyShapeStyle(Theme.accentGradient) : AnyShapeStyle(Color.secondary.opacity(0.35)))
            .overlay(Image(systemName: name).font(.system(size: size * 0.46, weight: .semibold)).foregroundStyle(.white))
            .frame(width: size, height: size)
    }
}

@MainActor
enum AppIcons {
    private static var cache: [String: NSImage] = [:]

    static func icon(path: String?, bundleID: String?) -> NSImage {
        let resolved = (path.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
            ?? bundleID.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0)?.path })
            .map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        guard let resolved else {
            return NSImage(systemSymbolName: "app.dashed", accessibilityDescription: nil) ?? NSImage()
        }
        if let cached = cache[resolved] { return cached }
        let image = NSWorkspace.shared.icon(forFile: resolved)
        cache[resolved] = image
        return image
    }

    /// 16-pt copy for menus.
    static func menuIcon(path: String?, bundleID: String?) -> NSImage {
        let source = icon(path: path, bundleID: bundleID)
        let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
            source.draw(in: rect)
            return true
        }
        return image
    }
}

// MARK: - Level meter

/// Stereo segmented peak meter. Segments run from the accent colour through magenta to orange;
/// the last segments (≥ −1.5 dBFS) are red. Drawn with Canvas, so it stays cheap at 30 Hz.
struct LevelMeterView: View {
    let left: Float
    let right: Float
    let holdLeft: Float
    let holdRight: Float
    var dimmed = false

    private let segments = 34

    var body: some View {
        Canvas { context, size in
            let rowGap: CGFloat = 3
            let rowHeight = (size.height - rowGap) / 2
            let gap: CGFloat = 1.6
            let segWidth = (size.width - gap * CGFloat(segments - 1)) / CGFloat(segments)
            let rows: [(Float, Float)] = [(left, holdLeft), (right, holdRight)]
            for (r, row) in rows.enumerated() {
                let y = CGFloat(r) * (rowHeight + rowGap)
                let lit = Int((row.0 * Float(segments)).rounded(.toNearestOrAwayFromZero))
                let hold = Int((row.1 * Float(segments)).rounded(.up)) - 1
                for i in 0..<segments {
                    let rect = CGRect(x: CGFloat(i) * (segWidth + gap), y: y, width: segWidth, height: rowHeight)
                    let path = Path(roundedRect: rect, cornerRadius: min(1.5, rowHeight / 2))
                    let on = !dimmed && (i < lit || (i == hold && hold >= lit && row.1 > 0.02))
                    context.fill(path, with: .color(on ? color(i) : Theme.track))
                }
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Level")
        .accessibilityValue(dimmed ? "No signal" : String(format: "%.0f dB", Double(max(left, right)) * 60 - 60))
    }

    private func color(_ index: Int) -> Color {
        let f = Double(index) / Double(segments - 1)
        if f > 0.975 { return Theme.clip }
        if f > 0.88 { return Theme.hot }
        if f > 0.55 { return Theme.accent2 }
        return Theme.accent
    }
}
