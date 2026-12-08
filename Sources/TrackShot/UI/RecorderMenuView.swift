import SwiftUI

struct RecorderMenuView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var thumbs = ThumbnailStore.shared
    @ObservedObject private var teleprompter = AppState.shared.teleprompter

    @AppStorage("recordSystemAudio") private var recordSystemAudio = true
    @AppStorage("recordMicrophone") private var recordMicrophone = false
    @AppStorage("recordKeystrokes") private var recordKeystrokes = false
    @AppStorage("recordCamera") private var recordCamera = false
    @AppStorage("hideNotificationsWhileRecording") private var hideNotifications = true
    @AppStorage("hideMenuBarWhileRecording") private var hideMenuBar = true
    @AppStorage("countdownSeconds") private var countdownSeconds = 3
    @AppStorage("askCaptureTarget") private var askCaptureTarget = true
    @AppStorage("captureMode") private var captureMode = CaptureMode.fullScreen.rawValue

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if let icon = NSApp.applicationIconImage {
                    Image(nsImage: icon).resizable().frame(width: 20, height: 20)
                } else {
                    Image(systemName: "video.fill").foregroundStyle(.secondary)
                }
                Text("TrackShot")
                    .font(.headline)
                Spacer()
            }

            Divider()

            switch appState.capture.state {
            case .recording(let startedAt):
                recordingView(startedAt: startedAt)
            case .preparing:
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Preparing…")
                        .foregroundStyle(.secondary)
                }
            case .stopping:
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Finishing recording…")
                        .foregroundStyle(.secondary)
                }
            case .idle:
                idleView
            }

            if let error = appState.capture.lastError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                if appState.capture.permissionDenied {
                    HStack {
                        Button("Open System Settings") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        Button("Retry") {
                            Task { await appState.capture.refreshDisplays() }
                        }
                    }
                    .controlSize(.small)
                }
            }

            if !appState.sessions.isEmpty, !appState.capture.isRecording {
                Divider()
                HStack {
                    Text("Recent Recordings")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        NSWorkspace.shared.open(RecordingSession.libraryURL)
                    } label: {
                        Image(systemName: "folder")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Open recordings folder")
                }
                ForEach(appState.sessions.prefix(4)) { session in
                    recentRow(session)
                }
            }

            Divider()

            Button {
                teleprompter.toggle()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "text.alignleft")
                        .foregroundStyle(.secondary)
                        .frame(width: 16)
                    Text("Teleprompter")
                    Spacer()
                    if teleprompter.isVisible {
                        Image(systemName: "checkmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    Text("⌘⇧P")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
                .padding(.vertical, 3)
                .padding(.horizontal, 4)
            }
            .buttonStyle(.plain)
            .hoverHighlight(cornerRadius: 7)
            .help("Show a faint, scrollable script overlay that stays out of your recording")

            Divider()

            HStack {
                SettingsLink {
                    Label("Settings…", systemImage: "gearshape")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                Spacer()
                Button("Quit") {
                    NSApp.terminate(nil)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 300)
        .task {
            appState.openWindow = openWindow
            await appState.capture.refreshDisplays()
            appState.refreshSessions()
        }
    }

    @ViewBuilder
    private func recentRow(_ session: RecordingSession) -> some View {
        let item = thumbs.item(for: session)
        HStack(spacing: 8) {
            Button {
                appState.editingSession = session
                openWindow(id: "editor")
                NSApp.activate(ignoringOtherApps: true)
                dismiss()
            } label: {
                HStack(spacing: 8) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.primary.opacity(0.08))
                        if let img = item.image {
                            Image(nsImage: img)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                        } else {
                            Image(systemName: "film")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 52, height: 32)
                    .clipShape(RoundedRectangle(cornerRadius: 4))

                    VStack(alignment: .leading, spacing: 1) {
                        Text(session.title)
                            .font(.callout)
                            .lineLimit(1)
                        if let d = item.duration {
                            Text(durationString(d))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                }
            }
            .buttonStyle(.plain)

            Button {
                if appState.editingSession == session {
                    appState.editingSession = nil
                }
                // Move to Trash (recoverable) rather than deleting outright.
                NSWorkspace.shared.recycle([session.folderURL]) { _, _ in
                    Task { @MainActor in appState.refreshSessions() }
                }
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Move recording to Trash")
        }
        .padding(.vertical, 3)
        .padding(.horizontal, 4)
        .hoverHighlight(cornerRadius: 7)
    }

    @ViewBuilder
    private var idleView: some View {
        // What the record-time picker opens on. Choosing here is a shortcut,
        // not a commitment — the picker still lets you switch and adjust.
        if askCaptureTarget {
            Picker("", selection: $captureMode) {
                ForEach(CaptureMode.allCases) { mode in
                    Text(mode == .fullScreen ? "Screen" : mode.title).tag(mode.rawValue)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .help("Choose the recording area when you press record")
        } else if appState.capture.availableDisplays.count > 1 {
            // The picker is switched off, so the display has to be chosen here.
            Picker("Display", selection: Binding(
                get: { appState.capture.selectedDisplayID },
                // Route through selectDisplay so the choice is remembered
                // across launches.
                set: { if let id = $0 { appState.capture.selectDisplay(id) } }
            )) {
                ForEach(appState.capture.availableDisplays) { d in
                    Text(d.name).tag(Optional(d.id))
                }
            }
            .pickerStyle(.menu)
        }

        Toggle("System audio", isOn: $recordSystemAudio)
            .toggleStyle(.checkbox)
        if CaptureEngine.supportsMicrophoneCapture {
            Toggle("Microphone", isOn: $recordMicrophone)
                .toggleStyle(.checkbox)
        }
        Toggle("Show keystrokes", isOn: $recordKeystrokes)
            .toggleStyle(.checkbox)
            .onChange(of: recordKeystrokes) { _, on in
                if on { CaptureEngine.requestKeystrokeAccess() }
            }
        Toggle("Camera (webcam)", isOn: $recordCamera)
            .toggleStyle(.checkbox)
            .onChange(of: recordCamera) { _, on in
                if on { Task { _ = await CaptureEngine.requestCameraAccess() } }
            }
        Toggle("Hide notifications", isOn: $hideNotifications)
            .toggleStyle(.checkbox)
            .help("Keeps notification banners (and desktop widgets) out of the recording")
        Toggle("Hide menu bar", isOn: $hideMenuBar)
            .toggleStyle(.checkbox)
            .help("Full-screen recordings start below the menu bar, leaving its icons and clock out")
        Picker("Countdown", selection: $countdownSeconds) {
            Text("Off").tag(0)
            Text("3 s").tag(3)
            Text("5 s").tag(5)
            Text("10 s").tag(10)
        }
        .pickerStyle(.menu)

        // One button for every setup: it opens the record-time picker (where
        // the screen, window or area is chosen), or starts straight away when
        // the picker is switched off in Settings.
        Button {
            dismiss()
            Task { await appState.startRecording(mode: CaptureMode(rawValue: captureMode)) }
        } label: {
            startButtonLabel()
        }
        .buttonStyle(.plain)
        .hoverBrighten()

        RecordShortcutHint()
            .frame(maxWidth: .infinity)

        if askCaptureTarget {
            Text(CaptureMode(rawValue: captureMode)?.hint ?? "")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The red Start Recording pill.
    private func startButtonLabel() -> some View {
        HStack {
            Image(systemName: "record.circle")
            Text("Start Recording")
                .fontWeight(.semibold)
            Spacer()
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 10)
        .background(.red.opacity(0.9), in: RoundedRectangle(cornerRadius: 8))
        .foregroundStyle(.white)
    }

    @ViewBuilder
    private func recordingView(startedAt: Date) -> some View {
        TimelineView(.periodic(from: startedAt, by: 1)) { context in
            let elapsed = Int(context.date.timeIntervalSince(startedAt))
            HStack {
                Circle().fill(.red).frame(width: 8, height: 8)
                Text(String(format: "%02d:%02d", elapsed / 60, elapsed % 60))
                    .font(.system(.title3, design: .monospaced))
                Spacer()
            }
        }

        Button {
            dismiss()
            Task { await appState.stopRecordingAndEdit() }
        } label: {
            HStack {
                Image(systemName: "stop.fill")
                Text("Stop Recording")
                    .fontWeight(.semibold)
                Spacer()
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 10)
            .background(.primary.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .hoverBrighten()
    }
}

/// Subtle rounded highlight on hover — makes custom menu-bar controls feel native.
private struct HoverHighlight: ViewModifier {
    var cornerRadius: CGFloat = 6
    @State private var hovering = false
    func body(content: Content) -> some View {
        content
            .background(hovering ? Color.primary.opacity(0.08) : .clear,
                        in: RoundedRectangle(cornerRadius: cornerRadius))
            .onHover { hovering = $0 }
    }
}
extension View {
    func hoverHighlight(cornerRadius: CGFloat = 6) -> some View {
        modifier(HoverHighlight(cornerRadius: cornerRadius))
    }
    /// Brightens a filled CTA on hover.
    func hoverBrighten() -> some View {
        modifier(HoverBrighten())
    }
}
private struct HoverBrighten: ViewModifier {
    @State private var hovering = false
    func body(content: Content) -> some View {
        content
            .brightness(hovering ? 0.06 : 0)
            .onHover { hovering = $0 }
    }
}

/// The record hotkey, spelled out under the record buttons. ⌘⇧R is
/// system-wide and skips the picker, so a take on another display starts
/// right there — walking back to TrackShot's window to click Record pulls
/// focus off the very window that was about to be recorded.
struct RecordShortcutHint: View {
    var body: some View {
        HStack(spacing: 4) {
            Text("Press")
            Text("⌘⇧R")
                .fontWeight(.semibold)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
            Text("to start recording on any screen")
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .fixedSize()
        .accessibilityElement(children: .combine)
        .help("Starts at once, from any app: records the screen under the pointer — or, in Window mode, the window under it. Press ⌘⇧R again to stop.")
    }
}
