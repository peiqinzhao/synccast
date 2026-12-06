import AppKit
import SyncCastCore

/// NSMenuItem that runs a closure.
final class ActionMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, symbol: String? = nil, image: NSImage? = nil, key: String = "",
         modifiers: NSEvent.ModifierFlags = .command, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: key)
        target = self
        keyEquivalentModifierMask = modifiers
        if let image {
            self.image = image
        } else if let symbol {
            self.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("not used") }

    @objc private func fire() { handler() }
}

/// Builds the source menu (used for the popup under the source button and for the menu bar).
@MainActor
final class SourceMenuBuilder {
    let model: AppModel
    var chooseApplication: () -> Void = {}

    init(model: AppModel) {
        self.model = model
    }

    func populate(_ menu: NSMenu, withShortcuts: Bool) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        let current = model.source?.spec

        menu.addItem(ActionMenuItem("Select Application…", symbol: "folder", key: withShortcuts ? "o" : "") { [weak self] in
            self?.chooseApplication()
        })

        let runningItem = NSMenuItem(title: "Running Applications", action: nil, keyEquivalent: "")
        runningItem.image = NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: nil)
        runningItem.submenu = runningApplicationsMenu(current: current)
        menu.addItem(runningItem)

        let recents = model.recents
        if !recents.isEmpty {
            menu.addItem(.separator())
            menu.addItem(.sectionHeader(title: "Recent Applications"))
            for recent in recents {
                let bundleID: String? = { if case .application(let id) = recent.spec { return id }; return nil }()
                let item = ActionMenuItem(recent.name, image: AppIcons.menuIcon(path: recent.appPath, bundleID: bundleID)) { [weak self] in
                    self?.model.selectSource(recent)
                }
                item.state = recent.spec == current ? .on : .off
                if let bundleID, let host = model.backend.audioHostName(of: bundleID) {
                    if #available(macOS 14.4, *) { item.subtitle = "Runs inside \(host) — everything \(host) plays is included" }
                    item.toolTip = "\(recent.name) runs inside \(host). Capturing it captures everything \(host) plays."
                }
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "System"))
        let systemItem = ActionMenuItem("System-Wide Audio", symbol: "waveform", key: withShortcuts ? "s" : "",
                                        modifiers: [.command, .shift]) { [weak self] in
            self?.model.selectSource(.systemWide)
        }
        systemItem.state = current == .systemWide ? .on : .off
        menu.addItem(systemItem)

        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "Input Devices"))
        let inputs = model.backend.inputDevices()
        if inputs.isEmpty {
            let none = NSMenuItem(title: "No Input Devices", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        }
        for device in inputs {
            let selection = SourceSelection(spec: .inputDevice(uid: device.uid), name: device.name)
            let item = ActionMenuItem(device.name, symbol: "mic") { [weak self] in
                self?.model.selectSource(selection)
            }
            item.state = selection.spec == current ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(.separator())
        let stop = ActionMenuItem("Stop Capturing", symbol: "stop.circle", key: withShortcuts ? "." : "") { [weak self] in
            self?.model.selectSource(nil)
        }
        stop.isEnabled = model.source != nil
        menu.addItem(stop)
    }

    func runningApplicationsMenu(current: SourceSpec?) -> NSMenu {
        let menu = NSMenu(title: "Running Applications")
        menu.autoenablesItems = false
        let ownPrefix = "app.synccast."
        let apps = model.backend.runningApplications()
            .filter { !$0.bundleID.hasPrefix(ownPrefix) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let playing = apps.filter(\.isPlayingAudio)
        let others = apps.filter { !$0.isPlayingAudio }

        func add(_ app: CapturableAppInfo) {
            let selection = SourceSelection(spec: .application(bundleID: app.bundleID), name: app.name, appPath: app.bundleURL?.path)
            let item = ActionMenuItem(app.name, image: AppIcons.menuIcon(path: app.bundleURL?.path, bundleID: app.bundleID)) { [weak self] in
                self?.model.selectSource(selection)
            }
            item.state = selection.spec == current ? .on : .off
            if app.isPlayingAudio {
                item.badge = NSMenuItemBadge(string: "♪ Playing")
                item.toolTip = "\(app.name) is playing audio"
            }
            if let host = app.audioHostName {
                // A web-app shim: its audio cannot be separated from its browser's.
                let note = "Runs inside \(host) — everything \(host) plays is included"
                if #available(macOS 14.4, *) { item.subtitle = note }
                item.toolTip = "\(app.name) runs inside \(host). Capturing it captures everything \(host) plays, including its other windows and tabs."
            }
            menu.addItem(item)
        }

        if apps.isEmpty {
            let none = NSMenuItem(title: "No Applications", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
            return menu
        }
        if !playing.isEmpty {
            menu.addItem(.sectionHeader(title: "Playing Audio"))
            playing.forEach(add)
            if !others.isEmpty {
                menu.addItem(.separator())
                menu.addItem(.sectionHeader(title: "Other Applications"))
            }
        }
        others.forEach(add)
        return menu
    }

    /// Text rendering of a menu tree, for snapshot verification.
    static func dump(_ menu: NSMenu, indent: Int = 0) -> String {
        var lines: [String] = []
        let pad = String(repeating: "    ", count: indent)
        for item in menu.items {
            if item.isSeparatorItem {
                lines.append(pad + "──────────")
                continue
            }
            if item.isSectionHeader {
                lines.append(pad + "[\(item.title)]")
                continue
            }
            var line = pad
            line += item.state == .on ? "✓ " : (item.state == .mixed ? "– " : "  ")
            line += item.image != nil ? "◼︎ " : "  "
            line += item.title
            if let badge = item.badge?.stringValue { line += "  ⟨\(badge)⟩" }
            if !item.keyEquivalent.isEmpty { line += "    " + shortcutString(item) }
            if !item.isEnabled { line += "    (disabled)" }
            if item.submenu != nil { line += "  ▸" }
            lines.append(line)
            if #available(macOS 14.4, *), let subtitle = item.subtitle { lines.append(pad + "      " + subtitle) }
            if let sub = item.submenu { lines.append(dump(sub, indent: indent + 1)) }
        }
        return lines.joined(separator: "\n")
    }

    static func shortcutString(_ item: NSMenuItem) -> String {
        var s = ""
        let m = item.keyEquivalentModifierMask
        if m.contains(.control) { s += "⌃" }
        if m.contains(.option) { s += "⌥" }
        if m.contains(.shift) { s += "⇧" }
        if m.contains(.command) { s += "⌘" }
        switch item.keyEquivalent {
        case String(UnicodeScalar(NSUpArrowFunctionKey)!): s += "↑"
        case String(UnicodeScalar(NSDownArrowFunctionKey)!): s += "↓"
        default: s += item.keyEquivalent.uppercased()
        }
        return s
    }
}
