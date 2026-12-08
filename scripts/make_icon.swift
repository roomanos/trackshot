import AppKit
import CoreGraphics

// Renders the TrackShot app icon (gradient squircle + white pointer + record dot)
// at all required sizes into an .iconset, then the caller runs `iconutil`.

func drawIcon(size S: CGFloat) -> CGImage {
    let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: Int(S), height: Int(S),
                        bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .high

    // Rounded-rect "squircle" body with padding.
    let pad = S * 0.085
    let rect = CGRect(x: pad, y: pad, width: S - pad * 2, height: S - pad * 2)
    let radius = rect.width * 0.2237
    let body = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    // Soft drop shadow under the body.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -S * 0.012), blur: S * 0.03,
                  color: CGColor(colorSpace: srgb, components: [0, 0, 0, 0.35])!)
    ctx.addPath(body)
    ctx.setFillColor(CGColor(colorSpace: srgb, components: [0.1, 0.1, 0.1, 1])!)
    ctx.fillPath()
    ctx.restoreGState()

    // Gradient fill.
    ctx.saveGState()
    ctx.addPath(body)
    ctx.clip()
    let colors = [
        CGColor(colorSpace: srgb, components: [0.28, 0.14, 0.78, 1])!,
        CGColor(colorSpace: srgb, components: [0.72, 0.26, 0.68, 1])!,
    ] as CFArray
    let grad = CGGradient(colorsSpace: srgb, colors: colors, locations: [0, 1])!
    ctx.drawLinearGradient(grad, start: CGPoint(x: rect.minX, y: rect.maxY),
                           end: CGPoint(x: rect.maxX, y: rect.minY), options: [])
    // Top glossy highlight.
    let hi = [
        CGColor(colorSpace: srgb, components: [1, 1, 1, 0.18])!,
        CGColor(colorSpace: srgb, components: [1, 1, 1, 0])!,
    ] as CFArray
    let gloss = CGGradient(colorsSpace: srgb, colors: hi, locations: [0, 1])!
    ctx.drawLinearGradient(gloss, start: CGPoint(x: rect.midX, y: rect.maxY),
                           end: CGPoint(x: rect.midX, y: rect.midY), options: [])
    ctx.restoreGState()

    // White pointer arrow. Defined in a unit box with y DOWN, then mapped
    // into an on-icon rect with a flip.
    let arrow: [(CGFloat, CGFloat)] = [
        (0.00, 0.00), (0.00, 0.72), (0.19, 0.56),
        (0.31, 0.83), (0.42, 0.79), (0.30, 0.52), (0.52, 0.52),
    ]
    let aW = S * 0.34, aH = S * 0.46
    let aX = S * 0.34, aTop = S * 0.28   // top-left of arrow box, y-up coords for the box top
    func map(_ p: (CGFloat, CGFloat)) -> CGPoint {
        CGPoint(x: aX + p.0 * aW, y: (S - aTop) - p.1 * aH)
    }
    let path = CGMutablePath()
    path.move(to: map(arrow[0]))
    for p in arrow.dropFirst() { path.addLine(to: map(p)) }
    path.closeSubpath()

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -S * 0.008), blur: S * 0.02,
                  color: CGColor(colorSpace: srgb, components: [0, 0, 0, 0.4])!)
    ctx.addPath(path)
    ctx.setFillColor(CGColor(colorSpace: srgb, components: [1, 1, 1, 1])!)
    ctx.fillPath()
    ctx.restoreGState()
    // Thin dark rim for contrast.
    ctx.addPath(path)
    ctx.setLineWidth(max(1, S * 0.006))
    ctx.setStrokeColor(CGColor(colorSpace: srgb, components: [0.12, 0.06, 0.22, 0.5])!)
    ctx.strokePath()

    // Red record dot near the pointer tip's lower-right.
    let dotR = S * 0.075
    let dot = CGRect(x: S * 0.60 - dotR, y: S * 0.30 - dotR, width: dotR * 2, height: dotR * 2)
    ctx.setShadow(offset: .zero, blur: S * 0.03,
                  color: CGColor(colorSpace: srgb, components: [0.95, 0.2, 0.2, 0.8])!)
    ctx.setFillColor(CGColor(colorSpace: srgb, components: [0.96, 0.24, 0.26, 1])!)
    ctx.fillEllipse(in: dot)

    return ctx.makeImage()!
}

func writePNG(_ image: CGImage, to path: String) {
    let rep = NSBitmapImageRep(cgImage: image)
    let data = rep.representation(using: .png, properties: [:])!
    try! data.write(to: URL(fileURLWithPath: path))
}

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "./AppIcon.iconset"
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

let specs: [(String, CGFloat)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32),
    ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256),
    ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]
for (name, px) in specs {
    writePNG(drawIcon(size: px), to: "\(outDir)/\(name).png")
}
print("iconset written to \(outDir)")
