import AppKit
import SyncCastCore

/// The menu bar. Source and Speakers menus are rebuilt each time they open (and before key
/// equivalents are matched), so they always reflect the current model.
@MainActor
final class MainMenuController: NSObject, NSMenuDelegate {
    private unowned let app: AppDelegate
    private let sourceMenu = NSMenu(title: "Source")
    private let speakersMenu = NSMenu(title: "Speakers")

    init(app: AppDelegate) {
        self.app = app
        super.init()
    }

    func build() -> NSMenu {
        let main = NSMenu()

        // SyncCast
        let appMenu = NSMenu(title: "SyncCast")
        appMenu.addItem(ActionMenuItem("About SyncCast") { [weak app] in app?.showAbout() })
        appMenu.addItem(.separator())
        appMenu.addItem(ActionMenuItem("Settings…", key: ",") { [weak app] in app?.showSettings() })
        appMenu.addItem(.separator())
        let services = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        services.submenu = NSMenu(title: "Services")
        NSApp.servicesMenu = services.submenu
        appMenu.addItem(services)
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "Hide SyncCast", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"))
        let hideOthers = NSMenuItem(title: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthers)
        appMenu.addItem(NSMenuItem(title: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: ""))
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "Quit SyncCast", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        add(appMenu, to: main)

        // Edit (text fields: sync trim)
        let edit = NSMenu(title: "Edit")
        edit.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        let redo = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(redo)
        edit.addItem(.separator())
        edit.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        edit.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        edit.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        edit.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        add(edit, to: main)

        sourceMenu.delegate = self
        add(sourceMenu, to: main)
        speakersMenu.delegate = self
        add(speakersMenu, to: main)

        // Window
        let window = NSMenu(title: "Window")
        window.addItem(NSMenuItem(title: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        window.addItem(NSMenuItem(title: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: ""))
        window.addItem(.separator())
        window.addItem(ActionMenuItem("SyncCast", key: "0") { [weak app] in app?.showMainWindow() })
        window.addItem(ActionMenuItem("Effects", key: "e") { [weak app] in app?.showEffects() })
        window.addItem(ActionMenuItem("Advanced Speaker Options", key: "a", modifiers: [.command, .shift]) { [weak app] in app?.showAdvanced() })
        window.addItem(.separator())
        window.addItem(NSMenuItem(title: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: ""))
        add(window, to: main)
        NSApp.windowsMenu = window

        // Help
        let help = NSMenu(title: "Help")
        help.addItem(ActionMenuItem("Show Log File") { NSWorkspace.shared.activateFileViewerSelecting([Log.logFileURL]) })
        help.addItem(ActionMenuItem("Privacy & Security Settings…") { [weak app] in app?.openPrivacySettings(.systemAudio) })
        add(help, to: main)
        NSApp.helpMenu = help

        populateSource()
        populateSpeakers()
        return main
    }

    private func add(_ menu: NSMenu, to main: NSMenu) {
        let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
        item.submenu = menu
        main.addItem(item)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === sourceMenu { populateSource() }
        if menu === speakersMenu { populateSpeakers() }
    }

    func populateSource() {
        app.sourceMenuBuilder.populate(sourceMenu, withShortcuts: true)
    }

    func populateSpeakers() {
        let menu = speakersMenu
        menu.removeAllItems()
        menu.autoenablesItems = false
        guard let model = app.model else { return }
        let visible = model.visibleSpeakers
        if visible.isEmpty {
            let none = NSMenuItem(title: "No Speakers", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        }
        var lastWasLocal: Bool?
        for (index, speaker) in visible.enumerated() {
            if let last = lastWasLocal, last != speaker.isLocal { menu.addItem(.separator()) }
            if lastWasLocal != speaker.isLocal {
                menu.addItem(.sectionHeader(title: speaker.isLocal ? "This Mac" : "Network"))
            }
            lastWasLocal = speaker.isLocal
            let key = index < 9 ? "\(index + 1)" : ""
            let item = ActionMenuItem(speaker.name, symbol: speaker.info.icon.symbolName, key: key) { [weak model, weak speaker] in
                guard let model, let speaker else { return }
                model.toggle(speaker)
            }
            switch speaker.phase {
            case .playing: item.state = .on
            case .connecting, .reconnecting, .waiting: item.state = .mixed
            case .off, .failed, .passwordNeeded, .pairingNeeded: item.state = .off
            }
            if let reason = speaker.failureReason ?? speaker.reconnectReason ?? speaker.info.unsupportedReason { item.toolTip = reason }
            item.isEnabled = speaker.isActivatable && (speaker.isAvailable || speaker.isOn)
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let stopAll = ActionMenuItem("Stop All Speakers", key: ".", modifiers: [.command, .option]) { [weak model] in
            model?.stopAllSpeakers()
        }
        stopAll.isEnabled = model.speakers.contains { $0.isOn }
        menu.addItem(stopAll)
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem("Master Volume Up", key: String(UnicodeScalar(NSUpArrowFunctionKey)!)) { [weak model] in
            guard let e = model?.effects else { return }
            e.masterVolume = min(1, e.masterVolume + 0.05)
        })
        menu.addItem(ActionMenuItem("Master Volume Down", key: String(UnicodeScalar(NSDownArrowFunctionKey)!)) { [weak model] in
            guard let e = model?.effects else { return }
            e.masterVolume = max(0, e.masterVolume - 0.05)
        })
    }

    /// For snapshot verification.
    func dumpMenus() -> String {
        populateSource()
        populateSpeakers()
        guard let main = NSApp.mainMenu else { return "" }
        return main.items.compactMap { item -> String? in
            guard let sub = item.submenu else { return nil }
            return "== \(item.title) ==\n" + SourceMenuBuilder.dump(sub)
        }.joined(separator: "\n\n")
    }
}
