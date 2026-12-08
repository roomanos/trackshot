import Foundation

/// A newer release the user can download, as advertised by the website's
/// update manifest (`/api/appcast`).
struct AppUpdate: Equatable {
    let version: String
    let date: String
    let notes: [String]
    let url: URL
}

/// Checks roomanos.com for a newer TrackShot on launch and surfaces an in-app
/// "update available" prompt. There is no auto-installer (TrackShot ships as a
/// direct-download DMG) — the prompt links to the download page. The user can
/// skip a version so it never nags about the same release twice.
@MainActor
final class UpdateChecker: ObservableObject {
    @Published var available: AppUpdate?

    private let manifestURL = URL(string: "https://roomanos.com/api/appcast")!
    private let skipKey = "skippedUpdateVersion"

    /// The running app's marketing version (e.g. "0.4.0").
    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
    }

    func check() {
        Task { await performCheck() }
    }

    func performCheck() async {
        var req = URLRequest(url: manifestURL)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = 12
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              let url = URL(string: manifest.url) else { return }

        // Only surface a strictly newer version the user hasn't skipped.
        guard Self.isNewer(manifest.version, than: Self.currentVersion) else {
            available = nil
            return
        }
        if manifest.version == UserDefaults.standard.string(forKey: skipKey) { return }
        available = AppUpdate(version: manifest.version,
                              date: manifest.date ?? "",
                              notes: manifest.notes ?? [],
                              url: url)
    }

    /// Dismiss this release for good (until an even newer one ships).
    func skip(_ version: String) {
        UserDefaults.standard.set(version, forKey: skipKey)
        available = nil
    }

    /// Hide the prompt for now (returns on the next launch/check).
    func dismiss() { available = nil }

    private struct Manifest: Decodable {
        let version: String
        let url: String
        let date: String?
        let notes: [String]?
    }

    /// Compares dotted numeric versions so "0.10.0" > "0.9.0" and
    /// "0.4.1" > "0.4.0". Non-numeric parts count as 0. Pure — safe to call off
    /// the main actor (e.g. from tests).
    nonisolated static func isNewer(_ candidate: String, than current: String) -> Bool {
        func parts(_ s: String) -> [Int] { s.split(separator: ".").map { Int($0) ?? 0 } }
        let a = parts(candidate), b = parts(current)
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }
}
