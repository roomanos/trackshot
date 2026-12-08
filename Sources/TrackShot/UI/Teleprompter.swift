import AppKit
import SwiftUI
import Combine

// MARK: - Panel

/// A borderless, non-activating floating panel that hosts the teleprompter.
/// It only becomes key while the script is being edited, so in "present" mode it
/// never steals focus from the app you're recording. It is one of our own
/// windows, so the capture filter (which excludes our whole app) keeps it out of
/// the recording; `sharingType = .none` is a second, independent guarantee.
final class TeleprompterPanel: NSPanel {
    var editable = false
    override var canBecomeKey: Bool { editable }
    override var canBecomeMain: Bool { false }
}

/// Hosting view that accepts the first mouse click, so the toolbar buttons,
/// slider and drag handles respond even when the panel is not the key window
/// (in present mode it deliberately never becomes key).
final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    required init(rootView: Content) { super.init(rootView: rootView) }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }
}

// MARK: - Model (persisted across launches)

@MainActor
final class TeleprompterModel: ObservableObject {
    private let d = UserDefaults.standard

    @Published var text: String { didSet { d.set(text, forKey: "tp.text") } }
    @Published var opacity: Double { didSet { d.set(opacity, forKey: "tp.opacity") } }
    @Published var fontSize: Double { didSet { d.set(fontSize, forKey: "tp.fontSize") } }
    @Published var autoScroll: Bool { didSet { d.set(autoScroll, forKey: "tp.autoScroll") } }
    @Published var speed: Double { didSet { d.set(speed, forKey: "tp.speed") } }
    /// Transient — not persisted.
    @Published var editing = false

    init() {
        d.register(defaults: ["tp.opacity": 0.62, "tp.fontSize": 26.0, "tp.speed": 42.0])
        text = d.string(forKey: "tp.text") ?? TeleprompterModel.placeholder
        opacity = d.double(forKey: "tp.opacity")
        fontSize = d.double(forKey: "tp.fontSize")
        autoScroll = d.bool(forKey: "tp.autoScroll")
        speed = d.double(forKey: "tp.speed")
    }

    static let placeholder = """
    Write or paste your script here.

    This panel never appears in your recording.

    • Drag the ⣿ handle to move it, the bottom-right corner to resize.
    • Scroll to read at your own pace, or press ▶ for hands-free auto-scroll.
    • Adjust opacity and text size from the toolbar.
    • Press ⌘⇧P anytime to hide or bring it back.
    """
}

// MARK: - Controller

@MainActor
final class TeleprompterController: ObservableObject {
    @Published private(set) var isVisible = false
    let model = TeleprompterModel()

    private var panel: TeleprompterPanel?
    private var cancellables = Set<AnyCancellable>()
    /// The app that was frontmost before we activated for editing, so focus can
    /// be handed back when editing ends.
    private var previouslyActiveApp: NSRunningApplication?

    // MARK: Show / hide

    func toggle() { isVisible ? hide() : show() }

    func show() {
        if panel == nil { makePanel() }
        guard let panel else { return }
        panel.alphaValue = model.opacity
        panel.orderFrontRegardless()
        isVisible = true
    }

    func hide() {
        if model.editing { endEditing() }
        panel?.orderOut(nil)
        isVisible = false
    }

    // MARK: Editing

    func beginEditing() {
        guard let panel else { return }
        previouslyActiveApp = NSWorkspace.shared.frontmostApplication
        model.editing = true
        panel.editable = true
        panel.alphaValue = 1.0                 // full contrast while typing
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func endEditing() {
        guard let panel else { return }
        model.editing = false
        panel.editable = false
        panel.alphaValue = model.opacity
        panel.resignKey()
        panel.orderFrontRegardless()
        // Hand focus back to whatever the user was recording/using.
        if let prev = previouslyActiveApp,
           prev.processIdentifier != NSRunningApplication.current.processIdentifier {
            prev.activate()
        }
        previouslyActiveApp = nil
    }

    func toggleEditing() { model.editing ? endEditing() : beginEditing() }

    // MARK: Move / resize
    // The start frame lives in the view's @GestureState (auto-resets when the
    // gesture ends or is cancelled), so a dropped `.onEnded` can't leave a stale
    // anchor that jumps the next drag.

    var panelFrame: CGRect { panel?.frame ?? .zero }

    func applyMove(from start: CGRect, by t: CGSize) {
        guard let panel else { return }
        var f = start
        f.origin.x = start.origin.x + t.width
        f.origin.y = start.origin.y - t.height   // SwiftUI +y is down; AppKit +y is up
        panel.setFrame(f, display: true)
    }

    func applyResize(from start: CGRect, by t: CGSize) {
        guard let panel else { return }
        let newW = max(Self.minSize.width, start.width + t.width)
        let newH = max(Self.minSize.height, start.height + t.height)
        var f = start
        f.size = CGSize(width: newW, height: newH)
        f.origin.x = start.origin.x
        f.origin.y = start.maxY - newH            // keep the top-left corner pinned
        panel.setFrame(f, display: true)
    }

    func persistFrame() {
        guard let f = panel?.frame else { return }
        UserDefaults.standard.set("\(f.origin.x),\(f.origin.y),\(f.size.width),\(f.size.height)",
                                  forKey: "tp.frame")
    }

    // MARK: Window construction / geometry

    private static let minSize = CGSize(width: 340, height: 150)

    private func makePanel() {
        let panel = TeleprompterPanel(contentRect: savedFrame() ?? defaultFrame(),
                                      styleMask: [.borderless, .nonactivatingPanel],
                                      backing: .buffered, defer: false)
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.sharingType = .none
        panel.minSize = Self.minSize
        panel.alphaValue = model.opacity
        panel.contentView = FirstMouseHostingView(rootView:
            TeleprompterView(controller: self, model: model))
        self.panel = panel

        // Live-apply opacity while dragging the slider (window alpha, not view).
        model.$opacity
            .receive(on: RunLoop.main)
            .sink { [weak self] value in
                guard let self, let panel = self.panel, !self.model.editing else { return }
                panel.alphaValue = max(0.15, value)
            }
            .store(in: &cancellables)
    }

    private func savedFrame() -> CGRect? {
        guard let s = UserDefaults.standard.string(forKey: "tp.frame") else { return nil }
        let p = s.split(separator: ",").compactMap { Double($0) }
        guard p.count == 4 else { return nil }
        let rect = CGRect(x: p[0], y: p[1], width: p[2], height: p[3])
        // Only restore if it still lands on a connected screen.
        guard NSScreen.screens.contains(where: { $0.frame.intersects(rect) }) else { return nil }
        return rect
    }

    private func defaultFrame() -> CGRect {
        let screen = NSScreen.main ?? NSScreen.screens[0]
        let vf = screen.visibleFrame
        let w: CGFloat = 540, h: CGFloat = 260
        // Top-centre, near the webcam, like a real teleprompter.
        return CGRect(x: vf.midX - w / 2, y: vf.maxY - h - 24, width: w, height: h)
    }
}

// MARK: - SwiftUI content

struct TeleprompterView: View {
    @ObservedObject var controller: TeleprompterController
    @ObservedObject var model: TeleprompterModel
    @State private var hovering = false
    @GestureState private var moveStart: CGRect?
    @GestureState private var resizeStart: CGRect?

    private var controlsVisible: Bool { hovering || model.editing }

    var body: some View {
        ZStack(alignment: .top) {
            // Faint dark scrim keeps white text legible over any wallpaper.
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.black.opacity(model.editing ? 0.78 : 0.5))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(.white.opacity(0.12), lineWidth: 1)
                )

            // Reports hover for the whole window even over the AppKit text view.
            HoverTracker { hovering = $0 }

            TeleprompterTextView(text: $model.text,
                                 fontSize: model.fontSize,
                                 editable: model.editing,
                                 autoScroll: model.autoScroll && !model.editing && controller.isVisible,
                                 speed: model.speed)
                .padding(.top, 40)
                .padding(.horizontal, 22)
                .padding(.bottom, 18)

            toolbar
                .opacity(controlsVisible ? 1 : 0)
                .animation(.easeInOut(duration: 0.16), value: controlsVisible)

            resizeGrip
                .opacity(controlsVisible ? 1 : 0)
                .animation(.easeInOut(duration: 0.16), value: controlsVisible)
        }
        .frame(minWidth: 340, minHeight: 150)
        .onHover { hovering = $0 }
        // A hint of the move handle even before hovering.
        .overlay(alignment: .topLeading) {
            if !controlsVisible {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.28))
                    .padding(.top, 13).padding(.leading, 18)
                    .allowsHitTesting(false)
            }
        }
    }

    // MARK: Toolbar

    private var moveGesture: some Gesture {
        DragGesture(minimumDistance: 1)
            .updating($moveStart) { _, start, _ in
                if start == nil { start = controller.panelFrame }
            }
            .onChanged { value in
                if let start = moveStart { controller.applyMove(from: start, by: value.translation) }
            }
            .onEnded { _ in controller.persistFrame() }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            // Move handle
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(0.55))
                .frame(width: 40, height: 26)
                .contentShape(Rectangle())
                .gesture(moveGesture)
                .help("Drag to move")

            iconButton(model.editing ? "checkmark.circle.fill" : "square.and.pencil",
                       tint: model.editing ? .green : .white,
                       help: model.editing ? "Done editing" : "Edit script") {
                controller.toggleEditing()
            }

            Divider().frame(height: 15).overlay(.white.opacity(0.16))

            iconButton(model.autoScroll ? "pause.fill" : "play.fill",
                       help: model.autoScroll ? "Pause auto-scroll" : "Start auto-scroll") {
                model.autoScroll.toggle()
            }
            if model.autoScroll {
                iconButton("tortoise.fill", help: "Slower") {
                    model.speed = max(12, model.speed - 12)
                }
                iconButton("hare.fill", help: "Faster") {
                    model.speed = min(220, model.speed + 12)
                }
            }

            Divider().frame(height: 15).overlay(.white.opacity(0.16))

            iconButton("textformat.size.smaller", help: "Smaller text") {
                model.fontSize = max(14, model.fontSize - 2)
            }
            iconButton("textformat.size.larger", help: "Larger text") {
                model.fontSize = min(64, model.fontSize + 2)
            }

            Spacer(minLength: 4)

            // Opacity
            HStack(spacing: 5) {
                Image(systemName: "circle.righthalf.filled")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.55))
                Slider(value: $model.opacity, in: 0.2...1.0)
                    .frame(width: 74)
                    .controlSize(.mini)
                    .help("Opacity")
            }

            iconButton("xmark", help: "Hide  (⌘⇧P)") { controller.hide() }
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(.black.opacity(0.4))
                .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(.white.opacity(0.08)))
                .padding(.horizontal, 6)
                .padding(.top, 6)
        )
    }

    private func iconButton(_ system: String,
                            tint: Color = .white,
                            help: String,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: system)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(tint.opacity(0.9))
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    // MARK: Resize grip

    private var resizeGesture: some Gesture {
        DragGesture(minimumDistance: 1)
            .updating($resizeStart) { _, start, _ in
                if start == nil { start = controller.panelFrame }
            }
            .onChanged { value in
                if let start = resizeStart { controller.applyResize(from: start, by: value.translation) }
            }
            .onEnded { _ in controller.persistFrame() }
    }

    private var resizeGrip: some View {
        VStack {
            Spacer(minLength: 0)
            HStack {
                Spacer(minLength: 0)
                Image(systemName: "arrow.down.forward")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white.opacity(0.5))
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
                    .gesture(resizeGesture)
                    .help("Drag to resize")
            }
        }
        .padding(6)
    }
}

// MARK: - Native scrolling text (manual + smooth auto-scroll + editing)

private struct TeleprompterTextView: NSViewRepresentable {
    @Binding var text: String
    var fontSize: Double
    var editable: Bool
    var autoScroll: Bool
    var speed: Double

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.verticalScrollElasticity = .allowed

        let tv = NSTextView()
        tv.isRichText = false
        tv.importsGraphics = false
        tv.drawsBackground = false
        tv.backgroundColor = .clear
        tv.textContainerInset = NSSize(width: 4, height: 8)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.allowsUndo = true
        tv.delegate = context.coordinator
        tv.string = text

        scroll.documentView = tv
        context.coordinator.textView = tv
        context.coordinator.scrollView = scroll

        apply(style: tv)
        context.coordinator.appliedFontSize = fontSize
        apply(editing: tv)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let tv = context.coordinator.textView else { return }
        // Only push text in from outside when not actively editing (avoids
        // resetting the insertion point on every keystroke).
        if !editable, tv.string != text { tv.string = text }
        // Only re-attribute the whole document when the font size actually
        // changed — not on every keystroke / slider tick.
        if context.coordinator.appliedFontSize != fontSize {
            apply(style: tv)
            context.coordinator.appliedFontSize = fontSize
        }
        apply(editing: tv)
        context.coordinator.setAutoScroll(autoScroll, speed: speed)
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        coordinator.stopAutoScroll()
    }

    private func apply(style tv: NSTextView) {
        let font = NSFont.systemFont(ofSize: CGFloat(fontSize), weight: .medium)
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.9)
        shadow.shadowBlurRadius = 5
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        let para = NSMutableParagraphStyle()
        para.lineSpacing = CGFloat(fontSize) * 0.34
        para.alignment = .left
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white,
            .shadow: shadow,
            .paragraphStyle: para,
        ]
        tv.typingAttributes = attrs
        if let storage = tv.textStorage, storage.length > 0 {
            storage.setAttributes(attrs, range: NSRange(location: 0, length: storage.length))
        }
    }

    private func apply(editing tv: NSTextView) {
        tv.isEditable = editable
        tv.isSelectable = editable
        tv.insertionPointColor = .white
        if editable, tv.window != nil, tv.window?.firstResponder !== tv {
            tv.window?.makeFirstResponder(tv)
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: TeleprompterTextView
        weak var textView: NSTextView?
        weak var scrollView: NSScrollView?
        var appliedFontSize: Double = .nan
        private var timer: Timer?
        private var running = false
        private var speed: Double = 42

        init(_ parent: TeleprompterTextView) { self.parent = parent }
        deinit { timer?.invalidate() }

        func textDidChange(_ notification: Notification) {
            guard let tv = textView else { return }
            parent.text = tv.string
        }

        func setAutoScroll(_ on: Bool, speed: Double) {
            self.speed = speed
            if on, !running { startAutoScroll() }
            else if !on, running { stopAutoScroll() }
        }

        private func startAutoScroll() {
            stopAutoScroll()
            running = true
            let t = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                self?.tick()
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }

        func stopAutoScroll() {
            timer?.invalidate()
            timer = nil
            running = false
        }

        private func tick() {
            guard running, let scroll = scrollView, let tv = textView else { return }
            let clip = scroll.contentView
            let maxY = max(0, tv.frame.height - clip.bounds.height)
            let current = clip.bounds.origin.y
            guard current < maxY - 0.5 else { return }   // reached the end
            var origin = clip.bounds.origin
            origin.y = min(maxY, current + CGFloat(speed) / 60.0)
            clip.setBoundsOrigin(origin)
            scroll.reflectScrolledClipView(clip)
        }
    }
}

// MARK: - Window-wide hover reporting

/// A transparent, click-through NSView whose tracking area reports hover for the
/// whole window — SwiftUI's `.onHover` alone misses movement over the embedded
/// AppKit text view.
private struct HoverTracker: NSViewRepresentable {
    var onHover: (Bool) -> Void

    func makeNSView(context: Context) -> NSView { Tracker(onHover) }
    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? Tracker)?.onHover = onHover
    }

    final class Tracker: NSView {
        var onHover: (Bool) -> Void
        init(_ onHover: @escaping (Bool) -> Void) {
            self.onHover = onHover
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(
                rect: .zero,
                options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited],
                owner: self))
        }
        override func mouseEntered(with event: NSEvent) { onHover(true) }
        override func mouseExited(with event: NSEvent) { onHover(false) }
        // Never intercept clicks / scrolls — purely a hover sensor.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
