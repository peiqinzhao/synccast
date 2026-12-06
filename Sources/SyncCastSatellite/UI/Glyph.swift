import AppKit

/// The Satellite mark for the menu bar (same geometry as the app icon in
/// Resources/Icons/make-icons.swift: a speaker cone — ring + dot — receiving three arcs).
enum SatelliteGlyph {
    enum State { case idle, receiving, problem }

    /// 18 pt template image. idle: arcs faint; receiving: arcs solid; problem: cone replaced by
    /// an exclamation badge.
    static func statusImage(_ state: State) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            draw(in: ctx, rect: rect.insetBy(dx: 0.5, dy: 1), state: state, color: NSColor.black.cgColor)
            return true
        }
        image.isTemplate = true
        return image
    }

    /// Draws the mark aspect-fit into `rect` (y up).
    static func draw(in ctx: CGContext, rect: CGRect, state: State, color: CGColor) {
        let box = CGRect(x: 284, y: 114, width: 528, height: 796)
        let scale = min(rect.width / box.width, rect.height / box.height)
        ctx.saveGState()
        ctx.translateBy(x: rect.midX - box.midX * scale, y: rect.midY - box.midY * scale)
        ctx.scaleBy(x: scale, y: scale)
        ctx.setStrokeColor(color)
        ctx.setFillColor(color)
        let c = CGPoint(x: 682, y: 512)
        // Thicker strokes than the icon: the glyph is drawn at ~16 px.
        let arcWidth: CGFloat = 62
        ctx.setLineCap(.round)
        for (i, r) in ([195, 290, 385] as [CGFloat]).enumerated() {
            let half = acos(min(112 / r, 1))
            ctx.saveGState()
            if state != .receiving { ctx.setAlpha(i == 0 ? 0.55 : 0.32) }
            ctx.setLineWidth(arcWidth)
            ctx.addArc(center: c, radius: r, startAngle: .pi - half, endAngle: .pi + half, clockwise: false)
            ctx.strokePath()
            ctx.restoreGState()
        }
        if state == .problem {
            // Filled disc with an exclamation mark knocked out.
            let d: CGFloat = 230
            ctx.fillEllipse(in: CGRect(x: c.x - d / 2, y: c.y - d / 2, width: d, height: d))
            ctx.setBlendMode(.clear)
            ctx.fill(CGRect(x: c.x - 17, y: c.y - 10, width: 34, height: 82))
            ctx.fillEllipse(in: CGRect(x: c.x - 19, y: c.y - 66, width: 38, height: 38))
            ctx.setBlendMode(.normal)
        } else {
            ctx.setLineWidth(46)
            ctx.strokeEllipse(in: CGRect(x: c.x - 100, y: c.y - 100, width: 200, height: 200))
            ctx.fillEllipse(in: CGRect(x: c.x - 46, y: c.y - 46, width: 92, height: 92))
        }
        ctx.restoreGState()
    }
}
