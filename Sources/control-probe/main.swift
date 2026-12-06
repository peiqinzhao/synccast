// control-probe — headless proof for ControlKit.
//
//   control-probe [test]          protocol + hostile-input + native client + Bonjour tests
//   control-probe web [outdir]    drives headless Chrome against the web remote (screenshots)
//   control-probe all [outdir]    test + web
//   control-probe serve [port] [statedir]   server with a realistic fake sender for manual trying
//
// Exits non-zero if any assertion fails.
import ControlKit
import Foundation
import SyncCastCore

let arguments = Array(CommandLine.arguments.dropFirst())
let mode = arguments.first ?? "test"
let verbose = arguments.contains("--verbose")
Log.minimumLevel = verbose ? .debug : .error
setvbuf(stdout, nil, _IOLBF, 0)
raiseFileLimit()
signal(SIGPIPE, SIG_IGN)

let defaultOut = (NSTemporaryDirectory() as NSString).appendingPathComponent("synccast-control-probe")

// Watchdog: never leave a hung probe (or its headless Chrome) behind.
let watchdog = DispatchSource.makeTimerSource(queue: .global())
watchdog.schedule(deadline: .now() + (mode == "serve" ? .infinity : 900))
watchdog.setEventHandler {
    print("control-probe: watchdog fired (900 s) — aborting")
    ChromeRegistry.killAll()
    exit(3)
}
watchdog.resume()

Task { @MainActor in
    let t = TestContext()
    let positional = arguments.dropFirst().filter { !$0.hasPrefix("--") }
    switch mode {
    case "test":
        let only = positional.first
        await runTests(t, only: only)
    case "web":
        await WebTests.run(t, outDir: positional.first ?? defaultOut + "/web")
    case "all":
        await runTests(t, only: nil)
        await WebTests.run(t, outDir: positional.first ?? defaultOut + "/web")
    case "serve":
        Log.minimumLevel = .info
        await Serve.run(port: UInt16(positional.first ?? "") ?? 0, stateDir: positional.dropFirst().first ?? defaultOut)
        return
    default:
        print("usage: control-probe [test [protocol|hostile|client]|web [outdir]|all [outdir]|serve [port] [statedir]]")
        exit(2)
    }
    let ok = t.summary()
    ChromeRegistry.killAll()
    Log.flush()
    exit(ok ? 0 : 1)
}

@MainActor
func runTests(_ t: TestContext, only: String?) async {
    if only == nil || only == "protocol" { await ProtocolTests.run(t) }
    if only == nil || only == "hostile" { await HostileTests.run(t) }
    if only == nil || only == "client" { await ClientTests.run(t) }
}

dispatchMain()
