import AppKit

struct Spring {
    var value: Double
    var velocity: Double = 0
    var target: Double
    var attack: Double
    var release: Double

    init(value: Double = 0, attack: Double = 0.12, release: Double = 0.30) {
        self.value = value
        target = value
        self.attack = attack
        self.release = release
    }

    /// Largest step integrated at once; a stalled frame resumes instead of teleporting.
    static let maxStep = 1.0 / 30

    var isSettled: Bool { abs(value - target) < 0.001 && abs(velocity) < 0.01 }

    mutating func step(_ dt: Double) {
        let dt = min(max(dt, 0), Self.maxStep)
        guard dt > 0 else { return }
        let duration = target >= value ? attack : release
        let w = 2 * Double.pi / max(duration, 0.001)
        let x0 = value - target
        let c = velocity + w * x0
        let e = exp(-w * dt)
        value = target + (x0 + c * dt) * e
        velocity = (velocity - w * c * dt) * e
        if isSettled { value = target; velocity = 0 }
    }

    mutating func snap() { value = target; velocity = 0 }
}

/// `dt` comes from `targetTimestamp - timestamp`, never `duration` (which reflects the maximum
/// rate and would run springs at half speed when ProMotion throttles).
final class SpringDriver: NSObject {
    private weak var view: NSView?
    private var link: CADisplayLink?
    private let tick: (Double) -> Bool

    init(view: NSView, tick: @escaping (Double) -> Bool) {
        self.view = view
        self.tick = tick
    }

    func start() {
        guard link == nil, let view else { return }
        let l = view.displayLink(target: self, selector: #selector(frame(_:)))
        l.add(to: .main, forMode: .common)
        link = l
    }

    func stop() {
        link?.invalidate() // the link retains its target; invalidating breaks the cycle
        link = nil
    }

    @objc private func frame(_ l: CADisplayLink) {
        if !tick(l.targetTimestamp - l.timestamp) { stop() }
    }
}

/// Read on the main thread.
enum Motion {
    static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    static var reduceTransparency: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency }
}
