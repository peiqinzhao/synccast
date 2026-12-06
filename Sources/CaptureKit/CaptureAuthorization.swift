import AVFoundation
import Foundation

/// Privacy (TCC) state for capture.
///
/// System-audio capture ("Screen & System Audio Recording → System Audio Recording Only", TCC
/// service `kTCCServiceAudioCapture`) has no public query API, and without a grant a process tap
/// silently delivers zeros instead of failing. The TCC framework's preflight/request SPI is
/// loaded dynamically; if it is unavailable the status is `.undetermined`.
///
/// The grant is attributed to the *responsible* app bundle (identifier + signing certificate), so
/// this only gives meaningful answers inside a signed `.app` launched by LaunchServices; a bare CLI
/// is attributed to its terminal. Required Info.plist keys: `NSAudioCaptureUsageDescription`
/// (system audio / app capture), `NSMicrophoneUsageDescription` (input devices).
public enum CaptureAuthorization: Sendable {
    case authorized, denied, undetermined

    private static let service = "kTCCServiceAudioCapture" as CFString

    private typealias PreflightFn = @convention(c) (CFString, CFDictionary?) -> Int32
    private typealias RequestFn = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void

    private static let tcc: UnsafeMutableRawPointer? = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)

    private static let preflightFn: PreflightFn? = {
        guard let tcc, let sym = dlsym(tcc, "TCCAccessPreflight") else { return nil }
        return unsafeBitCast(sym, to: PreflightFn.self)
    }()

    private static let requestFn: RequestFn? = {
        guard let tcc, let sym = dlsym(tcc, "TCCAccessRequest") else { return nil }
        return unsafeBitCast(sym, to: RequestFn.self)
    }()

    /// Current system-audio capture grant (no prompt).
    public static func systemAudioStatus() -> CaptureAuthorization {
        guard let preflightFn else { return .undetermined }
        switch preflightFn(service, nil) {
        case 0: return .authorized
        case 1: return .denied
        default: return .undetermined
        }
    }

    /// Shows the system prompt if the state is undetermined; completion runs on an arbitrary queue.
    /// Once denied, macOS does not prompt again — the user must enable SyncCast in
    /// System Settings › Privacy & Security › Screen & System Audio Recording.
    public static func requestSystemAudio(_ completion: @escaping @Sendable (CaptureAuthorization) -> Void) {
        let current = systemAudioStatus()
        guard current == .undetermined, let requestFn else { completion(current); return }
        requestFn(service, nil) { granted in
            completion(granted ? .authorized : .denied)
        }
    }

    /// Microphone grant, needed for `.inputDevice` capture.
    public static func microphoneStatus() -> CaptureAuthorization {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .authorized
        case .denied, .restricted: return .denied
        case .notDetermined: return .undetermined
        @unknown default: return .undetermined
        }
    }

    public static func requestMicrophone(_ completion: @escaping @Sendable (CaptureAuthorization) -> Void) {
        let current = microphoneStatus()
        guard current == .undetermined else { completion(current); return }
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            completion(granted ? .authorized : .denied)
        }
    }

    /// URL that opens the relevant System Settings pane.
    public static let systemAudioSettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!
    public static let microphoneSettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!
}
