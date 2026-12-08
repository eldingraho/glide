import AppKit
import QuartzCore

extension CATransaction {
    static func withoutActions(_ body: () -> Void) {
        begin()
        setDisableActions(true)
        body()
        commit()
    }
}

extension CABasicAnimation {
    /// Defaults match Core Animation's own (0 = inherit, nil = linear), so an animation inside a group inherits its timing.
    static func fade(from: Float, to: Float, duration: TimeInterval = 0,
                     timing: CAMediaTimingFunction? = nil) -> CABasicAnimation {
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = from
        a.toValue = to
        a.duration = duration
        a.timingFunction = timing
        return a
    }
}

extension NSView {
    var backingScale: CGFloat { window?.backingScaleFactor ?? 2.0 }

    func constraintsPinning(to container: NSView, inset: CGFloat = 0) -> [NSLayoutConstraint] {
        [
            leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: inset),
            trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -inset),
            topAnchor.constraint(equalTo: container.topAnchor, constant: inset),
            bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -inset),
        ]
    }

    func resolvedCGColor(_ color: @autoclosure () -> NSColor) -> CGColor {
        var cg: CGColor!
        effectiveAppearance.performAsCurrentDrawingAppearance { cg = color().cgColor }
        return cg
    }
}

extension NSStackView {
    static func windowColumn(_ views: [NSView]) -> NSStackView {
        let s = NSStackView(views: views)
        s.orientation = .vertical
        s.alignment = .leading
        s.spacing = 12
        s.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 16, right: 20)
        s.translatesAutoresizingMaskIntoConstraints = false
        return s
    }

    static func row(_ views: [NSView], spacing: CGFloat? = nil,
                    alignment: NSLayoutConstraint.Attribute? = nil) -> NSStackView {
        let s = NSStackView(views: views)
        s.orientation = .horizontal
        if let spacing { s.spacing = spacing }
        if let alignment { s.alignment = alignment }
        return s
    }
}

extension NSWindow {
    /// Kept (not released) when closed so its controller can reopen it.
    static func makeContentWindow(title: String, size: NSSize, styleMask: NSWindow.StyleMask) -> NSWindow {
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: styleMask,
                         backing: .buffered, defer: false)
        w.title = title
        w.isReleasedWhenClosed = false
        return w
    }

    func setPinnedContent(_ stack: NSStackView, fullWidth: [NSView], extra: [NSLayoutConstraint] = []) {
        let content = NSView()
        content.addSubview(stack)
        let inset = -(stack.edgeInsets.left + stack.edgeInsets.right)
        NSLayoutConstraint.activate(stack.constraintsPinning(to: content) + fullWidth.map { $0.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: inset) } + extra)
        contentView = content
        center()
    }
}

extension NSWindowController {
    func present() {
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }
}
