import Foundation
import SyncCastCore

/// Test-only network/clock simulation applied inside the receiver, so loopback tests can show
/// the timing model converges under conditions loopback hides.
///
/// * Clock: every sender timestamp the receiver sees (timing replies and sync packets) is
///   transformed `s' = s·(1 + driftPPM·10⁻⁶) + offset`, i.e. the sender appears to have a clock
///   that is offset and runs at a different rate. The true playout instants do not change, so a
///   correct receiver must produce the same mapping as without impairment.
/// * Network: every incoming datagram (audio, resent audio, sync, timing replies) and every
///   outgoing request (timing, resend) is delayed by `delay + Exp(jitter)` (+ `spikeDelay` with
///   probability `spikeProbability`), dropped with probability `loss`, and held back by an extra
///   `reorderDelay` with probability `reorderProbability`. The arrival timestamp handed to the
///   receiver is the simulated arrival time.
public struct NetworkImpairment: Sendable, Equatable {
    public var clockOffset: Double = 0
    public var clockDriftPPM: Double = 0
    public var delay: Double = 0
    public var jitter: Double = 0
    public var spikeProbability: Double = 0
    public var spikeDelay: Double = 0.040
    public var loss: Double = 0
    public var reorderProbability: Double = 0
    public var reorderDelay: Double = 0.025
    public var seed: UInt64 = 0x5EED

    public init(clockOffset: Double = 0, clockDriftPPM: Double = 0, delay: Double = 0, jitter: Double = 0,
                spikeProbability: Double = 0, spikeDelay: Double = 0.040, loss: Double = 0,
                reorderProbability: Double = 0, reorderDelay: Double = 0.025, seed: UInt64 = 0x5EED) {
        self.clockOffset = clockOffset; self.clockDriftPPM = clockDriftPPM
        self.delay = delay; self.jitter = jitter
        self.spikeProbability = spikeProbability; self.spikeDelay = spikeDelay
        self.loss = loss; self.reorderProbability = reorderProbability; self.reorderDelay = reorderDelay
        self.seed = seed
    }

    /// Parses "offset=12.5,drift=80,delay=0.003,jitter=0.004,spike=0.02,loss=0.03,reorder=0.02".
    public init?(spec: String) {
        for part in spec.split(separator: ",") {
            let kv = part.split(separator: "=", maxSplits: 1)
            guard kv.count == 2, let v = Double(kv[1]) else { return nil }
            switch kv[0] {
            case "offset": clockOffset = v
            case "drift": clockDriftPPM = v
            case "delay": delay = v
            case "jitter": jitter = v
            case "spike": spikeProbability = v
            case "spikedelay": spikeDelay = v
            case "loss": loss = v
            case "reorder": reorderProbability = v
            case "reorderdelay": reorderDelay = v
            case "seed": seed = UInt64(v)
            default: return nil
            }
        }
    }

    var affectsNetwork: Bool { delay > 0 || jitter > 0 || spikeProbability > 0 || loss > 0 || reorderProbability > 0 }
}

/// Delay line executing closures at simulated delivery times on one thread.
final class ImpairmentLine {
    private struct Item { var due: Double; var seq: UInt64; var action: () -> Void }

    private let params: NetworkImpairment
    private var heap: [Item] = []
    private var counter: UInt64 = 0
    private var rng: UInt64
    private let cond = NSCondition()
    private var running = true
    private var thread: Thread?
    private let exited = DispatchSemaphore(value: 0)
    private(set) var dropped = 0

    init(_ params: NetworkImpairment) {
        self.params = params
        rng = params.seed | 1
        let done = exited
        let t = Thread { [weak self] in self?.loop(); done.signal() }
        t.name = "receiver.impairment"
        t.qualityOfService = .userInteractive
        thread = t
        t.start()
    }

    /// Drops pending items and returns once no action is running any more (callers close the
    /// sockets those actions use right after).
    func stop() {
        cond.lock(); running = false; cond.signal(); cond.unlock()
        _ = exited.wait(timeout: .now() + 2)
    }

    private func random() -> Double {
        rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17
        return Double(rng >> 11) / Double(1 << 53)
    }

    /// Simulated one-way delay for a packet sent/received at `t`, or nil if it is lost.
    func transit() -> Double? {
        cond.lock(); defer { cond.unlock() }
        if random() < params.loss { dropped += 1; return nil }
        var d = params.delay
        if params.jitter > 0 { d += -params.jitter * log(max(1e-12, 1 - random())) }
        if random() < params.spikeProbability { d += params.spikeDelay * (0.5 + random()) }
        if random() < params.reorderProbability { d += params.reorderDelay }
        return d
    }

    /// Runs `action(dueTime)` at `due` (host seconds).
    func schedule(at due: Double, _ action: @escaping () -> Void) {
        cond.lock()
        counter += 1
        heap.append(Item(due: due, seq: counter, action: action))
        siftUp(heap.count - 1)
        cond.signal()
        cond.unlock()
    }

    private func loop() {
        cond.lock()
        while running {
            guard let top = heap.first else { cond.wait(); continue }
            let now = HostClock.now()
            if top.due <= now {
                let item = popMin()
                cond.unlock()
                item.action()
                cond.lock()
            } else {
                cond.wait(until: Date(timeIntervalSinceNow: min(top.due - now, 0.05)))
            }
        }
        heap.removeAll()
        cond.unlock()
    }

    private func less(_ a: Item, _ b: Item) -> Bool { a.due < b.due || (a.due == b.due && a.seq < b.seq) }

    private func siftUp(_ i0: Int) {
        var i = i0
        while i > 0 {
            let p = (i - 1) / 2
            if less(heap[i], heap[p]) { heap.swapAt(i, p); i = p } else { break }
        }
    }

    private func popMin() -> Item {
        let top = heap[0]
        let last = heap.removeLast()
        if !heap.isEmpty {
            heap[0] = last
            var i = 0
            while true {
                let l = 2 * i + 1, r = l + 1
                var m = i
                if l < heap.count, less(heap[l], heap[m]) { m = l }
                if r < heap.count, less(heap[r], heap[m]) { m = r }
                if m == i { break }
                heap.swapAt(i, m); i = m
            }
        }
        return top
    }
}
