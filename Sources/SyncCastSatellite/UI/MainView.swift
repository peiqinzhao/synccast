import AppKit
import LocalOutputKit
import SwiftUI

enum MainTab: String, Hashable { case speaker, remote }

struct MainView: View {
    let model: SatelliteModel
    let actions: MainActions

    private var tab: Binding<MainTab> {
        Binding(get: { MainTab(rawValue: model.settings.lastTab) ?? .speaker },
                set: { model.settings.lastTab = $0.rawValue })
    }

    var body: some View {
        VStack(spacing: 0) {
            TabSwitcher(selection: tab, tabs: [(.speaker, "Speaker", "hifispeaker.fill"),
                                               (.remote, "Remote", "slider.horizontal.3")])
                .padding(.bottom, 12)
            switch tab.wrappedValue {
            case .speaker:
                SpeakerPane(model: model, actions: actions)
            case .remote:
                RemotePane(remote: model.remote, actions: actions)
            }
            FooterView(model: model, remote: model.remote, tab: tab.wrappedValue, actions: actions)
        }
        .padding(.top, 2)
        .frame(width: Theme.mainWidth)
        .fixedSize(horizontal: false, vertical: true)
        .background(GeometryReader { Color.clear.preference(key: IdealHeightKey.self, value: $0.size.height) })
        .onPreferenceChange(IdealHeightKey.self) { height in
            MainActor.assumeIsolated { actions.idealHeightChanged(height) }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Theme.windowBackground)
    }
}

private struct IdealHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

// MARK: - Speaker pane

struct SpeakerPane: View {
    let model: SatelliteModel
    let actions: MainActions

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HeroCard(model: model, actions: actions)
            VStack(alignment: .leading, spacing: 7) {
                SectionLabel("Output")
                OutputCard(model: model, actions: actions)
            }
            .padding(.top, 16)
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 4)
    }
}

/// Top card: what this speaker is doing (waiting / receiving / problem) and its volume.
private struct HeroCard: View {
    let model: SatelliteModel
    let actions: MainActions

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                artwork
                VStack(alignment: .leading, spacing: 3) {
                    titleText
                    if let subtitle = subtitleText {
                        Text(subtitle)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help(subtitle)
                    }
                    statusLine
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let problem = model.problems.first {
                ProblemCallout(problem: problem, model: model, actions: actions)
            } else if model.session == nil, model.receiverPhase == .running {
                waitingHint
            }

            VolumeRow(value: Binding(get: { Double(model.volume) }, set: { model.setVolume(Float($0)) }),
                      active: model.session != nil, label: "Speaker volume", trailingPercent: true,
                      onEditingChanged: { model.setVolumeAdjusting($0) })
                .help(volumeHelp)
                .padding(.horizontal, 2)
                .padding(.bottom, 2)
        }
        .padding(12)
        .headerCard()
        .accessibilityElement(children: .contain)
    }

    // MARK: Parts

    @ViewBuilder private var artwork: some View {
        let size: CGFloat = 60
        if model.session != nil, let image = model.track.artwork {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fill)
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.black.opacity(0.08), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.18), radius: 3, y: 1.5)
                .accessibilityLabel("Album artwork")
        } else if model.session != nil {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Theme.accentGradient)
                .overlay(
                    Image(systemName: model.track.hasText ? "music.note" : "waveform")
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(.white)
                        .symbolEffect(.variableColor.iterative.reversing, options: .speed(0.5), isActive: !model.track.hasText && model.playback == .playing)
                )
                .frame(width: size, height: size)
                .shadow(color: Theme.accent.opacity(0.30), radius: 3, y: 1.5)
                .accessibilityHidden(true)
        } else {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Theme.markTile)
                .overlay(SatelliteMark(litArcs: model.receiverPhase == .running ? 1 : 0).padding(11))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.headerStroke, lineWidth: 1))
                .frame(width: size, height: size)
        }
    }

    @ViewBuilder private var titleText: some View {
        let text: String = {
            if model.session != nil {
                if let t = model.track.title, !t.isEmpty { return t }
                return model.track.hasText ? "Unknown Title" : "Receiving Audio"
            }
            return model.advertisedName.isEmpty ? model.configuredName : model.advertisedName
        }()
        Text(text)
            .font(.system(size: 15, weight: .semibold))
            .lineLimit(2)
            .truncationMode(.tail)
            .fixedSize(horizontal: false, vertical: true)
            .help(text)
            .accessibilityAddTraits(.isHeader)
    }

    private var subtitleText: String? {
        if model.session != nil { return model.track.subtitle }
        if model.receiverPhase == .running {
            if let registered = model.registeredNameIfDifferent { return "Shown as “\(registered)”" }
            if model.autoRenamedFrom != nil { return "Renamed: “\(model.configuredName)” is taken" }
        }
        return nil
    }

    @ViewBuilder private var statusLine: some View {
        HStack(spacing: 5) {
            if let s = model.session {
                switch model.playback {
                case .connecting:
                    ProgressView().controlSize(.mini)
                    Text("Connecting to \(s.senderName)…")
                case .playing where model.clockMissing:
                    StatusDot(color: Theme.warning)
                    Text("Connected to \(s.senderName) — nothing playable yet")
                case .playing:
                    StatusDot(color: Theme.accent)
                    (Text("Playing from ").foregroundColor(.secondary) + Text(s.senderName).foregroundColor(Theme.accent).fontWeight(.medium))
                case .paused:
                    Image(systemName: "pause.fill").font(.system(size: 9)).foregroundStyle(.secondary)
                    Text("Paused · \(s.senderName)")
                }
            } else {
                switch model.receiverPhase {
                case .starting, .stopped:
                    ProgressView().controlSize(.mini)
                    Text("Starting…")
                case .failed:
                    Image(systemName: "exclamationmark.circle.fill").font(.system(size: 10)).foregroundStyle(Theme.danger)
                    Text("Not available as a speaker").foregroundStyle(Theme.danger)
                case .running:
                    StatusDot(color: Theme.accent, pulsing: true)
                    Text("Waiting for a sender")
                }
            }
        }
        .font(.system(size: 11.5))
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.tail)
    }

    private var waitingHint: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Choose “\(model.advertisedName)” in SyncCast, or in the AirPlay menu on an iPhone, iPad or Mac.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !model.nameConflicts.isEmpty && model.autoRenamedFrom == nil {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10)).foregroundStyle(Theme.warning)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Another speaker on this network is also called “\(model.advertisedName)”, so senders list two.")
                            .font(.system(size: 11.5))
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Rename This Mac…", action: actions.openSettings)
                            .buttonStyle(.link)
                            .font(.system(size: 11.5))
                    }
                }
            }
        }
        .padding(.horizontal, 2)
    }

    private var volumeHelp: String {
        var text = "Volume of this speaker."
        if let s = model.session {
            text += model.lastVolumeOrigin == .sender ? " Last set by \(s.senderName)." : " Last set on this Mac."
            text += " The sender can change it too; your change here stays until it does."
        }
        return text
    }
}

private struct ProblemCallout: View {
    let problem: SatelliteProblem
    let model: SatelliteModel
    let actions: MainActions

    var body: some View {
        Callout(kind: problem.severity == .danger ? .danger : .warning, icon: icon, title: problem.title,
                text: problem.message, primary: primary, secondary: secondary)
    }

    private var icon: String {
        switch problem.kind {
        case .localNetwork, .noClock: return "network.slash"
        case .noOutput, .outputFailed: return "speaker.slash.fill"
        case .notAdvertised: return "antenna.radiowaves.left.and.right.slash"
        default: return "exclamationmark.triangle.fill"
        }
    }

    private var primary: CalloutAction? {
        switch problem.kind {
        case .localNetwork, .noClock:
            return CalloutAction(title: "Open Privacy Settings", action: actions.openLocalNetworkSettings)
        case .portInUse:
            return CalloutAction(title: "Use Automatic Port") { model.setPortSetting(0) }
        case .receiverFailed:
            return CalloutAction(title: "Try Again") { model.restartReceiver() }
        case .noOutput, .outputFailed:
            return CalloutAction(title: "Use System Default") { model.selectOutput(.systemDefault) }
        case .notAdvertised:
            return nil
        }
    }

    private var secondary: CalloutAction? {
        switch problem.kind {
        case .noClock: return CalloutAction(title: "Diagnostics", action: actions.openDiagnostics)
        case .portInUse, .receiverFailed: return CalloutAction(title: "Settings…", action: actions.openSettings)
        case .outputFailed:
            if model.settings.output == .systemDefault { return nil }
            return CalloutAction(title: "Try Again") {
                if case .device(let uid, let name) = model.settings.output {
                    model.selectOutput(.systemDefault)
                    model.selectOutput(.device(uid: uid, name: name))
                }
            }
        default: return nil
        }
    }
}

// MARK: - Output card

private struct OutputCard: View {
    let model: SatelliteModel
    let actions: MainActions
    @State private var anchor = ViewAnchor()
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                if let view = anchor.view { actions.showOutputMenu(view) }
            } label: {
                HStack(spacing: 10) {
                    SymbolTile(symbol: device?.symbolName ?? "speaker.slash", active: isPlaying,
                               soft: model.outputStatus.phase == .starting)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(device?.name ?? "No Output")
                            .font(.system(size: 13, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        detailLine
                    }
                    Spacer(minLength: 6)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.trailing, 4)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 9)
                .background(Color.primary.opacity(hovering ? 0.04 : 0))
                .contentShape(Rectangle())
                .background(AnchorRepresentable(anchor: anchor))
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .help("Choose where received audio plays")
            .accessibilityLabel("Output: \(device?.name ?? "none")")

            if let fallback = model.outputStatus.fallback, model.outputStatus.device != nil {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Theme.warning)
                    Text("\(fallback.wantedName) \(fallback.reason). Playing here until it's back.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 9)
                .padding(.leading, 42)
            }

            Rectangle().fill(Theme.separator).frame(height: 1).padding(.leading, 12)
            SyncTrimRow(model: model)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
        }
        .card()
    }

    private var device: OutputDevice? { model.outputStatus.device }

    private var isPlaying: Bool {
        if case .playing = model.outputStatus.phase { return true }
        if case .switching = model.outputStatus.phase { return true }
        return false
    }

    @ViewBuilder private var detailLine: some View {
        Group {
            switch model.outputStatus.phase {
            case .starting:
                Text("Starting…").foregroundStyle(Theme.accent)
            case .switching:
                Text("Switching…").foregroundStyle(Theme.accent)
            case .playing:
                (Text("Playing").foregroundColor(Theme.accent).fontWeight(.medium) + Text(" · \(detail)"))
            case .failed(let reason):
                Text(reason.prefix(1).uppercased() + reason.dropFirst()).foregroundStyle(Theme.danger)
            case .noDevice:
                Text("Connect speakers or headphones").foregroundStyle(Theme.danger)
            case .idle:
                Text(detail)
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.tail)
    }

    private var detail: String {
        var parts: [String] = []
        if model.settings.output == .systemDefault { parts.append("System Default") }
        if let d = device { parts.append(d.transport.displayName) }
        if model.outputStatus.phase == .playing, let lock = model.lock, lock.isLocked {
            parts.append("in sync")
        }
        return parts.joined(separator: " · ")
    }
}

/// Per-receiver trim for outputs whose real latency differs from what macOS reports.
struct SyncTrimRow: View {
    let model: SatelliteModel
    @State private var fieldText = ""
    @FocusState private var fieldFocused: Bool

    /// Slider position p ∈ [−1, 1] ↔ trim = sign(p)·p²·1 s (fine near zero, coarse at the ends).
    private var position: Binding<Double> {
        Binding(get: {
            let s = Double(model.trimMs) / 1000
            return s >= 0 ? s.squareRoot() : -(-s).squareRoot()
        }, set: { p in
            model.setTrim(ms: Int((p * abs(p) * 1000).rounded()))
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text("Sync")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 32, alignment: .leading)
                LineSlider(value: position, range: -1...1, fillOrigin: 0, active: model.trimMs != 0, step: 0.02,
                           accessibilityLabel: "Sync trim", accessibilityValue: Self.format(model.trimMs))
                    .help("Drag for coarse changes; type a value or use the arrows for 1 ms steps.")
                HStack(spacing: 2) {
                    TextField("0", text: $fieldText)
                        .font(.system(size: 12).monospacedDigit())
                        .multilineTextAlignment(.trailing)
                        .frame(width: 48)
                        .textFieldStyle(.roundedBorder)
                        .focused($fieldFocused)
                        .onSubmit(commit)
                        .accessibilityLabel("Sync trim in milliseconds")
                    Text("ms").font(.system(size: 11)).foregroundStyle(.secondary)
                    Stepper("Sync trim", value: Binding(get: { model.trimMs }, set: { model.setTrim(ms: $0) }),
                            in: SatelliteSettings.trimRangeMs, step: 1)
                        .labelsHidden()
                }
            }
            Text(model.trimMs == 0
                 ? "If this speaker sounds early or late next to the others, shift it here."
                 : (model.trimMs > 0 ? "Plays \(model.trimMs) ms later than the others." : "Plays \(-model.trimMs) ms earlier than the others."))
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .padding(.leading, 40)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear(perform: syncField)
        // Always mirror external changes (slider, stepper, another window); typing does not
        // change `trimMs` until it is committed, so this never fights the keyboard.
        .onChange(of: model.trimMs) { fieldText = Self.fieldString(model.trimMs) }
        .onChange(of: fieldFocused) { if !fieldFocused { commit() } }
    }

    static func format(_ ms: Int) -> String { ms > 0 ? "+\(ms) ms" : (ms < 0 ? "−\(-ms) ms" : "0 ms") }

    private func syncField() {
        guard !fieldFocused else { return }
        fieldText = Self.fieldString(model.trimMs)
    }

    static func fieldString(_ ms: Int) -> String { ms > 0 ? "+\(ms)" : (ms < 0 ? "−\(-ms)" : "0") }

    private func commit() {
        let cleaned = fieldText.replacingOccurrences(of: "ms", with: "")
            .replacingOccurrences(of: "−", with: "-")
            .replacingOccurrences(of: "+", with: "")
            .trimmingCharacters(in: .whitespaces)
        if let value = Double(cleaned) { model.setTrim(ms: Int(value.rounded())) }
        fieldText = Self.fieldString(model.trimMs)
    }
}

// MARK: - Footer

private struct FooterView: View {
    let model: SatelliteModel
    let remote: RemoteController
    let tab: MainTab
    let actions: MainActions

    var body: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(dotColor)
                .frame(width: 7, height: 7)
            Text(status)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 6)
            iconButton("waveform.path.ecg", help: "Diagnostics", action: actions.openDiagnostics)
            iconButton("gearshape", help: "Settings", action: actions.openSettings)
        }
        .padding(.leading, 18)
        .padding(.trailing, 12)
        .padding(.top, 10)
        .padding(.bottom, 10)
    }

    private func iconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle())
        .help(help)
        .accessibilityLabel(help)
    }

    private var dotColor: Color {
        if tab == .remote {
            switch remote.connection {
            case .connected: return Theme.accent
            case .reconnecting: return Theme.warning
            default: return Color.secondary.opacity(0.4)
            }
        }
        if model.problems.contains(where: { $0.severity == .danger }) { return Theme.danger }
        if model.session != nil { return Theme.accent }
        if model.receiverPhase == .running && model.isAdvertised { return Theme.accent.opacity(0.5) }
        return Color.secondary.opacity(0.4)
    }

    private var status: String {
        if tab == .remote { return remoteStatus }
        if let p = model.problems.first(where: { $0.severity == .danger }) { return p.title }
        switch model.receiverPhase {
        case .stopped, .starting: return "Starting the speaker…"
        case .failed: return "Not available as a speaker"
        case .running: break
        }
        if let s = model.session {
            if model.playback == .paused { return "Paused by \(s.senderName)" }
            if let lock = model.lock, lock.isLocked, let d = model.outputStatus.device {
                return "In sync on \(d.name) · ±\(Self.ms(lock.meanAbsErrorSeconds))"
            }
            return "Locking to the sender's clock…"
        }
        if !model.isAdvertised { return "Announcing “\(model.advertisedName)” on the network…" }
        var text = "Visible as “\(model.advertisedName)”"
        if model.hasPassword { text += " · password" }
        return text
    }

    private var remoteStatus: String {
        guard let endpoint = remote.selected else {
            return remote.senders.isEmpty ? "Looking for SyncCast on this network…" : "Choose a SyncCast to control"
        }
        switch remote.connection {
        case .connected:
            let speakers = remote.state?.speakers ?? []
            let playing = speakers.filter { $0.state == .playing }.count
            return "Controlling \(endpoint.name) · \(playing) of \(speakers.count) speakers playing"
        case .connecting: return "Connecting to \(endpoint.name)…"
        case .reconnecting: return "Reconnecting to \(endpoint.name)…"
        case .needsPairing: return "Not paired with \(endpoint.name)"
        case .disconnected: return remote.selectedIsOnline ? "Not connected" : "\(endpoint.name) is offline"
        }
    }

    static func ms(_ seconds: Double) -> String {
        seconds < 0.001 ? String(format: "%.0f µs", seconds * 1e6) : String(format: "%.1f ms", seconds * 1000)
    }
}
