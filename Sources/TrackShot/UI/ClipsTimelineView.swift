import SwiftUI

/// Ripple (output-time) clip track — the premium "magnetic timeline" look:
/// clips are adjacent blocks separated by visible seams, each showing its own
/// filmstrip slice; deleting a clip closes the gap instead of leaving a dimmed
/// hole. Block positions are a PURELY LINEAR function of output time (seams are
/// drawn *inside* the blocks), so the playhead and every pill on the zoom and
/// scene tracks line up with this bar pixel-for-pixel. ONE gesture on the whole
/// track decides intent by position: tap a clip to select + seek, drag a
/// selected clip's edge to trim, drag elsewhere to scrub.
struct ClipsTimelineView: View {
    @Binding var clips: [KeptRange]
    @Binding var selectedID: UUID?
    let mapping: TimelineMapping
    let currentTime: Double                     // output seconds
    let filmstrip: [NSImage]
    let onSeek: (Double, Bool) -> Void          // (outputTime, precise)
    let onCommit: () -> Void
    let onBeginEdit: () -> Void                 // snapshot for undo, once per drag
    /// Right-click menu for a clip — the parent supplies model-backed actions.
    var menuFor: (UUID) -> AnyView = { _ in AnyView(EmptyView()) }

    private let trackHeight: CGFloat = 46
    private let minDuration: Double = 0.3       // source seconds
    private let edgeGrab: CGFloat = 15

    private enum Mode: Equatable { case resizeStart(UUID), resizeEnd(UUID), scrub }
    @State private var mode: Mode?
    @State private var snapshot: KeptRange?
    /// Source seconds per pixel of the dragged clip, captured at drag start so
    /// trim math stays stable while the layout reflows underneath.
    @State private var srcPerPx: Double = 0
    /// The playhead's source time frozen at drag start — trimming mutates the
    /// mapping, so a live-computed snap target would drift mid-drag.
    @State private var playheadSrc: Double = 0
    @State private var didBegin = false

    private var sorted: [KeptRange] { clips.sorted { $0.start < $1.start } }

    /// Block geometry comes from `TimelineLayout` — the same helper the
    /// waveform bar draws through, so the two tracks can never drift apart.
    private func blocks(W: CGFloat) -> [TimelineBlock] {
        TimelineLayout.blocks(clips: clips, outputDuration: mapping.outputDuration, width: W)
    }

    /// Linear output-time ↔ pixel conversion — identical to the zoom and scene
    /// tracks, so all stacked bars agree on where a moment is.
    private func xPos(outputT: Double, W: CGFloat) -> CGFloat {
        TimelineLayout.xPos(outputT: outputT, outputDuration: mapping.outputDuration, width: W)
    }

    private func outputT(atX px: CGFloat, W: CGFloat) -> Double {
        TimelineLayout.outputT(atX: px, outputDuration: mapping.outputDuration, width: W)
    }

    var body: some View {
        GeometryReader { geo in
            let W = geo.size.width
            let blks = blocks(W: W)

            ZStack(alignment: .leading) {
                // Full-width base layer. Also load-bearing: the blocks are
                // positioned with .offset, which does NOT grow the ZStack's
                // layout bounds — without this the hit-test area would shrink
                // to the widest block and clicks past it would go dead.
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.primary.opacity(0.06))
                    .frame(width: W, height: trackHeight)

                ForEach(blks) { blk in clipBlock(blk) }

                // Playhead.
                Rectangle()
                    .fill(.white)
                    .frame(width: 2.5, height: trackHeight)
                    .shadow(color: .black.opacity(0.5), radius: 1)
                    .offset(x: xPos(outputT: currentTime, W: W) - 1.25)
                    .allowsHitTesting(false)
            }
            .frame(height: trackHeight)
            .contentShape(Rectangle())
            .gesture(trackGesture(W: W))
        }
        .frame(height: trackHeight)
    }

    // MARK: Blocks

    @ViewBuilder
    private func clipBlock(_ blk: TimelineBlock) -> some View {
        let selected = blk.clip.id == selectedID
        let visualW = blk.visibleWidth

        ZStack {
            filmstripSlice(for: blk.clip, width: visualW)
            if selected {
                Rectangle().fill(Color.accentColor.opacity(0.16))
            }
            if let sp = blk.clip.speed, sp != 1.0, visualW > 34 {
                Text(sp.truncatingRemainder(dividingBy: 1) == 0 ? "\(Int(sp))×" : String(format: "%.1f×", sp))
                    .font(.caption2.weight(.bold))
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(.black.opacity(0.65), in: Capsule())
                    .foregroundStyle(.white)
            }
            if selected, visualW > 30 {
                HStack { handle(); Spacer(); handle() }
            }
        }
        .frame(width: visualW, height: trackHeight)
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(selected ? Color.accentColor : Color.white.opacity(0.25),
                        lineWidth: selected ? 2.5 : 1))
        .offset(x: blk.visibleX)
        // Hit-testable for the right-click menu only; left-click drags still
        // bubble to the track's DragGesture (ancestor gestures fire for
        // events on descendants).
        .contextMenu { menuFor(blk.id) }
    }

    /// The slice of the full-source filmstrip covering this clip's range, so
    /// each block previews exactly the content it keeps.
    @ViewBuilder
    private func filmstripSlice(for clip: KeptRange, width: CGFloat) -> some View {
        if filmstrip.isEmpty {
            Color.primary.opacity(0.08)
        } else {
            let dur = max(0.1, mapping.sourceDuration)
            let span = max(0.05, clip.end - clip.start)
            let fullW = width * CGFloat(dur / span)
            let offsetX = -fullW * CGFloat(clip.start / dur)
            HStack(spacing: 0) {
                ForEach(Array(filmstrip.enumerated()), id: \.offset) { _, img in
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: fullW / CGFloat(filmstrip.count), height: trackHeight)
                        .clipped()
                }
            }
            .frame(width: fullW, height: trackHeight, alignment: .leading)
            .offset(x: offsetX)
            .frame(width: width, height: trackHeight, alignment: .leading)
            .clipped()
        }
    }

    private func handle() -> some View {
        Capsule().fill(.white)
            .frame(width: 5, height: trackHeight - 16)
            .shadow(color: .black.opacity(0.4), radius: 1)
            .padding(.horizontal, 2)
    }

    // MARK: Gesture

    private func trackGesture(W: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if mode == nil { mode = classify(startX: value.startLocation.x, W: W) }
                guard abs(value.translation.width) > 3, let mode else { return }
                switch mode {
                case .scrub:
                    if selectedID != nil { selectedID = nil }
                    onSeek(outputT(atX: value.location.x, W: W), false)
                case .resizeStart(let id):
                    guard let base = snapshot else { break }
                    beginIfNeeded(select: id)
                    let ordered = sorted
                    guard let idx = ordered.firstIndex(where: { $0.id == id }) else { break }
                    let prevEnd = idx > 0 ? ordered[idx - 1].end : 0
                    var v = base.start + Double(value.translation.width) * srcPerPx
                    let tol = 8 * srcPerPx
                    for s in [prevEnd, playheadSrc] where abs(v - s) < tol { v = s }
                    // The neighbour bound must dominate the min-duration bound;
                    // otherwise a clip already shorter than minDuration inverts
                    // the clamp and overlaps its neighbour.
                    v = min(max(prevEnd, v), max(prevEnd, base.end - minDuration))
                    update(id) { $0.start = v }
                case .resizeEnd(let id):
                    guard let base = snapshot else { break }
                    beginIfNeeded(select: id)
                    let ordered = sorted
                    guard let idx = ordered.firstIndex(where: { $0.id == id }) else { break }
                    let nextStart = idx < ordered.count - 1 ? ordered[idx + 1].start : mapping.sourceDuration
                    var v = base.end + Double(value.translation.width) * srcPerPx
                    let tol = 8 * srcPerPx
                    for s in [nextStart, playheadSrc] where abs(v - s) < tol { v = s }
                    v = max(min(nextStart, v), min(nextStart, base.start + minDuration))
                    update(id) { $0.end = v }
                }
            }
            .onEnded { value in
                let moved = abs(value.translation.width) > 3
                if !moved {
                    let t = outputT(atX: value.location.x, W: W)
                    let src = mapping.source(forOutput: t)
                    if let clip = sorted.first(where: { src >= $0.start - 0.001 && src <= $0.end + 0.001 }) {
                        selectedID = clip.id
                    } else {
                        selectedID = nil
                    }
                    onSeek(t, true)
                } else if mode == .scrub {
                    onSeek(outputT(atX: value.location.x, W: W), true)
                } else if mode != nil {
                    onCommit()
                }
                mode = nil; snapshot = nil; didBegin = false
            }
    }

    /// Trimming only on the selected clip's edges; otherwise a drag scrubs.
    private func classify(startX: CGFloat, W: CGFloat) -> Mode {
        if let id = selectedID, let blk = blocks(W: W).first(where: { $0.clip.id == id }) {
            let perPx = (blk.clip.end - blk.clip.start) / Double(max(1, blk.width))
            if abs(startX - blk.x) <= edgeGrab {
                snapshot = blk.clip; srcPerPx = perPx
                playheadSrc = mapping.source(forOutput: currentTime)
                return .resizeStart(id)
            }
            if abs(startX - blk.maxX) <= edgeGrab {
                snapshot = blk.clip; srcPerPx = perPx
                playheadSrc = mapping.source(forOutput: currentTime)
                return .resizeEnd(id)
            }
        }
        return .scrub
    }

    private func beginIfNeeded(select id: UUID) {
        if selectedID != id { selectedID = id }
        if !didBegin { didBegin = true; onBeginEdit() }
    }

    private func update(_ id: UUID, _ mutate: (inout KeptRange) -> Void) {
        guard let i = clips.firstIndex(where: { $0.id == id }) else { return }
        mutate(&clips[i])
    }
}
