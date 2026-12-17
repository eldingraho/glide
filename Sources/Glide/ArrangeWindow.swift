import AppKit

final class ArrangeWindowController: NSWindowController, NSWindowDelegate {
    private let ctl: Controller
    private let canvas = ArrangeView()
    private let note = NSTextField(wrappingLabelWithString: "")
    private let place = NSSegmentedControl(labels: ["Left", "Above", "Right", "Below"], trackingMode: .momentary,
                                           target: nil, action: nil)
    private let alignVisually = NSButton(title: "Align Visually", target: nil, action: nil)
    private let forget = NSButton(title: "Forget Arrangement", target: nil, action: nil)
    private var timer: Timer?

    init(controller: Controller) {
        ctl = controller
        let w = NSWindow.makeContentWindow(title: "Arrange Displays", size: NSSize(width: 720, height: 500),
                                           styleMask: [.titled, .closable, .miniaturizable, .resizable])
        w.minSize = NSSize(width: 580, height: 360)
        super.init(window: w)
        w.delegate = self

        canvas.onDrop = { [weak self] o in self?.ctl.arrange(o) }
        note.textColor = .secondaryLabelColor
        place.target = self
        place.action = #selector(placeSide)
        alignVisually.target = self
        alignVisually.action = #selector(startVisualAlign)
        alignVisually.bezelStyle = .rounded
        alignVisually.bezelColor = .controlAccentColor
        alignVisually.image = NSImage(systemSymbolName: "scope", accessibilityDescription: "Align Visually")
        alignVisually.imagePosition = .imageLeading
        forget.target = self
        forget.action = #selector(forgetArrangement)
        forget.bezelStyle = .rounded
        let placeLabel = NSTextField(labelWithString: "Put it:")
        placeLabel.textColor = .secondaryLabelColor
        let bar = NSStackView.row([placeLabel, place, NSView(), alignVisually, forget], spacing: 8)
        canvas.setContentHuggingPriority(.defaultLow, for: .vertical)
        w.setPinnedContent(.windowColumn([note, canvas, bar]), fullWidth: [canvas, bar, note])
    }

    required init?(coder: NSCoder) { fatalError("unused") }

    func show() {
        refresh()
        present()
        if timer == nil {
            let t = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.refresh() }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
    }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        timer = nil
        canvas.cancelInteraction()
    }

    private func refresh() {
        let a = ctl.arrangement
        let peerName = ctl.link.peerName ?? "the other Mac"
        canvas.update(a, peerName: ctl.link.peerName ?? "Other Mac",
                      cursor: ctl.isControllingRemote ? nil : CGEvent(source: nil)?.location)
        let known = !a.peer.isEmpty
        let connected = ctl.link.isConnected
        place.isEnabled = known
        alignVisually.isEnabled = known && connected && Settings.shared.enabled && !ctl.isAligning
        if known && connected && !ctl.link.peerSupportsVisualAlign {
            alignVisually.toolTip = "Update Glide on \(peerName) to show the alignment crosshair on both Macs"
        } else {
            alignVisually.toolTip = "Line up your displays directly on screen with a guide line"
        }
        forget.isEnabled = a.layout.offset != nil
        let text: String
        if !known {
            text = connected ? "Waiting for \(peerName) to describe its displays…"
                : "Not connected. Once the other Mac connects, its displays appear here."
        } else if a.layout.offset == nil {
            text = "Not arranged yet. Click Align Visually to line up your screens, drag \(peerName) to where it sits on your desk, or push the cursor through any outer edge."
        } else {
            text = "Drag \(peerName) or click Align Visually to match your desk. The cursor crosses at the green edges"
                + (connected ? "." : " (not connected — showing the last arrangement).")
        }
        if note.stringValue != text { note.stringValue = text }
    }

    @objc private func placeSide() {
        let sides: [Side] = [.left, .top, .right, .bottom]
        let a = ctl.arrangement
        guard place.selectedSegment >= 0, let o = a.layout.placed(on: sides[place.selectedSegment]) else { return }
        ctl.arrange(o)
    }

    @objc private func startVisualAlign() { ctl.startVisualAlign() }

    @objc private func forgetArrangement() { ctl.arrange(nil) }
}

struct ArrangeSnapPreview {
    let offset: CGPoint
    let edges: [(CGPoint, CGPoint)]

    static func compute(layout: Layout, dragOffset: CGPoint) -> ArrangeSnapPreview? {
        guard let snapped = layout.snapped(dragOffset) else { return nil }
        var previewLayout = layout
        previewLayout.offset = snapped
        return ArrangeSnapPreview(offset: snapped, edges: previewLayout.linkEdges())
    }
}

struct ArrangeDropAnimation {
    static let duration: Double = 0.25

    private var x: Spring
    private var y: Spring

    init(from: CGPoint, to: CGPoint, reduceMotion: Bool = false) {
        var sx = Spring(value: Double(from.x), attack: Self.duration, release: Self.duration)
        var sy = Spring(value: Double(from.y), attack: Self.duration, release: Self.duration)
        sx.target = Double(to.x)
        sy.target = Double(to.y)
        if reduceMotion {
            sx.snap()
            sy.snap()
        }
        x = sx
        y = sy
    }

    var current: CGPoint { CGPoint(x: x.value, y: y.value) }
    var target: CGPoint { CGPoint(x: x.target, y: y.target) }
    var isSettled: Bool { x.isSettled && y.isSettled }

    @discardableResult
    mutating func step(_ dt: Double) -> Bool {
        x.step(dt)
        y.step(dt)
        return !isSettled
    }

    mutating func retarget(to newTarget: CGPoint, reduceMotion: Bool = false) {
        x.target = Double(newTarget.x)
        y.target = Double(newTarget.y)
        if reduceMotion { snap() }
    }

    mutating func snap() {
        x.snap()
        y.snap()
    }
}

/// Visual style for crossing edges in Arrange Displays. When the system accent is green,
/// `NSColor.systemGreen` blends into the accent-tinted peer display, so we darken the stroke
/// and draw a contrasting 1 px halo underneath.
struct ArrangeEdgeStyle: Equatable {
    var stroke: NSColor
    var outline: NSColor?

    static func isGreenAccent(_ accent: NSColor) -> Bool {
        guard let rgb = accent.usingColorSpace(.sRGB) else { return false }
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        rgb.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        return s >= 0.2 && h >= 0.22 && h <= 0.45
    }

    static func forAccent(_ accent: NSColor) -> ArrangeEdgeStyle {
        guard isGreenAccent(accent) else {
            return ArrangeEdgeStyle(stroke: .systemGreen, outline: nil)
        }
        let base = NSColor.systemGreen.usingColorSpace(.sRGB) ?? .systemGreen
        let darkGreen = base.blended(withFraction: 0.35, of: .black) ?? base
        return ArrangeEdgeStyle(stroke: darkGreen, outline: NSColor.windowBackgroundColor.withAlphaComponent(0.9))
    }
}

final class ArrangeView: NSView {
    var onDrop: ((CGPoint) -> Void)?

    private let localHostName = Host.current().localizedName ?? "This Mac"
    private var arrangement: Controller.Arrangement?
    private var peerName = "Other Mac"
    private var cursor: CGPoint?
    private var drag: (startMouse: CGPoint, startOffset: CGPoint, offset: CGPoint)?
    private var dropAnim: ArrangeDropAnimation?
    private var driver: SpringDriver?
    private var dropped: CGPoint? // shown until the snapped arrangement comes back
    private var frozen: (scale: CGFloat, origin: CGPoint)? // no re-zooming mid-drag or mid-drop

    override var isFlipped: Bool { true } // y down, like CoreGraphics global coordinates

    private static let canvasPadding: CGFloat = 36
    private static let captionRoom: CGFloat = 16
    private static let displayInset: CGFloat = 1.5

    deinit { driver?.stop() }

    func cancelInteraction() {
        if drag != nil {
            drag = nil
            NSCursor.pop()
        }
        endDrop()
    }

    private func endDrop(releaseFrozen: Bool = true) {
        dropAnim = nil
        driver?.stop()
        if releaseFrozen, drag == nil { frozen = nil }
    }

    func update(_ a: Controller.Arrangement, peerName: String, cursor: CGPoint?) {
        let prevOffset = arrangement?.layout.offset
        let layoutChanged = a.layout != arrangement?.layout
        let offsetChanged = a.layout.offset != prevOffset

        if let d = dropped, offsetChanged || a.layout.offset == d { dropped = nil }

        if a.peer.isEmpty {
            if dropAnim != nil { endDrop() }
            dropped = nil
        } else if offsetChanged, var anim = dropAnim {
            if let confirmed = a.layout.offset {
                anim.retarget(to: confirmed, reduceMotion: Motion.reduceMotion)
                if anim.isSettled { endDrop() } else { dropAnim = anim }
            } else {
                // Arrangement was forgotten while settling; release the animation and transform.
                endDrop()
            }
        }

        arrangement = a
        if layoutChanged { window?.invalidateCursorRects(for: self) }
        self.peerName = peerName
        self.cursor = cursor
        needsDisplay = true
    }

    private var shownOffset: (CGPoint, suggested: Bool)? {
        guard let a = arrangement, !a.peer.isEmpty else { return nil }
        if let d = drag { return (d.offset, false) }
        if let anim = dropAnim { return (anim.current, false) }
        if let d = dropped { return (d, false) }
        if let o = a.layout.offset { return (o, false) }
        return a.layout.placed(on: .right).map { ($0, true) }
    }

    private func transform() -> (scale: CGFloat, origin: CGPoint) {
        if let f = frozen { return f }
        guard let a = arrangement else { return (1, .zero) }
        var all = a.layout.local
        if let (o, _) = shownOffset { all += a.layout.peerRects(at: o) }
        let b = Layout.bounds(all)
        guard !b.isNull, b.width > 0, b.height > 0 else { return (1, .zero) }
        let pad = Self.canvasPadding
        let scale = min((bounds.width - 2 * pad) / b.width, (bounds.height - 2 * pad - Self.captionRoom) / b.height)
        let origin = CGPoint(x: bounds.midX - b.midX * scale, y: bounds.midY + Self.captionRoom / 2 - b.midY * scale)
        return (scale, origin)
    }

    private func toView(_ r: CGRect, _ t: (scale: CGFloat, origin: CGPoint)) -> CGRect {
        CGRect(x: t.origin.x + r.minX * t.scale, y: t.origin.y + r.minY * t.scale,
               width: r.width * t.scale, height: r.height * t.scale)
    }

    private func toView(_ p: CGPoint, _ t: (scale: CGFloat, origin: CGPoint)) -> CGPoint {
        CGPoint(x: t.origin.x + p.x * t.scale, y: t.origin.y + p.y * t.scale)
    }

    private func drawnRect(_ d: DisplayInfo, at o: CGPoint = .zero, _ t: (scale: CGFloat, origin: CGPoint)) -> CGRect {
        toView(d.rect.offsetBy(dx: o.x, dy: o.y), t).insetBy(dx: Self.displayInset, dy: Self.displayInset)
    }

    override func draw(_ dirtyRect: NSRect) {
        let bg = NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10)
        NSColor.quaternaryLabelColor.withAlphaComponent(0.08).setFill()
        bg.fill()
        NSColor.separatorColor.setStroke()
        bg.stroke()
        guard let a = arrangement else { return }
        let t = transform()

        for d in a.local {
            drawDisplay(drawnRect(d, t), name: d.name, main: d.isMain, fill: NSColor.labelColor.withAlphaComponent(0.10),
                        stroke: NSColor.secondaryLabelColor, dashed: false)
        }
        let peerDrawn = shownOffset.map { o in a.layout.peerRects(at: o.0).map { toView($0, t) } } ?? []
        let localDrawn = a.local.map { toView($0.rect, t) }
        caption(localHostName, over: localDrawn, avoiding: peerDrawn, color: .labelColor)

        if let (o, suggested) = shownOffset {
            let accent = NSColor.controlAccentColor
            let snapPreview = drag.flatMap { ArrangeSnapPreview.compute(layout: a.layout, dragOffset: $0.offset) }

            if let ghost = snapPreview {
                for d in a.peer {
                    drawDisplay(drawnRect(d, at: ghost.offset, t), name: nil, main: d.isMain,
                                fill: accent.withAlphaComponent(0.08),
                                stroke: accent.withAlphaComponent(0.55), dashed: true)
                }
            }

            for d in a.peer {
                drawDisplay(drawnRect(d, at: o, t), name: d.name, main: d.isMain,
                            fill: accent.withAlphaComponent(suggested ? 0.08 : 0.22),
                            stroke: accent.withAlphaComponent(suggested ? 0.6 : 0.9), dashed: suggested)
            }
            caption(peerName + (suggested ? " (not arranged)" : ""), over: peerDrawn, avoiding: localDrawn, color: accent)

            let edges: [(CGPoint, CGPoint)]
            if drag != nil {
                edges = snapPreview?.edges ?? []
            } else if !suggested {
                var l = a.layout
                l.offset = dropAnim?.target ?? o
                edges = l.linkEdges()
            } else {
                edges = []
            }
            if !edges.isEmpty {
                drawCrossingEdges(edges, transform: t, accent: accent)
            }
        }

        if let c = cursor, Displays.display(at: c, a.layout.local) != nil {
            let p = toView(c, t)
            let dot = NSBezierPath(ovalIn: NSRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8))
            NSColor.labelColor.setFill()
            dot.fill()
            NSColor.windowBackgroundColor.setStroke()
            dot.lineWidth = 1.5
            dot.stroke()
        }
    }

    private func drawCrossingEdges(_ edges: [(CGPoint, CGPoint)], transform t: (scale: CGFloat, origin: CGPoint), accent: NSColor) {
        let style = ArrangeEdgeStyle.forAccent(accent)
        let passes: [(color: NSColor, width: CGFloat)] = (style.outline.map { [($0, 6)] } ?? []) + [(style.stroke, 4)]
        for pass in passes {
            pass.color.setStroke()
            for (p, q) in edges {
                let path = NSBezierPath()
                path.move(to: toView(p, t))
                path.line(to: toView(q, t))
                path.lineWidth = pass.width
                path.lineCapStyle = .round
                path.stroke()
            }
        }
    }

    private func drawDisplay(_ r: CGRect, name: String?, main: Bool, fill: NSColor, stroke: NSColor, dashed: Bool) {
        let path = NSBezierPath(roundedRect: r, xRadius: 4, yRadius: 4)
        fill.setFill()
        path.fill()
        if main {
            let bar = NSBezierPath(rect: NSRect(x: r.minX + 1, y: r.minY + 1, width: r.width - 2, height: min(max(r.height * 0.06, 3), 8)))
            stroke.withAlphaComponent(0.35).setFill()
            bar.fill()
        }
        stroke.setStroke()
        path.lineWidth = 1.5
        if dashed { path.setLineDash([5, 4], count: 2, phase: 0) }
        path.stroke()
        guard let name else { return }
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]
        let s = NSAttributedString(string: name, attributes: attrs)
        let size = s.size()
        if size.width < r.width - 8, size.height < r.height - 4 {
            s.draw(at: NSPoint(x: r.midX - size.width / 2, y: r.midY - size.height / 2))
        }
    }

    private func caption(_ text: String, over group: [CGRect], avoiding others: [CGRect], color: NSColor) {
        let r = Layout.bounds(group)
        guard !r.isNull else { return }
        let s = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold),
                                                              .foregroundColor: color])
        let size = s.size()
        func spot(above: Bool) -> CGRect {
            CGRect(x: r.midX - size.width / 2, y: above ? r.minY - size.height - 4 : r.maxY + 4,
                   width: size.width, height: size.height)
        }
        let clear = { (c: CGRect) in c.minY >= 0 && c.maxY <= self.bounds.maxY && !others.contains { $0.intersects(c) } }
        let above = spot(above: true), below = spot(above: false)
        let pick = clear(above) ? above : clear(below) ? below : above
        s.draw(at: NSPoint(x: pick.minX, y: max(pick.minY, 2)))
    }

    private func peerHit(_ p: NSPoint) -> Bool {
        guard let a = arrangement, let (o, _) = shownOffset else { return false }
        let t = transform()
        return a.layout.peerRects(at: o).contains { toView($0, t).contains(p) }
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard let (o, _) = shownOffset, peerHit(p) else { return }
        // Grabbing mid-flight cancels the drop spring and keeps the current transform and drawn position.
        endDrop(releaseFrozen: false)
        dropped = nil
        frozen = transform()
        drag = (p, o, o)
        NSCursor.closedHand.push()
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard var d = drag, let t = frozen else { return }
        let p = convert(event.locationInWindow, from: nil)
        d.offset = CGPoint(x: d.startOffset.x + (p.x - d.startMouse.x) / t.scale,
                           y: d.startOffset.y + (p.y - d.startMouse.y) / t.scale)
        drag = d
        needsDisplay = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        window?.invalidateCursorRects(for: self)
    }

    override func mouseUp(with event: NSEvent) {
        guard let d = drag else { return }
        NSCursor.pop()
        drag = nil
        // Spring from the drop point into the snapped position; Controller confirms asynchronously.
        if let target = arrangement?.layout.snapped(d.offset) {
            dropped = target
            let anim = ArrangeDropAnimation(from: d.offset, to: target, reduceMotion: Motion.reduceMotion)
            if anim.isSettled {
                endDrop()
            } else {
                dropAnim = anim
                startDropDriver()
            }
        } else {
            dropped = nil
            endDrop()
        }
        onDrop?(d.offset)
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
    }

    private func startDropDriver() {
        if driver == nil {
            driver = SpringDriver(view: self) { [weak self] dt in self?.tickDrop(dt) ?? false }
        }
        driver?.start()
    }

    private func tickDrop(_ dt: Double) -> Bool {
        guard var anim = dropAnim else { return false }
        if Motion.reduceMotion {
            anim.snap()
        } else {
            anim.step(dt)
        }
        if anim.isSettled {
            dropAnim = nil
            if drag == nil { frozen = nil }
            needsDisplay = true
            window?.invalidateCursorRects(for: self)
            return false
        }
        dropAnim = anim
        needsDisplay = true
        return true
    }

    override func resetCursorRects() {
        guard let a = arrangement, let (o, _) = shownOffset else { return }
        let t = transform()
        for r in a.layout.peerRects(at: o) { addCursorRect(toView(r, t), cursor: .openHand) }
    }
}
