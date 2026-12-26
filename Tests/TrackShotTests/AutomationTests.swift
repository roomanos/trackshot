import XCTest
import AVFoundation
@testable import TrackShot

final class AutomationTests: XCTestCase {
    private func step(_ json: String) throws -> DemoStep {
        try JSONDecoder().decode(DemoStep.self, from: Data(json.utf8))
    }

    // MARK: Shot list

    func testStepsReportWhatIsMissing() throws {
        XCTAssertNil(try step(#"{"action":"click","text":"Pricing"}"#).problem())
        XCTAssertNil(try step(#"{"action":"move","x":10,"y":20}"#).problem())
        XCTAssertNotNil(try step(#"{"action":"click"}"#).problem())
        XCTAssertNotNil(try step(#"{"action":"click","x":10}"#).problem())
        XCTAssertNotNil(try step(#"{"action":"type","selector":"input"}"#).problem())
        XCTAssertNotNil(try step(#"{"action":"press","key":"f13"}"#).problem())
        XCTAssertNotNil(try step(#"{"action":"scroll"}"#).problem())
        XCTAssertThrowsError(try step(#"{"action":"explode"}"#))
    }

    func testOnlyWebAddressesAreOpened() {
        XCTAssertEqual(WebAddress.parse("example.com")?.absoluteString, "https://example.com")
        XCTAssertEqual(WebAddress.parse("localhost:3000/a")?.absoluteString, "http://localhost:3000/a")
        for bad in ["file:///etc/passwd", "javascript:alert(1)", "data:text/html,hi", "", "https://"] {
            XCTAssertNil(WebAddress.parse(bad), bad)
        }
    }

    func testHoldIsBounded() throws {
        XCTAssertEqual(try step(#"{"action":"wait","hold":9999}"#).holdSeconds, 20)
        XCTAssertEqual(try step(#"{"action":"wait","hold":-1}"#).holdSeconds, 0)
    }

    // MARK: Pointer

    func testCursorPathStartsAndEndsOnTarget() {
        let path = CursorPath(from: CGPoint(x: 100, y: 700), to: CGPoint(x: 900, y: 80))
        XCTAssertEqual(path.point(at: 0).x, 100, accuracy: 0.001)
        XCTAssertEqual(path.point(at: 1).x, 900, accuracy: 0.001)
        XCTAssertEqual(path.point(at: 1).y, 80, accuracy: 0.001)
        XCTAssertGreaterThan(path.duration, 0.4)
        XCTAssertLessThanOrEqual(path.duration, 1.15)
        XCTAssertEqual(CursorPath(from: .zero, to: .zero).duration, 0)
        XCTAssertFalse(CursorPath(from: .zero, to: .zero).point(at: 0.5).x.isNaN)
    }

    // MARK: Edit

    func testKeptRangesCutAndSpeed() {
        let kept = DemoEdit.keptRanges(duration: 10, cuts: [2...4, 3...5], speeds: [(range: 7...9, speed: 2)])
        XCTAssertEqual(kept.map(\.start), [0, 5, 7, 9])
        XCTAssertEqual(kept.map(\.end), [2, 7, 9, 10])
        XCTAssertEqual(kept.map(\.speed), [nil, nil, 2, nil])
        XCTAssertEqual(DemoEdit.keptRanges(duration: 5, cuts: []).count, 1)
        XCTAssertTrue(DemoEdit.keptRanges(duration: 5, cuts: [0...5]).isEmpty)
    }

    func testZoomsAndCaptionsFollowTheSteps() throws {
        let steps = [try step(#"{"action":"click","text":"A","zoom":2,"caption":"First"}"#),
                     try step(#"{"action":"wait","caption":"Second"}"#),
                     try step(#"{"action":"wait"}"#)]
        let timings = [StepTiming(start: 1, end: 1.5, focus: CGPoint(x: 0.5, y: 0.25)),
                       StepTiming(start: 2, end: 2.2), StepTiming(start: 3, end: 4)]
        let zooms = DemoEdit.zooms(steps: steps, timings: timings, width: 2000, height: 1000, duration: 10)
        XCTAssertEqual(zooms.count, 1)
        XCTAssertEqual(zooms[0].targetX, 1000)
        XCTAssertEqual(zooms[0].targetY, 250)
        XCTAssertEqual(zooms[0].end, 2.2, accuracy: 0.001)
        let captions = DemoEdit.captions(steps: steps, timings: timings, duration: 10)
        XCTAssertEqual(captions.map(\.text), ["First", "Second"])
        XCTAssertEqual(captions[0].end, 2, "a caption gives way to the next one")
        XCTAssertEqual(captions[1].end, 3.8, accuracy: 0.001)
    }

    @MainActor
    func testBackgroundNames() {
        XCTAssertEqual(AutomationController.background("gradient:ocean"), .gradient("ocean"))
        XCTAssertEqual(AutomationController.background("nebula"), .animated("nebula"))
        XCTAssertEqual(AutomationController.background("none"), BackgroundChoice.none)
        XCTAssertNil(AutomationController.background("gradient:nope"))
        XCTAssertNil(AutomationController.background("image:/etc/passwd"))
    }

    // MARK: Narration

    func testNarrationSources() {
        XCTAssertEqual(Narration.source("/tmp/a b.MP3"), .file(URL(fileURLWithPath: "/tmp/a b.MP3")))
        XCTAssertEqual(Narration.source("https://example.com/a?x=1"), .web(URL(string: "https://example.com/a?x=1")!))
        for bad in ["http://example.com/a.mp3", "file:///tmp/a.mp3", "/etc/passwd", "a.mp3", "https://", ""] {
            XCTAssertNil(Narration.source(bad), bad)
        }
    }

    private func take(_ start: Double, _ duration: Double, file: String = "a") -> Narration.Placement {
        Narration.Placement(file: file, start: start, duration: duration, volume: 1.5, originalVolume: 0.2)
    }

    func testNarrationPlaysOnAcrossACut() throws {
        let clips = DemoEdit.keptRanges(duration: 20, cuts: [4...7])
        let placed = try Narration.place([take(3, 4)], clips: clips, sourceDuration: 20)
        XCTAssertEqual(placed.segments.map(\.start), [3, 7])
        XCTAssertEqual(placed.segments.map(\.fileOffset), [0, 1])
        XCTAssertEqual(placed.segments.reduce(0) { $0 + $1.duration }, 4, accuracy: 0.001)
        XCTAssertEqual(placed.segments.map(\.volume), [1.5, 1.5])
        XCTAssertEqual(placed.segments.map(\.originalVolume), [0.2, 0.2])
        XCTAssertTrue(placed.notes.isEmpty)
    }

    @MainActor
    func testNarrationIsListedAndKeptAsItWas() throws {
        let clips = DemoEdit.keptRanges(duration: 20, cuts: [4...7])
        var placed = try Narration.place([take(3, 4), take(12, 2, file: "b")], clips: clips, sourceDuration: 20).segments
        placed.append(VoiceoverSegment(start: 15, end: 16))   // a plain mute isn't a take
        let takes = AutomationController.takes(placed)
        XCTAssertEqual(takes.map(\.file), ["a", "b"])
        XCTAssertTrue(takes.allSatisfy(\.isWhole))
        XCTAssertEqual(takes[0].end, 10, accuracy: 0.001)
        let again = try Narration.place(takes, clips: clips, sourceDuration: 20).segments
        XCTAssertEqual(again.map(\.id), placed.filter(\.hasAudio).map(\.id))
    }

    func testNarrationProblemsAreReported() throws {
        let clips = DemoEdit.keptRanges(duration: 10, cuts: [], speeds: [(range: 6...8, speed: 2)])
        XCTAssertThrowsError(try Narration.place([take(1, 3), take(3, 1, file: "b")], clips: clips, sourceDuration: 10))
        XCTAssertThrowsError(try Narration.place([take(6.2, 0.5)], clips: clips, sourceDuration: 10))
        XCTAssertEqual(try Narration.place([take(9, 3)], clips: clips, sourceDuration: 10).notes.count, 1)
        XCTAssertEqual(try Narration.place([take(5, 3)], clips: clips, sourceDuration: 10).notes.count, 1)
    }

    /// A quiet file comes out louder, at its own length; a non-audio file is refused.
    func testNarrationIsLevelledAndConverted() async throws {
        let rate = 44_100.0, seconds = 2.0
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate * seconds))!
        buffer.frameLength = buffer.frameCapacity
        for i in 0..<Int(buffer.frameLength) { buffer.floatChannelData![0][i] = 0.04 * sin(Float(i) * 0.06) }
        let quiet = FileManager.default.temporaryDirectory.appendingPathComponent("quiet-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: quiet) }
        try { try AVAudioFile(forWriting: quiet, settings: format.settings).write(from: buffer) }()

        let made = try await Narration.prepare(quiet.path, level: true)
        defer { try? FileManager.default.removeItem(at: made.url) }
        XCTAssertEqual(made.duration, seconds, accuracy: 0.001)
        let back = try AVAudioFile(forReading: made.url)
        XCTAssertEqual(Double(back.length) / rate, seconds, accuracy: 0.06)
        let read = AVAudioPCMBuffer(pcmFormat: back.processingFormat, frameCapacity: AVAudioFrameCount(back.length))!
        try back.read(into: read)
        var sum: Float = 0
        for i in 10_000..<70_000 { sum += read.floatChannelData![0][i] * read.floatChannelData![0][i] }
        XCTAssertEqual((sum / 60_000).squareRoot(), 0.14, accuracy: 0.02)

        let fake = FileManager.default.temporaryDirectory.appendingPathComponent("fake-\(UUID().uuidString).mp3")
        defer { try? FileManager.default.removeItem(at: fake) }
        try Data("not audio".utf8).write(to: fake)
        do {
            _ = try await Narration.prepare(fake.path, level: true)
            XCTFail("text was taken for audio")
        } catch {}
    }

    func testPeaksAreRoundedNotClipped() {
        XCTAssertEqual(Narration.rounded(0.5), 0.5)
        XCTAssertLessThan(Narration.rounded(4), 0.901)
        XCTAssertGreaterThan(Narration.rounded(-4), -0.901)
        XCTAssertGreaterThan(Narration.rounded(0.8), Narration.rounded(0.7))
    }

    // MARK: Protocol

    private func reply(_ message: [String: Any]) -> [String: Any]? {
        MCPBridge.respond(to: message) { name, _ in ["content": [["type": "text", "text": name]]] }
    }

    func testProtocolBasics() throws {
        let hello = reply(["id": 1, "method": "initialize", "params": ["protocolVersion": "2025-03-26"]])
        XCTAssertEqual((hello?["result"] as? [String: Any])?["protocolVersion"] as? String, "2025-03-26")
        XCTAssertNil(reply(["method": "notifications/initialized"]), "notifications get no reply")
        XCTAssertNotNil(reply(["id": 2, "method": "nope"])?["error"])
        XCTAssertNotNil(reply(["id": 3, "method": "tools/call", "params": ["name": "rm"]])?["error"])
        let call = reply(["id": 4, "method": "tools/call", "params": ["name": "list_projects"]])
        XCTAssertNotNil(call?["result"])
    }

    func testToolListIsValidJSON() throws {
        let tools = (reply(["id": 1, "method": "tools/list"])?["result"] as? [String: Any])?["tools"] as? [[String: Any]]
        XCTAssertEqual(tools?.count, 10)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(tools ?? []))
        for tool in tools ?? [] {
            XCTAssertEqual((tool["inputSchema"] as? [String: Any])?["type"] as? String, "object")
        }
    }

    // MARK: Scrolling

    /// Some sites scroll <body> inside <html>; moving the window there changes nothing on screen.
    @MainActor
    func testScrollMovesWhatTheViewerSees() async throws {
        let styles = ["",
                      "body{overflow-x:hidden}",
                      "html,body{height:100%;overflow-x:hidden}",
                      "html,body{height:100%;overflow-x:hidden}body{padding-bottom:300px}",
                      "html{overflow:hidden;height:100%}body{height:100%;overflow-y:auto}"]
        for css in styles {
            let html = "<!doctype html><style>body{margin:0}\(css)</style><div style='height:900px'></div><button>Far down</button><div style='height:1500px'></div>"
            let stage = WebStage(size: CGSize(width: 800, height: 600), dark: nil)
            defer { stage.close() }
            try await stage.open(html: html)
            func buttonY() async throws -> Int? {
                let line = try await stage.outline().split(separator: "\n").first { $0.contains("Far down") }
                return line?.split(separator: ",").last.flatMap { Int($0.prefix { $0.isNumber }) }
            }
            let before = try await unwrap(buttonY())
            _ = try await stage.perform(step(#"{"action":"scroll","by":400}"#), quick: true)
            let after = try await unwrap(buttonY())
            XCTAssertEqual(before - after, 400, accuracy: 2, css)
        }
    }

    private func unwrap<T>(_ value: T?) throws -> T { try XCTUnwrap(value) }
}
