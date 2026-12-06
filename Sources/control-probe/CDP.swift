import Foundation
import SyncCastCore

/// Headless Google Chrome driven over the DevTools protocol. Always uses a throwaway profile
/// (`--user-data-dir` in the scratch space), `--headless=new`, `--use-mock-keychain` and
/// `--mute-audio`: no visible window, no access to the user's profile or keychain, no sound.
@MainActor
final class ChromeSession {
    struct CDPError: Error, CustomStringConvertible { var description: String }

    let process: Process
    let profileDir: URL
    private var ws: URLSessionWebSocketTask?
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private(set) var consoleErrors: [String] = []
    private(set) var consoleLog: [String] = []

    static let chromePath = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"

    private init(process: Process, profileDir: URL) {
        self.process = process
        self.profileDir = profileDir
    }

    static func launch(scratch: URL) async throws -> ChromeSession {
        let profile = scratch.appendingPathComponent("chrome-profile-\(getpid())", isDirectory: true)
        try? FileManager.default.removeItem(at: profile)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: chromePath)
        p.arguments = [
            "--headless=new", "--remote-debugging-port=0", "--remote-allow-origins=*",
            "--user-data-dir=\(profile.path)", "--no-first-run", "--no-default-browser-check",
            "--disable-extensions", "--disable-background-networking", "--disable-sync", "--disable-component-update",
            "--disable-default-apps", "--metrics-recording-only", "--use-mock-keychain", "--password-store=basic",
            "--mute-audio", "--hide-scrollbars", "--force-color-profile=srgb", "--disable-features=Translate,MediaRouter,OptimizationHints",
            "--window-size=1200,1000", "about:blank",
        ]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        ChromeRegistry.add(p.processIdentifier)
        let session = ChromeSession(process: p, profileDir: profile)
        // Chrome writes the chosen port to DevToolsActivePort.
        let portFile = profile.appendingPathComponent("DevToolsActivePort")
        var port: Int?
        for _ in 0..<200 {
            if let text = try? String(contentsOf: portFile, encoding: .utf8), let first = text.split(separator: "\n").first, let n = Int(first) {
                port = n; break
            }
            await sleep(seconds: 0.05)
        }
        guard let port else { session.close(); throw CDPError(description: "Chrome did not start") }
        var pageWS: URL?
        for _ in 0..<100 {
            if let (data, _) = try? await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/json/list")!),
               let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
               let page = list.first(where: { $0["type"] as? String == "page" }),
               let u = page["webSocketDebuggerUrl"] as? String {
                pageWS = URL(string: u); break
            }
            await sleep(seconds: 0.05)
        }
        guard let pageWS else { session.close(); throw CDPError(description: "no page target") }
        let task = URLSession.shared.webSocketTask(with: pageWS)
        task.maximumMessageSize = 64 * 1024 * 1024
        task.resume()
        session.ws = task
        session.receiveLoop()
        _ = try await session.send("Runtime.enable")
        _ = try await session.send("Log.enable")
        _ = try await session.send("Page.enable")
        return session
    }

    private func receiveLoop() {
        guard ws != nil else { return }
        Task { @MainActor [weak self] in
            while let self, let socket = self.ws {
                guard let msg = try? await socket.receive() else { break }
                var data: Data?
                switch msg {
                case .string(let s): data = Data(s.utf8)
                case .data(let d): data = d
                @unknown default: break
                }
                guard let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                self.dispatch(obj)
            }
        }
    }

    private func dispatch(_ obj: [String: Any]) {
        if let id = obj["id"] as? Int, let cont = pending.removeValue(forKey: id) {
            if let err = obj["error"] as? [String: Any] {
                cont.resume(throwing: CDPError(description: "\(err["message"] ?? err)"))
            } else {
                cont.resume(returning: obj["result"] as? [String: Any] ?? [:])
            }
            return
        }
        guard let method = obj["method"] as? String, let params = obj["params"] as? [String: Any] else { return }
        switch method {
        case "Runtime.exceptionThrown":
            let d = params["exceptionDetails"] as? [String: Any]
            let text = ((d?["exception"] as? [String: Any])?["description"] as? String) ?? (d?["text"] as? String) ?? "exception"
            consoleErrors.append("exception: \(text)")
        case "Runtime.consoleAPICalled":
            let type = params["type"] as? String ?? ""
            let args = (params["args"] as? [[String: Any]] ?? []).map { "\($0["value"] ?? $0["description"] ?? "")" }.joined(separator: " ")
            consoleLog.append("\(type): \(args)")
            if type == "error" { consoleErrors.append("console.error: \(args)") }
        case "Log.entryAdded":
            let e = params["entry"] as? [String: Any] ?? [:]
            let level = e["level"] as? String ?? ""
            let source = e["source"] as? String ?? ""
            let text = e["text"] as? String ?? ""
            consoleLog.append("log[\(source)/\(level)]: \(text)")
            // Network errors while the probe deliberately stops the server, and 401s after a
            // deliberate revocation, are expected; everything else (CSP, JS) is a failure.
            if level == "error" && source != "network" { consoleErrors.append("\(source): \(text)") }
        default:
            break
        }
    }

    @discardableResult
    func send(_ method: String, _ params: [String: Any] = [:]) async throws -> [String: Any] {
        guard let ws else { throw CDPError(description: "closed") }
        let id = nextID
        nextID += 1
        let payload = try JSONSerialization.data(withJSONObject: ["id": id, "method": method, "params": params])
        Task { @MainActor [weak self] in
            await sleep(seconds: 10)
            self?.pending.removeValue(forKey: id)?.resume(throwing: CDPError(description: "\(method) timed out"))
        }
        return try await withCheckedThrowingContinuation { cont in
            pending[id] = cont
            ws.send(.string(String(decoding: payload, as: UTF8.self))) { error in
                if let error {
                    Task { @MainActor in self.pending.removeValue(forKey: id)?.resume(throwing: error) }
                }
            }
        }
    }

    /// Evaluates an expression (promises awaited) and returns its JSON value.
    func eval(_ expression: String) async throws -> Any? {
        let r = try await send("Runtime.evaluate", ["expression": expression, "returnByValue": true, "awaitPromise": true])
        if let ex = r["exceptionDetails"] as? [String: Any] {
            throw CDPError(description: "eval failed: \(((ex["exception"] as? [String: Any])?["description"] as? String) ?? "\(ex)")")
        }
        return (r["result"] as? [String: Any])?["value"]
    }

    func evalBool(_ expression: String) async -> Bool { ((try? await eval(expression)) as? Bool) ?? false }
    func evalString(_ expression: String) async -> String { ((try? await eval(expression)) as? String) ?? "" }
    func evalDouble(_ expression: String) async -> Double? {
        let v = try? await eval(expression)
        if let d = v as? Double { return d }
        if let i = v as? Int { return Double(i) }
        return nil
    }

    func waitFor(_ expression: String, timeout: Double = 5, interval: Double = 0.01) async -> Double? {
        let start = HostClock.now()
        while HostClock.now() - start < timeout {
            if await evalBool(expression) { return HostClock.now() - start }
            await sleep(seconds: interval)
        }
        return nil
    }

    func navigate(_ url: String) async throws {
        try await send("Page.navigate", ["url": url])
    }

    func viewport(width: Int, height: Int, scale: Double, mobile: Bool) async throws {
        try await send("Emulation.setDeviceMetricsOverride", ["width": width, "height": height, "deviceScaleFactor": scale, "mobile": mobile])
        try await send("Emulation.setTouchEmulationEnabled", ["enabled": mobile, "maxTouchPoints": mobile ? 5 : 0])
    }

    func colorScheme(_ scheme: String) async throws {
        try await send("Emulation.setEmulatedMedia", ["features": [["name": "prefers-color-scheme", "value": scheme]]])
    }

    func screenshot(_ path: String) async throws {
        let r = try await send("Page.captureScreenshot", ["format": "png"])
        guard let b64 = r["data"] as? String, let data = Data(base64Encoded: b64) else { throw CDPError(description: "no screenshot") }
        try data.write(to: URL(fileURLWithPath: path))
    }

    /// Full-length screenshot: temporarily grows the viewport to the document height.
    func fullScreenshot(_ path: String, width: Int, scale: Double, mobile: Bool, restoreHeight: Int) async throws {
        let h = Int(await evalDouble("Math.ceil(document.documentElement.scrollHeight)") ?? Double(restoreHeight))
        try await viewport(width: width, height: max(h, restoreHeight), scale: scale, mobile: mobile)
        await sleep(seconds: 0.3)
        try await screenshot(path)
        try await viewport(width: width, height: restoreHeight, scale: scale, mobile: mobile)
        await sleep(seconds: 0.2)
    }

    /// Element centre in CSS px after scrolling it to the middle of the viewport.
    func center(_ selector: String) async -> (x: Double, y: Double, w: Double, h: Double)? {
        let js = """
        (function(){var e=document.querySelector(\(jsString(selector)));if(!e)return null;e.scrollIntoView({block:'center'});
        var r=e.getBoundingClientRect();return [r.left+r.width/2,r.top+r.height/2,r.width,r.height,r.left];})()
        """
        guard let a = try? await eval(js) as? [Double], a.count == 5 else { return nil }
        return (a[0], a[1], a[2], a[3])
    }

    func rect(_ selector: String) async -> (left: Double, top: Double, width: Double, height: Double)? {
        let js = "(function(){var e=document.querySelector(\(jsString(selector)));if(!e)return null;var r=e.getBoundingClientRect();return [r.left,r.top,r.width,r.height];})()"
        guard let a = try? await eval(js) as? [Double], a.count == 4 else { return nil }
        return (a[0], a[1], a[2], a[3])
    }

    func touch(_ type: String, _ x: Double, _ y: Double) async throws {
        let points: [[String: Any]] = type == "touchEnd" || type == "touchCancel" ? [] : [["x": x, "y": y, "id": 1, "radiusX": 4, "radiusY": 4, "force": 1]]
        try await send("Input.dispatchTouchEvent", ["type": type, "touchPoints": points])
    }

    func tap(_ x: Double, _ y: Double) async throws {
        try await touch("touchStart", x, y)
        try await touch("touchEnd", x, y)
    }

    func insertText(_ text: String) async throws {
        try await send("Input.insertText", ["text": text])
    }

    func close() {
        ws?.cancel(with: .goingAway, reason: nil)
        ws = nil
        for (_, c) in pending { c.resume(throwing: CDPError(description: "closed")) }
        pending.removeAll()
        if process.isRunning { process.terminate() }
        ChromeRegistry.remove(process.processIdentifier)
        let p = process
        DispatchQueue.global().async {
            p.waitUntilExit()
        }
        // Give Chrome a moment to exit, then remove the throwaway profile.
        let dir = profileDir
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) {
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
            try? FileManager.default.removeItem(at: dir)
        }
    }
}

func jsString(_ s: String) -> String {
    let data = try! JSONSerialization.data(withJSONObject: [s])
    let arr = String(decoding: data, as: UTF8.self)
    return String(arr.dropFirst().dropLast())
}

/// Chrome processes this probe started, so a watchdog or early exit can always kill them.
enum ChromeRegistry {
    private static let box = NSLock()
    nonisolated(unsafe) private static var pids: Set<pid_t> = []
    static func add(_ p: pid_t) { box.lock(); pids.insert(p); box.unlock() }
    static func remove(_ p: pid_t) { box.lock(); pids.remove(p); box.unlock() }
    static func killAll() {
        box.lock(); let all = pids; pids.removeAll(); box.unlock()
        for p in all { kill(p, SIGKILL) }
    }
}
