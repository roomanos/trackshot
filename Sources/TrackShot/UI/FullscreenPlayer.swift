import AppKit
import AVFoundation
import SwiftUI

/// Full-screen preview of the editor's video.
///
/// A separate window showing the SAME `AVPlayer` as the editor's stage — a
/// second `AVPlayerLayer` on one player is supported, so there is no second
/// decode, no second composition and nothing to keep in sync: play, pause and
/// seeks are shared by construction, and the editor's transport, playhead and
/// timelines keep tracking what full screen is showing.
///
/// It uses native macOS full screen, QuickTime-style: the window is created
/// exactly over the video on the editor's stage and then zoomed into its own
/// Space, and on exit it zooms back down into the stage before it closes. That
/// round trip is what makes it feel like the stage itself going full screen
/// rather than a new window popping up.
///
/// Keyboard: the editor's app-wide key monitor sees this window's keys too, so
/// while the preview is up it hands every key here first (`handleKey`) — the
/// editor's verbs must not run behind a window covering the whole screen
/// (Delete would delete a timeline item you can't see; Esc would close the
/// editor).
@MainActor
final class FullscreenPlayerPresenter: NSObject, ObservableObject, NSWindowDelegate {
    /// True from `enter()` until the window has zoomed back and closed —
    /// including both zoom animations, so keys pressed mid-zoom are still ours.
    @Published private(set) var isActive = false

    /// The editor whose player and transport this presents. Weak: the editor
    /// owns the presenter, not the other way round.
    weak var model: EditorModel?
    /// The editor's stage view. Full screen zooms out of — and back into — the
    /// rect its video occupies on screen.
    weak var stageView: PlayerNSView?

    private enum Phase { case idle, entering, fullScreen, exiting }
    private var phase: Phase = .idle
    private var window: FullscreenPlayerWindow?
    /// Esc pressed while still zooming in: AppKit can't reverse a transition
    /// mid-flight, so the exit runs the moment the entry finishes.
    private var exitRequested = false
    private var watchdog: Task<Void, Never>?
    private let chrome = FullscreenChromeState()

    // MARK: Presenting

    func toggle() {
        isActive ? exit() : enter()
    }

    func enter() {
        // Already up but left behind in its own Space: take the user back to it.
        if isActive, phase == .fullScreen, let window {
            window.makeKeyAndOrderFront(nil)
            return
        }
        guard !isActive, let model else { return }
        let start = startFrame()
        let window = FullscreenPlayerWindow(
            contentRect: start,
            // An ordinary titled, resizable window — the shape native full
            // screen is built for — with every bit of its title bar hidden.
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.title = "Full-Screen Preview"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(button)?.isHidden = true
        }
        window.backgroundColor = .black
        window.isOpaque = true
        window.hasShadow = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.collectionBehavior = [.fullScreenPrimary]
        window.animationBehavior = .none
        // Never merged into a tab group, restored at launch or listed in the
        // Window menu — it is a view of the editor, not a document.
        window.tabbingMode = .disallowed
        window.isRestorable = false
        window.isExcludedFromWindowsMenu = true
        window.isReleasedWhenClosed = false

        let host = NSHostingView(rootView: FullscreenPlayerView(
            model: model, chrome: chrome,
            onExit: { [weak self] in self?.exit() }))
        // The window's size is AppKit's business here (the zoom animations
        // drive it); the controls' ideal width must not clamp it.
        host.sizingOptions = []
        window.contentView = host
        window.onCancel = { [weak self] in self?.exit() }
        window.delegate = self

        self.window = window
        phase = .entering
        exitRequested = false
        isActive = true
        chrome.canHideCursor = { [weak self] in
            guard let self, let w = self.window else { return false }
            return self.phase == .fullScreen && w.isKeyWindow
        }
        chrome.noteActivity()

        window.makeKeyAndOrderFront(nil)
        // One run-loop turn so the window is actually on screen before it is
        // asked to zoom — otherwise AppKit may skip the animation, or the
        // transition altogether.
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, window === self.window else { return }
            window.toggleFullScreen(nil)
        }
        // If the transition never starts (full screen refused by the system,
        // or the window was closed underneath us) don't leave a black window
        // stranded over the stage with every key routed to it.
        watchdog?.cancel()
        watchdog = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self, !Task.isCancelled, self.phase == .entering,
                  let w = self.window, !w.styleMask.contains(.fullScreen) else { return }
            self.teardown()
        }
    }

    func exit() {
        guard isActive, let window else { return }
        switch phase {
        case .entering:
            exitRequested = true
        case .exiting, .idle:
            return
        case .fullScreen:
            guard window.styleMask.contains(.fullScreen) else { teardown(); return }
            phase = .exiting
            window.toggleFullScreen(nil)   // zooms back into the stage; closes in windowDidExitFullScreen
        }
    }

    /// Closes at once, without the zoom — for when the editor itself goes away
    /// (back to the Library, window closed). The full-screen Space collapses
    /// with the window.
    func dismiss() {
        guard isActive else { return }
        teardown(reactivateEditor: false)
    }

    // MARK: Keys

    /// The editor window the preview belongs to (nil while the stage is off
    /// screen). Keys count as the editor's only when they're aimed at it.
    var editorWindow: NSWindow? { stageView?.window }

    /// True when the preview sits finished in its own Space while the user is
    /// back in the editor (a swipe, Mission Control, the Window menu): keys
    /// typed into the editor then belong to the editor again — Delete deletes,
    /// Esc deselects — instead of steering a preview nobody is looking at.
    /// Mid-zoom the editor can still hold the keyboard, so only a settled
    /// preview counts as left behind.
    func isLeftBehind(by event: NSEvent) -> Bool {
        guard isActive, phase == .fullScreen, let window, let target = event.window else { return false }
        return target === editorWindow && !window.isKeyWindow
    }

    /// Routes a key event while the preview is up. Returns true if consumed.
    /// Keys with ⌘ always pass through untouched (menu shortcuts keep working);
    /// plain keys with no meaning here are swallowed when they target this
    /// window, so they neither beep nor reach an editor verb.
    func handleKey(_ event: NSEvent) -> Bool {
        guard isActive else { return false }
        // The key monitor is app-wide: only keys aimed at the preview or the
        // editor behind it are ours. Another TrackShot window holding the
        // keyboard — the menu-bar panel, a sheet — keeps its own Esc, Space
        // and arrows (and still runs no editor verb: the editor returns
        // whatever this returns).
        if let target = event.window, target !== window, target !== editorWindow { return false }
        guard let command = FullscreenPreviewCommand.command(
            keyCode: event.keyCode,
            characters: event.charactersIgnoringModifiers,
            modifiers: event.modifierFlags) else { return false }
        // A held Esc/F/Space repeats past the key-repeat delay — often mid-zoom.
        // Acting on that would bounce the preview straight back out (or
        // flicker playback), so only the first press counts. Arrows still
        // repeat: holding → scrubs.
        if event.isARepeat, command.ignoresRepeats { return true }
        switch command {
        case .ignore:
            return event.window == nil || event.window === window
        case .exit:
            exit()
        case .togglePlayback:
            model?.togglePlayback()
            chrome.noteActivity()
        case .step(let frames):
            model?.stepFrame(by: frames)
            chrome.noteActivity()
        case .toStart:
            model?.seek(to: 0)
            chrome.noteActivity()
        case .toEnd:
            if let model { model.seek(to: model.outputDuration) }
            chrome.noteActivity()
        }
        return true
    }

    // MARK: NSWindowDelegate

    func windowWillEnterFullScreen(_ notification: Notification) {
        phase = .entering
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        watchdog?.cancel()
        phase = .fullScreen
        chrome.noteActivity()   // restart the idle clock now that the controls are actually visible
        if exitRequested {
            exitRequested = false
            // Next turn: let AppKit finish the transition it is reporting
            // before asking for the reverse one.
            DispatchQueue.main.async { [weak self] in self?.exit() }
        }
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        teardown()
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        // Also the path for exits we didn't start (the green button, ⌃⌘F, the
        // View menu) — they end in windowDidExitFullScreen like ours.
        phase = .exiting
        NSCursor.setHiddenUntilMouseMoves(false)
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        teardown()
    }

    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        teardown()
    }

    /// ⌘W on the preview leaves full screen properly instead of yanking the
    /// window out from under its own Space.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        exit()
        return false
    }

    func windowWillClose(_ notification: Notification) {
        // Closed by something other than teardown (which detaches first).
        guard (notification.object as? NSWindow) === window else { return }
        teardown(reactivateEditor: false)
    }

    // MARK: Private

    /// Where the window starts (and returns to): the video's rect on the stage,
    /// so the zoom grows out of the picture itself. Falls back to a centred
    /// 16:9 box when the stage isn't on screen.
    private func startFrame() -> NSRect {
        if let r = stageView?.videoFrameOnScreen, r.width >= 40, r.height >= 30 {
            return r.integral
        }
        let screen = stageView?.window?.screen ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let size = NSSize(width: min(960, visible.width * 0.8), height: min(540, visible.height * 0.8))
        return NSRect(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2,
                      width: size.width, height: size.height).integral
    }

    private func teardown(reactivateEditor: Bool = true) {
        watchdog?.cancel()
        watchdog = nil
        chrome.stop()
        NSCursor.setHiddenUntilMouseMoves(false)
        if let window {
            self.window = nil
            window.delegate = nil
            window.onCancel = nil
            window.orderOut(nil)
            // Drops the hosting view and with it the second AVPlayerLayer's
            // hold on the shared player.
            window.contentView = nil
            window.close()
        }
        phase = .idle
        exitRequested = false
        isActive = false
        if reactivateEditor, let editor = stageView?.window, editor.isVisible {
            editor.makeKeyAndOrderFront(nil)
        }
    }
}

// MARK: - Key mapping

/// What a key press means while the full-screen preview is up. Pure, so the
/// routing is testable without a window or a player.
enum FullscreenPreviewCommand: Equatable {
    case togglePlayback
    case exit
    case step(Int)
    case toStart
    case toEnd
    /// A plain key with no meaning here: swallowed, so it neither beeps nor
    /// reaches an editor verb behind the full-screen window.
    case ignore

    /// nil = let the event through untouched — anything with ⌘, so menu
    /// shortcuts (⌘Q, ⌘Tab-adjacent menus, ⌃⌘F) keep working.
    static func command(keyCode: UInt16, characters: String?,
                        modifiers: NSEvent.ModifierFlags) -> FullscreenPreviewCommand? {
        let flags = modifiers.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) { return nil }
        // ⌥/⌃ chords aren't ours either — but in full screen there is nothing
        // behind them to reach, so they're simply swallowed.
        if !flags.intersection([.option, .control]).isEmpty { return .ignore }
        switch keyCode {
        case 49:  return .togglePlayback   // Space
        case 53:  return .exit             // Esc
        case 123: return .step(-1)         // ←
        case 124: return .step(1)          // →
        case 115: return .toStart          // Home
        case 119: return .toEnd            // End
        default:
            // F by character, not key code, so it follows the keyboard layout
            // (the same F that opened it).
            if characters?.lowercased() == "f" { return .exit }
            return .ignore
        }
    }

    /// Commands whose auto-repeats are dropped: toggles, where a held key
    /// would undo its own first press.
    var ignoresRepeats: Bool {
        switch self {
        case .exit, .togglePlayback: return true
        case .step, .toStart, .toEnd, .ignore: return false
        }
    }

    /// Whether a key press in the editor opens the preview: a plain F. Not
    /// with ⌘/⌥/⌃, and not fn/Globe-F — that is macOS's own "Enter Full
    /// Screen" for the editor window, and must reach it. (Arrows and
    /// Home/End also carry the function flag, but they're matched by key
    /// code elsewhere; a letter only carries it while fn is held.) Shift-F
    /// isn't the documented key either — but Caps Lock alone can upper-case
    /// the character, and doesn't change what was meant.
    static func opensPreview(characters: String?, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard modifiers.intersection([.command, .option, .control, .function, .shift]).isEmpty
        else { return false }
        return characters?.lowercased() == "f"
    }
}

// MARK: - Window

/// The full-screen window. Key/main-capable despite its hidden title bar, and
/// Esc reaching it through the responder chain (if the editor's key monitor
/// ever isn't there to catch it first) still leaves full screen.
private final class FullscreenPlayerWindow: NSWindow {
    var onCancel: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

// MARK: - Controls

/// Whether the overlay controls are showing. Its own object so the idle fade —
/// and every mouse move that resets it — redraws only the full-screen view,
/// never the editor that owns the presenter.
@MainActor
final class FullscreenChromeState: ObservableObject {
    @Published private(set) var controlsVisible = true
    /// Hovering the control bar or scrubbing keeps it up however long the
    /// pointer rests there.
    var pointerOverControls = false
    var isScrubbing = false {
        didSet { if oldValue, !isScrubbing { noteActivity() } }   // released: start the idle clock now
    }
    /// Hiding the cursor is only right while the preview really fills the
    /// screen and has the keyboard — not mid-zoom, not on another display.
    var canHideCursor: () -> Bool = { false }

    /// Seconds without mouse movement before the controls fade.
    static let idleDelay: Double = 2.5

    private var lastActivity: TimeInterval = 0
    private var hideTask: Task<Void, Never>?

    /// Mouse moved / key pressed: show the controls and restart the idle clock.
    /// Called on every hover tick, so it only stamps the time — the one pending
    /// timer re-arms itself for the remainder instead of being recreated.
    func noteActivity() {
        lastActivity = ProcessInfo.processInfo.systemUptime
        if !controlsVisible { controlsVisible = true }
        if hideTask == nil { scheduleHide(after: Self.idleDelay) }
    }

    func stop() {
        pointerOverControls = false
        isScrubbing = false
        canHideCursor = { false }
        hideTask?.cancel()
        hideTask = nil
        controlsVisible = true
    }

    private func scheduleHide(after delay: Double) {
        hideTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0.05, delay) * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.hideTask = nil
            let idle = ProcessInfo.processInfo.systemUptime - self.lastActivity
            if idle < Self.idleDelay - 0.05 {
                self.scheduleHide(after: Self.idleDelay - idle)
            } else if self.pointerOverControls || self.isScrubbing {
                self.scheduleHide(after: Self.idleDelay)
            } else {
                self.controlsVisible = false
                if self.canHideCursor() { NSCursor.setHiddenUntilMouseMoves(true) }
            }
        }
    }
}

/// The full-screen window's content: the shared player on black, with a
/// floating transport that fades out when the mouse rests.
private struct FullscreenPlayerView: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var chrome: FullscreenChromeState
    let onExit: () -> Void

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black
            PlayerView(player: model.player)
            // Click = play/pause, double-click = leave full screen (as in
            // QuickTime). Behind the controls, so they keep their own clicks.
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(count: 2, perform: onExit)
                .onTapGesture {
                    model.togglePlayback()
                    chrome.noteActivity()
                }
            controlBar
                .padding(.horizontal, 40)
                .padding(.bottom, 32)
                .opacity(chrome.controlsVisible ? 1 : 0)
                .allowsHitTesting(chrome.controlsVisible)
                .animation(.easeInOut(duration: 0.25), value: chrome.controlsVisible)
        }
        .ignoresSafeArea()
        .onContinuousHover { phase in
            if case .active = phase { chrome.noteActivity() }
        }
        .environment(\.colorScheme, .dark)
    }

    private var controlBar: some View {
        HStack(spacing: 14) {
            Button {
                model.togglePlayback()
                chrome.noteActivity()
            } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(model.isPlaying ? "Pause (Space)" : "Play (Space)")
            .accessibilityLabel(model.isPlaying ? "Pause" : "Play")

            Text(Self.clock(model.currentTime))
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(.secondary)
            Slider(
                value: Binding(
                    get: { model.currentTime },
                    set: { model.seek(to: $0, precise: false) }),   // smooth while dragging
                in: 0...max(0.1, model.outputDuration),
                onEditingChanged: { editing in
                    chrome.isScrubbing = editing
                    if !editing { model.seek(to: model.currentTime, precise: true) }  // exact on release
                })
            Text(Self.clock(model.outputDuration))
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(.secondary)

            Button(action: onExit) {
                Image(systemName: "arrow.down.right.and.arrow.up.left")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Exit full screen (Esc)")
            .accessibilityLabel("Exit full screen")
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .frame(maxWidth: 760)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
        .shadow(color: .black.opacity(0.35), radius: 18, y: 6)
        .onHover { chrome.pointerOverControls = $0 }
    }

    /// Same mm:ss the editor's transport shows.
    private static func clock(_ t: Double) -> String {
        let s = Int(max(0, t.isFinite ? t : 0))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}
