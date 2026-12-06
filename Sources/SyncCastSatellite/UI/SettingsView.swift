import SwiftUI

struct SettingsView: View {
    let model: SatelliteModel
    @State private var name = ""
    @State private var password = ""
    @State private var passwordEditing = false
    @State private var portText = ""
    @FocusState private var nameFocused: Bool
    @FocusState private var portFocused: Bool

    var body: some View {
        Form {
            Section {
                LabeledContent("Name") {
                    VStack(alignment: .trailing, spacing: 4) {
                        TextField("Name", text: $name, prompt: Text(model.computerName))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 230)
                            .focused($nameFocused)
                            .onSubmit { model.setName(name) }
                            .labelsHidden()
                    }
                }
                nameNote
                Toggle(isOn: Binding(get: { model.settings.requirePassword }, set: setRequirePassword)) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Require a password")
                        Text("Senders must enter it before they can play.")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                if model.settings.requirePassword || passwordEditing {
                    LabeledContent("Password") {
                        HStack(spacing: 8) {
                            SecureField("Password", text: $password,
                                        prompt: Text(model.hasPassword ? "Saved — type to change" : "Password"))
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 160)
                                .onSubmit(savePassword)
                                .labelsHidden()
                            Button("Save", action: savePassword)
                                .disabled(password.isEmpty)
                        }
                    }
                }
                Picker(selection: Binding(get: { model.settings.allowTakeover }, set: { model.setAllowTakeover($0) })) {
                    Text("Keep playing the current one").tag(false)
                    Text("Switch to the new one").tag(true)
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("When a second sender starts")
                        Text(model.settings.allowTakeover
                             ? "The newest sender always wins."
                             : "The new one is turned away while audio plays. A paused or silent sender can be replaced.")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if model.pendingRestart, let s = model.session {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "clock").foregroundStyle(Theme.warning)
                        Text("These changes apply when \(s.senderName) stops playing.")
                            .font(.system(size: 11.5))
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Button("Apply Now") { model.applyReceiverSettings(force: true) }
                            .controlSize(.small)
                    }
                }
            } header: {
                Text("Speaker")
            }

            Section {
                Toggle(isOn: Binding(get: { model.settings.showVirtualDevices }, set: { model.setShowVirtualDevices($0) })) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Show virtual audio devices")
                        Text("Software devices such as Loopback or Background Music.")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Output")
            }

            Section {
                loginItemRow
                Toggle(isOn: Binding(get: { model.settings.showInMenuBar }, set: { model.settings.showInMenuBar = $0 })) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Show in the menu bar")
                        Text("Closing the window keeps the speaker running; it lives in the menu bar.")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("General")
            }

            Section {
                LabeledContent {
                    TextField("Port", text: $portText, prompt: Text("Automatic"))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 100)
                        .multilineTextAlignment(.trailing)
                        .focused($portFocused)
                        .onSubmit(commitPort)
                        .labelsHidden()
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Network port")
                        Text(model.port != 0 ? "Listening on \(String(model.port))." : "Not listening.")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Advanced")
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .frame(width: 500)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear(perform: load)
        .onChange(of: nameFocused) { if !nameFocused { model.setName(name) } }
        .onChange(of: portFocused) { if !portFocused { commitPort() } }
        .onChange(of: model.settings.customName) { if !nameFocused { name = model.settings.customName ?? "" } }
    }

    @ViewBuilder private var nameNote: some View {
        let conflicts = model.nameConflicts
        if let renamedFrom = model.autoRenamedFrom {
            note(icon: "info.circle", tint: Theme.accent,
                 "Another speaker is already called “\(renamedFrom)”, so this Mac appears as “\(model.advertisedName)”. Type a name to choose your own.")
        } else if !conflicts.isEmpty {
            note(icon: "exclamationmark.triangle.fill", tint: Theme.warning,
                 "Another speaker on this network is also called “\(model.advertisedName)”. Senders will list two speakers with the same name.")
        } else {
            note(icon: nil, tint: .secondary, "Senders list this Mac under this name. Leave it empty to use the computer's name.")
        }
    }

    private func note(icon: String?, tint: Color, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let icon { Image(systemName: icon).foregroundStyle(tint).font(.system(size: 11)) }
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(icon == nil ? AnyShapeStyle(Color.secondary) : AnyShapeStyle(Color.primary))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var loginItemRow: some View {
        switch model.loginItem {
        case .unavailable(let why):
            Toggle(isOn: .constant(false)) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Open at login")
                    Text(why).font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            .disabled(true)
        case .off, .on, .needsApproval:
            Toggle(isOn: Binding(get: { model.loginItem != .off }, set: { model.setLaunchAtLogin($0) })) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Open at login")
                    if model.loginItem == .needsApproval {
                        HStack(spacing: 6) {
                            Text("Allow it in System Settings › General › Login Items.")
                                .font(.system(size: 11)).foregroundStyle(Theme.warning)
                            Button("Open") { LoginItem.openSystemSettings() }
                                .buttonStyle(.link)
                                .font(.system(size: 11))
                        }
                    } else if let error = model.loginItemError {
                        Text(error).font(.system(size: 11)).foregroundStyle(Theme.danger)
                    } else {
                        Text("Starts quietly in the menu bar, ready to receive.")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func load() {
        name = model.settings.customName ?? ""
        password = ""
        portText = model.settings.port == 0 ? "" : String(model.settings.port)
    }

    private func setRequirePassword(_ on: Bool) {
        if on {
            if model.secrets.secret(SecretAccount.receiverPassword)?.isEmpty == false {
                model.setPassword(enabled: true, password: nil)
            } else {
                passwordEditing = true   // ask for one first
            }
        } else {
            passwordEditing = false
            model.setPassword(enabled: false, password: nil)
        }
    }

    private func savePassword() {
        guard !password.isEmpty else { return }
        model.setPassword(enabled: true, password: password)
        password = ""
        passwordEditing = false
    }

    private func commitPort() {
        let trimmed = portText.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || trimmed.lowercased() == "automatic" {
            model.setPortSetting(0)
            portText = ""
        } else if let p = UInt16(trimmed), p >= 1024 {
            model.setPortSetting(p)
        } else {
            portText = model.settings.port == 0 ? "" : String(model.settings.port)
        }
    }
}
