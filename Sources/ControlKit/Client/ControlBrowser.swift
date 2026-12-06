import Foundation
import Network
import SyncCastCore

/// Bonjour discovery of SyncCast senders (`_synccast._tcp`). Main-actor; `onChange` fires on the
/// main queue whenever the list changes. Requires `NSBonjourServices` (already in the apps'
/// Info.plist) and Local Network permission.
@MainActor
public final class ControlBrowser {
    public private(set) var endpoints: [ControlEndpoint] = []
    public var onChange: (([ControlEndpoint]) -> Void)?
    /// Set when browsing fails (e.g. Local Network access denied); cleared when it recovers.
    public private(set) var lastError: String? {
        didSet { if lastError != oldValue { onError?(lastError) } }
    }
    /// Called on the main queue whenever `lastError` changes (nil = browsing works again).
    public var onError: ((String?) -> Void)?

    private var browser: NWBrowser?

    public init() {}

    public var isBrowsing: Bool { browser != nil }

    public func start() {
        guard browser == nil else { return }
        let params = NWParameters()
        params.includePeerToPeer = false
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: ControlProtocol.serviceType, domain: nil), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let found = results.compactMap(ControlEndpoint.init(result:))
            MainActor.assumeIsolated { self?.update(found) }
        }
        b.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                switch state {
                case .failed(let error):
                    Log.warn("control", "browse failed: \(error)")
                    self?.lastError = error.localizedDescription
                    self?.restart()
                case .waiting(let error):
                    self?.lastError = error.localizedDescription
                case .ready:
                    self?.lastError = nil
                default:
                    break
                }
            }
        }
        b.start(queue: .main)
        browser = b
    }

    public func stop() {
        browser?.cancel()
        browser = nil
    }

    private func restart() {
        stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            MainActor.assumeIsolated { self?.start() }
        }
    }

    private func update(_ found: [ControlEndpoint]) {
        var byID: [String: ControlEndpoint] = [:]
        for e in found where byID[e.id] == nil { byID[e.id] = e }
        let sorted = byID.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        guard sorted != endpoints else { return }
        endpoints = sorted
        onChange?(sorted)
    }
}
