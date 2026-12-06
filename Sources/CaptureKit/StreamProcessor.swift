import Accelerate
import CoreAudio
import Foundation
import SyncCastCore

/// Per-session real-time stage: picks two channels out of the IOProc's input buffer list,
/// converts the native rate to 44.1 kHz with an exact fixed ratio, time-stamps the output and
/// hands it to the `DeliveryGate`. Owned by one IOProc; all buffers are preallocated.
///
/// Timestamp derivation: the IOProc's `inInputTime` gives (sampleTime S, hostTime H, rateScalar)
/// for the first input frame of the cycle. Input frames are counted contiguously (`inputIndex`);
/// output frame k represents input position τ(k) (resampler group delay included), so
///
///     hostTime(k) = H + (τ(k) − inputIndexOfCycleStart) / (inputRate · rateScalar)
///
/// Sample-time discontinuities (HAL overloads, < 250 ms) are bridged with zeros so the input
/// count — and with it every later timestamp — stays aligned with the device clock.
final class StreamProcessor: @unchecked Sendable {
    struct Counters {
        var cycles: Int64 = 0
        var inputFrames: Int64 = 0
        var outputFrames: Int64 = 0
        var sampleTimeGaps: Int64 = 0
        var zeroBridgedFrames: Int64 = 0
        var resyncs: Int64 = 0
        var nonSilentCycles: Int64 = 0
        var lastCycleTicks: UInt64 = 0
        var firstCycleTicks: UInt64 = 0
        var minCycleFrames: Int64 = .max
        var maxCycleFrames: Int64 = 0
        var invalidTimestamps: Int64 = 0
        var badBuffers: Int64 = 0
        /// Cycles whose sample clock ran at a rate different from `inputRate` (format changed under
        /// us). Once set, this session stops delivering until it is rebuilt.
        var rateMismatches: Int64 = 0
        var peak: Float = 0
    }

    let session: Int
    let inputRate: Double
    /// Index of the first AudioBuffer in the input list that belongs to the captured stream
    /// (an aggregate lists its sub-devices' input streams before its taps).
    let firstBuffer: Int
    let resampler: PolyphaseResampler
    private unowned let gate: DeliveryGate

    private let left: UnsafeMutablePointer<Float>
    private let right: UnsafeMutablePointer<Float>
    private let output: UnsafeMutablePointer<Float>
    private let maxCycle: Int
    let counters: UnsafeMutablePointer<Counters>

    private var expectedSampleTime: Double = .nan
    private var lastSampleTime: Double = .nan
    private var lastHostSeconds: Double = .nan
    private let outputSecondsPerInputFrame: Double

    init(session: Int, inputRate: Double, firstBuffer: Int, gate: DeliveryGate, maxCycleFrames: Int = 8192) {
        self.session = session
        self.inputRate = inputRate
        self.firstBuffer = firstBuffer
        self.gate = gate
        maxCycle = maxCycleFrames
        resampler = PolyphaseResampler(inputRate: Int(inputRate.rounded()), outputRate: Int(MasterFormat.sampleRate),
                                       maxInputFrames: maxCycleFrames)
        left = .allocate(capacity: maxCycleFrames)
        right = .allocate(capacity: maxCycleFrames)
        left.initialize(repeating: 0, count: maxCycleFrames)
        right.initialize(repeating: 0, count: maxCycleFrames)
        let outCap = resampler.maxOutputFrames(forInput: maxCycleFrames)
        output = .allocate(capacity: outCap * 2)
        output.initialize(repeating: 0, count: outCap * 2)
        counters = .allocate(capacity: 1)
        counters.initialize(to: Counters())
        outputSecondsPerInputFrame = Double(resampler.down) / Double(resampler.up)
    }

    deinit {
        left.deallocate(); right.deallocate(); output.deallocate()
        counters.deinitialize(count: 1); counters.deallocate()
    }

    /// IO thread. `input` is the IOProc's input buffer list, `time` its input time stamp.
    func process(_ input: UnsafePointer<AudioBufferList>, _ time: UnsafePointer<AudioTimeStamp>) {
        let c = counters
        let nowTicks = mach_absolute_time()
        if c.pointee.cycles == 0 { c.pointee.firstCycleTicks = nowTicks }
        c.pointee.cycles += 1
        c.pointee.lastCycleTicks = nowTicks

        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard list.count > firstBuffer else { c.pointee.badBuffers += 1; return }
        let b0 = list[firstBuffer]
        let ch0 = Int(b0.mNumberChannels)
        guard ch0 > 0, let d0 = b0.mData else { c.pointee.badBuffers += 1; return }
        let frames = Int(b0.mDataByteSize) / (MemoryLayout<Float>.size * ch0)
        guard frames > 0 else { return }

        let ts = time.pointee
        let flags = ts.mFlags
        guard flags.contains(.sampleTimeValid), flags.contains(.hostTimeValid), ts.mHostTime != 0 else {
            c.pointee.invalidTimestamps += 1
            return
        }
        let rate = (flags.contains(.rateScalarValid) && ts.mRateScalar > 0.5 && ts.mRateScalar < 1.5) ? ts.mRateScalar : 1.0
        let secondsPerInputFrame = 1.0 / (inputRate * rate)

        let hostTime = HostClock.seconds(ts.mHostTime)

        // The device's sample clock must advance at `inputRate`; if the format changed under us
        // (nominal rate switched before the control thread rebuilt), stop delivering: wrong-speed
        // audio with wrong timestamps is worse than the gate's silence.
        if !lastSampleTime.isNaN, hostTime > lastHostSeconds + 0.002 {
            let measured = (ts.mSampleTime - lastSampleTime) / (hostTime - lastHostSeconds)
            if abs(measured / inputRate - 1) > 0.02 { c.pointee.rateMismatches += 1 }
        }
        lastSampleTime = ts.mSampleTime
        lastHostSeconds = hostTime
        if c.pointee.rateMismatches > 0 { return }

        var bridge = 0
        if !expectedSampleTime.isNaN {
            let gap = ts.mSampleTime - expectedSampleTime
            if abs(gap) >= 0.5 {
                c.pointee.sampleTimeGaps += 1
                if gap > 0 && gap < inputRate * 0.25 {
                    bridge = Int(gap.rounded())
                } else {
                    // Clock restarted / jumped: start a fresh segment; the gate aligns it.
                    resampler.reset()
                    c.pointee.resyncs += 1
                }
            }
        }
        expectedSampleTime = ts.mSampleTime + Double(frames)

        // Absolute input index of this cycle's first frame; every output frame is timed from it.
        let anchorIndex = Double(resampler.inputFramesConsumed + Int64(bridge))
        let spf = secondsPerInputFrame * outputSecondsPerInputFrame
        if bridge > 0 {
            left.update(repeating: 0, count: maxCycle)
            right.update(repeating: 0, count: maxCycle)
            var remaining = bridge
            while remaining > 0 {
                let n = min(remaining, maxCycle)
                convertAndSubmit(count: n, anchorIndex: anchorIndex, anchorHost: hostTime,
                                 secondsPerInputFrame: secondsPerInputFrame, spf: spf)
                remaining -= n
            }
            c.pointee.zeroBridgedFrames += Int64(bridge)
        }

        var offset = 0
        while offset < frames {
            let n = min(frames - offset, maxCycle)
            extract(list: list, from: offset, count: n, firstChannels: ch0, firstData: d0)
            convertAndSubmit(count: n, anchorIndex: anchorIndex, anchorHost: hostTime,
                             secondsPerInputFrame: secondsPerInputFrame, spf: spf)
            offset += n
        }

        c.pointee.inputFrames += Int64(frames)
        if Int64(frames) < c.pointee.minCycleFrames { c.pointee.minCycleFrames = Int64(frames) }
        if Int64(frames) > c.pointee.maxCycleFrames { c.pointee.maxCycleFrames = Int64(frames) }
    }

    /// Converts `count` frames already in `left`/`right` and submits the output with the host time
    /// of its first frame, derived from the cycle anchor (input index ↔ host time).
    @inline(__always)
    private func convertAndSubmit(count n: Int, anchorIndex: Double, anchorHost: Double,
                                  secondsPerInputFrame: Double, spf: Double) {
        let k0 = resampler.outputFramesProduced
        let produced = resampler.process(left: left, right: right, frameCount: n, output: output)
        guard produced > 0 else { return }
        let tau = resampler.inputPosition(ofOutputFrame: k0)
        let t = anchorHost + (tau - anchorIndex) * secondsPerInputFrame
        gate.submit(session: session, buffer: output, frames: produced, hostTime: t, secondsPerFrame: spf)
        counters.pointee.outputFrames += Int64(produced)
    }

    private func extract(list: UnsafeMutableAudioBufferListPointer, from offset: Int, count n: Int,
                         firstChannels ch0: Int, firstData d0: UnsafeMutableRawPointer) {
        let src0 = d0.assumingMemoryBound(to: Float.self)
        for i in 0..<n { left[i] = src0[(offset + i) * ch0] }
        if ch0 >= 2 {
            for i in 0..<n { right[i] = src0[(offset + i) * ch0 + 1] }
        } else if list.count > firstBuffer + 1, let d1 = list[firstBuffer + 1].mData,
                  list[firstBuffer + 1].mNumberChannels > 0 {
            let ch1 = Int(list[firstBuffer + 1].mNumberChannels)
            let frames1 = Int(list[firstBuffer + 1].mDataByteSize) / (MemoryLayout<Float>.size * ch1)
            let src1 = d1.assumingMemoryBound(to: Float.self)
            if frames1 >= offset + n {
                for i in 0..<n { right[i] = src1[(offset + i) * ch1] }
            } else {
                right.update(from: left, count: n)
            }
        } else {
            right.update(from: left, count: n)
        }
        var pl: Float = 0, pr: Float = 0
        vDSP_maxmgv(left, 1, &pl, vDSP_Length(n))
        vDSP_maxmgv(right, 1, &pr, vDSP_Length(n))
        let peak = max(pl, pr)
        if peak > 0 { counters.pointee.nonSilentCycles += 1 }
        if peak > counters.pointee.peak { counters.pointee.peak = peak }
    }
}

