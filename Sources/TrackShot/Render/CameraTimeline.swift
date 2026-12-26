import Foundation
import CoreGraphics

struct ZoomSettings: Equatable {
    var enabled = true
    var maxZoom: Double = 1.8          // default zoom level for auto-generated segments
    var leadIn: Double = 0.35          // zoom starts this long before the click
    var holdAfter: Double = 1.7        // stay zoomed this long after the last click
    var clusterGap: Double = 2.4       // clicks closer than this share one segment
}

/// One editable zoom moment on the timeline. Times are in seconds; `scale` is
/// the zoom factor (1 = no zoom). The camera follows the cursor within the
/// segment with a dead zone, so a segment doesn't need an explicit target.
struct ZoomSegment: Identifiable, Hashable, Codable {
    var id = UUID()
    var start: Double
    var end: Double
    var scale: Double
    /// Optional fixed focus point in source pixels (top-left origin). When set,
    /// the camera holds this spot instead of following the cursor — used by the
    /// "draw a circle to zoom there" gesture.
    var targetX: Double?
    var targetY: Double?

    var duration: Double { max(0, end - start) }
}

/// The on-screen composition of the webcam and the screen recording during a
/// stretch of the timeline. Transitions between modes are animated.
enum CameraLayout: String, Codable, CaseIterable, Identifiable {
    case both        // screen recording with the webcam as a PiP (default)
    case cameraOnly  // full-screen webcam
    case screenOnly  // screen only, webcam hidden

    var id: String { rawValue }
    var label: String {
        switch self {
        case .both: return "Camera + Screen"
        case .cameraOnly: return "Camera only"
        case .screenOnly: return "Screen only"
        }
    }
    var shortLabel: String {
        switch self {
        case .both: return "Cam + Screen"
        case .cameraOnly: return "Camera"
        case .screenOnly: return "Screen"
        }
    }
    var icon: String {
        switch self {
        case .both: return "rectangle.inset.filled.and.person.filled"
        case .cameraOnly: return "person.crop.rectangle.fill"
        case .screenOnly: return "rectangle.fill"
        }
    }
}

/// A timeline segment that pins the layout (camera/screen mix) for its range.
struct LayoutSegment: Identifiable, Hashable, Codable {
    var id = UUID()
    var start: Double
    var end: Double
    var mode: CameraLayout
    var duration: Double { max(0, end - start) }
}

/// The essential on-video text styles — deliberately few.
enum TextStyle: String, Codable, CaseIterable, Identifiable {
    case caption      // small pill, bottom-centre
    case lowerThird   // news-style name + role, bottom-left
    case title        // big centred title

    var id: String { rawValue }
    var label: String {
        switch self {
        case .caption: return "Caption"
        case .lowerThird: return "Lower third"
        case .title: return "Title"
        }
    }
    var icon: String {
        switch self {
        case .caption: return "captions.bubble"
        case .lowerThird: return "person.text.rectangle"
        case .title: return "textformat.size"
        }
    }
    var defaultDuration: Double {
        switch self {
        case .caption: return 3.0
        case .lowerThird: return 4.0
        case .title: return 2.5
        }
    }
}

/// Where a text sits on the canvas — a 3×3 grid: corners, edge centres, centre.
enum TextAnchor: String, Codable, CaseIterable {
    case topLeft, top, topRight
    case left, center, right
    case bottomLeft, bottom, bottomRight

    /// Row-major 3×3 layout for the position picker.
    static let grid: [[TextAnchor]] = [
        [.topLeft, .top, .topRight],
        [.left, .center, .right],
        [.bottomLeft, .bottom, .bottomRight],
    ]

    var symbol: String {
        switch self {
        case .topLeft: return "square.grid.3x3.topleft.filled"
        case .top: return "square.grid.3x3.topmiddle.filled"
        case .topRight: return "square.grid.3x3.topright.filled"
        case .left: return "square.grid.3x3.middleleft.filled"
        case .center: return "square.grid.3x3.middle.filled"
        case .right: return "square.grid.3x3.middleright.filled"
        case .bottomLeft: return "square.grid.3x3.bottomleft.filled"
        case .bottom: return "square.grid.3x3.bottommiddle.filled"
        case .bottomRight: return "square.grid.3x3.bottomright.filled"
        }
    }
}

extension TextStyle {
    /// Where each style sits unless the user picks a position.
    var defaultAnchor: TextAnchor {
        switch self {
        case .caption: return .bottom
        case .lowerThird: return .bottomLeft
        case .title: return .center
        }
    }
}

/// A timeline segment that shows text on the video for its range (source time,
/// so cuts never desync it from the content).
struct TextSegment: Identifiable, Hashable, Codable {
    var id = UUID()
    var start: Double
    var end: Double
    var text: String
    /// Second line for the lower third (the person's role/affiliation).
    var subtext: String?
    var style: TextStyle
    /// nil = the style's default position (older edits keep decoding).
    var anchor: TextAnchor?
    // Per-segment styling (0.5.0) — nil = the style's built-in look, so
    // older edits keep decoding and keep rendering exactly as before.
    /// Overall size multiplier for the card (fonts + padding), 0.6…1.8.
    var scale: Double?
    /// Text color as "#RRGGBB"; nil = white.
    var textColorHex: String?
    /// Card/pill background color as "#RRGGBB"; nil = black. (Titles have no card.)
    var bgColorHex: String?
    /// Card/pill background opacity 0…1; nil = the style's default.
    var bgOpacity: Double?
    /// Free position — the card's CENTER, normalized 0…1 (x from left,
    /// y from top). Set by dragging the text on the preview; nil = the
    /// anchor grid position. Picking a grid position clears it.
    var posX: Double?
    var posY: Double?
    /// How the text arrives (0.9.3); nil = the original short fade, so older
    /// edits keep decoding and keep animating as before.
    var animation: TextAnimation?

    var duration: Double { max(0, end - start) }

    var effectiveAnchor: TextAnchor { anchor ?? style.defaultAnchor }
    var effectiveScale: Double { min(1.8, max(0.6, scale ?? 1)) }
    var effectiveAnimation: TextAnimation { animation ?? .fade }
}

/// The fill colors offered for a Solid region — enough to match any UI without
/// making the user open a color picker. First entry is the default.
enum BlockColors {
    static let all: [String] = [
        "#17171B",  // near-black
        "#FFFFFF",  // white
        "#8A8F98",  // grey
        "#D64541",  // red
        "#E8913A",  // amber
        "#3FA45B",  // green
        "#3B7DD8",  // blue
        "#6C5CE7",  // violet
        "#E86FA9",  // pink
        "#1B4B5A",  // deep teal
    ]
    static let `default` = all[0]
}

/// How a redacted region hides what's under it.
enum RedactStyle: String, Codable, CaseIterable, Identifiable {
    case blur       // frosted glass
    case pixelate   // mosaic
    case block      // solid fill

    var id: String { rawValue }
    var label: String {
        switch self {
        case .blur: return "Frosted"
        case .pixelate: return "Mosaic"
        case .block: return "Solid"
        }
    }
    var icon: String {
        switch self {
        case .blur: return "drop.fill"
        case .pixelate: return "squareshape.split.3x3"
        case .block: return "rectangle.fill"
        }
    }
}

/// A rectangle that hides part of the screen for a stretch of the recording —
/// a password field, an email address, a customer name.
///
/// The rect lives in SOURCE pixels with a top-left origin (the same convention
/// as `ZoomSegment.targetX/Y` and `ClickEvent`), and the times are source time,
/// so a region stays glued to the content it covers through cuts and zooms.
struct BlurRegion: Identifiable, Hashable, Codable {
    var id = UUID()
    var start: Double
    var end: Double
    var x: Double
    var y: Double
    var width: Double
    var height: Double
    var style: RedactStyle = .blur
    /// 0…1; drives the blur sigma / mosaic block size relative to the region.
    var strength: Double = 0.5
    /// Fill color for `.block` as "#RRGGBB"; nil = the default graphite, so
    /// older edits keep decoding and keep rendering exactly as before.
    var colorHex: String?

    var duration: Double { max(0, end - start) }
    var effectiveStrength: Double { min(1, max(0, strength)) }
    /// Source-pixel rect, top-left origin.
    var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

/// Sidecar edit document persisted next to a recording as `edit.json`.
struct EditDocument: Codable {
    var zoomEnabled: Bool
    var zoomSegments: [ZoomSegment]
    var keptRanges: [KeptRange]?   // optional so older edits still decode
    var musicPath: String?
    var musicVolume: Double?
    var layoutSegments: [LayoutSegment]?   // optional so older edits still decode
    var sceneTransition: Double?
    var textSegments: [TextSegment]?       // optional so older edits still decode
    var blurRegions: [BlurRegion]?         // optional so older edits still decode
    // Webcam backdrop (0.5.0) — optional so older edits still decode.
    var cameraBackdrop: String?
    var cameraScene: String?
    /// The visual "look" (0.5.0) — optional so older edits still decode.
    var style: StyleDocument?
    /// Voiceover takes and muted stretches (0.9.2) — optional so older edits
    /// still decode.
    var voiceovers: [VoiceoverSegment]? = nil
    var avatar: String? = nil
}

/// The project's visual look — background, framing, cursor and camera styling.
/// Persisted in edit.json so a styled project reopens exactly as it looked
/// (before this existed, styling silently reset on relaunch and the previous
/// recording's look bled into the next one opened in the same run). Every
/// field is optional: absent = the app default.
struct StyleDocument: Codable {
    var background: BackgroundChoice?
    var backgroundBlur: Double?
    var paddingFraction: Double?
    var cornerRadius: Double?
    var shadow: Bool?
    var windowFrame: String?      // WindowFrameStyle rawValue
    var aspect: String?           // CanvasAspect rawValue
    var zoomMaxZoom: Double?
    var cursorSize: Double?
    var cursorSmoothing: Double?
    var hideCursor: Bool?
    var clickRipples: Bool?
    var cursorHalo: Bool?
    var clickSound: Bool?
    var cursorSpotlight: Bool?
    var spotlightDim: Double?
    var showKeystrokes: Bool?
    var cameraEnabled: Bool?
    var cameraPosition: String?   // PiPPosition rawValue
    var cameraSize: Double?
    /// Pre-0.9.3 documents only know circle vs rounded rectangle; newer ones
    /// still write it so an older build opens them sensibly.
    var cameraCircle: Bool?
    var cameraShadow: Bool?
    var cameraShape: String?      // CameraShape rawValue (0.9.3)
    var cameraBorder: String?     // CameraBorder rawValue (0.9.3)
    var cameraBorderWidth: Double?
}

/// The interpolated layout at a moment: how much the screen and camera show and
/// how "full" the camera is (0 = PiP corner, 1 = fills the window).
struct LayoutState {
    var screenAlpha: CGFloat
    var cameraAlpha: CGFloat
    var cameraFull: CGFloat
    /// The screen window's scale about its centre. It sinks back a little as
    /// it fades out behind a growing camera and grows back into place as it
    /// returns, so a scene change has depth instead of a flat cross-fade.
    var screenScale: CGFloat { 1 - LayoutTimeline.screenRecede * (1 - screenAlpha) }
}

/// Resolves a set of `LayoutSegment`s (plus the default) into a smooth per-time
/// layout state, cross-fading between modes over a short transition so scenes
/// glide instead of cutting.
final class LayoutTimeline {
    private let intervals: [(start: Double, end: Double, mode: CameraLayout)]
    private let defaultMode: CameraLayout
    private let transition: Double   // seconds, centered on each boundary
    /// How far the screen sinks back while the camera fills the window.
    static let screenRecede: CGFloat = 0.06

    init(segments: [LayoutSegment], duration: Double, hasCamera: Bool, transition: Double = 0.6) {
        self.transition = max(0.05, min(2.0, transition))
        defaultMode = hasCamera ? .both : .screenOnly
        let dur = max(0.1, duration)
        let sorted = segments.filter { $0.end > $0.start + 0.05 }.sorted { $0.start < $1.start }
        var result: [(Double, Double, CameraLayout)] = []
        var cursor = 0.0
        for seg in sorted {
            let s = max(cursor, min(seg.start, dur))
            let e = max(s, min(seg.end, dur))
            if s > cursor + 0.01 { result.append((cursor, s, defaultMode)) }
            if e > s { result.append((s, e, seg.mode)); cursor = e }
        }
        if cursor < dur - 0.01 { result.append((cursor, dur, defaultMode)) }
        if result.isEmpty { result = [(0, dur, defaultMode)] }
        intervals = result
    }

    private static func targets(_ m: CameraLayout) -> (s: CGFloat, c: CGFloat, f: CGFloat) {
        switch m {
        case .both:       return (1, 1, 0)
        case .cameraOnly: return (0, 1, 1)
        case .screenOnly: return (1, 0, 0)
        }
    }

    func state(at t: Double) -> LayoutState {
        guard !intervals.isEmpty else {
            let d = Self.targets(defaultMode); return LayoutState(screenAlpha: d.s, cameraAlpha: d.c, cameraFull: d.f)
        }
        let idx = intervals.firstIndex { t >= $0.start && t < $0.end } ?? (t < intervals[0].start ? 0 : intervals.count - 1)
        let iv = intervals[idx]
        var (s, c, f) = Self.targets(iv.mode)
        let half = transition / 2
        if idx > 0, t < iv.start + half {                       // entering: cross-fade from previous
            let p = Self.targets(intervals[idx - 1].mode)
            let u = Self.smooth((t - (iv.start - half)) / transition)
            s = Self.mix(p.s, s, u); c = Self.mix(p.c, c, u); f = Self.mix(p.f, f, u)
        } else if idx < intervals.count - 1, t > iv.end - half { // leaving: cross-fade to next
            let n = Self.targets(intervals[idx + 1].mode)
            let u = Self.smooth((t - (iv.end - half)) / transition)
            s = Self.mix(s, n.s, u); c = Self.mix(c, n.c, u); f = Self.mix(f, n.f, u)
        }
        return LayoutState(screenAlpha: s, cameraAlpha: c, cameraFull: f)
    }

    /// Smootherstep: a gentler start and a longer, softer landing than
    /// smoothstep — the bubble accelerates out of its corner and glides in.
    private static func smooth(_ x: Double) -> CGFloat {
        let t = max(0, min(1, x))
        return CGFloat(t * t * t * (t * (t * 6 - 15) + 10))
    }
    private static func mix(_ a: CGFloat, _ b: CGFloat, _ u: CGFloat) -> CGFloat { a + (b - a) * u }
}

struct CameraFrame {
    var scale: Double
    var cx: Double   // center, source pixels, top-left origin
    var cy: Double
}

/// How the camera moves. One tuned default, used by preview and export alike;
/// the values were chosen by replaying real takes (zoom-ins used to feel harsh).
struct CameraMotion: Equatable {
    /// Zooms that overlap or sit closer than this (output seconds) are one
    /// continuous zoom: the camera pans between them instead of dipping out.
    var mergeGap = 2.5
    /// Stiffness of the one critically damped spring every channel shares.
    var omega = 8.0
    /// Top zoom speed in ln(scale) per second, for a centred focus.
    var zoomRate = 1.2
    /// Top pan speed in view widths per second.
    var panRate = 0.6
    /// A zoom-in finishes within this share of its zoom's length, however
    /// short the zoom — so a brief manual zoom still reaches its level.
    var minDurationFactor = 0.6
    /// The camera starts zooming in this long before a zoom begins, so it
    /// arrives about when it used to without having to rush.
    var anticipation = 0.25
    /// Half-size of the still zone around a cursor-following focus, as a
    /// share of the zoomed view.
    var deadZone = 0.24

    static let standard = CameraMotion()
}

/// Produces a deterministic "camera" move from a set of zoom segments.
/// Precomputed on a 60 Hz grid so live preview and export evaluate the exact
/// same motion. Segments come either from the user's edits or from
/// `autoSegments(...)` (the click-based suggestion).
///
/// Built to feel calm (a spring released from rest used to lurch into every
/// zoom-in, and nearby zooms dipped out and back in):
/// - zooms closer than `mergeGap` become one continuous zoom; each keeps its
///   own level while it is in progress;
/// - scale moves in log space and the focus as a share of the view's travel,
///   so a zoom aims first, holds its focus still on screen and zooms out in
///   place instead of swinging back to the centre;
/// - every channel chases a speed-limited target through one shared spring,
///   so moves start with no jolt and pan and zoom arrive together;
/// - it runs in *output* time: through a cut the camera does not move, so a
///   zoom that began in removed footage animates in after the cut instead of
///   jumping there in one frame.
final class CameraTimeline {
    private let frames: [CameraFrame]
    private let gridFPS: Double = 60
    private let width: Double
    private let height: Double

    init(events: EventsFile, segments: [ZoomSegment], keptRanges: [KeptRange]? = nil,
         motion: CameraMotion = .standard) {
        let w = Double(events.meta.pixelWidth)
        let h = Double(events.meta.pixelHeight)
        width = w
        height = h
        let duration = max(0.1, events.meta.duration)
        let n = Int(duration * gridFPS) + 2

        // Source → output time; without cuts they are the same clock.
        let mapping = keptRanges.flatMap { ranges in
            ranges.isEmpty ? nil : TimelineMapping(map: ClipMap(ranges: ranges, fullDuration: duration),
                                                   sourceDuration: duration)
        }
        func output(_ t: Double) -> Double { mapping?.output(forSource: t) ?? t }

        // Each zoom as the camera sees it: its span in output time, opened
        // `anticipation` early. A total order, so zooms sharing a start time
        // never depend on the order they were stored in.
        struct Member {
            let index: Int
            let segment: ZoomSegment
            let start: Double
            let end: Double
        }
        func key(_ s: ZoomSegment) -> (Double, Double, Double, String) { (s.start, s.end, s.scale, s.id.uuidString) }

        // Anticipation never reaches back across a cut: a zoom that opens a
        // clip starts with that clip, not on the last frames of the one before
        // it. A split, which removes no footage, is not a cut.
        func earliestStart(_ t: Double) -> Double {
            guard let ranges = mapping?.map.ranges else { return -.infinity }
            var runStart = ranges[0].start
            for (i, r) in ranges.enumerated() {
                if i > 0, r.start > ranges[i - 1].end + 1e-3 { runStart = r.start }
                if t <= r.end { return t >= r.start ? output(runStart) : output(t) }
            }
            return output(t)
        }

        var members: [Member] = []
        for s in segments.filter({ $0.end > $0.start && $0.scale > 1.001 }).sorted(by: { key($0) < key($1) }) {
            let a = output(s.start), b = output(s.end)
            guard b - a >= 1e-3 else { continue }   // cut out entirely: unseen, and never bridges two zooms
            members.append(Member(index: members.count, segment: s,
                                  start: max(a - motion.anticipation, earliestStart(s.start)), end: b))
        }

        guard !members.isEmpty else {
            frames = [CameraFrame(scale: 1, cx: w / 2, cy: h / 2)]
            return
        }

        // Holds: runs of zooms that overlap or sit closer than `mergeGap`.
        var holds: [(start: Double, end: Double, members: [Member])] = []
        for m in members {
            if let last = holds.last, m.start - last.end < motion.mergeGap {
                holds[holds.count - 1].end = max(last.end, m.end)
                holds[holds.count - 1].members.append(m)
            } else {
                holds.append((m.start, m.end, [m]))
            }
        }

        // Cursor lookup with a moving index (grid time is monotonic).
        let samples = events.samples
        var sampleIdx = 0
        func cursorAt(_ t: Double) -> CGPoint {
            guard !samples.isEmpty else { return CGPoint(x: w / 2, y: h / 2) }
            while sampleIdx < samples.count - 1 && samples[sampleIdx + 1].t <= t { sampleIdx += 1 }
            let a = samples[sampleIdx]
            if sampleIdx == samples.count - 1 || a.t >= t { return CGPoint(x: a.x, y: a.y) }
            let b = samples[sampleIdx + 1]
            let f = (t - a.t) / max(1e-6, b.t - a.t)
            return CGPoint(x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f)
        }

        // Focus as a share of the view's travel at zoom z: 0 = flush with the
        // left/top edge, 1 = flush with the right/bottom. The point at that
        // share stays put on screen while the scale changes, and the view can
        // never leave the frame, so nothing needs clamping afterwards.
        func fraction(_ p: Double, _ full: Double, _ z: Double) -> Double {
            let travel = full - full / z
            guard travel > 1e-9 else { return 0.5 }
            return min(1, max(0, (p - full / (2 * z)) / travel))
        }

        let centredExtent = hypot(0.5, 0.5 * h / w)
        var lz = 0.0, lzv = 0.0                         // ln(scale)
        var fx = 0.5, fxv = 0.0, fy = 0.5, fyv = 0.0    // focus shares
        var rl = 0.0, rx = 0.5, ry = 0.5                // the speed-limited targets the spring chases
        var goalL = 0.0, goalX = 0.5, goalY = 0.5
        var anchorX = w / 2, anchorY = h / 2
        var lastMember: Int?
        var hi = 0
        var previousOutput = output(0)

        var result: [CameraFrame] = []
        result.reserveCapacity(n)
        for i in 0..<n {
            let t = Double(i) / gridFPS
            let tOut = output(t)
            let dt = i > 0 ? max(0, tOut - previousOutput) : 0   // 0 inside a cut: the camera holds
            previousOutput = tOut
            while hi < holds.count && tOut > holds[hi].end { hi += 1 }

            var memberSpan: Double?
            // Strictly after the start: a zoom opening a clip must not take its
            // first step on the previous clip's last frame, which maps to the
            // same output time as the cut.
            if hi < holds.count, tOut > holds[hi].start {
                let hold = holds[hi].members
                let active = hold.filter { $0.start < tOut && tOut <= $0.end }
                let member: Member
                let level: Double
                if let newest = active.max(by: {
                    ($0.start, $0.end, $0.segment.scale, $0.segment.id.uuidString)
                        < ($1.start, $1.end, $1.segment.scale, $1.segment.id.uuidString)
                }) {
                    // The newest zoom picks the focus; the deepest one in progress sets the level.
                    member = newest
                    level = active.map(\.segment.scale).max() ?? newest.segment.scale
                } else {
                    // A gap inside the hold: stay with the zoom that ended last.
                    member = hold.filter { $0.end < tOut }.max(by: {
                        ($0.end, $0.start, $0.segment.id.uuidString) < ($1.end, $1.start, $1.segment.id.uuidString)
                    }) ?? hold[0]
                    level = member.segment.scale
                }

                if let tx = member.segment.targetX, let ty = member.segment.targetY {
                    anchorX = tx                           // circle-to-zoom: fixed focus
                    anchorY = ty
                } else {
                    let cur = cursorAt(t)
                    if member.index != lastMember { anchorX = cur.x; anchorY = cur.y }
                    // Dead zone: hold still while the cursor roams the middle.
                    let z = exp(lz)
                    let dzW = w / z * motion.deadZone
                    let dzH = h / z * motion.deadZone
                    let dx = cur.x - anchorX
                    let dy = cur.y - anchorY
                    if abs(dx) > dzW { anchorX = cur.x - (dx > 0 ? dzW : -dzW) }
                    if abs(dy) > dzH { anchorY = cur.y - (dy > 0 ? dzH : -dzH) }
                }
                lastMember = member.index
                goalL = log(level)
                goalX = fraction(anchorX, w, level)
                goalY = fraction(anchorY, h, level)
                if lz <= 0.0005 {
                    // Still unzoomed: aim first, so the zoom-in is a pure zoom toward its focus.
                    fx = goalX; fy = goalY; fxv = 0; fyv = 0; rx = goalX; ry = goalY
                } else if rl <= 0.0005 {
                    // The last zoom-out hasn't quite settled when this zoom opens.
                    // Aim the target anyway: a zoom-in paced by a cross-frame pan
                    // could crawl and never reach its level. The spring carries
                    // the few pixels of focus left over.
                    rx = goalX; ry = goalY
                }
                memberSpan = member.end - member.start
            } else {
                lastMember = nil
                goalL = 0   // zoom out around the last framing
            }

            // Move the target along a straight line in (ln z, focus) space, no
            // faster than the rate limits, so every channel arrives together.
            let zr = max(exp(lz), exp(rl), exp(goalL))
            let dl = goalL - rl, dx = goalX - rx, dy = goalY - ry
            let pan = hypot(dx * (zr - 1), dy * (zr - 1) * h / w)      // view widths
            // `zoomRate` is for a centred focus. Toward an edge the far side of
            // the frame sweeps further per unit of zoom, so ease it back — by
            // the square root, which keeps edge zooms from dragging on.
            let extent = hypot(max(rx, 1 - rx), max(ry, 1 - ry) * h / w)
            var zoomRate = motion.zoomRate * sqrt(centredExtent / max(extent, centredExtent))
            if let memberSpan, dl > 0 {
                zoomRate = max(zoomRate, goalL / (motion.minDurationFactor * max(memberSpan, 1e-3)))
            }
            let need = max(abs(dl) / zoomRate, pan / motion.panRate)   // seconds at the limit
            let k = dt <= 0 ? 0 : (need <= dt ? 1 : dt / need)
            rl += dl * k; rx += dx * k; ry += dy * k
            Self.springStep(&lz, &lzv, target: rl, omega: motion.omega, dt: dt)
            Self.springStep(&fx, &fxv, target: rx, omega: motion.omega, dt: dt)
            Self.springStep(&fy, &fyv, target: ry, omega: motion.omega, dt: dt)
            if lz < 0 { lz = 0; lzv = 0 }

            let z = max(1.0, exp(lz))
            let viewW = w / z, viewH = h / z
            result.append(CameraFrame(scale: z,
                                      cx: min(1, max(0, fx)) * (w - viewW) + viewW / 2,
                                      cy: min(1, max(0, fy)) * (h - viewH) + viewH / 2))
        }
        frames = result
    }

    /// Camera at time t (linear interpolation between grid frames).
    func camera(at t: Double) -> CameraFrame {
        guard frames.count > 1 else { return frames.first ?? CameraFrame(scale: 1, cx: width / 2, cy: height / 2) }
        let pos = max(0, t) * gridFPS
        let i = min(frames.count - 2, Int(pos))
        let f = min(1, pos - Double(i))
        let a = frames[i], b = frames[i + 1]
        return CameraFrame(scale: a.scale + (b.scale - a.scale) * f,
                           cx: a.cx + (b.cx - a.cx) * f,
                           cy: a.cy + (b.cy - a.cy) * f)
    }

    /// The click-based suggestion: clusters clicks into segments at `maxZoom`.
    static func autoSegments(events: EventsFile, settings: ZoomSettings) -> [ZoomSegment] {
        guard settings.enabled, !events.clicks.isEmpty else { return [] }
        let duration = max(0.1, events.meta.duration)
        let clicks = events.clicks.sorted { $0.t < $1.t }

        var segments: [ZoomSegment] = []
        var segStart = clicks[0].t - settings.leadIn
        var segEnd = clicks[0].t + settings.holdAfter
        var lastClickT = clicks[0].t
        for c in clicks.dropFirst() {
            if c.t - lastClickT < settings.clusterGap {
                segEnd = c.t + settings.holdAfter
            } else {
                segments.append(ZoomSegment(start: max(0, segStart),
                                            end: min(duration, segEnd), scale: settings.maxZoom))
                segStart = c.t - settings.leadIn
                segEnd = c.t + settings.holdAfter
            }
            lastClickT = c.t
        }
        segments.append(ZoomSegment(start: max(0, segStart),
                                    end: min(duration, segEnd), scale: settings.maxZoom))
        return segments
    }

    /// Detects circular mouse gestures and turns each into a focused zoom
    /// segment centered on the circle — "draw a circle to zoom there".
    /// Looks for a stretch of motion that sweeps ≥ ~300° around its own centroid
    /// with a roughly constant radius, within a short time window.
    static func detectCircleZooms(events: EventsFile, holdAfter: Double = 1.6, scale: Double = 2.2) -> [ZoomSegment] {
        var samples = events.samples
        guard samples.count > 14 else { return [] }
        // Keep detection fast on very long recordings.
        if samples.count > 3000 {
            let step = samples.count / 3000 + 1
            samples = stride(from: 0, to: samples.count, by: step).map { samples[$0] }
        }
        let w = Double(events.meta.pixelWidth)
        let h = Double(events.meta.pixelHeight)
        let duration = max(0.1, events.meta.duration)
        let maxGesture = 1.8
        let minRadius = min(w, h) * 0.02
        let maxRadius = min(w, h) * 0.28

        // Turning + centroid + closure over samples[a...b].
        func evaluate(_ a: Int, _ b: Int) -> (total: Double, cx: Double, cy: Double, avgR: Double, closure: Double) {
            let n = Double(b - a + 1)
            var sx = 0.0, sy = 0.0
            for k in a...b { sx += samples[k].x; sy += samples[k].y }
            let cx = sx / n, cy = sy / n
            var total = 0.0, rSum = 0.0
            var prev = atan2(samples[a].y - cy, samples[a].x - cx)
            for k in a...b {
                let ang = atan2(samples[k].y - cy, samples[k].x - cx)
                var d = ang - prev
                while d > .pi { d -= 2 * .pi }
                while d < -(.pi) { d += 2 * .pi }
                total += d; prev = ang
                rSum += hypot(samples[k].x - cx, samples[k].y - cy)
            }
            let closure = hypot(samples[b].x - samples[a].x, samples[b].y - samples[a].y)
            return (total, cx, cy, rSum / n, closure)
        }

        var result: [ZoomSegment] = []
        var i = 0
        while i < samples.count - 10 {
            let startT = samples[i].t
            var found: ZoomSegment?
            var k = i + 8
            // Grow the window until a loop closes (stops before trailing idle motion).
            while k < samples.count, samples[k].t - startT <= maxGesture {
                let e = evaluate(i, k)
                if abs(e.total) >= 1.85 * .pi, e.avgR > minRadius, e.avgR < maxRadius,
                   e.closure < e.avgR {
                    let end = min(duration, samples[k].t + holdAfter)
                    found = ZoomSegment(start: max(0, startT), end: end, scale: scale,
                                        targetX: e.cx, targetY: e.cy)
                    break
                }
                k += 4
            }
            if let found {
                result.append(found)
                let skipTo = found.end - holdAfter
                while i < samples.count, samples[i].t < skipTo { i += 1 }
                i += 1
            } else {
                i += 6
            }
        }
        return result
    }

    /// Critically damped spring — eases in and out smoothly, never overshoots.
    private static func springStep(_ x: inout Double, _ v: inout Double, target: Double, omega: Double, dt: Double) {
        let f = x - target
        let temp = (v + omega * f) * dt
        let decay = exp(-omega * dt)
        x = target + (f + temp) * decay
        v = (v - omega * temp) * decay
    }
}
