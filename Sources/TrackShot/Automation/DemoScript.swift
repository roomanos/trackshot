import Foundation
import CoreGraphics

/// One entry of a shot list: something the virtual presenter does on a web page.
/// Decoded straight from the JSON an AI assistant sends over MCP.
struct DemoStep: Codable, Equatable {
    enum Action: String, Codable, CaseIterable {
        case goto, click, hover, move, type, press, select, scroll, wait
    }

    var action: Action
    /// `goto`: the page to open.
    var url: String?
    // Where to act: a CSS selector, the element's visible text, or a point in
    // page points measured from the top-left of the viewport.
    var selector: String?
    var text: String?
    var x: Double?
    var y: Double?
    /// `type`: what to write. `select`: the option's label or value.
    var value: String?
    /// `press`: enter, tab, escape, space, up, down, left, right.
    var key: String?
    /// `scroll`: "top" or "bottom" — or use `by`, or a target element.
    var to: String?
    var by: Double?
    /// Seconds to stay still afterwards, so the viewer can take it in.
    var hold: Double?
    /// Zoom factor for this step (e.g. 1.8); absent = no zoom of its own.
    var zoom: Double?
    /// Caption shown while the step runs.
    var caption: String?

    var hasElement: Bool { !(selector ?? "").isEmpty || !(text ?? "").isEmpty }
    var hasPoint: Bool { x != nil && y != nil }

    /// Catches a malformed step before anything is recorded.
    func problem() -> String? {
        switch action {
        case .goto:
            if WebAddress.parse(url) == nil { return "“goto” needs an http(s) url" }
        case .click, .hover, .move:
            if !hasElement && !hasPoint { return "“\(action.rawValue)” needs a selector, text, or x and y" }
        case .type:
            if (value ?? "").isEmpty { return "“type” needs a value" }
        case .select:
            if !hasElement { return "“select” needs a selector or text" }
            if (value ?? "").isEmpty { return "“select” needs a value" }
        case .press:
            if PageKey(rawValue: (key ?? "").lowercased()) == nil {
                return "“press” needs a key: " + PageKey.allCases.map(\.rawValue).joined(separator: ", ")
            }
        case .scroll:
            if !hasElement && by == nil && to != "top" && to != "bottom" {
                return "“scroll” needs a target, “by”, or “to”: top or bottom"
            }
        case .wait:
            break
        }
        for number in [x, y, by, hold, zoom].compactMap({ $0 }) where !number.isFinite {
            return "numbers must be finite"
        }
        return nil
    }

    /// Bounded, so one wrong number cannot leave a take running for an hour.
    var holdSeconds: Double { min(20, max(0, hold ?? (action == .wait ? 1 : 0.7))) }
}

enum PageKey: String, CaseIterable {
    case enter, tab, escape, space, up, down, left, right

    var keyCode: UInt16 {
        switch self {
        case .enter: return 36
        case .tab: return 48
        case .escape: return 53
        case .space: return 49
        case .up: return 126
        case .down: return 125
        case .left: return 123
        case .right: return 124
        }
    }
    var characters: String {
        switch self {
        case .enter: return "\r"
        case .tab: return "\t"
        case .escape: return "\u{1B}"
        case .space: return " "
        case .up: return "\u{F700}"
        case .down: return "\u{F701}"
        case .left: return "\u{F702}"
        case .right: return "\u{F703}"
        }
    }
}

/// Web pages only: an assistant must not be able to point the browser at local files.
enum WebAddress {
    static func parse(_ raw: String?) -> URL? {
        guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        if !s.contains("://") {
            let local = s.hasPrefix("localhost") || s.hasPrefix("127.0.0.1")
            s = (local ? "http://" : "https://") + s
        }
        guard let url = URL(string: s), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", !(url.host ?? "").isEmpty else { return nil }
        return url
    }
}

/// The path a hand would take: eased at both ends and very slightly bowed.
struct CursorPath {
    let from: CGPoint
    let to: CGPoint

    var distance: Double { hypot(to.x - from.x, to.y - from.y) }
    /// Far targets take longer, but not proportionally (Fitts's law, roughly).
    var duration: Double { distance < 1 ? 0 : min(1.15, 0.32 + 0.022 * distance.squareRoot()) }

    /// `u` runs 0…1 in time.
    func point(at u: Double) -> CGPoint {
        let t = min(1, max(0, u))
        let e = t * t * t * (t * (t * 6 - 15) + 10)
        let bow = sin(.pi * e) * min(26, distance * 0.05)
        let length = max(1, distance)
        let nx = -(to.y - from.y) / length, ny = (to.x - from.x) / length
        return CGPoint(x: from.x + (to.x - from.x) * e + nx * bow,
                       y: from.y + (to.y - from.y) * e + ny * bow)
    }
}

/// When a step ran, in seconds, and what it was looking at (0…1 of the frame).
struct StepTiming {
    var start: Double
    var end: Double
    var focus: CGPoint?
    /// Page-load waits inside the step, cut from the finished video.
    var loading: [ClosedRange<Double>] = []
}

/// Turns a performed shot list into the editor's own timeline items.
enum DemoEdit {
    static func zooms(steps: [DemoStep], timings: [StepTiming], width: Double, height: Double,
                      duration: Double) -> [ZoomSegment] {
        zip(steps, timings).compactMap { step, time in
            guard let zoom = step.zoom, zoom > 1.01 else { return nil }
            let start = max(0, time.start)
            let end = min(duration, max(time.end, start + 1.2))
            guard end > start + 0.2 else { return nil }
            return ZoomSegment(start: start, end: end, scale: min(4, zoom),
                               targetX: time.focus.map { $0.x * width },
                               targetY: time.focus.map { $0.y * height })
        }
    }

    static func captions(steps: [DemoStep], timings: [StepTiming], duration: Double) -> [TextSegment] {
        var out: [TextSegment] = []
        for (step, time) in zip(steps, timings) {
            guard let text = step.caption?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { continue }
            // Long enough to read, but never on top of the caption after it.
            if let last = out.indices.last { out[last].end = min(out[last].end, time.start) }
            let end = min(duration, max(time.end, time.start + 1.8))
            guard end > time.start + 0.1 else { continue }
            out.append(TextSegment(start: max(0, time.start), end: end, text: text, style: .caption))
        }
        return out.filter { $0.end > $0.start + 0.1 }
    }

    /// What is left of the recording after `cuts`, with `speeds` applied.
    static func keptRanges(duration: Double, cuts: [ClosedRange<Double>],
                           speeds: [(range: ClosedRange<Double>, speed: Double)] = []) -> [KeptRange] {
        var edges: Set<Double> = [0, duration]
        for r in cuts + speeds.map(\.range) {
            edges.insert(min(duration, max(0, r.lowerBound)))
            edges.insert(min(duration, max(0, r.upperBound)))
        }
        let sorted = edges.sorted()
        var out: [KeptRange] = []
        for (a, b) in zip(sorted, sorted.dropFirst()) where b - a > 0.02 {
            let mid = (a + b) / 2
            if cuts.contains(where: { $0.contains(mid) }) { continue }
            let speed = speeds.last(where: { $0.range.contains(mid) })?.speed
            if let last = out.last, abs(last.end - a) < 0.021, last.speed == speed {
                out[out.count - 1].end = b
            } else {
                out.append(KeptRange(start: a, end: b, speed: speed))
            }
        }
        return out
    }
}
