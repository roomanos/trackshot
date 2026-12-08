import AppKit
import CoreText
import CoreGraphics

// Generates the TrackShot brand kit: a premium "TS" monogram app icon
// (Adobe-monogram-inspired but original), App Store sizes, and social images.

let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: srgb, components: [r, g, b, a])!
}
func ctx(_ w: Int, _ h: Int) -> CGContext {
    let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                      space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.setAllowsAntialiasing(true); c.interpolationQuality = .high
    return c
}
func writePNG(_ image: CGImage, _ path: String) {
    let rep = NSBitmapImageRep(cgImage: image)
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}

// Brand gradient — matches the Roomanos family (coral-red, light top-left ->
// deep red bottom-right). #E7594B -> #C73C2E.
let brandStops: [CGColor] = [rgb(0.906, 0.349, 0.294), rgb(0.780, 0.235, 0.180)]
func brandGradient() -> CGGradient {
    CGGradient(colorsSpace: srgb, colors: brandStops as CFArray, locations: [0, 1])!
}

/// A filled glyph path for `s` at `pointSize`, sitting on the CoreText baseline (y = 0).
func glyphPath(_ s: String, pointSize: CGFloat, weight: NSFont.Weight) -> (path: CGMutablePath, bounds: CGRect) {
    let font = NSFont.systemFont(ofSize: pointSize, weight: weight) as CTFont
    let attr = NSAttributedString(string: s, attributes: [.font: font as Any])
    let line = CTLineCreateWithAttributedString(attr)
    let runs = CTLineGetGlyphRuns(line) as! [CTRun]
    let path = CGMutablePath()
    for run in runs {
        let runFont = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName as String] as! CTFont
        let count = CTRunGetGlyphCount(run)
        for i in 0..<count {
            var glyph = CGGlyph(); var pos = CGPoint()
            CTRunGetGlyphs(run, CFRange(location: i, length: 1), &glyph)
            CTRunGetPositions(run, CFRange(location: i, length: 1), &pos)
            if let gp = CTFontCreatePathForGlyph(runFont, glyph, nil) {
                path.addPath(gp, transform: CGAffineTransform(translationX: pos.x, y: pos.y))
            }
        }
    }
    return (path, path.boundingBoxOfPath)
}

// Adobe-Creative-Cloud-style icon palette, in the brand red:
//   - tile: a deep gradient shade of the brand red (dark, premium)
//   - frame: a thin bright brand-red rounded inner stroke (the Adobe signature)
//   - letters: the bright brand coral, subtly top-lit
let iconBgStops: [CGColor] = [rgb(0.185, 0.078, 0.068), rgb(0.098, 0.032, 0.028)]     // deep red tile
let iconLetterStops: [CGColor] = [rgb(0.949, 0.478, 0.388), rgb(0.906, 0.349, 0.294)] // #F27A63 -> #E7594B
let iconFrameColor: CGColor = rgb(0.906, 0.349, 0.294, 0.85)

/// "Ts" (capital T + lowercase s — the Adobe "Aa" pattern) as a single CGPath,
/// fit centered into `box` with breathing room.
func letterPath(in box: CGRect, inset: CGFloat, weight: NSFont.Weight) -> CGPath {
    let (glyphs, gb) = glyphPath("Ts", pointSize: 1000, weight: weight)
    let ib = box.insetBy(dx: box.width * inset, dy: box.height * inset)
    let scale = min(ib.width / gb.width, ib.height / gb.height)
    var fit = CGAffineTransform(translationX: ib.midX, y: ib.midY)
    fit = fit.scaledBy(x: scale, y: scale)
    fit = fit.translatedBy(x: -gb.midX, y: -gb.midY)
    let out = CGMutablePath()
    out.addPath(glyphs, transform: fit)
    return out
}

/// Draws the app icon — an Adobe-Creative-Cloud-style tile in the brand red:
/// a deep red rounded square, a thin bright inner frame, and a bright coral
/// "Ts" (capital T + lowercase s) centered with generous breathing room.
func drawIcon(_ c: CGContext, rect: CGRect, cornerFactor: CGFloat = 0.2237, glossy: Bool = true) {
    let radius = rect.width * cornerFactor
    let body = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    // Dark tile — a deep diagonal gradient shade of the brand red.
    c.saveGState(); c.addPath(body); c.clip()
    let bg = CGGradient(colorsSpace: srgb, colors: iconBgStops as CFArray, locations: [0, 1])!
    c.drawLinearGradient(bg, start: CGPoint(x: rect.minX, y: rect.maxY),   // top-left
                         end: CGPoint(x: rect.maxX, y: rect.minY),         // bottom-right
                         options: [])
    c.restoreGState()

    // Signature Adobe inner frame: a thin bright rounded stroke, concentric.
    let inset = rect.width * 0.085
    let fr = rect.insetBy(dx: inset, dy: inset)
    let frad = max(0, radius - inset)
    let framePath = CGPath(roundedRect: fr, cornerWidth: frad, cornerHeight: frad, transform: nil)
    c.saveGState()
    c.addPath(framePath); c.setStrokeColor(iconFrameColor)
    c.setLineWidth(rect.width * 0.016); c.strokePath()
    c.restoreGState()

    // "Ts" letters — bright brand coral with a subtle top-lit gradient.
    let letters = letterPath(in: rect, inset: 0.26, weight: .bold)
    let lb = letters.boundingBoxOfPath
    c.saveGState()
    c.addPath(letters); c.clip()
    let lg = CGGradient(colorsSpace: srgb, colors: iconLetterStops as CFArray, locations: [0, 1])!
    c.drawLinearGradient(lg, start: CGPoint(x: lb.midX, y: lb.maxY),
                         end: CGPoint(x: lb.midX, y: lb.minY),
                         options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    c.restoreGState()
}

func iconImage(_ size: Int) -> CGImage {
    let c = ctx(size, size)
    let pad = CGFloat(size) * 0.06
    drawIcon(c, rect: CGRect(x: pad, y: pad, width: CGFloat(size) - pad * 2, height: CGFloat(size) - pad * 2))
    return c.makeImage()!
}

// MARK: - Output

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "./Icons"
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

// iconset
let isetDir = "\(outDir)/AppIcon.iconset"
try? FileManager.default.createDirectory(atPath: isetDir, withIntermediateDirectories: true)
let iconSpecs: [(String, Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32), ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256), ("icon_256x256", 256),
    ("icon_256x256@2x", 512), ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]
for (name, px) in iconSpecs { writePNG(iconImage(px), "\(isetDir)/\(name).png") }

// Standalone store / marketing sizes
for px in [1024, 512, 256, 128, 64] { writePNG(iconImage(px), "\(outDir)/icon-\(px).png") }

// MARK: - Social images

func drawText(_ c: CGContext, _ s: String, font: NSFont, color: CGColor, at p: CGPoint, centerX: Bool = false) {
    let attr = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color])
    let line = CTLineCreateWithAttributedString(attr)
    let b = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
    c.textPosition = CGPoint(x: centerX ? p.x - b.width / 2 : p.x, y: p.y)
    CTLineDraw(line, c)
}

func socialBackground(_ c: CGContext, _ w: Int, _ h: Int) {
    c.saveGState()
    c.drawLinearGradient(brandGradient(), start: CGPoint(x: 0, y: h), end: CGPoint(x: w, y: 0), options: [])
    // soft vignette
    let vg = CGGradient(colorsSpace: srgb, colors: [rgb(0, 0, 0, 0), rgb(0, 0, 0, 0.25)] as CFArray, locations: [0.6, 1])!
    c.drawRadialGradient(vg, startCenter: CGPoint(x: w/2, y: h/2), startRadius: 0,
                         endCenter: CGPoint(x: w/2, y: h/2), endRadius: CGFloat(max(w, h)) * 0.7, options: [])
    c.restoreGState()
}

// OG / Twitter card 1200x630
func makeOG(_ w: Int, _ h: Int, iconFrac: CGFloat, title: String, tagline: String, file: String, layout: String) {
    let c = ctx(w, h)
    socialBackground(c, w, h)
    let iconSize = CGFloat(h) * iconFrac
    if layout == "center" {
        drawIcon(c, rect: CGRect(x: CGFloat(w)/2 - iconSize/2, y: CGFloat(h) * 0.52, width: iconSize, height: iconSize))
        drawText(c, title, font: .systemFont(ofSize: CGFloat(h) * 0.11, weight: .bold), color: rgb(1,1,1),
                 at: CGPoint(x: CGFloat(w)/2, y: CGFloat(h) * 0.30), centerX: true)
        drawText(c, tagline, font: .systemFont(ofSize: CGFloat(h) * 0.045, weight: .medium), color: rgb(1,1,1,0.85),
                 at: CGPoint(x: CGFloat(w)/2, y: CGFloat(h) * 0.20), centerX: true)
    } else {
        let ix = CGFloat(w) * 0.10
        drawIcon(c, rect: CGRect(x: ix, y: CGFloat(h)/2 - iconSize/2, width: iconSize, height: iconSize))
        let tx = ix + iconSize + CGFloat(w) * 0.05
        drawText(c, title, font: .systemFont(ofSize: CGFloat(h) * 0.15, weight: .bold), color: rgb(1,1,1),
                 at: CGPoint(x: tx, y: CGFloat(h) * 0.52))
        drawText(c, tagline, font: .systemFont(ofSize: CGFloat(h) * 0.055, weight: .medium), color: rgb(1,1,1,0.85),
                 at: CGPoint(x: tx, y: CGFloat(h) * 0.40))
    }
    writePNG(c.makeImage()!, "\(outDir)/\(file)")
}

let tagline = "Premium screen recording for macOS"
makeOG(1200, 630, iconFrac: 0.34, title: "TrackShot", tagline: tagline, file: "social-og-1200x630.png", layout: "left")
makeOG(1080, 1080, iconFrac: 0.34, title: "TrackShot", tagline: tagline, file: "social-square-1080x1080.png", layout: "center")
makeOG(1500, 500, iconFrac: 0.55, title: "TrackShot", tagline: tagline, file: "social-twitter-1500x500.png", layout: "left")
makeOG(1920, 1080, iconFrac: 0.30, title: "TrackShot", tagline: tagline, file: "social-feature-1920x1080.png", layout: "center")

print("Brand kit written to \(outDir)")
