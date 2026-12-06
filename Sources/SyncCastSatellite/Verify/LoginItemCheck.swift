import Foundation
import ServiceManagement
import SyncCastCore

/// `--verify-login-item`: proves `SMAppService.mainApp` works for this (self-signed, non-App-Store)
/// bundle by registering, reading the status, and unregistering again — leaving things as found.
/// Must run from the binary inside the .app (Bundle.main has to be the bundle).
@MainActor
enum LoginItemCheck {
    static func run() -> Bool {
        print("bundle: \(Bundle.main.bundleURL.path) id=\(Bundle.main.bundleIdentifier ?? "none")")
        guard LoginItem.isBundled else {
            print("FAIL: not running inside an app bundle")
            return false
        }
        let service = SMAppService.mainApp
        let before = service.status
        print("status before: \(describe(before))")
        var ok = true
        if before != .enabled {
            do {
                try service.register()
                print("register(): ok")
            } catch {
                print("register(): \(error)")
                ok = false
            }
            let during = service.status
            print("status after register: \(describe(during))")
            if during != .enabled && during != .requiresApproval { ok = false }
            do {
                try service.unregister()
                print("unregister(): ok")
            } catch {
                print("unregister(): \(error)")
                ok = false
            }
        } else {
            print("already enabled by the user — leaving it registered")
        }
        let after = service.status
        print("status after: \(describe(after))")
        if before != .enabled && after == .enabled { ok = false }
        print(ok ? "PASS" : "FAIL")
        Log.info("app", "login item check: \(ok ? "pass" : "fail") (before \(describe(before)), after \(describe(after)))")
        return ok
    }

    static func describe(_ s: SMAppService.Status) -> String {
        switch s {
        case .notRegistered: return "notRegistered"
        case .enabled: return "enabled"
        case .requiresApproval: return "requiresApproval"
        case .notFound: return "notFound"
        @unknown default: return "unknown(\(s.rawValue))"
        }
    }
}
