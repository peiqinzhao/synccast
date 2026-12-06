import CoreAudio
import Darwin
import Foundation
import SyncCastCore

/// One IOProc callback, recorded on the real-time thread.
struct IORecord {
    var entry: UInt64        // mach_absolute_time at callback entry
    var nowSample: Double    // inNow
    var nowHost: UInt64
    var outSample: Double    // inOutputTime
    var outHost: UInt64
    var frames: UInt32
}

/// Preallocated storage the IOProc writes into (no allocation, no locks on the IO thread).
struct IORecorder {
    var records: UnsafeMutablePointer<IORecord>
    var capacity: Int
    var count: Int
    var overflow: Int
}

/// Writes silence and records timing. Real-time thread: pointer arithmetic only.
private let ioProc: AudioDeviceIOProc = { _, inNow, _, _, outOutputData, inOutputTime, clientData in
    let entry = mach_absolute_time()
    guard let clientData else { return noErr }
    let rec = clientData.assumingMemoryBound(to: IORecorder.self)
    let buffers = UnsafeMutableAudioBufferListPointer(outOutputData)
    var frames: UInt32 = 0
    var i = 0
    while i < buffers.count {
        let b = buffers[i]
        if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) }
        if i == 0, b.mNumberChannels > 0 { frames = b.mDataByteSize / (b.mNumberChannels * 4) }
        i += 1
    }
    let n = rec.pointee.count
    if n < rec.pointee.capacity {
        rec.pointee.records[n] = IORecord(entry: entry, nowSample: inNow.pointee.mSampleTime, nowHost: inNow.pointee.mHostTime,
                                          outSample: inOutputTime.pointee.mSampleTime, outHost: inOutputTime.pointee.mHostTime, frames: frames)
        rec.pointee.count = n + 1
    } else {
        rec.pointee.overflow += 1
    }
    return noErr
}

struct IOReport {
    var callbacks = 0
    var framesPerBuffer: UInt32 = 0
    var meanIntervalMs = 0.0, stdevIntervalMs = 0.0, maxIntervalMs = 0.0, maxIntervalAt = 0.0
    var rateHz = 0.0, ppm = 0.0, rateSpan = 0.0
    var discontinuities: [(at: Double, jump: Double)] = []
    var meanLatenessMs = 0.0, maxLatenessMs = 0.0
    var meanLeadMs = 0.0

    /// Timing of the callbacks: intervals, the sample-time rate against the host clock (over the
    /// longest stretch without a sample-time discontinuity), discontinuities in the output time line.
    static func analyze(_ r: [IORecord], nominalRate: Double) -> IOReport? {
        guard r.count >= 3 else { return nil }
        var rep = IOReport()
        rep.callbacks = r.count
        let sizes = Dictionary(grouping: r.map(\.frames), by: { $0 }).max { $0.value.count < $1.value.count }
        rep.framesPerBuffer = sizes?.key ?? 0
        let t0 = HostClock.seconds(r[0].entry)
        var intervals: [Double] = []
        var segStart = 0, bestStart = 0, bestEnd = 0
        for i in 1..<r.count {
            let dt = (HostClock.seconds(r[i].entry) - HostClock.seconds(r[i - 1].entry)) * 1000
            intervals.append(dt)
            if dt > rep.maxIntervalMs { rep.maxIntervalMs = dt; rep.maxIntervalAt = HostClock.seconds(r[i].entry) - t0 }
            let jump = r[i].outSample - r[i - 1].outSample - Double(r[i - 1].frames)
            if abs(jump) > 0.5 {
                rep.discontinuities.append((HostClock.seconds(r[i].entry) - t0, jump))
                if i - 1 - segStart > bestEnd - bestStart { bestStart = segStart; bestEnd = i - 1 }
                segStart = i
            }
        }
        if r.count - 1 - segStart > bestEnd - bestStart { bestStart = segStart; bestEnd = r.count - 1 }
        rep.meanIntervalMs = intervals.reduce(0, +) / Double(intervals.count)
        rep.stdevIntervalMs = sqrt(intervals.map { ($0 - rep.meanIntervalMs) * ($0 - rep.meanIntervalMs) }.reduce(0, +) / Double(intervals.count))
        let a = r[bestStart], b = r[bestEnd]
        let span = HostClock.seconds(b.nowHost) - HostClock.seconds(a.nowHost)
        if span > 0 {
            rep.rateHz = (b.nowSample - a.nowSample) / span
            rep.ppm = (rep.rateHz / nominalRate - 1) * 1e6
            rep.rateSpan = span
        }
        let lateness = r.map { (HostClock.seconds($0.entry) - HostClock.seconds($0.nowHost)) * 1000 }
        rep.meanLatenessMs = lateness.reduce(0, +) / Double(r.count)
        rep.maxLatenessMs = lateness.max() ?? 0
        rep.meanLeadMs = r.map { (HostClock.seconds($0.outHost) - HostClock.seconds($0.nowHost)) * 1000 }.reduce(0, +) / Double(r.count)
        return rep
    }
}

private var ioEvents: [(Double, String)] = []
private let ioEventsLock = NSLock()
private let ioListener: AudioObjectPropertyListenerProc = { _, count, addresses, _ in
    let now = HostClock.now()
    for i in 0..<Int(count) {
        let name = addresses[i].mSelector == kAudioDevicePropertyLatency ? "latency notification"
            : addresses[i].mSelector == kAudioDevicePropertyDeviceIsRunning ? "device-is-running notification" : "notification"
        ioEventsLock.lock(); ioEvents.append((now, name)); ioEventsLock.unlock()
    }
    return noErr
}

enum IOTest {
    static func run(_ args: [String]) -> Int32 {
        let seconds = max(2, Args.double("--seconds", in: args) ?? 10)
        let change = Args.double("--change-latency", in: args)
        // --device <name>: run against another output device (checks the probe itself; plays digital silence).
        let other = Args.value("--device", in: args)
        let found: AudioObjectID?
        if let other {
            found = HAL.devices.first { HAL.string($0, kAudioObjectPropertyName) == other && StatusCommand.channelCount($0, kAudioObjectPropertyScopeOutput) > 0 }
            if found == nil { print("no output device named \"\(other)\""); return 3 }
            if StatusCommand.channelCount(found!, kAudioObjectPropertyScopeInput) > 0 {
                print("refusing: \"\(other)\" also has inputs (starting IO on it may involve microphone permission)"); return 3
            }
            if change != nil { print("--change-latency applies to the SyncCast device only"); return 2 }
        } else {
            found = requireDevice()
        }
        guard let dev = found else { return 3 }
        let name = HAL.string(dev, kAudioObjectPropertyName) ?? "?"
        let rate = HAL.f64(dev, kAudioDevicePropertyNominalSampleRate) ?? 48000
        print(String(format: "io-test: silent IOProc on \"%@\" for %.0f s at %.0f Hz (the default output is not changed%@)",
                     name, seconds, rate, HAL.defaultOutput == dev ? "; it already is the default output" : ""))

        let capacity = Int(seconds + 5) * 4000
        let records = UnsafeMutablePointer<IORecord>.allocate(capacity: capacity)
        let recorder = UnsafeMutablePointer<IORecorder>.allocate(capacity: 1)
        recorder.initialize(to: IORecorder(records: records, capacity: capacity, count: 0, overflow: 0))
        defer { records.deallocate(); recorder.deallocate() }

        var watched = [HAL.address(kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput), HAL.address(kAudioDevicePropertyDeviceIsRunning)]
        for i in watched.indices { AudioObjectAddPropertyListener(dev, &watched[i], ioListener, nil) }
        defer { for i in watched.indices { AudioObjectRemovePropertyListener(dev, &watched[i], ioListener, nil) } }

        var procID: AudioDeviceIOProcID?
        var err = AudioDeviceCreateIOProcID(dev, ioProc, recorder, &procID)
        guard err == noErr, let procID else { print("AudioDeviceCreateIOProcID failed: \(fourCC(err))"); return 1 }
        err = AudioDeviceStart(dev, procID)
        guard err == noErr else {
            AudioDeviceDestroyIOProcID(dev, procID)
            print("AudioDeviceStart failed: \(fourCC(err))"); return 1
        }
        let t0 = HostClock.now()
        var changeAt: Double?
        if let change {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds / 2))
            changeAt = HostClock.now()
            do {
                try HAL.setPropertyList(dev, VirtualOutput.propertyLatency, VirtualOutput.latencyValue(seconds: change, lease: seconds + 5))
                print(String(format: "%.3f s: set latency %.3f s", changeAt! - t0, change))
            } catch { print("could not set the latency: \(error)") }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds / 2))
        } else {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
        }
        AudioDeviceStop(dev, procID)
        AudioDeviceDestroyIOProcID(dev, procID)
        if change != nil { try? HAL.setPropertyList(dev, VirtualOutput.propertyLatency, VirtualOutput.latencyValue(seconds: 0)) }

        let r = Array(UnsafeBufferPointer(start: records, count: recorder.pointee.count))
        guard let rep = IOReport.analyze(r, nominalRate: rate) else { print("too few callbacks (\(r.count))"); return 1 }
        print("callbacks             \(rep.callbacks) (\(rep.framesPerBuffer) frames each)\(recorder.pointee.overflow > 0 ? ", \(recorder.pointee.overflow) not recorded" : "")")
        print(String(format: "interval              mean %.3f ms, stdev %.3f ms, max %.3f ms (at %.2f s)", rep.meanIntervalMs, rep.stdevIntervalMs, rep.maxIntervalMs, rep.maxIntervalAt))
        print(String(format: "sample-time rate      %.4f Hz (%+.2f ppm vs %.0f Hz) over %.1f s of host time", rep.rateHz, rep.ppm, rate, rep.rateSpan))
        print(String(format: "callback lateness     mean %.3f ms, max %.3f ms after inNow", rep.meanLatenessMs, rep.maxLatenessMs))
        print(String(format: "output lead           %.3f ms (inOutputTime − inNow)", rep.meanLeadMs))
        // The HAL commonly re-aligns once right after IO starts; count those separately.
        let startup = rep.discontinuities.filter { $0.at < 0.1 }.count
        print("discontinuities       \(rep.discontinuities.count - startup) after start-up, \(startup) during start-up"
              + rep.discontinuities.prefix(5).map { String(format: " [%.3f s: %+.0f frames]", $0.at, $0.jump) }.joined())
        ioEventsLock.lock(); let events = ioEvents; ioEventsLock.unlock()
        for (t, name) in events { print(String(format: "%.3f s: %@", t - t0, name)) }
        if let changeAt {
            let around = r.filter { abs(HostClock.seconds($0.entry) - changeAt) < 3 }
            var gap = 0.0
            for i in 1..<max(1, around.count) { gap = max(gap, (HostClock.seconds(around[i].entry) - HostClock.seconds(around[i - 1].entry)) * 1000) }
            let note = events.first { $0.1 == "latency notification" && $0.0 >= changeAt }
            print(String(format: "latency change        largest callback gap within ±3 s: %.3f ms; notification %@", gap,
                         note.map { String(format: "%.0f ms after the set", ($0.0 - changeAt) * 1000) } ?? "not received"))
        }
        return 0
    }
}
