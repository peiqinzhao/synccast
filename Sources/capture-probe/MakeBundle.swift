import Foundation

/// `capture-probe --make-bundle [output.app]` wraps this very binary into a signed app bundle, so
/// macOS privacy (TCC) attributes system-audio / microphone capture to the bundle instead of the
/// terminal. (Implemented in Swift rather than as a shell script because SwiftPM warns about
/// non-source files inside a target directory.)
///
/// The bundle deliberately uses SyncCast's identifier and the "SyncCast Dev Signing" identity: TCC
/// keys the grant on identifier + certificate, so approving the probe once also covers the real
/// SyncCast app signed the same way.
///
///     swift build -c release --scratch-path .build-capture --product capture-probe
///     .build-capture/release/capture-probe --make-bundle            # → build/dev/CaptureProbe.app
///     open -n -W --stdout out.txt --stderr err.txt build/dev/CaptureProbe.app --args --list
enum BundleMaker {
    static let infoPlist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>CFBundleIdentifier</key>            <string>app.synccast.SyncCast</string>
        <key>CFBundleName</key>                  <string>SyncCast</string>
        <key>CFBundleDisplayName</key>           <string>SyncCast</string>
        <key>CFBundleExecutable</key>            <string>capture-probe</string>
        <key>CFBundlePackageType</key>           <string>APPL</string>
        <key>CFBundleShortVersionString</key>    <string>0.1</string>
        <key>CFBundleVersion</key>               <string>1</string>
        <key>CFBundleInfoDictionaryVersion</key> <string>6.0</string>
        <key>LSMinimumSystemVersion</key>        <string>14.2</string>
        <key>LSUIElement</key>                   <true/>
        <key>NSAudioCaptureUsageDescription</key>
        <string>SyncCast captures the audio you choose so it can play it in sync on your speakers.</string>
        <key>NSMicrophoneUsageDescription</key>
        <string>SyncCast can capture an audio input device and play it on your speakers.</string>
    </dict>
    </plist>

    """

    static func run(output: String?) -> Int32 {
        let fm = FileManager.default
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.resolvingSymlinksInPath()
        var root = URL(fileURLWithPath: fm.currentDirectoryPath)
        // Default output relative to the package root (directory containing Package.swift).
        var probe = exe.deletingLastPathComponent()
        while probe.path != "/" {
            if fm.fileExists(atPath: probe.appendingPathComponent("Package.swift").path) { root = probe; break }
            probe.deleteLastPathComponent()
        }
        let app = URL(fileURLWithPath: output ?? root.appendingPathComponent("build/dev/CaptureProbe.app").path)
        let tmp = URL(fileURLWithPath: app.path + ".tmp")
        do {
            try? fm.removeItem(at: tmp)
            try fm.createDirectory(at: tmp.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
            try fm.copyItem(at: exe, to: tmp.appendingPathComponent("Contents/MacOS/capture-probe"))
            try infoPlist.write(to: tmp.appendingPathComponent("Contents/Info.plist"), atomically: true, encoding: .utf8)
        } catch {
            print("bundle: \(error)"); return 1
        }
        let keychain = NSHomeDirectory() + "/Library/Keychains/synccast-dev.keychain-db"
        // Not a secret: the fixed password of the dedicated keychain scripts/setup-signing.sh
        // creates, which holds only the self-signed, local "SyncCast Dev Signing" identity.
        _ = shell("/usr/bin/security", ["unlock-keychain", "-p", "synccast-dev", keychain])
        let sign = shell("/usr/bin/codesign", ["-f", "-s", "SyncCast Dev Signing", "--keychain", keychain, tmp.path])
        guard sign.status == 0 else {
            print("codesign failed (run scripts/setup-signing.sh first): \(sign.output)"); return 1
        }
        let verify = shell("/usr/bin/codesign", ["--verify", "--strict", tmp.path])
        guard verify.status == 0 else { print("verify failed: \(verify.output)"); return 1 }
        try? fm.removeItem(at: app)
        do { try fm.moveItem(at: tmp, to: app) } catch { print("bundle: \(error)"); return 1 }
        let req = shell("/usr/bin/codesign", ["-d", "-r-", app.path])
        print("built \(app.path)")
        print(req.output.split(separator: "\n").filter { $0.contains("designated") }.joined(separator: "\n"))
        return 0
    }

    private static func shell(_ path: String, _ args: [String]) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, "\(error)") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }
}
