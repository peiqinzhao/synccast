import ControlKit
import Foundation
import SyncCastCore

/// Loads the web remote from a real in-process server in headless Chrome at phone and tablet sizes,
/// light and dark; drives it with synthesized touch input and checks that toggles/slides reach the
/// delegate and that pushes update the DOM.
@MainActor
enum WebTests {
    static let phone = (w: 390, h: 844, s: 3.0)
    static let tablet = (w: 820, h: 1180, s: 2.0)
    static let iPhoneUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_1 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.1 Mobile/15E148 Safari/604.1"

    static func run(_ t: TestContext, outDir: String) async {
        t.begin("web remote in headless Chrome")
        guard FileManager.default.fileExists(atPath: ChromeSession.chromePath) else {
            t.check(false, "Google Chrome not found"); return
        }
        let out = URL(fileURLWithPath: outDir, isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        func shot(_ name: String) -> String { out.appendingPathComponent(name + ".png").path }

        let storage = ControlCredentialStorage.inMemory()
        let d = DemoDelegate()
        d.animate = false
        var lim = ControlServerLimits()
        lim.pairingFreeAttempts = 5
        guard var server = try? makeServer(d, name: "Studio Mac mini", limits: lim, storage: storage, publishesLevels: true) else { t.check(false, "server"); return }
        let port = server.port!
        server.publishLevels(RemoteLevels(left: 0.55, right: 0.48))
        let base = "http://127.0.0.1:\(port)/"

        let chrome: ChromeSession
        do { chrome = try await ChromeSession.launch(scratch: out.deletingLastPathComponent()) } catch {
            t.check(false, "launch headless Chrome: \(error)"); server.stop(); return
        }
        defer { chrome.close(); server.stop() }

        do {
            try await chrome.send("Emulation.setUserAgentOverride", ["userAgent": iPhoneUA, "platform": "iPhone"])
            try await chrome.viewport(width: phone.w, height: phone.h, scale: phone.s, mobile: true)
            try await chrome.colorScheme("light")

            // ---- Pairing screen
            try await chrome.navigate(base)
            let pairShown = await chrome.waitFor("!document.getElementById('pair').hidden && document.readyState==='complete'")
            t.check(pairShown != nil, "unpaired visit shows the pairing screen")
            t.check(await chrome.evalString("document.querySelector('#pair .sender-name').textContent") == "Studio Mac mini", "pairing screen names the sender")
            await sleep(seconds: 0.3)
            try await chrome.screenshot(shot("phone-pair-light"))
            try await chrome.colorScheme("dark")
            await sleep(seconds: 0.2)
            try await chrome.screenshot(shot("phone-pair-dark"))
            try await chrome.colorScheme("light")

            let wrong = String(format: "%06d", (Int(server.pairingCode)! + 11) % 1_000_000)
            _ = try await chrome.eval("document.getElementById('code').focus()")
            try await chrome.insertText(wrong)
            let errShown = await chrome.waitFor("document.getElementById('pair-error').textContent.length > 0", timeout: 3)
            let errText = await chrome.evalString("document.getElementById('pair-error').textContent")
            t.check(errShown != nil, "wrong code shows an error: \"\(errText)\"")
            await sleep(seconds: 0.45)
            try await chrome.screenshot(shot("phone-pair-error-light"))

            _ = try await chrome.eval("document.getElementById('code').focus()")
            let p0 = HostClock.now()
            try await chrome.insertText(server.pairingCode)
            let mainShown = await chrome.waitFor("!document.getElementById('main').hidden && document.querySelectorAll('.row').length === 11", timeout: 5)
            t.check(mainShown != nil, "right code → main screen with 11 speakers (\(String(format: "%.0f ms", (HostClock.now() - p0) * 1000)))")
            t.check(server.pairedRemotes.contains { $0.name == "iPhone · Safari" }, "page paired as \"\(server.pairedRemotes.last?.name ?? "-")\"")
            t.check(await chrome.evalBool("localStorage.getItem('synccast.remote.token').startsWith('sc1.')"), "token kept in localStorage")
            await sleep(seconds: 0.6)

            // ---- Reconnecting / waiting rows (richer speaker states)
            let reconnectRow = await chrome.evalString("(function(r){return r.dataset.state+'|'+r.querySelector('.status').textContent+'|'+!r.querySelector('.tx').disabled})(document.querySelector('.row[data-id=airpods]'))")
            t.check(reconnectRow.hasPrefix("reconnecting|Reconnecting…") && reconnectRow.hasSuffix("|true"),
                    "reconnecting speaker: own look, \"Reconnecting…\" text, toggle usable (\(reconnectRow))")
            let waitingRow = await chrome.evalString("(function(r){return r.dataset.state+'|'+r.querySelector('.status').textContent+'|'+!r.querySelector('.tx').disabled})(document.querySelector('.row[data-id=den]'))")
            t.check(waitingRow.hasPrefix("waiting|Not available — will connect when it appears") && waitingRow.hasSuffix("|true"),
                    "waiting speaker: own look, explanation, toggle usable to give up (\(waitingRow))")
            let summary = await chrome.evalString("document.getElementById('summary').textContent")
            t.check(summary.contains("1 reconnecting") && summary.contains("1 waiting"), "summary counts them (\(summary))")

            // ---- Main screen screenshots
            try await chrome.screenshot(shot("phone-main-light"))
            try await chrome.fullScreenshot(shot("phone-main-light-full"), width: phone.w, scale: 2, mobile: true, restoreHeight: phone.h)
            try await chrome.viewport(width: phone.w, height: phone.h, scale: phone.s, mobile: true)
            try await chrome.colorScheme("dark")
            await sleep(seconds: 0.3)
            try await chrome.screenshot(shot("phone-main-dark"))
            try await chrome.fullScreenshot(shot("phone-main-dark-full"), width: phone.w, scale: 2, mobile: true, restoreHeight: phone.h)
            try await chrome.viewport(width: tablet.w, height: tablet.h, scale: tablet.s, mobile: true)
            await sleep(seconds: 0.3)
            try await chrome.screenshot(shot("tablet-main-dark"))
            try await chrome.colorScheme("light")
            await sleep(seconds: 0.3)
            try await chrome.screenshot(shot("tablet-main-light"))
            try await chrome.viewport(width: 1180, height: 820, scale: 2, mobile: true)
            await sleep(seconds: 0.3)
            try await chrome.screenshot(shot("tablet-landscape-light"))
            try await chrome.viewport(width: 320, height: 640, scale: 2, mobile: true)
            await sleep(seconds: 0.3)
            try await chrome.screenshot(shot("small-phone-light"))
            let overflow = await chrome.evalBool("document.documentElement.scrollWidth > window.innerWidth + 1")
            t.check(!overflow, "no horizontal overflow at 320 px")
            try await chrome.viewport(width: phone.w, height: phone.h, scale: phone.s, mobile: true)
            await sleep(seconds: 0.3)

            // ---- Interaction: toggle a speaker on
            d.resetPerformed()
            guard let tx = await chrome.center(".row[data-id=display] .tx") else { t.check(false, "find toggle"); return }
            let tap0 = HostClock.now()
            try await chrome.tap(tx.x, tx.y)
            let reached = await waitUntil(timeout: 2) { d.performed.contains(.setSpeakerActive(id: "display", active: true)) }
            let tapToDelegate = HostClock.now() - tap0
            let domOn = await chrome.waitFor("document.querySelector('.row[data-id=display]').dataset.state === 'playing'", timeout: 3, interval: 0.005)
            t.check(reached != nil, "tap on a speaker toggle reached the delegate (\(String(format: "%.0f ms", tapToDelegate * 1000)))")
            t.check(domOn != nil, "row turns to Playing after the push (\(String(format: "%.0f ms", (HostClock.now() - tap0) * 1000)) incl. the fake sink's 250 ms connect)")
            t.measure("web: tap → delegate", String(format: "%.0f ms", tapToDelegate * 1000))

            // ---- Interaction: drag a volume slider
            d.resetPerformed()
            let sliderSel = ".row[data-id=living] .slider"
            guard let sr = await chrome.rect(sliderSel), let sc = await chrome.center(sliderSel) else { t.check(false, "find slider"); return }
            _ = sc
            guard let r2 = await chrome.rect(sliderSel) else { return }
            let pad = 13.0
            func x(for v: Double) -> Double { r2.left + pad + v * (r2.width - 2 * pad) }
            let y = r2.top + r2.height / 2
            let startV = Double(d.speaker("living")!.volume)
            let target = 0.2
            let drag0 = HostClock.now()
            try await chrome.touch("touchStart", x(for: startV), y)
            var sampled: [Double] = []
            let moves = 30
            for i in 1...moves {
                let v = startV + (target - startV) * Double(i) / Double(moves)
                try await chrome.touch("touchMove", x(for: v), y)
                if let dv = await chrome.evalDouble("+document.querySelector('\(sliderSel)').dataset.v") { sampled.append(dv) }
                await sleep(seconds: 0.016)
            }
            try await chrome.touch("touchEnd", x(for: target), y)
            let dragDuration = HostClock.now() - drag0
            let landed = await waitUntil(timeout: 2) { abs(Double(d.speaker("living")!.volume) - target) < 0.02 }
            await sleep(seconds: 0.5)
            let volCmds = d.performed.filter { if case .setSpeakerVolume("living", _) = $0 { return true }; return false }.count
            var mono = true
            for i in 1..<max(1, sampled.count) where sampled[i] > sampled[i - 1] + 0.0005 { mono = false }
            t.check(landed != nil, "drag ended at \(String(format: "%.3f", d.speaker("living")!.volume)) on the sender (target \(target))")
            t.check(mono && sampled.count >= moves - 2, "slider moved smoothly with the finger, no jump back from echoes (\(sampled.count) samples)")
            let domFinal = await chrome.evalDouble("+document.querySelector('\(sliderSel)').dataset.v") ?? -1
            t.check(abs(domFinal - Double(d.speaker("living")!.volume)) < 0.002, "slider rests at the sender's value after release")
            let budget = Int(dragDuration / 0.07) + 2
            t.check(volCmds <= budget && volCmds < moves, "drag of \(moves) moves in \(String(format: "%.2f s", dragDuration)) → \(volCmds) commands (page sends ≤ 1 per 70 ms: budget \(budget))")
            t.measure("web: 30-step touch drag", String(format: "%d moves over %.2f s → %d delegate calls; slider monotonic: %@", moves, dragDuration, volCmds, mono ? "yes" : "no"))
            _ = sr

            // ---- Vertical scroll over a slider must not change the volume
            d.resetPerformed()
            guard let r3 = await chrome.rect(".row[data-id=kitchen] .slider") else { return }
            let vx = r3.left + r3.width * 0.8, vy = r3.top + r3.height / 2
            try await chrome.touch("touchStart", vx, vy)
            for i in 1...10 { try await chrome.touch("touchMove", vx + 1, vy - Double(i) * 8) }
            try await chrome.touch("touchEnd", vx + 1, vy - 80)
            await sleep(seconds: 0.4)
            t.check(!d.performed.contains { if case .setSpeakerVolume("kitchen", _) = $0 { return true }; return false },
                    "vertical swipe across a slider scrolls instead of changing volume")

            // ---- Master slider tap-to-jump
            d.resetPerformed()
            guard let m = await chrome.rect("#master") else { return }
            let mx = m.left + 15 + 0.75 * (m.width - 30)
            try await chrome.tap(mx, m.top + m.height / 2)
            let mOK = await waitUntil(timeout: 2) { abs(Double(d.state.masterVolume) - 0.75) < 0.02 }
            t.check(mOK != nil, "tap on the master slider jumps to 75 % (sender: \(String(format: "%.3f", d.state.masterVolume)))")
            let label = await chrome.evalString("document.getElementById('master-value').textContent")
            t.check(label == "75%" || label == "74%" || label == "76%", "master label shows \(label)")

            // ---- Sender-side push → DOM
            var pushLat: [Double] = []
            for i in 0..<10 {
                let name = "Playlist \(i)"
                let t0 = HostClock.now()
                d.state.sourceName = name
                server.stateDidChange()
                if await chrome.waitFor("document.getElementById('src-name').textContent === \(jsString(name))", timeout: 2, interval: 0.002) != nil {
                    pushLat.append(HostClock.now() - t0)
                }
                await sleep(seconds: 0.08)
            }
            t.check(pushLat.count == 10, "sender changes appear in the page")
            t.measure("web: sender change → DOM updated (incl. CDP polling)", Stats(pushLat).summaryMS)
            if let i = d.index("kitchen") {
                d.state.speakers[i].state = .failed
                d.state.speakers[i].isActive = false
                d.state.speakers[i].failure = "The password was not accepted."
            }
            d.state.sourceName = "Music"
            server.stateDidChange()
            let failedShown = await chrome.waitFor("document.querySelector('.row[data-id=kitchen]').dataset.state === 'failed' && document.querySelector('.row[data-id=kitchen] .status').textContent.includes('password')")
            t.check(failedShown != nil, "failure state and text are shown on the row")

            // ---- Menu sheet
            guard let mb = await chrome.center("#menu-btn") else { return }
            try await chrome.tap(mb.x, mb.y)
            _ = await chrome.waitFor("!document.getElementById('menu').hidden", timeout: 2)
            await sleep(seconds: 0.35)
            try await chrome.screenshot(shot("phone-menu-light"))
            if let close = await chrome.center("#menu-close") { try await chrome.tap(close.x, close.y) }
            _ = await chrome.waitFor("document.getElementById('menu').hidden", timeout: 2)

            // ---- Sender goes away → banner → offline sheet → automatic recovery
            server.stop()
            let bannerAt = await chrome.waitFor("!document.getElementById('banner').hidden", timeout: 4)
            t.check(bannerAt != nil, "\"Reconnecting…\" banner after the sender stops (\(String(format: "%.0f ms", (bannerAt ?? 0) * 1000)))")
            try await chrome.screenshot(shot("phone-reconnecting-light"))
            let offlineAt = await chrome.waitFor("!document.getElementById('offline').hidden", timeout: 8)
            t.check(offlineAt != nil, "\"Can’t reach\" sheet once the sender stays away")
            await sleep(seconds: 0.3)
            try await chrome.screenshot(shot("phone-offline-light"))
            try await chrome.colorScheme("dark")
            await sleep(seconds: 0.2)
            try await chrome.screenshot(shot("phone-offline-dark"))
            try await chrome.colorScheme("light")
            let disabled = await chrome.evalBool("document.getElementById('main').classList.contains('stale')")
            t.check(disabled, "controls are dimmed and disabled while disconnected")

            let r0 = HostClock.now()
            guard let s2 = try? makeServer(d, name: "Studio Mac mini", limits: lim, storage: storage, port: port, publishesLevels: true) else { t.check(false, "restart"); return }
            server = s2
            let recovered = await chrome.waitFor("document.getElementById('offline').hidden && !document.getElementById('main').classList.contains('stale')", timeout: 15)
            t.check(recovered != nil, "page recovers by itself when the sender returns (\(String(format: "%.1f s", HostClock.now() - r0)))")
            t.measure("web: sender back → page live again", String(format: "%.1f s (backoff ≤ 8 s)", HostClock.now() - r0))
            await sleep(seconds: 0.3)

            // ---- Revocation → back to pairing
            server.revokeAllRemotes()
            let unpaired = await chrome.waitFor("!document.getElementById('pair').hidden", timeout: 5)
            t.check(unpaired != nil, "revoking all remotes sends the page back to pairing")
            t.check(await chrome.evalString("document.getElementById('pair-error').textContent").contains("no longer paired"), "with an explanation")
            await sleep(seconds: 0.3)
            try await chrome.screenshot(shot("phone-unpaired-light"))

            // ---- QR ticket flow (fresh storage)
            _ = try await chrome.eval("localStorage.clear()")
            guard let tk = ticket(of: server.webRemoteURL) else { t.check(false, "ticket"); return }
            try await chrome.navigate("about:blank")
            await sleep(seconds: 0.2)
            let q0 = HostClock.now()
            try await chrome.navigate(base + "#t=" + tk)
            let viaTicket = await chrome.waitFor("!document.getElementById('main').hidden && document.querySelectorAll('.row').length === 11", timeout: 6)
            t.check(viaTicket != nil, "QR link (#t=ticket) pairs without typing (\(String(format: "%.0f ms", (HostClock.now() - q0) * 1000)))")
            t.check(await chrome.evalString("location.hash") == "", "ticket removed from the address bar after use")

            // ---- Forget via menu
            print("  … forget via menu")
            let before = server.pairedRemotes.count
            print("  … paired before: \(before)")
            if let mb2 = await chrome.center("#menu-btn") { try await chrome.tap(mb2.x, mb2.y) }
            print("  … menu tapped")
            _ = await chrome.waitFor("!document.getElementById('menu').hidden", timeout: 2)
            if let un = await chrome.center("#unpair-btn") { try await chrome.tap(un.x, un.y) }
            print("  … forget tapped")
            let forgot = await chrome.waitFor("!document.getElementById('pair').hidden", timeout: 3)
            _ = await waitUntil(timeout: 2) { server.pairedRemotes.count < before }
            t.check(forgot != nil && server.pairedRemotes.count == before - 1, "\"Forget This Mac\" unpairs on the sender too")
            try await chrome.colorScheme("dark")
            await sleep(seconds: 0.3)
            try await chrome.screenshot(shot("phone-pair-after-forget-dark"))

            // ---- Re-pair via a fresh QR ticket for the sleep/wake test
            guard let tk2 = ticket(of: server.webRemoteURL) else { return }
            try await chrome.navigate("about:blank")
            await sleep(seconds: 0.2)
            try await chrome.navigate(base + "#t=" + tk2)
            _ = await chrome.waitFor("!document.getElementById('main').hidden && document.querySelectorAll('.row').length === 11", timeout: 6)

            // ---- Frozen page (phone asleep) while the sender restarts
            let frozen = (try? await chrome.send("Page.setWebLifecycleState", ["state": "frozen"])) != nil
            if frozen {
                server.stop()
                await sleep(seconds: 0.5)
                guard let s3 = try? makeServer(d, name: "Studio Mac mini", limits: lim, storage: storage, port: port) else { return }
                server = s3
                d.state.sourceName = "After wake"
                await sleep(seconds: 1.0)
                let w0 = HostClock.now()
                try await chrome.send("Page.setWebLifecycleState", ["state": "active"])
                let woke = await chrome.waitFor("document.getElementById('src-name').textContent === 'After wake' && document.getElementById('offline').hidden", timeout: 15)
                t.check(woke != nil, "after a freeze (sleep) across a sender restart the page reconnects (\(String(format: "%.1f s", HostClock.now() - w0)))")
            } else {
                t.measure("web: lifecycle freeze", "Page.setWebLifecycleState unavailable in this Chrome; skipped")
            }

        } catch {
            t.check(false, "CDP step failed: \(error)")
        }

        let errors = chrome.consoleErrors.filter { !$0.contains("401") }
        t.check(errors.isEmpty, "no JS exceptions / CSP violations (\(errors.count))\(errors.isEmpty ? "" : ": " + errors.prefix(5).joined(separator: " | "))")
        print("  screenshots: \(out.path)")
    }
}

extension DemoDelegate {
    func resetPerformed() { clearPerformed() }
}
