import Foundation
import LocalOutputKit
import SyncCastCore

// e2e-probe — system test: the sender pipeline and SyncCast receiver(s) connected for real,
// measuring when the same marker becomes audible on each output (from what every
// LocalOutputSink actually rendered, converted with its own latency model).
//
//   e2e-probe quick                      ≈1 min regression run with thresholds (exit 1 on failure)
//   e2e-probe long                       every scenario with full statistics tables (≈30 min)
//   e2e-probe run <scenario> [--seconds N]
//   e2e-probe list | devices
// Options: --device NAME, --device2 NAME (default: the first two devices `e2e-probe devices` calls
//          usable, built-in first)  --ppm P (source clock offset, default +37)  --no-effects  --verbose
// All real devices play at volume 0 (digital silence); the network is loopback only.

setvbuf(stdout, nil, _IOLBF, 0)
var argv = Array(CommandLine.arguments.dropFirst())
let command = argv.first ?? "help"
if !argv.isEmpty { argv.removeFirst() }
let opts = Options(args: argv)
verbose = opts.flag("--verbose")
Log.alsoPrintToStderr = verbose
Log.minimumLevel = verbose ? .debug : .info
try? FileManager.default.createDirectory(at: opts.workdir, withIntermediateDirectories: true)

let scenarios: [(name: String, what: String)] = [
    ("same-device", "item 1: A local vs B via AirPlay → in-process receiver, same device"),
    ("same-device-process", "item 1: as above, receiver in a separate process"),
    ("cross-device", "item 2: A on device X, B's receiver output on device Y (+ local reference on Y)"),
    ("multi-room", "item 3: two receivers (one in-process, one in a child process) fed by one sender"),
    ("events", "item 4: delay changes, sync offsets, discontinuities, silence, receiver restart, reconnect"),
    ("impaired", "item 5: two receivers with simulated network impairment and clock offset/drift"),
    ("delay-sweep", "item 6: AirPlay requiredDelay 2.0 → 0.15 s, loopback and impaired"),
    ("local-only", "local sinks only at the engine's local-only delay: underruns vs capture latency"),
    ("reconnect", "receiver restart → reconnect, receiver addressed as 127.0.0.1 / <host>.local / LAN IPv4"),
]

func finish(_ checks: [Checks], started: Double) -> Never {
    let failures = checks.flatMap(\.failures)
    let passed = checks.reduce(0) { $0 + $1.passed }
    print(String(format: "\n%d checks passed, %d failed (%.0f s)", passed, failures.count, HostClock.now() - started))
    for f in failures { print("  FAILED: \(f)") }
    Log.flush()
    exit(failures.isEmpty ? 0 : 1)
}

@MainActor
func runScenario(_ name: String, _ o: Options) -> Checks? {
    switch name {
    case "same-device": return scenarioSameDevice(o, child: false)
    case "same-device-process": return scenarioSameDevice(o, child: true)
    case "cross-device": return scenarioCrossDevice(o)
    case "multi-room": return scenarioMultiRoom(o)
    case "events": return scenarioEvents(o)
    case "impaired": return scenarioImpaired(o)
    case "delay-sweep": return scenarioDelaySweep(o)
    case "reconnect": return scenarioReconnect(o)
    case "local-only": return scenarioLocalOnly(o)
    case "quick": return quickRun(o)
    default: return nil
    }
}

/// Every scenario with its long-mode duration (seconds; per step for the sweep).
@MainActor
func longRun(_ o: Options) -> [Checks] {
    let plan: [(String, String?)] = [
        ("same-device", "300"), ("same-device-process", "300"), ("cross-device", "120"), ("multi-room", "180"),
        ("events", nil), ("impaired", "300"), ("delay-sweep", "40"),
    ]
    let only = o.value("--only").map { Set($0.split(separator: ",").map(String.init)) }
    var out: [Checks] = []
    for (name, secs) in plan where only?.contains(name) ?? true {
        var args = o.args
        if let secs, o.value("--seconds") == nil { args += ["--seconds", secs] }
        if let c = runScenario(name, Options(args: args)) { out.append(c) }
        pump(for: 2)
    }
    return out
}

let started = HostClock.now()
switch command {
case "child-receiver":
    exit(childReceiverMain(opts))
case "watch-devices":
    watchDevices(seconds: opts.double("--seconds", 60))
    exit(0)
case "list":
    for s in scenarios { print(String(format: "  %-20@ %@", s.name as NSString, s.what)) }
    exit(0)
case "devices":
    for d in OutputDeviceCatalog().devices() {
        let ok = (try? safeDevice(d.uid)) != nil
        print(String(format: "  %-28@ %-12@ %6.0f Hz  %@", d.name as NSString, d.transport.displayName as NSString, d.nominalSampleRate,
                     ok ? "usable" : "not used by this probe"))
    }
    exit(0)
case "quick":
    let c = MainActor.assumeIsolated { quickRun(opts) }
    finish([c], started: started)
case "long":
    let cs = MainActor.assumeIsolated { longRun(opts) }
    finish(cs, started: started)
case "run":
    guard let name = argv.first else { print("run <scenario>"); exit(2) }
    let o = Options(args: Array(argv.dropFirst()))
    let c = MainActor.assumeIsolated { runScenario(name, o) }
    guard let c else { print("unknown scenario \(name)"); exit(2) }
    finish([c], started: started)
default:
    print("usage: e2e-probe quick | long | run <scenario> [--seconds N] | list | devices")
    exit(2)
}
