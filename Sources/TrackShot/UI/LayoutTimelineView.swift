import SwiftUI

/// Scene track: pins the camera/screen layout for a range. Drawn on the ripple
/// (output) timeline so it stays aligned with the clips track after cuts —
/// segment data lives in source time, glued to its content. Tap a scene to
/// select + seek; drag a selected scene's body to move it or its edges to
/// resize; tap empty space to deselect. One track-level gesture decides intent
/// by position, so selection is deterministic (no per-pill hit-test races).
struct LayoutTimelineView: View {
    @Binding var segments: [LayoutSegment]
    @Binding var selectedID: UUID?
    let mapping: TimelineMapping
    let currentTime: Double                     // output seconds
    let onSeek: (Double, Bool) -> Void          // (outputTime, precise)
    let onCommit: () -> Void
    let onBeginEdit: () -> Void
    /// Right-click menu for a segment — the parent supplies model-backed actions.
    var menuFor: (UUID) -> AnyView = { _ in AnyView(EmptyView()) }

    private let trackHeight: CGFloat = 40
    private let minDuration: Double = 0.4       // source seconds
    private let edgeGrab: CGFloat = 15

    private enum Mode: Equatable { case move(UUID), resizeStart(UUID), resizeEnd(UUID), scrub }
    @State private var mode: Mode?
    @State private var snapshot: LayoutSegment?
    @State private var didBegin = false

    static func color(_ m: CameraLayout) -> Color {
        switch m {
        case .both:       return Color(red: 0.18, green: 0.62, blue: 0.58)   // teal
        case .cameraOnly: return Color(red: 0.55, green: 0.36, blue: 0.86)   // violet
        case .screenOnly: return Color(red: 0.28, green: 0.53, blue: 0.90)   // blue
        }
    }

    var body: some View {
        GeometryReader { geo in
            let W = geo.size.width
            let outDur = max(0.1, mapping.outputDuration)
            let x: (Double) -> CGFloat = { CGFloat(mapping.output(forSource: $0) / outDur) * W }
            let px2out: (CGFloat) -> Double = { Double($0 / W) * outDur }
            let srcAt: (CGFloat) -> Double = { mapping.source(forOutput: min(max(0, px2out($0)), outDur)) }

            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06))

                if segments.isEmpty {
                    Text("Default: Camera + Screen — use ＋ Scene to switch to Camera / Screen only")
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                }

                // Scenes whose content was cut out collapse to nothing and hide.
                ForEach(segments) { seg in
                    if x(seg.end) - x(seg.start) >= 2 {
                        pill(seg, x: x)
                    }
                }

                Rectangle()
                    .fill(.white)
                    .frame(width: 2.5, height: trackHeight)
                    .shadow(color: .black.opacity(0.5), radius: 1)
                    .offset(x: CGFloat(min(max(0, currentTime), outDur) / outDur) * W - 1.25)
            }
            .frame(height: trackHeight)
            .contentShape(Rectangle())
            .gesture(trackGesture(x: x, px2out: px2out, srcAt: srcAt))
        }
        .frame(height: trackHeight)
    }

    @ViewBuilder
    private func pill(_ seg: LayoutSegment, x: @escaping (Double) -> CGFloat) -> some View {
        let selected = seg.id == selectedID
        let left = x(seg.start)
        let width = max(10, x(seg.end) - x(seg.start))
        let base = Self.color(seg.mode)

        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(LinearGradient(colors: [base, base.opacity(0.82)], startPoint: .top, endPoint: .bottom))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(selected ? Color.white.opacity(0.9) : Color.white.opacity(0.15),
                            lineWidth: selected ? 1.5 : 1))
                .shadow(color: .black.opacity(selected ? 0.28 : 0.12), radius: selected ? 3 : 1, y: 1)

            HStack(spacing: 4) {
                Image(systemName: seg.mode.icon).font(.system(size: 10))
                if width > 66 { Text(seg.mode.shortLabel).font(.caption2.weight(.semibold)).lineLimit(1) }
            }
            .foregroundStyle(.white)
            .padding(.leading, 8)

            if selected {
                HStack { handle(); Spacer(); handle() }
            }
        }
        .frame(width: width, height: trackHeight - 8)
        .offset(x: left, y: 4)
        // Hit-testable for the right-click menu only; left-click drags still
        // bubble to the track's DragGesture.
        .contextMenu { menuFor(seg.id) }
    }

    private func handle() -> some View {
        RoundedRectangle(cornerRadius: 2).fill(.white)
            .frame(width: 5, height: trackHeight - 18)
            .padding(.horizontal, 3)
    }

    /// The pill whose DRAWN rect (incl. the 10px minimum width) contains `px`.
    /// Hidden pills (< 2px — content cut out) are not hit targets.
    private func hitSegment(atX px: CGFloat, x: (Double) -> CGFloat) -> LayoutSegment? {
        segments.first { seg in
            let l = x(seg.start)
            let raw = x(seg.end) - l
            guard raw >= 2 else { return false }
            return px >= l && px <= l + max(10, raw)
        }
    }

    private func trackGesture(x: @escaping (Double) -> CGFloat,
                              px2out: @escaping (CGFloat) -> Double,
                              srcAt: @escaping (CGFloat) -> Double) -> some Gesture {
        let srcDur = mapping.sourceDuration
        let outDur = mapping.outputDuration
        return DragGesture(minimumDistance: 0)
            .onChanged { value in
                if mode == nil { mode = classify(startX: value.startLocation.x, x: x) }
                guard abs(value.translation.width) > 3, let mode else { return }
                // Gestures run in OUTPUT space (what the user sees), then convert
                // back — the mapping collapses cuts, so working in source space
                // would make pills jump when an edge sits inside a cut.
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
                    if let seg = hitSegment(atX: value.location.x, x: x) {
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

    private func classify(startX: CGFloat, x: (Double) -> CGFloat) -> Mode {
        if let id = selectedID, let seg = segments.first(where: { $0.id == id }),
           x(seg.end) - x(seg.start) >= 2 {
            if abs(startX - x(seg.start)) <= edgeGrab { snapshot = seg; return .resizeStart(id) }
            if abs(startX - x(seg.end)) <= edgeGrab { snapshot = seg; return .resizeEnd(id) }
        }
        if let seg = hitSegment(atX: startX, x: x) {
            snapshot = seg; return .move(seg.id)
        }
        return .scrub
    }

    private func beginIfNeeded(select id: UUID) {
        if selectedID != id { selectedID = id }
        if !didBegin { didBegin = true; onBeginEdit() }
    }

    private func update(_ id: UUID, _ mutate: (inout LayoutSegment) -> Void) {
        guard let i = segments.firstIndex(where: { $0.id == id }) else { return }
        mutate(&segments[i])
    }
}
