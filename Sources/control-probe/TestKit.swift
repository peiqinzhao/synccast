import Darwin
import Foundation
import SyncCastCore

/// Assertion + measurement collector. Main-actor; tests are async functions on the main actor so
/// the server's delegate (also main-actor) keeps running while they await network results.
@MainActor
final class TestContext {
    private(set) var failures: [String] = []
    private(set) var checks = 0
    private(set) var measurements: [(String, String)] = []
    private var section = ""

    func begin(_ name: String) {
        section = name
        print("\n== \(name)")
    }

    @discardableResult
    func check(_ condition: Bool, _ message: @autoclosure () -> String) -> Bool {
        checks += 1
        if condition {
            print("  ok   \(message())")
        } else {
            let m = "[\(section)] \(message())"
            failures.append(m)
            print("  FAIL \(message())")
        }
        return condition
    }

    func measure(_ label: String, _ value: String) {
        measurements.append((label, value))
        print("  ---- \(label): \(value)")
    }

    func summary() -> Bool {
        print("\n================ control-probe summary ================")
        for (k, v) in measurements { print("  \(k): \(v)") }
        print("  checks: \(checks), failures: \(failures.count)")
        for f in failures { print("  FAILED: \(f)") }
        return failures.isEmpty
    }
}

func sleep(seconds: Double) async {
    try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
}

/// Polls `condition` on the main actor until true or timeout. Returns elapsed seconds or nil.
@MainActor
func waitUntil(timeout: Double, interval: Double = 0.002, _ condition: () -> Bool) async -> Double? {
    let start = HostClock.now()
    while HostClock.now() - start < timeout {
        if condition() { return HostClock.now() - start }
        await sleep(seconds: interval)
    }
    return condition() ? HostClock.now() - start : nil
}

/// Runs blocking work on a background thread.
func background<T>(_ body: @escaping () -> T) async -> T {
    await withCheckedContinuation { cont in
        DispatchQueue.global(qos: .userInitiated).async { cont.resume(returning: body()) }
    }
}

struct Stats {
    var values: [Double]
    init(_ v: [Double]) { values = v.sorted() }
    var count: Int { values.count }
    var min: Double { values.first ?? .nan }
    var max: Double { values.last ?? .nan }
    func percentile(_ p: Double) -> Double {
        guard !values.isEmpty else { return .nan }
        let i = Int((Double(values.count - 1) * p).rounded())
        return values[Swift.max(0, Swift.min(values.count - 1, i))]
    }
    var median: Double { percentile(0.5) }
    var mean: Double { values.isEmpty ? .nan : values.reduce(0, +) / Double(values.count) }
    func ms(_ v: Double) -> String { String(format: "%.2f ms", v * 1000) }
    var summaryMS: String {
        "n=\(count) min \(ms(min)) · median \(ms(median)) · p95 \(ms(percentile(0.95))) · max \(ms(max))"
    }
}

/// Process memory (physical footprint), bytes.
func physFootprint() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return kr == KERN_SUCCESS ? info.phys_footprint : 0
}

func mb(_ bytes: UInt64) -> String { String(format: "%.1f MB", Double(bytes) / 1_048_576) }

func raiseFileLimit() {
    var rl = rlimit()
    getrlimit(RLIMIT_NOFILE, &rl)
    rl.rlim_cur = Swift.min(8192, rl.rlim_max)
    setrlimit(RLIMIT_NOFILE, &rl)
}
