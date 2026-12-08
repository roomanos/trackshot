import SwiftUI
import AVFoundation

/// Async, cached thumbnails + durations for the recent-recordings list.
@MainActor
final class ThumbnailStore: ObservableObject {
    static let shared = ThumbnailStore()

    struct Item { var image: NSImage?; var duration: Double?; var pixelSize: CGSize? }
    @Published private(set) var items: [String: Item] = [:]
    private var inFlight: Set<String> = []

    func item(for session: RecordingSession) -> Item {
        if let cached = items[session.id] { return cached }
        load(session)
        return Item(image: nil, duration: nil)
    }

    private func load(_ session: RecordingSession) {
        guard !inFlight.contains(session.id) else { return }
        inFlight.insert(session.id)
        let videoURL = session.videoURL
        let eventsURL = session.eventsURL
        let id = session.id

        Task.detached(priority: .utility) {
            // Duration + pixel size (decode just the meta header).
            var duration: Double?
            var pixelSize: CGSize?
            if let data = try? Data(contentsOf: eventsURL),
               let meta = try? JSONDecoder().decode(MetaOnly.self, from: data) {
                duration = meta.meta.duration
                pixelSize = CGSize(width: meta.meta.pixelWidth, height: meta.meta.pixelHeight)
            }
            // Thumbnail at ~1s (or the midpoint if shorter). Generated at
            // Retina size for the library grid (~320 pt cards = 640+ px);
            // the old 160 px thumbs upscaled 4× and looked blurry.
            var image: NSImage?
            let asset = AVURLAsset(url: videoURL)
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 720, height: 480)
            let at = CMTime(seconds: min(1.0, (duration ?? 2) / 2), preferredTimescale: 600)
            if let cg = try? gen.copyCGImage(at: at, actualTime: nil) {
                image = NSImage(cgImage: cg, size: .zero)
            }
            let result = Item(image: image, duration: duration, pixelSize: pixelSize)
            await MainActor.run {
                self.items[id] = result
                self.inFlight.remove(id)
            }
        }
    }

    private struct MetaOnly: Codable { let meta: SessionMeta }
}

extension RecordingSession {
    /// The date-based title (fallback when the user hasn't named the recording).
    var dateTitle: String {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f.string(from: createdAt)
    }
    /// Shown in the UI: the user's name if set, otherwise the date.
    var title: String { customName ?? dateTitle }
}

func durationString(_ seconds: Double) -> String {
    let s = Int(seconds.rounded())
    return String(format: "%d:%02d", s / 60, s % 60)
}
