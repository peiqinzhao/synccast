import CoreAudio
import Darwin
import Foundation
import SyncCastCore

// MARK: - Shared

enum Args {
    static func value(_ name: String, in args: [String]) -> String? {
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }
    static func double(_ name: String, in args: [String]) -> Double? { value(name, in: args).flatMap(Double.init) }
    static func flag(_ name: String, in args: [String]) -> Bool { args.contains(name) }
}

struct InstalledBundle {
    var present = false
    var version: String?
    var quarantined = false

    static func inspect(_ path: String = VirtualOutput.installedPath) -> InstalledBundle {
        var b = InstalledBundle()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { return b }
        b.present = true
        if let info = NSDictionary(contentsOfFile: path + "/Contents/Info.plist") {
            b.version = info["CFBundleShortVersionString"] as? String
        }
        b.quarantined = getxattr(path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) >= 0
            || getxattr(path + "/Contents/MacOS/SyncCast", "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) >= 0
        return b
    }
}

/// The device, or nil after printing why it is not there.
func requireDevice() -> AudioObjectID? {
    if let d = HAL.device(uid: VirtualOutput.deviceUID) { return d }
    let b = InstalledBundle.inspect()
    print(b.present ? "device not loaded: \(VirtualOutput.installedPath) exists, but Core Audio has not loaded it (run `driver-probe status`)."
                    : "device not installed (no \(VirtualOutput.installedPath)); see docs/virtual-output.md")
    return nil
}

func expectedFrames(seconds: Double, rate: Double) -> UInt32 {
    UInt32((min(max(seconds, 0), VirtualOutput.maxLatencySeconds) * rate).rounded())
}

/// Polls the reported output latency until it equals `frames`; returns seconds waited or nil.
func waitForLatency(_ dev: AudioObjectID, frames: UInt32, timeout: Double) -> Double? {
    let t0 = HostClock.now()
    while HostClock.now() - t0 < timeout {
        if HAL.u32(dev, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput) == frames { return HostClock.now() - t0 }
        usleep(5_000)
    }
    return nil
}

func status(of dev: AudioObjectID) -> DriverStatus? {
    DriverStatus(try? HAL.propertyList(dev, VirtualOutput.propertyStatus))
}

func onSignals(_ handler: @escaping () -> Void) {
    for sig in [SIGINT, SIGTERM] {
        signal(sig, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        src.setEventHandler(handler: handler)
        src.resume()
        signalSources.append(src)
    }
}
private var signalSources: [DispatchSourceSignal] = []

func timestamp(since t0: Double) -> String { String(format: "%8.3f", HostClock.now() - t0) }

// MARK: - status

enum StatusCommand {
    static func run() -> Int32 {
        print("SyncCast virtual output — status")
        let bundle = InstalledBundle.inspect()
        if bundle.present {
            print("installed bundle      \(VirtualOutput.installedPath) (version \(bundle.version ?? "?"))"
                  + (bundle.quarantined ? " — QUARANTINED: macOS will refuse to load it; reinstall with scripts/install-driver.sh" : ""))
        } else {
            print("installed bundle      none (\(VirtualOutput.installedPath) does not exist)")
        }
        guard let dev = HAL.device(uid: VirtualOutput.deviceUID) else {
            if bundle.present {
                print("device not loaded: the driver is installed but Core Audio has not loaded it.")
                print("  Either Core Audio was not restarted since installing (reboot, or `sudo scripts/install-driver.sh` again),")
                print("  or macOS refused to load it. Look for the reason with:")
                print("  /usr/bin/log show --last 10m --predicate 'process == \"coreaudiod\" OR process BEGINSWITH \"Core Audio Driver\" OR process == \"syspolicyd\"' | grep -i synccast")
            } else {
                print("device not installed")
            }
            return 0
        }
        let out = kAudioObjectPropertyScopeOutput
        let rate = HAL.f64(dev, kAudioDevicePropertyNominalSampleRate) ?? 0
        let rates = HAL.array(dev, kAudioDevicePropertyAvailableNominalSampleRates, of: AudioValueRange.self,
                              zero: AudioValueRange(mMinimum: 0, mMaximum: 0)).map { String(format: "%.0f", $0.mMinimum) }
        let latency = HAL.u32(dev, kAudioDevicePropertyLatency, out) ?? 0
        let safety = HAL.u32(dev, kAudioDevicePropertySafetyOffset, out) ?? 0
        let streams = HAL.array(dev, kAudioDevicePropertyStreams, out, of: AudioObjectID.self, zero: 0)
        let streamLatency = streams.first.flatMap { HAL.u32($0, kAudioStreamPropertyLatency) } ?? 0
        let buffer = HAL.u32(dev, kAudioDevicePropertyBufferFrameSize, out) ?? 0
        let range = (try? HAL.get(dev, kAudioDevicePropertyBufferFrameSizeRange, out, as: AudioValueRange(mMinimum: 0, mMaximum: 0)))
        let transport = HAL.u32(dev, kAudioDevicePropertyTransportType) ?? 0
        func ms(_ frames: UInt32) -> String { rate > 0 ? String(format: "%.1f ms", Double(frames) / rate * 1000) : "?" }
        func yes(_ v: UInt32?) -> String { v.map { $0 != 0 ? "yes" : "no" } ?? "?" }

        print("device                \(HAL.string(dev, kAudioObjectPropertyName) ?? "?") (object \(dev))")
        print("manufacturer, model   \(HAL.string(dev, kAudioObjectPropertyManufacturer) ?? "?"), \(HAL.string(dev, kAudioObjectPropertyModelName) ?? "?")")
        print("UID, model UID        \(HAL.string(dev, kAudioDevicePropertyDeviceUID) ?? "?"), \(HAL.string(dev, kAudioDevicePropertyModelUID) ?? "?")")
        print("transport             \(fourCC(OSStatus(bitPattern: transport)))")
        print("alive / running       alive \(yes(HAL.u32(dev, kAudioDevicePropertyDeviceIsAlive))), running somewhere \(yes(HAL.u32(dev, kAudioDevicePropertyDeviceIsRunningSomewhere)))")
        print("channels              output \(channelCount(dev, out)), input \(channelCount(dev, kAudioObjectPropertyScopeInput))")
        print(String(format: "sample rate           %.0f Hz (available: %@)", rate, rates.joined(separator: ", ")))
        print("latency (output)      \(latency) frames = \(ms(latency))   ← kAudioDevicePropertyLatency")
        print("safety offset         \(safety) frames; stream latency \(streamLatency) frames")
        print("IO buffer             \(buffer) frames" + (range.map { String(format: " (range %.0f–%.0f)", $0.mMinimum, $0.mMaximum) } ?? ""))
        print("players add           ≈ \(ms(latency + safety + streamLatency + buffer)) (device + stream latency + safety offset + one IO buffer)")
        let vol = HAL.f32(dev, kAudioDevicePropertyVolumeScalar, out, kAudioObjectPropertyElementMain)
        let db = HAL.f32(dev, kAudioDevicePropertyVolumeDecibels, out, kAudioObjectPropertyElementMain)
        let mute = HAL.u32(dev, kAudioDevicePropertyMute, out, kAudioObjectPropertyElementMain)
        print("volume (via the HAL)  " + (vol.map { String(format: "%.3f", $0) } ?? "?") + (db.map { String(format: " (%.1f dB)", $0) } ?? "")
              + ", mute " + (mute.map { $0 != 0 ? "on" : "off" } ?? "?"))
        print("default output        \(HAL.defaultOutput == dev ? "YES — apps play to it (silent unless SyncCast captures and plays it)" : "no")")
        print("alert/system output   \(HAL.defaultSystemOutput == dev ? "yes" : "no")")
        if let lat = try? HAL.propertyList(dev, VirtualOutput.propertyLatency) as? NSNumber {
            print(String(format: "controller latency    %.3f s (custom property 'SCLt')", lat.doubleValue))
        } else {
            print("controller latency    unreadable (custom property 'SCLt' not marshalled?)")
        }
        if let st = status(of: dev) {
            print("driver status ('SCst'):")
            st.lines.forEach { print("  " + $0) }
        } else {
            print("driver status         unreadable")
        }
        return 0
    }

    static func channelCount(_ dev: AudioObjectID, _ scope: AudioObjectPropertyScope) -> Int {
        var a = HAL.address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(dev, &a, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(dev, &a, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}

// MARK: - set-latency / clear-latency

enum LatencyCommand {
    static func set(_ args: [String]) -> Int32 {
        guard let first = args.first, let seconds = Double(first), seconds.isFinite, seconds >= 0 else {
            print("usage: driver-probe set-latency <seconds> [--lease S] [--once] [--seconds N]"); return 2
        }
        let lease = Args.double("--lease", in: args)
        let once = Args.flag("--once", in: args)
        let holdFor = Args.double("--seconds", in: args)
        guard let dev = requireDevice() else { return 3 }
        let value = VirtualOutput.latencyValue(seconds: seconds, lease: lease)
        do { try HAL.setPropertyList(dev, VirtualOutput.propertyLatency, value) } catch {
            print("could not set the latency: \(error)"); return 1
        }
        let rate = HAL.f64(dev, kAudioDevicePropertyNominalSampleRate) ?? 48000
        let frames = expectedFrames(seconds: seconds, rate: rate)
        if let w = waitForLatency(dev, frames: frames, timeout: 3 + VirtualOutput.minChangeInterval) {
            print(String(format: "latency %.3f s → %u frames at %.0f Hz, reported by the HAL %.0f ms after the set", seconds, frames, rate, w * 1000))
        } else {
            print("set, but the HAL still reports \(HAL.u32(dev, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput) ?? 0) frames (expected \(frames))")
        }
        let effectiveLease = min(max(lease ?? VirtualOutput.defaultLeaseSeconds, VirtualOutput.minLeaseSeconds), VirtualOutput.maxLeaseSeconds)
        if once || seconds == 0 {
            if seconds > 0 { print(String(format: "not renewing: the device falls back to latency 0 in about %.1f s", effectiveLease)) }
            return 0
        }
        // Hold: renew the lease (as SyncCast will) until interrupted, then release.
        let period = min(1.0, effectiveLease / 3)
        print(String(format: "holding (renewing every %.2f s, lease %.1f s); Ctrl-C releases it", period, effectiveLease))
        let renew = DispatchSource.makeTimerSource(queue: .main)
        renew.schedule(deadline: .now() + period, repeating: period)
        renew.setEventHandler { try? HAL.setPropertyList(dev, VirtualOutput.propertyLatency, value) }
        renew.resume()
        let release = {
            renew.cancel()
            try? HAL.setPropertyList(dev, VirtualOutput.propertyLatency, VirtualOutput.latencyValue(seconds: 0))
            let w = waitForLatency(dev, frames: 0, timeout: 3)
            print(w != nil ? "released: latency back to 0" : "released (the HAL still reports a latency; it clears within the minimum change interval)")
            exit(0)
        }
        onSignals(release)
        if let holdFor { DispatchQueue.main.asyncAfter(deadline: .now() + holdFor, execute: release) }
        dispatchMain()
    }

    static func clear() -> Int32 {
        guard let dev = requireDevice() else { return 3 }
        do { try HAL.setPropertyList(dev, VirtualOutput.propertyLatency, VirtualOutput.latencyValue(seconds: 0)) } catch {
            print("could not clear the latency: \(error)"); return 1
        }
        if let w = waitForLatency(dev, frames: 0, timeout: 3) {
            print(String(format: "latency 0 (reported %.0f ms after the request)", w * 1000))
            return 0
        }
        print("requested; the HAL still reports \(HAL.u32(dev, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput) ?? 0) frames")
        return 1
    }
}

// MARK: - watch

private let watchQueue = DispatchQueue(label: "driver-probe.watch")
private var watchStart = 0.0
private var watchDevice = AudioObjectID(kAudioObjectUnknown)
private var watchLast: [String: String] = [:]

private let watchListener: AudioObjectPropertyListenerProc = { obj, count, addresses, _ in
    for i in 0..<Int(count) {
        let a = addresses[i]
        watchQueue.async { Watch.notified(obj, a) }
    }
    return noErr
}

enum Watch {
    static let deviceAddresses: [AudioObjectPropertyAddress] = [
        HAL.address(kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput),
        HAL.address(kAudioDevicePropertyNominalSampleRate),
        HAL.address(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput),
        HAL.address(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput),
        HAL.address(kAudioDevicePropertyDeviceIsRunningSomewhere),
        HAL.address(kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeOutput),
        HAL.address(VirtualOutput.propertyLatency),
        HAL.address(VirtualOutput.propertyStatus),
    ]
    static let systemAddresses: [AudioObjectPropertyAddress] = [
        HAL.address(kAudioHardwarePropertyDevices),
        HAL.address(kAudioHardwarePropertyDefaultOutputDevice),
    ]

    static func run(_ args: [String]) -> Int32 {
        watchStart = HostClock.now()
        for var a in systemAddresses { AudioObjectAddPropertyListener(HAL.system, &a, watchListener, nil) }
        watchQueue.sync { attach() }
        if watchDevice == kAudioObjectUnknown {
            watchQueue.sync { watchLast = snapshot() }
            print("device not installed — waiting for it to appear (Ctrl-C to stop)")
        }
        else { print("watching \"SyncCast\" (object \(watchDevice)); 'notify' = HAL notification, 'poll' = change seen by the 1 s poll") }
        let poll = DispatchSource.makeTimerSource(queue: watchQueue)
        poll.schedule(deadline: .now() + 1, repeating: 1)
        poll.setEventHandler { report(snapshot(), via: "poll  ") }
        poll.resume()
        onSignals { exit(0) }
        if let s = Args.double("--seconds", in: args) { DispatchQueue.main.asyncAfter(deadline: .now() + s) { exit(0) } }
        dispatchMain()
    }

    /// watchQueue.
    static func attach() {
        let dev = HAL.device(uid: VirtualOutput.deviceUID) ?? AudioObjectID(kAudioObjectUnknown)
        guard dev != watchDevice else { return }
        if watchDevice != kAudioObjectUnknown {
            for var a in deviceAddresses { AudioObjectRemovePropertyListener(watchDevice, &a, watchListener, nil) }
        }
        watchDevice = dev
        if dev != kAudioObjectUnknown {
            for var a in deviceAddresses { AudioObjectAddPropertyListener(dev, &a, watchListener, nil) }
            print("\(timestamp(since: watchStart)) device present (object \(dev))")
        } else if !watchLast.isEmpty {
            print("\(timestamp(since: watchStart)) device gone")
        }
        watchLast = snapshot()
        for (k, v) in watchLast.sorted(by: { $0.key < $1.key }) { print("\(timestamp(since: watchStart)) now    \(k) = \(v)") }
    }

    /// watchQueue.
    static func notified(_ obj: AudioObjectID, _ a: AudioObjectPropertyAddress) {
        if obj == HAL.system && a.mSelector == kAudioHardwarePropertyDevices { attach(); return }
        print("\(timestamp(since: watchStart)) notify \(fourCC(OSStatus(bitPattern: a.mSelector))) on \(obj == HAL.system ? "system" : "device")")
        report(snapshot(), via: "notify")
    }

    static func report(_ now: [String: String], via: String) {
        for (k, v) in now.sorted(by: { $0.key < $1.key }) where watchLast[k] != v {
            print("\(timestamp(since: watchStart)) \(via) \(k) = \(v)")
        }
        watchLast = now
    }

    static func snapshot() -> [String: String] {
        let dev = watchDevice
        var s: [String: String] = ["default output": HAL.defaultOutput == dev && dev != 0 ? "SyncCast" : "other"]
        guard dev != kAudioObjectUnknown else { return s }
        let out = kAudioObjectPropertyScopeOutput
        let rate = HAL.f64(dev, kAudioDevicePropertyNominalSampleRate) ?? 0
        let lat = HAL.u32(dev, kAudioDevicePropertyLatency, out) ?? 0
        s["latency"] = rate > 0 ? String(format: "%u frames (%.1f ms)", lat, Double(lat) / rate * 1000) : "\(lat) frames"
        s["sample rate"] = String(format: "%.0f Hz", rate)
        s["volume"] = HAL.f32(dev, kAudioDevicePropertyVolumeScalar, out, kAudioObjectPropertyElementMain).map { String(format: "%.3f", $0) } ?? "?"
        s["mute"] = HAL.u32(dev, kAudioDevicePropertyMute, out, kAudioObjectPropertyElementMain).map { $0 != 0 ? "on" : "off" } ?? "?"
        s["running somewhere"] = HAL.u32(dev, kAudioDevicePropertyDeviceIsRunningSomewhere).map { $0 != 0 ? "yes" : "no" } ?? "?"
        if let st = status(of: dev) {
            s["controller"] = st.leaseRemaining > 0 ? String(format: "pid %d, %.3f s requested", st.controllerPID, st.latencySeconds) : "none"
            s["latency changes / expiries"] = "\(st.latencyChanges) / \(st.leaseExpiries)"
        }
        return s
    }
}
