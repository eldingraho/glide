import CoreGraphics

protocol TestGeometry {}

extension TestGeometry {
    static func r(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect { CGRect(x: x, y: y, width: w, height: h) }
    static func neg(_ p: CGPoint) -> CGPoint { CGPoint(x: -p.x, y: -p.y) }
    static func mirror(_ l: Layout) -> Layout { Layout(local: l.peer, peer: l.local, offset: l.offset.map(neg)) }
    static func overlaps(_ l: Layout) -> Bool {
        l.local.contains { a in l.placedPeer.contains { $0.intersection(a).width > 0 && $0.intersection(a).height > 0 } }
    }

    static var one: [CGRect] { [r(0, 0, 1440, 900)] }
    static var sideBySide: [CGRect] { [r(0, 0, 1440, 900), r(1440, 0, 1440, 900)] }
    static var stepped: [CGRect] { [r(0, 0, 2560, 1440), r(2560, 458, 1512, 982)] }
    static var stacked: [CGRect] { [r(0, 0, 1512, 982), r(-200, -1080, 1920, 1080)] }
    static var laptop: [CGRect] { [r(0, 0, 1512, 982)] }
    static var peerTwo: [CGRect] { [r(0, 0, 1512, 982), r(-1920, -100, 1920, 1080)] }
}
