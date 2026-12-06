import AppKit
import LocalOutputKit
import SyncCastCore

// SyncCast Satellite entry point (AppKit lifecycle hosting SwiftUI views).
//
//   SyncCastSatellite                       normal launch: advertise this Mac as a speaker
//   SyncCastSatellite --reset               forget saved settings first
//   SyncCastSatellite --selftest [--verbose] [--only a,b] [--python PATH] [--devices "A,B"]
//                                           headless tests of the real model against real senders;
//                                           exit code = result (see Verify/SelfTest.swift)
//   SyncCastSatellite --snapshot <dir>      render every window/state to PNG, then exit
//   SyncCastSatellite --list-devices         print the output devices Satellite sees
//   SyncCastSatellite --verify-login-item   register + unregister the login item (run the binary
//                                           inside the .app bundle); exit code = result

let arguments = CommandLine.arguments
setvbuf(stdout, nil, _IOLBF, 0)

if arguments.contains("--selftest") {
    Log.alsoPrintToStderr = arguments.contains("--verbose")
    signal(SIGPIPE, SIG_IGN)
    Task { @MainActor in
        let ok = await SelfTest.run(arguments: arguments)
        Log.flush()
        exit(ok ? 0 : 1)
    }
    RunLoop.main.run()
}

if arguments.contains("--list-devices") {
    for d in OutputDeviceCatalog().devices() {
        print("\(d.isDefaultOutput ? "*" : " ") \(d.name)  [\(d.uid)]  \(d.transport.rawValue)  \(Int(d.nominalSampleRate)) Hz  \(d.outputChannels) ch")
    }
    exit(0)
}

if arguments.contains("--verify-login-item") {
    Task { @MainActor in
        let ok = LoginItemCheck.run()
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
        app.setActivationPolicy(.accessory)
    }
    // SIGTERM (pkill, scripts) quits like ⌘Q: advertising stops and the session ends politely.
    signal(SIGTERM, SIG_IGN)
    let terminationSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    terminationSource.setEventHandler {
        RunLoop.main.perform(inModes: [.common]) { NSApp.terminate(nil) }
    }
    terminationSource.resume()
    withExtendedLifetime((delegate, terminationSource)) {
        app.run()
    }
}
