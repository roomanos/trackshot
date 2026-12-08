import AppKit

// Renders the drag-to-install DMG background at 1× (640×400) and 2× (1280×800).
// Usage: swift make_dmg_bg.swift <output-dir>

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "."

func render(scale: CGFloat) -> Data? {
    let W = 640.0 * scale, H = 400.0 * scale
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(W), pixelsHigh: Int(H),
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                     isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
    guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    let cg = ctx.cgContext

    // Soft off-white vertical gradient.
    let top = NSColor(calibratedWhite: 0.99, alpha: 1).cgColor
    let bottom = NSColor(calibratedWhite: 0.94, alpha: 1).cgColor
    let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                          colors: [top, bottom] as CFArray, locations: [0, 1])!
    cg.drawLinearGradient(grad, start: CGPoint(x: 0, y: H), end: CGPoint(x: 0, y: 0), options: [])

    // Faint brand-red glow behind the wordmark.
    let glow = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                          colors: [NSColor(calibratedRed: 0.94, green: 0.30, blue: 0.24, alpha: 0.16).cgColor,
                                   NSColor(calibratedRed: 0.94, green: 0.30, blue: 0.24, alpha: 0).cgColor] as CFArray,
                          locations: [0, 1])!
    cg.drawRadialGradient(glow, startCenter: CGPoint(x: W/2, y: H*0.80), startRadius: 0,
                          endCenter: CGPoint(x: W/2, y: H*0.80), endRadius: 260*scale, options: [])

    func draw(_ s: String, font: NSFont, color: NSColor, centerX: CGFloat, topY: CGFloat) {
        let p = NSMutableParagraphStyle(); p.alignment = .center
        let a: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: p]
        let str = NSAttributedString(string: s, attributes: a)
        let sz = str.size()
        // topY measured from the TOP of the image.
        str.draw(in: CGRect(x: centerX - sz.width/2, y: H - topY - sz.height, width: sz.width, height: sz.height))
    }

    draw("TrackShot",
         font: .systemFont(ofSize: 46*scale, weight: .bold),
         color: NSColor(calibratedWhite: 0.12, alpha: 1), centerX: W/2, topY: 46*scale)
    draw("Screen recording, studio quality.",
         font: .systemFont(ofSize: 16*scale, weight: .regular),
         color: NSColor(calibratedWhite: 0.42, alpha: 1), centerX: W/2, topY: 104*scale)

    // Arrow from the app icon (left) toward Applications (right), at the icon row.
    let rowY = H - 205*scale                      // matches the Finder icon centres
    let x0 = 245*scale, x1 = 395*scale
    cg.setStrokeColor(NSColor(calibratedWhite: 0.62, alpha: 1).cgColor)
    cg.setLineWidth(3*scale)
    cg.setLineCap(.round)
    cg.move(to: CGPoint(x: x0, y: rowY))
    cg.addLine(to: CGPoint(x: x1, y: rowY))
    cg.strokePath()
    // Arrowhead.
    let ah = 9*scale
    cg.move(to: CGPoint(x: x1 - ah, y: rowY + ah))
    cg.addLine(to: CGPoint(x: x1, y: rowY))
    cg.addLine(to: CGPoint(x: x1 - ah, y: rowY - ah))
    cg.strokePath()

    draw("Drag TrackShot onto Applications to install",
         font: .systemFont(ofSize: 14*scale, weight: .medium),
         color: NSColor(calibratedWhite: 0.50, alpha: 1), centerX: W/2, topY: 330*scale)

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

for (name, scale) in [("dmg-bg.png", 1.0), ("dmg-bg@2x.png", 2.0)] {
    if let data = render(scale: scale) {
        try? data.write(to: URL(fileURLWithPath: "\(outDir)/\(name)"))
        print("wrote \(outDir)/\(name)")
    }
}
