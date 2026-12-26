import CoreImage
import CoreImage.CIFilterBuiltins
import CoreText
import AppKit

enum CanvasAspect: String, CaseIterable, Identifiable {
    case auto = "Auto"
    case wide = "16:9"
    case vertical = "9:16"
    case square = "1:1"
    case classic = "4:3"

    var id: String { rawValue }

    var ratio: Double? {
        switch self {
        case .auto: return nil
        case .wide: return 16.0 / 9.0
        case .vertical: return 9.0 / 16.0
        case .square: return 1.0
        case .classic: return 4.0 / 3.0
        }
    }
}

/// Corner for the webcam picture-in-picture.
enum PiPPosition: String, CaseIterable, Identifiable {
    case bottomRight = "Bottom Right"
    case bottomLeft = "Bottom Left"
    case topRight = "Top Right"
    case topLeft = "Top Left"
    var id: String { rawValue }
    var isBottom: Bool { self == .bottomRight || self == .bottomLeft }
    var isLeft: Bool { self == .bottomLeft || self == .topLeft }
}

/// A faux app window drawn around the recording (title bar + traffic lights).
enum WindowFrameStyle: String, CaseIterable, Identifiable {
    case none = "None"
    case light = "Light"
    case dark = "Dark"
    case browser = "Browser"

    var id: String { rawValue }
    var enabled: Bool { self != .none }
    var isDark: Bool { self == .dark }
    var isBrowser: Bool { self == .browser }
}

/// What sits behind you in the webcam bubble.
enum CameraBackdrop: String, Codable, CaseIterable, Identifiable {
    case none, blur, scene
    var id: String { rawValue }
    var label: String {
        switch self {
        case .none: return "None"
        case .blur: return "Blur"
        case .scene: return "Scene"
        }
    }
}

struct ComposeSettings: Equatable {
    var background: BackgroundChoice = .gradient("midnight")
    var backgroundBlur: Double = 0          // image/wallpaper only
    var paddingFraction: Double = 0.07      // relative to min(canvas w, h)
    var cornerRadius: Double = 20           // px at 1920-wide reference
    var shadow = true
    var windowFrame: WindowFrameStyle = .none
    var aspect: CanvasAspect = .auto
    var zoom = ZoomSettings()
    /// Explicit, user-edited zoom segments. When empty and zoom is enabled,
    /// FrameComposer falls back to click-based auto segments.
    var zoomSegments: [ZoomSegment] = []
    /// The edit's kept clips, so the camera moves in output time and holds
    /// still through a cut. Set on the copy the editor hands a composer, not
    /// part of the saved look; nil = no cuts.
    var keptRanges: [KeptRange]? = nil
    var cursorSize: Double = 1.0
    var cursorSmoothing: Double = 0.5       // 0 = raw, 1 = very smooth
    var hideCursor = false
    var clickRipples = true
    /// Soft yellow disc riding with the cursor; grows and warms toward orange
    /// while a click is fresh (classic presenter "mouse highlight").
    var cursorHalo = false
    /// Mix a short tick into preview + export audio at every click.
    var clickSound = false
    var cursorSpotlight = false             // dim everything except a circle at the cursor
    var spotlightDim: Double = 0.55         // 0 = off, 1 = fully black outside
    var showKeystrokes = true               // render captured key presses (if any)
    // Webcam picture-in-picture (only drawn when a camera frame is supplied).
    var cameraEnabled = true
    var cameraPosition: PiPPosition = .bottomRight
    var cameraSize: Double = 0.24           // fraction of the video width
    var cameraShape: CameraShape = .organic
    /// Gradient rim around the bubble; width in px at the 1920-wide reference.
    var cameraBorder: CameraBorder = .aurora
    var cameraBorderWidth: Double = 5
    var cameraShadow = true
    /// Webcam backdrop treatment — on-device Vision person segmentation
    /// separates you from the room; the background becomes a blur or one of
    /// the premium gradient scenes. Nothing is uploaded anywhere.
    var cameraBackdrop: CameraBackdrop = .none
    var cameraScene: String = "midnight"    // GradientPreset id for .scene
    /// A talking avatar (`AvatarPack.id`) in the webcam's place.
    var avatar: String? = nil
    /// Timeline scenes: pin Camera-only / Camera+Screen / Screen-only for a
    /// range; FrameComposer animates the transitions between them.
    var layoutSegments: [LayoutSegment] = []
    var textSegments: [TextSegment] = []
    /// Regions hidden behind frosted glass / mosaic / a solid block. Stored in
    /// source pixels, so they ride the content through cuts and zooms.
    var blurRegions: [BlurRegion] = []
    /// Re-recorded narration and muted stretches. Audio only — the composer
    /// never draws them; they live here so undo/redo and the preview rebuild
    /// cover them exactly like every other timeline item.
    var voiceovers: [VoiceoverSegment] = []
    /// How long a scene change takes to animate (seconds), centered on the edit.
    var sceneTransition: Double = 0.6
    // Off by default and never switched on by the app (TrackShot is free, so
    // exports carry no watermark). The compositor keeps the capability for tests
    // and for anyone who wants a "Made with…" mark in a fork.
    var showWatermark = false
    // Default export long side: 1440p — sharp for screen text but ~1.8× fewer
    // pixels than native Retina (e.g. 3456px), so export is far faster. Users can
    // pick Native/4K/1080p. (Preview caps at 1600 regardless.)
    var resolutionCap: Int? = 2560          // max long side in px, nil = native
}

/// Turns one raw captured frame into a fully composed output frame:
/// zoom/pan camera + background + rounded corners + shadow + synthetic cursor
/// + click ripples + watermark.
///
/// Instances are immutable after init and safe to use from any thread/queue,
/// which is required for live playback (AVVideoComposition CIFilter handler)
/// and export running concurrently.
final class FrameComposer {
    let events: EventsFile
    let settings: ComposeSettings
    let timeline: CameraTimeline

    let srcW: CGFloat
    let srcH: CGFloat
    let canvasW: CGFloat
    let canvasH: CGFloat
    let videoRect: CGRect          // where the video sits on the canvas (bottom-left origin)
    let canvasRect: CGRect
    let fit: CGFloat               // uniform source-px -> canvas-px scale inside videoRect

    private let backgroundWithShadow: CIImage
    private let backgroundPlain: CIImage    // without the window shadow, for scene changes
    private let shadowLayer: CIImage?       // dimmed blurred rect, over the animated bg
    private let animatedBG: AnimatedPreset? // non-nil → background rendered per frame
    private let mask: CIImage
    private let windowChrome: CIImage?      // title bar, already positioned
    private let cursorImage: CIImage
    private let cursorHotspot: CGPoint      // from image top-left, in scaled px
    // Real captured cursor shapes (I-beam, hand, resize, …), pre-scaled to
    // source pixels. Empty → fall back to the synthetic arrow above.
    private let cursorShapes: [(image: CIImage, hotspot: CGPoint)]
    private let cursorTrack: [CursorSample]
    private let sortedKeys: [KeyEvent]
    private let keyImages: [String: (image: CIImage, width: CGFloat)]
    // Webcam bubble geometry + its rasterized shape (static per composer).
    private let pipRect: CGRect
    private let pipMask: CIImage            // alpha mask of the bubble's outline
    private let pipShadow: CIImage?
    private let pipRing: CIImage?           // gradient rim, drawn under the camera
    private let borderWidth: CGFloat        // canvas px, 0 = no rim
    // Layout scenes (camera/screen mix + transitions).
    private let layoutTimeline: LayoutTimeline
    private let cameraFullRect: CGRect      // camera fills this when "cameraOnly"
    private let cameraFullMask: CIImage
    private let cameraFullShadow: CIImage?
    /// The bubble's and the window's outlines, sampled by the same outward
    /// normals: a scene change morphs one into the other point by point.
    private let morphFrom: [CGPoint]
    private let morphTo: [CGPoint]
    private let watermark: CIImage?
    private let uiScale: CGFloat            // relative to a 1920-wide canvas
    private let smoothedSamples: [MouseSample]
    private let sortedClicks: [ClickEvent]

    let ciContext: CIContext
    private let avatar: AvatarPerformer?

    init(events: EventsFile, settings: ComposeSettings, ciContext: CIContext? = nil,
         sourceFolder: URL? = nil, avatar: AvatarPerformer? = nil) {
        self.avatar = avatar
        self.events = events
        self.settings = settings
        // Use exactly the segments given. The editor seeds initial (auto/circle)
        // segments on load; an empty list with zoom enabled means "no zooms"
        // (so deleting all zooms actually removes them, not re-generates).
        let segments = settings.zoom.enabled ? settings.zoomSegments : []
        self.timeline = CameraTimeline(events: events, segments: segments,
                                       keptRanges: settings.keptRanges)
        self.layoutTimeline = LayoutTimeline(segments: settings.layoutSegments,
                                             duration: events.meta.duration,
                                             hasCamera: settings.cameraEnabled,
                                             transition: settings.sceneTransition)
        self.ciContext = ciContext ?? CIContext(options: [.cacheIntermediates: false])

        srcW = CGFloat(events.meta.pixelWidth)
        srcH = CGFloat(events.meta.pixelHeight)
        let srcAspect = Double(srcW / srcH)

        // Background "None" means bare video, not styling over black: the
        // canvas takes the window's own aspect and padding/corners/shadow are
        // ignored, so the video runs edge-to-edge with nothing behind it.
        let bare = settings.background == .none
        // barFrac is the title-bar height as a fraction of the window width;
        // window aspect (w/h): height = videoH + bar = winW*(srcH/srcW + barFrac)
        let barFrac: CGFloat = settings.windowFrame.enabled ? 0.052 : 0
        let winAspect = 1.0 / (srcH / srcW + barFrac)

        // Canvas: start from a size that can hold the source at native scale,
        // then cap the long side to the chosen resolution.
        let aspect = bare ? Double(winAspect) : (settings.aspect.ratio ?? srcAspect)
        var cw = max(Double(srcW), Double(srcH) * aspect)
        var ch = cw / aspect
        if let cap = settings.resolutionCap {
            let longSide = max(cw, ch)
            if longSide > Double(cap) {
                let s = Double(cap) / longSide
                cw *= s
                ch *= s
            }
        }
        canvasW = CGFloat(Int(cw / 2) * 2)
        canvasH = CGFloat(Int(ch / 2) * 2)
        canvasRect = CGRect(x: 0, y: 0, width: canvasW, height: canvasH)
        uiScale = canvasW / 1920

        // Window (title bar + video) aspect-fit into the padded canvas.
        let pad = bare ? 0 : CGFloat(settings.paddingFraction) * min(canvasW, canvasH)
        let availW = max(16, canvasW - pad * 2)
        let availH = max(16, canvasH - pad * 2)
        var winW = availW
        var winH = winW / winAspect
        if winH > availH { winH = availH; winW = winH * winAspect }
        // Bare video snaps to the full canvas, so the even-pixel rounding of
        // the canvas size can't leave a hairline of black along an edge.
        if bare { winW = canvasW; winH = canvasH }
        let winRect = CGRect(x: (canvasW - winW) / 2, y: (canvasH - winH) / 2, width: winW, height: winH)
        let barH = barFrac * winW
        // Video occupies the window below the title bar (bottom-left origin, so
        // the bar is the top strip).
        videoRect = CGRect(x: winRect.minX, y: winRect.minY, width: winW, height: winH - barH)
        fit = videoRect.width / srcW

        let radius = bare ? 0 : min(CGFloat(settings.cornerRadius) * uiScale, min(winW, winH) / 2)

        // Drop shadow layer (dimmed blurred rect), computed once.
        var shadow: CIImage?
        if settings.shadow, pad > 2 {
            let shadowGen = CIFilter.roundedRectangleGenerator()
            shadowGen.extent = winRect
            shadowGen.radius = Float(radius)
            shadowGen.color = CIColor(red: 0, green: 0, blue: 0, alpha: 1)
            if let rect = shadowGen.outputImage {
                let blurred = rect
                    .transformed(by: CGAffineTransform(translationX: 0, y: -10 * uiScale))
                    .applyingGaussianBlur(sigma: 24 * uiScale)
                shadow = blurred.applyingFilter("CIColorMatrix", parameters: [
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0.55)
                ])
            }
        }
        shadowLayer = shadow

        // Animated backgrounds are rendered per frame in compose(); static ones
        // are baked with their shadow here.
        animatedBG = settings.background.animatedPreset
        if animatedBG == nil {
            let bg = settings.background.makeImage(width: Int(canvasW), height: Int(canvasH),
                                                   blur: settings.backgroundBlur * Double(uiScale))
            backgroundWithShadow = (shadow?.composited(over: bg).cropped(to: canvasRect)) ?? bg
            backgroundPlain = bg
        } else {
            // Placeholders; unused when animatedBG != nil.
            backgroundWithShadow = CIImage(color: .black).cropped(to: canvasRect)
            backgroundPlain = backgroundWithShadow
        }

        // Static rounded-corner mask over the whole window.
        let maskGen = CIFilter.roundedRectangleGenerator()
        maskGen.extent = winRect
        maskGen.radius = Float(radius)
        maskGen.color = CIColor(red: 1, green: 1, blue: 1, alpha: 1)
        let black = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1)).cropped(to: canvasRect)
        mask = (maskGen.outputImage?.composited(over: black).cropped(to: canvasRect)) ?? black

        // Title-bar chrome, precomputed once and composited each frame.
        if settings.windowFrame.enabled, barH > 2,
           let chrome = FrameComposer.makeChrome(style: settings.windowFrame,
                                                 width: Int(winW), height: Int(barH)) {
            windowChrome = chrome.transformed(by: CGAffineTransform(
                translationX: winRect.minX, y: videoRect.maxY))
        } else {
            windowChrome = nil
        }

        // Synthetic cursor from the system arrow.
        let arrow = NSCursor.arrow
        let img = arrow.image
        var proposed = CGRect(origin: .zero, size: img.size)
        if !settings.hideCursor,
           let cg = img.cgImage(forProposedRect: &proposed, context: nil, hints: nil) {
            let base = CIImage(cgImage: cg)
            let targetH = img.size.height * CGFloat(events.meta.scale) * CGFloat(settings.cursorSize)
            let s = targetH / base.extent.height
            cursorImage = base.transformed(by: CGAffineTransform(scaleX: s, y: s))
            let pxPerPt = base.extent.width / img.size.width
            cursorHotspot = CGPoint(x: arrow.hotSpot.x * pxPerPt * s,
                                    y: arrow.hotSpot.y * pxPerPt * s)
        } else {
            cursorImage = CIImage.empty()
            cursorHotspot = .zero
        }

        // Real captured cursor shapes, pre-scaled to source pixels the same way
        // as the synthetic arrow above.
        if !settings.hideCursor, let shapes = events.cursorShapes, let folder = sourceFolder {
            var loaded: [(image: CIImage, hotspot: CGPoint)] = []
            for shape in shapes {
                let url = folder.appendingPathComponent(shape.file)
                guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
                    loaded.append((CIImage.empty(), .zero)); continue
                }
                let base = CIImage(cgImage: cg)
                let targetH = CGFloat(shape.ptH) * CGFloat(events.meta.scale) * CGFloat(settings.cursorSize)
                let s = base.extent.height > 0 ? targetH / base.extent.height : 1
                let scaled = base.transformed(by: CGAffineTransform(scaleX: s, y: s))
                let pxPerPt = shape.ptW > 0 ? base.extent.width / CGFloat(shape.ptW) : 1
                loaded.append((scaled, CGPoint(x: CGFloat(shape.hotX) * pxPerPt * s,
                                               y: CGFloat(shape.hotY) * pxPerPt * s)))
            }
            cursorShapes = loaded
            cursorTrack = (events.cursorTrack ?? []).sorted { $0.t < $1.t }
        } else {
            cursorShapes = []
            cursorTrack = []
        }

        // Precompute a capsule image for each distinct captured keystroke.
        if settings.showKeystrokes, let keys = events.keystrokes, !keys.isEmpty {
            sortedKeys = keys.sorted { $0.t < $1.t }
            var images: [String: (image: CIImage, width: CGFloat)] = [:]
            for text in Set(keys.map { $0.text }) {
                if let cap = FrameComposer.makeKeyCapsule(text: text, uiScale: uiScale) {
                    images[text] = cap
                }
            }
            keyImages = images
        } else {
            sortedKeys = []
            keyImages = [:]
        }

        // Webcam bubble: a box in a corner of the video area, as wide as the
        // size setting says and as tall as its shape wants.
        let shape = settings.cameraShape
        let pipW = CGFloat(settings.cameraSize) * videoRect.width
        let pipH = pipW / shape.aspect
        let margin = videoRect.width * 0.03
        let px = settings.cameraPosition.isLeft
            ? videoRect.minX + margin
            : videoRect.maxX - margin - pipW
        let py = settings.cameraPosition.isBottom
            ? videoRect.minY + margin
            : videoRect.maxY - margin - pipH
        let box = CGRect(x: px, y: py, width: pipW, height: pipH)
        pipRect = box
        // For the "camera only" scene the webcam grows to fill the window rect.
        cameraFullRect = winRect
        let pipRadius = 18 * uiScale   // the Rounded shape's corners
        let rim = settings.cameraBorder.enabled ? CGFloat(settings.cameraBorderWidth) * uiScale : 0
        borderWidth = rim

        // The rim is the outline grown by its width and painted with the
        // gradient; the camera, masked to the outline, covers its middle — so
        // the two meet in one antialiased edge with no seam.
        let outline = shape.outline(in: box, count: 720, cornerRadius: pipRadius)
        pipMask = ShapeRaster.fill(outline) ?? CIImage.empty()
        pipRing = rim > 0.25 ? ShapeRaster.fill(outline, outset: rim, colors: settings.cameraBorder.colors) : nil
        let ui = uiScale, canvas = canvasRect
        pipShadow = settings.cameraShadow
            ? ShapeRaster.fill(outline, outset: rim).map { Self.dropShadow($0, uiScale: ui, canvas: canvas) }
            : nil

        morphFrom = CameraShape.supportOutline(outline, count: 360)
        morphTo = CameraShape.roundedRectSupport(in: winRect, radius: radius, count: 360)
        let fullGen = CIFilter.roundedRectangleGenerator()
        fullGen.extent = winRect
        fullGen.radius = Float(radius)
        fullGen.color = CIColor(red: 1, green: 1, blue: 1, alpha: 1)
        let fullMask = fullGen.outputImage?.cropped(to: winRect) ?? CIImage.empty()
        cameraFullMask = fullMask
        cameraFullShadow = settings.cameraShadow
            ? Self.dropShadow(fullMask, uiScale: uiScale, canvas: canvasRect)
            : nil

        watermark = settings.showWatermark
            ? FrameComposer.makeWatermark(text: "Made with TrackShot", uiScale: uiScale)
            : nil

        sortedClicks = events.clicks.sorted { $0.t < $1.t }
        smoothedSamples = FrameComposer.smoothSamples(events.samples,
                                                      duration: events.meta.duration,
                                                      smoothing: settings.cursorSmoothing)
    }

    /// Raw source frame + time -> fully composed canvas frame. Thread-safe.
    /// `camera` is an optional webcam frame drawn as a picture-in-picture.
    func compose(source: CIImage, camera: CIImage? = nil, at t: Double) -> CIImage {
        let layout = layoutTimeline.state(at: t)
        let cam = timeline.camera(at: t)
        let z = CGFloat(cam.scale)

        // Camera: convert top-left coords to bottom-left.
        let cyBL = srcH - CGFloat(cam.cy)
        let viewW = min(srcW / z, srcW)
        let viewH = min(srcH / z, srcH)
        var ox = CGFloat(cam.cx) - viewW / 2
        var oy = cyBL - viewH / 2
        ox = min(max(0, ox), srcW - viewW)
        oy = min(max(0, oy), srcH - viewH)

        // Apply zoom: magnify the visible region to (0,0,srcW,srcH). Redaction
        // happens FIRST, while we're still in source-pixel space: the regions
        // then ride the content for free at any zoom, and the hidden pixels
        // never reach the canvas, the encoder or the preview buffer.
        let zoomed = redact(source, at: t)
            .transformed(by: CGAffineTransform(translationX: -ox, y: -oy)
                .concatenating(CGAffineTransform(scaleX: z, y: z)))
            .cropped(to: CGRect(x: 0, y: 0, width: srcW, height: srcH))

        // Place into the canvas video area.
        var composed = zoomed
            .transformed(by: CGAffineTransform(scaleX: fit, y: fit)
                .concatenating(CGAffineTransform(translationX: videoRect.minX, y: videoRect.minY)))

        composed = drawOverlays(over: composed, t: t, z: z, viewOrigin: CGPoint(x: ox, y: oy))

        // Title bar sits above the video inside the window.
        if let windowChrome {
            composed = windowChrome.composited(over: composed)
        }

        // Round the corners and blend onto the background (animated per frame,
        // or the precomputed static background).
        let rawBG = animatedBG?.image(at: t, width: Int(canvasW), height: Int(canvasH))
        var result: CIImage
        if layout.screenAlpha > 0.999 {
            let bg = rawBG.map { (shadowLayer?.composited(over: $0).cropped(to: canvasRect)) ?? $0 }
                ?? backgroundWithShadow
            let blend = CIFilter.blendWithMask()
            blend.inputImage = composed
            blend.backgroundImage = bg
            blend.maskImage = mask
            result = blend.outputImage ?? composed
        } else {
            // Scene change: the window and its shadow fade and sink back about
            // the window's centre while the camera takes over (and grow back
            // into place when the screen returns).
            result = rawBG ?? backgroundPlain
            if layout.screenAlpha > 0.001 {
                let k = layout.screenScale
                let c = CGPoint(x: cameraFullRect.midX, y: cameraFullRect.midY)
                let sink = CGAffineTransform(translationX: c.x, y: c.y)
                    .scaledBy(x: k, y: k)
                    .translatedBy(x: -c.x, y: -c.y)
                if let shadowLayer {
                    result = Self.faded(shadowLayer, layout.screenAlpha).transformed(by: sink).composited(over: result)
                }
                let blend = CIFilter.blendWithMask()
                blend.inputImage = composed
                blend.backgroundImage = CIImage(color: .clear).cropped(to: canvasRect)
                blend.maskImage = Self.scaledBrightness(mask, layout.screenAlpha)
                if let window = blend.outputImage?.cropped(to: canvasRect) {
                    result = window.transformed(by: sink).composited(over: result)
                }
            }
            result = result.cropped(to: canvasRect)
        }

        // Keystrokes belong to the screen — fade them with it.
        if layout.screenAlpha > 0.4 { result = drawKeystrokes(over: result, at: t) }

        // Webcam: PiP by default, growing to fill the window for camera-only scenes.
        if settings.cameraEnabled, layout.cameraAlpha > 0.01 {
            if let avatar {
                let scene = settings.cameraBackdrop == .scene ? sceneImage(for: avatar.extent) : nil
                result = drawCameraLayer(avatar.image(at: t, over: scene), over: result, state: layout)
            } else if let camera {
                result = drawCameraLayer(processCamera(camera, at: t), over: result, state: layout)
            }
        }

        // On-video text (captions / lower thirds / titles) — above everything
        // but the watermark, so it also works over camera-only scenes.
        result = drawTexts(over: result, at: t)

        if let watermark {
            let margin = 18 * uiScale
            let wm = watermark.transformed(by: CGAffineTransform(
                translationX: canvasW - watermark.extent.width - margin, y: margin))
            result = wm.composited(over: result)
        }
        return result.cropped(to: canvasRect)
    }

    // MARK: - On-video text (caption / lower third / title)

    /// Rendered card per segment, cached — text drawing is expensive and the
    /// composer is recreated whenever settings (incl. the text) change.
    // Guarded by a lock: the preview render queue draws cards while the main
    // thread hit-tests them for drag-to-move (textFrames).
    private var textCardCache: [UUID: CIImage] = [:]
    /// The typewriter's partly typed card — one per segment, since playback
    /// moves forward and each length is only on screen for a frame or two.
    private var typingCardCache: [UUID: (count: Int, image: CIImage)] = [:]
    private let textCardLock = NSLock()

    private func drawTexts(over image: CIImage, at t: Double) -> CIImage {
        guard !settings.textSegments.isEmpty else { return image }
        var result = image
        for seg in settings.textSegments where t >= seg.start && t <= seg.end && !seg.text.isEmpty {
            guard let card = textCard(for: seg) else { continue }
            let anim = seg.effectiveAnimation
            let characters = Self.typedCharacterCount(seg)
            // The entrance never takes more than most of a short segment, and
            // every animation but None leaves with a short fade.
            let entrance = min(anim.entranceDuration(characters: characters), seg.duration * 0.6)
            let exit = anim == .none ? 0 : min(0.25, seg.duration * 0.3)
            var frame = anim.frame(at: entrance > 0 ? (t - seg.start) / entrance : 1)
            if exit > 0 { frame.alpha *= max(0, min(1, (seg.end - t) / exit)) }

            var img = card
            if frame.typed < 0.999 {
                let shown = Int((frame.typed * Double(characters)).rounded(.down))
                img = textCard(for: seg, typedCharacters: shown) ?? card
            }
            if !frame.isSettled { img = animate(img, frame) }
            let origin = textOrigin(for: seg, cardSize: card.extent.size)
            result = img.transformed(by: CGAffineTransform(translationX: origin.x, y: origin.y))
                .composited(over: result)
        }
        return result
    }

    /// Applies one entrance frame to a card in its own space (origin 0,0).
    private func animate(_ card: CIImage, _ f: TextAnimationFrame) -> CIImage {
        let box = card.extent
        var img = card
        if f.clipRise > 0.001 {
            // Baseline: slides up out of its own bottom edge.
            img = img.transformed(by: CGAffineTransform(translationX: 0, y: -CGFloat(f.clipRise) * box.height))
                .cropped(to: box)
        }
        if f.reveal < 0.999 {
            // Wipe: a soft edge travelling left to right.
            let feather = max(8 * uiScale, box.width * 0.12)
            let x = CGFloat(f.reveal) * (box.width + feather) - feather
            let gradient = CIFilter.linearGradient()
            gradient.point0 = CGPoint(x: box.minX + x, y: 0)
            gradient.point1 = CGPoint(x: box.minX + x + feather, y: 0)
            gradient.color0 = CIColor(red: 1, green: 1, blue: 1, alpha: 1)
            gradient.color1 = CIColor(red: 1, green: 1, blue: 1, alpha: 0)
            if let m = gradient.outputImage?.cropped(to: box) {
                img = img.applyingFilter("CISourceInCompositing", parameters: [kCIInputBackgroundImageKey: m])
            }
        }
        if f.blur > 0.05 {
            img = img.applyingGaussianBlur(sigma: f.blur * Double(uiScale))
        }
        if abs(f.scale - 1) > 0.0005 || abs(f.rotation) > 0.0005 {
            img = img.transformed(by: CGAffineTransform(translationX: box.midX, y: box.midY)
                .rotated(by: CGFloat(f.rotation))
                .scaledBy(x: CGFloat(f.scale), y: CGFloat(f.scale))
                .translatedBy(x: -box.midX, y: -box.midY))
        }
        if abs(f.dx) > 0.01 || abs(f.dy) > 0.01 {
            img = img.transformed(by: CGAffineTransform(translationX: CGFloat(f.dx) * uiScale,
                                                        y: CGFloat(f.dy) * uiScale))
        }
        return Self.faded(img, CGFloat(f.alpha))
    }

    /// Characters the typewriter types: the main line, then the lower third's role.
    private static func typedCharacterCount(_ seg: TextSegment) -> Int {
        seg.text.count + (seg.subtext ?? "").trimmingCharacters(in: .whitespaces).count
    }

    /// Where a text card sits on the canvas (bottom-left origin). A free
    /// position (dragged on the preview) wins; otherwise the 9-position
    /// anchor grid with edge margins. The card is width-capped + word-wrapped
    /// so long text can never overflow or shift its anchor.
    private func textOrigin(for seg: TextSegment, cardSize: CGSize) -> CGPoint {
        let w = cardSize.width, h = cardSize.height
        if let px = seg.posX, let py = seg.posY {
            // posY is measured from the TOP (screen-intuitive); canvas is
            // bottom-left. A small guard keeps the card on-canvas.
            let x = CGFloat(px) * canvasW - w / 2
            let y = canvasH - CGFloat(py) * canvasH - h / 2
            return CGPoint(x: min(max(4, x), max(4, canvasW - w - 4)),
                           y: min(max(4, y), max(4, canvasH - h - 4)))
        }
        let mx = canvasW * 0.05
        let my = canvasH * 0.06
        let x: CGFloat
        let y: CGFloat
        switch seg.effectiveAnchor {
        case .topLeft, .left, .bottomLeft:   x = mx
        case .top, .center, .bottom:         x = (canvasW - w) / 2
        case .topRight, .right, .bottomRight: x = canvasW - w - mx
        }
        switch seg.effectiveAnchor {
        case .topLeft, .top, .topRight:      y = canvasH - h - my
        case .left, .center, .right:         y = (canvasH - h) / 2
        case .bottomLeft, .bottom, .bottomRight: y = my
        }
        return CGPoint(x: max(0, x), y: max(0, y))
    }

    /// Hides the regions active at `t` behind frosted glass, a mosaic or a
    /// solid block. Runs on the raw frame in source-pixel space (top-left
    /// region coords, bottom-left Core Image coords), before any zoom.
    ///
    /// Two details keep the edges clean: `clampedToExtent()` goes AFTER the
    /// crop, so the filter samples real border pixels instead of mixing in
    /// transparent black (that mix is what shows up as a dark halo inside the
    /// edges), and every filtered patch is cropped back to a finite rect,
    /// because a clamped image has infinite extent and would otherwise smear
    /// across the whole frame.
    private func redact(_ source: CIImage, at t: Double) -> CIImage {
        guard !settings.blurRegions.isEmpty else { return source }
        let frame = source.extent
        guard frame.width > 1, frame.height > 1 else { return source }
        var result = source

        for r in settings.blurRegions where t >= r.start && t <= r.end {
            // Top-left source px -> Core Image's bottom-left, snapped to whole
            // pixels (a fractional rect resamples into a shimmering seam).
            let rect = CGRect(x: frame.minX + CGFloat(r.x),
                              y: frame.maxY - CGFloat(r.y) - CGFloat(r.height),
                              width: CGFloat(r.width), height: CGFloat(r.height))
                .integral.intersection(frame)
            guard rect.width >= 2, rect.height >= 2 else { continue }

            let short = min(rect.width, rect.height)
            let strength = CGFloat(r.effectiveStrength)
            let patch: CIImage
            switch r.style {
            case .pixelate:
                // Block size scales with the region so a small field and a
                // large panel both end up unreadable.
                let block = max(6, short * (0.06 + 0.16 * strength))
                patch = source
                    .cropped(to: rect)
                    .clampedToExtent()
                    .applyingFilter("CIPixellate", parameters: [
                        kCIInputCenterKey: CIVector(x: rect.minX, y: rect.minY),
                        kCIInputScaleKey: block])
                    .cropped(to: rect)
            case .blur:
                // Mosaic first, then blur the mosaic: a plain Gaussian over
                // screen text can often be sharpened back into something
                // readable, while blurring an already-destroyed image just
                // softens the blocks into frosted glass.
                let block = max(5, short * (0.05 + 0.12 * strength))
                let sigma = max(3, short * (0.03 + 0.09 * strength))
                let pad = ceil(sigma * 3)
                patch = source
                    .cropped(to: rect)
                    .clampedToExtent()
                    .applyingFilter("CIPixellate", parameters: [
                        kCIInputCenterKey: CIVector(x: rect.minX, y: rect.minY),
                        kCIInputScaleKey: block])
                    .cropped(to: rect.insetBy(dx: -pad, dy: -pad))
                    .clampedToExtent()
                    .applyingGaussianBlur(sigma: Double(sigma))
                    .cropped(to: rect)
            case .block:
                let ns = NSColor(hexString: r.colorHex ?? BlockColors.default)
                    ?? NSColor(hexString: BlockColors.default)!
                patch = CIImage(color: CIColor(color: ns) ?? CIColor(red: 0.09, green: 0.09, blue: 0.11))
                    .cropped(to: rect)
            }
            result = patch.composited(over: result)
        }
        return result
    }

    /// Canvas-space frames (bottom-left origin) of the regions active at `t`,
    /// so the preview overlay can outline, hit-test, move and resize them.
    /// Mirrors `toCanvas` for a rect, using the same zoom/pan the frame used.
    func blurFrames(at t: Double, z: CGFloat, viewOrigin: CGPoint) -> [(id: UUID, frame: CGRect)] {
        settings.blurRegions
            .filter { t >= $0.start && t <= $0.end }
            .map { r in
                // Top-left source rect -> canvas: map the bottom-left corner
                // (source y grows downward, canvas y grows upward).
                let bl = toCanvas(CGPoint(x: r.x, y: r.y + r.height), z: z, viewOrigin: viewOrigin)
                let tr = toCanvas(CGPoint(x: r.x + r.width, y: r.y), z: z, viewOrigin: viewOrigin)
                return (r.id, CGRect(x: bl.x, y: bl.y,
                                     width: max(1, tr.x - bl.x), height: max(1, tr.y - bl.y)))
            }
    }

    /// The zoom scale and visible-region origin at `t` — the editor needs them
    /// to map canvas points back into source pixels while a zoom is active.
    func viewport(at t: Double) -> (z: CGFloat, origin: CGPoint) {
        let cam = timeline.camera(at: t)
        let z = CGFloat(cam.scale)
        let viewW = min(srcW / z, srcW)
        let viewH = min(srcH / z, srcH)
        var ox = CGFloat(cam.cx) - viewW / 2
        var oy = (srcH - CGFloat(cam.cy)) - viewH / 2
        ox = min(max(0, ox), srcW - viewW)
        oy = min(max(0, oy), srcH - viewH)
        return (z, CGPoint(x: ox, y: oy))
    }

    /// Canvas point (bottom-left origin) -> source pixel (top-left origin) —
    /// the inverse of `toCanvas`, for dragging a region on the preview.
    func toSource(_ p: CGPoint, z: CGFloat, viewOrigin: CGPoint) -> CGPoint {
        let inViewX = (p.x - videoRect.minX) / fit
        let inViewY = (p.y - videoRect.minY) / fit
        let blX = inViewX / z + viewOrigin.x
        let blY = inViewY / z + viewOrigin.y
        return CGPoint(x: blX, y: srcH - blY)
    }

    /// Canvas-space frames (bottom-left origin) of every text visible at
    /// source-time `t` — powers click-to-select and drag-to-move on the
    /// editor preview. Later segments draw on top, so hit-test from the end.
    func textFrames(at t: Double) -> [(id: UUID, frame: CGRect)] {
        settings.textSegments
            .filter { t >= $0.start && t <= $0.end && !$0.text.isEmpty }
            .compactMap { seg in
                guard let card = textCard(for: seg) else { return nil }
                let origin = textOrigin(for: seg, cardSize: card.extent.size)
                return (seg.id, CGRect(origin: origin, size: card.extent.size))
            }
    }

    private func textCard(for seg: TextSegment) -> CIImage? {
        textCardLock.lock()
        defer { textCardLock.unlock() }
        if let cached = textCardCache[seg.id] { return cached }
        let img = renderTextCard(seg, typedCharacters: nil)
        textCardCache[seg.id] = img
        return img
    }

    /// The card with only its first `count` characters drawn — same size and
    /// layout as the full card (the rest is laid out but invisible), so the
    /// text types in place and the card never jumps.
    private func textCard(for seg: TextSegment, typedCharacters count: Int) -> CIImage? {
        textCardLock.lock()
        defer { textCardLock.unlock() }
        if let cached = typingCardCache[seg.id], cached.count == count { return cached.image }
        guard let img = renderTextCard(seg, typedCharacters: count) else { return nil }
        typingCardCache[seg.id] = (count, img)
        return img
    }

    private func renderTextCard(_ seg: TextSegment, typedCharacters: Int?) -> CIImage? {

        // User styling: size multiplier scales the whole card (type + padding);
        // colors override the style's built-in white-on-black look.
        let s = uiScale * CGFloat(seg.effectiveScale)
        let name = seg.text
        let sub = (seg.subtext ?? "").trimmingCharacters(in: .whitespaces)
        let textColor = seg.textColorHex.flatMap { NSColor(hexString: $0) } ?? .white
        let bgColor = seg.bgColorHex.flatMap { NSColor(hexString: $0) } ?? .black
        // Titles ship without a card (text + shadow); raising the opacity in
        // the style popover gives them one.
        let defaultBgAlpha: Double = seg.style == .caption ? 0.62 : (seg.style == .lowerThird ? 0.58 : 0)
        let bgAlpha = CGFloat(min(1, max(0, seg.bgOpacity ?? defaultBgAlpha)))
        let titleHasCard = seg.style == .title && bgAlpha > 0.01

        // Typography per style.
        let nameFont: NSFont
        let subFont = NSFont.systemFont(ofSize: 24 * s, weight: .medium)
        switch seg.style {
        case .caption:    nameFont = .systemFont(ofSize: 32 * s, weight: .semibold)
        case .lowerThird: nameFont = .systemFont(ofSize: 38 * s, weight: .bold)
        case .title:      nameFont = .systemFont(ofSize: 84 * s, weight: .bold)
        }
        // Wrapped, width-capped layout: long text folds into more lines instead
        // of growing past the canvas, so it always fits and stays anchored.
        // Lines align with the anchor's column so every position reads intentional.
        let para = NSMutableParagraphStyle()
        switch seg.effectiveAnchor {
        case .topLeft, .left, .bottomLeft:    para.alignment = .left
        case .top, .center, .bottom:          para.alignment = seg.style == .lowerThird ? .left : .center
        case .topRight, .right, .bottomRight: para.alignment = .right
        }
        para.lineBreakMode = .byWordWrapping
        let nameAttr = NSMutableAttributedString(string: name, attributes: [
            .font: nameFont, .foregroundColor: textColor, .paragraphStyle: para])
        let subAttr = NSMutableAttributedString(string: sub, attributes: [
            .font: subFont, .foregroundColor: textColor.withAlphaComponent(0.78), .paragraphStyle: para])
        if let typed = typedCharacters {
            // Not yet typed: laid out, drawn clear.
            Self.hide(nameAttr, after: typed)
            Self.hide(subAttr, after: max(0, typed - name.count))
        }

        // Card geometry. A title with a card needs real padding around the text.
        let padX = (seg.style == .title ? (titleHasCard ? 28 * s : 4 * s) : 20 * s)
        let padY = (seg.style == .title ? (titleHasCard ? 14 * s : 4 * s) : 12 * s)
        let accentW = seg.style == .lowerThird ? 6 * s : 0
        let textLead = seg.style == .lowerThird ? 12 * s : 0
        let lineGap = sub.isEmpty ? 0 : 5 * s
        let maxContentW = canvasW * 0.88 - padX * 2 - accentW - textLead
        let bounds = CGSize(width: maxContentW, height: canvasH * 0.8)
        let opts: NSString.DrawingOptions = [.usesLineFragmentOrigin]
        let nameSize = nameAttr.boundingRect(with: bounds, options: opts).size
        let subSize = sub.isEmpty ? .zero : subAttr.boundingRect(with: bounds, options: opts).size
        let contentW = min(maxContentW, max(nameSize.width, subSize.width))
        let w = ceil(contentW + padX * 2 + accentW + textLead)
        let h = ceil(nameSize.height + subSize.height + lineGap + padY * 2)
        guard w > 1, h > 1, w < 16000 else { return nil }

        guard let ctx = CGContext(data: nil, width: Int(w), height: Int(h),
                                  bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        let ns = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ns

        // Background per style.
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        switch seg.style {
        case .caption:
            let path = NSBezierPath(roundedRect: rect, xRadius: h / 2, yRadius: h / 2)
            bgColor.withAlphaComponent(bgAlpha).setFill()
            path.fill()
        case .lowerThird:
            let path = NSBezierPath(roundedRect: rect, xRadius: 10 * s, yRadius: 10 * s)
            bgColor.withAlphaComponent(bgAlpha).setFill()
            path.fill()
            // Brand-red accent bar on the leading edge, clipped to the card.
            NSGraphicsContext.saveGraphicsState()
            path.addClip()
            NSColor(calibratedRed: 0.94, green: 0.26, blue: 0.20, alpha: 1).setFill()
            NSBezierPath(rect: CGRect(x: 0, y: 0, width: accentW, height: h)).fill()
            NSGraphicsContext.restoreGraphicsState()
        case .title:
            // No card by default — text with a soft shadow, drawn below. When
            // the user raises the background opacity, a rounded card appears.
            if titleHasCard {
                let path = NSBezierPath(roundedRect: rect, xRadius: 16 * s, yRadius: 16 * s)
                bgColor.withAlphaComponent(bgAlpha).setFill()
                path.fill()
            }
        }

        // Text (title gets a shadow for legibility on any background).
        if seg.style == .title {
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.55)
            shadow.shadowBlurRadius = 10 * s
            shadow.shadowOffset = NSSize(width: 0, height: -2 * s)
            shadow.set()
        }
        let textX = padX + accentW + textLead
        if sub.isEmpty {
            nameAttr.draw(with: CGRect(x: textX, y: (h - nameSize.height) / 2,
                                       width: contentW, height: ceil(nameSize.height)),
                          options: opts)
        } else {
            nameAttr.draw(with: CGRect(x: textX, y: padY + subSize.height + lineGap,
                                       width: contentW, height: ceil(nameSize.height)),
                          options: opts)
            subAttr.draw(with: CGRect(x: textX, y: padY,
                                      width: contentW, height: ceil(subSize.height)),
                         options: opts)
        }
        NSGraphicsContext.restoreGraphicsState()

        guard let cg = ctx.makeImage() else { return nil }
        return CIImage(cgImage: cg)
    }

    /// Makes everything after the first `count` characters transparent.
    private static func hide(_ text: NSMutableAttributedString, after count: Int) {
        let string = text.string
        guard count < string.count else { return }
        let from = string.index(string.startIndex, offsetBy: max(0, count))
        text.addAttribute(.foregroundColor, value: NSColor.clear,
                          range: NSRange(from..<string.endIndex, in: string))
    }

    /// Source-pixel point (top-left origin) -> canvas point (bottom-left origin).
    private func toCanvas(_ p: CGPoint, z: CGFloat, viewOrigin: CGPoint) -> CGPoint {
        let pBL = CGPoint(x: p.x, y: srcH - p.y)
        let inView = CGPoint(x: (pBL.x - viewOrigin.x) * z, y: (pBL.y - viewOrigin.y) * z)
        return CGPoint(x: videoRect.minX + inView.x * fit, y: videoRect.minY + inView.y * fit)
    }

    private func drawOverlays(over image: CIImage, t: Double, z: CGFloat, viewOrigin: CGPoint) -> CIImage {
        var result = image

        // Spotlight: darken the frame except a soft circle around the cursor.
        if settings.cursorSpotlight, settings.spotlightDim > 0.01, let cursorPos = cursorPosition(at: t) {
            let center = toCanvas(cursorPos, z: z, viewOrigin: viewOrigin)
            let inner = min(canvasW, canvasH) * 0.16
            let outer = min(canvasW, canvasH) * 0.34
            let grad = CIFilter.radialGradient()
            grad.center = center
            grad.radius0 = Float(inner)
            grad.radius1 = Float(outer)
            grad.color0 = CIColor(red: 0, green: 0, blue: 0, alpha: 0)
            grad.color1 = CIColor(red: 0, green: 0, blue: 0, alpha: CGFloat(min(1, settings.spotlightDim)))
            if let dark = grad.outputImage?.cropped(to: canvasRect) {
                result = dark.composited(over: result)
            }
        }

        // Click ripples: clicks within the last 0.5 s.
        if settings.clickRipples {
            for click in recentClicks(at: t, window: 0.5) {
                let prog = CGFloat((t - click.t) / 0.5)
                let eased = 1 - pow(1 - prog, 2)
                let center = toCanvas(CGPoint(x: click.x, y: click.y), z: z, viewOrigin: viewOrigin)
                let radius = (10 + 55 * eased) * uiScale
                let alpha = 0.38 * (1 - prog)
                let grad = CIFilter.radialGradient()
                grad.center = center
                grad.radius0 = Float(radius * 0.55)
                grad.radius1 = Float(radius)
                grad.color0 = CIColor(red: 1, green: 1, blue: 1, alpha: alpha)
                grad.color1 = CIColor(red: 1, green: 1, blue: 1, alpha: 0)
                if let ring = grad.outputImage?.cropped(to: CGRect(
                    x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)) {
                    result = ring.composited(over: result)
                }
            }
        }

        // Cursor halo: a soft yellow disc riding with the cursor. A fresh click
        // (same 0.32 s window as the press bounce) grows it and warms the color
        // toward orange, then it settles back.
        if settings.cursorHalo, let cursorPos = cursorPosition(at: t) {
            let center = toCanvas(cursorPos, z: z, viewOrigin: viewOrigin)
            var press: CGFloat = 0
            if let last = recentClicks(at: t, window: 0.32).last {
                press = CGFloat(sin(Double.pi * min(1, max(0, (t - last.t) / 0.32))))
            }
            let radius = (30 + 13 * press) * uiScale
            let color = CIColor(red: 1.0,
                                green: 0.84 - 0.30 * press,
                                blue: 0.20 - 0.14 * press,
                                alpha: 0.30 + 0.14 * press)
            let grad = CIFilter.radialGradient()
            grad.center = center
            grad.radius0 = Float(radius * 0.72)
            grad.radius1 = Float(radius)
            grad.color0 = color
            grad.color1 = CIColor(red: color.red, green: color.green, blue: color.blue, alpha: 0)
            if let halo = grad.outputImage?.cropped(to: CGRect(
                x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)) {
                result = halo.composited(over: result)
            }
        }

        // Cursor with a small "press" bounce on click. Uses the real captured
        // shape (I-beam, hand, resize, …) when available, else the arrow.
        if !settings.hideCursor, let cursorPos = cursorPosition(at: t) {
            let active = activeCursor(at: t)
            if active.image.extent.width > 0 {
                let pos = toCanvas(cursorPos, z: z, viewOrigin: viewOrigin)
                var worldScale = z * fit
                if let last = recentClicks(at: t, window: 0.32).last {
                    let prog = (t - last.t) / 0.32
                    // Screen Studio-style: the cursor briefly grows on click.
                    let grow = 0.4 * sin(Double.pi * min(1, max(0, prog)))
                    worldScale *= CGFloat(1 + grow)
                }
                let h = active.image.extent.height * worldScale
                let hs = CGPoint(x: active.hotspot.x * worldScale, y: active.hotspot.y * worldScale)
                let cursor = active.image
                    .transformed(by: CGAffineTransform(scaleX: worldScale, y: worldScale))
                    .transformed(by: CGAffineTransform(translationX: pos.x - hs.x, y: pos.y - (h - hs.y)))
                result = cursor.composited(over: result)
            }
        }
        return result
    }

    /// Draws recent key presses as a fading row of capsules at bottom-center.
    private func drawKeystrokes(over image: CIImage, at t: Double) -> CIImage {
        guard !sortedKeys.isEmpty else { return image }
        let window = 1.4
        // Keys pressed within the window, most recent last (up to 6).
        var recent: [KeyEvent] = []
        for k in sortedKeys where k.t <= t && t - k.t <= window { recent.append(k) }
        guard !recent.isEmpty else { return image }
        if recent.count > 6 { recent = Array(recent.suffix(6)) }

        let gap = 8 * uiScale
        let items: [(image: CIImage, width: CGFloat, t: Double)] = recent.compactMap { ev in
            guard let cap = keyImages[ev.text] else { return nil }
            return (cap.image, cap.width, ev.t)
        }
        guard !items.isEmpty else { return image }

        let totalW = items.reduce(0) { $0 + $1.width } + gap * CGFloat(items.count - 1)
        var x = (canvasW - totalW) / 2
        let y = canvasH * 0.06
        var result = image
        for item in items {
            let age = t - item.t
            let opacity = max(0, min(1, (window - age) / 0.4))
            let placed = item.image
                .applyingFilter("CIColorMatrix", parameters: [
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(opacity))])
                .transformed(by: CGAffineTransform(translationX: x, y: y))
            result = placed.composited(over: result)
            x += item.width + gap
        }
        return result
    }

    // MARK: Webcam backdrop (blur / scene) + touch-up

    private lazy var segmenter = PersonSegmenter()
    private let sceneLock = NSLock()
    private var sceneCache: (key: String, image: CIImage)?

    /// The gradient scene rendered at the camera frame's size (cached — the
    /// mesh render is a few ms and the size never changes mid-clip).
    private func sceneImage(for ext: CGRect) -> CIImage {
        let key = "\(settings.cameraScene)-\(Int(ext.width))x\(Int(ext.height))"
        sceneLock.lock()
        defer { sceneLock.unlock() }
        if let c = sceneCache, c.key == key { return c.image }
        let img = GradientPreset.preset(id: settings.cameraScene)
            .makeImage(width: max(2, Int(ext.width)), height: max(2, Int(ext.height)))
            .transformed(by: CGAffineTransform(translationX: ext.minX, y: ext.minY))
            .cropped(to: ext)
        sceneCache = (key, img)
        return img
    }

    /// Applies the webcam backdrop (person-segmented blur or scene) to a raw
    /// camera frame. Fully on-device. If segmentation fails, the frame passes
    /// through untouched — a webcam bubble must never render broken.
    private func processCamera(_ camera: CIImage, at t: Double) -> CIImage {
        guard settings.cameraBackdrop != .none else { return camera }
        let ext = camera.extent
        guard ext.width > 1, ext.height > 1 else { return camera }
        guard let mask = segmenter.mask(for: camera, at: t) else { return camera }

        let background: CIImage
        if settings.cameraBackdrop == .blur {
            background = camera.clampedToExtent()
                .applyingGaussianBlur(sigma: ext.width / 55)   // ~35 at 1920 — a real "portrait" blur
                .cropped(to: ext)
        } else {
            background = sceneImage(for: ext)
        }
        let blend = CIFilter.blendWithMask()
        blend.inputImage = camera
        blend.backgroundImage = background
        blend.maskImage = mask
        return blend.outputImage?.cropped(to: ext) ?? camera
    }

    /// Multiplies an image's RGB by `k` — used to fade a white mask (k<1 → the
    /// masked region composites at partial alpha).
    private static func scaledBrightness(_ img: CIImage, _ k: CGFloat) -> CIImage {
        img.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: k, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: k, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: k, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)
        ])
    }

    /// Fades an image to `k` opacity. CIColorMatrix works on unpremultiplied
    /// color, so only alpha scales — scaling RGB too would also darken it.
    private static func faded(_ img: CIImage, _ k: CGFloat) -> CIImage {
        guard k < 0.999 else { return img }
        return img.applyingFilter("CIColorMatrix", parameters: [
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: max(0, k))])
    }

    /// A soft drop shadow under a white shape: black at half opacity, nudged
    /// down and blurred.
    private static func dropShadow(_ shape: CIImage, uiScale: CGFloat, canvas: CGRect) -> CIImage {
        shape.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0.5)])
            .transformed(by: CGAffineTransform(translationX: 0, y: -6 * uiScale))
            .applyingGaussianBlur(sigma: 14 * uiScale)
            .cropped(to: canvas)
    }

    /// Draws the webcam according to the layout scene: the shaped bubble by
    /// default, morphing into the full window for "camera only" and back.
    /// Appearing or leaving at bubble size it pops — scaling about its centre
    /// as it fades — instead of just dissolving.
    private func drawCameraLayer(_ camera: CIImage, over image: CIImage, state: LayoutState) -> CIImage {
        guard camera.extent.width > 0, camera.extent.height > 0 else { return image }
        let f = state.cameraFull
        let alpha = state.cameraAlpha
        let pop = 0.6 + 0.4 * alpha
        let c = CGPoint(x: pipRect.midX, y: pipRect.midY)
        let popT = CGAffineTransform(translationX: c.x, y: c.y)
            .scaledBy(x: pop, y: pop)
            .translatedBy(x: -c.x, y: -c.y)

        if f < 0.001 {
            // The bubble, straight from its precomputed shape.
            let still = pop > 0.999
            return drawShapedCamera(camera, in: still ? pipRect : pipRect.applying(popT),
                                    mask: still ? pipMask : pipMask.transformed(by: popT),
                                    ring: still ? pipRing : pipRing?.transformed(by: popT),
                                    shadow: still ? pipShadow : pipShadow?.transformed(by: popT),
                                    alpha: alpha, over: image)
        }
        if f > 0.999 {
            return drawShapedCamera(camera, in: cameraFullRect, mask: cameraFullMask, ring: nil,
                                    shadow: cameraFullShadow, alpha: alpha, over: image)
        }

        // Mid-morph: blend the bubble's outline into the window's point by
        // point. These masks are on screen for one frame each, so they render
        // at a capped size and scale up.
        let from = pipRect.applying(popT)
        let rect = CGRect(x: from.minX + (cameraFullRect.minX - from.minX) * f,
                          y: from.minY + (cameraFullRect.minY - from.minY) * f,
                          width: from.width + (cameraFullRect.width - from.width) * f,
                          height: from.height + (cameraFullRect.height - from.height) * f)
        let points = zip(morphFrom, morphTo).map { a, b -> CGPoint in
            let p = a.applying(popT)
            return CGPoint(x: p.x + (b.x - p.x) * f, y: p.y + (b.y - p.y) * f)
        }
        let cap: CGFloat = 1280
        guard let mask = ShapeRaster.fill(points, maxSide: cap) else { return image }
        // The rim dissolves as the bubble grows; the window has none.
        let rimFade = (1 - f) * (1 - f)
        var ring: CIImage?
        if borderWidth > 0.25, rimFade > 0.02,
           let r = ShapeRaster.fill(points, outset: borderWidth, colors: settings.cameraBorder.colors, maxSide: cap) {
            ring = Self.faded(r, rimFade)
        }
        let shadow = settings.cameraShadow ? Self.dropShadow(mask, uiScale: uiScale, canvas: canvasRect) : nil
        return drawShapedCamera(camera, in: rect, mask: mask, ring: ring, shadow: shadow,
                                alpha: alpha, over: image)
    }

    /// Shadow, then rim, then the camera aspect-filled into `rect` and cut to
    /// `mask` (alpha) — all faded together by `alpha`.
    private func drawShapedCamera(_ camera: CIImage, in rect: CGRect, mask: CIImage, ring: CIImage?,
                                  shadow: CIImage?, alpha: CGFloat, over image: CIImage) -> CIImage {
        var result = image
        if let shadow { result = Self.faded(shadow, alpha).composited(over: result) }
        if let ring { result = Self.faded(ring, alpha).composited(over: result) }

        let ext = camera.extent
        let scale = max(rect.width / ext.width, rect.height / ext.height)
        let scaled = camera
            .transformed(by: CGAffineTransform(translationX: -ext.minX, y: -ext.minY))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let sExt = scaled.extent
        let positioned = scaled.transformed(by: CGAffineTransform(
            translationX: rect.midX - sExt.width / 2, y: rect.midY - sExt.height / 2))

        let blend = CIFilter.blendWithAlphaMask()
        blend.inputImage = positioned
        blend.backgroundImage = result
        blend.maskImage = Self.faded(mask, alpha)
        return blend.outputImage?.cropped(to: canvasRect) ?? result
    }

    /// The cursor image + hotspot to draw at time t.
    private func activeCursor(at t: Double) -> (image: CIImage, hotspot: CGPoint) {
        guard !cursorShapes.isEmpty, !cursorTrack.isEmpty else {
            return (cursorImage, cursorHotspot)
        }
        // Binary search the last track entry with time <= t.
        var lo = 0, hi = cursorTrack.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if cursorTrack[mid].t <= t { lo = mid } else { hi = mid - 1 }
        }
        let idx = cursorTrack[lo].shape
        if idx >= 0, idx < cursorShapes.count { return cursorShapes[idx] }
        return (cursorImage, cursorHotspot)
    }

    /// Clicks with click.t <= t < click.t + window (binary search, stateless).
    private func recentClicks(at t: Double, window: Double) -> ArraySlice<ClickEvent> {
        guard !sortedClicks.isEmpty else { return [] }
        var lo = 0, hi = sortedClicks.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if sortedClicks[mid].t < t - window { lo = mid + 1 } else { hi = mid }
        }
        var end = lo
        while end < sortedClicks.count && sortedClicks[end].t <= t { end += 1 }
        return sortedClicks[lo..<end]
    }

    /// Smoothed cursor position at time t (binary search over the precomputed track).
    private func cursorPosition(at t: Double) -> CGPoint? {
        let samples = smoothedSamples
        guard !samples.isEmpty else { return nil }
        var lo = 0, hi = samples.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if samples[mid].t <= t { lo = mid } else { hi = mid - 1 }
        }
        let a = samples[lo]
        if lo == samples.count - 1 || a.t >= t {
            return CGPoint(x: a.x, y: a.y)
        }
        let b = samples[lo + 1]
        let f = (t - a.t) / max(1e-6, b.t - a.t)
        return CGPoint(x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f)
    }

    /// Spring-smooths the raw 120 Hz mouse track onto a uniform grid.
    /// smoothing 0 -> raw track, 1 -> heavy cinematic smoothing.
    private static func smoothSamples(_ raw: [MouseSample], duration: Double, smoothing: Double) -> [MouseSample] {
        guard !raw.isEmpty else { return [] }
        guard smoothing > 0.01 else { return raw }
        let omega = 30.0 - 24.0 * min(1, max(0, smoothing))   // 30 (snappy) ... 6 (floaty)
        let fps = 120.0
        let dt = 1.0 / fps
        let n = Int(duration * fps) + 2

        var result: [MouseSample] = []
        result.reserveCapacity(n)
        var x = raw[0].x, y = raw[0].y, vx = 0.0, vy = 0.0
        var idx = 0
        for i in 0..<n {
            let t = Double(i) * dt
            while idx < raw.count - 1 && raw[idx + 1].t <= t { idx += 1 }
            let target = raw[idx]
            springStep(&x, &vx, target: target.x, omega: omega, dt: dt)
            springStep(&y, &vy, target: target.y, omega: omega, dt: dt)
            result.append(MouseSample(t: t, x: x, y: y))
        }
        return result
    }

    private static func springStep(_ x: inout Double, _ v: inout Double, target: Double, omega: Double, dt: Double) {
        let f = x - target
        let temp = (v + omega * f) * dt
        let decay = exp(-omega * dt)
        x = target + (f + temp) * decay
        v = (v - omega * temp) * decay
    }

    /// Exposed for tests: the webcam PiP box in canvas coordinates.
    var pipRectForTesting: CGRect { pipRect }

    /// Renders a composed frame to CGImage (used by thumbnails/fallback preview).
    func renderCGImage(_ image: CIImage) -> CGImage? {
        ciContext.createCGImage(image, from: canvasRect,
                                format: .BGRA8,
                                colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    }

    // MARK: - Window chrome (title bar, thread-safe CoreGraphics)

    private static func makeChrome(style: WindowFrameStyle, width: Int, height: Int) -> CIImage? {
        guard width > 0, height > 0 else { return nil }
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(data: nil, width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let W = CGFloat(width), H = CGFloat(height)

        // Bar background.
        let barColor: [CGFloat] = style.isDark ? [0.17, 0.17, 0.19, 1] : [0.93, 0.93, 0.94, 1]
        ctx.setFillColor(CGColor(colorSpace: srgb, components: barColor)!)
        ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        // Hairline separator at the bottom of the bar.
        ctx.setFillColor(CGColor(colorSpace: srgb, components: style.isDark
            ? [0, 0, 0, 0.5] : [0, 0, 0, 0.12])!)
        ctx.fill(CGRect(x: 0, y: 0, width: W, height: max(1, H * 0.03)))

        // Traffic lights.
        let r = H * 0.19
        let cy = H / 2
        let colors: [[CGFloat]] = [[0.99, 0.37, 0.34, 1], [0.99, 0.74, 0.18, 1], [0.16, 0.78, 0.25, 1]]
        var cx = H * 0.9
        for c in colors {
            ctx.setFillColor(CGColor(colorSpace: srgb, components: c)!)
            ctx.fillEllipse(in: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
            cx += r * 3.1
        }

        // Browser: a centered URL pill.
        if style.isBrowser {
            let pillW = W * 0.5, pillH = H * 0.52
            let pill = CGRect(x: (W - pillW) / 2, y: (H - pillH) / 2, width: pillW, height: pillH)
            let path = CGPath(roundedRect: pill, cornerWidth: pillH / 2, cornerHeight: pillH / 2, transform: nil)
            ctx.addPath(path)
            ctx.setFillColor(CGColor(colorSpace: srgb, components: style.isDark
                ? [0.10, 0.10, 0.12, 1] : [1, 1, 1, 1])!)
            ctx.fillPath()
        }

        guard let cg = ctx.makeImage() else { return nil }
        return CIImage(cgImage: cg)
    }

    // MARK: - Watermark (CoreText, thread-safe)

    private static func makeWatermark(text: String, uiScale: CGFloat) -> CIImage? {
        let fontSize = 13 * uiScale
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, fontSize, nil)
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: CGColor(colorSpace: srgb, components: [1, 1, 1, 0.9])!
        ]
        let attributed = NSAttributedString(string: text, attributes: attrs)
        let line = CTLineCreateWithAttributedString(attributed)
        let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
        let padH = 10 * uiScale, padV = 6 * uiScale
        let w = Int(ceil(bounds.width + padH * 2))
        let h = Int(ceil(bounds.height + padV * 2))
        guard w > 0, h > 0,
              let ctx = CGContext(data: nil, width: w, height: h,
                                  bitsPerComponent: 8, bytesPerRow: 0,
                                  space: srgb,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let capsule = CGPath(roundedRect: CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h)),
                             cornerWidth: CGFloat(h) / 2, cornerHeight: CGFloat(h) / 2, transform: nil)
        ctx.addPath(capsule)
        ctx.setFillColor(CGColor(colorSpace: srgb, components: [0, 0, 0, 0.35])!)
        ctx.fillPath()
        ctx.textPosition = CGPoint(x: padH, y: padV - bounds.minY)
        CTLineDraw(line, ctx)
        guard let cg = ctx.makeImage() else { return nil }
        return CIImage(cgImage: cg)
    }

    /// A dark key-cap capsule with white text, e.g. "⌘C".
    private static func makeKeyCapsule(text: String, uiScale: CGFloat) -> (image: CIImage, width: CGFloat)? {
        let fontSize = 26 * uiScale
        let font = CTFontCreateWithName("HelveticaNeue-Medium" as CFString, fontSize, nil)
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: CGColor(colorSpace: srgb, components: [1, 1, 1, 1])!
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
        let padH = 16 * uiScale, padV = 10 * uiScale
        let w = Int(ceil(bounds.width + padH * 2))
        let h = Int(ceil(bounds.height + padV * 2))
        guard w > 0, h > 0,
              let ctx = CGContext(data: nil, width: w, height: h,
                                  bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h))
        let radius = min(CGFloat(h) * 0.28, 14 * uiScale)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
        ctx.setFillColor(CGColor(colorSpace: srgb, components: [0.09, 0.09, 0.11, 0.9])!)
        ctx.fillPath()
        // Subtle top highlight rim.
        ctx.addPath(CGPath(roundedRect: rect.insetBy(dx: 1, dy: 1), cornerWidth: radius, cornerHeight: radius, transform: nil))
        ctx.setStrokeColor(CGColor(colorSpace: srgb, components: [1, 1, 1, 0.14])!)
        ctx.setLineWidth(max(1, uiScale))
        ctx.strokePath()
        ctx.textPosition = CGPoint(x: padH, y: padV - bounds.minY)
        CTLineDraw(line, ctx)
        guard let cg = ctx.makeImage() else { return nil }
        return (CIImage(cgImage: cg), CGFloat(w))
    }
}
