import ControlKit
import Foundation
import SyncCastCore

/// Deterministic delegate for protocol tests: records every call, applies commands to its state.
@MainActor
final class FakeDelegate: ControlServerDelegate {
    var state: RemoteState
    private(set) var performed: [RemoteCommand] = []
    private(set) var reads = 0
    /// When set, the delegate calls `stateDidChange()` itself after applying (as the app would).
    weak var server: ControlServer?

    init(speakers: Int = 4) {
        var list: [RemoteSpeaker] = []
        for i in 0..<speakers {
            let local = i % 2 == 0
            list.append(RemoteSpeaker(id: "spk-\(i)", name: local ? "Local \(i)" : "Network \(i)",
                                      kind: local ? .local : .airplay, detail: local ? "Built-in" : "AirPlay 2",
                                      icon: local ? "laptop" : "homepod", isActive: i == 0,
                                      state: i == 0 ? .playing : .off, volume: 0.5))
        }
        state = RemoteState(sourceName: "Music", sourceDetail: "Application audio", sourceIcon: "app",
                            isCapturing: true, masterVolume: 0.8, speakers: list)
    }

    func controlServerCurrentState(_ server: ControlServer) -> RemoteState {
        reads += 1
        return state
    }

    func controlServer(_ server: ControlServer, perform command: RemoteCommand) {
        performed.append(command)
        switch command {
        case .setMasterVolume(let v): state.masterVolume = v
        case .setSpeakerVolume(let id, let v):
            if let i = state.speakers.firstIndex(where: { $0.id == id }) { state.speakers[i].volume = v }
        case .setSpeakerActive(let id, let on):
            if let i = state.speakers.firstIndex(where: { $0.id == id }) {
                state.speakers[i].isActive = on
                state.speakers[i].state = on ? .playing : .off
            }
        }
        self.server?.stateDidChange()
    }

    func resetCounters() { performed.removeAll(); reads = 0 }

    func change(_ body: (inout RemoteState) -> Void) {
        body(&state)
        server?.stateDidChange()
    }
}

/// Realistic delegate for `serve` mode and the web-remote tests: speakers of every kind, sinks
/// that take a moment to connect, one that always fails, a source that changes now and then and a
/// synthetic level meter.
@MainActor
final class DemoDelegate: ControlServerDelegate {
    var state: RemoteState
    private(set) var performed: [RemoteCommand] = []
    weak var server: ControlServer?
    var animate = true
    private var levelTimer: DispatchSourceTimer?
    private var sourceTimer: DispatchSourceTimer?
    private var phase = 0.0
    private let failing: Set<String> = ["garage"]

    init() {
        func s(_ id: String, _ name: String, _ kind: SinkKind, _ detail: String, _ icon: String, _ st: RemoteSpeakerState,
               _ vol: Float, failure: String? = nil, available: Bool = true) -> RemoteSpeaker {
            RemoteSpeaker(id: id, name: name, kind: kind, detail: detail, icon: icon,
                          isActive: st.isOn, state: st, failure: failure, volume: vol, isAvailable: available)
        }
        state = RemoteState(senderName: "", sourceName: "Music", sourceDetail: "Application audio", sourceIcon: "app",
                            isCapturing: true, masterVolume: 0.72, speakers: [
            s("builtin", "MacBook Pro Speakers", .local, "Built-in · Default output", "laptop", .playing, 0.62),
            s("display", "LG UltraFine Display", .local, "DisplayPort", "display", .off, 0.75),
            s("airpods", "AirPods Pro", .local, "Bluetooth", "airpods", .reconnecting, 0.45, available: false),
            s("scarlett", "Scarlett 2i2 USB", .local, "USB", "usb", .off, 0.8),
            s("living", "Living Room", .airplay, "AirPlay 2 · HomePod", "homepod", .playing, 0.78),
            s("kitchen", "Kitchen", .airplay, "AirPlay 2 · HomePod mini", "homepodMini", .playing, 0.55),
            s("bedroom", "Bedroom TV", .airplay, "AirPlay 2 · Apple TV 4K", "appleTV", .connecting, 0.5),
            s("garage", "Garage", .airplay, "AirPlay · AirPort Express", "airportExpress", .failed, 0.75,
              failure: "The speaker is busy — another device is already streaming to it."),
            s("office", "Office", .airplay, "SyncCast Satellite · Mac mini", "satellite", .playing, 0.7),
            s("hallway", "Upstairs Hallway Ceiling Speakers", .airplay, "AirPlay · Multi-zone AV receiver, Zone 2", "speaker", .off, 0.35),
            s("den", "Den Speaker", .chromecast, "Not available — will connect when it appears", "chromecast", .waiting, 0.6, available: false),
        ])
    }

    func startAnimations() {
        guard animate else { return }
        let lt = DispatchSource.makeTimerSource(queue: .main)
        lt.schedule(deadline: .now() + 0.05, repeating: 0.05)
        lt.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let server = self.server else { return }
                self.phase += 0.05
                guard self.state.isCapturing else { server.publishLevels(RemoteLevels(left: 0, right: 0)); return }
                let base = 0.45 + 0.25 * sin(self.phase * 1.7) + Double.random(in: -0.12...0.12)
                let m = Double(self.state.masterVolume)
                server.publishLevels(RemoteLevels(left: Float(max(0, min(1, base * m * 1.25))),
                                                  right: Float(max(0, min(1, (base + Double.random(in: -0.08...0.08)) * m * 1.25)))))
            }
        }
        lt.resume()
        levelTimer = lt
        let st = DispatchSource.makeTimerSource(queue: .main)
        st.schedule(deadline: .now() + 45, repeating: 45)
        st.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let sources: [(String, String, String)] = [("Music", "Application audio", "app"),
                                                           ("System-Wide Audio", "Everything this Mac plays", "system"),
                                                           ("Spotify", "Application audio", "app")]
                let i = ((sources.firstIndex { $0.0 == self.state.sourceName } ?? 0) + 1) % sources.count
                self.state.sourceName = sources[i].0
                self.state.sourceDetail = sources[i].1
                self.state.sourceIcon = sources[i].2
                self.server?.stateDidChange()
            }
        }
        st.resume()
        sourceTimer = st
    }

    func stopAnimations() {
        levelTimer?.cancel(); levelTimer = nil
        sourceTimer?.cancel(); sourceTimer = nil
    }

    func controlServerCurrentState(_ server: ControlServer) -> RemoteState { state }

    func controlServer(_ server: ControlServer, perform command: RemoteCommand) {
        performed.append(command)
        switch command {
        case .setMasterVolume(let v):
            state.masterVolume = v
        case .setSpeakerVolume(let id, let v):
            if let i = index(id) { state.speakers[i].volume = v }
        case .setSpeakerActive(let id, let on):
            guard let i = index(id) else { break }
            if on {
                state.speakers[i].isActive = true
                state.speakers[i].state = .connecting
                state.speakers[i].failure = nil
                let delay = state.speakers[i].kind == .local ? 0.25 : (animate ? 1.2 : 0.3)
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    MainActor.assumeIsolated { self?.finishConnecting(id) }
                }
            } else {
                state.speakers[i].isActive = false
                state.speakers[i].state = .off
                state.speakers[i].failure = nil
            }
        }
        server.stateDidChange()
    }

    private func finishConnecting(_ id: String) {
        guard let i = index(id), state.speakers[i].state == .connecting else { return }
        if failing.contains(id) {
            state.speakers[i].isActive = false
            state.speakers[i].state = .failed
            state.speakers[i].failure = "The speaker is busy — another device is already streaming to it."
        } else {
            state.speakers[i].state = .playing
        }
        server?.stateDidChange()
    }

    func index(_ id: String) -> Int? { state.speakers.firstIndex { $0.id == id } }

    func clearPerformed() { performed.removeAll() }

    func speaker(_ id: String) -> RemoteSpeaker? { state.speakers.first { $0.id == id } }
}
