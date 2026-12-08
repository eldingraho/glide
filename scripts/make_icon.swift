#!/usr/bin/env swift

import AppKit
import CoreGraphics
import Foundation

func squirclePath(in rect: CGRect, cornerRadius r: CGFloat) -> CGPath {
    let path = CGMutablePath()
    let minX = rect.minX, maxX = rect.maxX
    let minY = rect.minY, maxY = rect.maxY
    let k: CGFloat = r * 1.28
    let c: CGFloat = r * 0.44

    path.move(to: CGPoint(x: minX + k, y: maxY))
    path.addLine(to: CGPoint(x: maxX - k, y: maxY))
    path.addCurve(to: CGPoint(x: maxX, y: maxY - k),
                  control1: CGPoint(x: maxX - c, y: maxY),
                  control2: CGPoint(x: maxX, y: maxY - c))

    path.addLine(to: CGPoint(x: maxX, y: minY + k))
    path.addCurve(to: CGPoint(x: maxX - k, y: minY),
                  control1: CGPoint(x: maxX, y: minY + c),
                  control2: CGPoint(x: maxX - c, y: minY))

    path.addLine(to: CGPoint(x: minX + k, y: minY))
    path.addCurve(to: CGPoint(x: minX, y: minY + k),
                  control1: CGPoint(x: minX + c, y: minY),
                  control2: CGPoint(x: minX, y: minY + c))

    path.addLine(to: CGPoint(x: minX, y: maxY - k))
    path.addCurve(to: CGPoint(x: minX + k, y: maxY),
                  control1: CGPoint(x: minX, y: maxY - c),
                  control2: CGPoint(x: minX + c, y: maxY))

    path.closeSubpath()
    return path
}

func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
    CGColor(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, components: [r / 255, g / 255, b / 255, a])!
}

func drawLinearGradient(_ ctx: CGContext, colors: [CGColor], locations: [CGFloat], start: CGPoint, end: CGPoint) {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let grad = CGGradient(colorsSpace: cs, colors: colors as CFArray, locations: locations)!
    ctx.drawLinearGradient(grad, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}

func drawRadialGradient(_ ctx: CGContext, colors: [CGColor], locations: [CGFloat], center: CGPoint, radius: CGFloat) {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let grad = CGGradient(colorsSpace: cs, colors: colors as CFArray, locations: locations)!
    ctx.drawRadialGradient(grad, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [.drawsAfterEndLocation])
}

func renderIcon(pixelSize: Int) -> CGImage {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil,
        width: pixelSize,
        height: pixelSize,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!

    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    let scale = CGFloat(pixelSize) / 1024.0
    ctx.scaleBy(x: scale, y: scale)

    let tileRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let tilePath = squirclePath(in: tileRect, cornerRadius: 182)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 34, color: rgba(0, 6, 20, 0.42))
    ctx.addPath(tilePath)
    ctx.setFillColor(rgba(14, 21, 44, 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(tilePath)
    ctx.clip()

    drawLinearGradient(
        ctx,
        colors: [rgba(24, 38, 78), rgba(13, 21, 46), rgba(9, 14, 31)],
        locations: [0.0, 0.55, 1.0],
        start: CGPoint(x: 512, y: 924),
        end: CGPoint(x: 512, y: 100)
    )

    ctx.saveGState()
    drawRadialGradient(
        ctx,
        colors: [rgba(59, 130, 246, 0.30), rgba(59, 130, 246, 0.0)],
        locations: [0.0, 1.0],
        center: CGPoint(x: 290, y: 540),
        radius: 420
    )
    drawRadialGradient(
        ctx,
        colors: [rgba(16, 224, 170, 0.28), rgba(16, 224, 170, 0.0)],
        locations: [0.0, 1.0],
        center: CGPoint(x: 720, y: 510),
        radius: 430
    )
    drawRadialGradient(
        ctx,
        colors: [rgba(45, 240, 195, 0.34), rgba(34, 211, 238, 0.08), rgba(34, 211, 238, 0.0)],
        locations: [0.0, 0.45, 1.0],
        center: CGPoint(x: 512, y: 512),
        radius: 260
    )
    ctx.restoreGState()

    let leftRect = CGRect(x: 176, y: 362, width: 318, height: 300)
    let rightRect = CGRect(x: 530, y: 362, width: 318, height: 300)
    let screenRadius: CGFloat = 38

    let leftPath = CGPath(roundedRect: leftRect, cornerWidth: screenRadius, cornerHeight: screenRadius, transform: nil)
    let rightPath = CGPath(roundedRect: rightRect, cornerWidth: screenRadius, cornerHeight: screenRadius, transform: nil)

    for p in [leftPath, rightPath] {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -16), blur: 30, color: rgba(0, 4, 16, 0.48))
        ctx.addPath(p)
        ctx.setFillColor(rgba(15, 24, 52, 0.85))
        ctx.fillPath()
        ctx.restoreGState()
    }

    ctx.saveGState()
    ctx.addPath(leftPath)
    ctx.clip()
    drawLinearGradient(
        ctx,
        colors: [rgba(76, 134, 255, 0.36), rgba(36, 68, 152, 0.24), rgba(18, 34, 84, 0.32)],
        locations: [0.0, 0.55, 1.0],
        start: CGPoint(x: leftRect.minX, y: leftRect.maxY),
        end: CGPoint(x: leftRect.maxX, y: leftRect.minY)
    )
    drawLinearGradient(
        ctx,
        colors: [rgba(255, 255, 255, 0.17), rgba(255, 255, 255, 0.0)],
        locations: [0.0, 1.0],
        start: CGPoint(x: leftRect.midX, y: leftRect.maxY),
        end: CGPoint(x: leftRect.midX, y: leftRect.midY + 35)
    )
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(rightPath)
    ctx.clip()
    drawLinearGradient(
        ctx,
        colors: [rgba(45, 226, 188, 0.36), rgba(20, 150, 156, 0.24), rgba(14, 72, 104, 0.32)],
        locations: [0.0, 0.55, 1.0],
        start: CGPoint(x: rightRect.minX, y: rightRect.maxY),
        end: CGPoint(x: rightRect.maxX, y: rightRect.minY)
    )
    drawRadialGradient(
        ctx,
        colors: [rgba(105, 255, 220, 0.58), rgba(45, 235, 195, 0.18), rgba(45, 235, 195, 0.0)],
        locations: [0.0, 0.45, 1.0],
        center: CGPoint(x: rightRect.minX, y: 512),
        radius: 150
    )
    drawLinearGradient(
        ctx,
        colors: [rgba(255, 255, 255, 0.17), rgba(255, 255, 255, 0.0)],
        locations: [0.0, 1.0],
        start: CGPoint(x: rightRect.midX, y: rightRect.maxY),
        end: CGPoint(x: rightRect.midX, y: rightRect.midY + 35)
    )
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(leftPath)
    ctx.setStrokeColor(rgba(175, 210, 255, 0.36))
    ctx.setLineWidth(4.0)
    ctx.strokePath()

    ctx.addPath(rightPath)
    ctx.setStrokeColor(rgba(135, 255, 230, 0.42))
    ctx.setLineWidth(4.0)
    ctx.strokePath()
    ctx.restoreGState()

    let seamMinY = leftRect.minY + screenRadius + 6
    let seamMaxY = leftRect.maxY - screenRadius - 6
    for edgeX in [leftRect.maxX, rightRect.minX] {
        ctx.saveGState()
        let glowRect = CGRect(x: edgeX - 5, y: seamMinY, width: 10, height: seamMaxY - seamMinY)
        let glowPath = CGPath(roundedRect: glowRect, cornerWidth: 5, cornerHeight: 5, transform: nil)
        ctx.setShadow(offset: .zero, blur: 18, color: rgba(52, 245, 185, 0.90))
        ctx.addPath(glowPath)
        ctx.clip()
        drawLinearGradient(
            ctx,
            colors: [
                rgba(52, 245, 185, 0.0),
                rgba(74, 250, 196, 0.92),
                rgba(220, 255, 245, 1.0),
                rgba(74, 250, 196, 0.92),
                rgba(52, 245, 185, 0.0),
            ],
            locations: [0.0, 0.22, 0.5, 0.78, 1.0],
            start: CGPoint(x: edgeX, y: seamMinY),
            end: CGPoint(x: edgeX, y: seamMaxY)
        )
        ctx.restoreGState()
    }

    let trails: [(y: CGFloat, x0: CGFloat, x1: CGFloat, h: CGFloat, alpha: CGFloat)] = [
        (560, 290, 562, 11, 0.52),
        (512, 224, 588, 15, 0.85),
        (464, 315, 552, 10, 0.45),
    ]
    for t in trails {
        ctx.saveGState()
        let trailRect = CGRect(x: t.x0, y: t.y - t.h / 2, width: t.x1 - t.x0, height: t.h)
        let trailPath = CGPath(roundedRect: trailRect, cornerWidth: t.h / 2, cornerHeight: t.h / 2, transform: nil)
        ctx.addPath(trailPath)
        ctx.clip()
        drawLinearGradient(
            ctx,
            colors: [
                rgba(110, 235, 255, 0.0),
                rgba(100, 245, 225, t.alpha * 0.65),
                rgba(235, 255, 252, t.alpha),
            ],
            locations: [0.0, 0.55, 1.0],
            start: CGPoint(x: t.x0, y: t.y),
            end: CGPoint(x: t.x1, y: t.y)
        )
        ctx.restoreGState()
    }

    let cursorPath = CGMutablePath()
    cursorPath.move(to: CGPoint(x: 0, y: 0))
    cursorPath.addLine(to: CGPoint(x: 0, y: -236))
    cursorPath.addLine(to: CGPoint(x: 54, y: -184))
    cursorPath.addLine(to: CGPoint(x: 92, y: -268))
    cursorPath.addLine(to: CGPoint(x: 124, y: -253))
    cursorPath.addLine(to: CGPoint(x: 86, y: -169))
    cursorPath.addLine(to: CGPoint(x: 158, y: -169))
    cursorPath.closeSubpath()

    var xform = CGAffineTransform.identity
    xform = xform.translatedBy(x: 552, y: 626)
    xform = xform.scaledBy(x: 0.94, y: 0.94)

    let transformedCursor = cursorPath.copy(using: &xform)!

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 26, color: rgba(4, 10, 26, 0.65))
    ctx.addPath(transformedCursor)
    ctx.setFillColor(rgba(255, 255, 255, 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(transformedCursor)
    ctx.setLineJoin(.round)
    ctx.setLineWidth(13.0)
    ctx.setStrokeColor(rgba(10, 20, 44, 0.85))
    ctx.strokePath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(transformedCursor)
    ctx.clip()
    drawLinearGradient(
        ctx,
        colors: [rgba(255, 255, 255), rgba(235, 246, 255)],
        locations: [0.0, 1.0],
        start: CGPoint(x: 552, y: 626),
        end: CGPoint(x: 690, y: 380)
    )
    ctx.restoreGState()

    ctx.saveGState()
    let innerRect = tileRect.insetBy(dx: 1.5, dy: 1.5)
    let innerPath = squirclePath(in: innerRect, cornerRadius: 180.5)
    ctx.addPath(innerPath)
    ctx.setLineWidth(3.0)
    ctx.setStrokeColor(rgba(255, 255, 255, 0.14))
    ctx.strokePath()
    ctx.restoreGState()

    ctx.restoreGState()

    return ctx.makeImage()!
}

func savePNG(_ image: CGImage, to url: URL) throws {
    let rep = NSBitmapImageRep(cgImage: image)
    guard let data = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "make_icon", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG"])
    }
    try data.write(to: url)
}

let args = CommandLine.arguments
var previewPath: String?
if let i = args.firstIndex(of: "--preview"), i + 1 < args.count {
    previewPath = args[i + 1]
}

let scriptURL = URL(fileURLWithPath: #filePath)
let repoRoot = scriptURL.deletingLastPathComponent().deletingLastPathComponent()
let resourcesDir = repoRoot.appendingPathComponent("Resources")
let icnsURL = resourcesDir.appendingPathComponent("AppIcon.icns")

let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("GlideIcon-\(UUID().uuidString)")
let iconsetDir = tmpDir.appendingPathComponent("AppIcon.iconset")
try FileManager.default.createDirectory(at: iconsetDir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmpDir) }

let sizes: [(name: String, px: Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

var cached: [Int: CGImage] = [:]
for entry in sizes {
    let img = cached[entry.px] ?? renderIcon(pixelSize: entry.px)
    cached[entry.px] = img
    try savePNG(img, to: iconsetDir.appendingPathComponent(entry.name))
}

if let previewPath {
    let img = cached[1024] ?? renderIcon(pixelSize: 1024)
    let url = URL(fileURLWithPath: previewPath)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try savePNG(img, to: url)
    print("Wrote preview: \(previewPath)")
}

let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", iconsetDir.path, "-o", icnsURL.path]
try proc.run()
proc.waitUntilExit()
guard proc.terminationStatus == 0 else {
    fputs("iconutil failed with status \(proc.terminationStatus)\n", stderr)
    exit(1)
}
print("Wrote \(icnsURL.path)")
