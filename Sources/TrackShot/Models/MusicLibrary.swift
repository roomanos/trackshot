import Foundation

/// A royalty-free background-music track bundled with the app.
struct MusicTrack: Identifiable, Hashable {
    let url: URL
    var id: String { url.lastPathComponent }
    let title: String
    let artist: String
    var display: String { artist.isEmpty ? title : "\(title) · \(artist)" }
}

/// The built-in music library (Resources/Music). Discovered at runtime so
/// dropping more `.mp3`s into the folder adds them with no code change.
enum MusicLibrary {
    static let tracks: [MusicTrack] = {
        let urls = Bundle.main.urls(forResourcesWithExtension: "mp3", subdirectory: "Music") ?? []
        return urls.map { url -> MusicTrack in
            var name = url.deletingPathExtension().lastPathComponent
            // Drop a trailing "(freetouse.com)" style credit.
            if let r = name.range(of: " (", options: .backwards) { name = String(name[..<r.lowerBound]) }
            name = name.trimmingCharacters(in: .whitespaces)
            let parts = name.components(separatedBy: " - ")
            if parts.count >= 2 {
                return MusicTrack(url: url, title: parts[1...].joined(separator: " - "), artist: parts[0])
            }
            return MusicTrack(url: url, title: name, artist: "")
        }
        .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }()

    /// True when `url` points at a bundled library track.
    static func isLibrary(_ url: URL?) -> Bool {
        guard let url else { return false }
        return tracks.contains { $0.url == url }
    }
}
