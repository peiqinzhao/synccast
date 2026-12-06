import AppKit
import SyncCastCore

/// Builds the output-device menu (popup under the Output card, status-item submenu).
@MainActor
enum OutputMenuBuilder {
    static func populate(_ menu: NSMenu, model: SatelliteModel) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        let selection = model.settings.output
        let defaultDevice = model.output.devices.first(where: \.isDefaultOutput)
        let system = ActionMenuItem("System Default", symbol: "speaker.wave.2") { [weak model] in model?.selectOutput(.systemDefault) }
        if let d = defaultDevice {
            system.title = "System Default (\(d.name))"
        }
        system.state = selection == .systemDefault ? .on : .off
        system.toolTip = "Follows the output chosen in System Settings › Sound"
        menu.addItem(system)
        menu.addItem(.separator())
        let devices = model.pickerDevices
        if devices.isEmpty {
            let none = NSMenuItem(title: "No Output Devices", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        }
        for device in devices {
            let item = ActionMenuItem(device.name, symbol: device.symbolName) { [weak model] in
                model?.selectOutput(.device(uid: device.uid, name: device.name))
            }
            item.state = selection.uid == device.uid ? .on : .off
            var detail = device.transport.displayName
            if let reason = model.output.failureReason(for: device.uid) { detail += " — \(device.name) \(reason)" }
            item.toolTip = detail
            menu.addItem(item)
        }
        // A chosen device that is currently unplugged stays visible (unchecked items can't be).
        if case .device(let uid, let name) = selection, !devices.contains(where: { $0.uid == uid }) {
            let gone = NSMenuItem(title: "\(name) (disconnected)", action: nil, keyEquivalent: "")
            gone.state = .on
            gone.isEnabled = false
            menu.addItem(gone)
        }
    }
}

/// Menu-bar extra: state at a glance (glyph), and the essentials in its menu.
@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    private let item: NSStatusItem
    private unowned let app: AppDelegate
    private let menu = NSMenu()

    init(app: AppDelegate) {
        self.app = app
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()
        menu.delegate = self
        item.menu = menu
        update()
    }

    func update() {
        guard let model = app.model else { return }
        let state: SatelliteGlyph.State
        if !model.problems.filter({ $0.severity == .danger }).isEmpty {
            state = .problem
        } else if model.session != nil {
            state = .receiving
        } else {
            state = .idle
        }
        item.button?.image = SatelliteGlyph.statusImage(state)
        let summary = Self.headline(model)
        item.button?.toolTip = "SyncCast Satellite — \(summary)"
        item.button?.setAccessibilityLabel("SyncCast Satellite, \(summary)")
    }

    func remove() { NSStatusBar.system.removeStatusItem(item) }

    func menuNeedsUpdate(_ menu: NSMenu) { Self.populate(menu, app: app) }

    static func headline(_ model: SatelliteModel) -> String {
        if let p = model.problems.first(where: { $0.severity == .danger }) { return p.title }
        if let s = model.session {
            switch model.playback {
            case .paused: return "Paused — \(s.senderName)"
            default: return "Receiving from \(s.senderName)"
            }
        }
        switch model.receiverPhase {
        case .starting, .stopped: return "Starting…"
        case .failed(let why): return why
        case .running: return "Waiting for a sender"
        }
    }

    static func populate(_ menu: NSMenu, app: AppDelegate) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        guard let model = app.model else { return }

        let header = NSMenuItem(title: headline(model), action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        if model.session != nil, model.track.hasText {
            let title = model.track.title ?? "Unknown title"
            let line = model.track.artist.map { "\(title) — \($0)" } ?? title
            let track = NSMenuItem(title: line, action: nil, keyEquivalent: "")
            track.isEnabled = false
            track.image = NSImage(systemSymbolName: "music.note", accessibilityDescription: nil)
            menu.addItem(track)
        } else if model.session == nil, model.receiverPhase == .running {
            let name = NSMenuItem(title: "Visible as “\(model.advertisedName)”", action: nil, keyEquivalent: "")
            name.isEnabled = false
            menu.addItem(name)
        }
        menu.addItem(.separator())

        menu.addItem(.sectionHeader(title: "Volume"))
        let volumeItem = NSMenuItem()
        volumeItem.view = VolumeMenuView(model: model)
        menu.addItem(volumeItem)

        let outputItem = NSMenuItem(title: "Output", action: nil, keyEquivalent: "")
        outputItem.image = NSImage(systemSymbolName: "hifispeaker", accessibilityDescription: nil)
        let outputMenu = NSMenu(title: "Output")
        OutputMenuBuilder.populate(outputMenu, model: model)
        outputItem.submenu = outputMenu
        if let d = model.outputStatus.device { outputItem.title = "Output: \(d.name)" }
        menu.addItem(outputItem)
        menu.addItem(.separator())

        menu.addItem(ActionMenuItem("Open SyncCast Satellite") { [weak app] in app?.showMainWindow() })
        menu.addItem(ActionMenuItem("Diagnostics…") { [weak app] in app?.showDiagnostics() })
        menu.addItem(ActionMenuItem("Settings…") { [weak app] in app?.showSettings() })
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem("Quit SyncCast Satellite") { NSApp.terminate(nil) })
    }
}

/// Slider row inside the status menu.
@MainActor
final class VolumeMenuView: NSView {
    private weak var model: SatelliteModel?
    private let slider = NSSlider()
    private let low = NSImageView()
    private let high = NSImageView()

    init(model: SatelliteModel) {
        self.model = model
        super.init(frame: NSRect(x: 0, y: 0, width: 240, height: 28))
        low.image = NSImage(systemSymbolName: "speaker.fill", accessibilityDescription: nil)
        high.image = NSImage(systemSymbolName: "speaker.wave.3.fill", accessibilityDescription: nil)
        for v in [low, high] {
            v.contentTintColor = .secondaryLabelColor
            v.symbolConfiguration = .init(pointSize: 10, weight: .regular)
        }
        slider.minValue = 0
        slider.maxValue = 1
        slider.doubleValue = Double(model.volume)
        slider.isContinuous = true
        slider.controlSize = .small
        slider.target = self
        slider.action = #selector(changed(_:))
        slider.setAccessibilityLabel("Volume")
        for v in [low, slider, high] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            low.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            low.centerYAnchor.constraint(equalTo: centerYAnchor),
            slider.leadingAnchor.constraint(equalTo: low.trailingAnchor, constant: 6),
            slider.centerYAnchor.constraint(equalTo: centerYAnchor),
            high.leadingAnchor.constraint(equalTo: slider.trailingAnchor, constant: 6),
            high.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            high.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    @objc private func changed(_ sender: NSSlider) {
        guard let model else { return }
        let ending = NSApp.currentEvent?.type == .leftMouseUp
        model.setVolumeAdjusting(!ending)
        model.setVolume(Float(sender.doubleValue))
    }
}
