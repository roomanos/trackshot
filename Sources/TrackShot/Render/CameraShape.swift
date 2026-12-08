import CoreGraphics
import CoreImage
import Foundation

/// The outline of the webcam bubble.
///
/// Every shape is star-shaped around its centre, so each one is described the
/// same way: a closed ring of points sampled at evenly spaced angles, starting
/// at 3 o'clock and running counter-clockwise. For a scene change the bubble
/// and the full-window camera are resampled by outward normal (see
/// `supportOutline`), so one morphs into the other point by point — the
/// bubble *grows* into the window (and shrinks back into its corner) instead
/// of a rectangle cross-fading over a circle.
enum CameraShape: String, Codable, CaseIterable, Identifiable {
    case circle
    case squircle
    case organic    // a hand-drawn, slightly wonky rounded square
    case pebble     // a softer, rounder blob leaning the other way
    case rounded    // 16:9 rounded rectangle

    var id: String { rawValue }

    var label: String {
        switch self {
        case .circle: return "Circle"
        case .squircle: return "Squircle"
        case .organic: return "Organic"
        case .pebble: return "Pebble"
        case .rounded: return "Rounded"
        }
    }

    /// Width ÷ height of the bubble's box.
    var aspect: CGFloat {
        switch self {
        case .rounded: return 16.0 / 9.0
        case .organic: return 1.06
        case .pebble: return 1.04
        case .circle, .squircle: return 1
        }
    }

    /// The outline as `count` points in a unit box ([-1, 1]², y up). A rounded
    /// rectangle depends on its real size, so this returns its outline for a
    /// 16:9 box with the default corner — use `outline(in:count:cornerRadius:)`
    /// to draw one.
    func unitOutline(count: Int) -> [CGPoint] {
        switch self {
        case .circle:
            return Self.radial(count: count) { _ in 1 }
        case .squircle:
            return Self.radial(count: count) { Self.superellipse($0, n: 4.2) }
        case .organic:
            // A squircle with a few slow wobbles and a slight tilt: no two
            // corners alike, like the bubble was cut out by hand. The wobbles
            // stay small enough that the outline never dents inward.
            return Self.normalized(Self.radial(count: count, tilt: -0.12) { a in
                Self.superellipse(a, n: 2.6)
                    * (1 + 0.050 * cos(2 * a + 1.2) + 0.015 * cos(3 * a + 2.0) + 0.040 * cos(a + 3.6))
            })
        case .pebble:
            return Self.normalized(Self.radial(count: count, tilt: 0.16) { a in
                Self.superellipse(a, n: 2.2)
                    * (1 + 0.060 * cos(2 * a + 2.4) + 0.012 * cos(3 * a + 0.6) + 0.035 * cos(a + 1.0))
            })
        case .rounded:
            return Self.roundedRectOutline(in: CGRect(x: -1, y: -1, width: 2, height: 2),
                                           radius: 0.16, count: count)
        }
    }

    /// The outline fitted to `rect` (canvas coordinates, y up).
    func outline(in rect: CGRect, count: Int, cornerRadius: CGFloat) -> [CGPoint] {
        if self == .rounded {
            return Self.roundedRectOutline(in: rect, radius: cornerRadius, count: count)
        }
        return unitOutline(count: count).map {
            CGPoint(x: rect.midX + $0.x * rect.width / 2, y: rect.midY + $0.y * rect.height / 2)
        }
    }

    /// A rounded rectangle sampled with the same angular parameter as every
    /// bubble shape (angles are measured in the box's normalized space, so the
    /// k-th point of any two outlines sits in the same direction).
    static func roundedRectOutline(in rect: CGRect, radius: CGFloat, count: Int) -> [CGPoint] {
        let a = rect.width / 2, b = rect.height / 2
        let r = max(0, min(radius, min(a, b)))
        return (0..<count).map { k in
            let theta = 2 * Double.pi * Double(k) / Double(count)
            var dx = a * CGFloat(cos(theta)), dy = b * CGFloat(sin(theta))
            let len = max(1e-9, hypot(dx, dy))
            dx /= len; dy /= len
            // Hit the straight sides first…
            var t = min(abs(dx) > 1e-9 ? a / abs(dx) : .infinity,
                        abs(dy) > 1e-9 ? b / abs(dy) : .infinity)
            var p = CGPoint(x: t * dx, y: t * dy)
            // …and when that lands in a corner, the corner's arc instead.
            if r > 0, abs(p.x) > a - r, abs(p.y) > b - r {
                let cx = (p.x < 0 ? -1 : 1) * (a - r), cy = (p.y < 0 ? -1 : 1) * (b - r)
                let dc = dx * cx + dy * cy
                t = dc + sqrt(max(0, dc * dc - (cx * cx + cy * cy) + r * r))
                p = CGPoint(x: t * dx, y: t * dy)
            }
            return CGPoint(x: rect.midX + p.x, y: rect.midY + p.y)
        }
    }

    /// Resamples a convex outline by outward normal: the k-th point is the
    /// outline's furthest point in direction 2πk/count (its support point).
    /// Blending two outlines sampled this way traces their Minkowski blend,
    /// which stays convex — a circle swells into a rounded rectangle through
    /// rounded rectangles, with no side ever pinching inward.
    static func supportOutline(_ outline: [CGPoint], count: Int) -> [CGPoint] {
        guard !outline.isEmpty else { return [] }
        return (0..<count).map { k in
            let a = 2 * Double.pi * Double(k) / Double(count)
            let nx = CGFloat(cos(a)), ny = CGFloat(sin(a))
            return outline.max { $0.x * nx + $0.y * ny < $1.x * nx + $1.y * ny }!
        }
    }

    /// A rounded rectangle sampled by outward normal, exactly: each normal
    /// lands on a corner arc (a side's normal lands on the side's middle).
    static func roundedRectSupport(in rect: CGRect, radius: CGFloat, count: Int) -> [CGPoint] {
        let a = rect.width / 2, b = rect.height / 2
        let r = max(0, min(radius, min(a, b)))
        return (0..<count).map { k in
            let t = 2 * Double.pi * Double(k) / Double(count)
            let nx = CGFloat(cos(t)), ny = CGFloat(sin(t))
            func side(_ n: CGFloat, _ half: CGFloat) -> CGFloat {
                abs(n) < 1e-9 ? 0 : (n < 0 ? -1 : 1) * (half - r)
            }
            return CGPoint(x: rect.midX + side(nx, a) + r * nx, y: rect.midY + side(ny, b) + r * ny)
        }
    }

    private static func radial(count: Int, tilt: Double = 0, _ r: (Double) -> Double) -> [CGPoint] {
        (0..<count).map { k in
            let a = 2 * Double.pi * Double(k) / Double(count)
            let rad = r(a)
            return CGPoint(x: rad * cos(a + tilt), y: rad * sin(a + tilt))
        }
    }

    /// Radius of the superellipse |x|ⁿ + |y|ⁿ = 1 in direction `a`.
    private static func superellipse(_ a: Double, n: Double) -> Double {
        pow(pow(abs(cos(a)), n) + pow(abs(sin(a)), n), -1 / n)
    }

    /// Stretches points to fill [-1, 1]² exactly, so every shape uses its whole box.
    private static func normalized(_ pts: [CGPoint]) -> [CGPoint] {
        guard let minX = pts.map(\.x).min(), let maxX = pts.map(\.x).max(),
              let minY = pts.map(\.y).min(), let maxY = pts.map(\.y).max(),
              maxX > minX, maxY > minY else { return pts }
        let cx = (minX + maxX) / 2, cy = (minY + maxY) / 2
        let sx = 2 / (maxX - minX), sy = 2 / (maxY - minY)
        return pts.map { CGPoint(x: ($0.x - cx) * sx, y: ($0.y - cy) * sy) }
    }
}

/// The colored rim around the webcam bubble.
enum CameraBorder: String, Codable, CaseIterable, Identifiable {
    case none, white, aurora, sunset, ocean, mint, ember, candy

    var id: String { rawValue }

    var label: String {
        switch self {
        case .none: return "None"
        case .white: return "White"
        case .aurora: return "Aurora"
        case .sunset: return "Sunset"
        case .ocean: return "Ocean"
        case .mint: return "Mint"
        case .ember: return "Ember"
        case .candy: return "Candy"
        }
    }

    /// Gradient stops from the top-left to the bottom-right, sRGB. Empty = no rim.
    var colors: [(r: CGFloat, g: CGFloat, b: CGFloat)] {
        switch self {
        case .none: return []
        case .white: return [(1, 1, 1), (0.92, 0.93, 0.96)]
        case .aurora: return [(0.36, 0.56, 1.00), (0.55, 0.47, 1.00), (0.70, 0.45, 0.98)]
        case .sunset: return [(1.00, 0.70, 0.28), (1.00, 0.45, 0.38), (0.93, 0.29, 0.58)]
        case .ocean: return [(0.25, 0.90, 0.96), (0.22, 0.62, 1.00), (0.27, 0.38, 0.98)]
        case .mint: return [(0.62, 0.98, 0.62), (0.30, 0.88, 0.66), (0.12, 0.70, 0.74)]
        case .ember: return [(1.00, 0.62, 0.24), (0.97, 0.36, 0.26), (0.86, 0.18, 0.26)]
        case .candy: return [(1.00, 0.52, 0.78), (0.80, 0.50, 1.00), (0.45, 0.62, 1.00)]
        }
    }

    var enabled: Bool { self != .none }
}

/// Rasterizes outlines for the camera bubble: fills, rims and shadows.
/// Plain CoreGraphics into a private context, so it is safe on any thread.
enum ShapeRaster {
    static let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

    static func path(_ points: [CGPoint]) -> CGPath {
        let p = CGMutablePath()
        p.addLines(between: points)
        p.closeSubpath()
        return p
    }

    /// The outline filled — white, or with `colors` as a diagonal gradient —
    /// as a CIImage placed in canvas coordinates. `outset` grows the outline
    /// by that many pixels all round (a fill plus a stroke twice as wide).
    /// `maxSide` caps the raster's long side: mid-morph masks render small
    /// and scale up, since they're only on screen for a frame.
    static func fill(_ points: [CGPoint], outset: CGFloat = 0,
                     colors: [(r: CGFloat, g: CGFloat, b: CGFloat)] = [],
                     maxSide: CGFloat = .infinity) -> CIImage? {
        guard points.count > 2 else { return nil }
        let outline = path(points)
        let box = outline.boundingBoxOfPath.insetBy(dx: -(outset + 2), dy: -(outset + 2)).integral
        guard box.width >= 2, box.height >= 2, box.width < 20000, box.height < 20000 else { return nil }
        let s = min(1, maxSide / max(box.width, box.height))
        let pw = Int(ceil(box.width * s)), ph = Int(ceil(box.height * s))
        guard let ctx = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.scaleBy(x: s, y: s)
        ctx.translateBy(x: -box.minX, y: -box.minY)
        let white = CGColor(colorSpace: srgb, components: [1, 1, 1, 1])!
        ctx.addPath(outline)
        ctx.setFillColor(white)
        ctx.fillPath()
        if outset > 0 {
            ctx.addPath(outline)
            ctx.setLineWidth(outset * 2)
            ctx.setLineJoin(.round)
            ctx.setStrokeColor(white)
            ctx.strokePath()
        }
        if colors.count > 1,
           let gradient = CGGradient(colorsSpace: srgb,
                                     colors: colors.map { CGColor(colorSpace: srgb, components: [$0.r, $0.g, $0.b, 1])! } as CFArray,
                                     locations: nil) {
            // Paint the gradient only where the white shape already is.
            ctx.setBlendMode(.sourceIn)
            ctx.drawLinearGradient(gradient, start: CGPoint(x: box.minX, y: box.maxY),
                                   end: CGPoint(x: box.maxX, y: box.minY), options: [])
        }
        guard let cg = ctx.makeImage() else { return nil }
        return CIImage(cgImage: cg)
            .transformed(by: CGAffineTransform(scaleX: 1 / s, y: 1 / s))
            .transformed(by: CGAffineTransform(translationX: box.minX, y: box.minY))
    }
}
