import AppKit
import SwiftUI

/// Shared state of the record-time picker. One instance drives the overlay on
/// every connected screen, so a selection made on one screen dims the others.
@MainActor
final class RecordingPickerModel: ObservableObject {
    @Published var mode: CaptureMode = .fullScreen {
        didSet {
            // Every mode pill lives on the bar, so the pointer is over the bar
            // whenever the mode changes — without this the previous mode's
            // latched window would silently become the new mode's pick.
            if mode != oldValue { barHoverWindow = nil }
        }
    }
    /// Mouse position in global points, polled by the picker (works whether or
    /// not TrackShot is the active app — ⌘⇧R fires from other apps).
    @Published private(set) var pointer: CGPoint = .zero
    @Published var windows: [CapturableWindow] = []
    /// The control bar's own frame in global points, reported by the screen
    /// that draws it. Hit-testing the pointer against real geometry beats
    /// SwiftUI's `.onHover`, which a never-key panel cannot be relied on for.
    @Published var barRect: CGRect?

    @Published var selectedDisplay: CGDirectDisplayID?
    /// The screen a click pinned in full-screen mode. Until then the pick
    /// follows the pointer; from then on it stays put, so the pointer can
    /// cross other screens (to the bar, say) without the take moving with it.
    /// Window mode pins the same way through `selectedWindow`.
    @Published var pinnedDisplay: CGDirectDisplayID?
    @Published var selectedWindow: CapturableWindow?
    @Published var area: CGRect?                 // global points
    @Published var areaDisplay: CGDirectDisplayID?
    @Published var draftArea: CGRect?            // while dragging a new area
    /// Which screen shows the control bar: where the pointer was when the
    /// picker opened, then wherever the selection moves.
    @Published var barDisplay: CGDirectDisplayID?

    /// Which screen draws the control bar. Unpinned full-screen picking
    /// follows the pointer, so the bar rides along with it; a pin, and the
    /// other modes, keep it put until a pick lands somewhere else. If that
    /// screen is unplugged the bar falls back to a live one — it carries
    /// Cancel and Start, so it must always be on screen *somewhere*.
    var barScreen: CGDirectDisplayID? {
        let anchor = NSScreen.screen(withDisplayID: barDisplay) != nil
            ? barDisplay
            : (NSScreen.main?.displayID ?? NSScreen.screens.first?.displayID)
        return mode == .fullScreen && pinnedDisplay == nil ? (hoveredDisplay ?? anchor) : anchor
    }

    /// The screen full-screen mode would record: the pin, else the pointer's.
    private var fullScreenPick: CGDirectDisplayID? {
        pinnedDisplay ?? hoveredDisplay ?? selectedDisplay
    }

    /// Rect being dragged (move/resize), captured at gesture start so the
    /// translation is applied to a stable base.
    var dragOrigin: CGRect?

    var onStart: (() -> Void)?
    var onCancel: (() -> Void)?

    /// The last window the pointer was on **while off the bar**. Kept up to
    /// date by every pointer tick, so walking over to the bar to press Start
    /// does not collapse the preview, the target and the bar's own placement
    /// to whatever happens to lie under the bar.
    @Published private var barHoverWindow: CapturableWindow?

    /// True while the pointer is over the control bar, so the window sitting
    /// *behind* the bar is never previewed as the pick.
    var isPointerOverBar: Bool { barRect.map { $0.contains(pointer) } ?? false }

    /// The single entry point for pointer movement.
    func updatePointer(_ p: CGPoint) {
        pointer = p
        guard !isPointerOverBar else { return }     // never latch from behind the bar
        let hit = CaptureTarget.topmost(windows, at: p)
        if hit != barHoverWindow { barHoverWindow = hit }
    }

    /// The window under the pointer — what a click would select.
    var hoveredWindow: CapturableWindow? {
        isPointerOverBar ? barHoverWindow : CaptureTarget.topmost(windows, at: pointer)
    }

    /// The screen under the pointer.
    var hoveredDisplay: CGDirectDisplayID? {
        NSScreen.screen(containing: pointer)?.displayID
    }

    /// What "Start Recording" would capture, or nil while nothing is chosen.
    var target: CaptureTarget? {
        switch mode {
        case .fullScreen:
            guard let id = fullScreenPick else { return nil }
            return .display(id)
        case .window:
            guard let w = selectedWindow ?? hoveredWindow else { return nil }
            return .window(w)
        case .area:
            guard let rect = area, let id = areaDisplay ?? NSScreen.screen(containing: rect)?.displayID
            else { return nil }
            return .area(display: id, rect: rect)
        }
    }

    /// The region the control bar has to keep clear.
    ///
    /// Deliberately **not** `highlight`: in window mode that one reads
    /// `hoveredWindow`, which switches to the latch as soon as the pointer is
    /// over the bar — so the bar's own placement would be decided by a value
    /// that its placement decides, and the top and bottom answers can chase
    /// each other with the pointer standing still. This one is a pure function
    /// of the pointer, the window list and the selection.
    var placementHighlight: CGRect? {
        switch mode {
        case .fullScreen: return nil      // a whole screen never crowds the bar
        case .window:     return (selectedWindow ?? CaptureTarget.topmost(windows, at: pointer))?.frame
        case .area:       return draftArea ?? area
        }
    }

    /// The region highlighted right now (selection, or the live hover preview).
    var highlight: CGRect? {
        switch mode {
        case .fullScreen:
            // What the take records: with "Hide menu bar" on, the menu bar
            // strip stays dimmed, outside the outline — like the HUD border.
            return NSScreen.screen(withDisplayID: fullScreenPick).map(CaptureTarget.recordedRegion(of:))
        case .window:
            return (selectedWindow ?? hoveredWindow)?.frame
        case .area:
            return draftArea ?? area
        }
    }

    func refreshWindows() {
        windows = WindowLister.onScreenWindows()
        // Keep the picked and latched windows' frames fresh if they moved.
        if let sel = selectedWindow {
            selectedWindow = windows.first { $0.id == sel.id } ?? sel
        }
        if let latched = barHoverWindow {
            barHoverWindow = windows.first { $0.id == latched.id } ?? latched
        }
    }
}

/// The record-time "what do you want to record?" overlay: a dimmed, live layer
/// over every screen with a floating control bar — full screen, a window, or a
/// dragged-out area — and the red Start button that begins the take.
///
/// The panels are **non-activating**, so the app never steals focus from
/// whatever the user is about to record, and they belong to TrackShot, so the
/// capture filter (which excludes our whole app) can never record them.
///
/// The closures below capture `self` strongly on purpose: once `run` suspends,
/// callers hold no reference (`RecordingAreaPicker().run(…)`), so a weak capture
/// would be nil by the time a click arrives and the continuation would never
/// resume — hanging the record flow. `finish` tears everything down, which ends
/// the extra retain.
@MainActor
final class RecordingAreaPicker {
    private let model = RecordingPickerModel()
    private var panels: [NSPanel] = []
    private var monitors: [Any] = []
    private var hotKeys: [GlobalHotKey] = []
    private var windowTimer: Timer?
    private var pointerTimer: Timer?
    private var screenObserver: NSObjectProtocol?
    private var continuation: CheckedContinuation<CaptureTarget?, Never>?

    func run(initialMode: CaptureMode) async -> CaptureTarget? {
        await withCheckedContinuation { cont in
            continuation = cont

            model.mode = initialMode
            model.refreshWindows()
            model.updatePointer(NSEvent.mouseLocation)
            let underPointer = NSScreen.screen(containing: model.pointer)?.displayID
                ?? NSScreen.main?.displayID
            model.barDisplay = underPointer
            model.selectedDisplay = underPointer
            if let saved = CaptureTargetStore.savedArea {
                model.area = saved.rect
                model.areaDisplay = saved.display
                if initialMode == .area { model.barDisplay = saved.display }
            }
            model.onStart = { [self] in finish(with: model.target) }
            model.onCancel = { [self] in finish(with: nil) }

            buildPanels()
            guard !panels.isEmpty else { finish(with: nil); return }

            // Each panel bakes in its screen's frame, so a display being
            // plugged in, unplugged or rearranged has to rebuild them —
            // otherwise the overlay is stranded over stale geometry, and if the
            // bar's screen is the one that went away, Cancel and Start go with
            // it and the record flow can never resume.
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil, queue: .main) { [self] _ in
                MainActor.assumeIsolated { rebuildPanels() }
            }

            // Pointer tracking by polling rather than by mouse-moved events:
            // macOS only dispatches those to the *active* app, and record can be
            // pressed from anywhere (⌘⇧R while Safari is frontmost). A
            // .common-mode timer also keeps ticking inside AppKit's drag
            // tracking loop, so the hover preview never freezes mid-gesture.
            let pointer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [self] _ in
                // Run-loop timers fire on the main thread; assume that isolation
                // rather than hopping through a Task 60 times a second.
                MainActor.assumeIsolated {
                    let p = NSEvent.mouseLocation
                    if p != model.pointer { model.updatePointer(p) }
                    applyCursor()
                }
            }
            RunLoop.main.add(pointer, forMode: .common)
            pointerTimer = pointer

            // Esc cancels, Return starts. The picker usually opens over another
            // app (⌘⇧R from Safari), where neither key reaches TrackShot: the
            // panels never become key and the global monitor needs Input
            // Monitoring. Holding both as hotkeys for the picker's lifetime is
            // what lets a take start on the screen being looked at, without a
            // trip to the Start button that drags the pointer — and with it
            // the hovered screen or window — away from the pick.
            hotKeys = GlobalHotKey.pickerHotKeys(
                onStart: { [weak self] in _ = self?.startIfPicked() },
                onCancel: { [weak self] in self?.cancel() })
            if hotKeys.count < 3 {
                Diagnostics.log("picker: Return/Esc hotkeys unavailable (\(hotKeys.count)/3) — falling back to key monitors")
            }
            // Fallback for when the system refuses those hotkeys. The bar
            // always carries real Cancel/Start buttons as well.
            addMonitor(NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [self] event in
                handleKey(event.keyCode) ? nil : event
            })
            addMonitor(NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [self] event in
                _ = handleKey(event.keyCode)
            })

            // Windows open, close and move while the picker is up.
            windowTimer = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: true) { [self] _ in
                Task { @MainActor in
                    if model.mode == .window { model.refreshWindows() }
                }
            }
        }
    }

    private func buildPanels() {
        for screen in NSScreen.screens {
            guard let id = screen.displayID else { continue }
            let view = PickerScreenView(
                model: model,
                screenFrame: screen.frame,
                displayID: id,
                displayName: CaptureEngine.screenName(for: id) ?? screen.localizedName,
                scale: screen.backingScaleFactor)
            let panel = NSPanel(contentRect: screen.frame,
                                styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            panel.level = .screenSaver
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.isMovable = false
            panel.hidesOnDeactivate = false
            panel.acceptsMouseMovedEvents = true
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            panel.contentView = NSHostingView(rootView: view)
            panel.setFrame(screen.frame, display: true)
            panel.orderFrontRegardless()
            panels.append(panel)
        }
    }

    /// Re-lays the overlay after a display change, dropping any pick that lived
    /// on a screen that is now gone. Cancelling instead would be wrong: this
    /// notification also fires for Dock and menu-bar changes.
    private func rebuildPanels() {
        let live = Set(NSScreen.screens.compactMap(\.displayID))
        guard !live.isEmpty else { finish(with: nil); return }
        if let bar = model.barDisplay, !live.contains(bar) {
            model.barDisplay = NSScreen.main?.displayID ?? live.first
        }
        if let sel = model.selectedDisplay, !live.contains(sel) {
            model.selectedDisplay = model.barDisplay
        }
        if let pin = model.pinnedDisplay, !live.contains(pin) {
            model.pinnedDisplay = nil                  // its screen is gone
        }
        if let display = model.areaDisplay {
            if !live.contains(display) {
                model.area = nil                       // its screen is gone
                model.areaDisplay = nil
            } else if let area = model.area,
                      let frame = NSScreen.screen(withDisplayID: display)?.frame {
                model.area = CaptureTarget.clampArea(area, to: frame)   // resolution may have changed
            }
        }
        model.draftArea = nil
        model.dragOrigin = nil
        panels.forEach { $0.orderOut(nil) }
        panels.removeAll()
        buildPanels()
        model.refreshWindows()
        if panels.isEmpty { finish(with: nil) }
    }

    /// Event monitors return nil when the system refuses one (a global key
    /// monitor without Input Monitoring); passing that nil to `removeMonitor`
    /// later would crash.
    private func addMonitor(_ monitor: Any?) {
        if let monitor { monitors.append(monitor) }
    }

    /// Crosshair while drawing an area, a pointing hand while picking a screen
    /// or a window — the overlay owns the window under the cursor, so setting
    /// it here works even though the app is not active.
    private func applyCursor() {
        if model.isPointerOverBar || model.dragOrigin != nil { NSCursor.arrow.set() }
        else if model.mode == .area { NSCursor.crosshair.set() }
        else { NSCursor.pointingHand.set() }
    }

    func cancel() { finish(with: nil) }

    /// Starts from outside — the global ⌘⇧R hotkey, which is the Start button
    /// wherever it is pressed. Nothing happens while nothing is chosen yet.
    func start() { _ = startIfPicked() }

    private func handleKey(_ keyCode: UInt16) -> Bool {
        switch keyCode {
        case 53:                       // Esc
            finish(with: nil)
            return true
        case 36, 76:                   // Return / Enter
            return startIfPicked()
        default:
            return false
        }
    }

    /// Starts on whatever the bar's Start would: the screen or window under the
    /// pointer, or the drawn area. False while nothing is chosen yet.
    private func startIfPicked() -> Bool {
        guard let t = model.target else { return false }
        finish(with: t)
        return true
    }

    private func finish(with target: CaptureTarget?) {
        guard let cont = continuation else { return }
        continuation = nil
        // These hold `self` strongly (see the note above); clearing them is
        // what actually ends the retain, so the picker and its window list are
        // released instead of leaking once per press of record.
        model.onStart = nil
        model.onCancel = nil
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        windowTimer?.invalidate()
        windowTimer = nil
        pointerTimer?.invalidate()
        pointerTimer = nil
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
        hotKeys.removeAll()            // releases Return/Esc back to other apps
        panels.forEach { $0.orderOut(nil) }
        panels.removeAll()
        NSCursor.arrow.set()
        cont.resume(returning: target)
    }
}

// MARK: - One screen's overlay

struct PickerScreenView: View {
    @ObservedObject var model: RecordingPickerModel
    let screenFrame: CGRect
    let displayID: CGDirectDisplayID
    let displayName: String
    let scale: CGFloat

    private let dimOpacity = 0.45

    /// Named so the bar can report its frame in this screen's own space.
    static let space = "trackshot.picker.screen"

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                dimLayer(size: geo.size)
                decorations(size: geo.size)
                if model.mode == .area, let rect = localArea { areaControls(rect) }
                if model.barScreen == displayID { barLayer(size: geo.size) }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .coordinateSpace(name: Self.space)
            .onPreferenceChange(BarFrameKey.self) { rect in
                // Screens that don't draw the bar report the empty default.
                guard rect.width > 1, rect.height > 1 else { return }
                let global = self.global(rect)
                if model.barRect != global { model.barRect = global }
            }
        }
        .ignoresSafeArea()
    }

    // MARK: Geometry

    private func local(_ p: CGPoint) -> CGPoint {
        CGPoint(x: p.x - screenFrame.minX, y: screenFrame.maxY - p.y)
    }
    private func local(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX - screenFrame.minX, y: screenFrame.maxY - r.maxY,
               width: r.width, height: r.height)
    }
    private func global(_ p: CGPoint) -> CGPoint {
        CGPoint(x: p.x + screenFrame.minX, y: screenFrame.maxY - p.y)
    }
    private func global(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX + screenFrame.minX, y: screenFrame.maxY - r.maxY,
               width: r.width, height: r.height)
    }

    /// A global rect clipped to this screen, in view coordinates.
    private func localClip(_ g: CGRect?) -> CGRect? {
        guard let g else { return nil }
        let clipped = g.intersection(screenFrame)
        guard !clipped.isNull, clipped.width > 1, clipped.height > 1 else { return nil }
        return local(clipped)
    }

    /// The highlighted region clipped to this screen, in view coordinates.
    private var localHighlight: CGRect? { localClip(model.highlight) }

    /// The selected area, but only while it belongs to this screen.
    private var localArea: CGRect? {
        guard model.draftArea == nil, let g = model.area,
              g.intersects(screenFrame) else { return nil }
        return local(g)
    }

    private var highlightRadius: CGFloat {
        switch model.mode {
        case .fullScreen: return 14
        case .window:     return 10
        case .area:       return 6
        }
    }

    // MARK: Layers

    private func dimLayer(size: CGSize) -> some View {
        let hi = localHighlight
        return Path { p in
            p.addRect(CGRect(origin: .zero, size: size))
            if let hi {
                p.addRoundedRect(in: hi, cornerSize: CGSize(width: highlightRadius, height: highlightRadius))
            }
        }
        .fill(Color.black.opacity(dimOpacity), style: FillStyle(eoFill: true))
        .contentShape(Rectangle())
        .gesture(pickGesture)
    }

    @ViewBuilder
    private func decorations(size: CGSize) -> some View {
        ZStack(alignment: .topLeading) {
            if let hi = localHighlight {
                RoundedRectangle(cornerRadius: highlightRadius, style: .continuous)
                    .strokeBorder(Color.recordRed, lineWidth: model.mode == .fullScreen ? 4 : 2.5)
                    .frame(width: hi.width, height: hi.height)
                    .offset(x: hi.minX, y: hi.minY)
                    .shadow(color: .black.opacity(0.45), radius: 6)

                if model.mode == .area {
                    sizeBadge(for: hi)
                } else if model.mode == .window, let w = model.selectedWindow ?? model.hoveredWindow {
                    windowChip(w, in: hi, pinned: model.selectedWindow != nil)
                } else if model.mode == .fullScreen {
                    screenChip(in: hi, pinned: model.pinnedDisplay == displayID)
                }
            } else if model.mode == .fullScreen {
                screenChip(in: CGRect(origin: .zero, size: size), pinned: false)
                    .opacity(0.45)
            } else if model.mode == .area {
                Text("Drag to select an area")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.white.opacity(0.75))
                    .frame(width: size.width, height: size.height)
            }
        }
        .allowsHitTesting(false)
    }

    private func barLayer(size: CGSize) -> some View {
        // Keep the bar clear of the selection: it drops to the bottom normally
        // and jumps to the top when the selection reaches down there. Measured
        // against `placementHighlight`, which — unlike the drawn highlight —
        // cannot depend on where the bar itself ended up.
        let hi = localClip(model.placementHighlight)
        let bottomBusy = hi.map { $0.maxY > size.height - 190 && $0.minX < size.width - 60 } ?? false
        return VStack {
            if bottomBusy { bar; Spacer() }
            else { Spacer(); bar }
        }
        .padding(.vertical, 42)
        .frame(width: size.width, height: size.height)
    }

    private var bar: some View {
        RecordingPickerBar(model: model)
            .background(GeometryReader { proxy in
                Color.clear.preference(key: BarFrameKey.self,
                                       value: proxy.frame(in: .named(PickerScreenView.space)))
            })
    }

    // MARK: Badges

    private func sizeBadge(for hi: CGRect) -> some View {
        let g = model.draftArea ?? model.area ?? .zero
        let px = CaptureTarget.evenPixelSize(g.size, scale: Double(scale))
        let above = hi.minY > 34
        return Text(verbatim: "\(px.width) × \(px.height)")
            .font(.system(size: 12, weight: .semibold, design: .monospaced))
            .foregroundStyle(.white)
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(.black.opacity(0.8), in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(0.14)))
            .fixedSize()
            .offset(x: hi.midX - 52, y: above ? hi.minY - 32 : hi.maxY + 10)
    }

    private func windowChip(_ w: CapturableWindow, in hi: CGRect, pinned: Bool) -> some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                if let icon = w.icon {
                    Image(nsImage: icon).resizable().frame(width: 22, height: 22)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(w.appName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                    if !w.title.isEmpty {
                        Text(w.title)
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.6))
                            .lineLimit(1)
                    }
                }
            }
            pickPrompt(pinned: pinned, noun: "window")
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(maxWidth: 320)
        .background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(.white.opacity(0.14)))
        .fixedSize()
        // Centred on the window, so a click on the chip lands on the window
        // itself (the chip lets clicks through) and acts on it.
        .frame(width: hi.width, height: hi.height)
        .offset(x: hi.minX, y: hi.minY)
    }

    /// What a click on this pick does. Once pinned, the red pill is its Start
    /// button: a click anywhere on the pinned pick starts the take, the pill
    /// included, since the chips let clicks through to the pick beneath.
    @ViewBuilder
    private func pickPrompt(pinned: Bool, noun: String) -> some View {
        if pinned {
            VStack(spacing: 6) {
                HStack(spacing: 7) {
                    Image(systemName: "record.circle.fill").font(.system(size: 14, weight: .bold))
                    Text("Start Recording").font(.system(size: 13.5, weight: .bold))
                    PickerKeyCap(key: "↩", lit: true)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 16).padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color.recordRed))
                .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(.white.opacity(0.35), lineWidth: 1))
                Text("Click another \(noun) to switch")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.55))
            }
        } else {
            Text("Click to select this \(noun)")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.7))
        }
    }

    private func screenChip(in hi: CGRect, pinned: Bool) -> some View {
        // What the take will really be — without the menu bar when it's hidden.
        let recorded = NSScreen.screen(withDisplayID: displayID).map(CaptureTarget.recordedRegion(of:))
            ?? screenFrame
        let px = CaptureTarget.evenPixelSize(recorded.size, scale: Double(scale))
        return VStack(spacing: 6) {
            Image(systemName: "display")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.white)
            Text(displayName)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
            Text(verbatim: "\(px.width) × \(px.height)")
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.white.opacity(0.6))
            pickPrompt(pinned: pinned, noun: "screen")
                .padding(.top, 6)
        }
        .padding(.horizontal, 22).padding(.vertical, 16)
        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(.white.opacity(0.14)))
        .fixedSize()
        // A little above centre, clear of the bar at the bottom.
        .frame(width: hi.width, height: hi.height)
        .offset(x: hi.minX, y: hi.minY - 60)
    }

    // MARK: Area move + resize

    @ViewBuilder
    private func areaControls(_ r: CGRect) -> some View {
        // Invisible interior: dragging inside the selection moves it.
        Rectangle()
            .fill(Color.white.opacity(0.001))
            .frame(width: max(1, r.width), height: max(1, r.height))
            .offset(x: r.minX, y: r.minY)
            .gesture(moveGesture)

        ForEach(AreaHandle.all) { handle in
            Circle()
                .fill(.white)
                .overlay(Circle().stroke(Color.recordRed, lineWidth: 1.5))
                .frame(width: 11, height: 11)
                .shadow(color: .black.opacity(0.4), radius: 2)
                .contentShape(Rectangle().size(width: 26, height: 26).offset(x: -7.5, y: -7.5))
                .offset(x: r.minX + r.width * handle.unitX - 5.5,
                        y: r.minY + r.height * handle.unitY - 5.5)
                .gesture(resizeGesture(handle))
        }
    }

    private var moveGesture: some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .local)
            .onChanged { v in
                let base = model.dragOrigin ?? model.area ?? .zero
                model.dragOrigin = base
                let moved = base.offsetBy(dx: v.translation.width, dy: -v.translation.height)
                model.area = CaptureTarget.clampArea(moved, to: screenFrame)
                model.areaDisplay = displayID
            }
            .onEnded { _ in model.dragOrigin = nil }
    }

    private func resizeGesture(_ handle: AreaHandle) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .local)
            .onChanged { v in
                let base = model.dragOrigin ?? model.area ?? .zero
                model.dragOrigin = base
                model.area = CaptureTarget.clampArea(
                    handle.resize(base, dx: v.translation.width, dy: -v.translation.height),
                    to: screenFrame)
                model.areaDisplay = displayID
            }
            .onEnded { _ in model.dragOrigin = nil }
    }

    // MARK: Picking

    /// One gesture for every mode: a drag draws an area, and a click (a drag
    /// that barely moved) pins the screen or window under the pointer; a click
    /// on the pinned one starts the take. Starting on the first click left no
    /// way to reach the bar's toggles or Start on another screen: the pick
    /// followed the pointer there and the take moved with it. An area always
    /// needs Start, because it is meant to be nudged into place first.
    private var pickGesture: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { v in
                guard model.mode == .area else { return }
                let r = CaptureTarget.normalizedRect(from: global(v.startLocation), to: global(v.location))
                guard r.width > 4 || r.height > 4 else { return }
                let clipped = r.intersection(screenFrame)
                model.draftArea = clipped.isNull ? nil : clipped
            }
            .onEnded { v in
                let moved = hypot(v.translation.width, v.translation.height)
                switch model.mode {
                case .area:
                    if moved > 6, let draft = model.draftArea,
                       draft.width >= CaptureTarget.minAreaSide,
                       draft.height >= CaptureTarget.minAreaSide {
                        model.area = CaptureTarget.clampArea(draft, to: screenFrame)
                        model.areaDisplay = displayID
                        model.barDisplay = displayID
                    }
                    model.draftArea = nil
                case .fullScreen:
                    // `moved <= 6`: a stray drag is not a pick. The bar swallows
                    // its own clicks, but never start a take from under it.
                    guard moved <= 6, !model.isPointerOverBar else { return }
                    if model.pinnedDisplay == displayID { model.onStart?(); return }
                    model.pinnedDisplay = displayID
                    model.selectedDisplay = displayID
                    model.barDisplay = displayID       // Start sits on the pinned screen
                case .window:
                    guard moved <= 6, !model.isPointerOverBar,
                          let w = CaptureTarget.topmost(model.windows, at: global(v.location))
                    else { return }
                    if model.selectedWindow?.id == w.id { model.onStart?(); return }
                    model.selectedWindow = w
                    model.barDisplay = NSScreen.screen(containing: w.frame)?.displayID ?? displayID
                }
            }
    }
}

/// Carries the control bar's frame from wherever it is laid out up to the
/// screen view, which converts it to global points for pointer hit-testing.
private struct BarFrameKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next.width > 1, next.height > 1 { value = next }
    }
}

/// The eight resize grips of an area selection. `unitX/unitY` are positions in
/// the selection's own box (0 = left/top, 1 = right/bottom) — the same space
/// SwiftUI lays the grips out in.
struct AreaHandle: Identifiable {
    let id: String
    let unitX: CGFloat
    let unitY: CGFloat

    static let all: [AreaHandle] = [
        AreaHandle(id: "tl", unitX: 0,   unitY: 0),
        AreaHandle(id: "t",  unitX: 0.5, unitY: 0),
        AreaHandle(id: "tr", unitX: 1,   unitY: 0),
        AreaHandle(id: "r",  unitX: 1,   unitY: 0.5),
        AreaHandle(id: "br", unitX: 1,   unitY: 1),
        AreaHandle(id: "b",  unitX: 0.5, unitY: 1),
        AreaHandle(id: "bl", unitX: 0,   unitY: 1),
        AreaHandle(id: "l",  unitX: 0,   unitY: 0.5),
    ]

    /// Applies a drag to the edges this grip owns. `dx`/`dy` are in **global**
    /// points (y up), so a grip on the visual top moves `maxY`.
    func resize(_ rect: CGRect, dx: CGFloat, dy: CGFloat) -> CGRect {
        var minX = rect.minX, maxX = rect.maxX
        var minY = rect.minY, maxY = rect.maxY
        if unitX == 0 { minX += dx }
        if unitX == 1 { maxX += dx }
        if unitY == 0 { maxY += dy }      // visual top  = global maxY
        if unitY == 1 { minY += dy }      // visual bottom = global minY
        return CGRect(x: min(minX, maxX), y: min(minY, maxY),
                      width: abs(maxX - minX), height: abs(maxY - minY))
    }
}

// MARK: - Control bar

/// The floating bar: what to record, the take's audio/camera switches, and the
/// red Start button. Every control is hand-drawn — the panel never becomes key,
/// and AppKit renders system-styled controls in a washed-out inactive style
/// there (a dark button on a dark bar, effectively invisible).
struct RecordingPickerBar: View {
    @ObservedObject var model: RecordingPickerModel

    @AppStorage("recordSystemAudio") private var systemAudio = true
    @AppStorage("recordMicrophone") private var microphone = false
    @AppStorage("recordCamera") private var camera = false
    @AppStorage("countdownSeconds") private var countdownSeconds = 3

    private var canStart: Bool { model.target != nil }

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                modePicker
                divider
                HStack(spacing: 6) {
                    toggle("speaker.wave.2.fill", "speaker.slash.fill", on: $systemAudio,
                           help: "Record system audio")
                    if CaptureEngine.supportsMicrophoneCapture {
                        toggle("mic.fill", "mic.slash.fill", on: $microphone, help: "Record microphone")
                    }
                    toggle("video.fill", "video.slash.fill", on: $camera, help: "Record camera")
                    countdownButton
                }
                divider
                Button(action: { model.onCancel?() }) {
                    HStack(spacing: 6) {
                        Text("Cancel")
                            .font(.system(size: 13, weight: .medium))
                        PickerKeyCap(key: "esc", lit: false)
                    }
                    .foregroundStyle(.white.opacity(0.75))
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Cancel (Esc)")
                startButton
            }
            Text(model.target?.summary ?? model.mode.hint)
                .font(.system(size: 11.5))
                .foregroundStyle(.white.opacity(0.6))
                .lineLimit(1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .background(.black.opacity(0.88), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(.white.opacity(0.14)))
        .shadow(color: .black.opacity(0.5), radius: 24, y: 8)
        .fixedSize()
        // Without this only the rounded background is hit-testable, and a click
        // in one of the four corner lunes falls straight through to the
        // start-on-click gesture underneath — right next to the Start button.
        .contentShape(Rectangle())
    }

    private var divider: some View {
        Rectangle().fill(.white.opacity(0.14)).frame(width: 1, height: 28)
    }

    private var modePicker: some View {
        HStack(spacing: 3) {
            ForEach(CaptureMode.allCases) { mode in
                ModePill(mode: mode, selected: model.mode == mode) {
                    model.mode = mode
                    if mode == .window { model.refreshWindows() }
                    if mode == .fullScreen, model.selectedDisplay == nil {
                        model.selectedDisplay = model.hoveredDisplay
                    }
                }
            }
        }
        .padding(3)
        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func toggle(_ onSymbol: String, _ offSymbol: String,
                        on: Binding<Bool>, help: String) -> some View {
        Button { on.wrappedValue.toggle() } label: {
            Image(systemName: on.wrappedValue ? onSymbol : offSymbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(on.wrappedValue ? Color.white : Color.white.opacity(0.42))
                .frame(width: 34, height: 30)
                .background(on.wrappedValue ? Color.white.opacity(0.16) : Color.white.opacity(0.05),
                            in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private var countdownButton: some View {
        Button {
            let steps = [0, 3, 5, 10]
            let i = steps.firstIndex(of: countdownSeconds) ?? 1
            countdownSeconds = steps[(i + 1) % steps.count]
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "timer").font(.system(size: 12, weight: .medium))
                Text(countdownSeconds == 0 ? "Off" : "\(countdownSeconds)s")
                    .font(.system(size: 12, weight: .medium, design: .rounded))
            }
            .foregroundStyle(countdownSeconds == 0 ? Color.white.opacity(0.42) : Color.white)
            .frame(width: 52, height: 30)
            .background(countdownSeconds == 0 ? Color.white.opacity(0.05) : Color.white.opacity(0.16),
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Countdown before recording starts")
    }

    private var startButton: some View {
        Button { if canStart { model.onStart?() } } label: {
            HStack(spacing: 7) {
                Image(systemName: "record.circle.fill").font(.system(size: 14, weight: .bold))
                Text("Start Recording").font(.system(size: 13.5, weight: .bold))
                PickerKeyCap(key: "↩", lit: canStart)
            }
            .foregroundStyle(canStart ? Color.white : Color.white.opacity(0.45))
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(canStart ? Color.recordRed : Color.white.opacity(0.12)))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(.white.opacity(canStart ? 0.35 : 0.08), lineWidth: 1))
            .shadow(color: Color.recordRed.opacity(canStart ? 0.5 : 0), radius: 10, y: 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canStart)
        .help(canStart ? "Start recording — or press Return without leaving the screen you're on"
                       : "Choose what to record first")
    }
}

/// The key that does the same as the button it sits in. Return and Esc work
/// whichever app is in front, so the pointer can stay on the pick.
private struct PickerKeyCap: View {
    let key: String
    let lit: Bool

    var body: some View {
        Text(key)
            .font(.system(size: 11, weight: .semibold, design: .rounded))
            .foregroundStyle(.white.opacity(lit ? 0.9 : 0.55))
            .padding(.horizontal, 5).padding(.vertical, 1.5)
            .background(.white.opacity(lit ? 0.22 : 0.1),
                        in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }
}

private struct ModePill: View {
    let mode: CaptureMode
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: mode.symbol).font(.system(size: 12, weight: .semibold))
                Text(mode.title).font(.system(size: 12.5, weight: .semibold))
            }
            .foregroundStyle(selected ? Color.black : Color.white.opacity(hovering ? 0.95 : 0.7))
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(selected ? Color.white : Color.white.opacity(hovering ? 0.1 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

extension Color {
    /// TrackShot's record red — the same vivid tone as the brand mark, chosen
    /// explicitly so it never renders in an inactive/washed-out system style.
    static let recordRed = Color(red: 0.93, green: 0.16, blue: 0.16)
}
