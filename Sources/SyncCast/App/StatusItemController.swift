import AppKit

/// Menu-bar extra: current source, speaker toggles, and quick access to the windows.
@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    private let item: NSStatusItem
    private unowned let app: AppDelegate
    private let menu = NSMenu()

    init(app: AppDelegate) {
        self.app = app
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()
        item.button?.toolTip = "SyncCast"
        menu.delegate = self
        item.menu = menu
        setActive(false)
    }

    func setActive(_ active: Bool) {
        item.button?.image = BrandGlyph.statusImage(active: active)
        item.button?.setAccessibilityLabel(active ? "SyncCast — playing" : "SyncCast")
    }

    func remove() {
        NSStatusBar.system.removeStatusItem(item)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        Self.populate(menu, app: app)
    }

    static func populate(_ menu: NSMenu, app: AppDelegate) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        guard let model = app.model else { return }

        let header = NSMenuItem(title: model.source.map { "Sending \($0.name)" } ?? "No source selected", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        let sourceItem = NSMenuItem(title: "Source", action: nil, keyEquivalent: "")
        let sourceMenu = NSMenu(title: "Source")
        app.sourceMenuBuilder.populate(sourceMenu, withShortcuts: false)
        sourceItem.submenu = sourceMenu
        menu.addItem(sourceItem)
        menu.addItem(.separator())

        for speaker in model.visibleSpeakers {
            let item = ActionMenuItem(speaker.name, symbol: speaker.info.icon.symbolName) { [weak model, weak speaker] in
                guard let model, let speaker else { return }
                model.toggle(speaker)
            }
            switch speaker.phase {
            case .playing: item.state = .on
            case .connecting, .reconnecting, .waiting: item.state = .mixed
            default: item.state = .off
            }
            if let reason = speaker.failureReason ?? speaker.reconnectReason ?? speaker.info.unsupportedReason { item.toolTip = reason }
            item.isEnabled = speaker.isActivatable && (speaker.isAvailable || speaker.isOn)
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem("Open SyncCast") { [weak app] in app?.showMainWindow() })
        menu.addItem(ActionMenuItem("Effects…") { [weak app] in app?.showEffects() })
        menu.addItem(ActionMenuItem("Settings…") { [weak app] in app?.showSettings() })
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem("Quit SyncCast") { NSApp.terminate(nil) })
    }
}

/// The SyncCast mark (same geometry as the app icon, see Resources/Icons/make-icons.swift): a
/// source dot casting three arcs whose ends all meet one vertical line.
enum BrandGlyph {
    static func statusImage(active: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            draw(in: ctx, rect: rect.insetBy(dx: 1, dy: 1), color: NSColor.black.cgColor, hollowDot: !active, weight: 1.25)
            return true
        }
        image.isTemplate = true
        return image
    }

    /// Draws the mark aspect-fit into `rect` (y up). `weight` scales the stroke for tiny sizes.
    static func draw(in ctx: CGContext, rect: CGRect, color: CGColor, hollowDot: Bool = false, weight: CGFloat = 1) {
        // Icon-space geometry (1024 canvas) and the mark's bounding box in it.
        let box = CGRect(x: 280, y: 152, width: 434, height: 720)
        let scale = min(rect.width / box.width, rect.height / box.height)
        ctx.saveGState()
        ctx.translateBy(x: rect.midX - box.midX * scale, y: rect.midY - box.midY * scale)
        ctx.scaleBy(x: scale, y: scale)
        ctx.setStrokeColor(color)
        ctx.setFillColor(color)
        let c = CGPoint(x: 345, y: 512)
        if hollowDot {
            ctx.setLineWidth(34 * weight)
            ctx.strokeEllipse(in: CGRect(x: c.x - 48, y: c.y - 48, width: 96, height: 96))
        } else {
            ctx.fillEllipse(in: CGRect(x: c.x - 62, y: c.y - 62, width: 124, height: 124))
        }
        ctx.setLineWidth(50 * weight)
        ctx.setLineCap(.round)
        for r in [150, 245, 340] as [CGFloat] {
            let half = acos(min(72 / r, 1))
            ctx.addArc(center: c, radius: r, startAngle: -half, endAngle: half, clockwise: false)
            ctx.strokePath()
        }
        ctx.restoreGState()
    }
}
