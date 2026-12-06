import SwiftUI

struct SettingsView: View {
    @Bindable var model: AppModel
    @State private var forgotPasswords = false
    @State private var tallerThanScreen = false

    /// Snapshot hook: pretend the screen is this tall.
    static var screenHeightOverride: CGFloat?
    private static var maxHeight: CGFloat {
        max(420, (screenHeightOverride ?? NSScreen.main?.visibleFrame.height ?? 900) - 60)
    }

    var body: some View {
        Group {
            if tallerThanScreen {
                // Taller than the screen (remote control on, small laptop): cap and scroll.
                form.frame(width: 500, height: Self.maxHeight)
            } else {
                form.scrollDisabled(true)
                    .frame(width: 500)
                    .fixedSize(horizontal: false, vertical: true)
                    .background(GeometryReader { geo in
                        Color.clear.preference(key: SettingsHeightKey.self, value: geo.size.height)
                    })
                    .onPreferenceChange(SettingsHeightKey.self) { height in
                        if height > Self.maxHeight { tallerThanScreen = true }
                    }
            }
        }
        .onChange(of: model.remote.isEnabled) { tallerThanScreen = false }      // re-measure
    }

    private var form: some View {
        Form {
            Section {
                Toggle(isOn: $model.muteOriginal) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Silence captured audio on this Mac while speakers play")
                        Text("Once a speaker plays, you hear the audio only through SyncCast speakers, in sync — switch on this Mac's own speakers in the list to hear it here too. It stays silent here while a speaker reconnects, and plays here as usual again once you switch all speakers off.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } header: {
                Text("Capture")
            }

            NetworkLatencySection(model: model)

            Section {
                Toggle(isOn: $model.preventFeedback) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Prevent feedback through remote-desktop apps")
                        Text("Screen Sharing plays the sound of the Mac it shows on this Mac. If a speaker plays on that Mac, its sound comes back here: with System-Wide Audio it would be captured again and loop, otherwise it is an echo. While such a speaker is on, SyncCast keeps the app's audio out of the capture and silent here, and says so under the source. Speakers on this Mac are not affected.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                AppListEditor(title: "Remote-desktop apps",
                              fixed: model.remoteDesktopApps.filter(\.isBuiltIn).map { ($0.bundleID, "\($0.name) — built in") },
                              entries: model.userRemoteDesktopApps,
                              placeholder: "Add a bundle identifier",
                              add: { model.addRemoteDesktopApp($0) },
                              remove: { model.removeRemoteDesktopApp($0) })
                    .disabled(!model.preventFeedback)
            } header: {
                Text("Feedback Protection")
            }

            Section {
                AppListEditor(title: "Never capture these apps",
                              fixed: [],
                              entries: model.neverCaptureApps,
                              placeholder: "Add a bundle identifier",
                              add: { model.addNeverCaptureApp($0) },
                              remove: { model.removeNeverCaptureApp($0) })
                Text("Apps listed here are left out of System-Wide Audio and keep playing on this Mac as usual.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } header: {
                Text("System-Wide Audio")
            }

            Section {
                Toggle("Restore the last source and speakers at launch", isOn: $model.restoreOnLaunch)
                Toggle("Show SyncCast in the menu bar", isOn: $model.showStatusItem)
            } header: {
                Text("General")
            }

            Section {
                LabeledContent("Hidden speakers") {
                    HStack(spacing: 10) {
                        Text("\(hiddenCount)").foregroundStyle(.secondary).monospacedDigit()
                        Button("Show All") {
                            for s in model.speakers where s.hidden { model.setHidden(s, false) }
                        }
                        .disabled(hiddenCount == 0)
                    }
                }
                Toggle(isOn: $model.showVirtualDevices) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Show virtual audio devices")
                        Text("Loopback drivers and aggregate devices, listed under This Mac.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                LabeledContent("Saved speaker passwords") {
                    Button(forgotPasswords ? "Forgotten" : "Forget All") {
                        model.passwords.removeAll()
                        forgotPasswords = true
                    }
                    .disabled(forgotPasswords)
                }
            } header: {
                Text("Speakers")
            }

            RemoteControlSection(remote: model.remote)
        }
        .formStyle(.grouped)
    }

    private var hiddenCount: Int { model.speakers.filter(\.hidden).count }
}

/// Settings › Remote Control: switch, pairing code + QR code, addresses, remotes, revocation.
private struct RemoteControlSection: View {
    let remote: RemoteControl

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { remote.isEnabled }, set: { remote.isEnabled = $0 })) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Allow remote control")
                    Text("Switch speakers and change volumes from a phone, a tablet or another Mac on this network.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if remote.isEnabled {
                if let problem = remote.problem {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.danger)
                        Text(problem).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Button("Try Again") { remote.restart() }.controlSize(.small)
                    }
                }
                if remote.isRunning {
                    pairing
                    addresses
                    LabeledContent("Remotes") {
                        HStack(spacing: 10) {
                            Text(remotesSummary).foregroundStyle(.secondary).monospacedDigit()
                            Button("Revoke All Remotes") { remote.revokeAll() }
                                .disabled(remote.pairedCount == 0 && remote.connectedCount == 0)
                        }
                    }
                }
                if let notice = remote.notice {
                    Label(notice, systemImage: "info.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("Remotes talk to this Mac over your local network using plain HTTP, which is not encrypted. Pairing needs this code (or the QR code) and only works while these settings are open; paired remotes keep working until you revoke them.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text("Remote Control")
        }
    }

    private var remotesSummary: String {
        let c = remote.connectedCount, p = remote.pairedCount
        return "\(c) connected · \(p) paired"
    }

    private var pairing: some View {
        HStack(alignment: .center, spacing: 16) {
            Group {
                if let image = remote.qrImage, remote.qrRevision >= 0 {
                    Image(decorative: image, scale: 2)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 124, height: 124)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .accessibilityLabel("QR code for the web remote")
                } else {
                    RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.1)).frame(width: 124, height: 124)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Pairing code").font(.system(size: 11)).foregroundStyle(.secondary)
                Text(formattedCode)
                    .font(.system(size: 28, weight: .semibold, design: .monospaced))
                    .textSelection(.enabled)
                    .accessibilityLabel("Pairing code \(remote.pairingCode.map(String.init).joined(separator: " "))")
                Text("Scan the code with a phone's camera, or open the address below and enter this code.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("New Code") { remote.newPairingCode() }
                    .controlSize(.small)
                    .help("Make a new code (the old one and the QR code stop working)")
            }
        }
        .padding(.vertical, 4)
    }

    private var formattedCode: String {
        let c = remote.pairingCode
        guard c.count == 6 else { return c }
        return "\(c.prefix(3)) \(c.suffix(3))"
    }

    @ViewBuilder private var addresses: some View {
        if let page = remote.pageURL {
            addressRow("Address", page)
        }
        if let ip = remote.addressPageURLs.first {
            addressRow("By IP address", ip)
        }
    }

    private func addressRow(_ label: String, _ url: URL) -> some View {
        LabeledContent(label) {
            HStack(spacing: 8) {
                Text(url.absoluteString)
                    .font(.system(size: 12).monospaced())
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.absoluteString, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .help("Copy")
                .accessibilityLabel("Copy \(label.lowercased())")
            }
        }
    }
}

/// A list of bundle identifiers with built-in (fixed) rows, removable user rows and an add field.
private struct AppListEditor: View {
    let title: String
    let fixed: [(id: String, label: String)]
    let entries: [String]
    let placeholder: String
    let add: (String) -> Bool
    let remove: (String) -> Void
    @State private var draft = ""
    @State private var rejected = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
            ForEach(fixed, id: \.id) { row in
                HStack {
                    Text(row.label).font(.system(size: 12))
                    Spacer()
                    Text(row.id).font(.system(size: 11).monospaced()).foregroundStyle(.secondary)
                }
            }
            ForEach(entries, id: \.self) { id in
                HStack {
                    Text(AppModel.appName(id)).font(.system(size: 12))
                    Spacer()
                    Text(id).font(.system(size: 11).monospaced()).foregroundStyle(.secondary)
                    Button {
                        remove(id)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Remove")
                    .accessibilityLabel("Remove \(id)")
                }
            }
            HStack(spacing: 8) {
                TextField(placeholder, text: $draft, prompt: Text("Bundle identifier, e.g. com.example.App"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                    .onSubmit(commit)
                Button("Add", action: commit).disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if rejected {
                Text("Enter a bundle identifier such as com.example.App that is not listed yet.")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.warning)
            }
        }
    }

    private func commit() {
        if add(draft) {
            draft = ""
            rejected = false
        } else {
            rejected = true
        }
    }
}

private struct SettingsHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
