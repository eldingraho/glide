import AppKit
import Carbon.HIToolbox
import CoreGraphics
import QuartzCore

enum VisualAlignRole: Equatable {
    case initiator
    case target
}

enum VisualAlignAxis: Equatable {
    case both
    case horizontal
    case vertical
}

struct VisualAlignHover: Equatable {
    var displayIndex: Int
    var side: Side
    var point: CGPoint
}

/// Pure geometry and hit-testing for full-screen visual display alignment.
/// All display coordinates use CoreGraphics global space (origin top-left of main display, Y down).
enum VisualAlignGeometry {
    static let maxStripThickness: CGFloat = 64
    static let minStripThickness: CGFloat = 28

    static func stripThickness(for display: CGRect) -> CGFloat {
        let scaled = floor(min(display.width, display.height) * 0.12)
        return min(maxStripThickness, max(minStripThickness, scaled))
    }

    /// Returns the outer sides of `displays[displayIndex]` that are not completely covered
    /// by neighboring local displays (interior seams are omitted so users only align outer edges).
    static func availableSides(for displayIndex: Int, in displays: [CGRect]) -> Set<Side> {
        guard displays.indices.contains(displayIndex) else { return [] }
        let d = displays[displayIndex]
        let others = displays.enumerated().compactMap { $0.offset == displayIndex ? nil : $0.element }
        var out = Set<Side>()
        for side in Side.allCases {
            if !isFullyCovered(side: side, of: d, by: others) {
                out.insert(side)
            }
        }
        return out
    }

    private static func isFullyCovered(side: Side, of d: CGRect, by others: [CGRect]) -> Bool {
        let lo = side.isHorizontal ? d.minY : d.minX
        let hi = side.isHorizontal ? d.maxY : d.maxX
        guard hi > lo else { return true }
        var intervals: [(CGFloat, CGFloat)] = []
        for other in others {
            let touches: Bool
            switch side {
            case .left: touches = abs(other.maxX - d.minX) <= EdgeTolerance.seam
            case .right: touches = abs(other.minX - d.maxX) <= EdgeTolerance.seam
            case .top: touches = abs(other.maxY - d.minY) <= EdgeTolerance.seam
            case .bottom: touches = abs(other.minY - d.maxY) <= EdgeTolerance.seam
            }
            guard touches else { continue }
            let oLo = max(lo, side.isHorizontal ? other.minY : other.minX)
            let oHi = min(hi, side.isHorizontal ? other.maxY : other.maxX)
            if oHi > oLo { intervals.append((oLo, oHi)) }
        }
        guard !intervals.isEmpty else { return false }
        intervals.sort { $0.0 < $1.0 }
        var covered = lo
        for (a, b) in intervals {
            if a > covered + 1 { return false }
            covered = max(covered, b)
            if covered >= hi - 1 { return true }
        }
        return covered >= hi - 1
    }

    /// Determines which edge strip (if any) is hovered by `point` inside `display`.
    /// Uses sticky corner locking: if the user slides along `previousSide` into a corner square
    /// (for example aligning a low laptop near the bottom-right corner of a tall monitor),
    /// `previousSide` stays active as long as the cursor remains within its strip thickness.
    static func hoveredSide(
        at point: CGPoint,
        in display: CGRect,
        availableSides: Set<Side>,
        previousSide: Side?
    ) -> Side? {
        guard Displays.contains(display, point) || pointOnBoundary(point, of: display) else { return nil }
        let thickness = stripThickness(for: display)
        var candidates: [(side: Side, dist: CGFloat)] = []
        for side in Side.allCases where availableSides.contains(side) {
            let dist: CGFloat
            switch side {
            case .left: dist = point.x - display.minX
            case .right: dist = display.maxX - point.x
            case .top: dist = point.y - display.minY
            case .bottom: dist = display.maxY - point.y
            }
            if dist >= -1 && dist <= thickness {
                candidates.append((side, max(0, dist)))
            }
        }
        guard !candidates.isEmpty else { return nil }
        if let prev = previousSide, candidates.contains(where: { $0.side == prev }) {
            return prev
        }
        // Nearest edge wins; break exact diagonal ties horizontally first, then by Side order.
        return candidates.min { a, b in
            if abs(a.dist - b.dist) > 0.5 { return a.dist < b.dist }
            if a.side.isHorizontal != b.side.isHorizontal { return a.side.isHorizontal }
            return a.side.rawValue < b.side.rawValue
        }?.side
    }

    private static func pointOnBoundary(_ p: CGPoint, of r: CGRect) -> Bool {
        p.x >= r.minX - 1 && p.x <= r.maxX + 1 && p.y >= r.minY - 1 && p.y <= r.maxY + 1
    }

    /// Rectangle for drawing an edge strip inside a display's flipped local bounds `(0, 0, w, h)`.
    /// Idle strips inset cleanly around adjacent perpendicular strips to avoid overlapping corner
    /// alpha; an active hovered strip spans the full edge length so corner alignment stays lit.
    static func stripRect(
        for side: Side,
        in bounds: CGRect,
        thickness: CGFloat,
        availableSides: Set<Side>,
        isHovered: Bool
    ) -> CGRect {
        let gap: CGFloat = 2
        switch side {
        case .left:
            let topInset = (!isHovered && availableSides.contains(.top)) ? thickness + gap : 0
            let botInset = (!isHovered && availableSides.contains(.bottom)) ? thickness + gap : 0
            return CGRect(x: 0, y: topInset, width: thickness, height: max(0, bounds.height - topInset - botInset))
        case .right:
            let topInset = (!isHovered && availableSides.contains(.top)) ? thickness + gap : 0
            let botInset = (!isHovered && availableSides.contains(.bottom)) ? thickness + gap : 0
            return CGRect(x: bounds.width - thickness, y: topInset, width: thickness, height: max(0, bounds.height - topInset - botInset))
        case .top:
            let leftInset = (!isHovered && availableSides.contains(.left)) ? thickness + gap : 0
            let rightInset = (!isHovered && availableSides.contains(.right)) ? thickness + gap : 0
            return CGRect(x: leftInset, y: 0, width: max(0, bounds.width - leftInset - rightInset), height: thickness)
        case .bottom:
            let leftInset = (!isHovered && availableSides.contains(.left)) ? thickness + gap : 0
            let rightInset = (!isHovered && availableSides.contains(.right)) ? thickness + gap : 0
            return CGRect(x: leftInset, y: bounds.height - thickness, width: max(0, bounds.width - leftInset - rightInset), height: thickness)
        }
    }

    /// Computes which peer display and crosshair axis to highlight for the initiator's hovered side.
    /// When `localHoveredSide` is nil, all peer displays show both axes softly.
    /// When a side is hovered, the peer's facing display (`outermost(side.opposite)`) illuminates
    /// only the matching axis (horizontal for left/right, vertical for top/bottom).
    static func peerHighlight(
        for localHoveredSide: Side?,
        peerDisplays: [CGRect]
    ) -> (displayIndex: Int?, axis: VisualAlignAxis) {
        guard let side = localHoveredSide else { return (nil, .both) }
        let axis: VisualAlignAxis = side.isHorizontal ? .horizontal : .vertical
        let facingIndex = Displays.outermost(side.opposite, peerDisplays).flatMap { peerDisplays.firstIndex(of: $0) }
        return (facingIndex, axis)
    }

    /// Nudges an alignment coordinate along `side`'s axis by `delta` points, clamped to `display`.
    static func nudgedPoint(_ p: CGPoint, side: Side, delta: CGFloat, in display: CGRect) -> CGPoint {
        guard display.width > 0, display.height > 0 else { return p }
        if side.isHorizontal {
            let y = min(max(p.y + delta, display.minY), display.maxY - 1)
            return CGPoint(x: p.x, y: y)
        } else {
            let x = min(max(p.x + delta, display.minX), display.maxX - 1)
            return CGPoint(x: x, y: p.y)
        }
    }
}

// MARK: - Full-screen overlay windows (main thread only)

private final class VisualAlignWindow: NSPanel {
    private let interactive: Bool

    override var canBecomeKey: Bool { interactive }
    override var canBecomeMain: Bool { interactive }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    init(cgRect: CGRect, interactive: Bool, contentView: NSView) {
        self.interactive = interactive
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        let frame = NSRect(x: cgRect.minX, y: primaryHeight - cgRect.maxY, width: cgRect.width, height: cgRect.height)
        let style: NSWindow.StyleMask = interactive ? [.borderless] : [.borderless, .nonactivatingPanel]
        super.init(contentRect: frame, styleMask: style, backing: .buffered, defer: false)
        isFloatingPanel = !interactive
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .screenSaver
        ignoresMouseEvents = !interactive
        acceptsMouseMovedEvents = interactive
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        self.contentView = contentView
    }
}

/// Manages full-screen visual display alignment overlays on the main thread for either
/// the initiating Mac (edge zones + laser line) or the target Mac (crosshair).
final class VisualAlignOverlayController {
    var onHoverSideChange: ((Side?) -> Void)?
    var onCommit: ((Side, CGPoint) -> Void)?
    var onCancel: (() -> Void)?

    private var role: VisualAlignRole?
    private var displays: [CGRect] = []
    private var windows: [VisualAlignWindow] = []
    private var initiatorViews: [InitiatorAlignView] = []
    private var targetViews: [TargetAlignView] = []
    private var peerName = "Other Mac"
    private var peerHasCrosshair = true
    private var hover: VisualAlignHover?
    private var activeDisplayIndex = 0
    private var targetHoveredSide: Side?
    private var lastReportedSide: Side?
    private var isCommitting = false
    private var commitGeneration: UInt64 = 0
    private var eventMonitor: Any?
    private var resignObserver: NSObjectProtocol?
    private var armedResignCancel = false

    deinit {
        teardownMonitors()
    }

    var isShowing: Bool { role != nil }

    func showInitiator(peerName: String, peerHasCrosshair: Bool) {
        dispatchPrecondition(condition: .onQueue(.main))
        teardownWindowsAndMonitors()
        let ds = Displays.current()
        guard !ds.isEmpty else { onCancel?(); return }

        self.role = .initiator
        self.displays = ds
        self.peerName = peerName
        self.peerHasCrosshair = peerHasCrosshair
        self.hover = nil
        self.lastReportedSide = nil
        self.isCommitting = false
        self.armedResignCancel = false

        let initialCG = Self.currentCGMouseLocation()
        self.activeDisplayIndex = ds.firstIndex { Displays.contains($0, initialCG) } ?? 0

        for (i, rect) in ds.enumerated() {
            let sides = VisualAlignGeometry.availableSides(for: i, in: ds)
            let view = InitiatorAlignView(
                displayIndex: i,
                displayRect: rect,
                availableSides: sides,
                peerName: peerName,
                peerHasCrosshair: peerHasCrosshair
            )
            view.onMouseDown = { [weak self] cgPoint in self?.handleClick(at: cgPoint) }
            view.onRightClick = { [weak self] in self?.requestCancel() }
            let win = VisualAlignWindow(cgRect: rect, interactive: true, contentView: view)
            windows.append(win)
            initiatorViews.append(view)
        }

        NSApp.activate(ignoringOtherApps: true)
        for (i, win) in windows.enumerated() {
            if i == activeDisplayIndex {
                win.makeKeyAndOrderFront(nil)
            } else {
                win.orderFrontRegardless()
            }
        }

        installInitiatorMonitors()
        updateInitiatorPointer(at: initialCG)

        let gen = commitGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, self.role == .initiator, self.commitGeneration == gen else { return }
            self.armedResignCancel = true
        }
    }

    func showOrUpdateTarget(peerName: String, hoveredSide: Side?) {
        dispatchPrecondition(condition: .onQueue(.main))
        let ds = Displays.current()
        guard !ds.isEmpty else { dismiss(); return }

        let needsRebuild = (role != .target) || (displays != ds) || (self.peerName != peerName)
        self.targetHoveredSide = hoveredSide

        if needsRebuild {
            teardownWindowsAndMonitors()
            self.role = .target
            self.displays = ds
            self.peerName = peerName
            self.isCommitting = false

            for (i, rect) in ds.enumerated() {
                let view = TargetAlignView(displayIndex: i, peerName: peerName)
                let win = VisualAlignWindow(cgRect: rect, interactive: false, contentView: view)
                windows.append(win)
                targetViews.append(view)
                win.orderFrontRegardless()
            }
        }

        applyTargetHighlight(hoveredSide: hoveredSide)
    }

    func refreshDisplaysIfShowing() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let currentRole = role, !isCommitting else { return }
        switch currentRole {
        case .initiator:
            showInitiator(peerName: peerName, peerHasCrosshair: peerHasCrosshair)
        case .target:
            showOrUpdateTarget(peerName: peerName, hoveredSide: targetHoveredSide)
        }
    }

    func dismiss() {
        dispatchPrecondition(condition: .onQueue(.main))
        commitGeneration &+= 1
        isCommitting = false
        teardownWindowsAndMonitors()
        role = nil
        displays = []
        hover = nil
        lastReportedSide = nil
        targetHoveredSide = nil
        armedResignCancel = false
    }

    // MARK: - Initiator Interaction

    private func installInitiatorMonitors() {
        teardownMonitors()
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self, self.role == .initiator, !self.isCommitting else { return event }
            switch event.type {
            case .mouseMoved, .leftMouseDragged:
                self.updateInitiatorPointer(at: Self.currentCGMouseLocation())
                return event
            case .rightMouseDown:
                self.requestCancel()
                return nil
            case .keyDown:
                return self.handleKeyDown(event) ? nil : event
            default:
                return event
            }
        }
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.role == .initiator, self.armedResignCancel, !self.isCommitting else { return }
            self.requestCancel()
        }
    }

    private func updateInitiatorPointer(at cgPoint: CGPoint) {
        guard role == .initiator, !isCommitting, !displays.isEmpty else { return }
        let idx = displays.firstIndex { Displays.contains($0, cgPoint) }
            ?? nearestDisplayIndex(to: cgPoint)
        activeDisplayIndex = idx
        let display = displays[idx]
        let available = VisualAlignGeometry.availableSides(for: idx, in: displays)
        let prevSide = (hover?.displayIndex == idx) ? hover?.side : nil
        if let side = VisualAlignGeometry.hoveredSide(at: cgPoint, in: display, availableSides: available, previousSide: prevSide) {
            hover = VisualAlignHover(displayIndex: idx, side: side, point: cgPoint)
        } else {
            hover = nil
        }
        syncInitiatorViews()
        reportHoverSideIfNeeded(hover?.side)
    }

    private func handleClick(at cgPoint: CGPoint) {
        guard role == .initiator, !isCommitting else { return }
        updateInitiatorPointer(at: cgPoint)
        guard let h = hover else {
            // Gentle visual nudge when clicking in the middle of the screen.
            initiatorViews.forEach { $0.pulseHint() }
            return
        }
        confirmAlignment(h)
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        switch Int(event.keyCode) {
        case kVK_Escape:
            requestCancel()
            return true
        case kVK_Return, kVK_ANSI_KeypadEnter, kVK_Space:
            if let h = hover {
                confirmAlignment(h)
            }
            return true
        case kVK_UpArrow, kVK_DownArrow, kVK_LeftArrow, kVK_RightArrow:
            guard var h = hover, displays.indices.contains(h.displayIndex) else { return true }
            let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
            let delta: CGFloat
            switch (Int(event.keyCode), h.side.isHorizontal) {
            case (kVK_UpArrow, true): delta = -step
            case (kVK_DownArrow, true): delta = step
            case (kVK_LeftArrow, false): delta = -step
            case (kVK_RightArrow, false): delta = step
            default: return true
            }
            let d = displays[h.displayIndex]
            h.point = VisualAlignGeometry.nudgedPoint(h.point, side: h.side, delta: delta, in: d)
            hover = h
            CGWarpMouseCursorPosition(h.point)
            syncInitiatorViews()
            return true
        default:
            return true
        }
    }

    private func confirmAlignment(_ h: VisualAlignHover) {
        isCommitting = true
        teardownMonitors()
        let onCommit = self.onCommit

        if Motion.reduceMotion {
            dismiss()
            onCommit?(h.side, h.point)
            return
        }

        // Brief crisp confirmation pulse before dismissing.
        commitGeneration &+= 1
        let gen = commitGeneration
        for view in initiatorViews {
            view.showConfirmed(hover: h)
        }
        onCommit?(h.side, h.point)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
            guard let self, self.commitGeneration == gen else { return }
            self.dismiss()
        }
    }

    private func requestCancel() {
        guard !isCommitting else { return }
        dismiss()
        onCancel?()
    }

    private func reportHoverSideIfNeeded(_ side: Side?) {
        guard side != lastReportedSide else { return }
        lastReportedSide = side
        onHoverSideChange?(side)
    }

    private func syncInitiatorViews() {
        for view in initiatorViews {
            let isHoveredDisplay = hover?.displayIndex == view.displayIndex
            view.update(
                hover: isHoveredDisplay ? hover : nil,
                showHUD: view.displayIndex == activeDisplayIndex
            )
        }
    }

    private func applyTargetHighlight(hoveredSide: Side?) {
        let highlight = VisualAlignGeometry.peerHighlight(for: hoveredSide, peerDisplays: displays)
        for view in targetViews {
            let isFacing = highlight.displayIndex == nil || highlight.displayIndex == view.displayIndex
            view.update(axis: highlight.axis, isFacing: isFacing, hoveredSide: hoveredSide)
        }
    }

    private func nearestDisplayIndex(to p: CGPoint) -> Int {
        var best = 0
        var bestDist = CGFloat.infinity
        for (i, d) in displays.enumerated() {
            let q = CGPoint(x: min(max(p.x, d.minX), d.maxX - 1), y: min(max(p.y, d.minY), d.maxY - 1))
            let dist = hypot(q.x - p.x, q.y - p.y)
            if dist < bestDist { bestDist = dist; best = i }
        }
        return best
    }

    private static func currentCGMouseLocation() -> CGPoint {
        let ns = NSEvent.mouseLocation
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        return CGPoint(x: ns.x, y: primaryHeight - ns.y)
    }

    private func teardownMonitors() {
        if let m = eventMonitor {
            NSEvent.removeMonitor(m)
            eventMonitor = nil
        }
        if let obs = resignObserver {
            NotificationCenter.default.removeObserver(obs)
            resignObserver = nil
        }
    }

    private func teardownWindowsAndMonitors() {
        teardownMonitors()
        for w in windows { w.orderOut(nil) }
        windows.removeAll()
        initiatorViews.removeAll()
        targetViews.removeAll()
    }
}

// MARK: - Initiator View (Edge zones + Glowing laser line)

private final class InitiatorAlignView: NSView {
    let displayIndex: Int
    private let displayRect: CGRect
    private let availableSides: Set<Side>
    private let peerName: String
    private let peerHasCrosshair: Bool

    var onMouseDown: ((CGPoint) -> Void)?
    var onRightClick: (() -> Void)?

    private var hover: VisualAlignHover?
    private var showHUD = false
    private var confirmed = false
    private var hintPulse = false
    private let hintReset = DelayedAction()

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(displayIndex: Int, displayRect: CGRect, availableSides: Set<Side>, peerName: String, peerHasCrosshair: Bool) {
        self.displayIndex = displayIndex
        self.displayRect = displayRect
        self.availableSides = availableSides
        self.peerName = peerName
        self.peerHasCrosshair = peerHasCrosshair
        super.init(frame: CGRect(origin: .zero, size: displayRect.size))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func update(hover: VisualAlignHover?, showHUD: Bool) {
        if self.hover == hover && self.showHUD == showHUD && !confirmed { return }
        self.hover = hover
        self.showHUD = showHUD
        needsDisplay = true
    }

    func showConfirmed(hover: VisualAlignHover) {
        if hover.displayIndex == displayIndex {
            self.hover = hover
        }
        self.confirmed = true
        needsDisplay = true
    }

    func pulseHint() {
        hintPulse = true
        needsDisplay = true
        hintReset.schedule(after: 0.25) { [weak self] in
            self?.hintPulse = false
            self?.needsDisplay = true
        }
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        let cg = CGPoint(x: displayRect.minX + local.x, y: displayRect.minY + local.y)
        onMouseDown?(cg)
    }

    override func rightMouseDown(with event: NSEvent) {
        onRightClick?()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let b = bounds
        let reduceTrans = Motion.reduceTransparency

        // Deep sapphire translucent backdrop
        let bgAlpha: CGFloat = reduceTrans ? 0.96 : 0.86
        NSColor(srgbRed: 0.05, green: 0.14, blue: 0.34, alpha: bgAlpha).setFill()
        b.fill()

        let thickness = VisualAlignGeometry.stripThickness(for: displayRect)

        // Draw idle edge zones first, then active hovered strip on top
        for side in Side.allCases where availableSides.contains(side) && hover?.side != side {
            let r = VisualAlignGeometry.stripRect(
                for: side, in: b, thickness: thickness, availableSides: availableSides, isHovered: false
            )
            let fillAlpha: CGFloat = hintPulse ? 0.34 : 0.20
            let strokeAlpha: CGFloat = hintPulse ? 0.65 : 0.38
            NSColor(srgbRed: 0.22, green: 0.66, blue: 1.0, alpha: fillAlpha).setFill()
            r.fill()
            NSColor(srgbRed: 0.45, green: 0.82, blue: 1.0, alpha: strokeAlpha).setStroke()
            let border = NSBezierPath(rect: r.insetBy(dx: 0.5, dy: 0.5))
            border.lineWidth = 1
            border.stroke()
        }

        if let h = hover {
            let activeRect = VisualAlignGeometry.stripRect(
                for: h.side, in: b, thickness: thickness, availableSides: availableSides, isHovered: true
            )
            let stripColor = confirmed
                ? NSColor(srgbRed: 0.20, green: 0.88, blue: 0.58, alpha: 0.58)
                : NSColor(srgbRed: 0.10, green: 0.78, blue: 1.0, alpha: 0.54)
            let borderColor = confirmed
                ? NSColor(srgbRed: 0.68, green: 1.0, blue: 0.84, alpha: 0.96)
                : NSColor(srgbRed: 0.58, green: 0.94, blue: 1.0, alpha: 0.94)
            stripColor.setFill()
            activeRect.fill()
            borderColor.setStroke()
            let border = NSBezierPath(rect: activeRect.insetBy(dx: 0.75, dy: 0.75))
            border.lineWidth = 1.5
            border.stroke()

            // Glowing full-span laser line
            let localPt = CGPoint(x: h.point.x - displayRect.minX, y: h.point.y - displayRect.minY)
            drawLaserLine(ctx: ctx, side: h.side, at: localPt, in: b, confirmed: confirmed)
        }

        if showHUD {
            drawHUD(in: b)
        }
    }

    private func drawLaserLine(ctx: CGContext, side: Side, at pt: CGPoint, in b: CGRect, confirmed: Bool) {
        let start: CGPoint
        let end: CGPoint
        let edgeTick: CGPoint
        if side.isHorizontal {
            let y = min(max(pt.y, 1), b.height - 1)
            start = CGPoint(x: 0, y: y)
            end = CGPoint(x: b.width, y: y)
            edgeTick = CGPoint(x: side == .left ? 6 : b.width - 6, y: y)
        } else {
            let x = min(max(pt.x, 1), b.width - 1)
            start = CGPoint(x: x, y: 0)
            end = CGPoint(x: x, y: b.height)
            edgeTick = CGPoint(x: x, y: side == .top ? 6 : b.height - 6)
        }

        let glowColor = confirmed
            ? NSColor(srgbRed: 0.25, green: 1.0, blue: 0.65, alpha: 1.0)
            : NSColor(srgbRed: 0.15, green: 0.88, blue: 1.0, alpha: 1.0)
        let coreColor = confirmed
            ? NSColor(srgbRed: 0.88, green: 1.0, blue: 0.94, alpha: 1.0)
            : NSColor(srgbRed: 0.72, green: 0.98, blue: 1.0, alpha: 1.0)

        let passes: [(CGFloat, CGColor)] = [
            (10.0, glowColor.withAlphaComponent(0.18).cgColor),
            (4.5, glowColor.withAlphaComponent(0.45).cgColor),
            (1.75, coreColor.cgColor),
        ]
        ctx.saveGState()
        for (width, color) in passes {
            ctx.setStrokeColor(color)
            ctx.setLineWidth(width)
            ctx.beginPath()
            ctx.move(to: start)
            ctx.addLine(to: end)
            ctx.strokePath()
        }

        // Crisp bezel marker dot so the eye tracks across the physical monitor gap
        let dotRect = CGRect(x: edgeTick.x - 4, y: edgeTick.y - 4, width: 8, height: 8)
        ctx.setFillColor(coreColor.cgColor)
        ctx.fillEllipse(in: dotRect)
        ctx.restoreGState()
    }

    private func drawHUD(in b: CGRect) {
        let title = "Align with \(peerName)"
        let subtitle: String
        if let h = hover {
            if peerHasCrosshair {
                let axisWord = h.side.isHorizontal ? "horizontal" : "vertical"
                subtitle = "Line up with \(peerName)’s \(axisWord) line, then click"
            } else {
                subtitle = "Line up with the center of \(peerName)’s screen, then click"
            }
        } else {
            subtitle = "Move cursor to the screen edge facing \(peerName)"
        }
        let footer = hover != nil ? "Click or press Return to apply · Arrows to nudge · Esc to cancel" : "Esc or right-click to cancel"

        let titleAttr: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 16, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let subAttr: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .regular),
            .foregroundColor: NSColor(srgbRed: 0.78, green: 0.92, blue: 1.0, alpha: 0.95),
        ]
        let footAttr: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .regular),
            .foregroundColor: NSColor.white.withAlphaComponent(0.62),
        ]

        let sTitle = NSAttributedString(string: title, attributes: titleAttr)
        let sSub = NSAttributedString(string: subtitle, attributes: subAttr)
        let sFoot = NSAttributedString(string: footer, attributes: footAttr)

        let padX: CGFloat = 24
        let padY: CGFloat = 16
        let gap1: CGFloat = 6
        let gap2: CGFloat = 8
        let contentW = max(sTitle.size().width, max(sSub.size().width, sFoot.size().width))
        let contentH = sTitle.size().height + gap1 + sSub.size().height + gap2 + sFoot.size().height
        let cardSize = CGSize(width: contentW + padX * 2, height: contentH + padY * 2)

        // Position cleanly centered, dodging the laser line so the HUD never obscures it
        var center = CGPoint(x: b.midX, y: b.height * 0.28)
        if let h = hover {
            let localPt = CGPoint(x: h.point.x - displayRect.minX, y: h.point.y - displayRect.minY)
            if h.side.isHorizontal, abs(localPt.y - center.y) < cardSize.height * 0.85 {
                center.y = b.height * 0.72
            } else if !h.side.isHorizontal, abs(localPt.x - center.x) < cardSize.width * 0.7 {
                center.x = localPt.x < b.midX ? b.width * 0.74 : b.width * 0.26
            }
        }
        let cardRect = CGRect(
            x: round(center.x - cardSize.width / 2),
            y: round(center.y - cardSize.height / 2),
            width: cardSize.width,
            height: cardSize.height
        )

        let bg = NSBezierPath(roundedRect: cardRect, xRadius: 12, yRadius: 12)
        NSColor(srgbRed: 0.03, green: 0.07, blue: 0.16, alpha: Motion.reduceTransparency ? 0.96 : 0.82).setFill()
        bg.fill()
        NSColor(srgbRed: 0.55, green: 0.88, blue: 1.0, alpha: 0.24).setStroke()
        bg.lineWidth = 1
        bg.stroke()

        var y = cardRect.minY + padY
        for (str, gap) in [(sTitle, gap1), (sSub, gap2), (sFoot, 0)] {
            let sz = str.size()
            str.draw(at: NSPoint(x: round(cardRect.midX - sz.width / 2), y: round(y)))
            y += sz.height + gap
        }
    }
}

// MARK: - Target (Peer) View (Full-screen crosshair)

private final class TargetAlignView: NSView {
    let displayIndex: Int
    private let peerName: String

    private var axis: VisualAlignAxis = .both
    private var isFacing = true
    private var hoveredSide: Side?

    override var isFlipped: Bool { true }

    init(displayIndex: Int, peerName: String) {
        self.displayIndex = displayIndex
        self.peerName = peerName
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func update(axis: VisualAlignAxis, isFacing: Bool, hoveredSide: Side?) {
        guard self.axis != axis || self.isFacing != isFacing || self.hoveredSide != hoveredSide else { return }
        self.axis = axis
        self.isFacing = isFacing
        self.hoveredSide = hoveredSide
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let b = bounds
        let reduceTrans = Motion.reduceTransparency

        // Deep dark navy backdrop for maximum crosshair contrast across the desk
        let bgAlpha: CGFloat = reduceTrans ? 0.98 : 0.94
        NSColor(srgbRed: 0.025, green: 0.055, blue: 0.125, alpha: bgAlpha).setFill()
        b.fill()

        let midX = round(b.midX)
        let midY = round(b.midY)

        let hActive = isFacing && (axis == .horizontal || axis == .both)
        let vActive = isFacing && (axis == .vertical || axis == .both)
        let hPrimary = isFacing && axis == .horizontal
        let vPrimary = isFacing && axis == .vertical

        // Draw dimmed axis first, then active axis on top
        if hPrimary {
            drawAxisLine(ctx: ctx, horizontal: false, coord: midX, in: b, emphasis: .dim)
            drawAxisLine(ctx: ctx, horizontal: true, coord: midY, in: b, emphasis: .primary)
        } else if vPrimary {
            drawAxisLine(ctx: ctx, horizontal: true, coord: midY, in: b, emphasis: .dim)
            drawAxisLine(ctx: ctx, horizontal: false, coord: midX, in: b, emphasis: .primary)
        } else if isFacing {
            drawAxisLine(ctx: ctx, horizontal: true, coord: midY, in: b, emphasis: hActive ? .idle : .faint)
            drawAxisLine(ctx: ctx, horizontal: false, coord: midX, in: b, emphasis: vActive ? .idle : .faint)
        } else {
            drawAxisLine(ctx: ctx, horizontal: true, coord: midY, in: b, emphasis: .faint)
            drawAxisLine(ctx: ctx, horizontal: false, coord: midX, in: b, emphasis: .faint)
        }

        // Subtle center reticle dot
        if isFacing {
            let r: CGFloat = (hPrimary || vPrimary) ? 3.5 : 3.0
            let dot = CGRect(x: midX - r, y: midY - r, width: r * 2, height: r * 2)
            ctx.setFillColor(NSColor(srgbRed: 0.65, green: 0.95, blue: 1.0, alpha: 0.85).cgColor)
            ctx.fillEllipse(in: dot)
        }

        if isFacing {
            drawHUD(in: b)
        }
    }

    private enum LineEmphasis { case primary, idle, dim, faint }

    private func drawAxisLine(ctx: CGContext, horizontal: Bool, coord: CGFloat, in b: CGRect, emphasis: LineEmphasis) {
        let start = horizontal ? CGPoint(x: 0, y: coord) : CGPoint(x: coord, y: 0)
        let end = horizontal ? CGPoint(x: b.width, y: coord) : CGPoint(x: coord, y: b.height)

        ctx.saveGState()
        switch emphasis {
        case .primary:
            let glow = NSColor(srgbRed: 0.16, green: 0.84, blue: 1.0, alpha: 1.0)
            let core = NSColor(srgbRed: 0.72, green: 0.97, blue: 1.0, alpha: 1.0)
            for (w, color) in [
                (10.0 as CGFloat, glow.withAlphaComponent(0.18).cgColor),
                (4.5 as CGFloat, glow.withAlphaComponent(0.45).cgColor),
                (1.75 as CGFloat, core.cgColor),
            ] {
                ctx.setStrokeColor(color)
                ctx.setLineWidth(w)
                ctx.beginPath()
                ctx.move(to: start)
                ctx.addLine(to: end)
                ctx.strokePath()
            }
            // Bright edge ticks on the facing bezel
            if let side = hoveredSide {
                let tick: CGPoint
                switch side.opposite {
                case .left: tick = CGPoint(x: 6, y: coord)
                case .right: tick = CGPoint(x: b.width - 6, y: coord)
                case .top: tick = CGPoint(x: coord, y: 6)
                case .bottom: tick = CGPoint(x: coord, y: b.height - 6)
                }
                ctx.setFillColor(core.cgColor)
                ctx.fillEllipse(in: CGRect(x: tick.x - 4, y: tick.y - 4, width: 8, height: 8))
            }
        case .idle:
            let glow = NSColor(srgbRed: 0.25, green: 0.68, blue: 1.0, alpha: 0.18).cgColor
            let core = NSColor(srgbRed: 0.45, green: 0.82, blue: 1.0, alpha: 0.78).cgColor
            for (w, color) in [(5.0 as CGFloat, glow), (1.5 as CGFloat, core)] {
                ctx.setStrokeColor(color)
                ctx.setLineWidth(w)
                ctx.beginPath()
                ctx.move(to: start)
                ctx.addLine(to: end)
                ctx.strokePath()
            }
        case .dim:
            ctx.setStrokeColor(NSColor(srgbRed: 0.40, green: 0.72, blue: 1.0, alpha: 0.22).cgColor)
            ctx.setLineWidth(1.0)
            ctx.beginPath()
            ctx.move(to: start)
            ctx.addLine(to: end)
            ctx.strokePath()
        case .faint:
            ctx.setStrokeColor(NSColor(srgbRed: 0.40, green: 0.72, blue: 1.0, alpha: 0.08).cgColor)
            ctx.setLineWidth(1.0)
            ctx.beginPath()
            ctx.move(to: start)
            ctx.addLine(to: end)
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    private func drawHUD(in b: CGRect) {
        let title = "Aligning with \(peerName)"
        let sub = "Match the glowing line on \(peerName) with this line · Esc to cancel"
        let titleAttr: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: NSColor.white.withAlphaComponent(0.92),
        ]
        let subAttr: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .regular),
            .foregroundColor: NSColor(srgbRed: 0.70, green: 0.86, blue: 1.0, alpha: 0.75),
        ]
        let sTitle = NSAttributedString(string: title, attributes: titleAttr)
        let sSub = NSAttributedString(string: sub, attributes: subAttr)

        // Place in the top-left quadrant so it never crosses either centerline
        let maxW = max(sTitle.size().width, sSub.size().width)
        let centerX = min(max(b.width * 0.25, maxW / 2 + 24), b.midX - maxW / 2 - 20)
        let centerY = b.height * 0.28
        let safeX = centerX > maxW / 2 + 16 ? centerX : b.midX
        let totalH = sTitle.size().height + 4 + sSub.size().height
        let topY = round(centerY - totalH / 2)

        sTitle.draw(at: NSPoint(x: round(safeX - sTitle.size().width / 2), y: topY))
        sSub.draw(at: NSPoint(x: round(safeX - sSub.size().width / 2), y: topY + sTitle.size().height + 4))
    }
}
