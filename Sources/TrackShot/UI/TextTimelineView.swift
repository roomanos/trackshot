import SwiftUI

/// Text track: captions, lower thirds and titles pinned to their content.
/// Drawn on the ripple (output) timeline like every other bar — segment data
/// lives in source time. Tap a pill to select + seek; drag a selected pill's
/// body to move it or its edges to resize; tap empty space to deselect. One
/// track-level gesture decides intent by position.
///
/// Segments that overlap in time are packed into SUB-LANES inside this one
/// track and the row grows downwards to fit them. Stacked in a single lane,
/// only the topmost pill of an overlapping pair is ever reachable — the second
/// segment added over the same moment becomes impossible to select. Lanes are
/// assigned automatically (`TimelineLaneLayout`), so any number of overlapping
/// segments stays editable without the user arranging anything, and a track
/// with no overlap keeps exactly the height it always had.
struct TextTimelineView: View {
    @Binding var segments: [TextSegment]
    @Binding var selectedID: UUID?
    let mapping: TimelineMapping
    let currentTime: Double                     // output seconds
    let onSeek: (Double, Bool) -> Void          // (outputTime, precise)
    let onCommit: () -> Void
    let onBeginEdit: () -> Void
    /// Right-click menu for a segment — the parent supplies model-backed actions.
    var menuFor: (UUID) -> AnyView = { _ in AnyView(EmptyView()) }

    /// Height with no overlap at all — unchanged from before lanes existed.
    private let baseTrackHeight: CGFloat = 40
    private let minDuration: Double = 0.4       // source seconds
    private let edgeGrab: CGFloat = 15

    private enum Mode: Equatable { case move(UUID), resizeStart(UUID), resizeEnd(UUID), scrub }
    @State private var mode: Mode?
    @State private var snapshot: TextSegment?
    @State private var didBegin = false

    static func color(_ s: TextStyle) -> Color {
        switch s {
        case .caption:    return Color(red: 0.45, green: 0.50, blue: 0.58)   // slate
        case .lowerThird: return Color(red: 0.86, green: 0.28, blue: 0.22)   // brand red
        case .title:      return Color(red: 0.42, green: 0.44, blue: 0.83)   // indigo
        }
    }

    // MARK: Lanes

    private func isVisible(_ seg: TextSegment) -> Bool { mapping.isVisible(from: seg.start, to: seg.end) }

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
                    Text("No text yet — use ＋ Text for a caption, lower third or title")
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                }

                // Texts whose content was cut out collapse to nothing and hide.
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
    private func pill(_ seg: TextSegment, x: @escaping (Double) -> CGFloat,
                      y: CGFloat, laneH: CGFloat) -> some View {
        let selected = seg.id == selectedID
        let left = x(seg.start)
        let width = drawnWidth(seg, x: x)
        let base = Self.color(seg.style)

        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(LinearGradient(colors: [base, base.opacity(0.82)], startPoint: .top, endPoint: .bottom))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(selected ? Color.white.opacity(0.9) : Color.white.opacity(0.15),
                            lineWidth: selected ? 1.5 : 1))
                .shadow(color: .black.opacity(selected ? 0.28 : 0.12), radius: selected ? 3 : 1, y: 1)

            HStack(spacing: 4) {
                Image(systemName: seg.style.icon).font(.system(size: 10))
                if width > 58, laneH >= 20 {
                    Text(seg.text).font(.caption2.weight(.semibold)).lineLimit(1)
                }
            }
            .foregroundStyle(.white)
            .padding(.leading, 8)
            .padding(.trailing, 6)

            if selected {
                HStack { handle(laneH: laneH); Spacer(); handle(laneH: laneH) }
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
            .frame(width: 5, height: max(8, laneH - 10))
            .padding(.horizontal, 3)
    }

    /// A pill's drawn width, including the minimum that keeps a very short
    /// segment grabbable.
    private func drawnWidth(_ seg: TextSegment, x: (Double) -> CGFloat) -> CGFloat {
        max(10, x(seg.end) - x(seg.start))
    }

    /// The pill under a point — matched by LANE first, which is the whole point
    /// of the packing: overlapping segments live at different heights, so each
    /// one has somewhere it alone can be clicked.
    private func hitSegment(atX px: CGFloat, y: CGFloat, x: (Double) -> CGFloat,
                            layout L: TimelineLaneLayout) -> TextSegment? {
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
                guard abs(value.translation.width) > 3, let mode else { return }
                let snapTol = px2out(8)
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
                    if let seg = hitSegment(atX: value.location.x, y: value.location.y, x: x, layout: L) {
                        selectedID = seg.id
                        // Land a beat INSIDE the segment — at its exact edges the
                        // fade makes the text invisible, which reads as "broken".
                        let inset = min(0.35, seg.duration / 2)
                        let inside = min(max(seg.start + inset, srcAt(value.location.x)),
                                         max(seg.start + inset, seg.end - inset))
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

    private func classify(startX: CGFloat, startY: CGFloat, x: (Double) -> CGFloat,
                          layout L: TimelineLaneLayout) -> Mode {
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

    private func update(_ id: UUID, _ mutate: (inout TextSegment) -> Void) {
        guard let i = segments.firstIndex(where: { $0.id == id }) else { return }
        mutate(&segments[i])
    }
}
