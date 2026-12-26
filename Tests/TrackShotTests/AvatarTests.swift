import AVFoundation
import CoreImage
import XCTest
@testable import TrackShot

final class AvatarTests: XCTestCase {
    // MARK: Lip sync

    /// A buzzing voice shaped by two resonances: a crude vowel.
    private func vowel(_ f1: Double, _ f2: Double, seconds: Double, gain: Double = 0.3) -> [Float] {
        let rate = MouthTrack.sampleRate, pitch = 120.0
        var out = [Double](repeating: 0, count: Int(seconds * rate))
        for h in 1...60 {
            let f = Double(h) * pitch
            let a = 1 / (1 + pow((f - f1) / 90, 2)) + 0.6 / (1 + pow((f - f2) / 120, 2)) + 0.002
            for i in out.indices { out[i] += a * sin(2 * .pi * f * Double(i) / rate + Double(h * h)) }
        }
        let peak = out.map(abs).max() ?? 1
        return out.map { Float($0 / peak * gain) }
    }
    private func silence(_ s: Double) -> [Float] { [Float](repeating: 0, count: Int(s * MouthTrack.sampleRate)) }

    private func pose(_ track: MouthTrack, _ t: Double) -> AvatarPose {
        var p = AvatarPose()
        track.apply(at: t, to: &p)
        return p
    }

    func testMouthFollowsVowels() {
        // a · i · u, half a second each with pauses between.
        let samples = silence(0.5) + vowel(800, 1250, seconds: 0.5) + silence(0.5)
            + vowel(290, 2300, seconds: 0.5) + silence(0.5) + vowel(310, 750, seconds: 0.5) + silence(0.5)
        let track = MouthTrack.analyse(samples)
        let a = pose(track, 0.75), i = pose(track, 1.75), u = pose(track, 2.75)
        for t in [0.2, 1.25, 2.25, 3.2] { XCTAssertLessThan(pose(track, t).open, 0.05, "shut in the pause at \(t)") }
        XCTAssertGreaterThan(a.open, 0.6)
        XCTAssertGreaterThan(a.open, i.open + 0.2)
        XCTAssertGreaterThan(a.open, u.open + 0.2)
        XCTAssertGreaterThan(i.wide, 0.7)
        XCTAssertLessThan(u.wide, 0.3)
    }

    func testMouthShutsBrieflyBetweenSyllables() {
        let ba = vowel(800, 1250, seconds: 0.25)
        let track = MouthTrack.analyse(silence(0.3) + ba + silence(0.08) + ba + silence(0.3))
        XCTAssertGreaterThan(pose(track, 0.42).open, 0.4)
        XCTAssertLessThan(pose(track, 0.56).open, 0.2, "the lips meet for the b")
        XCTAssertGreaterThan(pose(track, 0.72).open, 0.4)
    }

    func testQuietAndLoudVoicesMoveAlike() {
        func open(_ gain: Double) -> Double {
            pose(MouthTrack.analyse(silence(0.3) + vowel(700, 1200, seconds: 0.5, gain: gain) + silence(0.3)), 0.55).open
        }
        XCTAssertEqual(open(0.05), open(0.5), accuracy: 0.05)
    }

    func testSilenceAndNothingKeepTheMouthShut() {
        XCTAssertEqual(MouthTrack.analyse(silence(1)).open.max(), 0)
        XCTAssertEqual(MouthTrack.analyse([]).open.max(), 0)
        XCTAssertEqual(pose(MouthTrack.analyse(silence(1)), 99), AvatarPose())
    }

    // MARK: Packs

    /// Grey character; the mouth cells go from black (shut) to white (open), the eyes are green.
    private func makePack() throws -> AvatarPack {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("avatar-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        func png(_ name: String, _ w: Int, _ h: Int, _ draw: (CGContext) -> Void) throws {
            let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            draw(c)
            try NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!
                .write(to: folder.appendingPathComponent(name))
        }
        try png("base.png", 200, 100) { $0.setFillColor(gray: 0.5, alpha: 1); $0.fill(CGRect(x: 60, y: 0, width: 80, height: 100)) }
        try png("mouth.png", 40 * 3, 20) { c in
            for i in 0..<3 { c.setFillColor(gray: CGFloat(i) / 2, alpha: 1); c.fill(CGRect(x: i * 40, y: 0, width: 40, height: 20)) }
        }
        try png("eyes.png", 80, 10) { $0.setFillColor(red: 0, green: 1, blue: 0, alpha: 1); $0.fill(CGRect(x: 0, y: 0, width: 80, height: 10)) }
        try Data(##"{"name":"Test","size":[200,100],"background":["#FF0000","#FF0000"],"mouth":{"rect":[80,60,40,20],"open":3,"wide":1},"eyes":{"rect":[80,20,40,10],"frames":2}}"##.utf8)
            .write(to: folder.appendingPathComponent("avatar.json"))
        return try XCTUnwrap(AvatarPack.load(folder))
    }

    private func grey(_ image: CIImage, _ x: Double, _ yFromTop: Double) -> (r: Double, g: Double) {
        var px = [UInt8](repeating: 0, count: 4)
        CIContext().render(image, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: x, y: 100 - yFromTop, width: 1, height: 1),
                           format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        return (Double(px[0]) / 255, Double(px[1]) / 255)
    }

    func testFrameShowsTheRightMouth() throws {
        let art = try XCTUnwrap(AvatarArt(makePack()))
        XCTAssertEqual(grey(art.frame(AvatarPose(open: 0)), 100, 70).g, 0, accuracy: 0.05)
        XCTAssertEqual(grey(art.frame(AvatarPose(open: 1)), 100, 70).g, 1, accuracy: 0.05)
        let still = art.frame(AvatarPose())
        XCTAssertEqual(grey(still, 100, 25).g, 1, accuracy: 0.05, "eyes")
        XCTAssertEqual(grey(still, 5, 50).r, 1, accuracy: 0.05, "its own background")
        XCTAssertEqual(still.extent, CGRect(x: 0, y: 0, width: 200, height: 100))
        XCTAssertEqual(grey(art.frame(AvatarPose(), over: CIImage(color: .green).cropped(to: art.extent)), 5, 50).r, 0, accuracy: 0.05)
    }

    func testBrokenPacksAreRefused() throws {
        var pack = try makePack()
        pack.mouth.rect = [180, 60, 40, 20]
        XCTAssertFalse(pack.isSound)
        pack.mouth.rect = [1]
        XCTAssertNil(AvatarArt(pack))
        pack = try makePack()
        pack.size = []
        XCTAssertFalse(pack.isSound)
        pack = try makePack()
        pack.mouth.open = 7   // the sheet has three
        XCTAssertNil(AvatarArt(pack))
        XCTAssertNil(AvatarPack.load(URL(fileURLWithPath: "/nonexistent")))
    }

    // MARK: Performance

    func testAvatarSpeaksTheTakesAndOnlyWhereTheyAreHeard() throws {
        let art = try XCTUnwrap(AvatarArt(makePack()))
        let steady = MouthTrack(open: .init(repeating: 1, count: 1000), wide: .init(repeating: 0.5, count: 1000),
                                energy: .init(repeating: 1, count: 1000))
        let segments = [VoiceoverSegment(start: 1, end: 3, file: "a", fileOffset: 0, fileDuration: 2),
                        VoiceoverSegment(start: 5, end: 7, file: "a", fileOffset: 0, fileDuration: 2)]
        let clips = [KeptRange(start: 0, end: 4), KeptRange(start: 4, end: 10, speed: 2)]
        let p = AvatarPerformer(art: art, segments: segments, takes: ["a": steady], recording: nil, clips: clips)
        XCTAssertEqual(p.pose(at: 0.5).open, 0)
        XCTAssertEqual(p.pose(at: 2).open, 1)
        XCTAssertEqual(p.pose(at: 3.5).open, 0)
        XCTAssertEqual(p.pose(at: 6).open, 0, "sped-up clips are silent")
        let own = AvatarPerformer(art: art, segments: [VoiceoverSegment(start: 1, end: 3)], takes: [:], recording: steady, clips: [])
        XCTAssertEqual(own.pose(at: 5).open, 1, "the recording's own voice")
        XCTAssertEqual(own.pose(at: 2).open, 0, "a muted stretch")
    }

    func testBlinksAreShortAndRegular() {
        let steps = stride(from: 0.0, to: 60, by: 0.01).map(AvatarPerformer.blink)
        XCTAssertEqual(steps.max(), 1)
        let share = Double(steps.filter { $0 > 0.5 }.count) / Double(steps.count)
        XCTAssertGreaterThan(share, 0.015)
        XCTAssertLessThan(share, 0.08)
    }

    func testComposerDrawsTheAvatarInTheBubble() throws {
        let performer = AvatarPerformer(art: try XCTUnwrap(AvatarArt(makePack())), segments: [], takes: [:], recording: nil, clips: [])
        let meta = SessionMeta(pixelWidth: 640, pixelHeight: 400, scale: 1, duration: 5, createdAt: Date(), cameraDelay: nil)
        let events = EventsFile(meta: meta, samples: [], clicks: [])
        var settings = ComposeSettings()
        settings.background = .none
        settings.cameraShape = .circle
        settings.cameraPosition = .bottomRight
        let source = CIImage(color: .blue).cropped(to: CGRect(x: 0, y: 0, width: 640, height: 400))
        func reds(_ avatar: AvatarPerformer?) -> Int {
            let c = FrameComposer(events: events, settings: settings, avatar: avatar)
            let w = Int(c.canvasW), h = Int(c.canvasH)
            var px = [UInt8](repeating: 0, count: w * h * 4)
            c.ciContext.render(c.compose(source: source, at: 1), toBitmap: &px, rowBytes: w * 4, bounds: c.canvasRect,
                               format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
            return stride(from: 0, to: px.count, by: 4).filter { px[$0] > 240 && px[$0 + 1] < 20 && px[$0 + 2] < 20 }.count
        }
        XCTAssertEqual(reds(nil), 0)
        XCTAssertGreaterThan(reds(performer), 500)
        settings.cameraEnabled = false
        XCTAssertEqual(reds(performer), 0)
    }
}
