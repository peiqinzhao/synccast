# SyncCast virtual output device

**Optional and opt-in.** SyncCast and SyncCast Satellite work without this driver. Nothing builds,
installs or selects it for you: `scripts/build-apps.sh` does not touch it, and the apps never
use it. It only exists on a Mac whose owner has run `scripts/build-driver.sh` and
`sudo scripts/install-driver.sh` (which needs an administrator password and restarts Core
Audio), and `sudo scripts/uninstall-driver.sh` removes it again. It is experimental: the app
does not drive it yet — today the latency is set by hand with `driver-probe`.

SyncCast plays what it captures on every speaker after one shared delay: about 0.1 s with only
local speakers, 0.3–2 s with network speakers. Video players don't know about that delay, so the
picture runs ahead of the sound.

macOS already has a fix for this. An output device reports its latency
(`kAudioDevicePropertyLatency`), and players that honour it hold their video back by that much:
AVFoundation-based players such as QuickTime Player and Safari, and mpv-based players.
Chromium-based browsers read it too. This is how video stays in sync with AirPlay speakers.

The **SyncCast** output device uses that mechanism:

- It is a virtual output (stereo, Float32, 44.1 or 48 kHz) that **discards** everything it is
  given. SyncCast keeps capturing the apps' audio with process taps, exactly as before.
- It reports the latency a controller gives it, which is meant to be SyncCast's current delay.
  The value is a lease: when the controller stops renewing it, the latency falls back to 0.
  (Until the app is wired to it, `driver-probe set-latency` is that controller.)

**On its own the device is silent.** If you pick "SyncCast" as your output and SyncCast isn't
running, you'll hear nothing. Pick another output, or start SyncCast.

The driver is a Core Audio HAL plug-in (an `AudioServerPlugIn`) written in C:
`Drivers/VirtualOutput/`. It has no input streams, so it never involves microphone permission.

## Build

```sh
scripts/build-driver.sh            # → build/driver/SyncCast.driver (+ build/driver/driver-harness)
scripts/build-driver.sh --test     # also run the in-process test harness (≈ 30 s)
```

Run it as yourself, never with `sudo`. You only need the Command Line Tools. The script:

- builds an arm64 + x86_64 bundle;
- signs it with the "SyncCast Dev Signing" identity (from `scripts/setup-signing.sh`), or ad hoc
  if that identity isn't available;
- checks the binary:
  - only the factory symbol is exported;
  - only CoreFoundation and libSystem are linked;
  - the real-time IO functions call nothing but `mach_absolute_time()`.

The harness loads the bundle the way Core Audio does and drives it through hostile calls,
configuration changes, simulated hours of clock arithmetic and real-time IO. It reports each
measurement and exits non-zero on any failure. Test runs use a copy outside iCloud-synced
folders: File Provider adds `com.apple.quarantine` to bundles there, and loading a quarantined,
un-notarized bundle makes macOS show a Gatekeeper dialog.

## Install and uninstall

Installing needs your password and briefly interrupts all audio on the Mac. Quit SyncCast and
anything that is playing first.

```sh
scripts/build-driver.sh
sudo scripts/install-driver.sh            # add --dry-run to see what it would do
sudo scripts/uninstall-driver.sh
```

`install-driver.sh` does the following:

1. Copies the bundle to `/Library/Audio/Plug-Ins/HAL/SyncCast.driver`. It makes a fresh copy and
   moves it into place by renaming, never overwriting in place.
2. Makes the copy owned by `root:wheel`, not writable by others.
3. Removes every extended attribute, in particular `com.apple.quarantine`.
4. Verifies the signature.
5. Restarts Core Audio with `killall coreaudiod`; launchd starts it again on demand. (The
   `launchctl kickstart` form is refused while System Integrity Protection is on.)
6. Waits until the device appears.

`uninstall-driver.sh` deletes the bundle and restarts Core Audio the same way. If "SyncCast" was
the selected output, macOS switches to another one by itself. Both scripts are idempotent and
refuse to run without root, except with `--dry-run`.

After installing you'll see:

- a new output named **SyncCast** in System Settings → Sound → Output and in Audio MIDI Setup
  (type "Virtual", manufacturer "SyncCast");
- a process named "Core Audio Driver (SyncCast.driver)" in Activity Monitor.

Its volume slider and the keyboard volume keys work when it is the selected output. The volume
doesn't change anything yet; a later SyncCast version will follow it as its master volume.

### Signing: self-signed or ad hoc, no Developer ID

There is no Apple documentation on what signature the driver host requires. These observations
come from macOS 15:

- Third-party plug-ins run in `Core-Audio-Driver-Service.helper`. That host is entitled with
  `com.apple.security.cs.disable-library-validation` and has no hardened runtime. So library
  validation, the check that would demand an Apple or same-team signature, is off. Any valid
  signature, including ad hoc, satisfies the kernel's code-signing check.
- Gatekeeper is consulted when code is loaded, but it only blocks code that is
  **quarantined** and not notarized. Without quarantine, the same self-signed bundle passes
  a silent first-use scan. A quarantined copy is refused and the user gets a dialog. This is
  why the installer strips the quarantine attribute.
- Projects that are built from source and installed into `/Library/Audio/Plug-Ins/HAL` with a
  local or ad-hoc signature document that this works up to macOS 15.
- Reports about macOS 26 conflict. Some say only Developer-ID-signed audio drivers load there,
  or that the user must approve them. If the device doesn't appear after installing on a newer
  macOS, check System Settings → General → Login Items & Extensions and the log command below,
  then uninstall.

If the device doesn't show up, look in the log for the reason:

```sh
/usr/bin/log show --last 10m --predicate 'process == "coreaudiod" OR process BEGINSWITH "Core Audio Driver" OR process == "syspolicyd"' | grep -i synccast
```

## Verify after installing

```sh
swift build --scratch-path .build-driver --product driver-probe
.build-driver/debug/driver-probe status                     # present? properties as the HAL reports them, default output?
.build-driver/debug/driver-probe set-latency 0.36           # holds (renews) until Ctrl-C, then releases
.build-driver/debug/driver-probe watch                      # latency / volume / mute / rate changes as they happen
.build-driver/debug/driver-probe io-test --seconds 10 --change-latency 0.5   # silent client: timing + what a change does
```

None of these changes the default output or the volume.

`status` exits 0 and says "device not installed" when the driver isn't there, or "device not
loaded" when the bundle is installed but Core Audio hasn't loaded it. `selftest` checks
everything that doesn't need the device, including that the Swift mirror of the interface
matches the C header.

## How SyncCast sets the latency

This is the interface for app integration. The authoritative definitions are in
`Drivers/VirtualOutput/src/SyncCastVirtualOutput.h`.

- **Find the device** with `kAudioHardwarePropertyTranslateUIDToDevice` and UID
  `app.synccast.VirtualOutput.Device`. Don't search by name. Keep this device out of SyncCast's
  speaker list.
- **Set the latency** with custom property `'SCLt'` (`0x53434C74`) on the device: global scope,
  main element.
  - The HAL marshals custom properties only as CFString or CFPropertyList, so the value is a
    `CFPropertyListRef`:
    - a `CFNumber`: latency in **seconds** (Float64), with the default 5 s lease;
    - or a `CFDictionary` `{ "latency": seconds, "lease": seconds }`.
  - Values above 10 s are clamped. 0 clears the latency. Negative, NaN or infinite values are
    rejected.
  - Reading `'SCLt'` returns the latency currently requested under a live lease.
- **Lease.** Re-set the value at least every lease/3 (for example every second with the default
  5 s lease).
  - Re-setting an unchanged value only renews the lease: no reconfiguration, no notification.
  - When the lease runs out, for example because SyncCast crashed or stopped renewing, the
    device falls back to latency 0 by itself.
  - Clear it (set 0) when SyncCast stops using it.
  - The host clock that times the lease stops during sleep, so renew after wake.
- **Status.** `'SCst'` is a read-only `CFDictionary`: version, requested and applied latency,
  lease remaining, last controller pid, IO counters, seconds since non-silent audio, volume and
  mute. A controller can use it to see whether it is the one in control.
- **Frames.** The device reports `round(seconds × sample rate)` frames. Safety offset and stream
  latency stay 0, so the device latency is the whole story. Players also add their own IO
  buffer.

### What happens when the latency changes

Latency is IO state. The device asks the HAL for a configuration change; the HAL stops IO on
the device for **every** client, lets the device apply the change, re-reads it, notifies
listeners of `kAudioDevicePropertyLatency` and restarts IO. The result:

- Every app playing to the device sees a short IO gap. The time line restarts with a new seed.
- SyncCast's taps see a gap of the same length in the captured audio. That can be an audible
  dropout on all speakers.
- Players re-time their video; expect a one-time hiccup.

To limit the damage:

- **Set the latency before playback starts and change it rarely.** For example, change it only
  when the delay moves by more than about 20 ms, never more than once every few seconds. Some
  players read the latency only when they open their output stream (mpv computes it when it
  starts its output; Chromium caches it when it opens its stream — from their sources, not tested
  here). They pick up a change at the next stream open, not during playback.
- The device collapses bursts of changes into one, and spaces applied changes at least 1 s
  apart.
- After installing, `driver-probe io-test --change-latency` measures the real gap.

## Known unknowns

These need the installed device, and the owner's decision to install it:

- whether macOS 15 loads the self-signed bundle in the driver host (expected: yes, see above);
- the real IO gap and client behaviour on a latency change;
- which players re-read the latency mid-playback;
- whether the HAL forwards notifications for custom properties;
- how process-tap timestamps behave while the device is the default output. In particular, its
  latency must not shift capture timestamps. Measure this with `capture-probe` while
  `driver-probe set-latency` toggles the value.
- With the device as the default output, SyncCast's capture should not clock itself from it.
  Its clock is the host clock anyway, and every latency change would also restart the capture
  aggregate. Use the tap-only clock mode or a real device as the capture clock instead.
