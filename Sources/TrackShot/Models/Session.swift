import Foundation
import AVFoundation

/// One mouse position sample. Coordinates: source video pixels, top-left origin.
struct MouseSample: Codable {
    var t: Double
    var x: Double
    var y: Double
}

/// A click event. Coordinates: source video pixels, top-left origin.
struct ClickEvent: Codable {
    var t: Double
    var x: Double
    var y: Double
}

struct SessionMeta: Codable {
    var pixelWidth: Int
    var pixelHeight: Int
    var scale: Double
    var duration: Double
    var createdAt: Date
    /// Seconds to add to a source time to index into camera.mov (optional).
    var cameraDelay: Double?
}

/// A unique cursor image captured during recording (I-beam, hand, resize, …).
/// `file` is relative to the recording folder (e.g. "cursors/0.png").
struct CursorShape: Codable {
    var file: String
    var pxW: Int
    var pxH: Int
    var ptW: Double
    var ptH: Double
    var hotX: Double   // hotspot, points from top-left
    var hotY: Double
}

/// The active cursor shape at time `t` (recorded on change).
struct CursorSample: Codable {
    var t: Double
    var shape: Int
}

/// A key press captured during recording (opt-in), e.g. "⌘C", "⇧A", "esc".
struct KeyEvent: Codable {
    var t: Double
    var text: String
}

struct EventsFile: Codable {
    var meta: SessionMeta
    var samples: [MouseSample]
    var clicks: [ClickEvent]
    // Optional so recordings made before these features still decode.
    var cursorShapes: [CursorShape]?
    var cursorTrack: [CursorSample]?
    var keystrokes: [KeyEvent]?
}

/// A recording on disk: a folder containing capture.mov + events.json.
struct RecordingSession: Identifiable, Hashable {
    let folderURL: URL

    var id: String { folderURL.path }
    var videoURL: URL { folderURL.appendingPathComponent("capture.mov") }
    var cameraURL: URL { folderURL.appendingPathComponent("camera.mov") }
    var eventsURL: URL { folderURL.appendingPathComponent("events.json") }
    var editURL: URL { folderURL.appendingPathComponent("edit.json") }
    /// Cached audio loudness envelope for the waveform track (see AudioWaveform).
    /// Derived data: safe to delete, rebuilt on demand.
    var waveformURL: URL { folderURL.appendingPathComponent("waveform.json") }
    var nameURL: URL { folderURL.appendingPathComponent("name.txt") }
    var favoriteURL: URL { folderURL.appendingPathComponent("favorite") }
    var displayName: String { folderURL.lastPathComponent }

    var hasCamera: Bool { FileManager.default.fileExists(atPath: cameraURL.path) }

    /// Favorites are a marker file in the session folder, like the custom name —
    /// they survive app reinstalls and travel with the folder.
    var isFavorite: Bool { FileManager.default.fileExists(atPath: favoriteURL.path) }

    func setFavorite(_ on: Bool) {
        if on {
            FileManager.default.createFile(atPath: favoriteURL.path, contents: nil)
        } else {
            try? FileManager.default.removeItem(at: favoriteURL)
        }
    }

    /// A user-assigned name, if any.
    var customName: String? {
        guard let s = try? String(contentsOf: nameURL, encoding: .utf8) else { return nil }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func setCustomName(_ name: String?) {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            try? FileManager.default.removeItem(at: nameURL)
        } else {
            try? trimmed.write(to: nameURL, atomically: true, encoding: .utf8)
        }
    }

    var createdAt: Date {
        (try? FileManager.default.attributesOfItem(atPath: folderURL.path)[.creationDate] as? Date) ?? .distantPast
    }

    static var libraryURL: URL {
        FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TrackShot", isDirectory: true)
    }

    static func newSessionFolder() throws -> URL {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let url = libraryURL.appendingPathComponent(fmt.string(from: Date()), isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// All complete sessions (both the movie and the event data present).
    static func loadAll() -> [RecordingSession] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: libraryURL, includingPropertiesForKeys: nil) else { return [] }
        return items
            .filter {
                fm.fileExists(atPath: $0.appendingPathComponent("capture.mov").path) &&
                fm.fileExists(atPath: $0.appendingPathComponent("events.json").path)
            }
            .map { RecordingSession(folderURL: $0) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    func loadEvents() throws -> EventsFile {
        let data = try Data(contentsOf: eventsURL)
        return try JSONDecoder().decode(EventsFile.self, from: data)
    }

    func loadEdit() -> EditDocument? {
        guard let data = try? Data(contentsOf: editURL) else { return nil }
        return try? JSONDecoder().decode(EditDocument.self, from: data)
    }

    func saveEdit(_ doc: EditDocument) {
        if let data = try? JSONEncoder().encode(doc) {
            try? data.write(to: editURL)
        }
    }

    func delete() {
        try? FileManager.default.removeItem(at: folderURL)
    }
}

// MARK: - Importing an external video

extension RecordingSession {
    enum ImportError: LocalizedError {
        case noVideoTrack
        case unreadable
        var errorDescription: String? {
            switch self {
            case .noVideoTrack: return "That file doesn’t contain a video track."
            case .unreadable:   return "That video couldn’t be read — its dimensions or duration are unavailable."
            }
        }
    }

    /// Builds a session from a video the user picked, so it can be edited like a
    /// recording. An imported clip has no cursor/click capture, so events.json
    /// carries empty samples/clicks (the capture-driven effects — auto-zoom,
    /// synthetic cursor, click ripples — simply don't apply). Everything else —
    /// trim/speed, backgrounds, manual zoom, captions, music, export — works,
    /// because the whole pipeline reads the video through `videoURL` and only
    /// needs a valid `meta` (dimensions + duration).
    ///
    /// The picked file is copied (not moved) into the session folder as
    /// `capture.mov`; AVFoundation reads by content, so an `.mp4`/`.m4v` under
    /// that name plays and exports fine. Dimensions use the *displayed* size
    /// (natural size × preferred transform) so rotated phone clips get the
    /// correct portrait canvas.
    static func importVideo(from source: URL) async throws -> RecordingSession {
        let asset = AVURLAsset(url: source)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw ImportError.noVideoTrack
        }
        let naturalSize = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let displayed = naturalSize.applying(transform)
        let pxW = Int(abs(displayed.width).rounded())
        let pxH = Int(abs(displayed.height).rounded())
        let duration = try await CMTimeGetSeconds(asset.load(.duration))
        guard pxW > 0, pxH > 0, duration.isFinite, duration > 0 else {
            throw ImportError.unreadable
        }

        let folder = try newSessionFolder()
        do {
            try FileManager.default.copyItem(at: source, to: folder.appendingPathComponent("capture.mov"))
            let events = EventsFile(
                meta: SessionMeta(pixelWidth: pxW, pixelHeight: pxH, scale: 1,
                                  duration: duration, createdAt: Date(), cameraDelay: nil),
                samples: [], clicks: [],
                cursorShapes: nil, cursorTrack: nil, keystrokes: nil)
            try JSONEncoder().encode(events).write(to: folder.appendingPathComponent("events.json"))
        } catch {
            try? FileManager.default.removeItem(at: folder)   // don't leave a half-built folder
            throw error
        }
        let session = RecordingSession(folderURL: folder)
        session.setCustomName(source.deletingPathExtension().lastPathComponent)   // friendly title
        return session
    }
}
