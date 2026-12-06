import Foundation

/// Minimal logger: writes timestamped lines to stderr and to
/// `~/Library/Logs/SyncCast/<process-name>.log`, so headless runs can be inspected afterwards.
/// NOT real-time safe — never call from an audio IO thread (collect counters there and log from
/// a normal thread).
public enum Log {
    public enum Level: String { case debug = "D", info = "I", warn = "W", error = "E" }

    public static var minimumLevel: Level = .debug
    public static var alsoPrintToStderr = true

    private static let queue = DispatchQueue(label: "synccast.log")
    private static let start = HostClock.now()

    private static let fileHandle: FileHandle? = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/SyncCast", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(ProcessInfo.processInfo.processName).log")
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        let handle = try? FileHandle(forWritingTo: url)
        _ = try? handle?.seekToEnd()
        return handle
    }()

    public static var logFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/SyncCast/\(ProcessInfo.processInfo.processName).log")
    }

    public static func debug(_ category: String, _ message: @autoclosure () -> String) { write(.debug, category, message()) }
    public static func info(_ category: String, _ message: @autoclosure () -> String) { write(.info, category, message()) }
    public static func warn(_ category: String, _ message: @autoclosure () -> String) { write(.warn, category, message()) }
    public static func error(_ category: String, _ message: @autoclosure () -> String) { write(.error, category, message()) }

    private static func rank(_ l: Level) -> Int {
        switch l { case .debug: return 0; case .info: return 1; case .warn: return 2; case .error: return 3 }
    }

    private static func write(_ level: Level, _ category: String, _ message: String) {
        guard rank(level) >= rank(minimumLevel) else { return }
        let t = HostClock.now() - start
        let line = String(format: "%10.3f %@ [%@] %@\n", t, level.rawValue, category, message)
        queue.async {
            guard let data = line.data(using: .utf8) else { return }
            if alsoPrintToStderr { FileHandle.standardError.write(data) }
            fileHandle?.write(data)
        }
    }

    /// Blocks until everything logged so far has been written (call before `exit`).
    public static func flush() { queue.sync {} }
}
