import SwiftUI

// The cost of buffering made visible: the delay everything plays at, who sets it, and where to
// change it (main window footer → details popover; Settings; Advanced Speaker Options).

/// "Delay 0.56 s · set by MacBook Air" — shown while any speaker is active; opens the details.
struct DelayLine: View {
    @Bindable var model: AppModel
    var openSettings: () -> Void
    var openAdvanced: () -> Void
    @State private var showDetails = false

    var body: some View {
        Button { showDetails.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: "clock")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                (Text("Delay \(NetworkLatency.format(model.presentationDelay))").fontWeight(.semibold)
                    + Text(setBy).foregroundColor(.secondary))
                    .font(.system(size: 11))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                Text(model.networkLatency.title)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(Theme.controlFill))
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.controlFill.opacity(0.6)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Why everything plays this late, and how to change it")
        .accessibilityLabel("Delay \(NetworkLatency.format(model.presentationDelay))\(setBy)")
        .popover(isPresented: $showDetails, arrowEdge: .top) {
            DelayDetailsView(model: model,
                             openSettings: { showDetails = false; openSettings() },
                             openAdvanced: { showDetails = false; openAdvanced() })
        }
    }

    private var setBy: String {
        guard let source = model.delaySource else { return "" }
        return " · set by \(source.speakerName)"
    }
}

/// The details popover: what the delay is made of, the preset, links to the other controls.
struct DelayDetailsView: View {
    @Bindable var model: AppModel
    var openSettings: () -> Void
    var openAdvanced: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Delay \(NetworkLatency.format(model.presentationDelay))")
                .font(.system(size: 15, weight: .semibold))
            Text("Every speaker plays what this Mac plays \(NetworkLatency.format(model.presentationDelay)) later, so that all of them are in sync. The speaker that needs the most time sets it for all.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !model.delayEntries.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(model.delayEntries.enumerated()), id: \.element.id) { index, entry in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: index == 0 && model.delaySource != nil ? "arrowtriangle.right.fill" : "circle.fill")
                                .font(.system(size: index == 0 ? 8 : 4))
                                .foregroundStyle(index == 0 ? Theme.accent : Color.secondary)
                                .frame(width: 10)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(entry.source.speakerName).font(.system(size: 12, weight: index == 0 ? .semibold : .regular)).lineLimit(1)
                                Text(entry.source.causeText).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 6)
                            Text(NetworkLatency.format(entry.source.required)).font(.system(size: 11.5).monospacedDigit())
                        }
                    }
                    HStack(spacing: 6) {
                        Color.clear.frame(width: 10, height: 1)
                        Text("plus \(NetworkLatency.milliseconds(model.engine.captureAllowance)) to capture the audio")
                            .font(.system(size: 10.5)).foregroundStyle(.secondary)
                    }
                }
                .padding(9)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.controlFill))
            }
            Divider()
            Text("Network speaker latency").font(.system(size: 12, weight: .semibold))
            Picker("Network speaker latency", selection: $model.networkLatency) {
                ForEach(NetworkLatency.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Text(NetworkLatencyText.summary(model.networkLatency) + " Lower plays sooner; if a speaker drops out, choose a higher setting.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("Per-Speaker Buffers…", action: openAdvanced)
                Spacer()
                Button("Settings…", action: openSettings)
            }
            .controlSize(.small)
        }
        .padding(14)
        .frame(width: 340)
    }
}

enum NetworkLatencyText {
    /// "AirPlay speakers buffer 0.50 s, SyncCast Satellites 0.25 s." (from the one table)
    static func summary(_ p: NetworkLatency) -> String {
        "AirPlay speakers buffer \(NetworkLatency.format(p.buffer(for: .otherAirPlay))), SyncCast Satellites \(NetworkLatency.format(p.buffer(for: .satellite)))."
    }

    static func option(_ p: NetworkLatency) -> String {
        "AirPlay \(NetworkLatency.format(p.buffer(for: .otherAirPlay))) · SyncCast Satellite \(NetworkLatency.format(p.buffer(for: .satellite)))"
    }
}

/// Settings › Network Speakers.
struct NetworkLatencySection: View {
    @Bindable var model: AppModel

    var body: some View {
        Section {
            Picker(selection: $model.networkLatency) {
                ForEach(NetworkLatency.allCases) { p in
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(p.title) — \(p.subtitle)")
                        Text(NetworkLatencyText.option(p))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .tag(p)
                }
            } label: {
                Text("Network speaker latency")
            }
            .pickerStyle(.radioGroup)
            Text("Network speakers buffer audio to ride out network hiccups, and every speaker plays that much later so all stay in sync — the speaker that needs the most sets the delay for all. Changes apply at once. A speaker can have its own buffer in Advanced Speaker Options.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } header: {
            Text("Network Speakers")
        }
    }
}

/// Advanced Speaker Options: "Use the default" or the speaker's own buffer.
struct SpeakerBufferRow: View {
    let model: AppModel
    let speaker: SpeakerModel

    private var value: Binding<Double> {
        Binding(get: { speaker.networkBufferOverride ?? model.presetBuffer(for: speaker) ?? 0.5 },
                set: { model.setNetworkBuffer(speaker, ($0 * 100).rounded() / 100) })
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Text("Buffer")
                .font(.system(size: 12, weight: .medium))
                .frame(width: 44, alignment: .leading)
            if let own = speaker.networkBufferOverride {
                HStack(spacing: 6) {
                    Text("0.1 s").font(.system(size: 10)).foregroundStyle(.tertiary)
                    LineSlider(value: value, range: NetworkLatency.overrideRange, active: true, step: 0.01,
                               accessibilityLabel: "\(speaker.name) buffer",
                               accessibilityValue: NetworkLatency.milliseconds(own))
                        .help("This speaker's own buffer: less plays sooner, more rides out network hiccups.")
                    Text("2 s").font(.system(size: 10)).foregroundStyle(.tertiary)
                }
                Text(NetworkLatency.milliseconds(own))
                    .font(.system(size: 12).monospacedDigit())
                    .frame(width: 58, alignment: .trailing)
                Button("Use Default") { model.setNetworkBuffer(speaker, nil) }
                    .controlSize(.small)
            } else {
                Text("Default — \(NetworkLatency.milliseconds(model.presetBuffer(for: speaker) ?? 0)) (\(model.networkLatency.title))")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button("Customize") { model.setNetworkBuffer(speaker, model.presetBuffer(for: speaker)) }
                    .controlSize(.small)
                    .help("Give this speaker its own buffer instead of the Network speaker latency setting")
            }
        }
    }
}
