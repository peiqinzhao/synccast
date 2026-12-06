import Foundation
import os
import SyncCastCore

/// The single place that calls the owner's `AudioDeliveryHandler`. It guarantees an
/// uninterrupted, gap-free timeline across IO stalls and session rebuilds:
///
///  * each submitted buffer carries the host time of its first frame; if it starts later than the
///    previous buffer ended (by more than `tolerance`), the gap is filled with silence first; if it
///    overlaps (new session started "in the past"), the overlapping frames are dropped;
///  * while no session delivers (tap not yet running, device switch, sleep), `tick()` synthesises
///    silence that follows the host clock, so sinks see a timeline that keeps moving;
///  * only one session is accepted at a time (`preferredSession` replaces `activeSession` as soon as
///    it delivers its first buffer), so make-before-break rebuilds never interleave two streams.
///
/// Gaps longer than `maxFill` (sleep) are not filled: delivery resumes at the new time and the
/// timeline sees a discontinuity, which is the truth.
///
/// Calls into `deliver` are serialised by a short `os_unfair_lock`; the IO thread holds it only
/// for its own delivery and contends only while `tick()` is synthesising silence.
final class DeliveryGate: @unchecked Sendable {
    struct Stats {
        var deliveredFrames: Int64 = 0
        var deliveredCalls: Int64 = 0
        var synthesizedFrames: Int64 = 0      // silence produced by tick() during stalls
        var gapFillFrames: Int64 = 0          // silence inserted at resumption to close a gap
        var gapFills: Int64 = 0
        var trimmedFrames: Int64 = 0          // overlapping frames dropped
        var trims: Int64 = 0
        var jumps: Int64 = 0                  // discontinuities passed to the timeline
        var sessionSwitches: Int64 = 0
        var ignoredBuffers: Int64 = 0         // from a session that is no longer current
        var maxAbsErrorWithinTolerance: Double = 0
        var lastSubmitTicks: UInt64 = 0
    }

    private struct State {
        var hasDelivered = false
        var nextHostTime = 0.0
        var secondsPerFrame = 1.0 / MasterFormat.sampleRate
        var preferredSession = 0
        var activeSession = 0
        /// Session of the last real delivery; 0 after silence synthesised by `tick`.
        var lastSource = 0
        var startTicks: UInt64 = 0
        var stats = Stats()
    }

    static let chunkFrames = 4096
    /// Within one session, a start/end mismatch below this is timestamp jitter and passed through
    /// untouched. At a splice (new session, or resuming after synthesised silence) the buffer is
    /// always aligned to the frame grid: independent IO sessions start at arbitrary phases.
    let tolerance = 0.001
    /// Longest gap that is closed with silence; longer gaps become a timeline discontinuity.
    let maxFill = 1.0

    private let deliver: AudioDeliveryHandler
    private let lock: UnsafeMutablePointer<os_unfair_lock_s>
    private let state: UnsafeMutablePointer<State>
    private let scratch: UnsafeMutablePointer<Float>

    init(deliver: @escaping AudioDeliveryHandler) {
        self.deliver = deliver
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock_s())
        state = .allocate(capacity: 1)
        state.initialize(to: State())
        state.pointee.startTicks = mach_absolute_time()
        scratch = .allocate(capacity: Self.chunkFrames * 2)
        scratch.initialize(repeating: 0, count: Self.chunkFrames * 2)
    }

    deinit {
        lock.deinitialize(count: 1); lock.deallocate()
        state.deinitialize(count: 1); state.deallocate()
        scratch.deallocate()
    }

    // MARK: Control thread

    /// Declares the session whose buffers should be used from now on (it takes over on its first buffer).
    func prefer(session: Int) {
        os_unfair_lock_lock(lock)
        state.pointee.preferredSession = session
        if state.pointee.activeSession == 0 { state.pointee.activeSession = session }
        os_unfair_lock_unlock(lock)
    }

    /// True once `session` is the one being delivered.
    func isActive(session: Int) -> Bool {
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        return state.pointee.activeSession == session
    }

    func stats() -> Stats {
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        return state.pointee.stats
    }

    /// Synthesises silence while no session delivers. Call every ~10 ms from a timer thread.
    /// - `stallAfter`: how long without a submitted buffer counts as a stall.
    /// - `margin`: silence is produced up to `now - margin`, i.e. never ahead of where real
    ///   audio from a resuming session will land.
    func tick(stallAfter: Double = 0.100, margin: Double = 0.060) {
        let nowTicks = mach_absolute_time()
        let now = HostClock.seconds(nowTicks)
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        let s = state
        let last = max(s.pointee.stats.lastSubmitTicks, s.pointee.startTicks)
        guard now - HostClock.seconds(last) > stallAfter else { return }
        let target = now - margin
        if !s.pointee.hasDelivered || target - s.pointee.nextHostTime > maxFill {
            if s.pointee.hasDelivered { s.pointee.stats.jumps += 1 }
            s.pointee.hasDelivered = true
            s.pointee.nextHostTime = target
            return
        }
        let spf = s.pointee.secondsPerFrame
        let frames = Int((target - s.pointee.nextHostTime) / spf)
        if frames > 0 {
            emitSilence(frames: frames)
            s.pointee.stats.synthesizedFrames += Int64(frames)
            s.pointee.lastSource = 0
        }
    }

    // MARK: IO thread (RT-safe)

    /// Delivers `frames` interleaved stereo frames whose first frame was captured at `hostTime`.
    /// `buffer` may be modified in place by the handler.
    func submit(session: Int, buffer: UnsafeMutablePointer<Float>, frames: Int, hostTime: Double,
                secondsPerFrame spf: Double) {
        guard frames > 0 else { return }
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        let s = state
        if session != s.pointee.activeSession {
            guard session == s.pointee.preferredSession else {
                s.pointee.stats.ignoredBuffers += 1
                return
            }
            s.pointee.activeSession = session
            s.pointee.stats.sessionSwitches += 1
        }
        s.pointee.stats.lastSubmitTicks = mach_absolute_time()
        s.pointee.secondsPerFrame = spf

        var buf = buffer, n = frames, t = hostTime
        if s.pointee.hasDelivered {
            let err = t - s.pointee.nextHostTime
            let splice = s.pointee.lastSource != session
            let tol = splice ? spf * 0.5 : tolerance
            if err > tol {
                if err <= maxFill {
                    let fill = Int((err / spf).rounded())
                    emitSilence(frames: fill)
                    s.pointee.stats.gapFillFrames += Int64(fill)
                    s.pointee.stats.gapFills += 1
                } else {
                    s.pointee.stats.jumps += 1
                }
            } else if err < -tol {
                if -err <= maxFill {
                    let drop = min(n, Int((-err / spf).rounded()))
                    buf += drop * 2
                    n -= drop
                    t += Double(drop) * spf
                    s.pointee.stats.trimmedFrames += Int64(drop)
                    s.pointee.stats.trims += 1
                    if n == 0 { return }
                } else {
                    s.pointee.stats.jumps += 1
                }
            } else if !splice && abs(err) > s.pointee.stats.maxAbsErrorWithinTolerance {
                s.pointee.stats.maxAbsErrorWithinTolerance = abs(err)
            }
        }
        deliver(buf, n, t)
        s.pointee.hasDelivered = true
        s.pointee.lastSource = session
        s.pointee.nextHostTime = t + Double(n) * spf
        s.pointee.stats.deliveredFrames += Int64(n)
        s.pointee.stats.deliveredCalls += 1
    }

    /// Lock held. Delivers `frames` of silence starting at `nextHostTime`.
    private func emitSilence(frames: Int) {
        var remaining = frames
        let s = state
        let spf = s.pointee.secondsPerFrame
        while remaining > 0 {
            let n = min(remaining, Self.chunkFrames)
            scratch.update(repeating: 0, count: n * 2)     // handler may have written into it
            deliver(scratch, n, s.pointee.nextHostTime)
            s.pointee.nextHostTime += Double(n) * spf
            s.pointee.stats.deliveredFrames += Int64(n)
            s.pointee.stats.deliveredCalls += 1
            remaining -= n
        }
    }
}
