import SwiftUI

struct AdvancedView: View {
    let model: AppModel
    let copyStatistics: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 10) {
                    if model.speakers.isEmpty {
                        Text("No speakers yet.")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(40)
                    }
                    ForEach(model.speakers) { speaker in
                        AdvancedSpeakerCard(model: model, speaker: speaker)
                    }
                }
                .padding(16)
            }
            Rectangle().fill(Theme.separator).frame(height: 1)
            HStack(spacing: 12) {
                Text("Sync shifts one speaker against the others. Positive values play it later.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button("Copy Statistics", action: copyStatistics)
                    .help("Copy a diagnostic report for every speaker to the clipboard")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .frame(minWidth: 560, idealWidth: 580, minHeight: 300, idealHeight: 560)
        .background(Theme.windowBackground)
    }
}

private struct AdvancedSpeakerCard: View {
    let model: AppModel
    let speaker: SpeakerModel
    @State private var fieldText = ""
    @State private var confirmForget = false
    @FocusState private var fieldFocused: Bool

    /// Slider position p ∈ [−1, 1] ↔ trim = sign(p)·p²·1 s: fine near zero (1 pt ≈ 0.1 ms),
    /// coarse at the ends where only gross latency errors live.
    private var position: Binding<Double> {
        Binding(get: {
            let s = speaker.syncOffset / AppModel.syncOffsetRange.upperBound
            return s >= 0 ? s.squareRoot() : -(-s).squareRoot()
        }, set: { p in
            let ms = (p * abs(p) * AppModel.syncOffsetRange.upperBound * 1000).rounded()
            model.setSyncOffset(speaker, ms / 1000)
        })
    }

    private var milliseconds: Binding<Int> {
        Binding(get: { Int((speaker.syncOffset * 1000).rounded()) },
                set: { model.setSyncOffset(speaker, Double($0) / 1000) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                SpeakerIconTile(icon: speaker.info.icon, phase: speaker.phase)
                VStack(alignment: .leading, spacing: 1) {
                    Text(speaker.name)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(speaker.name)
                    Text(statusLine)
                        .font(.system(size: 11))
                        .foregroundStyle(statusColor)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Toggle("Hide Speaker", isOn: Binding(get: { speaker.hidden }, set: { model.setHidden(speaker, $0) }))
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12))
            }

            HStack(alignment: .center, spacing: 10) {
                Text("Sync")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 44, alignment: .leading)
                HStack(spacing: 6) {
                    Text("−1 s").font(.system(size: 10)).foregroundStyle(.tertiary)
                    LineSlider(value: position, range: -1...1, fillOrigin: 0, active: speaker.syncOffset != 0,
                               step: 0.02, accessibilityLabel: "\(speaker.name) sync",
                               accessibilityValue: AppModel.formatOffset(speaker.syncOffset))
                        .help("Drag for coarse changes; type a value or use the arrows for 1 ms steps.")
                    Text("+1 s").font(.system(size: 10)).foregroundStyle(.tertiary)
                }
                HStack(spacing: 2) {
                    TextField("0", text: $fieldText)
                        .font(.system(size: 12).monospacedDigit())
                        .multilineTextAlignment(.trailing)
                        .frame(width: 50)
                        .textFieldStyle(.roundedBorder)
                        .focused($fieldFocused)
                        .onSubmit(commitField)
                        .accessibilityLabel("\(speaker.name) sync in milliseconds")
                    Text("ms").font(.system(size: 11)).foregroundStyle(.secondary)
                    Stepper("Sync", value: milliseconds, in: -1000...1000, step: 1)
                        .labelsHidden()
                }
                Button("Default") { model.setSyncOffset(speaker, 0) }
                    .disabled(speaker.syncOffset == 0)
                    .controlSize(.small)
            }
            .padding(.leading, 42)

            if speaker.info.networkClass != nil && speaker.isActivatable {
                SpeakerBufferRow(model: model, speaker: speaker)
                    .padding(.leading, 42)
                if let note = bufferNote {
                    Text(note)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.warning)
                        .padding(.leading, 42 + 54)
                }
            }

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "chart.bar.xaxis")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                Text(speaker.statistics.isEmpty ? " " : speaker.statistics)
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .textSelection(.enabled)
            }
            .padding(.leading, 42 + 54)

            if speaker.info.usesAirPlay2 && speaker.isActivatable {
                pairingRow
                    .padding(.leading, 42 + 54)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .opacity(speaker.hidden ? 0.7 : 1)
        .card()
        .onAppear(perform: syncField)
        .onChange(of: speaker.syncOffset) { syncField() }
        .onChange(of: fieldFocused) { if !fieldFocused { commitField() } }
    }

    /// AirPlay 2 pairing state, the experimental note, and "Forget Pairing…".
    private var pairingRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "key")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
            VStack(alignment: .leading, spacing: 2) {
                Text(speaker.hasStoredPairing ? "AirPlay 2 · paired with this Mac"
                     : speaker.info.pairsWithCode ? "AirPlay 2 · pairs once, with a code it shows, when you first play to it"
                     : speaker.info.requiresPassword ? "AirPlay 2 · pairs with its password"
                     : "AirPlay 2 · no pairing needed")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                if let note = speaker.info.experimentalNote {
                    Text(note)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            if speaker.hasStoredPairing {
                Button("Forget Pairing…") { confirmForget = true }
                    .controlSize(.small)
                    .help("Forget this Mac’s AirPlay pairing with \(speaker.name); playing to it again shows a new code")
                    .confirmationDialog("Forget the AirPlay pairing with “\(speaker.name)”?", isPresented: $confirmForget) {
                        Button("Forget Pairing", role: .destructive) { model.forgetPairing(speaker) }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("SyncCast stops playing to it. The next time you play to it, it shows a new code to type here.")
                    }
            }
        }
    }

    /// The speaker asks for more than its buffer, or its stream shows gaps.
    private var bufferNote: String? {
        if let entry = model.delayEntries.first(where: { $0.id == speaker.id }),
           case .speakerMinimum = entry.source.cause {
            return "The speaker itself asks for \(NetworkLatency.milliseconds(entry.source.required))."
        }
        return speaker.latencyHint
    }

    private var statusLine: String {
        var parts = [speaker.detail]
        if speaker.hidden { parts.insert("Hidden", at: 0) }
        switch speaker.phase {
        case .off: if let reason = speaker.info.unsupportedReason { parts.insert(reason, at: 0) }
        case .connecting: parts.insert("Connecting…", at: 0)
        case .reconnecting(let reason): parts.insert("Reconnecting… (\(reason))", at: 0)
        case .waiting: break
        case .passwordNeeded(let reason): parts.insert("Password needed (\(reason))", at: 0)
        case .pairingNeeded(let reason): parts.insert(reason, at: 0)
        case .playing: parts.insert("Playing", at: 0)
        case .failed(let reason): parts.insert(reason, at: 0)
        }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var statusColor: Color {
        switch speaker.phase {
        case .failed: return Theme.danger
        case .reconnecting: return Theme.warning
        case .waiting: return .secondary
        case .passwordNeeded, .pairingNeeded: return Theme.warning
        case .playing, .connecting: return Theme.accent
        case .off: return .secondary
        }
    }

    private func syncField() {
        guard !fieldFocused else { return }
        let ms = Int((speaker.syncOffset * 1000).rounded())
        fieldText = ms > 0 ? "+\(ms)" : (ms < 0 ? "−\(-ms)" : "0")
    }

    private func commitField() {
        let cleaned = fieldText.replacingOccurrences(of: "ms", with: "")
            .replacingOccurrences(of: "−", with: "-")
            .trimmingCharacters(in: .whitespaces)
        if let value = Double(cleaned) {
            model.setSyncOffset(speaker, value / 1000)
        }
        syncField()
    }
}
