import SwiftUI

/// Editable zoom track, drawn on the ripple (output) timeline so it always
/// lines up with the clips track after cuts — segment data stays in source
/// time, so zooms remain glued to their content when clips are removed.
/// ONE gesture on the whole track decides intent by the tapped/dragged
/// position: tap a pill to select + seek, tap empty space to deselect, drag a
/// selected pill's body to move it or its edges to resize (with snapping),
/// drag empty space to scrub. Pill brightness encodes the zoom level.
///
/// Segments that overlap in time are packed into SUB-LANES inside this one
/// track and the row grows downwards to fit them. Stacked in a single lane,
/// only the topmost pill of an overlapping pair is ever reachable — the second
/// segment added over the same moment becomes impossible to select. Lanes are
/// assigned automatically (`TimelineLaneLayout`), so any number of overlapping
/// segments stays editable without the user arranging anything, and a track
/// with no overlap keeps exactly the height it always had.
struct ZoomTimelineView: View {
    @Binding var segments: [ZoomSegment]
    @Binding var selectedID: UUID?
    let mapping: TimelineMapping
    let currentTime: Double                     // output seconds
    let onSeek: (Double, Bool) -> Void          // (outputTime, precise)
    let onCommit: () -> Void
    let onBeginEdit: () -> Void
    /// Right-click menu for a segment — the parent supplies model-backed actions.
    var menuFor: (UUID) -> AnyView = { _ in AnyView(EmptyView()) }

    /// Height with no overlap at all — unchanged from before lanes existed.
    private let baseTrackHeight: CGFloat = 46
    private let minDuration: Double = 0.3       // source seconds
    private let edgeGrab: CGFloat = 15          // px near an edge that starts a resize

    private enum Mode: Equatable { case move(UUID), resizeStart(UUID), resizeEnd(UUID), scrub }
    @State private var mode: Mode?
    @State private var snapshot: ZoomSegment?
    @State private var didBegin = false

    // MARK: Lanes

    private func isVisible(_ seg: ZoomSegment) -> Bool { mapping.isVisible(from: seg.start, to: seg.end) }

    /// Lane per segment, lane height and the track's resulting height. Segments
    /// that overlap in time are stacked into their own lanes so each one has
    /// somewhere it alone can be clicked; with no overlap this is a single lane
    /// at exactly the height the track always had.
    private var layout: TimelineLaneLayout {
        TimelineLaneLayout(
            items: segments.filter(isVisible).map {
                TimelineLanes.Item(id: $0.id,
                                   start: mapping.output(forSource: $0.start),
                                   end: mapping.output(forSource: $0.end))
            },
            outputDuration: mapping.outputDuration,
            singleLaneTrackHeight: baseTrackHeight)
    }

    var body: some View {
        let L = layout

        return GeometryReader { geo in
            let W = geo.size.width
            let outDur = max(0.1, mapping.outputDuration)
            let x: (Double) -> CGFloat = { CGFloat(mapping.output(forSource: $0) / outDur) * W }
            let px2out: (CGFloat) -> Double = { Double($0 / W) * outDur }
            let srcAt: (CGFloat) -> Double = { mapping.source(forOutput: min(max(0, px2out($0)), outDur)) }

            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06))

                if segments.isEmpty {
                    Text("No zoom moments — use ＋ Add zoom")
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                }

                // Pills are PURELY VISUAL — all interaction is the track gesture below.
                // Segments whose content was cut out collapse to nothing and hide.
                ForEach(segments) { seg in
                    if isVisible(seg), let lane = L.lane(of: seg.id) {
                        pill(seg, x: x, y: L.y(ofLane: lane), laneH: L.laneHeight)
                    }
                }

                Rectangle()
                    .fill(.white)
                    .frame(width: 2.5, height: L.trackHeight)
                    .shadow(color: .black.opacity(0.5), radius: 1)
                    .offset(x: CGFloat(min(max(0, currentTime), outDur) / outDur) * W - 1.25)
            }
            .frame(width: W, height: L.trackHeight)
            .contentShape(Rectangle())
            .gesture(trackGesture(x: x, px2out: px2out, srcAt: srcAt, layout: L))
        }
        .frame(height: L.trackHeight)
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: L.count)
    }

    @ViewBuilder
    private func pill(_ seg: ZoomSegment, x: @escaping (Double) -> CGFloat,
                      y: CGFloat, laneH: CGFloat) -> some View {
        let selected = seg.id == selectedID
        let left = x(seg.start)
        let width = drawnWidth(seg, x: x)
        let intensity = min(1, max(0, (seg.scale - 1.2) / (3.0 - 1.2)))   // 1.2× dim → 3.0× bright
        let topOpacity = 0.55 + 0.35 * intensity

        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(LinearGradient(
                    colors: selected
                        ? [Color.accentColor, Color.accentColor.opacity(0.82)]
                        : [Color.accentColor.opacity(topOpacity), Color.accentColor.opacity(topOpacity - 0.2)],
                    startPoint: .top, endPoint: .bottom))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(selected ? Color.white.opacity(0.85) : Color.white.opacity(0.15),
                                lineWidth: selected ? 1.5 : 1))
                .shadow(color: .black.opacity(selected ? 0.25 : 0.12), radius: selected ? 3 : 1, y: 1)

            HStack(spacing: 3) {
                Image(systemName: "plus.magnifyingglass").font(.system(size: 9))
                // Same rule as the blur and text tracks: the icon always, the
                // label only when the pill is wide enough for it. Without this
                // a short zoom wraps "2.2×" onto two lines.
                if width > 46, laneH >= 20 {
                    Text(String(format: "%.1f×", seg.scale))
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                }
            }
            .foregroundStyle(.white)
            .padding(.leading, 8)

            if selected {   // edge affordances (visual — resize is driven by the track gesture)
                HStack {
                    handle(laneH: laneH); Spacer(); handle(laneH: laneH)
                }
            }
        }
        .frame(width: width, height: laneH)
        .offset(x: left, y: y)
        // Hit-testable for the right-click menu only; left-click drags still
        // bubble to the track's DragGesture.
        .contextMenu { menuFor(seg.id) }
    }

    private func handle(laneH: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 2).fill(.white)
            .frame(width: 5, height: max(8, laneH - 12))
            .padding(.horizontal, 3)
    }

    /// A pill's drawn width, including the minimum that keeps a very short
    /// segment grabbable.
    private func drawnWidth(_ seg: ZoomSegment, x: (Double) -> CGFloat) -> CGFloat {
        max(10, x(seg.end) - x(seg.start))
    }

    /// The pill under a point — matched by LANE first, which is the whole point
    /// of the packing: overlapping segments live at different heights, so each
    /// one has somewhere it alone can be clicked.
    private func hitSegment(atX px: CGFloat, y: CGFloat, x: (Double) -> CGFloat,
                            layout L: TimelineLaneLayout) -> ZoomSegment? {
        let lane = L.laneIndex(atY: y)
        return segments.first { seg in
            guard L.lane(of: seg.id) == lane, isVisible(seg) else { return false }
            let left = x(seg.start)
            return px >= left && px <= left + drawnWidth(seg, x: x)
        }
    }

    private func trackGesture(x: @escaping (Double) -> CGFloat,
                              px2out: @escaping (CGFloat) -> Double,
                              srcAt: @escaping (CGFloat) -> Double,
                              layout L: TimelineLaneLayout) -> some Gesture {
        let srcDur = mapping.sourceDuration
        let outDur = mapping.outputDuration
        return DragGesture(minimumDistance: 0)
            .onChanged { value in
                if mode == nil {
                    mode = classify(startX: value.startLocation.x, startY: value.startLocation.y,
                                    x: x, layout: L)
                }
                guard abs(value.translation.width) > 3, let mode else { return }   // keep a click a click
                // Gestures run in OUTPUT space (what the user sees), then convert
                // back — the mapping collapses cuts, so working in source space
                // would make pills jump when an edge sits inside a cut.
                let snapTol = px2out(8)   // output seconds ≙ 8px, speed-independent
                switch mode {
                case .scrub:
                    if selectedID != nil { selectedID = nil }
                    onSeek(min(max(0, px2out(value.location.x)), outDur), false)
                case .move(let id):
                    guard let base = snapshot else { break }
                    beginIfNeeded(select: id)
                    let outStart0 = mapping.output(forSource: base.start)
                    let outLen = max(0.05, mapping.output(forSource: base.end) - outStart0)
                    var outStart = outStart0 + px2out(value.translation.width)
                    for s in [currentTime, 0, outDur - outLen] where abs(outStart - s) < snapTol { outStart = s }
                    outStart = min(max(0, outStart), max(0, outDur - outLen))
                    let ns = mapping.source(forOutput: outStart)
                    let ne = mapping.source(forOutput: outStart + outLen)
                    update(id) { $0.start = ns; $0.end = max(ne, ns + minDuration) }
                case .resizeStart(let id):
                    guard let base = snapshot else { break }
                    beginIfNeeded(select: id)
                    var vOut = mapping.output(forSource: base.start) + px2out(value.translation.width)
                    for s in [currentTime, 0] where abs(vOut - s) < snapTol { vOut = s }
                    let v = mapping.source(forOutput: min(max(0, vOut), outDur))
                    update(id) { $0.start = min(max(0, v), base.end - minDuration) }
                case .resizeEnd(let id):
                    guard let base = snapshot else { break }
                    beginIfNeeded(select: id)
                    var vOut = mapping.output(forSource: base.end) + px2out(value.translation.width)
                    for s in [currentTime, outDur] where abs(vOut - s) < snapTol { vOut = s }
                    let v = mapping.source(forOutput: min(max(0, vOut), outDur))
                    update(id) { $0.end = max(min(srcDur, v), base.start + minDuration) }
                }
            }
            .onEnded { value in
                let moved = abs(value.translation.width) > 3
                if !moved {
                    // A click: select the pill actually drawn under the point.
                    if let seg = hitSegment(atX: value.location.x, y: value.location.y, x: x, layout: L) {
                        selectedID = seg.id
                        let inside = min(max(seg.start, srcAt(value.location.x)), seg.end)
                        onSeek(mapping.output(forSource: inside), true)
                    } else {
                        selectedID = nil
                        onSeek(min(max(0, px2out(value.location.x)), mapping.outputDuration), true)
                    }
                } else if case .scrub = (mode ?? .scrub) {
                    onSeek(min(max(0, px2out(value.location.x)), mapping.outputDuration), true)
                } else {
                    onCommit()
                }
                mode = nil; snapshot = nil; didBegin = false
            }
    }

    /// Decide what a drag/tap starting at `startX` acts on.
    private func classify(startX: CGFloat, startY: CGFloat, x: (Double) -> CGFloat,
                          layout L: TimelineLaneLayout) -> Mode {
        // Resizing takes priority, but only on the already-selected, still
        // visible segment's edges.
        // Edge grabs only count in the selected segment's own lane, so a pill
        // sitting above or below can't steal the drag.
        if let id = selectedID, let seg = segments.first(where: { $0.id == id }), isVisible(seg),
           L.lane(of: id) == L.laneIndex(atY: startY) {
            if abs(startX - x(seg.start)) <= edgeGrab { snapshot = seg; return .resizeStart(id) }
            if abs(startX - x(seg.end)) <= edgeGrab { snapshot = seg; return .resizeEnd(id) }
        }
        if let seg = hitSegment(atX: startX, y: startY, x: x, layout: L) {
            snapshot = seg; return .move(seg.id)
        }
        return .scrub
    }

    private func beginIfNeeded(select id: UUID) {
        if selectedID != id { selectedID = id }
        if !didBegin { didBegin = true; onBeginEdit() }
    }

    private func update(_ id: UUID, _ mutate: (inout ZoomSegment) -> Void) {
        guard let i = segments.firstIndex(where: { $0.id == id }) else { return }
        mutate(&segments[i])
    }
}
