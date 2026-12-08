import XCTest
import AVFoundation
@testable import TrackShot

/// Verifies importing an external video builds a valid, editable session:
/// the picked file lands as a readable capture.mov and a synthetic events.json
/// is written with the probed dimensions/duration and empty capture data.
/// Headless — no screen-recording permission. Exercises the real-world path of
/// picking an `.mp4` (which is copied under the `capture.mov` name).
final class ImportVideoTests: XCTestCase {
    let W = 640
    let H = 480
    let dur = 2.0
    let fps = 30.0

    /// Writes a tiny solid-color H.264 .mp4 to `url`.
    private func makeMP4(at url: URL) async throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: W,
            AVVideoHeightKey: H
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: W,
                kCVPixelBufferHeightKey as String: H
            ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for i in 0..<Int(dur * fps) {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pb)
            guard let pb else { XCTFail("no pixel buffer"); return }
            CVPixelBufferLockBaseAddress(pb, [])
            if let base = CVPixelBufferGetBaseAddress(pb) {
                memset(base, Int32((i * 8) % 255), CVPixelBufferGetDataSize(pb))
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            let pts = CMTime(seconds: Double(i) / fps, preferredTimescale: 600)
            XCTAssertTrue(adaptor.append(pb, withPresentationTime: pts))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }

    func testImportBuildsValidEditableSession() async throws {
        let src = FileManager.default.temporaryDirectory
            .appendingPathComponent("import-src-\(UUID().uuidString).mp4")
        try await makeMP4(at: src)
        defer { try? FileManager.default.removeItem(at: src) }

        let session = try await RecordingSession.importVideo(from: src)
        defer { session.delete() }   // clean up the folder created in the library

        // The picked file landed as capture.mov and is a readable video.
        XCTAssertTrue(FileManager.default.fileExists(atPath: session.videoURL.path))
        let vtracks = try await AVURLAsset(url: session.videoURL).loadTracks(withMediaType: .video)
        XCTAssertFalse(vtracks.isEmpty, "the copied capture.mov should expose a video track")

        // events.json decodes with the probed meta and empty capture data.
        let events = try session.loadEvents()
        XCTAssertEqual(events.meta.pixelWidth, W)
        XCTAssertEqual(events.meta.pixelHeight, H)
        XCTAssertEqual(events.meta.duration, dur, accuracy: 0.5)
        XCTAssertEqual(events.meta.scale, 1)
        XCTAssertTrue(events.samples.isEmpty, "imported video has no mouse samples")
        XCTAssertTrue(events.clicks.isEmpty, "imported video has no clicks")
        XCTAssertNil(events.cursorShapes)
        XCTAssertNil(events.cursorTrack)
        XCTAssertNil(events.keystrokes)

        // Friendly default name = source filename (no extension).
        XCTAssertEqual(session.customName, src.deletingPathExtension().lastPathComponent)

        // loadAll() would surface it (has both capture.mov + events.json).
        XCTAssertTrue(FileManager.default.fileExists(atPath: session.eventsURL.path))
    }

    func testImportRejectsNonVideoFile() async throws {
        let bogus = FileManager.default.temporaryDirectory
            .appendingPathComponent("not-a-video-\(UUID().uuidString).mp4")
        try Data("definitely not a video".utf8).write(to: bogus)
        defer { try? FileManager.default.removeItem(at: bogus) }

        do {
            let s = try await RecordingSession.importVideo(from: bogus)
            s.delete()
            XCTFail("importing a non-video file should throw")
        } catch {
            // expected: no video track / unreadable
        }
    }
}
