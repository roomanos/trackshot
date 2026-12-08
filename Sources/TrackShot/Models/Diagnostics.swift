import Foundation

/// A tiny, privacy-respecting diagnostics buffer. Records recent app events and
/// errors (export failures, capture issues, permission denials) into a bounded,
/// persisted log — attached to a bug report ONLY when the user chooses to send
/// one. Nothing ever leaves the Mac on its own.
enum Diagnostics {
    private static let queue = DispatchQueue(label: "com.trackshot.diagnostics")
    private static let maxLines = 300
    private static var buffer: [String] = []
    private static var loaded = false

    static let fileURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TrackShot", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("diagnostics.log")
    }()

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f
    }()

    /// Append one line. Cheap and thread-safe; the file is kept to `maxLines`.
    static func log(_ message: String) {
        let line = "\(stamp.string(from: Date()))  \(message)"
        queue.async {
            if !loaded {
                if let existing = try? String(contentsOf: fileURL, encoding: .utf8) {
                    buffer = existing.split(separator: "\n").map(String.init)
                }
                loaded = true
            }
            buffer.append(line)
            if buffer.count > maxLines { buffer.removeFirst(buffer.count - maxLines) }
            try? buffer.joined(separator: "\n").write(to: fileURL, atomically: true, encoding: .utf8)
        }
    }

    /// The recent log (for a bug report). Reads from disk so it survives a crash.
    static func recent(lines: Int = 300) -> String {
        let text = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? buffer.joined(separator: "\n")
        let all = text.split(separator: "\n")
        return all.suffix(lines).joined(separator: "\n")
    }
}
