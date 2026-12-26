import SwiftUI
import ServiceManagement

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettings()
                .tabItem { Label("General", systemImage: "gearshape") }
            RecordingSettings()
                .tabItem { Label("Recording", systemImage: "record.circle") }
            AssistantSettings()
                .tabItem { Label("AI Assistants", systemImage: "sparkles") }
            AboutSettings()
                .tabItem { Label("About", systemImage: "info.circle") }
        }
        .frame(width: 460, height: 380)
    }
}

private struct GeneralSettings: View {
    @AppStorage("launchAtLogin") private var launchAtLogin = false
    @AppStorage("countdownSeconds") private var countdownSeconds = 3
    @AppStorage("appTheme") private var appTheme = "system"

    var body: some View {
        Form {
            Picker("Appearance", selection: $appTheme) {
                Text("System").tag("system")
                Text("Light").tag("light")
                Text("Dark").tag("dark")
            }
            .pickerStyle(.segmented)
            .onChange(of: appTheme) { _, v in applyAppTheme(v) }
            Toggle("Launch at login", isOn: $launchAtLogin)
                .onChange(of: launchAtLogin) { _, on in
                    setLaunchAtLogin(on)
                }
            Picker("Countdown before recording", selection: $countdownSeconds) {
                Text("Off").tag(0)
                Text("3 seconds").tag(3)
                Text("5 seconds").tag(5)
                Text("10 seconds").tag(10)
            }
            LabeledContent("Record shortcut") {
                Text("⌘⇧R").foregroundStyle(.secondary)
            }
            LabeledContent("Recordings folder") {
                Button("Show in Finder") {
                    NSWorkspace.shared.open(RecordingSession.libraryURL)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { launchAtLogin = (SMAppService.mainApp.status == .enabled) }
    }

    private func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            // Reflect the real state if the toggle failed.
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        }
    }
}

private struct RecordingSettings: View {
    @AppStorage("recordSystemAudio") private var recordSystemAudio = true
    @AppStorage("recordMicrophone") private var recordMicrophone = false
    @AppStorage("hideNotificationsWhileRecording") private var hideNotifications = true
    @AppStorage("hideMenuBarWhileRecording") private var hideMenuBar = true
    @AppStorage("askCaptureTarget") private var askCaptureTarget = true

    var body: some View {
        Form {
            Toggle("Choose what to record before each recording", isOn: $askCaptureTarget)
            Text("The record buttons open the area picker — full screen, a single window, or an area you drag out. ⌘⇧R skips it and starts right away on the screen or window under the pointer (or your last area). Turn this off to have the buttons skip the picker too.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Toggle("Record system audio by default", isOn: $recordSystemAudio)
            if CaptureEngine.supportsMicrophoneCapture {
                Toggle("Record microphone by default", isOn: $recordMicrophone)
            } else {
                Text("Microphone recording requires macOS 15 or later.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Toggle("Hide notifications while recording", isOn: $hideNotifications)
            Text("Notification banners (and desktop widgets) are kept out of your recordings. macOS also silences banners on screen while the display is being captured, unless allowed in System Settings → Notifications.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Toggle("Hide the menu bar in full-screen recordings", isOn: $hideMenuBar)
            Text("Full-screen recordings start just below the menu bar, so its icons, clock and the notch strip stay out of the video. Menus you open still show, and a menu bar set to hide automatically isn't cut. Recording an app in full screen on an external display? Turn this off to keep the app's top edge. Area and window recordings are unaffected.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
    }
}

private struct AssistantSettings: View {
    @AppStorage(AutomationServer.enabledKey) private var enabled = false
    @State private var copied = false

    private var command: String {
        "claude mcp add trackshot -- \"\(Bundle.main.executablePath ?? "")\" --mcp"
    }

    var body: some View {
        Form {
            Toggle("Let AI assistants record web demos", isOn: $enabled)
                .onChange(of: enabled) { _, _ in AutomationServer.shared.applyPreference() }
            Text("An assistant you connect over MCP can open web pages in a TrackShot browser window, film them with its own pointer, edit the result and export it. It can also see and change the projects in your library. It can’t record your screen, camera or microphone, and it never moves your mouse.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("Sites you sign in to in that window stay signed in, so an assistant can use them too.")
                .font(.caption)
                .foregroundStyle(.secondary)
            LabeledContent("Connect Claude Code") {
                Button(copied ? "Copied" : "Copy Command") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(command, forType: .string)
                    copied = true
                }
            }
            .disabled(!enabled)
        }
        .formStyle(.grouped)
    }
}

private struct AboutSettings: View {
    private var version: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        return "Version \(v) (\(b))"
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                AppIconBadge(size: 56)
                VStack(alignment: .leading, spacing: 2) {
                    Text("TrackShot").font(.title2.bold())
                    Text(version).font(.callout).foregroundStyle(.secondary)
                    Text("Free and open-source screen recording — a Roomanos project.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                VStack(spacing: 6) {
                    Button {
                        BugReporter.shared.presentReportDialog()
                    } label: {
                        Label("Report a Bug…", systemImage: "ladybug")
                    }
                    Button("Contact Support") {
                        if let url = URL(string: "mailto:\(BugReporter.supportEmail)") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
            }
            HStack(spacing: 14) {
                Link(destination: ProjectLinks.repository) {
                    Label("Source Code on GitHub", systemImage: "chevron.left.forwardslash.chevron.right")
                }
                Link("MIT License", destination: ProjectLinks.license)
                Link("Report an Issue", destination: ProjectLinks.issues)
            }
            .font(.caption)
            Divider()
            Text("What's New")
                .font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(ReleaseNotes.all) { note in
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 8) {
                                Text("Version \(note.version)")
                                    .font(.subheadline.weight(.semibold))
                                Text(note.date)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                            }
                            ForEach(note.highlights, id: \.self) { line in
                                HStack(alignment: .top, spacing: 6) {
                                    Text("•").foregroundStyle(.secondary)
                                    Text(line)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .font(.caption)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 6)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(24)
    }
}
