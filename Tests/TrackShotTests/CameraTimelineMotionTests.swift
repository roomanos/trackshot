import XCTest
@testable import TrackShot

/// The camera's *feel*, pinned with numbers.
///
/// Zoom-ins used to feel harsh: a spring released from rest hits its peak
/// acceleration on the very first frame, nearby zooms dipped out and back in,
/// and a zoom that started inside removed footage jumped in one frame at the
/// cut. These checks sample `CameraTimeline` the way the exporter does.
final class CameraTimelineMotionTests: XCTestCase {

    private let W = 3456.0, H = 2022.0

    private func events(_ duration: Double, cursor: (Double, Double) = (1728, 1011),
                        clicks: [ClickEvent] = []) -> EventsFile {
        let samples = (0...Int(duration * 60)).map { MouseSample(t: Double($0) / 60, x: cursor.0, y: cursor.1) }
        return EventsFile(meta: SessionMeta(pixelWidth: Int(W), pixelHeight: Int(H), scale: 2,
                                            duration: duration, createdAt: Date(timeIntervalSince1970: 0)),
                          samples: samples, clicks: clicks)
    }

    private func events(_ duration: Double, path: (Double) -> (Double, Double)) -> EventsFile {
        let samples = (0...Int(duration * 60)).map { i -> MouseSample in
            let t = Double(i) / 60, p = path(t)
            return MouseSample(t: t, x: p.0, y: p.1)
        }
        return EventsFile(meta: SessionMeta(pixelWidth: Int(W), pixelHeight: Int(H), scale: 2,
                                            duration: duration, createdAt: Date(timeIntervalSince1970: 0)),
                          samples: samples, clicks: [])
    }

    private func zoom(_ start: Double, _ end: Double, _ scale: Double,
                      at target: (Double, Double)? = nil) -> ZoomSegment {
        ZoomSegment(start: start, end: end, scale: scale, targetX: target?.0, targetY: target?.1)
    }

    private func times(_ a: Double, _ b: Double, fps: Double = 60) -> [Double] {
        (0...Int(((b - a) * fps).rounded())).map { a + Double($0) / fps }
    }

    /// Peak |d²(ln scale)/dt²| sampled at 60 fps — how hard the zoom accelerates.
    private func peakZoomAcceleration(_ tl: CameraTimeline, _ a: Double, _ b: Double) -> Double {
        let ln = times(a, b).map { log(tl.camera(at: $0).scale) }
        return zip(zip(ln, ln.dropFirst()), ln.dropFirst(2)).map { abs($0.0 - 2 * $0.1 + $1) * 3600 }.max() ?? 0
    }

    // MARK: Zoom-in feel

    /// The old spring peaked at ~20.7 (ln scale)/s² on the first frame of a
    /// 2.2× zoom-in. A calm zoom accelerates at under a third of that.
    func testZoomInStartsWithoutALurch() {
        for target in [(1728.0, 1011.0), (3400.0, 100.0)] {
            let tl = CameraTimeline(events: events(10), segments: [zoom(1, 5, 2.2, at: target)])
            XCTAssertLessThan(peakZoomAcceleration(tl, 0.5, 9.5), 6.0, "target \(target)")
        }
    }

    /// Gentler, but not late: at the circle-zoom level (2.2×), 90% of the zoom
    /// (in log terms) lands within a second of the zoom's start, for a centred
    /// and an edge target. Deeper zooms take longer at the same capped speed.
    func testZoomInStillArrivesWithinASecond() {
        for target in [(1728.0, 1011.0), (3400.0, 100.0)] {
            let tl = CameraTimeline(events: events(10), segments: [zoom(1, 5, 2.2, at: target)])
            let arrival = times(0, 5).first { log(tl.camera(at: $0).scale) >= 0.9 * log(2.2) }
            XCTAssertNotNil(arrival)
            XCTAssertLessThanOrEqual((arrival ?? 99) - 1, 1.0, "target \(target)")
        }
    }

    /// A one-second manual zoom still reaches its level before it ends, and is
    /// fully back out soon after.
    func testShortZoomReachesItsLevel() {
        let tl = CameraTimeline(events: events(6), segments: [zoom(1, 2, 2.5)])
        XCTAssertGreaterThanOrEqual(tl.camera(at: 1.95).scale, 2.3)
        XCTAssertEqual(tl.camera(at: 3.6).scale, 1, accuracy: 0.05)
    }

    /// The on-screen speed of the far corner of the frame stays under one view
    /// width per second for an edge target (the old engine swept it at 1.72).
    func testEdgeZoomDoesNotSweepTheFrame() {
        let tl = CameraTimeline(events: events(10), segments: [zoom(1, 5, 2.2, at: (3400, 100))])
        let ts = times(0.5, 9.5)
        var peak = 0.0
        for (a, b) in zip(ts, ts.dropFirst()) {
            let p = tl.camera(at: a), q = tl.camera(at: b)
            for (u, v) in [(0.0, 0.0), (1.0, 0.0), (0.0, H / W), (1.0, H / W)] {
                // A view-corner position in source px at `p`, re-projected into view `q`.
                let sx = p.cx - W / (2 * p.scale) + u * W / p.scale
                let sy = p.cy - H / (2 * p.scale) + v * W / p.scale
                let u2 = (sx - (q.cx - W / (2 * q.scale))) * q.scale / W
                let v2 = (sy - (q.cy - H / (2 * q.scale))) * q.scale / W
                peak = max(peak, hypot(u2 - u, v2 - v) * 60)
            }
        }
        XCTAssertLessThan(peak, 1.0)
    }

    /// While zooming in, the target slides steadily to where it ends up — never
    /// away and back (no two-stage "swoop").
    func testTargetMovesOneWayWhileZoomingIn() {
        let tl = CameraTimeline(events: events(8), segments: [zoom(1, 6, 2.2, at: (2400, 800))])
        let shares = times(0.5, 3).map { t -> Double in
            let c = tl.camera(at: t)
            return (2400 - (c.cx - W / (2 * c.scale))) * c.scale / W
        }
        for (a, b) in zip(shares, shares.dropFirst()) { XCTAssertLessThanOrEqual(b, a + 1e-9) }
        XCTAssertEqual(shares.last ?? 0, 0.5, accuracy: 0.01, "a reachable target ends centred")
    }

    // MARK: Nearby zooms

    func testNoDipBetweenCloseZooms() {
        for gap in [0.1, 1.5] {
            let tl = CameraTimeline(events: events(10), segments: [
                zoom(1, 3, 2.2, at: (2400, 800)), zoom(3 + gap, 6.5, 2.2, at: (2600, 900))])
            let low = times(3, 3 + gap + 0.5).map { tl.camera(at: $0).scale }.min() ?? 0
            XCTAssertGreaterThanOrEqual(low, 2.2 * 0.99, "gap \(gap) s")
        }
    }

    /// A shallower zoom inside a longer, deeper one must not pull the camera
    /// out to its level and back in again.
    func testNoDipForAShallowerZoomInsideADeeperOne() {
        let tl = CameraTimeline(events: events(10), segments: [zoom(1, 9, 2.2), zoom(3, 5, 1.8)])
        XCTAssertGreaterThanOrEqual(times(2.5, 7.5).map { tl.camera(at: $0).scale }.min() ?? 0, 2.2 * 0.99)
    }

    /// Small cursor movements inside the dead zone leave the camera still.
    func testDeadZoneHoldsTheCameraStill() {
        let ev = events(10) { t in (1728 + 60 * sin(6 * .pi * t), 1011 + 40 * cos(4.6 * .pi * t)) }
        let tl = CameraTimeline(events: ev, segments: [zoom(1, 9, 2.0)])
        let frames = times(4, 8).map { tl.camera(at: $0) }
        let cx = frames.map(\.cx), cy = frames.map(\.cy)
        XCTAssertLessThan((cx.max() ?? 0) - (cx.min() ?? 0), 1)
        XCTAssertLessThan((cy.max() ?? 0) - (cy.min() ?? 0), 1)
    }

    /// A zoom opening just after an earlier zoom-out — before that one has
    /// fully settled — still aims first and reaches its level, however far
    /// across the frame its focus is.
    func testZoomRightAfterAZoomOutStillReachesItsLevel() {
        for start in [7.76, 7.8, 7.9] {
            let tl = CameraTimeline(events: events(12), segments: [
                zoom(1, 4, 3.0, at: (3400, 100)), zoom(4.2, 5.0, 3.0, at: (100, 1900)),
                zoom(start, start + 1.5, 3.0, at: (3400, 100))])
            let peak = times(start, start + 1.5).map { log(tl.camera(at: $0).scale) }.max() ?? 0
            XCTAssertGreaterThanOrEqual(peak, 0.9 * log(3.0), "zoom starting at \(start) s")
        }
    }

    func testZoomsFarApartStillZoomOut() {
        let tl = CameraTimeline(events: events(10), segments: [
            zoom(1, 3, 2.2, at: (2400, 800)), zoom(6.5, 8.5, 2.2, at: (2600, 900))])
        XCTAssertLessThanOrEqual(times(3, 6).map { tl.camera(at: $0).scale }.min() ?? 9, 1.02)
    }

    /// Merged zooms keep their own levels: a later, deeper zoom does not reach
    /// back and deepen an earlier one.
    func testMergedZoomsKeepTheirOwnLevels() {
        let tl = CameraTimeline(events: events(10), segments: [
            zoom(1, 3, 1.8, at: (1728, 1011)), zoom(4, 7, 2.2, at: (1728, 1011))])
        XCTAssertEqual(tl.camera(at: 2.7).scale, 1.8, accuracy: 0.03)
        XCTAssertEqual(tl.camera(at: 6.5).scale, 2.2, accuracy: 0.03)
        XCTAssertGreaterThanOrEqual(times(2.7, 6.5).map { tl.camera(at: $0).scale }.min() ?? 0, 1.8 * 0.99)
    }

    func testPanInsideAZoomIsSpeedLimited() {
        let tl = CameraTimeline(events: events(10), segments: [
            zoom(1, 4, 2.2, at: (2400, 800)), zoom(4, 7, 2.2, at: (900, 800))])
        let ts = times(3.5, 7, fps: 30)
        let peak = zip(ts, ts.dropFirst()).map { a, b -> Double in
            let p = tl.camera(at: a), q = tl.camera(at: b)
            return hypot(q.cx - p.cx, q.cy - p.cy) / (W / sqrt(p.scale * q.scale)) * 30
        }.max() ?? 0
        XCTAssertLessThanOrEqual(peak, 0.65)
    }

    // MARK: Cuts

    /// A zoom that begins inside removed footage eases in after the cut instead
    /// of appearing fully zoomed in the first frame after it.
    func testZoomStartingInsideACutDoesNotJump() {
        let kept = [KeptRange(start: 0, end: 4), KeptRange(start: 6, end: 12)]
        let ev = events(12)
        let tl = CameraTimeline(events: ev, segments: [zoom(5, 9, 2.2, at: (2400, 800))], keptRanges: kept)
        let map = ClipMap(ranges: kept, fullDuration: 12)
        let outs = times(0, map.outputDuration - 0.02)
        let ln = outs.map { log(tl.camera(at: map.sourceTime(forOutput: $0)).scale) }
        let step = zip(ln, ln.dropFirst()).map { abs($1 - $0) }.max() ?? 0
        XCTAssertLessThan(step, 0.05, "largest one-frame zoom change")
    }

    /// The early start never reaches back across a cut: the last frames of the
    /// previous clip stay unzoomed. A split (nothing removed) is not a cut.
    func testAnticipationStopsAtACutButNotAtASplit() {
        let cut = CameraTimeline(events: events(14), segments: [zoom(8, 12, 2.2, at: (2600, 900))],
                                 keptRanges: [KeptRange(start: 0, end: 5), KeptRange(start: 8, end: 14)])
        XCTAssertEqual(cut.camera(at: 5.0).scale, 1, accuracy: 1e-9)
        XCTAssertEqual(cut.camera(at: 5.0).cx, W / 2, accuracy: 1e-6)

        let split = CameraTimeline(events: events(14), segments: [zoom(5.1, 9, 2.2, at: (2600, 900))],
                                   keptRanges: [KeptRange(start: 0, end: 5), KeptRange(start: 5, end: 14)])
        XCTAssertGreaterThan(split.camera(at: 4.95).scale, 1.0001)
    }

    /// A zoom that was cut out entirely must not glue the zooms around it into
    /// one: the viewer never sees it, so the camera still zooms out between.
    func testCutOutZoomDoesNotBridgeItsNeighbours() {
        let kept = [KeptRange(start: 0, end: 4), KeptRange(start: 7, end: 14)]
        let ev = events(14)
        let tl = CameraTimeline(events: ev, segments: [
            zoom(1, 3, 2.0, at: (1728, 1011)), zoom(4.5, 7, 2.0, at: (1728, 1011)), zoom(9, 12, 2.0, at: (1728, 1011))],
            keptRanges: kept)
        let map = ClipMap(ranges: kept, fullDuration: 14)
        let low = times(3.2, 5.5).map { tl.camera(at: map.sourceTime(forOutput: $0)).scale }.min() ?? 9
        XCTAssertLessThanOrEqual(low, 1.1)
    }

    // MARK: Invariants

    /// Random overlapping edits — including zooms sharing a start time — never
    /// push the view outside the recording, and the result never depends on
    /// the order the zooms are stored in.
    func testStressEditIsSafeAndOrderIndependent() {
        var seed: UInt64 = 42
        func rnd() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double(seed >> 11) / Double(UInt64(1) << 53)
        }
        var segs: [ZoomSegment] = []
        var t = 0.0
        for i in 0..<60 {
            if i % 7 != 0 { t += rnd() * 3 }          // every 7th zoom shares the previous start
            let z = [1.2, 1.5, 1.8, 2.2, 2.6, 3.0][Int(rnd() * 6)]
            segs.append(rnd() < 0.5 ? zoom(t, t + 0.3 + rnd() * 3.5, z)
                                    : zoom(t, t + 0.3 + rnd() * 3.5, z, at: (rnd() * W, rnd() * H)))
        }
        let ev = events(t + 5, cursor: (W * 0.9, H * 0.1))
        let kept = [KeptRange(start: 0, end: t * 0.4), KeptRange(start: t * 0.5, end: t + 5, speed: 2)]
        let a = CameraTimeline(events: ev, segments: segs, keptRanges: kept)
        let b = CameraTimeline(events: ev, segments: segs.reversed(), keptRanges: kept)
        for s in times(0, t + 5) {
            let f = a.camera(at: s), g = b.camera(at: s)
            XCTAssertGreaterThanOrEqual(f.scale, 1)
            XCTAssertGreaterThanOrEqual(f.cx - W / (2 * f.scale), -1e-6)
            XCTAssertLessThanOrEqual(f.cx + W / (2 * f.scale), W + 1e-6)
            XCTAssertGreaterThanOrEqual(f.cy - H / (2 * f.scale), -1e-6)
            XCTAssertLessThanOrEqual(f.cy + H / (2 * f.scale), H + 1e-6)
            XCTAssertEqual(f.scale, g.scale); XCTAssertEqual(f.cx, g.cx); XCTAssertEqual(f.cy, g.cy)
        }
    }

    /// At the default level (1.8×), a click-generated zoom is already more than
    /// half-way in (in log terms) when the click lands.
    func testAutoZoomIsMostlyInByTheClick() {
        let ev = events(8, cursor: (2400, 800), clicks: [ClickEvent(t: 3, x: 2400, y: 800)])
        let tl = CameraTimeline(events: ev, segments: CameraTimeline.autoSegments(events: ev, settings: ZoomSettings()))
        XCTAssertGreaterThanOrEqual(log(tl.camera(at: 3).scale) / log(ZoomSettings().maxZoom), 0.5)
    }
}
