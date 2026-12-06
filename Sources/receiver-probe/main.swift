import Foundation
import ReceiverKit
import SyncCastCore

// receiver-probe — exercise ReceiverKit headlessly.
//
//   receiver-probe unit
//   receiver-probe run [--name N] [--port P] [--seconds S] [--sink measure|null|wav:PATH]
//                      [--password PW] [--impair SPEC] [--preempt]
//   receiver-probe selftest [--python PATH] [--only a,b,..] [--long SECONDS]
//   receiver-probe sender --port P [--host H] [--codec alac|alacUncompressed|pcm] [--seconds S] [--plain]
//
// Exit status 0 = all checks passed.

setvbuf(stdout, nil, _IOLBF, 0)
var args = Array(CommandLine.arguments.dropFirst())
let mode = args.first ?? "help"
if !args.isEmpty { args.removeFirst() }

func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
func flag(_ name: String) -> Bool { args.contains(name) }

Log.minimumLevel = flag("--verbose") ? .debug : .info

switch mode {
case "unit":
    let c = Checks()
    runUnitTests(c)
    print(c.failures.isEmpty ? "\nALL \(c.passed) PASSED" : "\n\(c.failures.count) FAILURE(S): \(c.failures)")
    Log.flush()
    exit(c.failures.isEmpty ? 0 : 1)

case "run":
    exit(runReceiver())

case "selftest":
    exit(runSelfTest())

case "sender":
    exit(runSenderOnly())

case "clocktrace":
    exit(clockTrace())

default:
    print("""
    usage:
      receiver-probe unit
      receiver-probe run [--name N] [--port P] [--seconds S] [--sink measure|null|wav:PATH] [--password PW] [--impair SPEC] [--preempt]
      receiver-probe selftest [--python PATH] [--only unit,sender,ipv6,policy,quirks,pyatv,pyatv-password,impaired] [--long SECONDS]
      receiver-probe sender --port P [--host H] [--codec alac|alacUncompressed|pcm] [--seconds S] [--plain]
    impairment SPEC: offset=S,drift=PPM,delay=S,jitter=S,spike=P,loss=P,reorder=P
    """)
    exit(2)
}
