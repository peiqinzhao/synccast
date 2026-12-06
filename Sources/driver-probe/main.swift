import Foundation
import SyncCastCore

// driver-probe: talks to the installed SyncCast virtual output device through the HAL
// (Drivers/VirtualOutput, docs/virtual-output.md). Never changes the default output or the volume.

setvbuf(stdout, nil, _IOLBF, 0)

let usage = """
usage: driver-probe <command> [options]

  status                      is the device installed and loaded; its properties as the HAL reports
                              them; is it the default output (exit 0 also when not installed)
  set-latency <seconds>       set the latency the device reports and keep renewing it until Ctrl-C
      [--lease S]             lease length (default 5 s); the device falls back to 0 when it runs out
      [--once]                set once and exit (the value then expires after the lease)
      [--seconds N]           hold for N seconds, then release
  clear-latency               release: the device reports latency 0
  watch [--seconds N]         print latency / volume / mute / rate / controller changes
  io-test [--seconds N]       run a silent client on the device (default 10 s) and report callback
      [--change-latency S]    timing against the host clock; optionally change the latency half way
      [--device NAME]         run against another output-only device instead (checks the probe itself)
  selftest                    checks that need no device
"""

let arguments = Array(CommandLine.arguments.dropFirst())
guard let command = arguments.first else { print(usage); exit(2) }
let rest = Array(arguments.dropFirst())
switch command {
case "status": exit(StatusCommand.run())
case "set-latency": exit(LatencyCommand.set(rest))
case "clear-latency": exit(LatencyCommand.clear())
case "watch": exit(Watch.run(rest))
case "io-test": exit(IOTest.run(rest))
case "selftest": exit(SelfTest.run())
case "help", "-h", "--help": print(usage); exit(0)
default: print(usage); exit(2)
}
