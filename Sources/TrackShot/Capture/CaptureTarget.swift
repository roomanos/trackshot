import AppKit

/// What a recording captures. Chosen in the record-time picker
/// (`RecordingAreaPicker`) and carried through capture, HUD and countdown.
enum CaptureMode: String, CaseIterable, Identifiable {
    case fullScreen, window, area

    var id: String { rawValue }

    var title: String {
        switch self {
        case .fullScreen: return "Full Screen"
        case .window:     return "Window"
        case .area:       return "Area"
        }
    }

    var symbol: String {
        switch self {
        case .fullScreen: return "display"
        case .window:     return "macwindow"
        case .area:       return "rectangle.dashed"
        }
    }

    /// The one-line instruction shown in the picker bar.
    var hint: String {
        switch self {
        case .fullScreen: return "Click a screen to lock it in, then click it again or press Return to record."
        case .window:     return "Click a window to lock it in, then click it again or press Return to record."
        case .area:       return "Drag to draw the area, adjust it, then press Return or Start."
        }
    }
}

/// One capturable on-screen window. `frame` is in **AppKit global points**
/// (bottom-left origin), like `NSScreen.frame`, so it can be compared with
/// screen frames and mouse locations without further conversion.
struct CapturableWindow: Identifiable, Equatable {
    let id: CGWindowID
    let pid: pid_t
    let appName: String
    let title: String
    let frame: CGRect

    /// Window title when it has one, else the app name (many document-less
    /// windows report an empty title).
    var label: String { title.isEmpty ? appName : title }

    var icon: NSImage? { NSRunningApplication(processIdentifier: pid)?.icon }

    static func == (a: CapturableWindow, b: CapturableWindow) -> Bool {
        a.id == b.id && a.frame == b.frame && a.title == b.title
    }
}

/// The region the next recording captures.
///
/// Rects are **AppKit global points** (bottom-left origin). The conversion to
/// ScreenCaptureKit's top-left, display-local space happens in exactly one
/// place — `sourceRect(onScreen:)` — so the flip lives in a single tested spot.
enum CaptureTarget: Equatable {
    case display(CGDirectDisplayID)
    case area(display: CGDirectDisplayID, rect: CGRect)
    case window(CapturableWindow)

    /// Smallest area the picker will let you draw (points).
    static let minAreaSide: CGFloat = 80

    var mode: CaptureMode {
        switch self {
        case .display: return .fullScreen
        case .area:    return .area
        case .window:  return .window
        }
    }

    /// The display the captured region lives on (a window's display is the one
    /// holding the largest part of it).
    var displayID: CGDirectDisplayID? {
        switch self {
        case .display(let id):      return id
        case .area(let id, _):      return id
        case .window(let w):        return NSScreen.screen(containing: w.frame)?.displayID
        }
    }

    /// The captured region in global points — the red HUD border traces this,
    /// and the countdown centres on it.
    var regionRect: CGRect? {
        switch self {
        case .display(let id):      return NSScreen.screen(withDisplayID: id).map(CaptureTarget.recordedRegion(of:))
                                        ?? CaptureTarget.appKitFrame(ofDisplay: id)
        case .area(_, let rect):    return rect
        case .window(let w):        return w.frame
        }
    }

    /// Live-follow id: a window recording keeps moving with its window, so the
    /// HUD border and the cursor mapping have to track it.
    var followedWindowID: CGWindowID? {
        if case .window(let w) = self { return w.id }
        return nil
    }

    /// Short human description used in the picker bar and diagnostics.
    var summary: String {
        switch self {
        case .display(let id):
            let name = CaptureEngine.screenName(for: id) ?? "Display"
            if let screen = NSScreen.screen(withDisplayID: id) {
                let px = CaptureTarget.evenPixelSize(CaptureTarget.recordedRegion(of: screen).size,
                                                     scale: Double(screen.backingScaleFactor))
                return "\(name) · \(px.width) × \(px.height)"
            }
            return name
        case .area(_, let rect):
            return "Area · \(Int(rect.width.rounded())) × \(Int(rect.height.rounded())) pt"
        case .window(let w):
            return w.title.isEmpty ? w.appName : "\(w.appName) · \(w.title)"
        }
    }

    /// Where SCK should crop the display, in its own space: points, **top-left
    /// origin, relative to the display**. Only meaningful for `.area`.
    func sourceRect(onScreen screenFrame: CGRect) -> CGRect? {
        guard case .area(_, let rect) = self else { return nil }
        return CaptureTarget.sourceRect(for: rect, onScreen: screenFrame)
    }

    static func sourceRect(for area: CGRect, onScreen screenFrame: CGRect) -> CGRect {
        CGRect(x: area.minX - screenFrame.minX,
               y: screenFrame.maxY - area.maxY,     // AppKit bottom-left → SCK top-left
               width: area.width,
               height: area.height)
    }

    // MARK: - Pure geometry helpers (unit-tested)

    /// Window-server bounds (top-left origin, primary display at the origin)
    /// → AppKit global points (bottom-left origin).
    static func appKitRect(fromWindowServer r: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }

    /// The rectangle spanned by a drag, whichever way it was dragged.
    static func normalizedRect(from a: CGPoint, to b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y),
               width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    /// Keeps an area inside its screen and never smaller than `minAreaSide`,
    /// shrinking (not sliding) when the screen itself is tiny.
    static func clampArea(_ rect: CGRect, to screen: CGRect,
                          minSide: CGFloat = CaptureTarget.minAreaSide) -> CGRect {
        var r = rect
        r.size.width = min(max(r.width, min(minSide, screen.width)), screen.width)
        r.size.height = min(max(r.height, min(minSide, screen.height)), screen.height)
        r.origin.x = min(max(r.minX, screen.minX), screen.maxX - r.width)
        r.origin.y = min(max(r.minY, screen.minY), screen.maxY - r.height)
        return r
    }

    /// Capture dimensions in pixels — always even, because H.264/HEVC encoders
    /// reject odd dimensions.
    static func evenPixelSize(_ size: CGSize, scale: Double) -> (width: Int, height: Int) {
        let w = max(2, (Int((size.width * scale).rounded()) / 2) * 2)
        let h = max(2, (Int((size.height * scale).rounded()) / 2) * 2)
        return (w, h)
    }

    /// The frontmost window under a point. `windows` must be front-to-back,
    /// which is the order the window server reports.
    ///
    /// `NSMouseInRect`, not `CGRect.contains`: mouse coordinates run to the
    /// *inclusive* top edge (`NSEvent.mouseLocation.y` reaches exactly
    /// `frame.maxY` when the pointer is against the top of a screen), while
    /// `contains` is half-open there and would miss the top row of every
    /// window sitting flush against it.
    static func topmost(_ windows: [CapturableWindow], at point: CGPoint) -> CapturableWindow? {
        windows.first { NSMouseInRect(point, $0.frame, false) }
    }

    /// Where a screen point lands in the recorded video, in pixels with a
    /// top-left origin.
    ///
    /// ScreenCaptureKit fits the captured region into the video's fixed frame
    /// **preserving its aspect ratio**, so a window resized to a different
    /// shape mid-take is letterboxed inside that frame. Mapping through the fit
    /// box (rather than the whole frame) keeps the cursor, click ripples and
    /// auto-zoom on target. For a display or an area capture the region always
    /// matches the frame exactly, so the box is the frame and this is the plain
    /// scale conversion.
    static func videoPixel(for loc: CGPoint, region: CGRect, videoSize: CGSize,
                           clamped: Bool) -> CGPoint {
        guard region.width > 0, region.height > 0,
              videoSize.width > 0, videoSize.height > 0 else { return .zero }
        let fit = min(videoSize.width / region.width, videoSize.height / region.height)
        let boxW = region.width * fit, boxH = region.height * fit
        let ox = (videoSize.width - boxW) / 2, oy = (videoSize.height - boxH) / 2
        var x = ox + (loc.x - region.minX) * fit
        var y = oy + (region.maxY - loc.y) * fit      // AppKit y-up → video y-down
        if clamped {
            x = min(max(ox, x), ox + boxW)
            y = min(max(oy, y), oy + boxH)
        }
        return CGPoint(x: x, y: y)
    }

    /// What a full-screen take records: everything below the menu bar. The
    /// strip is whichever is taller — the space the visible frame reserves on
    /// top, or the notch's safe area. Only the top edge counts: the Dock also
    /// shrinks the visible frame, and it stays in the picture. A screen that
    /// reserves nothing on top (an auto-hiding menu bar) is recorded whole.
    /// The crop is read once and holds for the whole take.
    static func regionBelowMenuBar(screenFrame f: CGRect, visibleFrame v: CGRect,
                                   safeAreaTop: CGFloat, scale: CGFloat) -> CGRect {
        var strip = max(f.maxY - v.maxY, safeAreaTop)
        guard strip > 0, strip < f.height / 2 else { return f }
        // Videos are an even number of pixels tall, and SCK resamples a crop
        // that is taller than its frame (`scalesToFit` is off). A 25 pt menu
        // bar on a 1440 pt, 1× screen would leave 1415 rows for 1414: give
        // the strip that pixel instead, so the take stays 1:1 sharp.
        if scale > 0, Int(((f.height - strip) * scale).rounded()) % 2 != 0 {
            strip += 1 / scale
        }
        return CGRect(x: f.minX, y: f.minY, width: f.width, height: f.height - strip)
    }

    /// The part of `screen` a full-screen take records, following the "Hide
    /// menu bar" setting (`hideMenuBarWhileRecording`, on by default).
    static func recordedRegion(of screen: NSScreen) -> CGRect {
        guard UserDefaults.standard.bool(forKey: "hideMenuBarWhileRecording") else { return screen.frame }
        return regionBelowMenuBar(screenFrame: screen.frame, visibleFrame: screen.visibleFrame,
                                  safeAreaTop: screen.safeAreaInsets.top,
                                  scale: screen.backingScaleFactor)
    }

    /// A display's AppKit frame straight from CoreGraphics — the fallback for
    /// the moments when `NSScreen.screens` has not caught up with a hot-plug.
    static func appKitFrame(ofDisplay id: CGDirectDisplayID) -> CGRect? {
        let cg = CGDisplayBounds(id)
        guard !cg.isEmpty else { return nil }
        return appKitRect(fromWindowServer: cg,
                          primaryHeight: CGDisplayBounds(CGMainDisplayID()).height)
    }
}

// MARK: - Enumerating windows

enum WindowLister {
    /// Every window a user could sensibly pick, front-to-back: normal-layer,
    /// visible, big enough to record, and never one of ours (the picker's own
    /// overlays are windows too).
    static func onScreenWindows(minSide: CGFloat = 60) -> [CapturableWindow] {
        let primaryHeight = NSScreen.screens.first?.frame.maxY ?? 0
        let mine = ProcessInfo.processInfo.processIdentifier
        guard let raw = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }

        return raw.compactMap { info -> CapturableWindow? in
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let id = info[kCGWindowNumber as String] as? CGWindowID,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != mine,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: CGFloat],
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  bounds.width >= minSide, bounds.height >= minSide else { return nil }
            let alpha = info[kCGWindowAlpha as String] as? Double ?? 1
            guard alpha > 0.05 else { return nil }
            let app = info[kCGWindowOwnerName as String] as? String ?? "App"
            let title = info[kCGWindowName as String] as? String ?? ""
            return CapturableWindow(
                id: id, pid: pid, appName: app, title: title,
                frame: CaptureTarget.appKitRect(fromWindowServer: bounds, primaryHeight: primaryHeight))
        }
    }

    /// The live frame of one window (it may have been moved or resized), or nil
    /// once it is gone.
    static func frame(of id: CGWindowID) -> CGRect? {
        let primaryHeight = NSScreen.screens.first?.frame.maxY ?? 0
        guard let raw = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]],
              let info = raw.first,
              let boundsDict = info[kCGWindowBounds as String] as? [String: CGFloat],
              let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else { return nil }
        return CaptureTarget.appKitRect(fromWindowServer: bounds, primaryHeight: primaryHeight)
    }
}

// MARK: - Remembering the last choice

/// The picker opens where you left it: same mode, same area. Window picks are
/// deliberately not restored — window ids do not survive relaunches (or the
/// window being closed), so the picker asks again.
enum CaptureTargetStore {
    private static let modeKey = "captureMode"
    private static let areaKey = "captureAreaRect"        // "x y w h" in global points
    private static let areaDisplayKey = "captureAreaDisplay"

    static var mode: CaptureMode {
        get { CaptureMode(rawValue: UserDefaults.standard.string(forKey: modeKey) ?? "") ?? .fullScreen }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: modeKey) }
    }

    static func remember(_ target: CaptureTarget) {
        mode = target.mode
        if case .area(let display, let rect) = target {
            UserDefaults.standard.set("\(rect.minX) \(rect.minY) \(rect.width) \(rect.height)", forKey: areaKey)
            UserDefaults.standard.set(Int(display), forKey: areaDisplayKey)
        }
    }

    /// The remembered area, still valid only if its display is connected and it
    /// still fits on it (screens get unplugged and resolutions change).
    static var savedArea: (display: CGDirectDisplayID, rect: CGRect)? {
        guard let s = UserDefaults.standard.string(forKey: areaKey) else { return nil }
        let parts = s.split(separator: " ").compactMap { Double($0) }
        guard parts.count == 4,
              let idInt = UserDefaults.standard.object(forKey: areaDisplayKey) as? Int else { return nil }
        let id = CGDirectDisplayID(idInt)
        guard let screen = NSScreen.screen(withDisplayID: id) else { return nil }
        let rect = CGRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
        return (id, CaptureTarget.clampArea(rect, to: screen.frame))
    }

    /// The target to record when the picker is switched off in Settings.
    /// A remembered window can't be resolved, so that mode falls back to the
    /// display — the picker is how you choose a window.
    static func lastTarget(defaultDisplay: CGDirectDisplayID?) -> CaptureTarget? {
        switch mode {
        case .area:
            if let saved = savedArea { return .area(display: saved.display, rect: saved.rect) }
            return defaultDisplay.map { .display($0) }
        case .fullScreen, .window:
            return defaultDisplay.map { .display($0) }
        }
    }

    /// What ⌘⇧R records — it is the Start button, so there is no picker: the
    /// last mode, resolved where the pointer is. The screen under it, the
    /// window under it, or the remembered area. Nil when that resolves to
    /// nothing worth recording, and the caller falls back to asking.
    @MainActor
    static func targetAtPointer() -> CaptureTarget? {
        let p = NSEvent.mouseLocation
        switch mode {
        case .fullScreen:
            return NSScreen.screen(containing: p)?.displayID.map { .display($0) }
        case .window:
            // Our own windows are left out of the list, so over one of them the
            // "window under the pointer" would be whatever hides behind it.
            if NSApp.windows.contains(where: { $0.isVisible && NSMouseInRect(p, $0.frame, false) }) {
                return nil
            }
            return CaptureTarget.topmost(WindowLister.onScreenWindows(), at: p).map { .window($0) }
        case .area:
            return savedArea.map { .area(display: $0.display, rect: $0.rect) }
        }
    }
}

// MARK: - Screen lookup

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    static func screen(withDisplayID id: CGDirectDisplayID?) -> NSScreen? {
        guard let id else { return nil }
        return screens.first { $0.displayID == id }
    }

    /// The screen holding the largest part of `rect`, falling back to the one
    /// under its centre and then to the main screen.
    static func screen(containing rect: CGRect) -> NSScreen? {
        let best = screens.max { a, b in
            a.frame.intersection(rect).area < b.frame.intersection(rect).area
        }
        if let best, best.frame.intersects(rect) { return best }
        return screens.first { $0.frame.contains(CGPoint(x: rect.midX, y: rect.midY)) } ?? main
    }

    /// The screen a mouse location belongs to. `NSMouseInRect` — see
    /// `CaptureTarget.topmost`: with `CGRect.contains`, a pointer resting on a
    /// screen's top row belongs to no screen (or, when displays are stacked,
    /// to the one above it).
    static func screen(containing point: CGPoint) -> NSScreen? {
        screens.first { NSMouseInRect(point, $0.frame, false) }
    }
}

private extension CGRect {
    var area: CGFloat { isNull || isInfinite ? 0 : width * height }
}
