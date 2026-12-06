import ControlKit
import Foundation
import Observation
import SyncCastCore

/// The "Remote" pane: discovers SyncCast senders (`_synccast._tcp`), pairs once per sender with
/// the 6-digit code it shows, then mirrors that sender's speakers live and sends commands.
/// Tokens are kept in the `SecretStore`, keyed by the sender's stable id. Browsing and the event
/// stream run only while the pane is on screen (`setActive`).
@MainActor
@Observable
final class RemoteController {
    @ObservationIgnored private let secrets: SecretStore
    @ObservationIgnored private let settings: SatelliteSettings
    @ObservationIgnored private let live: Bool
    @ObservationIgnored private var browser: ControlBrowser?
    @ObservationIgnored private(set) var client: ControlClient?
    /// Last endpoint seen per id, so a briefly-vanished sender stays selectable.
    @ObservationIgnored private var known: [String: ControlEndpoint] = [:]

    private(set) var senders: [ControlEndpoint] = []
    private(set) var browseError: String?
    private(set) var isActive = false
    private(set) var selectedID: String?
    private(set) var connection: ControlClient.ConnectionState = .disconnected
    private(set) var state: RemoteState?
    private(set) var connectionError: String?
    var pairingError: String?
    private(set) var isPairing = false
    /// Receiver device id of this Mac's own Satellite (to badge it in the speaker list).
    var ownSpeakerID = ""
    /// Test seam (nil in the app): maps a discovered endpoint before connecting. The self-test
    /// resolves it over loopback because this Mac's firewall drops LAN connections to unsigned
    /// test binaries hosting the server.
    @ObservationIgnored var resolveEndpoint: ((ControlEndpoint) async -> ControlEndpoint)?
    @ObservationIgnored private var resolvingID: String?

    init(secrets: SecretStore, settings: SatelliteSettings, live: Bool) {
        self.secrets = secrets
        self.settings = settings
        self.live = live
        selectedID = settings.selectedRemoteSender
    }

    var selected: ControlEndpoint? {
        guard let selectedID else { return nil }
        return senders.first { $0.id == selectedID } ?? known[selectedID]
    }

    var selectedIsOnline: Bool { senders.contains { $0.id == selectedID } }

    func isPaired(_ senderID: String) -> Bool { secrets.secret(SecretAccount.remoteToken(senderID)) != nil }

    // MARK: Lifecycle

    func setActive(_ active: Bool) {
        guard live, active != isActive else { return }
        isActive = active
        if active {
            let b = ControlBrowser()
            b.onChange = { [weak self] list in self?.sendersChanged(list) }
            b.onError = { [weak self] error in
                guard let self, self.browseError != error else { return }
                self.browseError = error
            }
            b.start()
            browser = b
            sendersChanged(b.endpoints)
        } else {
            browser?.stop()
            browser = nil
            client?.disconnect()
            client = nil
            connection = .disconnected
        }
    }

    func shutdown() { setActive(false) }

    private func sendersChanged(_ list: [ControlEndpoint]) {
        for e in list { known[e.id] = e }
        senders = list
        if selectedID == nil || (!list.contains { $0.id == selectedID } && known[selectedID ?? ""] == nil) {
            if let pick = list.first(where: { isPaired($0.id) }) ?? (list.count == 1 ? list.first : nil) {
                select(pick.id)
                return
            }
        }
        connectSelected()
    }

    func select(_ id: String) {
        guard id != selectedID || client == nil else { return }
        selectedID = id
        settings.selectedRemoteSender = id
        pairingError = nil
        connectSelected()
    }

    private func connectSelected() {
        guard isActive, let endpoint = selected else { return }
        if let c = client, c.endpoint.id == endpoint.id { return }
        if let resolveEndpoint {
            guard resolvingID != endpoint.id else { return }
            resolvingID = endpoint.id
            Task { [weak self] in
                let mapped = await resolveEndpoint(endpoint)
                guard let self, self.resolvingID == endpoint.id else { return }
                self.resolvingID = nil
                guard self.isActive, self.selectedID == endpoint.id else { return }
                self.makeClient(mapped)
            }
            return
        }
        makeClient(endpoint)
    }

    private func makeClient(_ endpoint: ControlEndpoint) {
        if let c = client, c.endpoint.id == endpoint.id { return }
        client?.disconnect()
        let account = SecretAccount.remoteToken(endpoint.id)
        let c = ControlClient(endpoint: endpoint, token: secrets.secret(account))
        c.onStateChange = { [weak self, weak c] s in
            guard let self, let c, self.client === c else { return }
            self.state = s
        }
        c.onConnectionStateChange = { [weak self, weak c] st in
            guard let self, let c, self.client === c else { return }
            self.connection = st
            self.connectionError = c.lastError
            if st == .needsPairing { self.state = nil }
        }
        c.onTokenChange = { [weak self] token in self?.secrets.setSecret(token, for: account) }
        client = c
        state = nil
        connection = .connecting
        c.connect()
        connection = c.connectionState
        Log.info("remote", "connecting to \(endpoint.name) [\(endpoint.id)]\(c.token == nil ? " (not paired)" : "")")
    }

    // MARK: Pairing

    func pair(code: String) async {
        guard let c = client, !isPairing else { return }
        let digits = code.filter(\.isNumber)
        guard digits.count == 6 else {
            pairingError = "Enter all 6 digits."
            return
        }
        isPairing = true
        pairingError = nil
        do {
            try await c.pair(code: digits)
        } catch {
            pairingError = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        }
        isPairing = false
    }

    func unpair() async {
        guard let c = client else { return }
        await c.unpair()
        state = nil
    }

    // MARK: Commands

    func setSpeakerActive(_ id: String, _ active: Bool) { send(.setSpeakerActive(id: id, active: active)) }
    func setSpeakerVolume(_ id: String, _ volume: Float) { send(.setSpeakerVolume(id: id, volume: min(max(volume, 0), 1))) }
    func setMasterVolume(_ volume: Float) { send(.setMasterVolume(min(max(volume, 0), 1))) }

    private func send(_ command: RemoteCommand) {
        guard let c = client else { return }
        c.send(command)
        // `state` already carries the local value, so a slider bound to it follows the drag.
        state = c.state
    }

    func supports(_ capability: String) -> Bool { state?.capabilities.contains(capability) ?? false }

    // MARK: Preview (snapshots)

    func preview(senders: [ControlEndpoint], selected: String?, connection: ControlClient.ConnectionState,
                 state: RemoteState?, pairingError: String? = nil, paired: Set<String> = []) {
        self.senders = senders
        for e in senders { known[e.id] = e }
        selectedID = selected
        self.connection = connection
        self.state = state
        self.pairingError = pairingError
        for id in paired { secrets.setSecret("preview-token", for: SecretAccount.remoteToken(id)) }
        isActive = true
    }
}
