import SwiftUI

/// The Voiceover row, directly under the Audio track it edits: the punch-in
/// tools in the header, the takes and muted sections in the track.
///
/// Observes the voiceover controller itself (not only the model), so the
/// meter and the live take redraw at the controller's pace.
struct VoiceoverTrackBar: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var voice: VoiceoverController

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 8) {
                Label("Voiceover", systemImage: "mic")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                if voice.isBusy {
                    recordingControls
                } else {
                    idleControls
                }
            }
            .frame(height: EditorView.trackHeaderHeight)
            VoiceoverTimelineView(
                segments: $model.settings.voiceovers,
                selectedID: $model.selectedVoiceID,
                mapping: model.timelineMapping,
                currentTime: model.currentTime,
                envelopes: voice.envelopes,
                missingFiles: voice.missingFiles,
                liveTake: liveTake,
                isInteractive: !voice.isBusy,
                onSeek: { t, precise in model.seek(to: t, precise: precise) },
                onCommit: { model.persistEdit() },
                onBeginEdit: { model.beginTimelineEdit() },
                menuFor: { id in AnyView(menu(for: id)) })
        }
    }

    private var liveTake: LiveTakeOverlay? {
        guard case .recording(let start, _) = voice.phase else { return nil }
        return LiveTakeOverlay(start: start, end: max(start, model.currentTime), level: voice.inputLevel)
    }

    // MARK: Header

    @ViewBuilder
    private var idleControls: some View {
        if let sel = model.selectedVoice {
            if sel.hasAudio {
                Image(systemName: "speaker.wave.2.fill")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Slider(value: Binding(
                    get: { model.selectedVoice?.volume ?? 1 },
                    set: { v in model.updateVoice(sel.id) { $0.volume = v } }),
                       in: VoiceoverSegment.volumeRange,
                       onEditingChanged: { editing in
                           if editing { model.beginTimelineEdit() } else { model.persistEdit() }
                       })
                    .frame(width: 80)
                    .controlSize(.small)
                    .help("Voiceover volume")
                originalAudioMenu(for: sel)
            }
            Button {
                voice.startRecording()
            } label: {
                Label(sel.hasAudio ? "Re-record" : "Record Here", systemImage: "mic.fill")
            }
            .controlSize(.small)
            .disabled(model.isExporting)
            .help(sel.hasAudio
                  ? "Record this section again — the new take replaces this one"
                  : "Record new narration over exactly this section")
            Button(role: .destructive) {
                model.deleteSelectedVoice()
            } label: {
                Image(systemName: "trash")
            }
            .controlSize(.small)
            .help("Delete (⌫) — the original audio comes back")
        } else {
            Button {
                voice.startRecording()
            } label: {
                Label("Record Voiceover", systemImage: "mic.fill")
            }
            .controlSize(.small)
            .disabled(model.isExporting || model.outputDuration < 0.5)
            .help("Re-record the narration from the playhead: the video plays while you speak — Space to finish, Esc to cancel. The original audio there is replaced.")
        }
        Menu {
            Button {
                model.addMuteAtPlayhead()
            } label: {
                Label("Mute a Section", systemImage: "speaker.slash")
            }
            Button {
                voice.importAudioFile()
            } label: {
                Label("Import Audio File…", systemImage: "square.and.arrow.down")
            }
        } label: {
            Label("Add", systemImage: "plus")
        }
        .menuStyle(.button)
        .controlSize(.small)
        .disabled(model.sourceDuration < 0.5 || model.isExporting)
        .help("Mute a stretch of the original audio, or place an audio file at the playhead")
    }

    private func originalAudioMenu(for sel: VoiceoverSegment) -> some View {
        Menu {
            ForEach(OriginalAudioLevel.allCases) { level in
                Button {
                    model.setVoiceOriginalVolume(id: sel.id, level.volume)
                } label: {
                    if level.matches(sel.effectiveOriginalVolume) {
                        Label(level.label, systemImage: "checkmark")
                    } else {
                        Text(level.label)
                    }
                }
            }
        } label: {
            let current = OriginalAudioLevel.closest(to: sel.effectiveOriginalVolume)
            Label("Original: \(current.label)", systemImage: current.icon)
        }
        .menuStyle(.button)
        .controlSize(.small)
        .help("What happens to the recording’s own audio under this take")
    }

    @ViewBuilder
    private var recordingControls: some View {
        switch voice.phase {
        case .recording:
            VoiceLevelMeter(level: voice.inputLevel)
                .frame(width: 64, height: 6)
                .help("Microphone level")
            Button {
                voice.finishRecording()
            } label: {
                Label("Finish", systemImage: "stop.fill")
            }
            .controlSize(.small)
            .help("Keep this take (Space)")
            Button("Cancel") { voice.cancelRecording() }
                .controlSize(.small)
                .help("Throw this take away (Esc)")
        case .preparing, .countdown:
            Button("Cancel") { voice.cancelRecording() }
                .controlSize(.small)
                .help("Esc")
        case .finishing:
            ProgressView().controlSize(.small)
        case .idle:
            EmptyView()
        }
    }

    @ViewBuilder
    private func menu(for id: UUID) -> some View {
        let seg = model.settings.voiceovers.first { $0.id == id }
        Button(seg?.hasAudio == true ? "Re-record" : "Record Here") {
            model.selectedVoiceID = id
            voice.startRecording()
        }
        if let seg, seg.hasAudio {
            Menu("Original Audio") {
                ForEach(OriginalAudioLevel.allCases) { level in
                    Button(level.label) { model.setVoiceOriginalVolume(id: id, level.volume) }
                }
            }
        }
        Divider()
        Button(seg?.hasAudio == true ? "Delete Voiceover" : "Unmute", role: .destructive) {
            model.deleteVoice(id: id)
        }
    }
}

/// The three ways the recording's own audio can sit under a take.
enum OriginalAudioLevel: CaseIterable, Identifiable {
    case muted, lowered, full

    var id: Self { self }
    var volume: Double {
        switch self {
        case .muted:   return 0
        case .lowered: return 0.25
        case .full:    return 1
        }
    }
    var label: String {
        switch self {
        case .muted:   return "Muted"
        case .lowered: return "Lowered"
        case .full:    return "Full"
        }
    }
    var icon: String {
        switch self {
        case .muted:   return "speaker.slash"
        case .lowered: return "speaker.wave.1"
        case .full:    return "speaker.wave.3"
        }
    }
    func matches(_ v: Double) -> Bool { abs(v - volume) < 0.01 }
    static func closest(to v: Double) -> OriginalAudioLevel {
        allCases.min { abs($0.volume - v) < abs($1.volume - v) } ?? .muted
    }
}

/// Microphone level as a slim bar: green while healthy, amber near the top,
/// red when the take is clipping.
struct VoiceLevelMeter: View {
    let level: Float

    var body: some View {
        GeometryReader { geo in
            let v = CGFloat(min(1, max(0, level)))
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.12))
                Capsule()
                    .fill(v > 0.95 ? Color.red : v > 0.7 ? Color.orange : Color.green)
                    .frame(width: max(2, geo.size.width * v))
            }
        }
        .animation(.linear(duration: 0.08), value: level)
    }
}

/// Drawn over the preview while a voiceover is being recorded: the countdown,
/// then a REC badge with the elapsed time and the two keys that end it — and
/// the outcome afterwards, right where the user is looking.
struct VoiceoverRecordingOverlay: View {
    @ObservedObject var voice: VoiceoverController
    let currentTime: Double

    @State private var pulse = false

    var body: some View {
        ZStack {
            switch voice.phase {
            case .countdown(let n):
                VStack(spacing: 10) {
                    Text("\(n)")
                        .font(.system(size: 64, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .frame(width: 120, height: 120)
                        .background(.black.opacity(0.55), in: Circle())
                        .overlay(Circle().strokeBorder(.white.opacity(0.35), lineWidth: 2))
                        .contentTransition(.numericText(countsDown: true))
                        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: n)
                    Text("Get ready — the video starts after the countdown")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(.black.opacity(0.55), in: Capsule())
                }
            case .recording(let start, let end):
                VStack {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(.red)
                            .frame(width: 10, height: 10)
                            .opacity(pulse ? 0.35 : 1)
                            .animation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true), value: pulse)
                            .onAppear { pulse = true }
                            .onDisappear { pulse = false }
                        Text("Recording voiceover")
                            .font(.callout.weight(.semibold))
                        Text(clock(max(0, currentTime - start)))
                            .font(.system(.callout, design: .monospaced))
                        if let end {
                            Text("of \(clock(max(0, end - start)))")
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.75))
                        }
                        VoiceLevelMeter(level: voice.inputLevel)
                            .frame(width: 54, height: 5)
                        Text("Space to finish · Esc to cancel")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.75))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(.black.opacity(0.62), in: Capsule())
                    .overlay(Capsule().strokeBorder(.red.opacity(0.6), lineWidth: 1))
                    .padding(12)
                    Spacer()
                }
            case .preparing:
                badge("Starting the microphone…", spinner: true)
            case .finishing:
                badge("Saving the take…", spinner: true)
            case .idle:
                if let notice = voice.notice {
                    VStack {
                        Spacer()
                        badge(notice, spinner: false)
                            .padding(.bottom, 16)
                    }
                    .transition(.opacity)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .animation(.easeOut(duration: 0.2), value: voice.notice)
    }

    private func badge(_ text: String, spinner: Bool) -> some View {
        HStack(spacing: 8) {
            if spinner { ProgressView().controlSize(.small) }
            Text(text).font(.callout.weight(.medium))
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(.ultraThinMaterial, in: Capsule())
    }

    /// mm:ss, like the transport row right under the stage.
    private func clock(_ t: Double) -> String {
        let s = Int(t.rounded(.down))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}
