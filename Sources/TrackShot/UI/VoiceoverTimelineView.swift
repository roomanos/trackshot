import SwiftUI

/// Live take shown on the voiceover track while recording (output seconds).
struct LiveTakeOverlay: Equatable {
    var start: Double
    var end: Double
    /// Input peak level, 0…1. Drives the pill's glow, so it is obvious at a
    /// glance that the microphone is actually hearing you.
    var level: Float
}

/// Where a drag on the voiceover track may put a section — the pure part of
/// editing a pill, kept out of the view so it can be pinned by tests.
///
/// A take is not like a text or blur segment. Its audio maps 1:1 onto SOURCE
/// time from `start`, which brings rules the other tracks don't need:
/// * moving keeps the SOURCE length — squeezing a take into the shorter output
///   span of a cut it now crosses would have to drop words;
/// * an edge can't be dragged past the take's own first or last sample —
///   there is nothing there to play;
/// * trimming the head moves `fileOffset` with the edge, so the words that
///   remain stay exactly where they were spoken.
/// A plain mute has no file, so only the recording's own bounds apply to it.
enum VoiceoverTrackEdit {
    /// Shortest section a drag may leave, source seconds.
    static let minDuration: Double = 0.2

    /// Output times closer than this to a seam count as ON the seam.
    static let seamTolerance: Double = 1e-6

    /// Output length below which a section counts as cut out entirely.
    static let minVisibleOutput: Double = 0.001

    /// True while any of the section is still on the ripple timeline.
    ///
    /// Deliberately NOT `TimelineMapping.isVisible`, which hides spans shorter
    /// than a fraction of the output. That suits zooms and captions, but here
    /// a short section is often the whole point: muting a cough or an "um" is
    /// a fraction of a second, which on a ten-minute video would vanish from
    /// the track while still silencing the mix — impossible to see, select or
    /// delete. Only a section whose content was cut out (it collapses to zero
    /// output length) hides; the pill's minimum drawn width keeps the rest
    /// grabbable.
    static func isOnTimeline(_ seg: VoiceoverSegment, mapping: TimelineMapping) -> Bool {
        mapping.output(forSource: seg.end) - mapping.output(forSource: seg.start) > minVisibleOutput
    }

    /// Where a moved section may lie, source seconds: from the first kept
    /// clip's start to the last kept clip's end, inside the recording. A
    /// trimmed head or tail is off the timeline — a section parked there could
    /// no longer be seen or grabbed, yet would still be saved and exported.
    static func moveBounds(map: ClipMap, sourceDuration: Double) -> ClosedRange<Double> {
        let lo = max(0, map.ranges.first?.start ?? 0)
        var hi = map.ranges.map(\.end).max() ?? sourceDuration
        if sourceDuration > 0 { hi = min(hi, sourceDuration) }
        return lo...max(lo, hi)
    }

    /// `base` moved so it starts at `proposed` (source seconds), keeping its
    /// source length and its audio, and staying inside `bounds` (see
    /// `moveBounds`). A section longer than the bounds starts at their start.
    static func moved(_ base: VoiceoverSegment, toStart proposed: Double,
                      within bounds: ClosedRange<Double>) -> VoiceoverSegment {
        let length = max(0, base.end - base.start)
        let latest = max(bounds.lowerBound, bounds.upperBound - length)
        var seg = base
        seg.start = min(max(bounds.lowerBound, proposed), latest)
        seg.end = seg.start + length
        return seg
    }

    /// Where a pill whose body is dragged by `delta` OUTPUT seconds lands.
    ///
    /// The drag runs in output space (what the user sees): the start snaps to
    /// the nearest target, or failing that the end does; the result goes back
    /// to source time, keeps its source length (`moved`) and stays inside
    /// `moveBounds`. nil when the section would end up off the timeline, so
    /// the caller leaves it where it is rather than lose it.
    static func dragMove(_ base: VoiceoverSegment, by delta: Double,
                         snapTargets targets: [Double], snapTolerance: Double,
                         mapping: TimelineMapping) -> VoiceoverSegment? {
        let length = base.end - base.start
        let proposed = mapping.output(forSource: base.start) + delta
        var start: Double
        if let s = nearest(to: proposed, among: targets, within: snapTolerance) {
            start = sourceStart(forOutput: s, map: mapping.map)
        } else {
            start = sourceStart(forOutput: proposed, map: mapping.map)
            // The start didn't snap — maybe the end can.
            let endOut = mapping.output(forSource: start + length)
            if let e = nearest(to: endOut, among: targets, within: snapTolerance) {
                start = mapping.source(forOutput: e) - length
            }
        }
        let bounds = moveBounds(map: mapping.map, sourceDuration: mapping.sourceDuration)
        let result = moved(base, toStart: start, within: bounds)
        return isOnTimeline(result, mapping: mapping) ? result : nil
    }

    /// `base` with its start edge dragged to `proposed` (source seconds).
    ///
    /// The edge may reach back to the take's first sample, but no further, and
    /// must leave at least `minDuration`. A grab never makes the edge jump:
    /// the current start always stays reachable, even when an older edit left
    /// the section shorter than the minimum.
    static func resizedStart(_ base: VoiceoverSegment, to proposed: Double,
                             minDuration: Double = minDuration) -> VoiceoverSegment {
        let lo = min(max(0, base.earliestStart), base.start)
        let hi = max(base.end - minDuration, base.start)
        var seg = base
        seg.start = min(max(proposed, lo), hi)
        // Head trim: the file moves with the edge, so the audio stays put.
        if base.hasAudio { seg.fileOffset = base.fileOffset + (seg.start - base.start) }
        return seg
    }

    /// `base` with its end edge dragged to `proposed` (source seconds): no
    /// further than the take's last sample or the end of the recording, no
    /// shorter than `minDuration`, and — like the start — never a jump.
    static func resizedEnd(_ base: VoiceoverSegment, to proposed: Double,
                           sourceDuration: Double,
                           minDuration: Double = minDuration) -> VoiceoverSegment {
        let limit = min(sourceDuration > 0 ? sourceDuration : .infinity, base.latestEnd)
        let lo = min(base.start + minDuration, base.end)
        let hi = max(limit, base.end)
        var seg = base
        seg.end = min(max(proposed, lo), hi)
        return seg
    }

    /// The snap target nearest to `value`, if one lies within `tolerance`.
    static func nearest(to value: Double, among targets: [Double],
                        within tolerance: Double) -> Double? {
        targets
            .filter { $0.isFinite && abs($0 - value) < tolerance }
            .min { abs($0 - value) < abs($1 - value) }
    }

    /// Source time where something STARTING at output time `t` begins.
    ///
    /// The same as `ClipMap.sourceTime(forOutput:)` except exactly on a seam:
    /// there that function answers with the end of the EARLIER clip — the first
    /// second of the cut. Fine for an end edge, wrong for a start: a take
    /// dropped onto a seam would begin inside the cut and lose its first words
    /// to it. A start resolves to the later clip's first frame instead.
    static func sourceStart(forOutput t: Double, map: ClipMap) -> Double {
        let ranges = map.ranges
        guard let last = ranges.last else { return max(0, t) }
        let tt = min(max(0, t), map.outputDuration)
        var clipStart = 0.0
        for (i, r) in ranges.enumerated() {
            let clipEnd = clipStart + r.outputDuration
            if tt < clipEnd - seamTolerance || i == ranges.count - 1 {
                return min(r.end, r.start + max(0, tt - clipStart) * r.effectiveSpeed)
            }
            clipStart = clipEnd
        }
        return last.end
    }
}

/// Output time → source time for queries that never decrease, in amortised
/// O(1) each. A take's in-pill waveform asks once per drawn bar on every
/// playhead tick, and `ClipMap.sourceTime(forOutput:)` walks the clip list from
/// the start every time — after Remove Silence that is hundreds of clips, per
/// bar, per frame.
///
/// Answers exactly what `ClipMap.sourceTime(forOutput:)` answers (a seam
/// belongs to the earlier clip), plus the speed of the clip playing that
/// moment: a take is silent inside a sped-up clip, the same rule the
/// recording's own audio follows.
struct OutputTimeCursor {
    private let ranges: [KeptRange]
    private var index = 0
    private var clipOutputStart = 0.0

    init(map: ClipMap) { ranges = map.ranges }

    mutating func locate(_ t: Double) -> (source: Double, speed: Double) {
        guard !ranges.isEmpty else { return (max(0, t), 1) }
        while index < ranges.count - 1, t > clipOutputStart + ranges[index].outputDuration {
            clipOutputStart += ranges[index].outputDuration
            index += 1
        }
        let r = ranges[index]
        let source = r.start + max(0, t - clipOutputStart) * r.effectiveSpeed
        return (min(r.end, source), r.effectiveSpeed)
    }
}

/// Voiceover track: the stretches of the recording whose audio is replaced —
/// re-recorded takes and plain mutes. Drawn on the ripple (output) timeline
/// like every other bar; segment data lives in source time. Tap a pill to
/// select + seek; drag a pill's body to move it or a selected pill's edges to
/// resize; tap empty space to deselect. One track-level gesture decides intent
/// by position, exactly like the text and blur tracks.
///
/// Sections that overlap in time are packed into SUB-LANES inside this one
/// track and the row grows downwards to fit them (`TimelineLaneLayout`), so
/// every one of them stays selectable.
///
/// What sets this track apart is that its pills carry SOUND. A take is drawn
/// with its own waveform, read from the take file at the exact file time each
/// bar plays — so trimming a pill's head visibly slides the waveform out of it
/// rather than squashing it, and the words line up with the Audio track's
/// veiled stretch above. Drags obey the take's own extent
/// (`VoiceoverTrackEdit`): you can't stretch a pill past audio that was never
/// recorded. While a take is being recorded, a live REC pill grows over the
/// track and every gesture is off.
struct VoiceoverTimelineView: View {
    @Binding var segments: [VoiceoverSegment]
    @Binding var selectedID: UUID?
    let mapping: TimelineMapping
    let currentTime: Double                       // output seconds
    /// Take loudness envelopes keyed by `VoiceoverSegment.file` (in-pill waveform).
    let envelopes: [String: AudioEnvelope]
    /// Take files that couldn't be found in the recording folder.
    var missingFiles: Set<String> = []
    var liveTake: LiveTakeOverlay? = nil
    var isInteractive: Bool = true                // false while recording
    let onSeek: (Double, Bool) -> Void            // (outputTime, precise)
    let onCommit: () -> Void
    let onBeginEdit: () -> Void
    /// Right-click menu for a section — the parent supplies model-backed actions.
    var menuFor: (UUID) -> AnyView = { _ in AnyView(EmptyView()) }

    /// Height with no overlap at all — the same as the text and blur tracks.
    private let baseTrackHeight: CGFloat = 40
    private let edgeGrab: CGFloat = 15
    /// Waveform bars are measured on a dB scale, like the Audio track's, so a
    /// quietly recorded take still shows its words.
    private let displayFloorDB: Double = -58

    /// Pointer travel (pt) before a press becomes a drag — so a click stays a click.
    private let dragThreshold: CGFloat = 3

    private enum Mode: Equatable {
        case move(UUID), resizeStart(UUID), resizeEnd(UUID), scrub

        /// The section this gesture edits, if any.
        var segmentID: UUID? {
            switch self {
            case .move(let id), .resizeStart(let id), .resizeEnd(let id): return id
            case .scrub: return nil
            }
        }
    }
    @State private var mode: Mode?
    @State private var snapshot: VoiceoverSegment?
    @State private var didBegin = false

    /// Takes wear the Audio track's teal: they ARE audio, and the colour ties a
    /// pill to the veiled stretch of waveform it replaces.
    static let takeColor = Color(red: 0.09, green: 0.55, blue: 0.46)
    /// A plain mute is an absence, so it gets no colour of its own.
    static let muteColor = Color(red: 0.45, green: 0.47, blue: 0.51)
    private static let missingColor = Color(red: 0.38, green: 0.37, blue: 0.36)
    private static let recordingColor = Color(red: 0.91, green: 0.23, blue: 0.21)

    private enum Kind { case take, mute, missing }

    private func kind(of seg: VoiceoverSegment) -> Kind {
        guard let file = seg.file else { return .mute }
        return missingFiles.contains(file) ? .missing : .take
    }

    // MARK: Lanes

    /// Every section still on the timeline, however short (see
    /// `VoiceoverTrackEdit.isOnTimeline`) — anything that changes the mix
    /// must be somewhere it can be seen and grabbed.
    private func isVisible(_ seg: VoiceoverSegment) -> Bool { VoiceoverTrackEdit.isOnTimeline(seg, mapping: mapping) }

    /// Lane per section, lane height and the track's resulting height.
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

                if segments.isEmpty && liveTake == nil {
                    Text("No voiceover yet — re-record any part of the narration, or mute a section")
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                }

                // Sections whose content was cut out collapse to nothing and hide.
                ForEach(segments) { seg in
                    if isVisible(seg), let lane = L.lane(of: seg.id) {
                        pill(seg, x: x, y: L.y(ofLane: lane), laneH: L.laneHeight,
                             trackWidth: W, outDur: outDur)
                    }
                }
                // While a take records, the rest steps back so the live pill —
                // which may be re-recording one of them — is what you watch.
                .opacity(liveTake == nil ? 1 : 0.5)

                if let liveTake {
                    livePill(liveTake, trackWidth: W, outDur: outDur, layout: L)
                }

                Rectangle()
                    .fill(.white)
                    .frame(width: 2.5, height: L.trackHeight)
                    .shadow(color: .black.opacity(0.5), radius: 1)
                    .offset(x: CGFloat(min(max(0, currentTime), outDur) / outDur) * W - 1.25)
            }
            .frame(width: W, height: L.trackHeight)
            .contentShape(Rectangle())
            .gesture(trackGesture(x: x, px2out: px2out, srcAt: srcAt, trackWidth: W, layout: L))
            // Recording: no selection, no drags, no menus — nothing on this
            // track may change under a take that is still being spoken.
            .allowsHitTesting(isInteractive)
        }
        .frame(height: L.trackHeight)
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: L.count)
        .onChange(of: isInteractive) { _, interactive in
            if !interactive { abandonGesture() }
        }
    }

    // MARK: Pills

    @ViewBuilder
    private func pill(_ seg: VoiceoverSegment, x: @escaping (Double) -> CGFloat,
                      y: CGFloat, laneH: CGFloat, trackWidth W: CGFloat, outDur: Double) -> some View {
        let selected = seg.id == selectedID
        let (left, width) = pillFrame(seg, x: x, trackWidth: W)
        let style = kind(of: seg)
        let base = color(style)
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)

        ZStack(alignment: .leading) {
            shape
                .fill(LinearGradient(colors: [base, base.opacity(0.82)], startPoint: .top, endPoint: .bottom))
                .overlay {
                    texture(seg, kind: style, left: left, trackWidth: W, outDur: outDur)
                        .clipShape(shape)
                }
                .overlay(border(style, selected: selected, shape: shape))
                .shadow(color: .black.opacity(selected ? 0.28 : 0.12), radius: selected ? 3 : 1, y: 1)

            // Name tag left, "mixed" badge right. The tag falls back to a
            // shorter label, then to its icon alone, rather than truncating —
            // a narrow pill reads "Missing", never "Missi…".
            HStack(spacing: 4) {
                let labels = label(seg, kind: style)
                ViewThatFits(in: .horizontal) {
                    if laneH >= 20 {
                        nameTag(style, text: labels.full, base: base)
                        if let short = labels.short { nameTag(style, text: short, base: base) }
                    }
                    nameTag(style, text: nil, base: base)
                }
                Spacer(minLength: 0)
                // A take mixed OVER the original (rather than replacing it) says
                // so. Sized by the pill alone, so the name tag keeps priority
                // for whatever room is left.
                if style != .mute, seg.effectiveOriginalVolume > 0, width > 60 {
                    mixedBadge(wide: width > 150 && laneH >= 20)
                }
            }
            .padding(.leading, 3)
            .padding(.trailing, selected ? 11 : 5)

            if selected {
                HStack { handle(laneH: laneH); Spacer(); handle(laneH: laneH) }
            }
        }
        .frame(width: width, height: laneH)
        .help(helpText(seg, kind: style))
        .offset(x: left, y: y)
        // Hit-testable for the right-click menu only; left-click drags still
        // bubble to the track's DragGesture.
        .contextMenu { menuFor(seg.id) }
    }

    @ViewBuilder
    private func texture(_ seg: VoiceoverSegment, kind: Kind, left: CGFloat,
                         trackWidth W: CGFloat, outDur: Double) -> some View {
        switch kind {
        case .take:
            if let file = seg.file, let envelope = envelopes[file] {
                Canvas(opaque: false) { ctx, size in
                    drawTakeWaveform(&ctx, size: size, seg: seg, envelope: envelope,
                                     left: left, trackWidth: W, outDur: outDur)
                }
            }
        case .mute:
            DiagonalHatch(spacing: 7).stroke(Color.white.opacity(0.16), lineWidth: 2.5)
        case .missing:
            DiagonalHatch(spacing: 7).stroke(Color.orange.opacity(0.22), lineWidth: 2.5)
        }
    }

    @ViewBuilder
    private func border(_ kind: Kind, selected: Bool, shape: RoundedRectangle) -> some View {
        if selected {
            shape.stroke(Color.white.opacity(0.9), lineWidth: 1.5)
        } else if kind == .missing {
            shape.stroke(Color.orange.opacity(0.85), style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
        } else {
            shape.stroke(Color.white.opacity(0.15), lineWidth: 1)
        }
    }

    /// Icon plus label on a chip of the pill's own colour, so it stays
    /// legible over a take's waveform without hiding more of it than it must.
    private func nameTag(_ kind: Kind, text: String?, base: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon(kind))
                .font(.system(size: 10))
                .foregroundStyle(kind == .missing ? Color.orange : Color.white)
            if let text {
                Text(text).font(.caption2.weight(.semibold)).lineLimit(1).fixedSize()
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 5)
        .padding(.vertical, 1)
        .background(Capsule().fill(base.opacity(kind == .take ? 0.9 : 0)))
    }

    private func mixedBadge(wide: Bool) -> some View {
        HStack(spacing: 2) {
            Image(systemName: "speaker.wave.1.fill").font(.system(size: 8, weight: .semibold))
            if wide { Text("mixed").font(.system(size: 9, weight: .semibold)).fixedSize() }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 4)
        .padding(.vertical, 1.5)
        .background(Capsule().fill(Color.black.opacity(0.28)))
    }

    private func handle(laneH: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 2).fill(.white)
            .frame(width: 5, height: max(8, laneH - 10))
            .padding(.horizontal, 3)
    }

    private func color(_ kind: Kind) -> Color {
        switch kind {
        case .take:    return Self.takeColor
        case .mute:    return Self.muteColor
        case .missing: return Self.missingColor
        }
    }

    private func icon(_ kind: Kind) -> String {
        switch kind {
        case .take:    return "mic.fill"
        case .mute:    return "speaker.slash.fill"
        case .missing: return "exclamationmark.triangle.fill"
        }
    }

    /// The pill's label, and a shorter form for when the full one won't fit.
    private func label(_ seg: VoiceoverSegment, kind: Kind) -> (full: String, short: String?) {
        switch kind {
        case .take:    return ("Voiceover", nil)
        case .missing: return ("Missing take", "Missing")
        case .mute:
            let level = seg.effectiveOriginalVolume
            if level < 0.001 { return ("Muted", nil) }
            let percent = Int((level * 100).rounded())
            if level < 0.999 { return ("Lowered to \(percent)%", "\(percent)%") }
            return ("Not muted", nil)
        }
    }

    private func helpText(_ seg: VoiceoverSegment, kind: Kind) -> String {
        let level = seg.effectiveOriginalVolume
        let percent = Int((level * 100).rounded())
        switch kind {
        case .take:
            return level > 0
                ? "Voiceover — mixed over the original audio (\(percent)%)"
                : "Voiceover — replaces the original audio here"
        case .missing:
            return "Missing take — its audio file is no longer in the recording’s folder. Re-record this section or delete it."
        case .mute:
            if level < 0.001 { return "Muted — the original audio is silent here" }
            return "The original audio plays at \(percent)% here"
        }
    }

    /// Where a pill is drawn — and hit: at least 10 pt wide, so a very short
    /// section (a muted cough) stays grabbable, and pulled back inside the
    /// track at its right end rather than hanging off it.
    private func pillFrame(_ seg: VoiceoverSegment, x: (Double) -> CGFloat,
                           trackWidth W: CGFloat) -> (left: CGFloat, width: CGFloat) {
        let width = max(10, x(seg.end) - x(seg.start))
        return (min(x(seg.start), max(0, W - width)), width)
    }

    // MARK: Take waveform

    /// The take's own waveform inside its pill. Each bar maps its pixels back
    /// through the ripple timeline to source time, then to FILE time
    /// (`fileOffset + (t − start)`), so a head trim slides the words out of
    /// the pill instead of squashing them, and a cut inside a take removes
    /// exactly the words it removes from the mix. Stretches inside sped-up
    /// clips are drawn as a ghost: the take is silent there, just like the
    /// recording's own audio.
    private func drawTakeWaveform(_ ctx: inout GraphicsContext, size: CGSize, seg: VoiceoverSegment,
                                  envelope: AudioEnvelope, left: CGFloat,
                                  trackWidth W: CGFloat, outDur: Double) {
        let inset: CGFloat = 2
        // The pill may be drawn wider than the take (minimum width); bars past
        // its true end would only repeat the last hop.
        let trueRight = min(size.width, CGFloat(mapping.output(forSource: seg.end) / outDur) * W - left)
        let usable = min(size.width - inset * 2, trueRight - inset)
        guard usable >= 1, W > 1, envelope.duration > 0 else { return }

        let pitch: CGFloat = 3
        let bars = max(1, Int(usable / pitch))
        let slot = usable / CGFloat(bars)
        let barW = max(1, slot - 1.1)
        let maxHalf = max(1, (size.height - 8) / 2)
        let cy = size.height / 2
        let playX = CGFloat(min(max(0, currentTime), outDur) / outDur) * W - left
        var cursor = OutputTimeCursor(map: mapping.map)

        var peakPlayed = Path(), peakIdle = Path(), bodyPlayed = Path(), bodyIdle = Path()
        var ghostPeak = Path(), ghostBody = Path()
        for i in 0..<bars {
            let lx = inset + CGFloat(i) * slot
            let a = cursor.locate(Double((left + lx) / W) * outDur)
            let b = cursor.locate(Double((left + lx + slot) / W) * outDur)
            let s0 = min(max(a.source, seg.start), seg.end)
            let s1 = min(max(b.source, seg.start), seg.end)
            let f0 = seg.fileOffset + (s0 - seg.start)
            let f1 = seg.fileOffset + (s1 - seg.start)
            // Before the take's first sample or after its last: nothing recorded.
            guard f1 > 0, f0 < envelope.duration else { continue }
            let level = envelope.levels(from: max(0, f0), to: min(envelope.duration, f1))
            let bx = lx + (slot - barW) / 2
            let peakHalf = max(0.6, normalized(level.peak) * maxHalf)
            let bodyHalf = max(0.6, normalized(level.rms) * maxHalf)
            if a.speed != 1 {
                addBar(&ghostPeak, x: bx, width: barW, centerY: cy, half: peakHalf)
                addBar(&ghostBody, x: bx, width: barW, centerY: cy, half: bodyHalf)
            } else if bx + barW / 2 <= playX {
                addBar(&peakPlayed, x: bx, width: barW, centerY: cy, half: peakHalf)
                addBar(&bodyPlayed, x: bx, width: barW, centerY: cy, half: bodyHalf)
            } else {
                addBar(&peakIdle, x: bx, width: barW, centerY: cy, half: peakHalf)
                addBar(&bodyIdle, x: bx, width: barW, centerY: cy, half: bodyHalf)
            }
        }

        ctx.fill(ghostPeak, with: .color(.white.opacity(0.08)))
        ctx.fill(ghostBody, with: .color(.white.opacity(0.18)))
        ctx.fill(peakIdle, with: .color(.white.opacity(0.24)))
        ctx.fill(peakPlayed, with: .color(.white.opacity(0.40)))
        ctx.fill(bodyIdle, with: .color(.white.opacity(0.62)))
        ctx.fill(bodyPlayed, with: .color(.white.opacity(0.95)))
    }

    /// Bar rects share one `Path` per layer so a whole waveform is a handful of
    /// fills rather than hundreds — the track redraws on every playhead tick.
    private func addBar(_ path: inout Path, x: CGFloat, width: CGFloat,
                        centerY: CGFloat, half: CGFloat) {
        let r = CGRect(x: x, y: centerY - half, width: width, height: half * 2)
        path.addRoundedRect(in: r, cornerSize: CGSize(width: min(width / 2, half),
                                                      height: min(width / 2, half)))
    }

    /// dBFS → 0…1 bar height, on the Audio track's scale.
    private func normalized(_ db: Double) -> CGFloat {
        guard db > displayFloorDB else { return 0 }
        return CGFloat(min(1, (db - displayFloorDB) / -displayFloorDB))
    }

    // MARK: Live take

    /// The take being recorded right now: a red pill growing with the
    /// playhead across every lane, its glow and trailing meter following the
    /// microphone level. Purely visual — the track takes no input meanwhile.
    private func livePill(_ live: LiveTakeOverlay, trackWidth W: CGFloat, outDur: Double,
                          layout L: TimelineLaneLayout) -> some View {
        let x0 = TimelineLayout.xPos(outputT: min(live.start, live.end), outputDuration: outDur, width: W)
        let x1 = TimelineLayout.xPos(outputT: max(live.start, live.end), outputDuration: outDur, width: W)
        let width = max(10, x1 - x0)
        let height = max(12, L.trackHeight - TimelineLaneLayout.verticalPadding * 2)
        let level = CGFloat(min(1, max(0, live.level)))
        let red = Self.recordingColor
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)

        return ZStack(alignment: .leading) {
            shape
                .fill(LinearGradient(colors: [red, red.opacity(0.84)], startPoint: .top, endPoint: .bottom))
                .overlay(shape.stroke(Color.white.opacity(0.85), lineWidth: 1.5))
                .shadow(color: red.opacity(0.35 + 0.55 * Double(level)), radius: 2 + 8 * level)

            if width >= 18 {
                HStack(spacing: 4) {
                    Circle().fill(.white).frame(width: 6, height: 6)
                    if width > 46 {
                        Text("REC").font(.caption2.weight(.bold)).tracking(0.6).lineLimit(1)
                    }
                }
                .foregroundStyle(.white)
                .padding(.leading, 8)
            }

            // The growing edge doubles as an input meter.
            if width >= 26 {
                HStack {
                    Spacer(minLength: 0)
                    Capsule()
                        .fill(.white.opacity(0.9))
                        .frame(width: 3, height: max(3, (height - 10) * level))
                        .padding(.trailing, 5)
                }
            }
        }
        .frame(width: width, height: height)
        .offset(x: x0, y: TimelineLaneLayout.verticalPadding)
        .allowsHitTesting(false)
    }

    // MARK: Gesture

    /// The pill under a point — matched by LANE first, so overlapping sections
    /// each have somewhere they alone can be clicked.
    private func hitSegment(atX px: CGFloat, y: CGFloat, x: (Double) -> CGFloat,
                            trackWidth W: CGFloat, layout L: TimelineLaneLayout) -> VoiceoverSegment? {
        let lane = L.laneIndex(atY: y)
        return segments.first { seg in
            guard L.lane(of: seg.id) == lane, isVisible(seg) else { return false }
            let (left, width) = pillFrame(seg, x: x, trackWidth: W)
            return px >= left && px <= left + width
        }
    }

    /// Output times an edge snaps to: the playhead, both ends of the timeline
    /// and the edges of every other section — so a re-recorded take can butt
    /// exactly against a mute without a sliver of the old narration leaking
    /// through between them.
    private func snapTargets(excluding id: UUID) -> [Double] {
        var targets = [currentTime, 0, mapping.outputDuration]
        for seg in segments where seg.id != id && isVisible(seg) {
            targets.append(mapping.output(forSource: seg.start))
            targets.append(mapping.output(forSource: seg.end))
        }
        return targets
    }

    private func trackGesture(x: @escaping (Double) -> CGFloat,
                              px2out: @escaping (CGFloat) -> Double,
                              srcAt: @escaping (CGFloat) -> Double,
                              trackWidth W: CGFloat,
                              layout L: TimelineLaneLayout) -> some Gesture {
        let srcDur = mapping.sourceDuration
        let outDur = mapping.outputDuration
        return DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard isInteractive else { return }
                if mode == nil {
                    mode = classify(startX: value.startLocation.x, startY: value.startLocation.y,
                                    x: x, trackWidth: W, layout: L)
                }
                guard let mode else { return }
                // Keep a click a click: nothing changes until the pointer has
                // travelled `dragThreshold`. Once an edit HAS begun, coming back
                // inside that distance puts the section back exactly where it
                // was — a drag out and back is a "never mind", not a nudge of
                // whatever the last tick outside happened to be.
                guard abs(value.translation.width) > dragThreshold else {
                    if didBegin, let base = snapshot, let id = mode.segmentID { restore(id, to: base) }
                    return
                }
                // Drags run in OUTPUT space (what the user sees), then convert
                // back to source time, where the take's own limits apply.
                let snapTol = px2out(8)
                switch mode {
                case .scrub:
                    if selectedID != nil { selectedID = nil }
                    onSeek(min(max(0, px2out(value.location.x)), outDur), false)
                case .move(let id):
                    guard let base = snapshot else { break }
                    beginIfNeeded(select: id)
                    // nil = it would land off the timeline (in a trimmed head
                    // or tail): leave it where the last tick put it.
                    guard let moved = VoiceoverTrackEdit.dragMove(
                        base, by: px2out(value.translation.width),
                        snapTargets: snapTargets(excluding: id), snapTolerance: snapTol,
                        mapping: mapping) else { break }
                    update(id) { $0.start = moved.start; $0.end = moved.end }
                case .resizeStart(let id):
                    guard let base = snapshot else { break }
                    beginIfNeeded(select: id)
                    var vOut = mapping.output(forSource: base.start) + px2out(value.translation.width)
                    if let s = VoiceoverTrackEdit.nearest(to: vOut, among: snapTargets(excluding: id),
                                                          within: snapTol) { vOut = s }
                    let v = VoiceoverTrackEdit.sourceStart(forOutput: vOut, map: mapping.map)
                    let trimmed = VoiceoverTrackEdit.resizedStart(base, to: v)
                    update(id) { $0.start = trimmed.start; $0.fileOffset = trimmed.fileOffset }
                case .resizeEnd(let id):
                    guard let base = snapshot else { break }
                    beginIfNeeded(select: id)
                    var vOut = mapping.output(forSource: base.end) + px2out(value.translation.width)
                    if let s = VoiceoverTrackEdit.nearest(to: vOut, among: snapTargets(excluding: id),
                                                          within: snapTol) { vOut = s }
                    let v = mapping.source(forOutput: min(max(0, vOut), outDur))
                    let trimmed = VoiceoverTrackEdit.resizedEnd(base, to: v, sourceDuration: srcDur)
                    update(id) { $0.end = trimmed.end }
                }
            }
            .onEnded { value in
                guard isInteractive else { abandonGesture(); return }
                if didBegin {
                    // An edit began, so it ends with a commit — even one dragged
                    // back to where it started. `onBeginEdit` opened an undo step
                    // and the binding may have changed; skipping the commit would
                    // leave the preview's audio and the saved edit behind what
                    // the track shows.
                    onCommit()
                } else if abs(value.translation.width) > dragThreshold {
                    if case .scrub = (mode ?? .scrub) {
                        onSeek(min(max(0, px2out(value.location.x)), mapping.outputDuration), true)
                    }
                } else if let seg = hitSegment(atX: value.location.x, y: value.location.y,
                                               x: x, trackWidth: W, layout: L) {
                    selectedID = seg.id
                    // Seek to where the pill was clicked — with audio, that
                    // is where you want to listen from — kept inside it.
                    let inside = min(max(seg.start, srcAt(value.location.x)),
                                     max(seg.start, seg.end - 0.01))
                    onSeek(mapping.output(forSource: inside), true)
                } else {
                    selectedID = nil
                    onSeek(min(max(0, px2out(value.location.x)), mapping.outputDuration), true)
                }
                mode = nil; snapshot = nil; didBegin = false
            }
    }

    /// Decide what a drag/tap starting at a point acts on.
    private func classify(startX: CGFloat, startY: CGFloat, x: (Double) -> CGFloat,
                          trackWidth W: CGFloat, layout L: TimelineLaneLayout) -> Mode {
        // Edge grabs only count on the selected section, in its own lane, so a
        // pill sitting above or below can't steal the drag. Measured against
        // the pill as drawn, and the NEARER edge wins — on a short pill both
        // lie within reach, and its end handle must still be reachable.
        if let id = selectedID, let seg = segments.first(where: { $0.id == id }), isVisible(seg),
           L.lane(of: id) == L.laneIndex(atY: startY) {
            let (left, width) = pillFrame(seg, x: x, trackWidth: W)
            let toStart = abs(startX - left), toEnd = abs(startX - (left + width))
            if min(toStart, toEnd) <= edgeGrab {
                snapshot = seg
                return toEnd < toStart ? .resizeEnd(id) : .resizeStart(id)
            }
        }
        if let seg = hitSegment(atX: startX, y: startY, x: x, trackWidth: W, layout: L) {
            snapshot = seg; return .move(seg.id)
        }
        return .scrub
    }

    /// Recording started mid-drag: whatever the drag already changed is kept
    /// and committed (its undo step was opened), and the gesture forgets itself
    /// so the next one after recording starts clean.
    private func abandonGesture() {
        if didBegin { onCommit() }
        mode = nil; snapshot = nil; didBegin = false
    }

    private func beginIfNeeded(select id: UUID) {
        if selectedID != id { selectedID = id }
        if !didBegin { didBegin = true; onBeginEdit() }
    }

    private func update(_ id: UUID, _ mutate: (inout VoiceoverSegment) -> Void) {
        guard let i = segments.firstIndex(where: { $0.id == id }) else { return }
        mutate(&segments[i])
    }

    /// Puts the fields a drag edits back to `base` — written only when they
    /// differ, so holding still inside the dead zone doesn't republish the
    /// model on every tick.
    private func restore(_ id: UUID, to base: VoiceoverSegment) {
        guard let i = segments.firstIndex(where: { $0.id == id }) else { return }
        let seg = segments[i]
        guard seg.start != base.start || seg.end != base.end || seg.fileOffset != base.fileOffset else { return }
        update(id) { $0.start = base.start; $0.end = base.end; $0.fileOffset = base.fileOffset }
    }
}
