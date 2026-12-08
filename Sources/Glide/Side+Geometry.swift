import CoreGraphics

enum EdgeTolerance {
    static let atMinEdge: CGFloat = 0.5
    /// WindowServer pins the cursor one point inside right/bottom edges, so this is looser.
    static let atMaxEdge: CGFloat = 1.5
    static let seam: CGFloat = 1
}

extension Side {
    var isHorizontal: Bool { self == .left || self == .right }

    func along(_ p: CGPoint) -> CGFloat { isHorizontal ? p.y : p.x }

    func isAtEdge(_ p: CGPoint, of d: CGRect) -> Bool {
        switch self {
        case .left: return p.x <= d.minX + EdgeTolerance.atMinEdge
        case .right: return p.x >= d.maxX - EdgeTolerance.atMaxEdge
        case .top: return p.y <= d.minY + EdgeTolerance.atMinEdge
        case .bottom: return p.y >= d.maxY - EdgeTolerance.atMaxEdge
        }
    }
}
