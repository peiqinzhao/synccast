import ControlKit
import SwiftUI
import SyncCastCore

/// Second tab: remote-control a SyncCast sender on the network.
struct RemotePane: View {
    let remote: RemoteController
    let actions: MainActions

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let error = remote.browseError, remote.senders.isEmpty {
                Callout(kind: .warning, icon: "network.slash", title: "Can't look for SyncCast",
                        text: "\(error) Satellite needs Local Network access to find senders.",
                        primary: CalloutAction(title: "Open Privacy Settings", action: actions.openLocalNetworkSettings))
                    .padding(.bottom, 8)
            }
            if remote.senders.isEmpty && remote.selected == nil {
                EmptySendersView(searching: remote.isActive)
            } else {
                if remote.senders.count > 1 || !remote.selectedIsOnline {
                    SectionLabel(title: "SyncCast on this network") {
                        if remote.isActive { searchingBadge }
                    }
                    SenderList(remote: remote)
                        .padding(.bottom, 9)
                }
                if let endpoint = remote.selected {
                    SelectedSenderView(remote: remote, endpoint: endpoint)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 4)
        .onAppear { remote.setActive(true) }
        .onDisappear { remote.setActive(false) }
    }

    private var searchingBadge: some View {
        HStack(spacing: 4) {
            ProgressView().controlSize(.mini)
            Text("Searching").font(.system(size: 10.5)).foregroundStyle(.secondary)
        }
    }
}

private struct EmptySendersView: View {
    let searching: Bool

    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                Circle().fill(Theme.accentSoft).frame(width: 54, height: 54)
                if searching {
                    SpinnerArc(color: Theme.accent, lineWidth: 2.5).frame(width: 54, height: 54).opacity(0.6)
                }
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(Theme.accent)
            }
            Text(searching ? "Looking for SyncCast…" : "No SyncCast found")
                .font(.system(size: 13.5, weight: .semibold))
            Text("Control the speakers of SyncCast on another Mac from here: switch them on and off and set their volume. Open SyncCast on that Mac and it appears here.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 22)
        .frame(maxWidth: .infinity)
        .card()
    }
}

private struct SenderList: View {
    let remote: RemoteController

    var body: some View {
        VStack(spacing: 0) {
            let list = senders
            ForEach(Array(list.enumerated()), id: \.element.id) { index, endpoint in
                if index > 0 { Rectangle().fill(Theme.separator).frame(height: 1).padding(.leading, 52) }
                Button {
                    remote.select(endpoint.id)
                } label: {
                    HStack(spacing: 10) {
                        SymbolTile(symbol: "desktopcomputer", active: endpoint.id == remote.selectedID)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(endpoint.name)
                                .font(.system(size: 13, weight: .medium))
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Text(detail(endpoint))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 6)
                        if endpoint.id == remote.selectedID {
                            Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.accent)
                        }
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(endpoint.name), \(detail(endpoint))")
                .accessibilityAddTraits(endpoint.id == remote.selectedID ? .isSelected : [])
            }
        }
        .card()
    }

    private var senders: [ControlEndpoint] {
        var list = remote.senders
        if let sel = remote.selected, !list.contains(where: { $0.id == sel.id }) { list.append(sel) }
        return list
    }

    private func detail(_ e: ControlEndpoint) -> String {
        let online = remote.senders.contains { $0.id == e.id }
        if !online { return "Not on the network right now" }
        return remote.isPaired(e.id) ? "Paired" : "Not paired yet"
    }
}

private struct SelectedSenderView: View {
    let remote: RemoteController
    let endpoint: ControlEndpoint

    var body: some View {
        switch remote.connection {
        case .needsPairing:
            PairCard(remote: remote, endpoint: endpoint)
        default:
            if let state = remote.state {
                ConnectedSenderView(remote: remote, endpoint: endpoint, state: state)
            } else {
                ConnectingCard(remote: remote, endpoint: endpoint)
            }
        }
    }
}

private struct ConnectingCard: View {
    let remote: RemoteController
    let endpoint: ControlEndpoint

    var body: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            VStack(alignment: .leading, spacing: 2) {
                Text(remote.connection == .disconnected && !remote.selectedIsOnline ? "\(endpoint.name) is offline" : "Connecting to \(endpoint.name)…")
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                if case .reconnecting(let attempt) = remote.connection {
                    Text("Connection lost — retrying (attempt \(attempt))\(remote.connectionError.map { ": \($0)" } ?? "")")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .card()
    }
}

private struct PairCard: View {
    let remote: RemoteController
    let endpoint: ControlEndpoint
    @State private var code = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 11) {
                SymbolTile(symbol: "lock.shield", soft: true, size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Pair with \(endpoint.name)")
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Once per sender")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
            }
            Text("Enter the 6-digit code SyncCast shows on that Mac under Remote Control.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                TextField("000 000", text: $code)
                    .font(.system(size: 20, weight: .semibold, design: .monospaced))
                    .multilineTextAlignment(.center)
                    .textFieldStyle(.plain)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.controlFill))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(remote.pairingError != nil ? Theme.danger.opacity(0.6) : Theme.cardStroke, lineWidth: 1))
                    .focused($focused)
                    .onChange(of: code) { code = Self.format(code) }
                    .onSubmit(pair)
                    .accessibilityLabel("Pairing code")
                Button(action: pair) {
                    if remote.isPairing {
                        ProgressView().controlSize(.small).frame(width: 40)
                    } else {
                        Text("Pair").frame(width: 40)
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .controlSize(.large)
                .disabled(code.filter(\.isNumber).count != 6 || remote.isPairing)
            }
            if let error = remote.pairingError {
                Label(error, systemImage: "exclamationmark.circle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .card()
        .onAppear { focused = true }
    }

    private func pair() {
        Task { await remote.pair(code: code) }
    }

    /// Digits only, grouped "123 456".
    static func format(_ raw: String) -> String {
        let digits = String(raw.filter(\.isNumber).prefix(6))
        guard digits.count > 3 else { return digits }
        return digits.prefix(3) + " " + digits.dropFirst(3)
    }
}

private struct ConnectedSenderView: View {
    let remote: RemoteController
    let endpoint: ControlEndpoint
    let state: RemoteState

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            header
                .padding(.bottom, 9)
            SectionLabel(title: "Speakers") {
                Text("\(playingCount) playing")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            if state.speakers.isEmpty {
                Text("This SyncCast has no speakers yet.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .card()
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(sorted.enumerated()), id: \.element.id) { index, speaker in
                        if index > 0 { Rectangle().fill(Theme.separator).frame(height: 1).padding(.leading, 54) }
                        RemoteSpeakerRow(remote: remote, speaker: speaker, canToggle: remote.supports(RemoteCapability.speakerActive),
                                         canVolume: remote.supports(RemoteCapability.speakerVolume))
                    }
                }
                .card()
            }
        }
    }

    private var playingCount: Int { state.speakers.filter { $0.state == .playing }.count }

    /// This Mac's devices first, then the network (same order as the sender's own window).
    private var sorted: [RemoteSpeaker] {
        state.speakers.filter { !$0.isNetwork } + state.speakers.filter(\.isNetwork)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 11) {
                RoundedRectangle(cornerRadius: 9.5, style: .continuous)
                    .fill(state.isCapturing ? AnyShapeStyle(Theme.accentGradient) : AnyShapeStyle(Theme.controlFill))
                    .overlay(Image(systemName: sourceSymbol)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(state.isCapturing ? AnyShapeStyle(Color.white) : AnyShapeStyle(Color.secondary)))
                    .frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(state.sourceName.isEmpty ? "No source chosen" : state.sourceName)
                        .font(.system(size: 14.5, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    HStack(spacing: 5) {
                        if case .reconnecting = remote.connection {
                            ProgressView().controlSize(.mini)
                            Text("Reconnecting to \(endpoint.name)…")
                        } else {
                            if state.isCapturing { Circle().fill(Theme.accent).frame(width: 6, height: 6) }
                            Text(subtitle)
                        }
                    }
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Menu {
                    Button("Unpair This Mac") { Task { await remote.unpair() } }
                } label: {
                    Image(systemName: "ellipsis.circle").font(.system(size: 14))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .foregroundStyle(.secondary)
                .help("More")
            }
            if remote.supports(RemoteCapability.masterVolume) {
                HStack(spacing: 8) {
                    Text("Master")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 42, alignment: .leading)
                    VolumeRow(value: Binding(get: { Double(state.masterVolume) }, set: { remote.setMasterVolume(Float($0)) }),
                              active: state.isCapturing, label: "Master volume", trailingPercent: true)
                }
                .padding(.horizontal, 4)
            }
        }
        .padding(12)
        .headerCard()
        .opacity(remote.connection == .connected ? 1 : 0.75)
    }

    private var subtitle: String {
        var parts = [endpoint.name]
        if !state.sourceDetail.isEmpty { parts.append(state.sourceDetail) }
        return parts.joined(separator: " · ")
    }

    private var sourceSymbol: String {
        switch state.sourceIcon {
        case "input": return "mic.fill"
        case "app": return "macwindow"
        default: return state.sourceName.isEmpty ? "waveform.slash" : "waveform"
        }
    }
}

private struct RemoteSpeakerRow: View {
    let remote: RemoteController
    let speaker: RemoteSpeaker
    let canToggle: Bool
    let canVolume: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 10) {
                SymbolTile(symbol: symbol, active: speaker.state == .playing, soft: speaker.state == .connecting)
                    .opacity(speaker.state == .waiting ? 0.55 : 1)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(speaker.name)
                            .font(.system(size: 13, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if isThisMac {
                            Text("THIS MAC")
                                .font(.system(size: 8.5, weight: .bold))
                                .tracking(0.5)
                                .foregroundStyle(Theme.accent)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill(Theme.accentSoft))
                                .fixedSize()
                        }
                    }
                    detailLine
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                TransmitButton(phase: phase, speakerName: speaker.name, enabled: canToggle && (speaker.isAvailable || speaker.isActive)) {
                    remote.setSpeakerActive(speaker.id, !speaker.isActive)
                }
            }
            if canVolume {
                VolumeRow(value: Binding(get: { Double(speaker.volume) }, set: { remote.setSpeakerVolume(speaker.id, Float($0)) }),
                          active: speaker.isActive, label: "\(speaker.name) volume")
                    .padding(.leading, 40)
                    .padding(.trailing, 2)
            }
        }
        .padding(.horizontal, 11)
        .padding(.top, 9)
        .padding(.bottom, canVolume ? 5 : 9)
    }

    private var isThisMac: Bool {
        !remote.ownSpeakerID.isEmpty && speaker.id.uppercased().contains(remote.ownSpeakerID.uppercased())
    }

    private var phase: TransmitButton.Phase {
        switch speaker.state {
        case .off: return .off
        case .connecting: return .connecting
        case .playing: return .playing
        case .reconnecting: return .reconnecting
        case .waiting: return .waiting
        case .failed: return .failed(speaker.failure ?? "Failed")
        }
    }

    @ViewBuilder private var detailLine: some View {
        Group {
            switch speaker.state {
            case .connecting: Text("Connecting…").foregroundStyle(Theme.accent)
            case .reconnecting:
                (Text("Reconnecting…").foregroundColor(Theme.warning).fontWeight(.medium)
                    + Text(speaker.detail.isEmpty ? "" : " · \(speaker.detail)"))
            case .waiting: Text("Not available — will connect when it appears")
            case .failed: Text(speaker.failure ?? "Failed").foregroundStyle(Theme.danger)
            case .playing where !speaker.isAvailable: Text("Lost on the network — still trying").foregroundStyle(Theme.warning)
            case .playing: (Text("Playing").foregroundColor(Theme.accent).fontWeight(.medium) + Text(speaker.detail.isEmpty ? "" : " · \(speaker.detail)"))
            case .off: Text(speaker.detail.isEmpty ? (speaker.isNetwork ? "Network speaker" : "This Mac") : speaker.detail)
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.tail)
    }

    private var symbol: String {
        let byIcon: [String: [String]] = [
            "laptop": ["laptopcomputer"], "desktop": ["desktopcomputer"], "display": ["display"],
            "usb": ["cable.connector.horizontal", "hifispeaker"], "bluetooth": ["wave.3.right"],
            "headphones": ["headphones"], "airpods": ["airpodspro", "headphones"],
            "speaker": ["hifispeaker.fill"], "airplay": ["airplayaudio"],
            "homepod": ["homepod.fill", "hifispeaker.fill"], "homepodMini": ["homepodmini.fill", "hifispeaker.fill"],
            "appleTV": ["appletv.fill", "tv"], "airportExpress": ["airport.express", "wifi.router"],
            "mac": ["macmini.fill", "desktopcomputer"], "satellite": ["macmini.fill", "desktopcomputer"],
        ]
        if let icon = speaker.icon, let candidates = byIcon[icon] { return OutputDeviceSymbol.resolve(candidates) }
        switch speaker.kind {
        case .local: return OutputDeviceSymbol.resolve(["hifispeaker.fill"])
        case .airplay: return OutputDeviceSymbol.resolve(["airplayaudio"])
        case .chromecast: return OutputDeviceSymbol.resolve(["tv.and.mediabox", "tv"])
        }
    }
}
