import SwiftUI

/// Where the editor's audio analysis stands for the open recording. Drives
/// both the waveform row's empty states and whether Remove Silence is offered.
enum AudioTrackState: Equatable {
    case analyzing(Double)      // 0…1
    case ready
    case silent                 // has an audio track, but nothing audible in it
    case noAudio                // no audio track at all
    case failed
}

/// A stretch of the OUTPUT where the recording's own audio is replaced or
/// lowered by a voiceover — drawn veiled on the Audio track, so the waveform
/// keeps telling the truth about what you'll hear: the narration you
/// re-recorded or muted is visibly no longer part of the mix.
///
/// Output time, not source time, on purpose: build these from the
/// composition's own plan, `VoiceoverPlanner.ducks(for:clips:sourceDuration:)`,
/// one span per duck. The mix merges neighbouring sections in OUTPUT time —
/// two sections separated only by a cut touch there and play at the lower of
/// their levels — so a veil derived independently from source-time segments
/// would misreport the level over whole sections. One plan, drawn as it is
/// played. (The fields are named `output…` so a source-time value can't be
/// passed in by mistake.)
struct ReplacedAudioSpan: Equatable {
    /// Output seconds.
    var outputStart: Double
    var outputEnd: Double
    /// What remains of the original there, 0…1: 0 = replaced outright (a take
    /// or a plain mute), 1 = untouched.
    var level: Double
}

/// Fine 45° lines filling a rect: the editor's texture for "this isn't the
/// recording's own sound any more" — the replaced stretches on the Audio track
/// and the plain-mute pills on the Voiceover track.
///
/// The lines are phase-locked to the x origin rather than to the rect, so two
/// hatched rects side by side continue one pattern instead of meeting at a
/// visible kink.
struct DiagonalHatch: Shape {
    /// Horizontal distance between neighbouring lines.
    var spacing: CGFloat = 6

    func path(in rect: CGRect) -> Path {
        var p = Path()
        guard rect.width > 0, rect.height > 0 else { return p }
        let step = max(2, spacing)
        var x = (floor((rect.minX - rect.height) / step)) * step
        while x <= rect.maxX {
            p.move(to: CGPoint(x: x, y: rect.maxY))
            p.addLine(to: CGPoint(x: x + rect.height, y: rect.minY))
            x += step
        }
        return p
    }
}

/// The combined audio track: one waveform row under the clips bar showing where
/// the sound is and how much of it there is.
///
/// It draws on the same ripple (output-time) geometry as the clips bar — via
/// `TimelineLayout`, block for block, seam for seam — so a peak in the waveform
/// sits exactly under the frame that made it, cuts included. Every audio track
/// of the recording (system audio + microphone) is already mixed into one
/// envelope upstream, hence a single row rather than a lane per input.
///
/// Each bar is drawn twice: a translucent PEAK outline over a solid RMS body.
/// The body is what silence detection thresholds against, so when the Remove
/// Silence panel draws its threshold line, "everything below this line goes"
/// is literally what you see.
struct AudioTimelineView: View {
    let clips: [KeptRange]
    let mapping: TimelineMapping
    let currentTime: Double                 // output seconds
    let envelope: AudioEnvelope?
    let state: AudioTrackState
    /// Source-time stretches a pending Remove Silence would delete, previewed
    /// live on the track while the panel is open.
    var pendingCuts: [SilenceSpan] = []
    /// Silence threshold (dBFS) to draw as a guide, while the panel is open.
    var thresholdDB: Double?
    /// Output-time stretches a voiceover replaces or lowers — the
    /// composition's ducks (see `ReplacedAudioSpan`) — veiled over the waveform.
    var replacedSpans: [ReplacedAudioSpan] = []
    let onSeek: (Double, Bool) -> Void      // (outputTime, precise)

    @Environment(\.colorScheme) private var scheme

    private let trackHeight: CGFloat = 42
    /// Everything quieter than this reads as "nothing" on the row. Bar height
    /// is a dB scale, not a linear one, so a quiet recording still shows shape.
    private let displayFloorDB: Double = -58

    // MARK: Palette

    /// Audio gets its own identity colour — the accent stays the language of
    /// *selection* across the editor, and a waveform is never "selected".
    private var wave: Color {
        scheme == .dark ? Color(red: 0.35, green: 0.84, blue: 0.71)
                        : Color(red: 0.09, green: 0.55, blue: 0.46)
    }
    private var blockFill: Color { Color.primary.opacity(scheme == .dark ? 0.10 : 0.07) }
    private var centerLine: Color { Color.primary.opacity(0.18) }
    private var cutTint: Color { Color(red: 0.93, green: 0.31, blue: 0.31) }

    var body: some View {
        GeometryReader { geo in
            let W = geo.size.width
            ZStack(alignment: .leading) {
                Canvas(opaque: false) { ctx, size in
                    draw(&ctx, size: size)
                }
                .frame(width: W, height: trackHeight)

                overlayMessage

                Rectangle()
                    .fill(.white)
                    .frame(width: 2.5, height: trackHeight)
                    .shadow(color: .black.opacity(0.5), radius: 1)
                    .offset(x: TimelineLayout.xPos(outputT: currentTime,
                                                   outputDuration: mapping.outputDuration,
                                                   width: W) - 1.25)
                    .allowsHitTesting(false)
            }
            .frame(width: W, height: trackHeight)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        onSeek(TimelineLayout.outputT(atX: v.location.x,
                                                      outputDuration: mapping.outputDuration,
                                                      width: W), false)
                    }
                    .onEnded { v in
                        onSeek(TimelineLayout.outputT(atX: v.location.x,
                                                      outputDuration: mapping.outputDuration,
                                                      width: W), true)
                    })
        }
        .frame(height: trackHeight)
    }

    // MARK: States

    @ViewBuilder
    private var overlayMessage: some View {
        switch state {
        case .analyzing(let p):
            HStack(spacing: 7) {
                ProgressView().controlSize(.small)
                Text(p > 0.02 ? "Reading audio… \(Int(p * 100))%" : "Reading audio…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(.ultraThinMaterial, in: Capsule())
            .frame(maxWidth: .infinity, alignment: .center)
            .allowsHitTesting(false)
        case .noAudio:
            caption("No audio in this recording")
        case .silent:
            caption("This recording’s audio is silent")
        case .failed:
            caption("Audio couldn’t be read")
        case .ready:
            EmptyView()
        }
    }

    private func caption(_ s: String) -> some View {
        Text(s)
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .center)
            .allowsHitTesting(false)
    }

    // MARK: Drawing

    private func draw(_ ctx: inout GraphicsContext, size: CGSize) {
        let W = size.width, H = size.height
        guard W > 1 else { return }
        let outDur = max(0.1, mapping.outputDuration)
        let blocks = TimelineLayout.blocks(clips: clips, outputDuration: outDur, width: W)
        let playX = TimelineLayout.xPos(outputT: currentTime, outputDuration: outDur, width: W)

        for blk in blocks {
            let rect = CGRect(x: blk.visibleX, y: 0, width: blk.visibleWidth, height: H)
            let shape = Path(roundedRect: rect, cornerRadius: 7, style: .continuous)
            ctx.fill(shape, with: .color(blockFill))

            var inner = ctx
            inner.clip(to: shape)
            inner.fill(Path(CGRect(x: rect.minX, y: H / 2 - 0.5, width: rect.width, height: 1)),
                       with: .color(centerLine))
            if let envelope, state == .ready || state == .silent {
                drawWaveform(&inner, in: rect, clip: blk.clip, envelope: envelope, playX: playX)
            }
        }

        if !replacedSpans.isEmpty {
            drawReplacedSpans(&ctx, blocks: blocks, size: size, outputDuration: outDur)
        }

        // Pending Remove Silence preview: what would go, drawn where it is.
        if !pendingCuts.isEmpty {
            for cut in pendingCuts {
                let x0 = TimelineLayout.xPos(outputT: mapping.output(forSource: cut.start),
                                             outputDuration: outDur, width: W)
                let x1 = TimelineLayout.xPos(outputT: mapping.output(forSource: cut.end),
                                             outputDuration: outDur, width: W)
                let w = max(1.5, x1 - x0)
                let r = Path(roundedRect: CGRect(x: x0, y: 1, width: w, height: H - 2),
                             cornerRadius: min(3, w / 2), style: .continuous)
                ctx.fill(r, with: .color(cutTint.opacity(0.34)))
                ctx.stroke(r, with: .color(cutTint.opacity(0.85)), lineWidth: 1)
            }
        }

        // Threshold guide — the line the waveform body is measured against.
        if let thresholdDB {
            let half = normalized(thresholdDB) * (H - 9) / 2
            let style = StrokeStyle(lineWidth: 1, dash: [3, 3])
            for y in [H / 2 - half, H / 2 + half] {
                var p = Path()
                p.move(to: CGPoint(x: 0, y: y))
                p.addLine(to: CGPoint(x: W, y: y))
                ctx.stroke(p, with: .color(Color.orange.opacity(0.85)), style: style)
            }
        }
    }

    private func drawWaveform(_ ctx: inout GraphicsContext, in rect: CGRect,
                              clip: KeptRange, envelope: AudioEnvelope, playX: CGFloat) {
        let H = rect.height
        let maxHalf = (H - 9) / 2
        let pitch: CGFloat = 3.5
        let bars = max(1, Int(rect.width / pitch))
        let slot = rect.width / CGFloat(bars)
        let barW = max(1.2, slot - 1.4)
        let span = max(0.001, clip.duration)

        // Sped-up clips are exported silent (pitch-shifted audio would sound
        // wrong), so their waveform is shown as a ghost — the sound is still in
        // the source, it just won't be in the output.
        let muted = clip.effectiveSpeed != 1.0
        let dim: Double = muted ? 0.22 : 1

        var peakPlayed = Path(), peakIdle = Path(), bodyPlayed = Path(), bodyIdle = Path()
        for i in 0..<bars {
            let f0 = Double(i) / Double(bars)
            let t0 = clip.start + f0 * span
            let t1 = clip.start + Double(i + 1) / Double(bars) * span
            let level = envelope.levels(from: t0, to: t1)
            let x = rect.minX + CGFloat(f0) * rect.width + (slot - barW) / 2
            let peakHalf = max(0.6, normalized(level.peak) * maxHalf)
            let bodyHalf = max(0.6, normalized(level.rms) * maxHalf)
            if x + barW / 2 <= playX {
                addBar(&peakPlayed, x: x, width: barW, centerY: H / 2, half: peakHalf)
                addBar(&bodyPlayed, x: x, width: barW, centerY: H / 2, half: bodyHalf)
            } else {
                addBar(&peakIdle, x: x, width: barW, centerY: H / 2, half: peakHalf)
                addBar(&bodyIdle, x: x, width: barW, centerY: H / 2, half: bodyHalf)
            }
        }

        ctx.fill(peakIdle, with: .color(wave.opacity(0.22 * dim)))
        ctx.fill(peakPlayed, with: .color(wave.opacity(0.40 * dim)))
        ctx.fill(bodyIdle, with: .color(wave.opacity(0.52 * dim)))
        ctx.fill(bodyPlayed, with: .color(wave.opacity(1.0 * dim)))

        if muted, rect.width > 74 {
            ctx.draw(Text("silent · \(speedLabel(clip.effectiveSpeed))")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary),
                     at: CGPoint(x: rect.midX, y: H / 2), anchor: .center)
        }
    }

    /// Veils the stretches a voiceover takes over. The veil thickens as the
    /// original's remaining level falls — a take mixed at 25 % reads as
    /// "dimmed", a replaced one as "gone" — and the fine hatching says why
    /// even where the waveform underneath was quiet anyway. Clipped to the clip
    /// blocks, so the seams between clips stay visible through it. Sped-up
    /// clips are left alone: they are silent in the output already, so there
    /// is nothing there to replace, and their "silent · 2×" label stays legible.
    private func drawReplacedSpans(_ ctx: inout GraphicsContext, blocks: [TimelineBlock],
                                   size: CGSize, outputDuration outDur: Double) {
        let W = size.width, H = size.height
        var cards = Path()
        for blk in blocks where blk.clip.effectiveSpeed == 1.0 {
            cards.addRoundedRect(in: CGRect(x: blk.visibleX, y: 0, width: blk.visibleWidth, height: H),
                                 cornerSize: CGSize(width: 7, height: 7), style: .continuous)
        }
        var veiled = ctx
        veiled.clip(to: cards)

        let dark = scheme == .dark
        let veil = dark ? Color.black : Color.white
        let ink = dark ? Color.white : Color.black
        // Veil opacity at an untouched level, and how much it thickens by "gone".
        let (veilFloor, veilRise) = dark ? (0.22, 0.40) : (0.32, 0.42)
        for span in replacedSpans {
            let x0 = TimelineLayout.xPos(outputT: min(span.outputStart, span.outputEnd),
                                         outputDuration: outDur, width: W)
            let x1 = TimelineLayout.xPos(outputT: max(span.outputStart, span.outputEnd),
                                         outputDuration: outDur, width: W)
            guard x1 > x0 else { continue }
            // A hairline at least, like a pending cut: a muted cough on a long
            // video is narrower than a point, yet it is still out of the mix.
            let rect = CGRect(x: x0, y: 0, width: max(1.5, x1 - x0), height: H)
            let gone = 1 - min(1, max(0, span.level))

            veiled.fill(Path(rect), with: .color(veil.opacity(veilFloor + veilRise * gone)))
            var hatch = veiled
            hatch.clip(to: Path(rect))
            hatch.stroke(DiagonalHatch(spacing: 5).path(in: rect),
                         with: .color(ink.opacity(0.07 + 0.13 * gone)), lineWidth: 1)
            // Crisp edges, so where the replacement starts and stops can be
            // read against the waveform to the frame.
            let edge = ink.opacity(0.30)
            veiled.fill(Path(CGRect(x: rect.minX, y: 0, width: 1, height: H)), with: .color(edge))
            veiled.fill(Path(CGRect(x: rect.maxX - 1, y: 0, width: 1, height: H)), with: .color(edge))
        }
    }

    /// Bar rects share one `Path` per layer so the whole waveform is four fills
    /// rather than hundreds — this row redraws on every playhead tick.
    private func addBar(_ path: inout Path, x: CGFloat, width: CGFloat,
                        centerY: CGFloat, half: CGFloat) {
        let r = CGRect(x: x, y: centerY - half, width: width, height: half * 2)
        path.addRoundedRect(in: r, cornerSize: CGSize(width: min(width / 2, half),
                                                      height: min(width / 2, half)))
    }

    /// dBFS → 0…1 bar height. A dB scale (not a linear one) keeps a quietly
    /// recorded voice visible instead of a flat line, and makes the threshold
    /// guide land where the eye expects it.
    private func normalized(_ db: Double) -> CGFloat {
        guard db > displayFloorDB else { return 0 }
        return CGFloat(min(1, (db - displayFloorDB) / -displayFloorDB))
    }

    private func speedLabel(_ s: Double) -> String {
        s.truncatingRemainder(dividingBy: 1) == 0 ? "\(Int(s))×" : String(format: "%.1f×", s)
    }
}

/// The full-recording waveform used inside the Remove Silence panel: no clip
/// blocks, no playhead — just the whole source with the pending cuts marked, so
/// the panel explains itself even when it covers the track behind it.
struct MiniWaveformStrip: View {
    let envelope: AudioEnvelope?
    let cuts: [SilenceSpan]
    let thresholdDB: Double
    let duration: Double

    @Environment(\.colorScheme) private var scheme
    private let displayFloorDB: Double = -58

    private var wave: Color {
        scheme == .dark ? Color(red: 0.35, green: 0.84, blue: 0.71)
                        : Color(red: 0.09, green: 0.55, blue: 0.46)
    }

    var body: some View {
        Canvas(opaque: false) { ctx, size in
            let W = size.width, H = size.height
            let shape = Path(roundedRect: CGRect(origin: .zero, size: size),
                             cornerRadius: 8, style: .continuous)
            ctx.fill(shape, with: .color(Color.primary.opacity(scheme == .dark ? 0.10 : 0.07)))
            guard let envelope, W > 1, duration > 0.01 else { return }
            var inner = ctx
            inner.clip(to: shape)

            let maxHalf = (H - 10) / 2
            let pitch: CGFloat = 3.0
            let bars = max(1, Int(W / pitch))
            let slot = W / CGFloat(bars)
            let barW = max(1.0, slot - 1.2)
            var body = Path()
            var peak = Path()
            for i in 0..<bars {
                let t0 = Double(i) / Double(bars) * duration
                let t1 = Double(i + 1) / Double(bars) * duration
                let level = envelope.levels(from: t0, to: t1)
                let x = CGFloat(i) * slot + (slot - barW) / 2
                add(&peak, x: x, w: barW, cy: H / 2, half: max(0.6, norm(level.peak) * maxHalf))
                add(&body, x: x, w: barW, cy: H / 2, half: max(0.6, norm(level.rms) * maxHalf))
            }
            inner.fill(peak, with: .color(wave.opacity(0.28)))
            inner.fill(body, with: .color(wave.opacity(0.9)))

            for cut in cuts {
                let x0 = CGFloat(cut.start / duration) * W
                let x1 = CGFloat(cut.end / duration) * W
                let w = max(1, x1 - x0)
                inner.fill(Path(CGRect(x: x0, y: 0, width: w, height: H)),
                           with: .color(Color(red: 0.93, green: 0.31, blue: 0.31).opacity(0.38)))
            }

            let half = norm(thresholdDB) * maxHalf
            let style = StrokeStyle(lineWidth: 1, dash: [3, 3])
            for y in [H / 2 - half, H / 2 + half] {
                var p = Path()
                p.move(to: CGPoint(x: 0, y: y))
                p.addLine(to: CGPoint(x: W, y: y))
                inner.stroke(p, with: .color(Color.orange.opacity(0.9)), style: style)
            }
        }
    }

    private func add(_ path: inout Path, x: CGFloat, w: CGFloat, cy: CGFloat, half: CGFloat) {
        path.addRoundedRect(in: CGRect(x: x, y: cy - half, width: w, height: half * 2),
                            cornerSize: CGSize(width: min(w / 2, half), height: min(w / 2, half)))
    }

    private func norm(_ db: Double) -> CGFloat {
        guard db > displayFloorDB else { return 0 }
        return CGFloat(min(1, (db - displayFloorDB) / -displayFloorDB))
    }
}
