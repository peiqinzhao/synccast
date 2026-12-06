# SyncCast

Two macOS apps, built natively in Swift:

- **SyncCast** (sender): captures audio from the whole system, one application, or an input
  device, and plays it **in sync** on any number of speakers at once — local Core Audio devices
  (built-in, USB, HDMI, Bluetooth), AirPlay receivers on the network (classic RAOP and AirPlay 2),
  and SyncCast Satellite. Per-speaker volume, per-speaker sync trim and buffer, latency presets,
  10-band EQ / balance / master volume.
- **SyncCast Satellite** (receiver): turns a Mac into a wireless speaker. It is a classic
  AirPlay 1 (RAOP) receiver, so SyncCast — and iPhones/iPads/iTunes — can stream to it. It can
  also remote-control a SyncCast instance.

This is an independent, open take on the "send any audio to many speakers in sync" category. The
product name is SyncCast: never put another product's name in identifiers, UI strings, or assets,
and do not copy any existing product's artwork or visual styling.

`README.md` is the user-facing description. This file is the working brief for people and coding
agents changing the code. **If `CLAUDE.local.md` exists next to this file, read it right after
this one**: it is not in git and describes the machine you are on — its audio devices, which
network devices may be used for tests and under what conditions, and anything the owner has
agreed to. Without it, treat every device on the network as off limits.

## Environment

- Developed on macOS 15 on Apple silicon with **Command Line Tools only — no Xcode** (so: SwiftPM
  only, no `xcodebuild`, no XCTest; tests are self-test executables that exit non-zero on failure).
- Swift 6 toolchain, package uses **Swift 5 language mode**, deployment target macOS 14.
  Process-tap APIs need `@available(macOS 14.2, *)`.
- No third-party Swift packages. Use system frameworks (CoreAudio, AudioToolbox, Accelerate,
  Network, CryptoKit, CommonCrypto, Security, AppKit/SwiftUI).
- Code signing identity `SyncCast Dev Signing` lives in a dedicated keychain; run
  `scripts/setup-signing.sh` (idempotent) before signing. Sign with
  `codesign -f -s "SyncCast Dev Signing" --keychain ~/Library/Keychains/synccast-dev.keychain-db`.
  A stable identity matters: macOS privacy grants (system-audio recording, local network) are tied
  to it. Bundle ids: `app.synccast.SyncCast`, `app.synccast.Satellite`.
- If the repo sits in an iCloud-synced folder, iCloud tags new `.app` folders within seconds and
  `codesign` then refuses to sign in place. Assemble and sign bundles in a temp directory and
  `ditto` them into `build/` (`scripts/build-apps.sh` already does this).
- Virtual audio devices that have input streams (loopback-style drivers): starting IO on them
  from a process without microphone permission can park in coreaudiod for minutes. Do not use
  them as test devices. Output-only devices are fine — play digital silence on them.
- Display audio endpoints (DisplayPort/HDMI) can drop for a moment at intervals while the display
  sleeps. Use a built-in device for long or precise device tests.
- With the macOS Application Firewall in stealth mode, incoming LAN connections to unsigned
  binaries (probes) are silently dropped unless that exact path was allowed. Test network code
  over loopback; the signed apps get a one-time "accept incoming connections" prompt.
- Local Network privacy is keyed by the executable's Mach-O UUID: the first LAN connect of a
  freshly built binary fails instantly with `EHOSTUNREACH` for a few seconds. AirPlayKit's connect
  path rides this out; do not mistake it for a network fault.
- Core Audio from Swift: `AudioObjectRemovePropertyListenerBlock` reports success but does not
  remove a Swift closure (each bridging makes a new block). Use the `CAListener` helpers in
  CaptureKit / LocalOutputKit instead of calling it directly.
- **Pending permission dialogs block Core Audio.** While a "record system audio" / microphone
  dialog is unanswered, every tap start (and IO on devices with inputs) blocks ~3 minutes in
  coreaudiod and then fails. Never trigger such a dialog more than once; if a grant is missing,
  stop starting taps and report it.
- **Someone may be running the built app for real.** Check `pgrep -fl SyncCast` first. Never kill
  or relaunch a user's instance, never overwrite a bundle a process is running from (stage test
  bundles with `scripts/build-apps.sh --out build/next`, promote with `--promote build/next` —
  same bundle id and signature, so the same privacy grants), never run `--reset`, and make sure
  test/verify modes do not write the real preferences (`app.synccast.SyncCast` defaults domain)
  or the real pairing store (`~/Library/Application Support/SyncCast/`). They may be listening
  through it: anything that mutes or adds sound system-wide must be ≤ 3 s and ≤ −40 dBFS.
- **Feedback hazard.** A remote-desktop app that forwards another Mac's sound to this one (Apple
  Screen Sharing does) turns "system-wide capture + a speaker on that Mac" into an electronic
  feedback loop. The app has a guard for it; tests that stream to another machine use synthetic
  sources only — never system-wide capture.
- **Open-source hygiene.** Original Swift only, no FairPlay / MFi-auth circumvention, no keys or
  blobs extracted from vendor software beyond the one documented in `ReceiverKit/RAOPCrypto.swift`,
  and nothing machine- or person-specific in tracked files: no real names, device ids, public
  keys, host names, LAN addresses or home paths — fixtures use obviously fictional values
  (RFC 5737 / RFC 3849 ranges for addresses). Machine-specific facts go in `CLAUDE.local.md`.

## Build

```
swift build --scratch-path .build-<yourmodule> --product <product>    # e.g. --product airplay-probe
.build-<yourmodule>/debug/<product>
swift build --product core-selftest && .build/debug/core-selftest      # core contract tests
```

Several agents may build at the same time: **always pass your own `--scratch-path`** and build
only your own product(s), so you never wait on another build's lock or trip over someone else's
half-written module. `.build/` (default path) is reserved for the architect / final app builds.

## Regression (run all of it after touching a kit or SyncCastCore)

```
swift build && B=.build/debug
$B/core-selftest && $B/capture-probe --selftest && $B/airplay-probe --selftest && $B/receiver-probe unit
$B/control-probe test            # protocol, hostile input, native client (add `web` for headless-Chrome page tests)
$B/SyncCast --selftest           # app model against the mock backend
$B/output-probe                  # resampler/EQ DSP + real devices at volume 0 (silent)
$B/airplay-probe --shairport     # our sender → private shairport-sync, bit-exact + timing
PY=<venv>/bin/python             # a Python venv with pyatv installed (see CLAUDE.local.md)
$B/airplay-probe --ap2-oracle --python $PY     # AirPlay 2 sender vs. an independent pyatv-based receiver
$B/receiver-probe selftest --python $PY
$B/SyncCastSatellite --selftest --python $PY
swift build -c release --product e2e-probe && .build/release/e2e-probe quick   # the number that matters
scripts/build-apps.sh --out build/next   # signed bundles, staged
```

`e2e-probe` measures true end-to-end alignment (sender's local sink vs. AirPlaySink → RAOPReceiver
→ local sink, markers read from each sink's pre-gain tap): `quick` ≈ 1 min with thresholds,
`long` ≈ 35 min with tables, `run <scenario>` for one. Expect |B − A| of a few µs on loopback.
Real system-audio capture needs the user's privacy grant: `SyncCast.app --args --auth-status`
(via `open -n -W --stdout …`) reports it; `--verify-live --with-capture` exercises it, capturing
only its own helper processes.

## Architecture

Everything hangs off one idea: **a shared timeline with a host-clock mapping**.

```
 AudioSource ──► effects ──► meter ──► AudioTimeline ──► AudioSink × N
 (CaptureKit)   (EffectsKit)            (SyncCastCore)    LocalOutputKit · AirPlayKit
```

- `AudioTimeline` (Core): ring buffer of 44.1 kHz stereo Float32. Every frame has a permanent
  Int64 index, and `timeline.mapping` relates frame index ↔ host time (`HostClock`, i.e.
  `mach_absolute_time` in seconds — the same clock as `AudioTimeStamp.mHostTime`).
- Sender side: the mapping says frame `f` was *captured* at host time `t(f)`.
  **Every sink must make frame `f` audible at `t(f) + context.presentationDelay + sink.syncOffset`.**
  `presentationDelay` is the one global latency: `SyncEngine` sets it to the largest
  `requiredDelay` of the active sinks plus a capture allowance (≈ 0.1 s with only local devices;
  network speakers add their buffer — 0.15–0.5 s for Satellites and 0.3–2.0 s for other AirPlay
  receivers depending on the latency preset). It can change while playing; raising it must never
  replay programme.
- A capture stall of 60 ms – 5 s is **bridged**: `append` skips the head ahead by the missing
  frames (they read as silence) and keeps the mapping and its epoch, so audio captured before
  the stall still plays on schedule and sinks need not re-lock. Only longer stalls, backward
  jumps and `reset()` change the epoch. Writers that must know where a buffer will land before
  producing it use `appendPosition(forHostTime:)` — do not assume `head`.
- `SyncEngine` subtracts `AudioEffect.latencyFrames` from capture timestamps, so effect delay
  (the limiter's 64-frame look-ahead) is not a timing error.
- Each sink owns its clock problem: it compensates its own output latency and continuously
  corrects drift between its device/network clock and the timeline mapping. Sinks watch
  `mapping.epoch` — a change means a discontinuity: re-lock immediately.
- Satellite side: the same classes in "receiver mode". `ReceiverKit` writes decoded network audio
  with `timeline.write(at:)` and sets the mapping from the sender's sync packets so that it means
  "frame `f` must be *heard* at host time `t(f)`"; a `LocalOutputKit` sink then plays that timeline
  with `presentationDelay == 0`.

Read `Sources/SyncCastCore/Contracts.swift`, `AudioTimeline.swift`, `SyncEngine.swift`,
`HostClock.swift` before writing anything — they are short and they are the contract.

## Module ownership

| Path | Owner / purpose |
|---|---|
| `Package.swift`, `Sources/SyncCastCore`, `Sources/core-selftest`, `CLAUDE.md`, `scripts/setup-signing.sh` | **architect only** — do not edit. If you need a contract change, say so in your final report (exact change + why) and work around it locally meanwhile. |
| `Sources/CaptureKit`, `Sources/capture-probe` | Core Audio process taps / input capture → `AudioSource`; muting other processes |
| `Sources/LocalOutputKit`, `Sources/EffectsKit`, `Sources/output-probe` | Core Audio output sinks, resampler/drift lock, EQ/effects |
| `Sources/AirPlayKit`, `Sources/airplay-probe` | Bonjour discovery + AirPlay sender sinks (classic RAOP and AirPlay 2) |
| `Sources/ReceiverKit`, `Sources/receiver-probe` | RAOP receiver (network → timeline) |
| `Sources/SyncCast`, `Resources/`, `scripts/build-apps.sh` | main app UI, bundling, signing |
| `Sources/SyncCastSatellite`, `Sources/ControlKit` | Satellite app, remote control |
| `Sources/e2e-probe` | end-to-end alignment measurements across the kits |

Stay inside your paths. Kits depend only on `SyncCastCore`, never on each other.

## Rules

- **Audio safety — this is someone's home and it may be night.** Never play audible test audio
  above about −40 dBFS, keep bursts short, prefer silence, file/null sinks, and instrumentation
  (counters, timestamps) over listening. Never change the system volume or the default output
  device. Leave things as you found them (stop every process, tap, and aggregate device you start).
- **Network safety.** mDNS browsing is fine; do not scan beyond it. Connect only to receivers you
  start yourself on loopback, and to the real devices `CLAUDE.local.md` lists as approved — under
  exactly the conditions written there (typically: digital silence at muted volume, short
  sessions, clean teardown, never trigger or guess a pairing code). Every other device on the
  network is off limits. Real Apple receivers take one session at a time and can stall when
  sessions are opened back to back: space them out and never run them while a user's SyncCast is
  using that device.
- **Multi-homed hosts.** Bonjour reports one result per interface: de-duplicate, and prefer a
  wired path for timing-critical streams when a device is reachable both ways.
- **Real-time threads** (Core Audio IO procs, anything called from them): no allocation, no
  locks other than very short `os_unfair_lock`, no Objective-C/Swift runtime surprises (no
  `Array` growth, no `String`, no `Log`, no closures capturing boxed state that gets
  reallocated), no syscalls that can block. Preallocate; use `UnsafeMutablePointer` buffers;
  publish counters and log them from a normal thread.
- **Logging:** `Log.info("category", "…")` from `SyncCastCore` (stderr + `~/Library/Logs/SyncCast/<process>.log`).
- **References, not copies.** shairport-sync, owntone, pyatv, libraop etc. may be cloned into a
  scratch directory and read to learn protocol behaviour, and installed as test peers
  (`brew install shairport-sync`, pyatv in a venv outside the repo). Write original Swift; do not
  transliterate their code. Never install anything else system-wide.
- **Permissions (TCC).** System-audio capture and microphone access only work from a signed
  `.app` bundle launched with `open` (a bare CLI is attributed to the terminal). The first run
  shows a system dialog that only the user can click — if a grant is missing, verify everything
  else, say exactly what is unverified, and do not loop waiting.
- Prove it works: every module ships a probe/self-test that exercises the real thing headlessly
  and prints measured numbers. Report what you measured, and separately what you could not verify.
- Keep comments to what the code cannot say (protocol quirks, timing invariants, units).
- **Git.** When several agents share one working tree, they use read-only git only — `status`,
  `diff`, `log`, `show`, `grep`. Never `stash`, `checkout`, `restore`, `reset`, `clean`, `add` or
  `commit`: those would capture or destroy another agent's in-progress work. The architect
  commits and pushes.
