import CoreImage
import CoreImage.CIFilterBuiltins
import CoreGraphics
import AppKit

/// Background behind the recording: gradient preset, solid color, an animated
/// gradient, the user's desktop wallpaper, or a custom image file.
enum BackgroundChoice: Equatable, Hashable, Codable {
    case none               // plain black — no styled backdrop at all
    case gradient(String)   // preset id
    case solid(String)      // preset id
    case animated(String)   // animated preset id
    case wallpaper
    case image(String)      // file path

    /// Non-nil for animated backgrounds, which FrameComposer renders per frame.
    var animatedPreset: AnimatedPreset? {
        if case .animated(let id) = self { return AnimatedPreset.preset(id: id) }
        return nil
    }

    /// Representative colors for a small UI preview (style cards, etc.).
    var swatchColors: [(r: CGFloat, g: CGFloat, b: CGFloat)] {
        switch self {
        case .none:             return [(0, 0, 0)]
        case .gradient(let id): return GradientPreset.preset(id: id).swatchColors
        case .solid(let id):    let c = SolidPreset.preset(id: id); return [(c.r, c.g, c.b)]
        case .animated:         return [(0.20, 0.14, 0.42), (0.42, 0.18, 0.40)]
        case .wallpaper:        return [(0.20, 0.22, 0.28), (0.10, 0.11, 0.14)]
        case .image:            return [(0.16, 0.16, 0.18), (0.08, 0.08, 0.09)]
        }
    }

    /// Renders a still background (t = 0 for animated). Blur only applies to image styles.
    func makeImage(width: Int, height: Int, blur: Double) -> CIImage {
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        switch self {
        case .none:
            return CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: rect)
        case .gradient(let id):
            return GradientPreset.preset(id: id).makeImage(width: width, height: height)
        case .solid(let id):
            let c = SolidPreset.preset(id: id)
            return CIImage(color: CIColor(red: c.r, green: c.g, blue: c.b)).cropped(to: rect)
        case .animated(let id):
            return AnimatedPreset.preset(id: id).image(at: 0, width: width, height: height)
        case .wallpaper:
            if let url = NSWorkspace.shared.desktopImageURL(for: NSScreen.main ?? NSScreen.screens[0]),
               let img = Self.loadImage(url: url, width: width, height: height, blur: blur) {
                return img
            }
            return GradientPreset.preset(id: "midnight").makeImage(width: width, height: height)
        case .image(let path):
            if let img = Self.loadImage(url: URL(fileURLWithPath: path), width: width, height: height, blur: blur) {
                return img
            }
            return GradientPreset.preset(id: "midnight").makeImage(width: width, height: height)
        }
    }

    /// Loads an image file, aspect-fills it to the canvas, and optionally blurs it.
    private static func loadImage(url: URL, width: Int, height: Int, blur: Double) -> CIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(source, 0, [
                  kCGImageSourceShouldCache: false
              ] as CFDictionary) else { return nil }
        var img = CIImage(cgImage: cg)
        let iw = img.extent.width, ih = img.extent.height
        guard iw > 0, ih > 0 else { return nil }

        let scale = max(CGFloat(width) / iw, CGFloat(height) / ih)
        img = img.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        // Center crop
        let ox = (img.extent.width - CGFloat(width)) / 2
        let oy = (img.extent.height - CGFloat(height)) / 2
        img = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX - ox,
                                                    y: -img.extent.minY - oy))
        if blur > 0.5 {
            img = img.clampedToExtent()
                .applyingGaussianBlur(sigma: blur)
        }
        return img.cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
    }
}

/// A soft radial color blob for mesh gradients (x, y, radius as fractions 0–1).
struct MeshBlob { let r, g, b, x, y, radius: CGFloat }

struct GradientPreset: Identifiable {
    let id: String
    let name: String
    let colors: [(r: CGFloat, g: CGFloat, b: CGFloat)]
    let vertical: Bool
    /// When set, the background is rendered as a premium mesh gradient: a base
    /// fill (colors[0]) with soft overlapping radial color blobs — the modern
    /// macOS look. When nil, a clean linear multi-stop gradient is used.
    var mesh: [MeshBlob]? = nil

    static let presets: [GradientPreset] = [
        // Curated, premium, original — mesh gradients in the macOS aesthetic.
        GradientPreset(id: "graphite", name: "Graphite",
                       colors: [(0.10, 0.10, 0.12)], vertical: true,
                       mesh: [MeshBlob(r: 0.22, g: 0.24, b: 0.34, x: 0.22, y: 0.78, radius: 0.75),
                              MeshBlob(r: 0.16, g: 0.14, b: 0.22, x: 0.85, y: 0.30, radius: 0.70),
                              MeshBlob(r: 0.05, g: 0.05, b: 0.06, x: 0.60, y: 0.05, radius: 0.60)]),
        GradientPreset(id: "midnight", name: "Midnight",
                       colors: [(0.06, 0.05, 0.16)], vertical: true,
                       mesh: [MeshBlob(r: 0.20, g: 0.12, b: 0.50, x: 0.20, y: 0.80, radius: 0.85),
                              MeshBlob(r: 0.35, g: 0.14, b: 0.48, x: 0.85, y: 0.65, radius: 0.70),
                              MeshBlob(r: 0.10, g: 0.20, b: 0.55, x: 0.65, y: 0.15, radius: 0.65)]),
        GradientPreset(id: "aurora", name: "Aurora",
                       colors: [(0.04, 0.09, 0.14)], vertical: true,
                       mesh: [MeshBlob(r: 0.10, g: 0.55, b: 0.50, x: 0.18, y: 0.75, radius: 0.80),
                              MeshBlob(r: 0.25, g: 0.20, b: 0.60, x: 0.80, y: 0.70, radius: 0.75),
                              MeshBlob(r: 0.15, g: 0.45, b: 0.35, x: 0.55, y: 0.20, radius: 0.60)]),
        GradientPreset(id: "sunset", name: "Sunset",
                       colors: [(0.20, 0.06, 0.16)], vertical: true,
                       mesh: [MeshBlob(r: 0.98, g: 0.42, b: 0.35, x: 0.25, y: 0.30, radius: 0.85),
                              MeshBlob(r: 0.95, g: 0.60, b: 0.30, x: 0.85, y: 0.20, radius: 0.70),
                              MeshBlob(r: 0.55, g: 0.16, b: 0.40, x: 0.65, y: 0.85, radius: 0.70)]),
        GradientPreset(id: "candy", name: "Candy",
                       colors: [(0.14, 0.10, 0.24)], vertical: true,
                       mesh: [MeshBlob(r: 0.95, g: 0.45, b: 0.70, x: 0.20, y: 0.75, radius: 0.80),
                              MeshBlob(r: 0.45, g: 0.55, b: 0.98, x: 0.82, y: 0.60, radius: 0.78),
                              MeshBlob(r: 0.70, g: 0.40, b: 0.95, x: 0.55, y: 0.15, radius: 0.62)]),
        GradientPreset(id: "ocean", name: "Ocean",
                       colors: [(0.03, 0.10, 0.22)], vertical: true,
                       mesh: [MeshBlob(r: 0.06, g: 0.32, b: 0.62, x: 0.22, y: 0.72, radius: 0.85),
                              MeshBlob(r: 0.10, g: 0.62, b: 0.66, x: 0.82, y: 0.55, radius: 0.72),
                              MeshBlob(r: 0.05, g: 0.22, b: 0.45, x: 0.60, y: 0.12, radius: 0.60)]),
        GradientPreset(id: "peach", name: "Peach",
                       colors: [(0.99, 0.94, 0.90)], vertical: true,
                       mesh: [MeshBlob(r: 0.99, g: 0.80, b: 0.72, x: 0.22, y: 0.28, radius: 0.85),
                              MeshBlob(r: 0.96, g: 0.86, b: 0.80, x: 0.82, y: 0.35, radius: 0.70),
                              MeshBlob(r: 0.99, g: 0.90, b: 0.82, x: 0.55, y: 0.85, radius: 0.70)]),
        GradientPreset(id: "mist", name: "Mist",
                       colors: [(0.90, 0.92, 0.96)], vertical: true,
                       mesh: [MeshBlob(r: 0.80, g: 0.86, b: 0.98, x: 0.25, y: 0.72, radius: 0.85),
                              MeshBlob(r: 0.88, g: 0.82, b: 0.96, x: 0.80, y: 0.60, radius: 0.72),
                              MeshBlob(r: 0.82, g: 0.90, b: 0.92, x: 0.60, y: 0.15, radius: 0.62)]),
    ]

    static func preset(id: String) -> GradientPreset {
        presets.first { $0.id == id } ?? presets[0]
    }

    /// Representative colors for a small UI swatch (the mesh blobs for mesh
    /// presets, otherwise the linear stops).
    var swatchColors: [(r: CGFloat, g: CGFloat, b: CGFloat)] {
        if let mesh, mesh.count >= 2 { return mesh.map { ($0.r, $0.g, $0.b) } }
        return colors
    }

    /// Draws the background with CoreGraphics (thread-safe, no AppKit focus):
    /// a premium mesh of soft radial blobs, or a clean linear multi-stop gradient.
    func makeImage(width: Int, height: Int) -> CIImage {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        let fallback = CIImage(color: .black).cropped(to: rect)
        guard let ctx = CGContext(data: nil, width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: 0,
                                  space: colorSpace,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return fallback
        }
        if let mesh {
            let base = colors[0]
            ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [base.r, base.g, base.b, 1])!)
            ctx.fill(rect)
            let maxDim = CGFloat(max(width, height))
            for blob in mesh {
                let c = CGColor(colorSpace: colorSpace, components: [blob.r, blob.g, blob.b, 1])!
                let cClear = CGColor(colorSpace: colorSpace, components: [blob.r, blob.g, blob.b, 0])!
                guard let g = CGGradient(colorsSpace: colorSpace, colors: [c, cClear] as CFArray,
                                         locations: [0, 1]) else { continue }
                let center = CGPoint(x: blob.x * CGFloat(width), y: blob.y * CGFloat(height))
                ctx.drawRadialGradient(g, startCenter: center, startRadius: 0,
                                       endCenter: center, endRadius: blob.radius * maxDim,
                                       options: [.drawsBeforeStartLocation])
            }
        } else {
            let cgColors = colors.map { CGColor(colorSpace: colorSpace, components: [$0.r, $0.g, $0.b, 1])! }
            if let gradient = CGGradient(colorsSpace: colorSpace, colors: cgColors as CFArray, locations: nil) {
                let start = CGPoint(x: 0, y: CGFloat(height))
                let end = vertical ? CGPoint(x: 0, y: 0) : CGPoint(x: CGFloat(width), y: 0)
                ctx.drawLinearGradient(gradient, start: start, end: end, options: [])
            }
        }
        guard let cg = ctx.makeImage() else { return fallback }
        return CIImage(cgImage: cg)
    }
}

/// A slowly animated gradient — hue drifts and the gradient direction rotates.
/// Rendered per frame on the GPU via CISmoothLinearGradient.
struct AnimatedPreset: Identifiable {
    let id: String
    let name: String
    let hueA: CGFloat
    let hueB: CGFloat
    let sat: CGFloat
    let bri: CGFloat
    let speed: CGFloat

    static let presets: [AnimatedPreset] = [
        AnimatedPreset(id: "nebula",  name: "Nebula",  hueA: 0.72, hueB: 0.92, sat: 0.55, bri: 0.55, speed: 1.0),
        AnimatedPreset(id: "tropic",  name: "Tropic",  hueA: 0.45, hueB: 0.60, sat: 0.55, bri: 0.60, speed: 1.1),
        AnimatedPreset(id: "ember",   name: "Ember",   hueA: 0.98, hueB: 0.09, sat: 0.62, bri: 0.62, speed: 0.9),
        AnimatedPreset(id: "twilight",name: "Twilight",hueA: 0.60, hueB: 0.80, sat: 0.48, bri: 0.45, speed: 0.8),
    ]

    static func preset(id: String) -> AnimatedPreset {
        presets.first { $0.id == id } ?? presets[0]
    }

    func image(at t: Double, width: Int, height: Int) -> CIImage {
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        let phase = CGFloat(t) * speed
        let hueShift = (phase * 0.02).truncatingRemainder(dividingBy: 1)
        let c0 = Self.color(hue: hueA + hueShift, sat: sat, bri: bri)
        let c1 = Self.color(hue: hueB + hueShift, sat: sat, bri: bri)

        let cx = CGFloat(width) / 2, cy = CGFloat(height) / 2
        let R = hypot(CGFloat(width), CGFloat(height))
        let angle = phase * 0.12
        let dx = cos(angle) * R, dy = sin(angle) * R

        let f = CIFilter.smoothLinearGradient()
        f.point0 = CGPoint(x: cx - dx, y: cy - dy)
        f.point1 = CGPoint(x: cx + dx, y: cy + dy)
        f.color0 = c0
        f.color1 = c1
        return (f.outputImage ?? CIImage(color: c0)).cropped(to: rect)
    }

    private static func color(hue: CGFloat, sat: CGFloat, bri: CGFloat) -> CIColor {
        let h = hue.truncatingRemainder(dividingBy: 1)
        let ns = NSColor(hue: h < 0 ? h + 1 : h, saturation: sat, brightness: bri, alpha: 1)
            .usingColorSpace(.sRGB) ?? .black
        return CIColor(red: ns.redComponent, green: ns.greenComponent, blue: ns.blueComponent)
    }
}

struct SolidPreset: Identifiable {
    let id: String
    let name: String
    let r: CGFloat
    let g: CGFloat
    let b: CGFloat

    static let presets: [SolidPreset] = [
        SolidPreset(id: "black", name: "Black", r: 0.05, g: 0.05, b: 0.06),
        SolidPreset(id: "charcoal", name: "Charcoal", r: 0.15, g: 0.15, b: 0.17),
        SolidPreset(id: "navy", name: "Navy", r: 0.08, g: 0.12, b: 0.30),
        SolidPreset(id: "plum", name: "Plum", r: 0.28, g: 0.12, b: 0.32),
        SolidPreset(id: "sand", name: "Sand", r: 0.90, g: 0.85, b: 0.75),
        SolidPreset(id: "white", name: "White", r: 0.97, g: 0.97, b: 0.98),
    ]

    static func preset(id: String) -> SolidPreset {
        presets.first { $0.id == id } ?? presets[0]
    }
}
