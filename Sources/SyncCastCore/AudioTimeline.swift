import Foundation
import os

/// The shared audio timeline: a ring buffer of interleaved stereo Float32 audio in which every
/// frame has a permanent 64-bit index, plus a mapping between frame indexes and host time.
///
/// It is the hub of the whole system:
///
///  * The **sender app** appends captured audio with `append(_:frameCount:hostTime:)`. The mapping
///    then says "frame f was *captured* at host time t". Every sink plays frame f so that it is
///    *heard* at `t + presentationDelay (+ per-sink trim)`.
///  * The **Satellite receiver** writes decoded network audio with `write(at:_:frameCount:)`
///    (random access, packets may arrive out of order) and sets the mapping explicitly with
///    `setMapping(...)` from the sender's sync packets. The mapping then says "frame f must be
///    *heard* at host time t", and the local output plays it with `presentationDelay == 0`.
///
/// Threading: exactly ONE writer at a time (append/write/setMapping/reset) — the writer may be
/// different threads over time but calls must never overlap; any number of reader threads.
/// All methods are real-time safe (no allocation; a tiny `os_unfair_lock` critical
/// section guards the head/mapping snapshot only, never the sample copy).
public final class AudioTimeline: @unchecked Sendable {

    /// Linear relation between frame index and host time.
    public struct Mapping: Sendable {
        public var anchorFrame: Double
        public var anchorHostTime: Double
        /// Frames elapsed per second of host time (≈ sampleRate, differs by the source clock's drift).
        public var framesPerSecond: Double
        public var isValid: Bool
        /// Incremented whenever the mapping jumps discontinuously (reset, re-anchor, explicit set with `discontinuity`).
        public var epoch: UInt64

        public init(anchorFrame: Double, anchorHostTime: Double, framesPerSecond: Double,
                    isValid: Bool = true, epoch: UInt64 = 0) {
            self.anchorFrame = anchorFrame
            self.anchorHostTime = anchorHostTime
            self.framesPerSecond = framesPerSecond
            self.isValid = isValid
            self.epoch = epoch
        }

        @inline(__always)
        public func frame(atHostTime t: Double) -> Double {
            anchorFrame + (t - anchorHostTime) * framesPerSecond
        }

        @inline(__always)
        public func hostTime(atFrame f: Double) -> Double {
            anchorHostTime + (f - anchorFrame) / framesPerSecond
        }
    }

    public static let channels = 2

    public let sampleRate: Double
    /// Ring capacity in frames (power of two).
    public let capacityFrames: Int

    private let mask: Int64
    private let storage: UnsafeMutablePointer<Float>
    private let lock: UnsafeMutablePointer<os_unfair_lock_s>

    // Guarded by `lock`.
    private var _head: Int64 = 0
    private var _hasData = false
    private var _mapping: Mapping

    // Writer-thread-only state for the delay-locked loop used by `append`.
    private var dllSecondsPerFrame: Double
    private let dllBandwidthHz = 0.5
    private let discontinuityThreshold = 0.060
    /// Longest capture stall that is bridged with silence (mapping kept) instead of re-anchoring.
    private let maxBridgedGap = 5.0

    /// - Parameters:
    ///   - sampleRate: nominal rate of the audio stored in the timeline (default 44.1 kHz master rate).
    ///   - minimumCapacitySeconds: ring length; rounded up to a power-of-two number of frames.
    public init(sampleRate: Double = 44_100, minimumCapacitySeconds: Double = 12) {
        self.sampleRate = sampleRate
        var cap = 1
        while Double(cap) < sampleRate * minimumCapacitySeconds { cap <<= 1 }
        capacityFrames = cap
        mask = Int64(cap - 1)
        storage = .allocate(capacity: cap * Self.channels)
        storage.initialize(repeating: 0, count: cap * Self.channels)
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock_s())
        _mapping = Mapping(anchorFrame: 0, anchorHostTime: 0, framesPerSecond: sampleRate, isValid: false, epoch: 0)
        dllSecondsPerFrame = 1.0 / sampleRate
    }

    deinit {
        storage.deallocate()
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    // MARK: - Snapshot (any thread, RT-safe)

    /// Index of the next frame that will be written (one past the newest frame).
    public var head: Int64 {
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        return _head
    }

    /// Current frame↔host-time mapping. Check `isValid` before use.
    public var mapping: Mapping {
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        return _mapping
    }

    /// Head and mapping read atomically together.
    public func snapshot() -> (head: Int64, mapping: Mapping) {
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        return (_head, _mapping)
    }

    // MARK: - Reading (any thread, RT-safe)

    /// Copies `frameCount` frames starting at absolute frame `startFrame` into `dst`
    /// (interleaved stereo, `frameCount * 2` floats). Frames that are not available — not yet
    /// written, or already overwritten — are returned as silence.
    /// - Returns: the number of frames that were actually backed by stored audio.
    @discardableResult
    public func read(from startFrame: Int64, into dst: UnsafeMutablePointer<Float>, frameCount: Int) -> Int {
        guard frameCount > 0 else { return 0 }
        memset(dst, 0, frameCount * Self.channels * MemoryLayout<Float>.size)

        os_unfair_lock_lock(lock)
        let head = _head
        let hasData = _hasData
        os_unfair_lock_unlock(lock)
        guard hasData else { return 0 }

        let oldest = head - Int64(capacityFrames)
        let from = max(startFrame, oldest)
        let to = min(startFrame + Int64(frameCount), head)
        guard to > from else { return 0 }

        let count = Int(to - from)
        let dstOffset = Int(from - startFrame)
        copyOut(from: from, count: count, to: dst + dstOffset * Self.channels)
        return count
    }

    // MARK: - Writing (single writer thread)

    /// Appends audio at the head and updates the frame↔host mapping from `hostTime`, the host
    /// time (seconds) of the first frame of this buffer. The mapping is smoothed with a
    /// delay-locked loop. When the buffer arrives later than the mapping predicts by more than
    /// ~60 ms — capture stalled — the stall is represented as silence: the head skips ahead by
    /// the missing frames and the mapping stays continuous, so audio captured before the stall
    /// still plays on schedule and sinks see nothing but a gap. Only a stall longer than 5 s, or
    /// a jump backwards, is a true discontinuity: audio is cleared (stale samples are never
    /// replayed), the mapping re-anchored and its epoch bumped.
    /// The frame index `append` would assign to a buffer whose first frame has `hostTime`: the
    /// head, or further ahead when the call would bridge a stall. For writers that need to know
    /// where their audio will land before producing it. Writer context only.
    public func appendPosition(forHostTime hostTime: Double) -> Int64 {
        os_unfair_lock_lock(lock)
        let start = _head
        let m = _mapping
        os_unfair_lock_unlock(lock)
        guard m.isValid else { return start }
        let error = hostTime - m.hostTime(atFrame: Double(start))
        guard error > discontinuityThreshold && error <= maxBridgedGap else { return start }
        return start + Int64((error * m.framesPerSecond).rounded())
    }

    /// - Returns: the absolute frame index assigned to the first appended frame.
    @discardableResult
    public func append(_ src: UnsafePointer<Float>, frameCount: Int, hostTime: Double) -> Int64 {
        guard frameCount > 0 else { return head }

        os_unfair_lock_lock(lock)
        var start = _head
        var m = _mapping
        os_unfair_lock_unlock(lock)

        if !m.isValid {
            dllSecondsPerFrame = 1.0 / sampleRate
            m = Mapping(anchorFrame: Double(start), anchorHostTime: hostTime,
                        framesPerSecond: sampleRate, isValid: true, epoch: m.epoch &+ 1)
        } else {
            let predicted = m.hostTime(atFrame: Double(start))
            let error = hostTime - predicted
            if error > discontinuityThreshold && error <= maxBridgedGap {
                // Capture stalled: bridge with silence, keep the timeline's clock relation.
                // (maxBridgedGap is well below the ring capacity, so the fill never wraps onto itself.)
                let gapFrames = Int64((error * m.framesPerSecond).rounded())
                zeroFill(from: start, count: Int(min(gapFrames, Int64(capacityFrames))))
                start += gapFrames
                // Slide the anchor along the same line so the loop's next step is a normal one.
                m.anchorHostTime = m.hostTime(atFrame: Double(start))
                m.anchorFrame = Double(start)
            } else if abs(error) > discontinuityThreshold {
                // Long stall, restart, or a jump backwards: never let old audio be replayed.
                memset(storage, 0, capacityFrames * Self.channels * MemoryLayout<Float>.size)
                dllSecondsPerFrame = 1.0 / sampleRate
                m = Mapping(anchorFrame: Double(start), anchorHostTime: hostTime,
                            framesPerSecond: sampleRate, isValid: true, epoch: m.epoch &+ 1)
            } else {
                let deltaFrames = max(1.0, Double(start) - m.anchorFrame)
                // Loop gains assume short update intervals; cap the interval so a sparse writer
                // cannot push the loop into instability.
                let omega = 2.0 * Double.pi * dllBandwidthHz * min(deltaFrames / sampleRate, 0.1)
                let b = 2.0.squareRoot() * omega
                let c = omega * omega
                dllSecondsPerFrame += c * error / deltaFrames
                let nominal = 1.0 / sampleRate
                dllSecondsPerFrame = min(max(dllSecondsPerFrame, nominal * 0.999), nominal * 1.001)
                m.anchorFrame = Double(start)
                m.anchorHostTime = predicted + b * error
                m.framesPerSecond = 1.0 / dllSecondsPerFrame
            }
        }

        copyIn(src, at: start, count: frameCount)

        os_unfair_lock_lock(lock)
        _head = start + Int64(frameCount)
        _hasData = true
        _mapping = m
        os_unfair_lock_unlock(lock)
        return start
    }

    /// Random-access write for network receivers. Writing beyond the head advances it (the gap is
    /// zero-filled so lost packets play as silence); writing behind the head overwrites in place
    /// (late / retransmitted packets); data older than the ring capacity is ignored.
    /// Does not touch the mapping — use `setMapping`.
    public func write(at startFrame: Int64, _ src: UnsafePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }

        os_unfair_lock_lock(lock)
        var head = _head
        let hasData = _hasData
        os_unfair_lock_unlock(lock)

        let end = startFrame + Int64(frameCount)
        if !hasData {
            head = startFrame
        } else if startFrame > head {
            let gap = startFrame - head
            if gap >= Int64(capacityFrames) {
                memset(storage, 0, capacityFrames * Self.channels * MemoryLayout<Float>.size)
            } else {
                zeroFill(from: head, count: Int(gap))
            }
        }

        // Drop the part (or all) of the packet that is older than the ring window.
        let newHead = max(head, end)
        let oldest = newHead - Int64(capacityFrames)
        let from = max(startFrame, oldest)
        if end > from {
            let skip = Int(from - startFrame)
            copyIn(src + skip * Self.channels, at: from, count: Int(end - from))
        }

        os_unfair_lock_lock(lock)
        _head = newHead
        _hasData = true
        os_unfair_lock_unlock(lock)
    }

    /// Sets the frame↔host mapping explicitly (network receivers: derived from sender sync packets
    /// and the measured clock offset). Pass `discontinuity: true` when the new mapping is not a
    /// refinement of the previous one (new session, flush, seek) so sinks re-lock immediately.
    public func setMapping(anchorFrame: Double, anchorHostTime: Double, framesPerSecond: Double? = nil,
                           discontinuity: Bool = false) {
        os_unfair_lock_lock(lock)
        let wasValid = _mapping.isValid
        _mapping.anchorFrame = anchorFrame
        _mapping.anchorHostTime = anchorHostTime
        _mapping.framesPerSecond = framesPerSecond ?? sampleRate
        _mapping.isValid = true
        if discontinuity || !wasValid { _mapping.epoch &+= 1 }
        os_unfair_lock_unlock(lock)
    }

    /// Clears all audio and invalidates the mapping. Frame indexes keep counting from the current
    /// head for `append`; for `write(at:)` users the next write re-seeds the head.
    public func reset() {
        os_unfair_lock_lock(lock)
        _mapping.isValid = false
        _mapping.epoch &+= 1
        _hasData = false
        os_unfair_lock_unlock(lock)
        memset(storage, 0, capacityFrames * Self.channels * MemoryLayout<Float>.size)
        dllSecondsPerFrame = 1.0 / sampleRate
    }

    // MARK: - Ring helpers

    private func copyIn(_ src: UnsafePointer<Float>, at frame: Int64, count: Int) {
        var remaining = min(count, capacityFrames)
        // If the caller hands us more than a full ring, keep only the newest part.
        var srcPtr = src + (count - remaining) * Self.channels
        var pos = frame + Int64(count - remaining)
        while remaining > 0 {
            let index = Int(pos & mask)
            let chunk = min(remaining, capacityFrames - index)
            memcpy(storage + index * Self.channels, srcPtr, chunk * Self.channels * MemoryLayout<Float>.size)
            srcPtr += chunk * Self.channels
            pos += Int64(chunk)
            remaining -= chunk
        }
    }

    private func copyOut(from frame: Int64, count: Int, to dst: UnsafeMutablePointer<Float>) {
        var remaining = count
        var dstPtr = dst
        var pos = frame
        while remaining > 0 {
            let index = Int(pos & mask)
            let chunk = min(remaining, capacityFrames - index)
            memcpy(dstPtr, storage + index * Self.channels, chunk * Self.channels * MemoryLayout<Float>.size)
            dstPtr += chunk * Self.channels
            pos += Int64(chunk)
            remaining -= chunk
        }
    }

    private func zeroFill(from frame: Int64, count: Int) {
        var remaining = count
        var pos = frame
        while remaining > 0 {
            let index = Int(pos & mask)
            let chunk = min(remaining, capacityFrames - index)
            memset(storage + index * Self.channels, 0, chunk * Self.channels * MemoryLayout<Float>.size)
            pos += Int64(chunk)
            remaining -= chunk
        }
    }
}
