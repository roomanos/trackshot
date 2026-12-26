import AppKit
import QuartzCore

/// Collects the mouse position (120 Hz) and clicks while recording.
/// Timestamps use CACurrentMediaTime() (host clock) — the same clock as
/// ScreenCaptureKit sample PTS, so the two streams align exactly.
final class MouseTracker {
    private var timer: DispatchSourceTimer?
    private var monitor: Any?

    private var rawSamples: [(t: Double, x: Double, y: Double)] = []
    private var rawClicks: [(t: Double, x: Double, y: Double)] = []
    private var rawKeys: [(t: Double, text: String)] = []
    private var keyMonitor: Any?

    // Cursor-shape capture (I-beam, hand, resize, …).
    private var cursorShapes: [(image: NSImage, hotspot: NSPoint)] = []
    private var cursorSigs: [Int: Int] = [:]
    private var cursorTrack: [(t: Double, index: Int)] = []
    private var lastCursorIndex = -1
    private var tickCounter = 0

    /// The captured region in global screen points (bottom-left origin): a
    /// whole screen, a dragged-out area, or a window — which keeps moving, so
    /// this is refreshed while recording.
    private var contentRect: CGRect = .zero
    private var followWindow: CGWindowID?
    /// The video's real pixel size — passed in rather than derived from a scale
    /// factor, because the encoder rounds to even dimensions and a window's SCK
    /// frame can differ slightly from its window-server frame. Positions map
    /// through the region with SCK's own aspect-fit rule (see
    /// `CaptureTarget.videoPixel`), so a window that is moved or resized
    /// mid-take still puts the cursor in the right place — even when the resize
    /// letterboxes it inside the frame.
    private var pixelSize: CGSize = .zero

    /// Set for a take driven by the automation presenter: positions come from
    /// it instead of the user's mouse, which stays free (and unrecorded).
    private(set) var isVirtual = false
    private var virtualPosition = CGPoint(x: 0.5, y: 0.5)
    private var virtualCursor = NSCursor.arrow

    /// Where the presenter's pointer is, as a share of the frame (top-left origin).
    func setVirtual(position: CGPoint) { virtualPosition = position }
    func setVirtual(cursor: NSCursor) { virtualCursor = cursor }
    func virtualClick(at p: CGPoint) {
        guard isVirtual, timer != nil else { return }
        rawClicks.append((CACurrentMediaTime(), p.x * pixelSize.width, p.y * pixelSize.height))
    }

    func start(contentRect: CGRect, videoSize: CGSize,
               followWindow: CGWindowID? = nil, captureKeys: Bool = false, virtual: Bool = false) {
        stop()
        isVirtual = virtual
        self.contentRect = contentRect
        self.followWindow = followWindow
        self.pixelSize = videoSize
        rawSamples.removeAll()
        rawClicks.removeAll()
        rawKeys.removeAll()
        cursorShapes.removeAll()
        cursorSigs.removeAll()
        cursorTrack.removeAll()
        lastCursorIndex = -1
        tickCounter = 0

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: 1.0 / 120.0, leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            // Clamp to the recorded display so the synthetic cursor parks at the
            // edge when the mouse is on another screen (like a real capture).
            let p = self.isVirtual
                ? CGPoint(x: self.virtualPosition.x * self.pixelSize.width,
                          y: self.virtualPosition.y * self.pixelSize.height)
                : self.convert(NSEvent.mouseLocation, clamped: true)
            self.rawSamples.append((CACurrentMediaTime(), p.x, p.y))
            // Sample the on-screen cursor shape at ~30 Hz.
            self.tickCounter += 1
            if self.tickCounter % 4 == 0 {
                self.sampleCursorShape()
                self.followWindowFrame()
            }
        }
        timer.resume()
        self.timer = timer
        guard !virtual else { return }   // the user's own clicks are not part of this take

        // Global monitor only: it does not see clicks on our own UI
        // (menu popover / Stop button), which is exactly what we want —
        // those clicks should not trigger zoom in the final video.
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self else { return }
            let loc = NSEvent.mouseLocation
            // Only clicks inside what is being recorded: another display, or the
            // desktop beside a recorded window/area, must not raise a ripple.
            guard NSMouseInRect(loc, self.contentRect, false) else { return }
            let raw = self.convert(loc, clamped: false)
            self.rawClicks.append((CACurrentMediaTime(), raw.x, raw.y))
        }

        // Keystroke overlay (opt-in). Global key monitor requires Input
        // Monitoring permission; without it this simply never fires.
        if captureKeys {
            keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
                guard let self, let text = MouseTracker.describeKey(event) else { return }
                self.rawKeys.append((CACurrentMediaTime(), text))
            }
        }
    }

    func stop() {
        timer?.cancel()
        timer = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    func collectKeystrokes(zeroTime: Double, duration: Double) -> [KeyEvent]? {
        let keys = rawKeys.compactMap { k -> KeyEvent? in
            let t = k.t - zeroTime
            guard t >= 0, t <= duration + 0.5 else { return nil }
            return KeyEvent(t: t, text: k.text)
        }
        return keys.isEmpty ? nil : keys
    }

    /// Builds a compact label like "⌘C", "⇧A", "return" from a key event.
    static func describeKey(_ event: NSEvent) -> String? {
        var mods = ""
        let f = event.modifierFlags
        if f.contains(.control) { mods += "⌃" }
        if f.contains(.option) { mods += "⌥" }
        if f.contains(.shift) { mods += "⇧" }
        if f.contains(.command) { mods += "⌘" }

        let special: [UInt16: String] = [
            36: "return", 76: "enter", 48: "tab", 49: "space", 53: "esc",
            51: "delete", 117: "fwd-del", 123: "←", 124: "→", 125: "↓", 126: "↑",
            116: "pg↑", 121: "pg↓", 115: "home", 119: "end"
        ]
        let key: String
        if let s = special[event.keyCode] {
            key = s
        } else if let chars = event.charactersIgnoringModifiers, !chars.isEmpty,
                  chars.rangeOfCharacter(from: .controlCharacters) == nil {
            key = chars.uppercased()
        } else {
            return nil
        }
        return mods + key
    }

    /// Records the current system cursor, deduped by image signature.
    private func sampleCursorShape() {
        let cursor = isVirtual ? virtualCursor : (NSCursor.currentSystem ?? NSCursor.arrow)
        guard let tiff = cursor.image.tiffRepresentation else { return }
        let sig = tiff.hashValue
        let index: Int
        if let existing = cursorSigs[sig] {
            index = existing
        } else {
            index = cursorShapes.count
            cursorSigs[sig] = index
            cursorShapes.append((cursor.image, cursor.hotSpot))
        }
        if index != lastCursorIndex {
            cursorTrack.append((CACurrentMediaTime(), index))
            lastCursorIndex = index
        }
    }

    /// Captured cursor images + a normalized track. Times are relative to the
    /// first video frame. Returns `nil` if nothing usable was captured.
    func collectCursors(zeroTime: Double, duration: Double)
        -> (shapes: [(image: NSImage, hotspot: NSPoint)], track: [CursorSample])? {
        guard !cursorShapes.isEmpty, !cursorTrack.isEmpty else { return nil }
        var track = cursorTrack.map { CursorSample(t: max(0, $0.t - zeroTime), shape: $0.index) }
            .filter { $0.t <= duration + 0.5 }
        guard !track.isEmpty else { return nil }
        track[0].t = 0   // ensure a shape is active from the start
        return (cursorShapes, track)
    }

    /// After recording ends: normalizes host-clock times relative to the first video frame.
    func collect(zeroTime: Double, duration: Double) -> (samples: [MouseSample], clicks: [ClickEvent]) {
        let samples = rawSamples.compactMap { s -> MouseSample? in
            let t = s.t - zeroTime
            guard t > -0.5, t < duration + 0.5 else { return nil }
            return MouseSample(t: max(0, min(duration, t)), x: s.x, y: s.y)
        }
        let clicks = rawClicks.compactMap { c -> ClickEvent? in
            let t = c.t - zeroTime
            guard t >= 0, t <= duration else { return nil }
            return ClickEvent(t: t, x: c.x, y: c.y)
        }
        return (samples, clicks)
    }

    /// A window recording follows its window: SCK re-frames the capture when
    /// the window is moved, so the cursor mapping has to move with it.
    private func followWindowFrame() {
        guard let id = followWindow, let frame = WindowLister.frame(of: id),
              frame.width > 1, frame.height > 1, frame != contentRect else { return }
        contentRect = frame
    }

    /// Global point (bottom-left origin) -> pixel inside the captured region
    /// (top-left origin). The geometry lives in `CaptureTarget.videoPixel` so
    /// it can be tested without a screen.
    private func convert(_ loc: NSPoint, clamped: Bool) -> CGPoint {
        CaptureTarget.videoPixel(for: loc, region: contentRect,
                                 videoSize: pixelSize, clamped: clamped)
    }
}
