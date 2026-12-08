import XCTest
import AVFoundation
import CoreImage
@testable import TrackShot

/// Short smoke: real pipeline on a real session (first ~60s incl. text overlays)
/// at default caller QoS — verifies the paced loop completes without decoder
/// deaths. Skips when the session isn't on this machine.
final class ExportSmokeTests: XCTestCase {
    func testShortExportSmoke() async throws {
        let folder = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Movies/TrackShot/2026-07-16 16.38.49")
        guard FileManager.default.fileExists(atPath: folder.appendingPathComponent("capture.mov").path) else {
            throw XCTSkip("smoke session not on this machine")
        }
        let session = RecordingSession(folderURL: folder)
        let events = try session.loadEvents()
        let edit = session.loadEdit()
        var kept = edit?.keptRanges ?? [KeptRange(start: 0, end: events.meta.duration)]
        kept = kept.compactMap { r in
            r.start >= 70 ? nil : KeptRange(start: r.start, end: min(r.end, 70), speed: r.speed)
        }
        let built = try await ClipCompositionBuilder.build(
            asset: AVURLAsset(url: session.videoURL), keptRanges: kept,
            fullDuration: events.meta.duration,
            cameraAsset: session.hasCamera ? AVURLAsset(url: session.cameraURL) : nil,
            cameraDelay: events.meta.cameraDelay ?? 0)
        var settings = ComposeSettings()
        settings.cameraEnabled = session.hasCamera
        settings.zoomSegments = edit?.zoomSegments ?? []
        settings.layoutSegments = edit?.layoutSegments ?? []
        settings.textSegments = edit?.textSegments ?? []
        let composer = FrameComposer(events: events, settings: settings,
                                     ciContext: CIContext(options: [.cacheIntermediates: false,
                                                                    .priorityRequestLow: true]))
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("smoke-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: out) }
        var options = ExportOptions()
        options.fps = 60
        try await ExportRenderer().export(
            composition: built.composition, clipMap: built.clipMap,
            composer: composer, options: options,
            cameraTrackID: built.cameraTrackID, audioMix: built.audioMix,
            to: out) { _ in }
        // Truncated kept ranges: [0,43] + [61.47,70] ≈ 51.5s of output.
        let dur = try await AVURLAsset(url: out).load(.duration).seconds
        XCTAssertGreaterThan(dur, 50, "export should cover the truncated range")
    }
}
