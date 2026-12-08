import SwiftUI
import AppKit

/// How the editor's left column shares its height between the player stage and
/// the timeline tracks: "auto-fit with a floor".
///
/// In 0.9.1 the player simply took whatever the tracks left over, so every
/// extra lane — a second zoom over the same moment, a stack of captions, a few
/// overlapping blurs — shaved height off the video, and on a busy timeline the
/// preview shrank to a thumbnail with no way to get it back. Now the player
/// takes the height the tracks don't need, but never less than a FLOOR (a
/// fraction of the column, set with the splitter and remembered).
///
/// And it fits around the tracks as they were — `fitTracksHeight`, the lowest
/// they measured since the project opened or the splitter was last used — not
/// as they are now: lanes added while editing scroll instead of shrinking the
/// video at all, while lanes removed hand their room back to it. The video's
/// size changes only when the user asks: the splitter, or the window itself.
///
/// Kept pure — no views, no defaults access — so the rule is unit-testable and
/// the view only measures and draws. The view lays the fixed chrome out at
/// exactly the heights given here, which is what lets this arithmetic match
/// the pixels.
struct EditorStageLayout: Equatable {

    // MARK: Tunables

    /// The player's share of the column it keeps however full the tracks get.
    /// A little over half, deliberately favouring the video: on the default
    /// 1200×760 editor window (a 659-pt column) the player gets 343 pt, where
    /// 0.9.1 gave it about 215 pt even with an empty timeline. The price is
    /// that the five standard bars (~390 pt) no longer all fit there — about
    /// 128 pt of them start below the fold, which the scroller's "More tracks"
    /// cue points out. Anyone who'd rather see the whole timeline drags the
    /// splitter up once; the choice is remembered.
    static let defaultFloorFraction: Double = 0.52
    /// How far the splitter may move the floor. Below 0.2 the "never squeezed"
    /// promise means nothing; above 0.85 the tracks are reduced to a peephole
    /// (and `minTracksViewport` would take over anyway).
    static let floorFractionRange: ClosedRange<Double> = 0.2...0.85
    /// UserDefaults key the floor persists under — the user's taste, not the
    /// recording's, so it carries over between projects.
    static let floorFractionKey = "editorPlayerFloorFraction"
    /// A player shorter than this is a postage stamp; in a window too small to
    /// honour it the player wins and the tracks get what's left (possibly none).
    static let minPlayerHeight: CGFloat = 160
    /// However high the floor, the tracks keep this much of a window to scroll
    /// through — about two bars, enough to see that there IS a timeline.
    static let minTracksViewportHeight: CGFloat = 120

    /// Fixed chrome the view lays out between the stage and the tracks.
    static let stageGap: CGFloat = 10          // player → transport row
    static let transportRowHeight: CGFloat = 28
    static let splitterRowHeight: CGFloat = 16

    /// What the tracks measure on a typical recording (five bars, one lane
    /// each). Only used as the starting guess before the first measurement
    /// lands, so opening the editor doesn't flash a full-height player that
    /// then snaps down to make room for the timeline.
    static let estimatedTracksHeight: CGFloat = 390

    // MARK: Inputs (sanitised)

    let availableHeight: CGFloat
    let transportHeight: CGFloat
    let splitterHeight: CGFloat
    /// Fixed gaps in the column that belong to neither the player nor the tracks.
    let spacing: CGFloat
    /// The tracks' natural height — what they would take with no scrolling.
    let tracksContentHeight: CGFloat
    /// The tracks height the player fits around (never more than the current
    /// one): the view passes the lowest height measured since the project
    /// opened or the splitter was last used.
    let fitTracksHeight: CGFloat
    /// The floor as asked for, clamped into `floorFractionRange`.
    let floorFraction: Double
    let minPlayer: CGFloat
    let minTracksViewport: CGFloat

    // MARK: Outputs

    /// Height of the player stage. Whole points (rounded DOWN, so rounding can
    /// never be what makes the tracks scroll).
    let playerHeight: CGFloat
    /// Height of the tracks' scroll viewport — everything the player and the
    /// chrome don't take.
    let tracksViewportHeight: CGFloat

    init(availableHeight: CGFloat,
         tracksContentHeight: CGFloat,
         fitTracksHeight: CGFloat? = nil,
         floorFraction: Double = Self.defaultFloorFraction,
         transportHeight: CGFloat = Self.transportRowHeight,
         splitterHeight: CGFloat = Self.splitterRowHeight,
         spacing: CGFloat = Self.stageGap,
         minPlayer: CGFloat = Self.minPlayerHeight,
         minTracksViewport: CGFloat = Self.minTracksViewportHeight) {
        // Geometry readers report NaN/negative sizes mid-transition; one bad
        // input must not poison every frame below it.
        func sane(_ v: CGFloat) -> CGFloat { v.isFinite ? max(0, v) : 0 }
        self.availableHeight = sane(availableHeight)
        self.tracksContentHeight = sane(tracksContentHeight)
        self.fitTracksHeight = min(sane(fitTracksHeight ?? tracksContentHeight), self.tracksContentHeight)
        self.transportHeight = sane(transportHeight)
        self.splitterHeight = sane(splitterHeight)
        self.spacing = sane(spacing)
        self.minPlayer = sane(minPlayer)
        self.minTracksViewport = sane(minTracksViewport)
        self.floorFraction = Self.clampedFraction(floorFraction)

        let inner = max(0, self.availableHeight - self.transportHeight - self.splitterHeight - self.spacing)
        // 1. Auto-fit: everything the tracks didn't need when last fitted…
        let auto = inner - self.fitTracksHeight
        // 2. …but never below the floor (rounded so a floor set by a drag lands
        //    on the exact point the drag asked for)…
        let floor = (CGFloat(self.floorFraction) * self.availableHeight).rounded()
        var player = max(floor, auto)
        // 3. …and never so tall the tracks lose their minimum viewport (or, when
        //    they're shorter than that, any of their content)…
        player = min(player, inner - min(self.tracksContentHeight, self.minTracksViewport))
        // 4. …unless the window is so small that the player would become a
        //    stamp: then the player wins and the tracks take what's left.
        player = max(player, min(self.minPlayer, inner))
        player = min(max(0, player), inner).rounded(.down)

        playerHeight = player
        tracksViewportHeight = inner - player
    }

    // MARK: Derived

    /// Transport row + splitter + gaps.
    var chromeHeight: CGFloat { transportHeight + splitterHeight + spacing }

    /// Height shared by the player and the tracks.
    var innerHeight: CGFloat { max(0, availableHeight - chromeHeight) }

    /// The player height the floor alone asks for.
    var floorHeight: CGFloat { (CGFloat(floorFraction) * availableHeight).rounded() }

    /// The player height that shows every track without scrolling.
    var autoPlayerHeight: CGFloat { innerHeight - tracksContentHeight }

    /// The tallest the player can get in this column — everything except the
    /// tracks' minimum viewport. A splitter drag past this point is ignored, so
    /// dragging back never has a dead zone to cross first.
    var maxPlayerHeight: CGFloat {
        max(innerHeight - min(tracksContentHeight, minTracksViewport), min(minPlayer, innerHeight))
    }

    /// True when the tracks don't fit their viewport and scroll.
    var tracksScroll: Bool { tracksContentHeight > tracksViewportHeight + 0.5 }

    /// True when the floor — not the tracks — is what decides the player's
    /// height: the case 0.9.1 got wrong.
    var isHeldAtFloor: Bool { autoPlayerHeight < floorHeight }

    // MARK: Splitter

    /// The floor fraction that makes the player `requested` points tall —
    /// clamped to what this column can actually give, then into the allowed
    /// range.
    func floorFraction(forPlayerHeight requested: CGFloat) -> Double {
        guard availableHeight > 1, requested.isFinite else { return floorFraction }
        let target = min(max(0, requested), maxPlayerHeight)
        return Self.clampedFraction(Double(target / availableHeight))
    }

    /// The floor a splitter drag asks for: the player height when the drag
    /// began plus how far the pointer has moved down since. Starting from the
    /// EFFECTIVE height (not the stored floor) is what makes the stage follow
    /// the pointer immediately even when auto-fit had made it taller than its
    /// floor.
    ///
    /// What gets stored is the height the user SEES: the player can't shrink
    /// past the point where every track shows (`autoPlayerHeight` — less would
    /// only leave a gap under the tracks), so a drag up past it stores that
    /// height, not the unreachable one the pointer reached. And a drag that
    /// moves nothing at all keeps `startFloorFraction`: a floor lowered
    /// invisibly here would shrink the video unasked in the next project.
    ///
    /// The view fits the layout to the CURRENT tracks for the drag (see
    /// `fitTracksHeight`), which is what lets the player shrink down to them.
    func floorFraction(draggingFrom startPlayerHeight: CGFloat, by dy: CGFloat,
                       startFloorFraction: Double) -> Double {
        let requested = startPlayerHeight + dy
        let shown = min(max(requested, autoPlayerHeight), maxPlayerHeight)
        guard abs(shown - startPlayerHeight) < 0.5 else {
            return floorFraction(forPlayerHeight: shown)
        }
        // Nothing visible moves. Keep the start floor if it still holds the
        // player where it is — against the tracks as they are NOW, which the
        // drag fits to — or else pin what's on screen: a player that had been
        // held above its floor by an older fit must not drop the moment the
        // splitter is touched.
        let start = Self.clampedFraction(startFloorFraction)
        let startFloor = (CGFloat(start) * availableHeight).rounded()
        let kept = min(max(startFloor, autoPlayerHeight), maxPlayerHeight).rounded(.down)
        return abs(kept - startPlayerHeight) < 0.5 ? start : floorFraction(forPlayerHeight: startPlayerHeight)
    }

    /// Any stored or computed fraction, made safe: non-finite values (a
    /// corrupted default) fall back to the default, the rest into range.
    static func clampedFraction(_ f: Double) -> Double {
        guard f.isFinite else { return defaultFloorFraction }
        return min(max(f, floorFractionRange.lowerBound), floorFractionRange.upperBound)
    }
}

// MARK: - Fit

/// The tracks height the player is fitted around as editing goes on (see
/// `EditorStageLayout.fitTracksHeight`) — the rules in one testable place.
struct StageFit: Equatable {
    /// nil while a project loads: the player fits the tracks as they are.
    private(set) var height: CGFloat?

    /// Only a lane's worth of shrinking hands room back to the video. A header
    /// changing by a few points (a spinner, a text field) must not lock in a
    /// lower fit that the next frame overflows — that would leave "More
    /// tracks" up for good.
    static let shrinkThreshold: CGFloat = 8

    /// A different project starts loading.
    mutating func projectWillLoad() { height = nil }

    /// Its first preview landed: the tracks are as the project has them.
    mutating func previewDidLand(tracks: CGFloat) { height = tracks }

    /// The tracks measured anew. Growth never shrinks the video (they
    /// scroll); a real shrink — lanes removed — gives the room back.
    mutating func tracksMeasured(_ h: CGFloat) {
        if let fit = height, h < fit - Self.shrinkThreshold { height = h }
    }

    /// The user sized the stage (splitter drag or reset): fit to the tracks
    /// as they are, so the player can shrink right down to them.
    mutating func userSized(tracks: CGFloat) { height = tracks }
}

// MARK: - Splitter

/// The grab bar between the player stage and the timeline: drag it to trade
/// preview size for timeline room, double-click to go back to the default.
///
/// A slim capsule rather than a full-width rule — the column already reads as
/// "video above, tracks below", so the handle only has to be findable, not to
/// divide anything. The whole row is the hit target.
struct EditorStageSplitter: View {
    /// A drag began — capture whatever the drag will be measured from.
    var onDragBegan: () -> Void
    /// Points the pointer has moved DOWN since the drag began (negative = up).
    var onDrag: (CGFloat) -> Void
    var onDragEnded: () -> Void
    /// Double-click: back to the default split.
    var onReset: () -> Void

    @State private var hovering = false
    @State private var dragging = false
    /// Mirrors the gesture's own lifetime. A drag can be CANCELLED (the window
    /// loses key mid-drag, the view is torn down) without `onEnded` ever
    /// running; gesture state resets itself either way, so watching it is what
    /// guarantees `dragging` — and with it the pushed cursor and the editor's
    /// remembered drag start — is always released.
    @GestureState private var gestureLive = false
    /// Whether this view currently owns a pushed resize cursor. Push/pop must
    /// pair exactly, or the arrow never comes back.
    @State private var cursorPushed = false

    var body: some View {
        Capsule()
            .fill(dragging ? Color.accentColor : Color.primary.opacity(hovering ? 0.38 : 0.2))
            .frame(width: hovering || dragging ? 44 : 34, height: 4)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onHover { inside in
                hovering = inside
                syncCursor()
            }
            .gesture(
                // Global space: the splitter moves WITH the drag, so a
                // translation measured in its own space would chase itself.
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .updating($gestureLive) { _, live, _ in live = true }
                    .onChanged { g in
                        if !dragging {
                            dragging = true
                            syncCursor()
                            onDragBegan()
                        }
                        onDrag(g.translation.height)
                    }
                    .onEnded { _ in finishDrag() }
            )
            // Ended OR cancelled — `finishDrag` is idempotent, so the normal
            // end (which also lands here) is harmless.
            .onChange(of: gestureLive) { _, live in
                if !live { finishDrag() }
            }
            .onTapGesture(count: 2, perform: onReset)
            .onDisappear {
                finishDrag()
                if cursorPushed { NSCursor.pop(); cursorPushed = false }
            }
            .animation(.easeOut(duration: 0.15), value: hovering)
            .animation(.easeOut(duration: 0.15), value: dragging)
            .help("Drag to resize the preview and the timeline — double-click to reset")
            .accessibilityElement()
            .accessibilityLabel("Preview and timeline divider")
            .accessibilityHint("Drag to resize the preview and the timeline. Double-click to reset.")
    }

    private func finishDrag() {
        guard dragging else { return }
        dragging = false
        syncCursor()
        onDragEnded()
    }

    /// The resize cursor shows while hovering AND for the whole drag — the
    /// pointer outruns a 16-point row easily, and flicking back to the arrow
    /// mid-drag reads as "you let go".
    private func syncCursor() {
        let wanted = hovering || dragging
        if wanted, !cursorPushed {
            NSCursor.resizeUpDown.push()
            cursorPushed = true
        } else if !wanted, cursorPushed {
            NSCursor.pop()
            cursorPushed = false
        }
    }
}

// MARK: - Scrolling tracks

/// The timeline tracks' scroll area.
///
/// Reports the tracks' natural height upward — the stage layout needs it to
/// decide how much room the player gets — and marks whichever edge the content
/// continues past, so a track scrolled out of view is never mistaken for a
/// missing one (overlay scrollers only show while scrolling): a fade at the
/// top, and at the bottom a fade plus a small "More tracks" pill that scrolls
/// to the end. The default floor already hides part of a five-bar timeline on
/// the default window, so "there is more below" has to be unmissable.
///
/// Measured from a geometry reader inside the content, reporting through
/// `onChange` rather than a PreferenceKey: the same reading also carries the
/// content's scroll offset for the edge cues, and the binding is written only
/// when the height really moves, so a scroll tick never re-renders the editor.
/// `EditorStageLayoutTests` lays this out in a real window to keep the loop
/// honest — it has to settle, not ping-pong.
///
/// The edge cues are this view's own state and only change at the edges, so
/// scrolling never re-renders the editor around it.
struct EditorTracksScroller<Content: View>: View {
    @Binding var contentHeight: CGFloat
    let content: Content

    /// Latest raw geometry. A reference box on purpose: it changes on every
    /// scroll tick, and only the two edge flags below should cause a redraw.
    @State private var geometry = TracksScrollGeometry()
    @State private var canScrollUp = false
    @State private var canScrollDown = false
    @Environment(\.colorScheme) private var scheme

    init(contentHeight: Binding<CGFloat>, @ViewBuilder content: () -> Content) {
        _contentHeight = contentHeight
        self.content = content()
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                VStack(spacing: 0) {
                    content
                    // Zero-height target for the "More tracks" pill. No
                    // spacing, so it never changes the measured height.
                    Color.clear.frame(height: 0).id(tracksEndAnchor)
                }
                .frame(maxWidth: .infinity, alignment: .top)
                .background(
                    GeometryReader { g in
                        let metrics = TracksContentMetrics(
                            height: g.size.height,
                            top: g.frame(in: .named(tracksScrollSpace)).minY)
                        Color.clear
                            .onChange(of: metrics, initial: true) { _, m in contentChanged(m) }
                    })
            }
            .coordinateSpace(name: tracksScrollSpace)
            .background(
                GeometryReader { g in
                    Color.clear
                        .onChange(of: g.size.height, initial: true) { _, h in
                            geometry.viewportHeight = h
                            updateEdges()
                        }
                })
            .overlay(alignment: .top) { edgeFade(towards: .top).opacity(canScrollUp ? 1 : 0) }
            .overlay(alignment: .bottom) { edgeFade(towards: .bottom).opacity(canScrollDown ? 1 : 0) }
            .overlay(alignment: .bottom) {
                if canScrollDown {
                    moreBelowPill { proxy.scrollTo(tracksEndAnchor, anchor: .bottom) }
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.18), value: canScrollUp)
            .animation(.easeOut(duration: 0.18), value: canScrollDown)
        }
    }

    private func contentChanged(_ m: TracksContentMetrics) {
        // Half a point of hysteresis: sub-pixel jitter in a measurement must
        // not ping-pong the whole column's layout.
        if abs(m.height - contentHeight) > 0.5 { contentHeight = m.height }
        geometry.content = m
        updateEdges()
    }

    /// Recomputed from BOTH measurements: the viewport growing until the
    /// content fits must clear the bottom cue even though the content itself
    /// never moved.
    private func updateEdges() {
        let m = geometry.content
        let up = m.top < -0.5
        let down = m.top + m.height > geometry.viewportHeight + 0.5
        if up != canScrollUp { canScrollUp = up }
        if down != canScrollDown { canScrollDown = down }
    }

    /// Canvas-coloured fade over the edge the content continues past.
    private func edgeFade(towards edge: VerticalEdge) -> some View {
        let canvas = EditorPalette.canvas(scheme)
        return LinearGradient(colors: [canvas, canvas.opacity(0)],
                              startPoint: edge == .top ? .top : .bottom,
                              endPoint: edge == .top ? .bottom : .top)
            .frame(height: 14)
            .allowsHitTesting(false)
    }

    /// The bottom cue: says outright that the timeline continues, and takes
    /// you there. Small and centred, so it covers as little of the last
    /// visible track as possible — only its own capsule takes clicks.
    private func moreBelowPill(_ scrollToEnd: @escaping () -> Void) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.3)) { scrollToEnd() }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
                Text("More tracks")
                    .font(.system(size: 10, weight: .medium))
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(EditorPalette.hairline(scheme), lineWidth: 1))
            .shadow(color: .black.opacity(scheme == .dark ? 0.35 : 0.12), radius: 3, y: 1)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .padding(.bottom, 3)
        .help("Scroll down to the rest of the timeline")
        .accessibilityLabel("Show more tracks")
    }
}

/// Names the scroll view's own space, so the content can tell how far it has
/// been scrolled. File-level: a generic view can't hold a static stored
/// property.
private let tracksScrollSpace = "trackshot.editor.tracks"

/// The end of the tracks' content — where "More tracks" scrolls to.
private let tracksEndAnchor = "trackshot.editor.tracks.end"

private final class TracksScrollGeometry {
    var content = TracksContentMetrics()
    var viewportHeight: CGFloat = 0
}

private struct TracksContentMetrics: Equatable {
    var height: CGFloat = 0
    /// The content's top edge in the scroll view's own space: 0 at rest,
    /// negative once scrolled.
    var top: CGFloat = 0
}
