import AppKit
import SyncCastCore

// SyncCast entry point (AppKit lifecycle hosting SwiftUI views).
//
//   SyncCast                          normal launch (live backend)
//   SyncCast --mock                   simulated devices and audio (DEMO badge)
//   SyncCast --no-network             live, but no AirPlay discovery (local speakers only)
//   SyncCast --reset                  forget all saved state first
//   SyncCast --selftest               headless AppModel tests against the mock backend; exit code = result
//   SyncCast --verify-live [--with-capture] [--workdir DIR]
//                                     headless end-to-end run of the live backend on this Mac
//                                     (synthetic source; real taps only with --with-capture and the grant)
//   SyncCast --auth-status            print the capture permissions as seen by this process, exit
//   SyncCast --snapshot <dir> [--live]  render every window/state to PNG (mock, or live backend), exit

let arguments = CommandLine.arguments

// Test, verification, snapshot and mock runs log to their own file (Log names it after the
// process), never into SyncCast.log, which belongs to the user's real sessions.
if let mode = ["--selftest", "--verify-live", "--verify-helper", "--snapshot", "--mock"].first(where: arguments.contains) {
    ProcessInfo.processInfo.processName = "SyncCast" + mode.replacingOccurrences(of: "--", with: "-")
    // Never the user's AirPlay 2 pairings (shared with airplay-probe): --verify-live points this
    // at a file in its work directory, the others keep pairings in memory.
    LiveBackend.isolatePairings(file: nil)
}

// Headless modes launched through LaunchServices (`open … --args --verify-live`) must not show a
// Dock icon next to the user's running SyncCast.
if arguments.contains("--verify-live") || arguments.contains("--auth-status") {
    NSApplication.shared.setActivationPolicy(.prohibited)
}

if arguments.contains("--auth-status") {
    print("bundle: \(Bundle.main.bundleIdentifier ?? "none (bare executable: attributed to the terminal)")")
    print("system audio: \(LiveBackend.preflightDescription(.systemWide))")
    print("microphone: \(LiveBackend.preflightDescription(.inputDevice(uid: "")))")
    exit(0)
}

if arguments.contains("--verify-helper") {
    exit(VerifyHelper.run(arguments))
}

if arguments.contains("--verify-live") {
    Log.alsoPrintToStderr = arguments.contains("--verbose")
    setvbuf(stdout, nil, _IOLBF, 0)
    Task { @MainActor in
        let ok = await LiveVerify.run(arguments)
        Log.flush()
        exit(ok ? 0 : 1)
    }
    RunLoop.main.run()
}

if arguments.contains("--selftest") {
    Log.alsoPrintToStderr = arguments.contains("--verbose")
    Task { @MainActor in
        let ok = await SelfTest.run()
        Log.flush()
        exit(ok ? 0 : 1)
    }
    RunLoop.main.run()
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate(options: LaunchOptions(arguments: arguments))
    app.delegate = delegate
    if delegate.options.snapshotDirectory != nil {
        // No Dock icon; set before launch so the launch-time activation applies and windows
        // draw in their active state.
        app.setActivationPolicy(.accessory)
    } else if Bundle.main.bundleIdentifier == nil {
        // Bare executable (development): behave like a regular app anyway.
        app.setActivationPolicy(.regular)
    }
    // SIGTERM (e.g. `pkill`, scripts/build-apps.sh --run) quits like ⌘Q: speakers and capture are
    // stopped and state is saved before exiting.
    signal(SIGTERM, SIG_IGN)
    let terminationSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    terminationSource.setEventHandler {
        // Not from inside this main-queue block: `.terminateLater` spins a nested run loop, and the
        // shutdown work (main-actor jobs on the main queue) could not run until the block returns.
        RunLoop.main.perform(inModes: [.common]) { NSApp.terminate(nil) }
    }
    terminationSource.resume()
    withExtendedLifetime((delegate, terminationSource)) {
        app.run()
    }
}
