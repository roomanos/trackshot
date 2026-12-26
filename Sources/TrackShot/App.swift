import SwiftUI
import Combine
import UniformTypeIdentifiers

/// Applies the user's appearance choice app-wide.
func applyAppTheme(_ raw: String) {
    switch raw {
    case "light": NSApp.appearance = NSAppearance(named: .aqua)
    case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
    default: NSApp.appearance = nil   // follow the system
    }
}

@main
enum Entry {
    static func main() {
        // `TrackShot --mcp` is what an AI assistant launches: a small bridge to
        // the running app, with no UI and no permissions of its own.
        if CommandLine.arguments.contains("--mcp") { MCPBridge.run() }
        TrackShotApp.main()
    }
}

struct TrackShotApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var appState = AppState.shared

    var body: some Scene {
        MenuBarExtra {
            RecorderMenuView()
                .environmentObject(appState)
        } label: {
            MenuBarLabel()
                .environmentObject(appState)
        }
        .menuBarExtraStyle(.window)

        Window("Welcome to TrackShot", id: "welcome") {
            WelcomeView()
                .environmentObject(appState)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        Window("TrackShot — Editor", id: "editor") {
            EditorView()
                .environmentObject(appState)
        }
        .defaultSize(width: 1200, height: 760)
        .commands {
            CommandGroup(replacing: .help) {
                Button("TrackShot Help") {
                    NSWorkspace.shared.open(ProjectLinks.guide)
                }
                Button("TrackShot on GitHub") {
                    NSWorkspace.shared.open(ProjectLinks.repository)
                }
                Button("Report a Bug…") {
                    BugReporter.shared.presentReportDialog()
                }
            }
        }

        Settings {
            SettingsView()
        }
    }
}

/// The brand mark (pointer + record dot) as a monochrome template image for the
/// menu bar — drawn from the same geometry as the app icon's SVG, so the status
/// item and the Dock icon read as one mark.
enum BrandMark {
    static let menuBar: NSImage = {
        let img = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { rect in
            // Glyph bounds in the icon's 1024-pt SVG space: x 314…800, y 231…817.
            let glyph = CGRect(x: 314.54, y: 231.53, width: 485.46, height: 585.47)
            let target = rect.insetBy(dx: 1.4, dy: 1.4)
            let s = min(target.width / glyph.width, target.height / glyph.height)
            let ox = target.midX - glyph.midX * s
            let oy = target.midY - glyph.midY * s
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: x * s + ox, y: y * s + oy)
            }

            let cursor = NSBezierPath()
            cursor.move(to: pt(314.54, 231.53))
            for p: (CGFloat, CGFloat) in [(314.54, 652.14), (428.00, 552.52),
                                          (494.41, 707.48), (566.36, 677.04),
                                          (499.94, 527.61), (624.47, 527.61)] {
                cursor.line(to: pt(p.0, p.1))
            }
            cursor.close()
            NSColor.black.setFill()
            cursor.fill()

            // Record dot, slightly larger than the icon's for menu-bar legibility.
            let r = 84.0 * s
            let c = pt(707.48, 724.48)
            NSBezierPath(ovalIn: CGRect(x: c.x - r, y: c.y - r,
                                        width: r * 2, height: r * 2)).fill()
            return true
        }
        img.isTemplate = true
        return img
    }()
}

/// The always-present menu-bar icon. Because it renders at launch, it is where
/// we capture SwiftUI's `openWindow` action and trigger first-run onboarding.
struct MenuBarLabel: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.openWindow) private var openWindow
    @AppStorage("didOnboard") private var didOnboard = false

    var body: some View {
        // Idle: the brand mark as a template glyph. Recording: a red dot so it's
        // obvious the menu controls recording, not the editor's playback.
        Group {
            if appState.capture.isRecording {
                Image(systemName: "record.circle.fill")
                    .foregroundStyle(Color.red)
            } else {
                Image(nsImage: BrandMark.menuBar)
            }
        }
        .onAppear {
            appState.openWindow = openWindow
            if !didOnboard {
                DispatchQueue.main.async {
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: "welcome")
                }
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.register(defaults: [
            "recordSystemAudio": true,
            "recordMicrophone": false,
            "recordKeystrokes": false,
            "recordCamera": false,
            "hideNotificationsWhileRecording": true,
            "hideMenuBarWhileRecording": true,
            "askCaptureTarget": true,
            "captureMode": CaptureMode.fullScreen.rawValue,
            "countdownSeconds": 3,
            "didOnboard": false,
            "launchAtLogin": false,
            "appTheme": "system",
            AutomationServer.enabledKey: false
        ])

        // Regular app: show a Dock icon while running (plus the menu-bar item).
        NSApp.setActivationPolicy(.regular)
        applyAppTheme(UserDefaults.standard.string(forKey: "appTheme") ?? "system")
        AppState.shared.installHotKey()
        AutomationServer.shared.applyPreference()

        Diagnostics.log("launched TrackShot \(BugReporter.appVersion) (\(BugReporter.appBuild)) on macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        // If TrackShot crashed last session, offer to send the report.
        BugReporter.shared.checkForCrashes()
        // Quietly check for a newer release to surface an in-app update prompt.
        AppState.shared.updateChecker.check()

        // Open the main window (library/editor) on launch once onboarded.
        if UserDefaults.standard.bool(forKey: "didOnboard") {
            DispatchQueue.main.async { AppState.shared.openEditorFromDock() }
        }
    }

    /// Finder's "Open With → TrackShot" and videos dropped on the Dock icon —
    /// imports each file into the library and opens the editor.
    func application(_ application: NSApplication, open urls: [URL]) {
        Task { @MainActor in
            for url in urls {
                await AppState.shared.importVideo(from: url)
            }
        }
    }

    /// Clicking the Dock icon (with no window open) should open the editor.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows {
            Task { @MainActor in AppState.shared.openEditorFromDock() }
        }
        return true
    }

    /// Quitting mid-recording would leave an unfinished (unplayable) movie
    /// file behind. Finish the recording first, then terminate.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let capture = AppState.shared.capture
        guard capture.isRecording else { return .terminateNow }
        Task { @MainActor in
            _ = await capture.stop()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    let capture = CaptureEngine()
    let teleprompter = TeleprompterController()
    let updateChecker = UpdateChecker()
    @Published var sessions: [RecordingSession] = []
    @Published var editingSession: RecordingSession?

    /// Captured from a view so non-view code can open windows by id.
    var openWindow: OpenWindowAction?

    private let hud = RecordingHUD()
    private var hotKey: GlobalHotKey?
    private var teleprompterHotKey: GlobalHotKey?
    private var cancellables = Set<AnyCancellable>()
    /// Guards against starting several recordings at once (e.g. clicking record
    /// repeatedly during the countdown, when capture.state is still .idle).
    private var isStarting = false
    /// The picker currently on screen, so the record hotkey can dismiss it.
    private var activePicker: RecordingAreaPicker?
    /// The countdown currently on screen, so the record hotkey can cancel it.
    private var activeCountdown: CountdownOverlay?

    init() {
        refreshSessions()
        capture.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        // Re-emit when an update is found so views observing appState refresh.
        updateChecker.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        // Show/hide the on-screen HUD as recording state changes, and refresh
        // the library when a recording ends any way (incl. sleep/display unplug/
        // system stop, which bypass stopRecordingAndEdit).
        var wasActive = false
        capture.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self else { return }
                if case .recording(let startedAt) = state {
                    wasActive = true
                    self.hud.show(target: self.capture.currentTarget, startedAt: startedAt,
                                  sessionName: self.capture.currentSessionName) {
                        Task { await self.stopRecordingAndEdit() }
                    }
                    // The HUD is an on-screen window of ours from here on — the
                    // moment a filter that could not find TrackShot can be fixed.
                    Task { await self.capture.ensureOwnWindowsExcluded() }
                } else {
                    self.hud.hide()
                    if wasActive, state == .idle {
                        wasActive = false
                        self.refreshSessions()   // reflect a recording ended by the system
                    }
                }
            }
            .store(in: &cancellables)
    }

    func installHotKey() {
        hotKey = GlobalHotKey.defaultRecordHotKey { [weak self] in
            self?.toggleRecording()
        }
        teleprompterHotKey = GlobalHotKey.defaultTeleprompterHotKey { [weak self] in
            self?.teleprompter.toggle()
        }
    }

    func refreshSessions() {
        sessions = RecordingSession.loadAll()
    }

    /// Opens the main window (library, or the current edit) — from a Dock-icon
    /// click or at launch. Shows the library so the user can pick a recording.
    func openEditorFromDock() {
        refreshSessions()
        NSApp.activate(ignoringOtherApps: true)
        if let openWindow {
            openWindow(id: "editor")
        } else {
            // openWindow is captured once the menu-bar label appears; retry.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.openWindow?(id: "editor")
            }
        }
    }

    // MARK: - Recording lifecycle (single source of truth)

    /// ⌘⇧R. It is the Start button: from idle it records straight away, with
    /// no picker in between (see `CaptureTargetStore.targetAtPointer`).
    func toggleRecording() {
        // A picker opened from a record button: start on what it shows, the
        // same as its own Start button. Esc is its cancel.
        if let picker = activePicker {
            picker.start()
            return
        }
        // During the countdown the hotkey is the cancel: it is registered
        // system-wide, so it works even when another app is frontmost and the
        // countdown's Esc monitor is deaf.
        if let countdown = activeCountdown {
            countdown.cancel()
            Diagnostics.log("recording cancelled — countdown stopped with the hotkey")
            return
        }
        Task {
            switch capture.state {
            case .idle:
                await startRecording(atPointer: true)
            case .recording:
                await stopRecordingAndEdit()
            default:
                break
            }
        }
    }

    /// The one record path: choose what to capture (full screen, a window, or
    /// a dragged-out area), count down, then start. `mode` pre-selects a tab of
    /// the picker when the user asked for one from the menu. `atPointer` is
    /// the hotkey: skip the picker and record where the pointer is.
    func startRecording(mode: CaptureMode? = nil, atPointer: Bool = false) async {
        // Synchronous guard (runs before any await) so repeated clicks during
        // the countdown can't kick off multiple recordings.
        guard !isStarting, capture.state == .idle else { return }
        isStarting = true
        defer { isStarting = false }

        let d = UserDefaults.standard
        await capture.refreshDisplays()
        guard !capture.permissionDenied else {
            Diagnostics.log("recording blocked — screen-recording permission denied")
            presentCaptureError(capture.lastError
                ?? "Screen recording permission is required.", canOpenSettings: true)
            return
        }

        // What to record. ⌘⇧R records where the pointer is, so a take on
        // another display starts right there instead of after a trip to
        // TrackShot's window. The buttons open the picker, unless it is
        // switched off in Settings — then they reuse the last choice.
        let target: CaptureTarget
        if atPointer, let here = CaptureTargetStore.targetAtPointer() {
            target = here
        } else if d.bool(forKey: "askCaptureTarget") {
            let picker = RecordingAreaPicker()
            activePicker = picker
            let picked = await picker.run(initialMode: mode ?? CaptureTargetStore.mode)
            activePicker = nil
            guard let picked else {
                Diagnostics.log("recording cancelled — target picker dismissed")
                return
            }
            target = picked
        } else if let last = CaptureTargetStore.lastTarget(defaultDisplay: capture.selectedDisplayID) {
            target = last
        } else {
            Diagnostics.log("recording blocked — no display available")
            return
        }
        CaptureTargetStore.remember(target)
        if let id = target.displayID { capture.selectDisplay(id) }

        // Read the switches *after* the picker — its bar can change them.
        let seconds = d.integer(forKey: "countdownSeconds")
        let sysAudio = d.bool(forKey: "recordSystemAudio")
        let mic = d.bool(forKey: "recordMicrophone")
        let keys = d.bool(forKey: "recordKeystrokes")
        let cam = d.bool(forKey: "recordCamera")

        let countdown = CountdownOverlay()
        // Only track it while it is actually on screen; with the countdown off
        // `run` returns immediately and there is nothing to cancel.
        if seconds > 0 { activeCountdown = countdown }
        let proceed = await countdown.run(seconds: seconds, centeredOn: target.regionRect)
        activeCountdown = nil
        // `isCancelled` as well as the return value: a hotkey press that lands
        // in the countdown's last instant must still stop the take.
        guard proceed, !countdown.isCancelled else { return }   // Esc or ⌘⇧R

        // Recording one window: hand focus to it, so the take starts on what the
        // user picked instead of on TrackShot's own menu. This happens *after*
        // the countdown on purpose — activating another app first would make the
        // countdown's Esc unreachable. Window capture is z-order independent, so
        // nothing is lost by waiting.
        if case .window(let w) = target, let app = NSRunningApplication(processIdentifier: w.pid) {
            NSApp.yieldActivation(to: app)
            app.activate(options: [])
            try? await Task.sleep(nanoseconds: 200_000_000)
        }

        Diagnostics.log("recording started — target=\(target.summary) sysAudio=\(sysAudio) mic=\(mic) keys=\(keys) cam=\(cam)")
        await capture.start(target: target, systemAudio: sysAudio, microphone: mic,
                            keystrokes: keys, camera: cam)
        reportStartFailure()
    }

    /// `CaptureEngine.start` reports a failure only by setting `lastError`, and
    /// the only place that is drawn is the menu-bar popover — which clears it
    /// on open. Without this, a take that dies after the countdown (the picked
    /// window was closed, the disk filled up) ends in complete silence.
    private func reportStartFailure() {
        guard !capture.isRecording, let message = capture.lastError else { return }
        Diagnostics.log("recording failed to start — \(message)")
        presentCaptureError(message, canOpenSettings: capture.permissionDenied)
    }

    /// One place for "the recording could not happen" dialogs.
    ///
    /// The window path hands activation to the app being recorded just before
    /// this can fire, and macOS may refuse to hand it back — so the panel is
    /// explicitly floated and ordered front, otherwise a modal dialog could sit
    /// invisible behind another app while blocking the whole app.
    private func presentCaptureError(_ message: String, canOpenSettings: Bool) {
        let alert = NSAlert()
        alert.messageText = "Couldn’t start recording"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        if canOpenSettings { alert.addButton(withTitle: "Open System Settings") }
        NSApp.activate(ignoringOtherApps: true)
        alert.window.level = .floating
        alert.window.collectionBehavior.insert(.canJoinAllSpaces)
        alert.window.orderFrontRegardless()
        if alert.runModal() == .alertSecondButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    func stopRecordingAndEdit() async {
        guard let session = await capture.stop() else {
            // stop() throws nothing away silently: when it can't produce a
            // session (the writer failed, the disk filled up) it leaves the
            // reason in lastError — which nothing else would ever show.
            Diagnostics.log("recording stopped — no session produced (error: \(capture.lastError ?? "none"))")
            refreshSessions()
            if let message = capture.lastError {
                let alert = NSAlert()
                alert.messageText = "The recording wasn’t saved"
                alert.informativeText = message
                alert.addButton(withTitle: "OK")
                NSApp.activate(ignoringOtherApps: true)
                alert.window.level = .floating
                alert.window.orderFrontRegardless()
                alert.runModal()
            }
            return
        }
        Diagnostics.log("recording stopped ✓ \(session.displayName)")
        refreshSessions()
        editingSession = session
        NSApp.activate(ignoringOtherApps: true)
        openWindow?(id: "editor")
    }

    // MARK: - Importing an external video

    /// Shows a spinner in the library while a picked video is copied + probed.
    @Published var isImportingVideo = false

    /// Lets the user pick a video they DIDN'T record in TrackShot and edit it
    /// (framing, backgrounds, manual zoom, captions, export).
    func importVideo() async {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .quickTimeMovie, .mpeg4Movie]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = "Open"
        panel.message = "Choose a video to edit in TrackShot"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        await importVideo(from: url)
    }

    /// Imports one video file and jumps into the editor. Shared by the
    /// library's "Open Video…" panel and Finder's "Open With → TrackShot"
    /// (the app registers as a movie handler in Info.plist).
    func importVideo(from url: URL) async {
        isImportingVideo = true
        defer { isImportingVideo = false }
        do {
            let session = try await RecordingSession.importVideo(from: url)
            Diagnostics.log("imported video ✓ \(session.displayName)")
            refreshSessions()
            editingSession = session
            NSApp.activate(ignoringOtherApps: true)
            // openWindow is captured once the menu-bar label appears; on a
            // cold Finder-launch it may not be set yet — retry shortly.
            if let openWindow {
                openWindow(id: "editor")
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                    self?.openWindow?(id: "editor")
                }
            }
        } catch {
            Diagnostics.log("video import failed — \(error.localizedDescription)")
            let alert = NSAlert()
            alert.messageText = "Couldn’t open that video"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "OK")
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }
}
