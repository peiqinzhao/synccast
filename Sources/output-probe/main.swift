import Foundation
import LocalOutputKit
import SyncCastCore

// output-probe — headless proof for LocalOutputKit and EffectsKit. Exit code 0 = all assertions passed.
//
//   output-probe                      list + DSP + simulation + EQ + failure tests + silent device tests
//   output-probe --list               devices, transport, rate, channels, latency components
//   output-probe --resampler | --sim | --eq | --failure
//   output-probe --sink DEV           sender-mode run on DEV (name, part of name, or UID)
//   output-probe --receiver DEV       receiver-mode run (write(at:) + setMapping, delay 0)
//   output-probe --dual DEV1 DEV2     two sinks at once, relative alignment
//   output-probe --disappear DEV      private aggregate around DEV is destroyed while playing
//   output-probe --rate-change DEV    opt-in: DEV's nominal rate is switched and restored while playing
//   --audible                         play the −40 dBFS marker pulses (default: volume 0, timing from the tap)
//
// Device runs never pick the default output device on their own (it may be someone's headphones).

Log.alsoPrintToStderr = false
setvbuf(stdout, nil, _IOLBF, 0)

var args = Array(CommandLine.arguments.dropFirst())
let audible = args.contains("--audible")
args.removeAll { $0 == "--audible" }

func value(after flag: String, count: Int = 1) -> [String]? {
    guard let i = args.firstIndex(of: flag), i + count < args.count else { return nil }
    return Array(args[(i + 1)...(i + count)])
}

func device(_ q: String) -> OutputDevice? {
    if let d = findDevice(q) { return d }
    Probe.check(false, "device '\(q)' not found")
    return nil
}

/// Physical, non-default devices suitable for unattended silent runs. Built-in first: display
/// endpoints (DisplayPort/HDMI) drop out while the display sleeps.
func defaultTestDevices() -> [OutputDevice] {
    let all = OutputDeviceCatalog().devices().filter { !$0.isDefaultOutput }
    let preferred: [OutputDevice.Transport] = [.builtIn, .usb, .displayPort, .hdmi]
    return preferred.flatMap { t in all.filter { $0.transport == t } }
}

let t0 = Date()
if args.isEmpty {
    runList()
    runResamplerTests()
    runSimulationTests()
    runEffectsTests()
    runFailureTests()
    runChannelMapperTests()
    let devs = defaultTestDevices()
    if let a = devs.first { runSinkTest(a, audible: false) }
    if let a = devs.first { runReceiverTest(a, audible: false) }
    if devs.count > 1 { runDualTest(devs[0], devs[1], audibleA: false, audibleB: false) }
    if let a = devs.first { runDisappearTest(a); runCatalogMonitorTest(a) }
    if devs.count > 1 { runAggregateLayoutTest(devs[0], devs[1]) }
} else {
    if args.contains("--list") { runList() }
    if args.contains("--resampler") { runResamplerTests() }
    if args.contains("--sim") { runSimulationTests() }
    if args.contains("--eq") { runEffectsTests() }
    if args.contains("--failure") { runFailureTests(); runChannelMapperTests() }
    if let v = value(after: "--sink"), let d = device(v[0]) { runSinkTest(d, audible: audible) }
    if let v = value(after: "--receiver"), let d = device(v[0]) { runReceiverTest(d, audible: audible) }
    if let v = value(after: "--disappear"), let d = device(v[0]) { runDisappearTest(d); runCatalogMonitorTest(d) }
    if let v = value(after: "--rate-change"), let d = device(v[0]) { runRateChangeTest(d) }
    if let v = value(after: "--dual", count: 2), let a = device(v[0]), let b = device(v[1]) {
        runDualTest(a, b, audibleA: audible, audibleB: audible)
    }
}

print(String(format: "\n%d checks passed, %d failed (%.1f s)", Probe.passes, Probe.failures.count, Date().timeIntervalSince(t0)))
for f in Probe.failures { print("  FAILED: \(f)") }
Log.flush()
exit(Probe.failures.isEmpty ? 0 : 1)
