import SwiftUI
import AVFoundation
import CoreGraphics

/// First-run onboarding: introduces the app, walks through screen-recording
/// (and optional microphone) permission, and hands off to the first recording.
struct WelcomeView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @AppStorage("didOnboard") private var didOnboard = false
    @AppStorage("recordMicrophone") private var recordMicrophone = false

    @State private var step = 0
    @State private var screenGranted = CGPreflightScreenCaptureAccess()
    @State private var micStatus = AVCaptureDevice.authorizationStatus(for: .audio)

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                switch step {
                case 0: introStep.transition(.asymmetric(
                    insertion: .move(edge: .trailing).combined(with: .opacity),
                    removal: .move(edge: .leading).combined(with: .opacity)))
                case 1: permissionStep.transition(.asymmetric(
                    insertion: .move(edge: .trailing).combined(with: .opacity),
                    removal: .move(edge: .leading).combined(with: .opacity)))
                default: doneStep.transition(.asymmetric(
                    insertion: .move(edge: .trailing).combined(with: .opacity),
                    removal: .move(edge: .leading).combined(with: .opacity)))
                }
            }
            .frame(height: 380)
            .frame(maxWidth: .infinity)
            .clipped()

            HStack {
                if step > 0 {
                    Button("Back") { withAnimation(.easeInOut(duration: 0.25)) { step -= 1 } }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                PageDots(count: 3, index: step)
                Spacer()
                Button(step == 2 ? "Get Started" : "Continue") {
                    if step == 2 { finish() } else { withAnimation(.easeInOut(duration: 0.25)) { step += 1 } }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
            }
            .padding(20)
        }
        .frame(width: 540)
    }

    private var introStep: some View {
        VStack(spacing: 18) {
            AppIconBadge()
            Text("Welcome to TrackShot")
                .font(.largeTitle.bold())
            Text("Beautiful screen recordings with automatic zoom, cursor smoothing, and premium backgrounds — right from your menu bar.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 400)
            FeatureRow(icon: "cursorarrow.motionlines", text: "Auto-zooms and follows your cursor")
            FeatureRow(icon: "paintpalette", text: "Gradient backgrounds, padding & shadow")
            FeatureRow(icon: "square.and.arrow.up", text: "Export to MP4 for web, YouTube, or Reels")
        }
        .padding(30)
    }

    private var permissionStep: some View {
        VStack(spacing: 18) {
            Text("Permissions")
                .font(.title.bold())
            Text("TrackShot needs permission to record your screen. Microphone is optional.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 400)

            PermissionRow(
                title: "Screen Recording",
                granted: screenGranted,
                actionTitle: screenGranted ? "Granted" : "Allow") {
                    // Triggers the system prompt on first call.
                    _ = CGRequestScreenCaptureAccess()
                    screenGranted = CGPreflightScreenCaptureAccess()
                    if !screenGranted, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                        NSWorkspace.shared.open(url)
                    }
                }

            PermissionRow(
                title: "Microphone (optional)",
                granted: micStatus == .authorized,
                actionTitle: micStatus == .authorized ? "Granted" : "Allow") {
                    AVCaptureDevice.requestAccess(for: .audio) { ok in
                        DispatchQueue.main.async {
                            micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
                            if ok { recordMicrophone = true }
                        }
                    }
                }

            Text("You can change these anytime in System Settings → Privacy & Security.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(30)
        .onAppear { screenGranted = CGPreflightScreenCaptureAccess() }
    }

    private var doneStep: some View {
        VStack(spacing: 18) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 54))
                .foregroundStyle(.green)
            Text("You're all set")
                .font(.title.bold())
            Text("Click the TrackShot icon in the menu bar (top-right) to start recording. Look for the ◉ record icon.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 400)
            Text("Every take starts by choosing what to record — a whole screen, a single window, or an area you drag out.")
                .font(.callout)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 400)
            Text("Tip: press ⌘⇧R anywhere to start or stop a recording.")
                .font(.callout)
                .padding(10)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        }
        .padding(30)
    }

    private func finish() {
        didOnboard = true
        Task { await appState.capture.refreshDisplays() }
        dismiss()
    }
}

private struct FeatureRow: View {
    let icon: String
    let text: String
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: 28)
            Text(text)
            Spacer()
        }
        .frame(maxWidth: 360)
    }
}

private struct PermissionRow: View {
    let title: String
    let granted: Bool
    let actionTitle: String
    let action: () -> Void
    var body: some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(granted ? .green : .secondary)
            Text(title)
            Spacer()
            Button(actionTitle, action: action)
                .disabled(granted)
        }
        .frame(maxWidth: 380)
        .padding(.vertical, 4)
    }
}

private struct PageDots: View {
    let count: Int
    let index: Int
    var body: some View {
        HStack(spacing: 6) {
            ForEach(0..<count, id: \.self) { i in
                Circle()
                    .fill(i == index ? Color.primary : Color.primary.opacity(0.25))
                    .frame(width: 7, height: 7)
            }
        }
    }
}

/// The app icon rendered from the bundled .icns, falling back to an SF Symbol.
struct AppIconBadge: View {
    var size: CGFloat = 84
    var body: some View {
        Group {
            if let icon = NSApp.applicationIconImage {
                Image(nsImage: icon).resizable().interpolation(.high)
            } else {
                Image(systemName: "record.circle").resizable()
            }
        }
        .scaledToFit()
        .frame(width: size, height: size)
    }
}
