import SwiftUI

/// Blur track: the stretches where part of the screen is hidden. Drawn on the
/// ripple (output) timeline like every other bar — region data lives in source
/// time. Tap a pill to select + seek; drag a selected pill's body to move it or
/// its edges to resize; tap empty space to deselect. One track-level gesture
/// decides intent by position, exactly like the text track.
///
/// Regions that overlap in time are packed into SUB-LANES inside this one track
/// and the row grows downwards to fit them. Stacked in a single lane, only the
/// topmost pill of an overlapping pair is ever reachable — the second blur you
/// add over the same moment becomes impossible to select. Lanes are assigned
/// automatically (`TimelineLaneLayout`), so any number of overlapping regions stays
/// editable without the user arranging anything, and a track with no overlap
/// keeps exactly the height it always had.
struct BlurTimelineView: View {
    @Binding var regions: [BlurRegion]
    @Binding var selectedID: UUID?
    let mapping: TimelineMapping
    let currentTime: Double                     // output seconds
    let onSeek: (Double, Bool) -> Void          // (outputTime, precise)
    let onCommit: () -> Void
    let onBeginEdit: () -> Void
    /// Right-click menu for a region — the parent supplies model-backed actions.
    var menuFor: (UUID) -> AnyView = { _ in AnyView(EmptyView()) }

    private let minDuration: Double = 0.4       // source seconds
    private let edgeGrab: CGFloat = 15
    /// Height with no overlap at all — unchanged from before lanes existed.
    private let baseTrackHeight: CGFloat = 40

    private enum Mode: Equatable { case move(UUID), resizeStart(UUID), resizeEnd(UUID), scrub }
    @State private var mode: Mode?
    @State private var snapshot: BlurRegion?
    @State private var didBegin = false

    static func color(_ s: RedactStyle) -> Color {
        switch s {
        case .blur:     return Color(red: 0.36, green: 0.56, blue: 0.78)   // frosted blue
        case .pixelate: return Color(red: 0.52, green: 0.44, blue: 0.76)   // violet
        case .block:    return Color(red: 0.36, green: 0.38, blue: 0.44)   // graphite
        }
    }

    // MARK: Lanes

    private func isVisible(_ r: BlurRegion) -> Bool { mapping.isVisible(from: r.start, to: r.end) }

    /// Lane per region, lane height and the track's resulting height.
    private var layout: TimelineLaneLayout {
        TimelineLaneLayout(
            items: regions.filter(isVisible).map {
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

                if regions.isEmpty {
                    Text("Nothing hidden — use ＋ Blur to cover a password, an email or a name")
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                }

                ForEach(regions) { r in
                    if isVisible(r), let lane = L.lane(of: r.id) {
                        pill(r, x: x, y: L.y(ofLane: lane), laneH: L.laneHeight)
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
    private func pill(_ r: BlurRegion, x: @escaping (Double) -> CGFloat,
                      y: CGFloat, laneH: CGFloat) -> some View {
        let selected = r.id == selectedID
        let left = x(r.start)
        let width = drawnWidth(r, x: x)
        let base = Self.color(r.style)

        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(LinearGradient(colors: [base, base.opacity(0.82)], startPoint: .top, endPoint: .bottom))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(selected ? Color.white.opacity(0.9) : Color.white.opacity(0.15),
                            lineWidth: selected ? 1.5 : 1))
                .shadow(color: .black.opacity(selected ? 0.28 : 0.12), radius: selected ? 3 : 1, y: 1)

            HStack(spacing: 4) {
                Image(systemName: r.style.icon).font(.system(size: 10))
                if width > 58, laneH >= 20 {
                    Text(r.style.label).font(.caption2.weight(.semibold)).lineLimit(1)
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
        .contextMenu { menuFor(r.id) }
    }

    private func handle(laneH: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 2).fill(.white)
            .frame(width: 5, height: max(8, laneH - 10))
            .padding(.horizontal, 3)
    }

    /// A pill's drawn width, including the minimum that keeps a very short
    /// region grabbable.
    private func drawnWidth(_ r: BlurRegion, x: (Double) -> CGFloat) -> CGFloat {
        max(10, x(r.end) - x(r.start))
    }

    /// The pill under a point — matched by LANE first, which is the whole point
    /// of the packing: overlapping regions live at different heights, so each
    /// one has somewhere it alone can be clicked.
    private func hitRegion(atX px: CGFloat, y: CGFloat, x: (Double) -> CGFloat,
                           layout L: TimelineLaneLayout) -> BlurRegion? {
        let lane = L.laneIndex(atY: y)
        return regions.first { r in
            guard L.lane(of: r.id) == lane, isVisible(r) else { return false }
            let left = x(r.start)
            return px >= left && px <= left + drawnWidth(r, x: x)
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
                    if let r = hitRegion(atX: value.location.x, y: value.location.y, x: x, layout: L) {
                        selectedID = r.id
                        // Land inside the region so the preview actually shows
                        // it hiding something.
                        let inset = min(0.35, r.duration / 2)
                        let inside = min(max(r.start + inset, srcAt(value.location.x)),
                                         max(r.start + inset, r.end - inset))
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
        // Edge grabs only count in the selected region's own lane, so a pill
        // sitting above or below can't steal the drag.
        if let id = selectedID, let r = regions.first(where: { $0.id == id }), isVisible(r),
           L.lane(of: id) == L.laneIndex(atY: startY) {
            if abs(startX - x(r.start)) <= edgeGrab { snapshot = r; return .resizeStart(id) }
            if abs(startX - x(r.end)) <= edgeGrab { snapshot = r; return .resizeEnd(id) }
        }
        if let r = hitRegion(atX: startX, y: startY, x: x, layout: L) {
            snapshot = r; return .move(r.id)
        }
        return .scrub
    }

    private func beginIfNeeded(select id: UUID) {
        if selectedID != id { selectedID = id }
        if !didBegin { didBegin = true; onBeginEdit() }
    }

    private func update(_ id: UUID, _ mutate: (inout BlurRegion) -> Void) {
        guard let i = regions.firstIndex(where: { $0.id == id }) else { return }
        mutate(&regions[i])
    }
}
