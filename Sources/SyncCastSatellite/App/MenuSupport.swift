import AppKit

/// Closure-backed menu item.
final class ActionMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, symbol: String? = nil, key: String = "", modifiers: NSEvent.ModifierFlags = .command,
         handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: key)
        target = self
        keyEquivalentModifierMask = modifiers
        if let symbol { image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("not used") }

    @objc private func fire() { handler() }
}

enum MenuDump {
    /// Text tree of a menu (snapshot verification).
    static func dump(_ menu: NSMenu, indent: Int = 0) -> String {
        var lines: [String] = []
        let pad = String(repeating: "    ", count: indent)
        for item in menu.items {
            if item.isSeparatorItem { lines.append(pad + "──────────"); continue }
            if item.isSectionHeader { lines.append(pad + "[\(item.title)]"); continue }
            var line = pad
            line += item.state == .on ? "✓ " : (item.state == .mixed ? "– " : "  ")
            if let view = item.view {
                line += "⟦custom view \(Int(view.frame.width))×\(Int(view.frame.height))⟧ \(item.title)"
            } else {
                line += item.title
            }
            if !item.keyEquivalent.isEmpty {
                var mods = ""
                if item.keyEquivalentModifierMask.contains(.control) { mods += "⌃" }
                if item.keyEquivalentModifierMask.contains(.option) { mods += "⌥" }
                if item.keyEquivalentModifierMask.contains(.shift) { mods += "⇧" }
                if item.keyEquivalentModifierMask.contains(.command) { mods += "⌘" }
                line += "    \(mods)\(item.keyEquivalent.uppercased())"
            }
            if !item.isEnabled { line += "    (disabled)" }
            if item.submenu != nil { line += "  ▸" }
            lines.append(line)
            if let sub = item.submenu { lines.append(dump(sub, indent: indent + 1)) }
        }
        return lines.joined(separator: "\n")
    }
}
