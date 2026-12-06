import Foundation
import SyncCastCore

/// Delivery handler target for probes: keeps the delivered audio, a per-call log (host time,
/// frame count, call time) and feeds a real `AudioTimeline` to observe the mapping.
/// Everything is preallocated; `handle` is RT-safe. Read results only after the source stopped.
final class Recorder: @unchecked Sendable {
    let audioCapacity: Int
    let audio: UnsafeMutablePointer<Float>
    private(set) var audioFrames = 0

    let maxCalls: Int
    let callHost: UnsafeMutablePointer<Double>
    let callNow: UnsafeMutablePointer<Double>
    let callFrames: UnsafeMutablePointer<Int32>
    let callStart: UnsafeMutablePointer<Int64>          // cumulative frame index of first frame
    let callMapResidual: UnsafeMutablePointer<Double>   // timeline mapping(frame) − hostTime
    let callMapRate: UnsafeMutablePointer<Double>
    let callEpoch: UnsafeMutablePointer<UInt64>
    private(set) var calls = 0
    private(set) var totalFrames: Int64 = 0

    let timeline = AudioTimeline(sampleRate: MasterFormat.sampleRate)

    init(seconds: Double, maxCalls: Int = 400_000) {
        audioCapacity = Int(seconds * MasterFormat.sampleRate)
        audio = .allocate(capacity: audioCapacity * 2)
        audio.initialize(repeating: 0, count: audioCapacity * 2)
        self.maxCalls = maxCalls
        callHost = .allocate(capacity: maxCalls)
        callNow = .allocate(capacity: maxCalls)
        callFrames = .allocate(capacity: maxCalls)
        callStart = .allocate(capacity: maxCalls)
        callMapResidual = .allocate(capacity: maxCalls)
        callMapRate = .allocate(capacity: maxCalls)
        callEpoch = .allocate(capacity: maxCalls)
    }

    var handler: AudioDeliveryHandler {
        { [unowned self] buffer, frames, hostTime in self.handle(buffer, frames, hostTime) }
    }

    func handle(_ buffer: UnsafeMutablePointer<Float>, _ frames: Int, _ hostTime: Double) {
        let now = HostClock.now()
        let start = timeline.append(buffer, frameCount: frames, hostTime: hostTime)
        if calls < maxCalls {
            let m = timeline.mapping
            callHost[calls] = hostTime
            callNow[calls] = now
            callFrames[calls] = Int32(frames)
            callStart[calls] = totalFrames
            callMapResidual[calls] = m.hostTime(atFrame: Double(start)) - hostTime
            callMapRate[calls] = m.framesPerSecond
            callEpoch[calls] = m.epoch
            calls += 1
        }
        let room = min(frames, audioCapacity - audioFrames)
        if room > 0 {
            (audio + audioFrames * 2).update(from: buffer, count: room * 2)
            audioFrames += room
        }
        totalFrames += Int64(frames)
    }

    /// Host time of recorded frame `f` (interpolated from the per-call log).
    func hostTime(ofFrame f: Double) -> Double? {
        guard calls > 0 else { return nil }
        // Binary search the call containing f.
        var lo = 0, hi = calls - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if Double(callStart[mid]) <= f { lo = mid } else { hi = mid - 1 }
        }
        return callHost[lo] + (f - Double(callStart[lo])) / MasterFormat.sampleRate
    }

    /// Recorded frame at host time `t` (inverse of `hostTime(ofFrame:)`).
    func frame(atHostTime t: Double) -> Double? {
        guard calls > 0 else { return nil }
        var lo = 0, hi = calls - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if callHost[mid] <= t { lo = mid } else { hi = mid - 1 }
        }
        return Double(callStart[lo]) + (t - callHost[lo]) * MasterFormat.sampleRate
    }

    func writeWAV(to path: String) throws {
        var data = Data()
        let bytes = audioFrames * 2 * 4
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + bytes))
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); u32(16)
        u16(3); u16(2); u32(44_100); u32(44_100 * 8); u16(8); u16(32)       // IEEE float stereo
        data.append(contentsOf: Array("data".utf8)); u32(UInt32(bytes))
        data.append(UnsafeBufferPointer(start: audio, count: audioFrames * 2))
        try data.write(to: URL(fileURLWithPath: path))
    }
}
