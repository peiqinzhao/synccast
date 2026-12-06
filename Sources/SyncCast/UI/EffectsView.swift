import SwiftUI

struct EffectsView: View {
    @Bindable var effects: EffectsModel

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 14) {
                ControlCard(title: "Master Volume", value: "\(Int((effects.masterVolume * 100).rounded()))%") {
                    HStack(spacing: 8) {
                        Image(systemName: "speaker.fill").font(.system(size: 10)).foregroundStyle(.tertiary)
                        LineSlider(value: Binding(get: { Double(effects.masterVolume) }, set: { effects.masterVolume = Float($0) }),
                                   accessibilityLabel: "Master volume")
                        Image(systemName: "speaker.wave.3.fill").font(.system(size: 10)).foregroundStyle(.tertiary)
                    }
                    .onTapGesture(count: 2) { effects.masterVolume = 1 }
                }
                ControlCard(title: "Balance", value: EffectsModel.formatBalance(effects.balance)) {
                    HStack(spacing: 8) {
                        Text("L").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.tertiary)
                        LineSlider(value: Binding(get: { Double(effects.balance) },
                                                  set: { effects.balance = abs($0) < 0.03 ? 0 : Float($0) }),
                                   range: -1...1, fillOrigin: 0,
                                   accessibilityLabel: "Balance",
                                   accessibilityValue: EffectsModel.formatBalance(effects.balance))
                        Text("R").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.tertiary)
                    }
                    .onTapGesture(count: 2) { effects.balance = 0 }
                }
            }

            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Text("Equalizer").font(.system(size: 13, weight: .semibold))
                    Toggle("Equalizer", isOn: $effects.eqEnabled)
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .controlSize(.small)
                        .tint(Theme.accent)
                    Spacer()
                    Text("Preset").font(.system(size: 12)).foregroundStyle(.secondary)
                    Picker("Preset", selection: presetBinding) {
                        ForEach(effects.presets, id: \.name) { preset in
                            Text(preset.name).tag(preset.name)
                        }
                        if effects.matchingPreset == nil {
                            Divider()
                            Text("Custom").tag("Custom")
                        }
                    }
                    .labelsHidden()
                    .frame(width: 150)
                    Button("Reset") { effects.resetEQ() }
                        .disabled(effects.isFlat)
                }
                EQGraph(effects: effects)
                    .frame(height: 236)
                    .opacity(effects.eqEnabled ? 1 : 0.5)
            }
            .padding(14)
            .card()
        }
        .padding(16)
        .frame(width: 600)
        .background(Theme.windowBackground)
    }

    private var presetBinding: Binding<String> {
        Binding(get: { effects.matchingPreset?.name ?? "Custom" },
                set: { name in
                    if let preset = effects.presets.first(where: { $0.name == name }) { effects.apply(preset) }
                })
    }
}

private struct ControlCard<Content: View>: View {
    let title: String
    let value: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title).font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Text(value)
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity)
        .card()
    }
}

/// Ten-band EQ: one vertical fader per band joined by a response-style curve. Drag a band to set
/// it (0.5 dB steps), double-click to zero it. The whole column is the hit target.
struct EQGraph: View {
    let effects: EffectsModel

    @State private var dragBand: Int?
    private let axisWidth: CGFloat = 38
    private let labelsHeight: CGFloat = 38
    private let knob: CGFloat = 14

    var body: some View {
        GeometryReader { geo in
            let plotWidth = geo.size.width - axisWidth
            let plotHeight = geo.size.height - labelsHeight
            let columnWidth = plotWidth / CGFloat(effects.gains.count)
            let range = EffectsModel.gainRange
            let y: (Float) -> CGFloat = { g in
                let f = CGFloat((g - range.lowerBound) / (range.upperBound - range.lowerBound))
                return knob / 2 + (1 - f) * (plotHeight - knob)
            }
            let points = effects.gains.enumerated().map { i, g in
                CGPoint(x: axisWidth + columnWidth * (CGFloat(i) + 0.5), y: y(g))
            }

            ZStack(alignment: .topLeading) {
                // Grid and axis labels.
                ForEach([12, 6, 0, -6, -12], id: \.self) { (db: Int) in
                    let yy = y(Float(db))
                    Path { p in
                        p.move(to: CGPoint(x: axisWidth, y: yy))
                        p.addLine(to: CGPoint(x: geo.size.width, y: yy))
                    }
                    .stroke(db == 0 ? Theme.track.opacity(1.6) : Theme.separator,
                            style: StrokeStyle(lineWidth: 1, dash: db == 0 ? [] : [3, 3]))
                    Text(db > 0 ? "+\(db)" : "\(db)")
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .frame(width: axisWidth - 10, alignment: .trailing)
                        .position(x: (axisWidth - 10) / 2, y: yy)
                }
                Text("dB")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .frame(width: axisWidth - 10, alignment: .trailing)
                    .position(x: (axisWidth - 10) / 2, y: plotHeight + 12)

                // Fader tracks.
                ForEach(points.indices, id: \.self) { i in
                    Capsule()
                        .fill(Theme.track)
                        .frame(width: 3, height: plotHeight - knob)
                        .position(x: points[i].x, y: plotHeight / 2)
                }

                // Response curve with fill towards 0 dB.
                let zeroY = y(0)
                smoothPath(points, from: axisWidth, to: geo.size.width, closeAt: zeroY)
                    .fill(LinearGradient(colors: [Theme.accent.opacity(0.22), Theme.accent2.opacity(0.10)],
                                         startPoint: .top, endPoint: .bottom))
                smoothPath(points, from: axisWidth, to: geo.size.width, closeAt: nil)
                    .stroke(Theme.accentGradient, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))

                // Knobs.
                ForEach(points.indices, id: \.self) { i in
                    Circle()
                        .fill(Color.white)
                        .overlay(Circle().strokeBorder(Theme.accent, lineWidth: 3))
                        .shadow(color: .black.opacity(0.18), radius: 1.5, y: 0.5)
                        .frame(width: dragBand == i ? knob + 3 : knob, height: dragBand == i ? knob + 3 : knob)
                        .position(points[i])
                }

                // Value and frequency labels.
                ForEach(points.indices, id: \.self) { i in
                    let g = effects.gains[i]
                    VStack(spacing: 3) {
                        Text(EffectsModel.formatGain(g))
                            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(abs(g) < 0.05 ? AnyShapeStyle(.tertiary) : AnyShapeStyle(Theme.accent))
                        Text(EffectsModel.formatFrequency(effects.bandFrequencies[i]))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .frame(width: columnWidth)
                    .position(x: points[i].x, y: plotHeight + labelsHeight / 2 + 2)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        let band = dragBand ?? Int(((g.startLocation.x - axisWidth) / columnWidth).rounded(.down))
                        guard band >= 0, band < effects.gains.count else { return }
                        dragBand = band
                        let f = 1 - (g.location.y - knob / 2) / (plotHeight - knob)
                        let value = range.lowerBound + Float(min(max(f, 0), 1)) * (range.upperBound - range.lowerBound)
                        effects.setGain(band, value)
                    }
                    .onEnded { _ in dragBand = nil }
            )
            .simultaneousGesture(
                SpatialTapGesture(count: 2).onEnded { tap in
                    let band = Int(((tap.location.x - axisWidth) / columnWidth).rounded(.down))
                    if band >= 0, band < effects.gains.count { effects.setGain(band, 0) }
                }
            )
            .overlay(alignment: .topLeading) {
                // One adjustable accessibility element per band.
                HStack(spacing: 0) {
                    ForEach(effects.gains.indices, id: \.self) { i in
                        Color.clear
                            .frame(width: columnWidth, height: plotHeight)
                            .accessibilityElement()
                            .accessibilityLabel("\(EffectsModel.formatFrequency(effects.bandFrequencies[i]))Hz")
                            .accessibilityValue("\(EffectsModel.formatGain(effects.gains[i])) dB")
                            .accessibilityAdjustableAction { direction in
                                let delta: Float = direction == .increment ? 0.5 : -0.5
                                effects.setGain(i, effects.gains[i] + delta)
                            }
                    }
                }
                .offset(x: axisWidth)
                .allowsHitTesting(false)
            }
        }
    }

    /// Monotone cubic (Fritsch–Carlson) curve through the knob centres, extended flat to both
    /// edges: it never overshoots, so flat bands stay visually flat.
    private func smoothPath(_ pts: [CGPoint], from minX: CGFloat, to maxX: CGFloat, closeAt baseline: CGFloat?) -> Path {
        Path { p in
            guard let first = pts.first, let last = pts.last else { return }
            let all = [CGPoint(x: minX, y: first.y)] + pts + [CGPoint(x: maxX, y: last.y)]
            let n = all.count
            var secant = [CGFloat](repeating: 0, count: n - 1)
            for i in 0..<(n - 1) {
                let dx = all[i + 1].x - all[i].x
                secant[i] = dx > 0 ? (all[i + 1].y - all[i].y) / dx : 0
            }
            var tangent = [CGFloat](repeating: 0, count: n)
            tangent[0] = secant[0]
            tangent[n - 1] = secant[n - 2]
            for i in 1..<(n - 1) {
                tangent[i] = secant[i - 1] * secant[i] <= 0 ? 0 : (secant[i - 1] + secant[i]) / 2
            }
            for i in 0..<(n - 1) where secant[i] != 0 {
                let a = tangent[i] / secant[i], b = tangent[i + 1] / secant[i]
                let s = a * a + b * b
                if s > 9 {
                    let t = 3 / s.squareRoot()
                    tangent[i] = t * a * secant[i]
                    tangent[i + 1] = t * b * secant[i]
                }
            }
            if let baseline {
                p.move(to: CGPoint(x: minX, y: baseline))
                p.addLine(to: all[0])
            } else {
                p.move(to: all[0])
            }
            for i in 0..<(n - 1) {
                let h = all[i + 1].x - all[i].x
                let c1 = CGPoint(x: all[i].x + h / 3, y: all[i].y + tangent[i] * h / 3)
                let c2 = CGPoint(x: all[i + 1].x - h / 3, y: all[i + 1].y - tangent[i + 1] * h / 3)
                p.addCurve(to: all[i + 1], control1: c1, control2: c2)
            }
            if let baseline {
                p.addLine(to: CGPoint(x: maxX, y: baseline))
                p.closeSubpath()
            }
        }
    }
}
