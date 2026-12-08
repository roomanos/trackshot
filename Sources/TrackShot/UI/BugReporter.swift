import AppKit

/// User-initiated bug reporting. No telemetry, no third-party SDK, no backend:
/// the app assembles a diagnostics report and opens a pre-filled email; nothing
/// is sent until the user presses Send in their mail client. Also detects when
/// the app crashed last session (via the OS crash reports) and offers to send it.
@MainActor
final class BugReporter {
    static let shared = BugReporter()

    static let supportEmail = "info@roomanos.com"

    // MARK: - Report dialog

    /// Show the "Report a Bug" dialog. `crashFile`, if set, attaches an OS crash
    /// report and frames the dialog around that crash.
    func presentReportDialog(crashFile: URL? = nil) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = crashFile == nil ? "Report a Bug" : "TrackShot quit unexpectedly"
        alert.informativeText = crashFile == nil
            ? "Describe what happened. TrackShot will attach its version, your macOS/hardware, and a recent activity log. Nothing is sent until you press Send in Mail."
            : "Sorry about that. Sending the crash report (plus what you were doing) helps us fix it fast. Nothing is sent until you press Send in Mail."
        alert.addButton(withTitle: "Compose Email…")
        alert.addButton(withTitle: "Cancel")

        let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 360, height: 96))
        field.isEditable = true
        field.font = .systemFont(ofSize: 12)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 360, height: 96))
        scroll.documentView = field
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        alert.accessoryView = scroll
        alert.window.initialFirstResponder = field

        if alert.runModal() == .alertFirstButtonReturn {
            compose(userText: field.string, crashFile: crashFile)
        }
    }

    // MARK: - Crash detection

    /// On launch, look for OS crash reports for TrackShot newer than the last one
    /// we saw; if any, offer to send it. Uses the crash file as ground truth, so
    /// a normal force-quit never produces a false "you crashed" prompt.
    func checkForCrashes() {
        let d = UserDefaults.standard
        let lastSeen = d.double(forKey: "diag.lastCrashSeen")
        let reportsDir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/DiagnosticReports", isDirectory: true)
        guard let items = try? FileManager.default.contentsOfDirectory(
                at: reportsDir, includingPropertiesForKeys: [.creationDateKey]) else { return }

        let crashes = items.filter {
            let n = $0.lastPathComponent.lowercased()
            return n.hasPrefix("trackshot") && (n.hasSuffix(".ips") || n.hasSuffix(".crash"))
        }
        let newest = crashes
            .compactMap { url -> (URL, Date)? in
                guard let date = try? url.resourceValues(forKeys: [.creationDateKey]).creationDate else { return nil }
                return (url, date)
            }
            .filter { $0.1.timeIntervalSince1970 > lastSeen }
            .max(by: { $0.1 < $1.1 })

        guard let (file, date) = newest else { return }
        d.set(date.timeIntervalSince1970, forKey: "diag.lastCrashSeen")
        // Give the UI a beat to settle before interrupting.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.presentReportDialog(crashFile: file)
        }
    }

    // MARK: - Compose

    private func compose(userText: String, crashFile: URL?) {
        let report = buildReport(userText: userText, crashFile: crashFile)
        let subject = "TrackShot bug report — v\(Self.appVersion)"

        // Preferred: a real compose window (lets us attach the crash report).
        var items: [Any] = [report]
        if let crashFile { items.append(crashFile as NSURL) }
        if let service = NSSharingService(named: .composeEmail), service.canPerform(withItems: items) {
            service.recipients = [Self.supportEmail]
            service.subject = subject
            service.perform(withItems: items)
            return
        }

        // Fallback: mailto with an inline (truncated) body. Also copy the full
        // report to the clipboard so the user can paste everything if needed.
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
        let body = report.count > 1800 ? String(report.prefix(1800)) + "\n\n…(full report copied to your clipboard — paste here)" : report
        var comps = URLComponents()
        comps.scheme = "mailto"
        comps.path = Self.supportEmail
        comps.queryItems = [URLQueryItem(name: "subject", value: subject),
                            URLQueryItem(name: "body", value: body)]
        if let url = comps.url { NSWorkspace.shared.open(url) }
    }

    private func buildReport(userText: String, crashFile: URL?) -> String {
        let desc = userText.trimmingCharacters(in: .whitespacesAndNewlines)
        var out = """
        --- What happened ---
        \(desc.isEmpty ? "(no description)" : desc)

        --- Environment ---
        TrackShot \(Self.appVersion) (\(Self.appBuild))
        macOS \(ProcessInfo.processInfo.operatingSystemVersionString)
        Model: \(Self.hardwareModel) · \(Self.archName) · \(Self.memoryGB) GB RAM
        Locale: \(Locale.current.identifier)

        """
        if let crashFile {
            out += "Crash report attached: \(crashFile.lastPathComponent)\n\n"
        }
        out += "--- Recent activity ---\n\(Diagnostics.recent(lines: 120))\n"
        return out
    }

    // MARK: - Environment helpers

    static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    }
    static var appBuild: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
    }
    static var hardwareModel: String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var chars = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.model", &chars, &size, nil, 0)
        return String(cString: chars)
    }
    static var memoryGB: Int {
        Int((Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824).rounded())
    }
    static var archName: String {
        #if arch(arm64)
        return "Apple Silicon"
        #else
        return "Intel"
        #endif
    }
}
