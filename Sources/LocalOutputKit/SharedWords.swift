import Foundation

/// A fixed block of independent 64-bit words shared between a control thread and the real-time
/// IO thread without locks.
///
/// Each slot is an aligned 8-byte word, so a store or load is single-copy atomic on arm64 and
/// x86-64 (no tearing). There is deliberately no ordering between slots: every slot is an
/// independent scalar (a parameter, a counter, a statistic), written by exactly one thread.
/// Swift 5 mode on macOS 14 has no portable atomics without third-party packages, and the
/// real-time path must not take locks, so this is the minimal correct tool for scalars.
final class SharedWords: @unchecked Sendable {
    private let words: UnsafeMutablePointer<Double>
    let count: Int

    init(count: Int) {
        self.count = count
        words = .allocate(capacity: count)
        words.initialize(repeating: 0, count: count)
    }

    deinit { words.deallocate() }

    @inline(__always) func load(_ i: Int) -> Double { words[i] }
    @inline(__always) func store(_ i: Int, _ v: Double) { words[i] = v }
    @inline(__always) func increment(_ i: Int) { words[i] += 1 }   // single-writer counters only
}
