import Foundation

// =====================================================================================
// Feedback guard.
//
// The hazard: this Mac shows another Mac with a remote-desktop app that forwards the remote
// Mac's sound (Apple Screen Sharing does). If a SyncCast speaker plays on that remote Mac, its
// sound comes back here through the remote-desktop app — ≈ presentation delay + network later —
// and, with System-Wide Audio as the source, is captured again: a loop with gain ≈ 1. Even with
// an app source it is an echo of the stream.
//
// The rule (only for apps known to forward audio — never "any process talking to that host", so
// a browser with a tab open on a web server on the remote Mac keeps playing): while a speaker on
// another host is active or connecting and such an app has a connection to ANY address of that
// host, the app's audio (and that of its media helpers exchanging traffic with the same host) is
// kept out of the capture and silent on this Mac. If the source itself is that app, the speaker
// is refused instead. Speakers on this Mac are out of scope.
// =====================================================================================

/// An app that plays a remote computer's sound on this Mac.
struct RemoteDesktopApp: Hashable, Sendable, Identifiable {
    var bundleID: String
    var name: String
    /// Shared services that play this app's audio; they count only while they exchange traffic
    /// with the same host (avconferenced also carries FaceTime calls).
    var mediaHelpers: [String] = []
    var isBuiltIn = false
    var id: String { bundleID }

    /// Verified on macOS 15.7: Screen Sharing.app holds the TCP control connection; the remote
    /// Mac's sound arrives over UDP in avconferenced, which plays it.
    static let screenSharing = RemoteDesktopApp(bundleID: "com.apple.ScreenSharing", name: "Screen Sharing",
                                                mediaHelpers: ["com.apple.avconferenced"], isBuiltIn: true)
    static let builtIn: [RemoteDesktopApp] = [screenSharing]
}

/// A network speaker on another host that is active or connecting.
struct GuardedSpeaker: Hashable, Sendable {
    var id: String
    var name: String
    /// All addresses of its host, on every interface.
    var addresses: Set<String>
}

/// "`appName` carries `speakerName`'s sound back to this Mac."
struct FeedbackLink: Hashable, Sendable, Identifiable {
    var appBundleID: String
    var appName: String
    var speakerID: String
    var speakerName: String
    var id: String { appBundleID + "|" + speakerID }
}

struct FeedbackDecision: Equatable, Sendable {
    /// Remote-desktop apps carrying an active speaker's sound back; their audio is suppressed.
    var links: [FeedbackLink] = []
    /// Kept out of the capture and silent on this Mac.
    var suppressed = ProcessSet()
    /// The source itself is the remote-desktop app showing the speaker's host: refuse the speaker.
    var conflicts: [FeedbackLink] = []
}

enum FeedbackGuard {
    static func decide(speakers: [GuardedSpeaker], apps: [RemoteDesktopApp], processes: [ProcessFact],
                       sourceBundleID: String?) -> FeedbackDecision {
        var d = FeedbackDecision()
        for app in apps {
            let own = processes.filter { !$0.isHelper && $0.bundleID == app.bundleID }
            let helpers = processes.filter { $0.isHelper && app.mediaHelpers.contains($0.bundleID) }
            for s in speakers where !s.addresses.isEmpty {
                guard own.contains(where: { !$0.addresses.isDisjoint(with: s.addresses) }) else { continue }
                let link = FeedbackLink(appBundleID: app.bundleID, appName: app.name, speakerID: s.id, speakerName: s.name)
                if let source = sourceBundleID, idMatches(source, app.bundleID) {
                    d.conflicts.append(link)
                    continue
                }
                d.links.append(link)
                d.suppressed.bundleIDs.insert(app.bundleID)
                for h in helpers where h.isAudioClient && !h.addresses.isDisjoint(with: s.addresses) {
                    d.suppressed.pids.insert(h.pid)
                }
            }
        }
        return d
    }

    /// `candidate` is `owner` or one of its sub-identifiers.
    static func idMatches(_ candidate: String, _ owner: String) -> Bool {
        candidate == owner || candidate.hasPrefix(owner + ".")
    }

    /// Notice for the source card.
    static func notice(_ link: FeedbackLink, problem: String?) -> String {
        if let problem {
            return "\(link.appName) carries \(link.speakerName)’s sound, which is playing this stream, but SyncCast cannot pause it (\(problem)). Mute \(link.appName) to avoid an echo."
        }
        return "\(link.appName) audio is paused: it carries \(link.speakerName)’s sound, which is playing this stream."
    }

    /// Banner in the source card: title and explanation.
    static func bannerTitle(_ link: FeedbackLink, problem: String?) -> String {
        problem == nil ? "\(link.appName) is muted on this Mac" : "\(link.appName) may echo \(link.speakerName)"
    }

    static func bannerText(_ link: FeedbackLink, problem: String?) -> String {
        if let problem {
            return "It plays \(link.speakerName)’s sound back here, but SyncCast cannot mute it (\(problem)). Mute \(link.appName) yourself to avoid an echo."
        }
        return "It plays \(link.speakerName)’s sound back here, so SyncCast keeps it silent and out of the capture while \(link.speakerName) plays."
    }

    /// Mark on the affected speaker's row.
    static func rowMark(_ link: FeedbackLink, problem: String?) -> String {
        problem == nil ? "\(link.appName) muted on this Mac while this plays" : "\(link.appName) may echo this speaker"
    }

    /// Reason shown on a refused speaker's row.
    static func conflictReason(_ link: FeedbackLink) -> String {
        "\(link.appName) is the source and shows \(link.speakerName): its sound would loop back. Choose another source to play here."
    }

    /// Plausible bundle identifier ("com.example.App"): letters, digits, '-', '.', at least one dot.
    static func isValidBundleID(_ s: String) -> Bool {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return false }
        return parts.allSatisfy { p in !p.isEmpty && p.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" } }
    }
}
