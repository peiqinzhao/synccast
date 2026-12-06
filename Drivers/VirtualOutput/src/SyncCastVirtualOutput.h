// SPDX-License-Identifier: Apache-2.0
//
// SyncCast virtual output device: the interface other processes rely on.
//
// The device is an output-only, stereo Float32 null sink (44.1 / 48 kHz). It discards what it is
// given and reports, as kAudioDevicePropertyLatency (output scope), a latency that a controller
// (SyncCast) sets at run time. Players that honour the output latency (AVFoundation, browsers,
// mpv-based players) then delay their video by that much.
//
// Everything below is also mirrored in Sources/driver-probe (Swift cannot include this header);
// driver-probe's selftest checks that the two agree.

#ifndef SYNCCAST_VIRTUAL_OUTPUT_H
#define SYNCCAST_VIRTUAL_OUTPUT_H

// ---- Identity ------------------------------------------------------------------------------------

#define kSCV_BundleID           "app.synccast.VirtualOutput"
#define kSCV_DeviceUID          "app.synccast.VirtualOutput.Device"
#define kSCV_ModelUID           "app.synccast.VirtualOutput.Model"
#define kSCV_DeviceName         "SyncCast"
#define kSCV_Manufacturer       "SyncCast"
#define kSCV_ModelName          "SyncCast Virtual Output"
#define kSCV_Version            "1.0.0"

// ---- Custom properties (device object, global scope, main element) -----------------------------
//
// The HAL can only marshal custom properties whose data is a CFString or a CFPropertyList, so both
// are CFPropertyList-typed: pass/receive a CFPropertyListRef, size sizeof(CFPropertyListRef).
// Values returned by GetPropertyData are +1 (the caller releases them).

// 'SCLt' — the controller's latency.
//   Set: a CFNumber   = latency in seconds (lease = kSCV_DefaultLeaseSeconds), or
//        a CFDictionary { kSCV_KeyLatency: CFNumber seconds, kSCV_KeyLease: CFNumber seconds }.
//        0 clears the value and releases the lease. Negative, NaN or infinite values are rejected
//        (kAudioHardwareIllegalOperationError); values above kSCV_MaxLatencySeconds are clamped.
//        The value holds for `lease` seconds; setting it again (same or new value) renews the
//        lease. When a lease runs out the device falls back to latency 0, so a controller that
//        crashed cannot leave a stale delay behind. Re-setting an unchanged value only renews the
//        lease (no configuration change, no notification).
//   Get: a CFNumber   = the latency in seconds currently requested by a live lease (0 when none).
//   Applied through the HAL's configuration-change protocol (request → perform); a change of the
//   applied latency (in frames) restarts IO on the device for every client, so controllers should
//   change it rarely. Applied changes are rate-limited to one per kSCV_MinChangeInterval seconds.
#define kSCV_PropertyLatency    0x53434C74u   /* 'SCLt' */

// 'SCst' — read-only status dictionary (CFDictionary), keys below.
#define kSCV_PropertyStatus     0x53437374u   /* 'SCst' */

#define kSCV_KeyLatency         "latency"     /* set: seconds */
#define kSCV_KeyLease           "lease"       /* set: seconds */

#define kSCV_StatusVersion          "version"            /* CFString */
#define kSCV_StatusLatencySeconds   "latencySeconds"     /* requested by the live lease, 0 = none */
#define kSCV_StatusLatencyFrames    "latencyFrames"      /* what kAudioDevicePropertyLatency reports */
#define kSCV_StatusChangePending    "changePending"      /* CFBoolean: a config change is on its way */
#define kSCV_StatusLeaseRemaining   "leaseRemaining"     /* seconds, 0 = no lease */
#define kSCV_StatusControllerPID    "controllerPID"      /* pid that last set the latency (best effort), 0 = none */
#define kSCV_StatusSampleRate       "sampleRate"
#define kSCV_StatusIORunning        "ioRunning"          /* number of clients with IO started */
#define kSCV_StatusClients          "clients"            /* number of HAL clients of the device */
#define kSCV_StatusIOCycles         "ioCycles"           /* WriteMix calls since load */
#define kSCV_StatusIOFrames         "ioFrames"           /* frames discarded since load */
#define kSCV_StatusSinceAudio       "secondsSinceAudio"  /* since the last non-silent buffer, -1 = never */
#define kSCV_StatusLatencyChanges   "latencyChanges"     /* applied latency changes since load */
#define kSCV_StatusLeaseExpiries    "leaseExpiries"      /* leases that ran out since load */
#define kSCV_StatusVolume           "volume"             /* scalar 0…1 */
#define kSCV_StatusMute             "mute"               /* CFBoolean */

// ---- Limits --------------------------------------------------------------------------------------

#define kSCV_MaxLatencySeconds      10.0
#define kSCV_DefaultLeaseSeconds    5.0
#define kSCV_MinLeaseSeconds        0.1
#define kSCV_MaxLeaseSeconds        60.0
#define kSCV_MinChangeInterval      1.0      /* seconds between applied latency-only changes */

// ---- Volume control ------------------------------------------------------------------------------
// One volume (output scope, main element) and one mute control. Volume taper: gain = scalar²,
// i.e. dB = 40·log10(scalar), floored at kSCV_VolumeMinDB (scalar 0 ⇔ min dB). The volume does not
// change the (discarded) audio; it exists so the volume keys work and a controller can follow it.
#define kSCV_VolumeMinDB            (-96.0f)
#define kSCV_VolumeMaxDB            (0.0f)

// ---- Clock ---------------------------------------------------------------------------------------
#define kSCV_ZeroTimeStampPeriod    16384u   /* frames between zero time stamps (HAL minimum 10923) */

#endif
