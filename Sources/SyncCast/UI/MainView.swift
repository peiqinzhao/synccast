import AppKit
import SwiftUI
import SyncCastCore

/// Window-level actions the SwiftUI views cannot perform themselves (menus, other windows).
@MainActor
struct MainActions {
    var showSourceMenu: (NSView) -> Void = { _ in }
    var openEffects: () -> Void = {}
    var openAdvanced: () -> Void = {}
    var openSettings: () -> Void = {}
    var openPrivacySettings: (CapturePermissionKind) -> Void = { _ in }
    /// The content's natural height changed; the window controller resizes the window.
    var idealHeightChanged: (CGFloat) -> Void = { _ in }
}

/// Weak handle on an AppKit view inside the SwiftUI hierarchy (to anchor NSMenus).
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

struct MainView: View {
    let model: AppModel
    let actions: MainActions
    @State private var cardHeight: CGFloat = 130

    var body: some View {
        VStack(spacing: 0) {
            SourceCard(model: model, actions: actions)
                .padding(.horizontal, 14)
                .padding(.top, 4)
                .background(GeometryReader { Color.clear.preference(key: CardHeightKey.self, value: $0.size.height) })
                .onPreferenceChange(CardHeightKey.self) { cardHeight = $0 }
            // Title bar (28) + footer (~40, ~74 with the delay line) + breathing room above/below the window.
            SpeakerListView(model: model, actions: actions, reservedHeight: cardHeight + 28 + (model.delayEntries.isEmpty ? 40 : 74) + 40)
            FooterView(model: model, actions: actions)
        }
        .frame(width: Theme.mainWidth)
        // Report the natural height instead of driving the window through constraints: the
        // window is sized by AppDelegate after layout, clamped to the screen (a window that cannot
        // take the size SwiftUI asks for would otherwise renegotiate forever).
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

// MARK: - Source card

private struct SourceCard: View {
    let model: AppModel
    let actions: MainActions
    @State private var anchor = ViewAnchor()
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                if let view = anchor.view { actions.showSourceMenu(view) }
            } label: {
                HStack(spacing: 11) {
                    SourceIconView(selection: model.source, size: 40)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundStyle(model.source == nil ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Color.primary))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        subtitle
                    }
                    Spacer(minLength: 6)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.trailing, 4)
                }
                .padding(6)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.primary.opacity(hovering ? 0.06 : 0))
                )
                .contentShape(Rectangle())
                .background(AnchorRepresentable(anchor: anchor))
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .help("Choose what to send")
            .accessibilityLabel("Source: \(title)")
            .accessibilityHint("Opens the source menu")

            if let callout {
                callout
            }

            ForEach(model.feedbackLinks) { link in
                FeedbackBanner(link: link, problem: model.feedbackProblem)
            }

            ForEach(notices, id: \.text) { notice in
                NoticeLine(icon: notice.icon, text: notice.text, warning: notice.warning)
            }

            HStack(spacing: 10) {
                LevelMeterView(left: model.meter.left, right: model.meter.right,
                               holdLeft: model.meter.holdLeft, holdRight: model.meter.holdRight,
                               dimmed: model.sourceState != .capturing)
                    .frame(height: 13)
                EffectsButton(active: effectsActive, action: actions.openEffects)
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 2)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.headerGradient))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.headerStroke, lineWidth: 1))
    }

    private var title: String { model.source?.name ?? "Choose a Source" }

    /// Facts about the source the user must not miss: a shared host app (the source cannot be
    /// separated from it). Remote-desktop apps paused by the feedback guard get their own banner.
    private var notices: [(icon: String, text: String, warning: Bool)] {
        var list: [(icon: String, text: String, warning: Bool)] = []
        if let host = model.sourceAudioHost, let name = model.source?.name {
            list.append(("square.on.square", "\(name) runs inside \(host) — everything \(host) plays is included.", false))
        }
        return list
    }

    private var effectsActive: Bool {
        let e = model.effects
        return (e.eqEnabled && !e.isFlat) || e.masterVolume < 0.995 || abs(e.balance) > 0.005
    }

    @ViewBuilder private var subtitle: some View {
        HStack(spacing: 5) {
            switch model.sourceState {
            case .starting, .requestingPermission:
                ProgressView().controlSize(.mini)
                Text(model.sourceState == .starting ? "Starting…" : "Waiting for permission…")
            case .capturing:
                Circle().fill(Theme.accent).frame(width: 6, height: 6)
                Text(kindDescription)
            case .needsPermission:
                Text("Permission needed").foregroundStyle(Theme.warning)
            case .waiting(let why):
                Image(systemName: "hourglass").font(.system(size: 9.5, weight: .semibold))
                Text(why)
            case .failed:
                Text("Not capturing").foregroundStyle(Theme.danger)
            case .none:
                Text(model.source == nil ? "An app, the whole Mac, or an input" : kindDescription)
            }
        }
        .font(.system(size: 11.5))
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }

    private var kindDescription: String {
        switch model.source?.spec {
        case .systemWide: return "Everything this Mac plays"
        case .application: return "Application audio"
        case .inputDevice: return "Input device"
        case nil: return ""
        }
    }

    private var callout: Callout? {
        switch model.sourceState {
        case .needsPermission(let kind, let canAsk) where canAsk:
            let text = kind == .systemAudio
                ? "To send what this Mac plays, SyncCast needs your permission to capture its audio."
                : "To use an audio input device, SyncCast needs your permission."
            return Callout(kind: .warning, icon: "lock.shield", text: text,
                           primary: ("Allow…", { model.retryCapture() }), secondary: nil)
        case .needsPermission(let kind, _):
            let text = kind == .systemAudio
                ? "SyncCast needs permission to capture audio from your Mac. Turn it on in System Settings › Privacy & Security."
                : "SyncCast needs permission to use audio input devices. Turn it on in System Settings › Privacy & Security."
            return Callout(kind: .warning, icon: "lock.shield", text: text, primary: ("Open System Settings", { actions.openPrivacySettings(kind) }),
                           secondary: ("Try Again", { model.retryCapture() }))
        case .failed(let reason):
            return Callout(kind: .danger, icon: "exclamationmark.triangle.fill", text: "Couldn't capture \(model.source?.name ?? "audio"): \(reason)",
                           primary: ("Try Again", { model.retryCapture() }), secondary: nil)
        default:
            return nil
        }
    }
}

/// One informational line under the source (no buttons).
private struct NoticeLine: View {
    let icon: String
    let text: String
    let warning: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(warning ? Theme.warning : Theme.accent)
                .frame(width: 14)
            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(.primary.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(warning ? Theme.warningSoft : Theme.accentSoft))
        .padding(.horizontal, 6)
        .accessibilityElement(children: .combine)
    }
}

/// The feedback guard at work: a banner of its own in the source card (an icon, a title, why).
private struct FeedbackBanner: View {
    let link: FeedbackLink
    let problem: String?

    var body: some View {
        let tint = problem == nil ? Theme.guardTint : Theme.warning
        HStack(alignment: .top, spacing: 10) {
            ZStack {
                Circle().fill(tint)
                Image(systemName: problem == nil ? "speaker.slash.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(FeedbackGuard.bannerTitle(link, problem: problem))
                    .font(.system(size: 12.5, weight: .semibold))
                Text(FeedbackGuard.bannerText(link, problem: problem))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.primary.opacity(0.8))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(problem == nil ? Theme.guardSoft : Theme.warningSoft))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(problem == nil ? Theme.guardStroke : Theme.warning.opacity(0.5), lineWidth: 1))
        .padding(.horizontal, 6)
        .accessibilityElement(children: .combine)
    }
}

/// A one-line mark under a speaker's name (feedback guard, latency hint).
private struct RowMark: View {
    let icon: String
    let text: String
    let tint: Color

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 9.5, weight: .semibold))
            Text(text).font(.system(size: 10.5, weight: .medium)).lineLimit(1).truncationMode(.tail)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(Capsule().fill(tint.opacity(0.12)))
        .padding(.leading, 42)
    }
}

private struct Callout: View {
    enum Kind { case warning, danger }
    let kind: Kind
    let icon: String
    let text: String
    let primary: (String, () -> Void)
    let secondary: (String, () -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(kind == .warning ? Theme.warning : Theme.danger)
                .frame(width: 16)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 8) {
                Text(text)
                    .font(.system(size: 12))
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button(primary.0, action: primary.1)
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.accent)
                    if let secondary {
                        Button(secondary.0, action: secondary.1)
                            .controlSize(.small)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(kind == .warning ? Theme.warningSoft : Theme.dangerSoft))
        .padding(.horizontal, 6)
    }
}

private struct EffectsButton: View {
    let active: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "slider.vertical.3")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(active ? AnyShapeStyle(Color.white) : AnyShapeStyle(Color.primary.opacity(0.75)))
                .frame(width: 34, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(active ? AnyShapeStyle(Theme.accentGradient) : AnyShapeStyle(Theme.controlFill))
                )
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Theme.cardStroke, lineWidth: active ? 0 : 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle())
        .help(active ? "Effects (active)" : "Effects")
        .accessibilityLabel("Effects")
    }
}

// MARK: - Speakers

private struct CardHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct ListHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct SpeakerListView: View {
    let model: AppModel
    let actions: MainActions
    /// Height of everything else in the window; the list scrolls instead of outgrowing the screen.
    let reservedHeight: CGFloat
    @State private var contentHeight: CGFloat = 0

    private var maxHeight: CGFloat {
        let screen = NSScreen.main?.visibleFrame.height ?? 900
        return max(220, screen * 0.9 - reservedHeight)
    }

    var body: some View {
        ScrollView(.vertical) {
            content
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 6)
                .background(GeometryReader { Color.clear.preference(key: ListHeightKey.self, value: $0.size.height) })
        }
        .scrollDisabled(contentHeight <= maxHeight)
        .scrollIndicators(contentHeight > maxHeight ? .automatic : .never)
        .frame(height: min(max(contentHeight, 1), maxHeight))
        .overlay(alignment: .bottom) {
            if contentHeight > maxHeight {
                Rectangle().fill(Theme.separator).frame(height: 1)
            }
        }
        .onPreferenceChange(ListHeightKey.self) { contentHeight = $0 }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 7) {
            SectionLabel("This Mac")
            speakerCard(model.localSpeakers, empty: "No output devices")
                .padding(.bottom, 9)
            SectionLabel(title: "Network") {
                if model.isDiscoveringNetwork && !model.networkSpeakers.isEmpty {
                    searchingBadge
                }
            }
            if model.networkSpeakers.isEmpty {
                NetworkEmptyView(searching: model.isDiscoveringNetwork)
            } else {
                speakerCard(model.networkSpeakers, empty: "")
            }
        }
    }

    private var searchingBadge: some View {
        HStack(spacing: 4) {
            ProgressView().controlSize(.mini)
            Text("Searching").font(.system(size: 10.5)).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func speakerCard(_ list: [SpeakerModel], empty: String) -> some View {
        VStack(spacing: 0) {
            if list.isEmpty {
                Text(empty).font(.system(size: 12)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }
            ForEach(Array(list.enumerated()), id: \.element.id) { index, speaker in
                if index > 0 {
                    Rectangle().fill(Theme.separator).frame(height: 1).padding(.leading, 54)
                }
                SpeakerRow(model: model, speaker: speaker, actions: actions)
            }
        }
        .card()
    }
}

private struct NetworkEmptyView: View {
    let searching: Bool

    var body: some View {
        HStack(spacing: 10) {
            if searching {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "wifi.exclamationmark").foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(searching ? "Looking for speakers…" : "No network speakers found")
                    .font(.system(size: 12.5, weight: .medium))
                Text("AirPlay speakers and SyncCast Satellites on this network appear here.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .card()
    }
}

private struct SpeakerRow: View {
    let model: AppModel
    let speaker: SpeakerModel
    let actions: MainActions

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 10) {
                SpeakerIconTile(icon: speaker.info.icon, phase: speaker.phase)
                VStack(alignment: .leading, spacing: 1) {
                    Text(speaker.name)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(helpText)
                    detailLine
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                TransmitButton(phase: speaker.phase, speakerName: speaker.name, supported: speaker.isActivatable,
                               unsupportedReason: speaker.info.unsupportedReason) {
                    model.toggle(speaker)
                }
                .disabled(!speaker.isAvailable && !speaker.isOn)
            }
            if let link = model.feedbackLink(for: speaker) {
                RowMark(icon: model.feedbackProblem == nil ? "speaker.slash.fill" : "exclamationmark.triangle.fill",
                        text: FeedbackGuard.rowMark(link, problem: model.feedbackProblem),
                        tint: model.feedbackProblem == nil ? Theme.guardTint : Theme.warning)
                    .help(FeedbackGuard.bannerText(link, problem: model.feedbackProblem))
            }
            if let hint = speaker.latencyHint {
                Button(action: actions.openAdvanced) {
                    RowMark(icon: "waveform.badge.exclamationmark", text: hint, tint: Theme.warning)
                }
                .buttonStyle(.plain)
                .help("The stream to \(speaker.name) shows gaps. Choose a higher Network speaker latency (Settings, or the delay below), or give this speaker a larger buffer in Advanced Speaker Options. Nothing changes by itself.")
            }
            HStack(spacing: 7) {
                Image(systemName: "speaker.fill")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
                    .frame(width: 12)
                LineSlider(value: Binding(get: { Double(speaker.volume) }, set: { model.setVolume(speaker, Float($0)) }),
                           active: speaker.isOn,
                           accessibilityLabel: "\(speaker.name) volume")
                    .disabled(!speaker.isActivatable)
                    .opacity(speaker.isActivatable ? 1 : 0.45)
                Image(systemName: "speaker.wave.3.fill")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
                    .frame(width: 16)
            }
            .padding(.leading, 40)
            .padding(.trailing, 2)
        }
        .padding(.horizontal, 11)
        .padding(.top, 9)
        .padding(.bottom, 5)
        .opacity(speaker.isWaiting ? 0.6 : 1)
        .contentShape(Rectangle())
        .contextMenu {
            Button(speaker.isOn ? "Stop Playing"
                   : speaker.isPasswordNeeded ? "Enter Password…"
                   : speaker.isPairingNeeded ? "Pair…"
                   : (speaker.failureReason != nil ? "Try Again" : "Play")) { model.toggle(speaker) }
                .disabled(!speaker.isActivatable || (!speaker.isAvailable && !speaker.isOn))
            if speaker.failureReason != nil {
                Button(speaker.isPasswordNeeded || speaker.isPairingNeeded ? "Don't Connect" : "Dismiss Error") { model.turnOff(speaker) }
            }
            Divider()
            Button("Hide Speaker") { model.setHidden(speaker, true) }
            Button("Advanced Speaker Options…") { actions.openAdvanced() }
        }
    }

    private var helpText: String {
        var text = "\(speaker.name)\n\(speaker.detail)"
        if let reason = speaker.failureReason ?? speaker.reconnectReason ?? speaker.info.unsupportedReason { text += "\n\(reason)" }
        if let note = speaker.info.experimentalNote { text += "\n\(note)" }
        for link in model.feedbackLinks where link.speakerID == speaker.id {
            text += "\n\(link.appName) audio is paused on this Mac while this speaker plays: it brings this speaker’s sound back."
        }
        return text
    }

    @ViewBuilder private var detailLine: some View {
        Group {
            switch speaker.phase {
            case .connecting:
                Text("Connecting…").foregroundStyle(Theme.accent)
            case .reconnecting(let reason):
                (Text("Reconnecting…").foregroundColor(Theme.warning).fontWeight(.medium)
                    + Text(" · \(speaker.isAvailable ? reason : (speaker.isLocal ? "not connected" : "not on the network"))"))
            case .waiting:
                Text(SpeakerModel.waitingText)
            case .failed(let reason):
                Text(reason)
                    .foregroundStyle(Theme.danger)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            case .passwordNeeded(let reason):
                (Text(reason == SinkError.authenticationFailed.errorDescription ? "Wrong password" : "Password needed")
                    .foregroundColor(Theme.warning).fontWeight(.medium)
                    + Text(" · click the lock"))
            case .pairingNeeded(let reason):
                (Text(reason).foregroundColor(Theme.warning).fontWeight(.medium)
                    + Text(" · click to pair"))
            case .playing where !speaker.isAvailable:
                Text("Lost on the network — still trying").foregroundStyle(Theme.warning)
            case .playing:
                (Text("Playing").foregroundColor(Theme.accent).fontWeight(.medium) + Text(" · \(speaker.detail)"))
            case .off:
                if let reason = speaker.info.unsupportedReason {
                    Text(reason)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(speaker.detail)
                }
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.tail)
    }
}

// MARK: - Footer

private struct FooterView: View {
    let model: AppModel
    let actions: MainActions

    var body: some View {
        VStack(spacing: 6) {
            if !model.delayEntries.isEmpty {
                DelayLine(model: model, openSettings: actions.openSettings, openAdvanced: actions.openAdvanced)
                    .padding(.horizontal, 14)
            }
            statusRow
        }
        .padding(.top, 6)
    }

    private var statusRow: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(model.playingCount > 0 ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Color.secondary.opacity(0.4)))
                .frame(width: 7, height: 7)
            Text(status)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(model.mutedWhileReconnecting.isEmpty ? status
                      : "The source stays muted on this Mac while SyncCast reconnects, so it never suddenly plays aloud here. Switch the speaker off to hear it on this Mac again.")
            Spacer(minLength: 6)
            Button(action: actions.openAdvanced) {
                Image(systemName: "slider.horizontal.2.square")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressableStyle())
            .help("Advanced Speaker Options")
            .accessibilityLabel("Advanced Speaker Options")
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 10)
    }

    private var status: String {
        let playing = model.playingCount
        let connecting = model.connectingCount
        let reconnecting = model.reconnectingCount
        if playing > 0 {
            let speakers = playing == 1 ? "1 speaker" : "\(playing) speakers"
            if connecting > 0 { return "Playing on \(speakers) · \(connecting) connecting" }
            if reconnecting > 0 { return "Playing on \(speakers) · \(reconnecting) reconnecting" }
            return "Playing on \(speakers)"
        }
        if connecting > 0 { return "Connecting…" }
        let holding = model.mutedWhileReconnecting
        if let first = holding.first {
            // The Mac stays muted on purpose: say why it is silent.
            return holding.count == 1 ? "Reconnecting to \(first.name)… · Mac muted" : "Reconnecting to \(holding.count) speakers… · Mac muted"
        }
        if reconnecting > 0 { return reconnecting == 1 ? "Reconnecting to 1 speaker…" : "Reconnecting to \(reconnecting) speakers…" }
        let locked = model.speakers.filter(\.isPasswordNeeded)
        if let first = locked.first {
            return locked.count == 1 ? "\(first.name) needs a password" : "\(locked.count) speakers need a password"
        }
        let unpaired = model.speakers.filter(\.isPairingNeeded)
        if let first = unpaired.first {
            return unpaired.count == 1 ? "\(first.name) needs pairing — click it to pair" : "\(unpaired.count) speakers need pairing"
        }
        let waiting = model.speakers.filter(\.isWaiting)
        if let first = waiting.first {
            return waiting.count == 1 ? "Waiting for \(first.name) to appear" : "Waiting for \(waiting.count) speakers to appear"
        }
        if model.source == nil { return "Choose a source, then switch on speakers" }
        switch model.sourceState {
        case .needsPermission, .requestingPermission: return "Waiting for permission to capture"
        case .failed: return "Capture stopped"
        default: break
        }
        return "Ready — switch on a speaker to start"
    }
}
