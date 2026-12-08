import AppKit
import QuartzCore

enum EdgeOverlayStyle: Equatable {
    case target
    case source

    var maxLength: CGFloat {
        switch self {
        case .target: return EdgeOverlayGeometry.maxBulgeLength
        case .source: return 100
        }
    }

    var maxDepth: CGFloat {
        switch self {
        case .target: return EdgeOverlayGeometry.maxBulgeDepth
        case .source: return 4
        }
    }

    /// Fixed panel size for `side`, independent of progress so nudges never resize the window.
    func windowSize(for side: Side) -> CGSize {
        side.isHorizontal ? CGSize(width: maxDepth, height: maxLength) : CGSize(width: maxLength, height: maxDepth)
    }
}

struct EdgeFeedbackState {
    static let showThreshold = 0.15
    static let hideThreshold = 0.05
    static let staleTimeout: TimeInterval = 0.5

    private(set) var isActive = false
    var spring = Spring()

    @discardableResult
    mutating func update(progress raw: Double, reduceMotion: Bool = false) -> Bool {
        let p = min(max(raw, 0), 1)
        if isActive {
            if p < Self.hideThreshold {
                isActive = false
                spring.target = 0
            } else {
                spring.target = p
            }
        } else if p >= Self.showThreshold {
            isActive = true
            spring.target = p
        } else {
            spring.target = 0
        }
        if reduceMotion, isActive {
            spring.snap()
        }
        return isShowing
    }

    mutating func retract() {
        isActive = false
        spring.target = 0
    }

    mutating func reset() {
        isActive = false
        spring.target = 0
        spring.snap()
    }

    mutating func step(_ dt: Double) -> Bool {
        spring.step(dt)
        return !spring.isSettled
    }

    var isShowing: Bool {
        isActive || spring.target > 0 || spring.value > 0.001 || !spring.isSettled
    }

    var isSettledAtRest: Bool {
        !isActive && spring.target == 0 && spring.isSettled
    }

    /// Source-side glow must never appear inside outer-corner dead zones where pushes cannot cross.
    static func allowsSourceGlow(at p: CGPoint, side: Side, layout: Layout, deadZone: CGFloat) -> Bool {
        !layout.isInCornerDeadZone(at: p, side: side, deadZone: deadZone)
    }
}

enum ArrivalRingStyle: Equatable {
    case breakthrough
    case jumpHalo

    static let startScale: CGFloat = 0.6
    static let endScale: CGFloat = 1.4
    static let startOpacity: Float = 0.5
    static let endOpacity: Float = 0.0
    static let reduceMotionDuration: TimeInterval = 0.20

    var radius: CGFloat {
        switch self {
        case .breakthrough: return 26
        case .jumpHalo: return 60
        }
    }

    var duration: TimeInterval {
        switch self {
        case .breakthrough: return 0.28
        case .jumpHalo: return 0.40
        }
    }

    var lineWidth: CGFloat {
        switch self {
        case .breakthrough: return 2.5
        case .jumpHalo: return 3.0
        }
    }
}

enum EdgeOverlayGeometry {
    static let minBulgeLength: CGFloat = 70
    static let maxBulgeLength: CGFloat = 110
    static let showBulgeDepth: CGFloat = 6
    static let maxBulgeDepth: CGFloat = 36

    static func bulgeDimensions(progress raw: Double) -> (length: CGFloat, depth: CGFloat) {
        let p = min(max(raw, 0), 1)
        let length = minBulgeLength + (maxBulgeLength - minBulgeLength) * CGFloat(p)
        let depth: CGFloat
        if p <= EdgeFeedbackState.showThreshold {
            depth = showBulgeDepth * CGFloat(p / EdgeFeedbackState.showThreshold)
        } else {
            let t = (p - EdgeFeedbackState.showThreshold) / (1 - EdgeFeedbackState.showThreshold)
            depth = showBulgeDepth + (maxBulgeDepth - showBulgeDepth) * CGFloat(t)
        }
        return (length, depth)
    }

    /// Fixed-size window rect in CoreGraphics global coordinates (top-left origin), clamped to stay
    /// completely inside the display containing `p` even at the ends of any edge.
    static func windowRect(at p: CGPoint, side: Side, style: EdgeOverlayStyle, displays: [CGRect]) -> CGRect? {
        let q = Displays.clamp(p, displays)
        guard let d = Displays.display(at: q, displays) else { return nil }
        let size = style.windowSize(for: side)
        func along(_ start: CGFloat, _ span: CGFloat, _ c: CGFloat, _ len: CGFloat) -> CGFloat {
            min(max(c - len / 2, start), start + max(span - len, 0))
        }
        switch side {
        case .left:
            return CGRect(x: d.minX, y: along(d.minY, d.height, q.y, size.height),
                          width: size.width, height: size.height)
        case .right:
            return CGRect(x: d.maxX - size.width, y: along(d.minY, d.height, q.y, size.height),
                          width: size.width, height: size.height)
        case .top:
            return CGRect(x: along(d.minX, d.width, q.x, size.width), y: d.minY,
                          width: size.width, height: size.height)
        case .bottom:
            return CGRect(x: along(d.minX, d.width, q.x, size.width), y: d.maxY - size.height,
                          width: size.width, height: size.height)
        }
    }

    /// AppKit non-flipped layer bounds: origin bottom-left, top edge at `maxY`.
    static func bellCurvePaths(in bounds: CGRect, side: Side, progress raw: Double) -> (closed: CGPath, arc: CGPath) {
        let dims = bulgeDimensions(progress: raw)
        let horizontalEdge = !side.isHorizontal
        let span = horizontalEdge ? bounds.width : bounds.height
        let maxInward = horizontalEdge ? bounds.height : bounds.width
        let depth = min(dims.depth, maxInward)
        let length = min(dims.length, span)
        guard depth > 0.05, length > 1 else {
            return (CGMutablePath(), CGMutablePath())
        }

        let half = length / 2
        let mid = span / 2
        let u0 = mid - half
        let u1 = mid + half
        let k1: CGFloat = 0.48
        let k2: CGFloat = 0.36

        func pt(_ u: CGFloat, _ v: CGFloat) -> CGPoint {
            switch side {
            case .left: return CGPoint(x: v, y: u)
            case .right: return CGPoint(x: bounds.width - v, y: u)
            case .top: return CGPoint(x: u, y: bounds.height - v)
            case .bottom: return CGPoint(x: u, y: v)
            }
        }

        let arc = CGMutablePath()
        arc.move(to: pt(u0, 0))
        arc.addCurve(to: pt(mid, depth),
                     control1: pt(u0 + k1 * half, 0),
                     control2: pt(mid - k2 * half, depth))
        arc.addCurve(to: pt(u1, 0),
                     control1: pt(mid + k2 * half, depth),
                     control2: pt(u1 - k1 * half, 0))

        let closed = arc.mutableCopy()!
        closed.closeSubpath()
        return (closed, arc)
    }

    /// Distinguishes an edge-push `.enter` (at the display edge) from a mid-screen ⌃⌥⌘L jump
    /// without needing any wire-protocol change.
    static func isEdgeEntry(at p: CGPoint, side: Side, displays: [CGRect], tolerance: CGFloat = 16) -> Bool {
        let q = Displays.clamp(p, displays)
        guard let d = Displays.display(at: q, displays) else { return true }
        switch side {
        case .left: return q.x - d.minX <= tolerance
        case .right: return d.maxX - q.x <= tolerance
        case .top: return q.y - d.minY <= tolerance
        case .bottom: return d.maxY - q.y <= tolerance
        }
    }

    static func shouldShowJumpHalo(crossedMac: Bool, crossedDisplay: Bool) -> Bool {
        crossedMac || crossedDisplay
    }

    /// CoreGraphics global rect for an arrival ring window centered at `p`, sized for max scale so it never clips.
    static func ringWindowRect(centeredAt p: CGPoint, style: ArrivalRingStyle) -> CGRect {
        let margin = ceil(style.radius * ArrivalRingStyle.endScale + style.lineWidth + 2)
        let size = margin * 2
        return CGRect(x: p.x - margin, y: p.y - margin, width: size, height: size)
    }
}

/// Borderless non-activating overlay panel that never lets AppKit clamp it below the menu bar.
private final class OverlayPanel: NSPanel {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    static func make(contentView: NSView, size: CGSize) -> OverlayPanel {
        let w = OverlayPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        w.isFloatingPanel = true
        w.hidesOnDeactivate = false
        w.becomesKeyOnlyIfNeeded = true
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.level = .screenSaver
        w.ignoresMouseEvents = true
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        w.contentView = contentView
        return w
    }

    /// `existing` (or a new panel hosting `contentView`) moved to `rect`, in CoreGraphics global
    /// coordinates. Resizes only when the size changed, so nudges just move the origin.
    static func positioned(_ existing: OverlayPanel?, contentView: NSView, at rect: CGRect) -> OverlayPanel {
        let w = existing ?? make(contentView: contentView, size: rect.size)
        if w.frame.size != rect.size {
            w.setContentSize(rect.size)
        }
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        w.setFrameOrigin(NSPoint(x: rect.minX, y: primaryHeight - rect.maxY))
        return w
    }
}

/// Main thread only.
final class EdgeOverlay {
    static let reduceMotionFadeDuration: TimeInterval = 0.15

    let style: EdgeOverlayStyle
    private var window: OverlayPanel?
    private let view: EdgeOverlayView
    private lazy var driver = SpringDriver(view: view) { [weak self] dt in self?.tick(dt) ?? false }
    private lazy var ring = ArrivalRing()
    private var state = EdgeFeedbackState()
    private let staleWork = DelayedAction()
    private var isWindowVisible = false
    private var isFadingOut = false
    private var fadeToken: UInt64 = 0
    private var lastSide: Side = .left
    private var accessibilityObserver: NSObjectProtocol?

    init(style: EdgeOverlayStyle = .target) {
        self.style = style
        self.view = EdgeOverlayView(style: style)
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleAccessibilityChange()
        }
    }

    deinit {
        staleWork.cancel()
        driver.stop()
        if let obs = accessibilityObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
    }

    func update(at p: CGPoint, side: Side, progress: Double) {
        let reduceMotion = Motion.reduceMotion
        let wasActive = state.isActive
        state.update(progress: progress, reduceMotion: reduceMotion)

        if reduceMotion {
            handleReduceMotionUpdate(at: p, side: side, wasActive: wasActive)
            return
        }

        if !state.isShowing {
            staleWork.cancel()
            if isWindowVisible { orderOutWindow() }
            return
        }

        guard let rect = EdgeOverlayGeometry.windowRect(at: p, side: side, style: style, displays: Displays.current()) else {
            retract()
            return
        }

        lastSide = side
        cancelReduceMotionFade()
        positionWindow(rect: rect)
        render(progress: state.spring.value)
        showWindowIfNeeded()

        if !state.spring.isSettled { driver.start() }
        if state.isActive {
            armStaleTimer()
        } else {
            staleWork.cancel()
        }
    }

    func retract() {
        staleWork.cancel()
        guard isWindowVisible || state.isShowing else { return }

        if Motion.reduceMotion {
            state.retract()
            startReduceMotionFadeOut()
            return
        }

        state.retract()
        if state.isSettledAtRest {
            orderOutWindow()
        } else {
            driver.start()
        }
    }

    func breakthrough(at p: CGPoint) {
        retract()
        ring.play(at: p, style: .breakthrough)
    }

    func jumpHalo(at p: CGPoint) {
        retract()
        ring.play(at: p, style: .jumpHalo)
    }

    func hide() {
        staleWork.cancel()
        fadeToken &+= 1
        isFadingOut = false
        driver.stop()
        state.reset()
        ring.hide()
        orderOutWindow()
    }

    private func handleReduceMotionUpdate(at p: CGPoint, side: Side, wasActive: Bool) {
        driver.stop()
        if !state.isActive {
            staleWork.cancel()
            if isWindowVisible {
                startReduceMotionFadeOut()
            } else {
                state.reset()
            }
            return
        }

        guard let rect = EdgeOverlayGeometry.windowRect(at: p, side: side, style: style, displays: Displays.current()) else {
            startReduceMotionFadeOut()
            return
        }

        lastSide = side
        positionWindow(rect: rect)
        render(progress: state.spring.value)

        let wasHidden = !isWindowVisible
        let needsFadeIn = wasHidden || isFadingOut || !wasActive
        if wasHidden {
            view.setLayerOpacityImmediate(0.0)
        }
        showWindowIfNeeded()
        if needsFadeIn {
            fadeToken &+= 1
            isFadingOut = false
            view.animateLayerOpacity(from: wasHidden ? 0.0 : nil, to: 1.0, duration: Self.reduceMotionFadeDuration)
        }
        armStaleTimer()
    }

    private func startReduceMotionFadeOut() {
        guard isWindowVisible else {
            state.reset()
            return
        }
        guard !isFadingOut else { return }
        isFadingOut = true
        fadeToken &+= 1
        let token = fadeToken
        view.animateLayerOpacity(from: nil, to: 0.0, duration: Self.reduceMotionFadeDuration)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.reduceMotionFadeDuration + 0.02) { [weak self] in
            guard let self, self.fadeToken == token else { return }
            self.state.reset()
            self.orderOutWindow()
        }
    }

    private func cancelReduceMotionFade() {
        if isFadingOut || (view.layer?.opacity ?? 1) < 1 {
            fadeToken &+= 1
            isFadingOut = false
            view.setLayerOpacityImmediate(1.0)
        }
    }

    private func handleAccessibilityChange() {
        guard isWindowVisible else { return }
        if Motion.reduceMotion {
            driver.stop()
            if state.isActive {
                state.spring.snap()
                render(progress: state.spring.value)
            } else {
                startReduceMotionFadeOut()
            }
        } else {
            cancelReduceMotionFade()
            render(progress: state.spring.value)
            if !state.spring.isSettled { driver.start() }
        }
    }

    private func tick(_ dt: Double) -> Bool {
        let keepRunning = state.step(dt)
        render(progress: state.spring.value)
        if state.isSettledAtRest {
            orderOutWindow()
            return false
        }
        return keepRunning
    }

    private func armStaleTimer() {
        staleWork.schedule(after: EdgeFeedbackState.staleTimeout) { [weak self] in self?.retract() }
    }

    private func positionWindow(rect: CGRect) {
        window = OverlayPanel.positioned(window, contentView: view, at: rect)
    }

    private func showWindowIfNeeded() {
        guard !isWindowVisible, let w = window else { return }
        w.orderFrontRegardless()
        isWindowVisible = true
    }

    private func orderOutWindow() {
        driver.stop()
        isFadingOut = false
        isWindowVisible = false
        window?.orderOut(nil)
    }

    private func render(progress: Double) {
        view.render(side: lastSide, progress: progress, reduceTransparency: Motion.reduceTransparency)
    }
}

private final class EdgeOverlayView: NSView {
    private let style: EdgeOverlayStyle
    private let rootLayer = CALayer()

    private let fillLayer = CAShapeLayer()
    private let highlightLayer = CAShapeLayer()
    private let highlightMaskLayer = CAShapeLayer()

    private let gradientLayer = CAGradientLayer()
    private let gradientMaskLayer = CAGradientLayer()
    private let solidLineLayer = CALayer()

    private var lastSide: Side = .left
    private var lastProgress: Double = 0
    private var lastReduceTransparency = false

    init(style: EdgeOverlayStyle) {
        self.style = style
        super.init(frame: .zero)
        // Setting `layer` before `wantsLayer = true` makes this a true layer-hosting view.
        layer = rootLayer
        wantsLayer = true

        switch style {
        case .target:
            fillLayer.strokeColor = nil
            highlightLayer.fillColor = nil
            highlightLayer.lineCap = .round
            highlightLayer.mask = highlightMaskLayer
            rootLayer.addSublayer(fillLayer)
            rootLayer.addSublayer(highlightLayer)
        case .source:
            gradientMaskLayer.colors = [
                NSColor.clear.cgColor,
                NSColor.black.cgColor,
                NSColor.black.cgColor,
                NSColor.clear.cgColor,
            ]
            gradientMaskLayer.locations = [0.0, 0.25, 0.75, 1.0]
            gradientLayer.locations = [0.0, 1.0]
            gradientLayer.mask = gradientMaskLayer
            solidLineLayer.cornerRadius = 1
            solidLineLayer.isHidden = true
            rootLayer.addSublayer(gradientLayer)
            rootLayer.addSublayer(solidLineLayer)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        render(side: lastSide, progress: lastProgress, reduceTransparency: lastReduceTransparency)
    }

    func setLayerOpacityImmediate(_ value: Float) {
        CATransaction.withoutActions {
            rootLayer.removeAnimation(forKey: "opacity")
            rootLayer.opacity = value
        }
    }

    func animateLayerOpacity(from explicitFrom: Float?, to target: Float, duration: TimeInterval) {
        let current = explicitFrom ?? rootLayer.presentation()?.opacity ?? rootLayer.opacity
        setLayerOpacityImmediate(target)
        let fade = CABasicAnimation.fade(from: current, to: target, duration: duration,
                                         timing: CAMediaTimingFunction(name: .easeOut))
        rootLayer.add(fade, forKey: "opacity")
    }

    func render(side: Side, progress raw: Double, reduceTransparency: Bool) {
        lastSide = side
        lastProgress = raw
        lastReduceTransparency = reduceTransparency

        let p = min(max(raw, 0), 1)
        let scale = backingScale

        CATransaction.withoutActions {
            switch style {
            case .target:
                renderTargetBulge(side: side, progress: p, scale: scale, reduceTransparency: reduceTransparency)
            case .source:
                renderSourceGlow(side: side, progress: p, scale: scale, reduceTransparency: reduceTransparency)
            }
        }
    }

    private func renderTargetBulge(side: Side, progress p: Double, scale: CGFloat, reduceTransparency: Bool) {
        let b = bounds
        fillLayer.frame = b
        highlightLayer.frame = b
        highlightMaskLayer.frame = b
        fillLayer.contentsScale = scale
        highlightLayer.contentsScale = scale
        highlightMaskLayer.contentsScale = scale

        let paths = EdgeOverlayGeometry.bellCurvePaths(in: b, side: side, progress: p)
        fillLayer.path = paths.closed
        highlightLayer.path = paths.arc
        highlightMaskLayer.path = paths.closed

        let visibility = CGFloat(min(p / EdgeFeedbackState.showThreshold, 1))
        let baseAlpha: CGFloat = reduceTransparency ? 0.92 : (0.30 + 0.50 * CGFloat(p))
        fillLayer.fillColor = resolvedAccent(alpha: baseAlpha * visibility)

        // Centered 2 px stroke masked to the interior leaves an exact 1 px inner highlight.
        highlightLayer.lineWidth = 2.0 / scale
        highlightLayer.strokeColor = NSColor.white.withAlphaComponent(0.35 * visibility).cgColor
    }

    private func renderSourceGlow(side: Side, progress p: Double, scale: CGFloat, reduceTransparency: Bool) {
        let b = bounds
        let visible = p > 0.001
        let visibility = CGFloat(min(p / EdgeFeedbackState.showThreshold, 1))

        if reduceTransparency {
            gradientLayer.isHidden = true
            solidLineLayer.isHidden = !visible
            solidLineLayer.contentsScale = scale
            solidLineLayer.backgroundColor = resolvedAccent(alpha: 1.0)
            solidLineLayer.opacity = Float(visibility)

            let thickness: CGFloat = 2
            let horizontalEdge = !side.isHorizontal
            let span = horizontalEdge ? b.width : b.height
            let lineLen = min(50 + 50 * CGFloat(p), span)
            let inset = (span - lineLen) / 2
            switch side {
            case .left: solidLineLayer.frame = CGRect(x: 0, y: inset, width: thickness, height: lineLen)
            case .right: solidLineLayer.frame = CGRect(x: b.width - thickness, y: inset, width: thickness, height: lineLen)
            case .top: solidLineLayer.frame = CGRect(x: inset, y: b.height - thickness, width: lineLen, height: thickness)
            case .bottom: solidLineLayer.frame = CGRect(x: inset, y: 0, width: lineLen, height: thickness)
            }
            return
        }

        solidLineLayer.isHidden = true
        gradientLayer.isHidden = !visible
        gradientLayer.frame = b
        gradientMaskLayer.frame = b
        gradientLayer.contentsScale = scale
        gradientMaskLayer.contentsScale = scale

        // AppKit CALayers are non-flipped: (0,0) bottom-left, (1,1) top-right.
        switch side {
        case .left:
            gradientLayer.startPoint = CGPoint(x: 0, y: 0.5)
            gradientLayer.endPoint = CGPoint(x: 1, y: 0.5)
            gradientMaskLayer.startPoint = CGPoint(x: 0.5, y: 0)
            gradientMaskLayer.endPoint = CGPoint(x: 0.5, y: 1)
        case .right:
            gradientLayer.startPoint = CGPoint(x: 1, y: 0.5)
            gradientLayer.endPoint = CGPoint(x: 0, y: 0.5)
            gradientMaskLayer.startPoint = CGPoint(x: 0.5, y: 0)
            gradientMaskLayer.endPoint = CGPoint(x: 0.5, y: 1)
        case .top:
            gradientLayer.startPoint = CGPoint(x: 0.5, y: 1)
            gradientLayer.endPoint = CGPoint(x: 0.5, y: 0)
            gradientMaskLayer.startPoint = CGPoint(x: 0, y: 0.5)
            gradientMaskLayer.endPoint = CGPoint(x: 1, y: 0.5)
        case .bottom:
            gradientLayer.startPoint = CGPoint(x: 0.5, y: 0)
            gradientLayer.endPoint = CGPoint(x: 0.5, y: 1)
            gradientMaskLayer.startPoint = CGPoint(x: 0, y: 0.5)
            gradientMaskLayer.endPoint = CGPoint(x: 1, y: 0.5)
        }

        let peakAlpha = (0.25 + 0.70 * CGFloat(p)) * visibility
        gradientLayer.colors = [resolvedAccent(alpha: peakAlpha), resolvedAccent(alpha: 0)]
    }

    private func resolvedAccent(alpha: CGFloat) -> CGColor {
        resolvedCGColor(NSColor.controlAccentColor.withAlphaComponent(alpha))
    }
}

/// Main thread only.
private final class ArrivalRing {
    private var window: OverlayPanel?
    private let view = ArrivalRingView()
    private var generation: UInt64 = 0

    func play(at p: CGPoint, style: ArrivalRingStyle) {
        generation &+= 1
        let gen = generation
        let rect = EdgeOverlayGeometry.ringWindowRect(centeredAt: p, style: style)
        let w = OverlayPanel.positioned(window, contentView: view, at: rect)
        window = w
        w.orderFrontRegardless()

        let reduceMotion = Motion.reduceMotion
        let duration = reduceMotion ? ArrivalRingStyle.reduceMotionDuration : style.duration
        view.play(radius: style.radius, lineWidth: style.lineWidth, duration: duration, reduceMotion: reduceMotion)

        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.03) { [weak self] in
            guard let self, self.generation == gen else { return }
            self.hide()
        }
    }

    func hide() {
        generation &+= 1
        view.reset()
        window?.orderOut(nil)
    }
}

private final class ArrivalRingView: NSView {
    private let rootLayer = CALayer()
    private let ringLayer = CAShapeLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        layer = rootLayer
        wantsLayer = true
        ringLayer.fillColor = nil
        ringLayer.opacity = 0
        rootLayer.addSublayer(ringLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func play(radius: CGFloat, lineWidth: CGFloat, duration: TimeInterval, reduceMotion: Bool) {
        let scale = backingScale
        let diameter = radius * 2
        let accent = resolvedCGColor(NSColor.controlAccentColor)

        CATransaction.withoutActions {
            ringLayer.removeAllAnimations()
            ringLayer.contentsScale = scale
            ringLayer.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
            ringLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
            ringLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            ringLayer.path = CGPath(ellipseIn: ringLayer.bounds, transform: nil)
            ringLayer.strokeColor = accent
            ringLayer.lineWidth = lineWidth
            ringLayer.opacity = ArrivalRingStyle.endOpacity
            ringLayer.transform = reduceMotion
                ? CATransform3DIdentity
                : CATransform3DMakeScale(ArrivalRingStyle.endScale, ArrivalRingStyle.endScale, 1)
        }

        let timing = CAMediaTimingFunction(name: .easeOut)
        if reduceMotion {
            ringLayer.add(CABasicAnimation.fade(from: ArrivalRingStyle.startOpacity, to: ArrivalRingStyle.endOpacity,
                                                duration: duration, timing: timing), forKey: "ring")
        } else {
            let scaleAnim = CABasicAnimation(keyPath: "transform.scale")
            scaleAnim.fromValue = ArrivalRingStyle.startScale
            scaleAnim.toValue = ArrivalRingStyle.endScale

            let fadeAnim = CABasicAnimation.fade(from: ArrivalRingStyle.startOpacity, to: ArrivalRingStyle.endOpacity)

            let group = CAAnimationGroup()
            group.animations = [scaleAnim, fadeAnim]
            group.duration = duration
            group.timingFunction = timing
            ringLayer.add(group, forKey: "ring")
        }
    }

    func reset() {
        CATransaction.withoutActions {
            ringLayer.removeAllAnimations()
            ringLayer.opacity = 0
            ringLayer.transform = CATransform3DIdentity
        }
    }
}

final class LatencyStats {
    private let lock = NSLock()
    private var samples: [Double] = []
    private var next = 0
    private let capacity = 1000

    func add(rttNs: UInt64) {
        let ms = Double(rttNs) / 1e6
        lock.withLock {
            if samples.count < capacity { samples.append(ms) } else { samples[next] = ms }
            next = (next + 1) % capacity
        }
    }

    func reset() { lock.withLock { samples = []; next = 0 } }

    func summary() -> String? {
        let s = lock.withLock { samples.sorted() }
        guard !s.isEmpty else { return nil }
        func pct(_ p: Double) -> Double { s[min(s.count - 1, Int(Double(s.count) * p))] / 2 }
        return String(format: "One-way ≈ %.1f ms (p95 %.1f, max %.1f) · %d pings",
                      pct(0.5), pct(0.95), s.last! / 2, s.count)
    }
}
