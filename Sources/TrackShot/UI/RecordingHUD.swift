import AppKit
import SwiftUI

/// On-screen recording indicator: a click-through red frame around the region
/// being recorded (a whole screen, one window, or a dragged-out area) plus a
/// small floating control (timer + Stop). Both are our own windows, and the
/// capture filter excludes TrackShot's whole app (`CaptureEngine.start`, with
/// `ensureOwnWindowsExcluded` behind it); a window or area take also keeps the
/// control outside the recorded region whenever the screen has room.
@MainActor
final class RecordingHUD {
    private var borderPanel: NSPanel?
    private var controlPanel: NSPanel?
    /// Window recordings move with their window; the frame follows at 10 Hz.
    private var followTimer: Timer?
    private var followedWindow: CGWindowID?
    private var controlSize: NSSize = .zero

    func show(target: CaptureTarget?, startedAt: Date,
              sessionName: String? = nil, onStop: @escaping () -> Void) {
        hide()
        // Never force-index NSScreen.screens: a Mac can genuinely have none
        // (the last display unplugged), and a window recording keeps running.
        let region = target?.regionRect ?? NSScreen.main?.frame
            ?? NSScreen.screens.first?.frame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
        let wholeScreen = (target?.mode ?? .fullScreen) == .fullScreen

        // --- Click-through red border ---
        // Full screen: inside the screen's own bounds (an outset would be
        // clipped). Window/area: a ring *outside* the region, so the recorded
        // content is never covered on screen.
        let border = NSPanel(contentRect: borderFrame(for: region, wholeScreen: wholeScreen),
                             styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        border.level = .screenSaver
        border.isOpaque = false
        border.backgroundColor = .clear
        border.ignoresMouseEvents = true
        border.hasShadow = false
        border.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        // Keeps it out of screenshots and other apps' screen sharing too; the
        // recording itself is guarded by the capture filter.
        border.sharingType = .none
        border.contentView = NSHostingView(rootView: RecordingBorder(
            cornerRadius: wholeScreen ? 12 : 8, lineWidth: wholeScreen ? 4 : 3))
        border.orderFrontRegardless()
        borderPanel = border

        // --- Floating control (timer + name + Stop) ---
        controlSize = NSSize(width: sessionName == nil ? 176 : 236,
                             height: sessionName == nil ? 52 : 64)
        let control = NSPanel(contentRect: NSRect(origin: controlOrigin(for: region, wholeScreen: wholeScreen),
                                                  size: controlSize),
                              styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: false)
        control.level = .screenSaver
        control.isOpaque = false
        control.backgroundColor = .clear
        control.hasShadow = true
        control.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        control.sharingType = .none
        control.contentView = NSHostingView(rootView:
            RecordingControl(startedAt: startedAt, sessionName: sessionName, onStop: onStop))
        control.orderFrontRegardless()
        controlPanel = control

        followedWindow = target?.followedWindowID
        if followedWindow != nil {
            // .common mode: a `.default`-mode timer stalls whenever the main
            // run loop is tracking (a menu open, a drag on one of our own
            // panels), and a frozen border around a window that is being moved
            // is exactly what this is here to avoid.
            let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.followWindow() }
            }
            RunLoop.main.add(timer, forMode: .common)
            followTimer = timer
        }
    }

    func hide() {
        followTimer?.invalidate()
        followTimer = nil
        followedWindow = nil
        borderPanel?.orderOut(nil)
        controlPanel?.orderOut(nil)
        borderPanel = nil
        controlPanel = nil
    }

    private func followWindow() {
        guard let id = followedWindow, let region = WindowLister.frame(of: id),
              region.width > 1, region.height > 1 else { return }
        let frame = borderFrame(for: region, wholeScreen: false)
        if borderPanel?.frame != frame { borderPanel?.setFrame(frame, display: true) }
        let origin = controlOrigin(for: region, wholeScreen: false)
        if controlPanel?.frame.origin != origin { controlPanel?.setFrameOrigin(origin) }
    }

    /// The red ring sits just outside a window/area so it never hides the very
    /// pixels being recorded; a full-screen frame has to stay inside the screen.
    private func borderFrame(for region: CGRect, wholeScreen: Bool) -> NSRect {
        wholeScreen ? region : region.insetBy(dx: -3, dy: -3)
    }

    private func controlOrigin(for region: CGRect, wholeScreen: Bool) -> NSPoint {
        // Called 10×/s while following a window — with every display unplugged
        // there is nothing to keep the pill inside, so just track the region.
        guard let screen = NSScreen.screen(containing: region)
                ?? NSScreen.main ?? NSScreen.screens.first else {
            return NSPoint(x: region.midX - controlSize.width / 2,
                           y: region.minY - controlSize.height - 14)
        }
        return Self.controlOrigin(for: region, wholeScreen: wholeScreen, controlSize: controlSize,
                                  screenFrame: screen.frame, visibleFrame: screen.visibleFrame)
    }

    /// Bottom-centre of the screen for a full-screen take. A window or area
    /// take never leans on the capture filter while the screen has room: the
    /// pill goes just below the region, else just above, else beside it — all
    /// inside the visible frame — and an area filling the whole visible frame
    /// still leaves the strip a bottom Dock sits in, so it goes there rather
    /// than over the take (an area like that once had the pill dropped
    /// into its bottom edge, and the recording showed it). Only a region with
    /// no room anywhere around it gets the pill inside, near the visible bottom.
    /// Pure, so the placement is unit-tested (`RecordingHUDPlacementTests`).
    nonisolated static func controlOrigin(for region: CGRect, wholeScreen: Bool, controlSize size: CGSize,
                                          screenFrame: CGRect, visibleFrame visible: CGRect) -> CGPoint {
        if wholeScreen {
            return CGPoint(x: screenFrame.midX - size.width / 2, y: screenFrame.minY + 40)
        }
        /// Centred on the region, but kept 8 pt inside `bounds` horizontally.
        func centredX(in bounds: CGRect) -> CGFloat {
            min(max(region.midX - size.width / 2, bounds.minX + 8),
                max(bounds.minX + 8, bounds.maxX - size.width - 8))
        }
        let gap: CGFloat = 14

        let below = region.minY - gap - size.height
        if below >= visible.minY + 8 { return CGPoint(x: centredX(in: visible), y: below) }
        let above = region.maxY + gap
        if above + size.height <= visible.maxY - 8 { return CGPoint(x: centredX(in: visible), y: above) }

        // A tall region: beside it, level with its bottom where that is visible.
        let sideY = min(max(region.minY, visible.minY + 12), visible.maxY - size.height - 8)
        let right = region.maxX + gap
        if right + size.width <= visible.maxX - 8 { return CGPoint(x: right, y: sideY) }
        let left = region.minX - gap - size.width
        if left >= visible.minX + 8 { return CGPoint(x: left, y: sideY) }

        // The Dock strip below the visible frame, centred in what is left between
        // the screen edge and the red ring (drawn 3 pt outside the region). No
        // matching strip at the top: a menu bar is never as tall as the pill,
        // which would hang half over it — under the notch on a MacBook.
        let ring: CGFloat = 3
        let bottomStrip = region.minY - ring - screenFrame.minY
        if bottomStrip >= size.height + 4 {
            return CGPoint(x: centredX(in: screenFrame),
                           y: screenFrame.minY + (bottomStrip - size.height) / 2)
        }

        return CGPoint(x: centredX(in: visible), y: visible.minY + 12)
    }
}

private struct RecordingBorder: View {
    var cornerRadius: CGFloat = 12
    var lineWidth: CGFloat = 4

    var body: some View {
        GeometryReader { geo in
            RoundedRectangle(cornerRadius: cornerRadius)
                .strokeBorder(Color.red.opacity(0.9), lineWidth: lineWidth)
                .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

private struct RecordingControl: View {
    let startedAt: Date
    var sessionName: String?
    let onStop: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                TimelineView(.periodic(from: startedAt, by: 1)) { context in
                    let elapsed = Int(max(0, context.date.timeIntervalSince(startedAt)))
                    HStack(spacing: 7) {
                        Circle().fill(.red).frame(width: 9, height: 9)
                        Text(String(format: "%02d:%02d", elapsed / 60, elapsed % 60))
                            .font(.system(.body, design: .monospaced).weight(.medium))
                            .foregroundStyle(.white)
                    }
                }
                if let sessionName {
                    // What this take will be saved as (date-time name).
                    Text("\(sessionName).mov")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 0)
            Button(action: onStop) {
                Image(systemName: "stop.fill")
                    .foregroundStyle(.white)
                    .padding(8)
                    .background(Color.red, in: Circle())
            }
            .buttonStyle(.plain)
            .help("Stop recording")
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(.white.opacity(0.12)))
    }
}
