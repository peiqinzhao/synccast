# SyncCast

Play any audio from your Mac on many speakers at once, in sync: the Mac's own outputs
(built-in, USB, HDMI/DisplayPort, Bluetooth), AirPlay receivers on your network, and other Macs
running **SyncCast Satellite**.

Two native macOS apps, written in Swift with system frameworks only (no third-party packages):

- **SyncCast** (the sender) captures audio from the whole system, from one application, or from
  an audio input device, and plays it on any combination of speakers at the same moment. Each
  speaker has its own volume and sync trim; there is a master volume, balance and a 10-band
  equalizer with presets. It can be remote-controlled from a browser or from SyncCast Satellite.
- **SyncCast Satellite** (the receiver) turns a Mac into a wireless speaker. It is a classic
  AirPlay (AirPlay 1 / RAOP) receiver, so SyncCast — and other AirPlay senders — can stream to it.
  It plays on the output device you choose and can also remote-control a SyncCast on another Mac.

![SyncCast main window next to its Advanced Speaker Options window. The main window shows the source card "System-Wide Audio" with a level meter, the "This Mac" speakers (headphones, built-in speakers, a display's speakers, a Bluetooth speaker waiting to reconnect), the "Network" speakers (an Apple TV and a MacBook Air marked "AirPlay 2 · experimental") and the footer "Delay 0.36 s · set by AppleTV · Lowest", "Playing on 4 speakers". The options window shows a Sync slider and lock statistics per speaker and, for the Apple TV, the network Buffer row.](docs/images/synccast-main-and-advanced.png)

*Left: the main window — the source, local speakers under "This Mac", network speakers under
"Network", and the overall delay at the bottom. Right: Advanced Speaker Options — per-speaker sync
trim, live lock statistics and the network buffer.*

The best-known commercial product in this category is Rogue Amoeba's Airfoil; SyncCast is an
independent project with its own code, design and name.

## Status

SyncCast is a young project developed on one Apple-silicon Mac running macOS 15. Be aware of
what has and has not been tried.

**Works, and has been used on real hardware**

- Capture of system-wide audio and of single applications (Core Audio process taps).
- Local outputs: built-in speakers and headphone jack, a display's DisplayPort audio, and a
  Bluetooth speaker — all playing together, each locked to the shared timeline.
- SyncCast Satellite on a second Mac over wired Ethernet.
- AirPlay 2 receivers through the **experimental** AirPlay 2 sender path: an Apple TV HD and a
  Mac's built-in AirPlay Receiver, including one-time pairing with the code the receiver shows.
- Classic AirPlay sending is checked automatically against shairport-sync (bit-exact audio and
  timing, over loopback).

**Not implemented**

- Chromecast / Google Cast.
- SyncCast Satellite for iPhone or iPad.
- Video / lip-sync compensation in the app. The building block exists but is not wired in: an
  experimental virtual output device (`Drivers/VirtualOutput`, see
  [`docs/virtual-output.md`](docs/virtual-output.md)) that reports SyncCast's delay to video
  players. Installed by hand on macOS 15 and told the delay with `driver-probe`, it made Safari
  and Chrome delay their picture to match the speakers (Chrome only after it had reopened its
  audio output). SyncCast itself does not select or drive the device yet. The driver is strictly
  opt-in: nothing builds or installs it unless you run its scripts yourself.
- An AirPlay 2 receiver in Satellite (it is a classic AirPlay receiver).

**Not verified**

- HomePod and third-party AirPlay 2 speakers (the transient-pairing path is covered only by tests).
- AirPort Express and other hardware classic AirPlay receivers.
- Satellite over Wi-Fi, and streaming to Satellite from an iPhone, iPad or the Music app (the
  self-test emulates such a sender with pyatv).
- Capture from an audio input device.
- How Apple's receivers behave at the lower latency presets over long sessions (listened to for
  minutes, otherwise tested silently).
- The feedback guard beyond a single real-world occurrence (it engaged as designed when a Mac
  under Screen Sharing became a speaker; otherwise the loop is simulated in tests).
- Intel Macs and macOS 14.

Observed and not yet understood: a Mac's AirPlay Receiver can take ten seconds or more to accept
a session, and during testing both Apple receivers stopped answering new sessions for a while
after many sessions were opened back to back.

## Requirements

- macOS 14.2 or later for SyncCast (process taps); Satellite runs on macOS 14.0 or later.
  Developed and tested on macOS 15 on Apple silicon.
- Apple's **Command Line Tools** are enough (`xcode-select --install`): the project builds with
  Swift Package Manager; Xcode is not needed. Swift 6 toolchain, Swift 5 language mode.

## Build, sign and run

```sh
scripts/setup-signing.sh     # once: create a local self-signed signing identity
scripts/build-apps.sh        # build and sign build/SyncCast.app and "build/SyncCast Satellite.app"
open build/SyncCast.app
open "build/SyncCast Satellite.app"   # on the Mac that should become a speaker
```

Why the signing step: macOS ties privacy permissions (system-audio recording, microphone, local
network) to an app's code signature. An ad-hoc signature changes with every build, so macOS
would ask again after each rebuild. `setup-signing.sh` creates a self-signed identity called
"SyncCast Dev Signing" in a dedicated keychain (`~/Library/Keychains/synccast-dev.keychain-db`)
and adds that keychain to your search list; it touches nothing in your login keychain. The
keychain's password is fixed in the script and is not a secret — it protects only this local,
self-signed identity. Undo with
`security delete-keychain ~/Library/Keychains/synccast-dev.keychain-db`. Without the identity,
`build-apps.sh` falls back to ad-hoc signing and says so loudly.

`build-apps.sh` options: `--release`, `--synccast-only` / `--satellite-only`, `--out DIR` (stage
bundles elsewhere while the apps in `build/` are running), `--promote DIR`, `--run`. See
`scripts/build-apps.sh --help`. Bundles are assembled in a temporary directory and then copied
into `build/`, because File Provider (e.g. an iCloud-synced folder) flags new `.app` folders in a
way that makes `codesign` refuse them.

The apps are not notarized; they are meant to be built from source. Useful launch options:
`SyncCast --mock` (simulated devices and audio, marked DEMO) and `SyncCast --no-network`
(local speakers only).

## Permissions macOS asks for

| Permission | App | Why |
|---|---|---|
| Screen & System Audio Recording → System Audio Recording Only | SyncCast | To capture system-wide or per-app audio. Asked the first time capture starts. |
| Microphone | SyncCast | Only if you choose an audio input device as the source. |
| Local Network | both | Finding AirPlay speakers, Satellites and remotes with Bonjour, and streaming to them; Satellite needs it to appear as a speaker. |
| Incoming connections (only if the macOS firewall is on) | both | Satellite receives audio and timing; SyncCast receives AirPlay timing/control traffic and, if enabled, remote-control connections. |
| Login Items | Satellite | Only if you turn on "Open at login". |

Capture permissions apply to the signed `.app` launched normally (Finder or `open`). A bare
binary started from a terminal is attributed to the terminal instead. Answer a permission dialog
when it appears: while one is pending, Core Audio blocks capture for minutes.

## Using it

**Sources.** System-Wide Audio, one application, or an input device. With System-Wide Audio you
can list apps that must never be captured. If an app does not play its own audio (see the
web-app note under Known limitations), SyncCast says so next to the source.

**Speakers.** The main window lists the Mac's outputs under *This Mac* and network speakers under
*Network*; switch any combination on. A speaker that disappears (a Bluetooth speaker switched off,
say) stays selected and reconnects when it comes back. AirPlay 2 receivers are marked
*experimental*; one that admits only its owner's devices is listed with a hint about which
setting to change on it. Pairing codes appear on the receiver's screen (or TV) only after you
click that speaker in SyncCast; the code is never stored, only the resulting pairing.

**Per-speaker sync.** *Advanced Speaker Options* (right half of the screenshot) has a Sync slider
per speaker (±1 s, positive plays later) for speakers whose own latency report is off — typical
for some Bluetooth and AirPlay 2 devices — plus live lock statistics (timing error, clock rate
offset, re-locks, underruns) and, for network speakers, the buffer.

**Latency presets.** Everything plays at *capture time + one shared delay*. The delay is set by
the active speaker that needs the most time, plus about 60 ms to capture the audio, and the
footer of the main window shows it with the speaker that sets it ("Delay 0.36 s · set by AppleTV
· Lowest" in the screenshot: a 0.30 s network buffer plus capture). For network speakers the
buffer is a choice — more buffer rides out network hiccups, less makes the delay shorter:

| Network speaker latency | SyncCast Satellite | Other AirPlay receivers |
|---|---|---|
| Standard (most robust) | 0.50 s | 2.0 s |
| Low (default) | 0.25 s | 0.50 s |
| Lowest (may drop out on a busy network) | 0.15 s | 0.30 s |

Any network speaker can override its buffer (0.10–2.0 s) in Advanced Speaker Options. With only
local speakers the delay is a few tens of milliseconds, more if a Bluetooth device is active (the
others wait for it). A speaker whose stream shows gaps at the chosen setting gets a note; nothing
changes automatically.

**Effects.** Master volume, balance, 10-band equalizer with presets and a look-ahead limiter,
applied once before the audio is distributed.

**Remote control.** Settings › Remote Control turns on a small server with a web remote (open the
shown address or QR code on a phone) and pairs remotes with a code. SyncCast Satellite can also
pair with and control a SyncCast on another Mac.

**SyncCast Satellite.** Choose the output device, a name, an optional password, volume and sync
trim; it shows who is playing (with track info and artwork when the sender provides them) and
can open at login.

## Self-tests

There is no XCTest (Command Line Tools only). Every module ships a self-test executable that
exercises the real thing headlessly, prints what it measured and exits non-zero on failure:

```sh
swift build
B=.build/debug
$B/core-selftest                  # timeline, host-clock mapping, engine contracts
$B/capture-probe --selftest       # capture plumbing that needs no permission
$B/receiver-probe unit            # RAOP receiver units
$B/control-probe test             # remote-control protocol, hostile input, native client
$B/SyncCast --selftest            # the app model against a simulated backend
$B/output-probe                   # resampler/EQ DSP and real output devices at volume 0
$B/airplay-probe --selftest       # AirPlay sender: crypto known-answer tests, loopback receivers
```

More, with external test peers (installed only into a directory of your choice):

```sh
python3 -m venv venv && venv/bin/pip install pyatv     # an independent AirPlay sender/oracle
$B/receiver-probe selftest --python venv/bin/python
$B/SyncCastSatellite --selftest --python venv/bin/python
brew install shairport-sync && $B/airplay-probe --shairport   # our sender → shairport-sync
$B/control-probe web              # the web remote in headless Google Chrome
swift build -c release --product e2e-probe && .build/release/e2e-probe quick
```

`e2e-probe` measures true end-to-end alignment: the same marker leaving a local output and
leaving an output behind AirPlay sender → Satellite receiver, on loopback. Expect differences of
a few microseconds.

Tests that touch real hardware stay silent: they play digital silence (volume 0), only on
output-only devices that are not your current default output and not headphones, and never
start IO on a device that has inputs (that can block Core Audio waiting on a microphone-permission
decision). When a Mac has no such device, those parts are skipped with a note;
`SyncCastSatellite --selftest --devices "A,B"` and `e2e-probe --device A --device2 B` choose
devices explicitly. Network tests use loopback. Real capture needs the permission and the signed
app: `SyncCast --verify-live --with-capture`, launched with `open`.

## Architecture

Everything hangs off one idea: a **shared timeline with a host-clock mapping**.

```
 AudioSource ──► effects ──► meter ──► AudioTimeline ──► AudioSink × N
 (CaptureKit)   (EffectsKit)            (SyncCastCore)    LocalOutputKit · AirPlayKit
```

The timeline is a ring buffer of 44.1 kHz stereo audio in which every frame has a permanent
index, and a mapping says when frame *f* was captured (in `mach_absolute_time` seconds). Every
sink makes frame *f* audible at *capture time + shared delay + its own sync trim*, compensating
its own output latency and continuously correcting the drift between its clock (sound card,
network receiver) and the host clock. Satellite reuses the same pieces in receiver mode: network
audio is written into a timeline whose mapping means "frame *f* must be heard at host time *t*",
and a local output sink plays it.

| Module | Role | Start reading |
|---|---|---|
| `SyncCastCore` | Contracts, timeline, engine, host clock, logging | `Contracts.swift`, `AudioTimeline.swift`, `SyncEngine.swift`, `HostClock.swift` |
| `CaptureKit` | Process taps, per-app and input capture, muting/excluding processes | `CaptureSource.swift`, `TapGraph.swift`, `ProcessResolver.swift`, `AudioSuppressor.swift` |
| `EffectsKit` | EQ, balance, limiter | `EffectsChain.swift`, `DSP.swift` |
| `LocalOutputKit` | Core Audio output sinks with drift-locked resampling | `LocalOutputSink.swift`, `DriftLockedRenderer.swift`, `PolyphaseResampler.swift` |
| `AirPlayKit` | Bonjour discovery, classic AirPlay and AirPlay 2 sender sinks | `AirPlaySink.swift`, `Discovery/AirPlayBrowser.swift`, `Session/`, `Timing/TimingModel.swift` |
| `ReceiverKit` | Classic AirPlay receiver (RTSP, RTP, clock recovery) | `RAOPReceiver.swift`, `RTPStream.swift`, `ClockEstimator.swift` |
| `ControlKit` | Remote-control server, web remote, native client | `Server/ControlServer.swift`, `Web/WebRemotePage.swift`, `Client/ControlClient.swift` |
| `SyncCast` | Sender app (SwiftUI/AppKit) | `Model/AppModel.swift`, `Live/LiveBackend.swift` |
| `SyncCastSatellite` | Receiver app | `Model/SatelliteModel.swift`, `Model/OutputController.swift` |

Each kit depends only on `SyncCastCore`. Probes live next to them (`Sources/*-probe`).

## Known limitations

- **Browser web apps.** A web app installed from a Chromium browser (Chrome, Edge, Brave, …) is
  a thin shim; its sound is played by the browser's single audio process. Choosing such a web app
  as the source therefore captures everything that browser plays, and SyncCast says so next to
  the source.
- **Feedback guard (Screen Sharing).** If this Mac shows another Mac with Screen Sharing, the other
  Mac's sound is played here — and if that Mac is also a SyncCast speaker, system-wide capture
  would send its sound back to it: an electronic feedback loop. While such a speaker is active
  and Screen Sharing is connected to it, SyncCast pauses Screen Sharing's audio (muted on this
  Mac and kept out of the capture) and shows a banner; if Screen Sharing itself is the source,
  that speaker is refused. On by default (Settings › Prevent feedback); other remote-desktop apps
  can be added.
- AirPlay 2 support is experimental; such a speaker may need the Sync slider to line up with the
  others.
- A Mac whose AirPlay Receiver is set to accept only the owner's devices refuses SyncCast; set
  "Allow AirPlay for" to "Anyone on the Same Network" on that Mac.
- A display's audio output (HDMI/DisplayPort) can disappear briefly while the display sleeps;
  the speaker reconnects when it returns.

## Legal and trademarks

SyncCast is an independent project. It is not affiliated with, sponsored by or endorsed by
Apple Inc. or Rogue Amoeba Software. AirPlay, Apple TV, HomePod, AirPort Express, Mac and macOS
are trademarks of Apple Inc., registered in the U.S. and other countries. Other names are
trademarks of their respective owners and are used only to describe compatibility.

The classic AirPlay (RAOP) receiver in SyncCast Satellite contains the widely published AirPort
Express RSA private key, which every open-source AirPlay 1 receiver ships, solely for
interoperability with existing senders (see `Sources/ReceiverKit/RAOPCrypto.swift`). SyncCast
implements no FairPlay and no MFi authentication, and contains no code, keys or other material
extracted from Apple software beyond that key. The AirPlay 2 sender uses only published
cryptography (SRP-6a, Ed25519, X25519, ChaCha20-Poly1305, HKDF).

## Acknowledgements

The protocol behaviour SyncCast implements was learned by reading the source and documentation
of these open-source projects and by testing against some of them:

- [shairport-sync](https://github.com/mikebrady/shairport-sync) — AirPlay receiver; also the test
  peer for SyncCast's classic AirPlay sender.
- [OwnTone](https://github.com/owntone/owntone-server) — AirPlay sender behaviour (timing, packet
  formats, AirPlay 2 pairing).
- [pyatv](https://github.com/postlund/pyatv) — AirPlay/RAOP client used as an independent sender
  and AirPlay 2 oracle in the self-tests.
- libraop (RAOP sender) — latency and timing behaviour of hardware receivers.
- Emanuele Cozzi's AirPlay 2 protocol notes and the openairplay community write-ups — the AirPlay
  2 feature bits and TXT records.

SyncCast contains no code from these projects; everything is original Swift. Test peers (pyatv,
shairport-sync) are installed separately and are not part of this repository.

## License

Copyright 2026 The SyncCast Authors.

Licensed under the Apache License, Version 2.0 — see [`LICENSE`](LICENSE).
