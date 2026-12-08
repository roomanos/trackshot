import AppKit
import SwiftUI

/// Floating "3… 2… 1…" countdown shown over the region about to be recorded.
/// The panel belongs to our app, so it is excluded from the capture filter —
/// and recording only starts after it closes. Returns `false` if the user
/// cancels the countdown with Escape.
@MainActor
final class CountdownOverlay {
    private var panel: NSPanel?
    private var keyMonitor: Any?
    private var cancelled = false

    /// Cancels a running countdown from outside — the global ⌘⇧R hotkey, which
    /// (unlike the Esc monitors below) reaches us even when another app is
    /// frontmost, as it is when a window recording hands focus to its app.
    func cancel() { cancelled = true }

    /// True once the countdown was cancelled — checked by the caller after
    /// `run` returns, so a cancel that lands in the last instant still wins.
    var isCancelled: Bool { cancelled }

    /// `region` is the capture area in global points; the badge centres on it
    /// (so an area/window take counts down where you are looking) and is kept
    /// fully on its screen.
    @discardableResult
    func run(seconds: Int, centeredOn region: CGRect?) async -> Bool {
        guard seconds > 0 else { return true }

        guard let screen = region.flatMap({ NSScreen.screen(containing: $0) })
                ?? NSScreen.main ?? NSScreen.screens.first else {
            return true      // no displays at all: nothing to count down on
        }
        let center = region.map { CGPoint(x: $0.midX, y: $0.midY) }
            ?? CGPoint(x: screen.frame.midX, y: screen.frame.midY)

        let size: CGFloat = 240
        let bounds = screen.frame.insetBy(dx: 8, dy: 8)
        let frame = NSRect(x: min(max(center.x - size / 2, bounds.minX),
                                  max(bounds.minX, bounds.maxX - size)),
                           y: min(max(center.y - size / 2, bounds.minY),
                                  max(bounds.minY, bounds.maxY - size)),
                           width: size, height: size)

        let panel = NSPanel(contentRect: frame,
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .transient]
        self.panel = panel

        // Escape cancels the countdown. `self` is captured strongly because
        // callers use this object as a temporary (`CountdownOverlay().run(…)`):
        // with a weak capture it is already released when the key arrives, so
        // Esc silently did nothing. The monitors are removed below, so the
        // extra retain ends with the countdown.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { self.cancelled = true }   // Esc
            return event
        }
        let globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { self.cancelled = true }
        }

        for remaining in stride(from: seconds, through: 1, by: -1) {
            if cancelled { break }
            panel.contentView = NSHostingView(rootView: CountdownBadge(number: remaining, total: seconds))
            panel.orderFrontRegardless()
            // Sleep in small slices so Escape is responsive. A cancelled task
            // makes `Task.sleep` return instantly, which would otherwise race
            // the whole countdown to zero and start the take.
            for _ in 0..<20 {
                if cancelled { break }
                if Task.isCancelled { cancelled = true; break }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        panel.orderOut(nil)
        self.panel = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        keyMonitor = nil
        return !cancelled
    }
}

private struct CountdownBadge: View {
    let number: Int
    let total: Int
    @State private var appeared = false

    var body: some View {
        ZStack {
            Circle().fill(.black.opacity(0.7))
            Circle()
                .trim(from: 0, to: appeared ? 1 : 0)
                .stroke(Color.red, style: StrokeStyle(lineWidth: 8, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .padding(10)
            Text("\(number)")
                .font(.system(size: 120, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .scaleEffect(appeared ? 1 : 0.7)
                .opacity(appeared ? 1 : 0.4)
            VStack {
                Spacer()
                Text("Press Esc or ⌘⇧R to cancel")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.7))
                    .padding(.bottom, 18)
            }
        }
        .padding(20)
        .onAppear {
            appeared = false
            withAnimation(.easeOut(duration: 0.9)) { appeared = true }
        }
    }
}
