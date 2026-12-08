import SwiftUI

/// One clip's slot on a ripple (output-time) track.
///
/// `x`/`width` are the clip's LINEAR output-time rect. The visible block is
/// inset by half a seam on the sides that touch a neighbour, so blocks read as
/// separate cards while their positions stay a purely linear function of output
/// time — which is what keeps the clips bar, the waveform bar and the playhead
/// aligned pixel-for-pixel.
struct TimelineBlock: Identifiable {
    let clip: KeptRange
    let x: CGFloat
    let width: CGFloat
    let outputStart: Double
    let isFirst: Bool
    let isLast: Bool

    var id: UUID { clip.id }
    var maxX: CGFloat { x + width }

    var leadInset: CGFloat { isFirst ? 0 : TimelineLayout.seamWidth / 2 }
    var trailInset: CGFloat { isLast ? 0 : TimelineLayout.seamWidth / 2 }
    /// Left edge of the DRAWN block (the slot inset by its seams).
    var visibleX: CGFloat { x + leadInset }
    var visibleWidth: CGFloat { max(1, width - leadInset - trailInset) }
}

/// Shared geometry for every ripple-timeline bar. Kept in one place on purpose:
/// two bars computing "where does this clip sit" independently is exactly how
/// stacked tracks drift apart by a pixel.
enum TimelineLayout {
    /// Visible gap between adjacent clips.
    static let seamWidth: CGFloat = 3

    static func blocks(clips: [KeptRange], outputDuration: Double, width W: CGFloat) -> [TimelineBlock] {
        let ordered = clips.sorted { $0.start < $1.start }
        guard !ordered.isEmpty else { return [] }
        let outDur = max(0.1, outputDuration)
        var result: [TimelineBlock] = []
        var cursor = 0.0
        for (i, r) in ordered.enumerated() {
            result.append(TimelineBlock(clip: r,
                                        x: CGFloat(cursor / outDur) * W,
                                        width: CGFloat(r.outputDuration / outDur) * W,
                                        outputStart: cursor,
                                        isFirst: i == 0,
                                        isLast: i == ordered.count - 1))
            cursor += r.outputDuration
        }
        return result
    }

    /// Linear output-time → pixel, identical on every bar.
    static func xPos(outputT: Double, outputDuration: Double, width W: CGFloat) -> CGFloat {
        let d = max(0.1, outputDuration)
        return CGFloat(min(max(0, outputT), d) / d) * W
    }

    /// Pixel → output time.
    static func outputT(atX px: CGFloat, outputDuration: Double, width W: CGFloat) -> Double {
        let d = max(0.1, outputDuration)
        return min(max(0, Double(px / max(1, W)) * d), d)
    }
}

extension TimelineMapping {
    /// True when a source-time span still occupies a drawable sliver of the
    /// output. A span whose content was cut out collapses to nothing: it must
    /// neither draw nor claim a lane, and it must not be a hit target.
    ///
    /// Measured as a FRACTION of the output rather than in pixels, so a track's
    /// lane count — and therefore its height — doesn't change as the window is
    /// resized.
    func isVisible(from start: Double, to end: Double) -> Bool {
        (output(forSource: end) - output(forSource: start)) / max(0.1, outputDuration) > 0.0015
    }
}

/// Vertical geometry for a track whose items may overlap: which lane each item
/// sits in, how tall a lane is, and how tall that makes the track.
///
/// Every pill track in the editor shares this. Stacked in a single lane, only
/// the topmost pill of an overlapping pair is ever hit-testable — the second
/// item added over the same moment simply cannot be selected. Packing them into
/// lanes and growing the row downwards is what keeps any number of overlapping
/// items editable, without the user arranging anything.
struct TimelineLaneLayout {
    /// Space above the first lane and below the last.
    static let verticalPadding: CGFloat = 4
    static let laneGap: CGFloat = 3
    /// Lane height once a track has more than one lane — pills stay legible,
    /// the row stays affordable.
    static let denseLaneHeight: CGFloat = 26
    static let minLaneHeight: CGFloat = 16
    /// The height a track tries not to exceed; past it, lanes compress instead.
    static let softHeightCap: CGFloat = 132
    /// Minimum separation, as a fraction of the output, before two items may
    /// share a lane. Pills are drawn at a 10 pt minimum width, so a exact
    /// time test would still let two of them touch.
    static let separationFraction: Double = 0.012

    let lanes: [UUID: Int]
    let count: Int
    let laneHeight: CGFloat
    let trackHeight: CGFloat

    /// - singleLaneTrackHeight: the height this track has with no overlap at
    ///   all. One lane reproduces it exactly, so nothing shifts in the common
    ///   case of a track whose items never overlap.
    init(items: [TimelineLanes.Item], outputDuration: Double, singleLaneTrackHeight base: CGFloat) {
        let assigned = TimelineLanes.assign(items, gap: outputDuration * Self.separationFraction)
        lanes = assigned.lanes
        count = assigned.count

        let n = CGFloat(max(1, assigned.count))
        let preferred = assigned.count <= 1 ? base - Self.verticalPadding * 2 : Self.denseLaneHeight
        let available = Self.softHeightCap - Self.verticalPadding * 2 - (n - 1) * Self.laneGap
        laneHeight = max(Self.minLaneHeight, min(preferred, available / n))
        trackHeight = Self.verticalPadding * 2 + n * laneHeight + (n - 1) * Self.laneGap
    }

    func lane(of id: UUID) -> Int? { lanes[id] }

    func y(ofLane lane: Int) -> CGFloat {
        Self.verticalPadding + CGFloat(lane) * (laneHeight + Self.laneGap)
    }

    /// Which lane a pointer at `y` is over, clamped to the track.
    func laneIndex(atY y: CGFloat) -> Int {
        let stride = laneHeight + Self.laneGap
        return max(0, min(count - 1, Int((y - Self.verticalPadding) / max(1, stride))))
    }

    /// Handle height for a pill in this track, given the track's own inset.
    func handleHeight(inset: CGFloat) -> CGFloat { max(8, laneHeight - inset) }
}

/// Greedy lane packing for a track whose items may overlap in time.
///
/// Items are placed left to right, each into the first lane that is already
/// clear at its start; the track then grows downwards by however many lanes
/// that took. This is what makes overlapping items individually selectable —
/// stacked in one lane, only the topmost one is ever reachable — and it scales
/// to any number of items without the user having to arrange anything.
enum TimelineLanes {
    struct Item {
        let id: UUID
        let start: Double   // output seconds
        let end: Double     // output seconds
    }

    /// - gap: minimum output-time separation before two items may share a lane.
    ///   Expressed in time rather than pixels so the lane count — and therefore
    ///   the track's height — doesn't change as the window is resized.
    /// - Returns: lane index per item id, and the number of lanes used.
    static func assign(_ items: [Item], gap: Double) -> (lanes: [UUID: Int], count: Int) {
        let ordered = items.sorted { $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start }
        var laneEnds: [Double] = []
        var lanes: [UUID: Int] = [:]
        for item in ordered {
            if let free = laneEnds.firstIndex(where: { item.start >= $0 + gap }) {
                laneEnds[free] = max(laneEnds[free], item.end)
                lanes[item.id] = free
            } else {
                laneEnds.append(item.end)
                lanes[item.id] = laneEnds.count - 1
            }
        }
        return (lanes, max(1, laneEnds.count))
    }
}
