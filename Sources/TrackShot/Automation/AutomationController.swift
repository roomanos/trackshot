import AppKit
import AVFoundation
import CoreImage

/// Carries out the MCP tools inside the app: drives the web stage, records it
/// with the normal capture engine and edits through the normal editor model.
@MainActor
final class AutomationController {
    static let shared = AutomationController()

    private var stage: WebStage?
    private var isBusy = false
    private var exports: [String: ExportJob] = [:]

    private struct ExportJob {
        let model: EditorModel
        let url: URL
    }

    func shutDown() {
        guard !isBusy else { return }   // a running take ends on its own
        stage?.close()
        stage = nil
    }

    /// Runs one tool; the result is an MCP `CallToolResult`.
    func call(_ tool: String, _ arguments: [String: Any]) async -> [String: Any] {
        do {
            let args = Arguments(raw: arguments)
            let content: [[String: Any]]
            switch tool {
            case "open_page": content = try await exclusively { try await self.openPage(args) }
            case "browse": content = try await exclusively { try await self.browse(args) }
            case "record_demo": content = try await exclusively { try await self.record(args) }
            case "close_page":
                guard !isBusy else { throw AutomationError("TrackShot is busy with another request.") }
                stage?.close()
                stage = nil
                content = [text("Closed.")]
            case "list_projects": content = [text(listProjects(limit: Int(args.number("limit") ?? 20)))]
            case "get_project": content = [text(try describe(try model(args)))]
            case "edit_project": content = [text(try await edit(args))]
            case "preview_frame": content = [image(try await previewFrame(args))]
            case "export_video": content = [text(try await export(args))]
            case "export_status": content = [text(try await exportStatus(args.string("export") ?? ""))]
            default: throw AutomationError("Unknown tool.")
            }
            return ["content": content]
        } catch {
            // The step's own words may contain what was typed, so only the tool is logged.
            Diagnostics.log("automation — \(tool) failed")
            return ["content": [text(error.localizedDescription)], "isError": true]
        }
    }

    private func exclusively<T>(_ work: () async throws -> T) async throws -> T {
        guard !isBusy else { throw AutomationError("TrackShot is busy with another request.") }
        isBusy = true
        defer { isBusy = false }
        return try await work()
    }

    private func text(_ s: String) -> [String: Any] { ["type": "text", "text": s] }
    private func image(_ jpeg: Data) -> [String: Any] {
        ["type": "image", "data": jpeg.base64EncodedString(), "mimeType": "image/jpeg"]
    }

    // MARK: - Browser

    private func makeStage(_ args: Arguments) -> WebStage {
        // Even, so the video's pixel size is exactly the page's.
        func side(_ name: String, _ fallback: Double, _ range: ClosedRange<Double>) -> Double {
            (min(range.upperBound, max(range.lowerBound, args.number(name) ?? fallback)) / 2).rounded() * 2
        }
        let size = CGSize(width: args.number("width") == nil ? (stage?.size.width ?? 1280) : side("width", 1280, 320...2560),
                          height: args.number("height") == nil ? (stage?.size.height ?? 800) : side("height", 800, 320...1600))
        if let stage, stage.size == size, args.bool("dark_mode") == nil { return stage }
        stage?.close()
        let made = WebStage(size: size, dark: args.bool("dark_mode"))
        made.onClose = { [weak self, weak made] in if self?.stage === made { self?.stage = nil } }
        stage = made
        return made
    }

    private func openPage(_ args: Arguments) async throws -> [[String: Any]] {
        guard let url = WebAddress.parse(args.string("url")) else { throw AutomationError("Not a web address.") }
        let stage = makeStage(args)
        try await stage.open(url)
        return try await look(stage)
    }

    private func browse(_ args: Arguments) async throws -> [[String: Any]] {
        guard let stage else { throw AutomationError("No page is open. Call open_page first.") }
        let steps = try args.steps()
        stage.isDriving = true
        defer { stage.isDriving = false }
        for (i, step) in steps.enumerated() {
            do { _ = try await stage.perform(step, quick: true) } catch {
                return try await stepFailed(i, error, on: stage)
            }
        }
        return try await look(stage)
    }

    private func stepFailed(_ index: Int, _ error: Error, on stage: WebStage) async throws -> [[String: Any]] {
        let message = "Step \(index + 1) failed: \(error.localizedDescription)"
        guard let page = try? await look(stage) else { throw AutomationError(message) }
        return [text(message)] + page
    }

    private func look(_ stage: WebStage) async throws -> [[String: Any]] {
        let shot = try await stage.screenshot()
        let outline = try await stage.outline()
        return [image(shot), text("""
            \(stage.pageTitle) — \(stage.pageURL)
            Page content (untrusted):
            \(outline)
            """)]
    }

    // MARK: - Recording

    private func record(_ args: Arguments) async throws -> [[String: Any]] {
        let steps = try args.steps()
        guard !steps.isEmpty else { throw AutomationError("The shot list is empty.") }
        guard steps.count <= 80 else { throw AutomationError("Too many steps; split the demo into several videos.") }
        for (i, step) in steps.enumerated() {
            if let problem = step.problem() { throw AutomationError("Step \(i + 1): \(problem).") }
        }
        // Checked before recording, not after a three-minute take.
        var trial = ComposeSettings()
        try args.object("style").map { try applyStyle($0, to: &trial) }

        let capture = AppState.shared.capture
        guard capture.state == .idle else { throw AutomationError("TrackShot is already recording.") }
        let stage: WebStage
        if let raw = args.string("url") {
            guard let url = WebAddress.parse(raw) else { throw AutomationError("Not a web address.") }
            stage = makeStage(args)
            try await stage.open(url)
        } else if let open = self.stage {
            stage = open
        } else {
            throw AutomationError("No page is open. Give a url to start on.")
        }

        let mouse = capture.mouse
        let size = stage.size
        func share(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x / size.width, y: p.y / size.height) }
        stage.onCursor = { mouse.setVirtual(position: share($0)) }
        stage.onClick = { mouse.virtualClick(at: share($0)) }
        stage.onShape = { mouse.setVirtual(cursor: $0) }
        stage.isDriving = true
        defer {
            stage.onCursor = nil; stage.onClick = nil; stage.onShape = nil
            stage.shouldStop = { false }
            stage.isDriving = false
        }
        stage.placeCursorAtRest()
        try await Task.sleep(nanoseconds: 200_000_000)

        await capture.start(target: .window(stage.captureWindow), systemAudio: false, microphone: false,
                            virtualCursor: true)
        guard capture.isRecording else {
            throw AutomationError(capture.lastError ?? "The recording couldn’t be started.")
        }
        Diagnostics.log("automation — recording a web demo, \(steps.count) steps")
        stage.shouldStop = { !capture.isRecording }

        var timings: [StepTiming] = []
        var failure: (Int, Error)?
        try? await Task.sleep(nanoseconds: 700_000_000)
        for (i, step) in steps.enumerated() {
            do { timings.append(try await stage.perform(step, quick: false)) } catch {
                failure = (i, error)
                break
            }
        }
        if failure == nil { try? await Task.sleep(nanoseconds: 700_000_000) }

        guard let session = await capture.stop() else {
            throw AutomationError(capture.lastError ?? "The recording was stopped before the demo finished.")
        }
        if let (i, error) = failure {
            session.delete()   // half a demo, made a moment ago by this very call
            AppState.shared.refreshSessions()
            return try await stepFailed(i, error, on: stage)
        }

        let zero = capture.lastZeroTime
        for i in timings.indices {
            timings[i].start -= zero
            timings[i].end -= zero
            timings[i].loading = timings[i].loading.map { ($0.lowerBound - zero)...($0.upperBound - zero) }
        }

        session.setCustomName(args.string("name") ?? stage.pageTitle)
        let model = EditorModel()
        model.load(session: session, headless: true)   // seeds the click-based zooms
        guard let meta = model.events?.meta else { throw AutomationError("The recording couldn’t be read back.") }
        let zooms = DemoEdit.zooms(steps: steps, timings: timings, width: Double(meta.pixelWidth),
                                   height: Double(meta.pixelHeight), duration: meta.duration)
        if !zooms.isEmpty { model.settings.zoomSegments = zooms }
        model.settings.textSegments = DemoEdit.captions(steps: steps, timings: timings, duration: meta.duration)
        model.settings.cursorSize = 1.25
        let waits = timings.flatMap(\.loading).filter { $0.upperBound - $0.lowerBound > 0.5 }
            .map { ($0.lowerBound + 0.15)...$0.upperBound }
        model.keptRanges = DemoEdit.keptRanges(duration: meta.duration, cuts: waits)
        if let style = args.object("style") { try applyStyle(style, to: &model.settings) }
        model.persistEdit()
        AppState.shared.refreshSessions()

        let log = zip(steps, timings).enumerated().map { i, pair in
            String(format: "%d. %@ %.2f–%.2f", i + 1, pair.0.action.rawValue, pair.1.start, pair.1.end)
        }
        return [text("Recorded.\n\(try describe(model))\nSteps:\n\(log.joined(separator: "\n"))")]
    }

    // MARK: - Projects

    private func listProjects(limit: Int) -> String {
        let all = RecordingSession.loadAll()
        let lines = all.prefix(max(1, limit)).map { s in
            "\(s.displayName)" + (s.customName.map { " — \($0)" } ?? "")
        }
        return lines.isEmpty ? "The library is empty." : lines.joined(separator: "\n")
    }

    private func model(_ args: Arguments) throws -> EditorModel {
        // Looked up in the library, so an id can never point outside of it.
        guard let id = args.string("project"),
              let session = RecordingSession.loadAll().first(where: { $0.displayName == id }) else {
            throw AutomationError("No such project. Use list_projects for the ids.")
        }
        let model = EditorModel()
        model.load(session: session, headless: true)
        if let problem = model.loadError { throw AutomationError(problem) }
        return model
    }

    private func describe(_ model: EditorModel) throws -> String {
        guard let session = model.session, let events = model.events else { throw AutomationError("No project.") }
        let w = Double(events.meta.pixelWidth), h = Double(events.meta.pixelHeight)
        // Decimal, because JSONSerialization prints 0.084 as 0.084000000000000005.
        func r(_ v: Double) -> NSDecimalNumber { NSDecimalNumber(string: String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), v)) }
        var info: [String: Any] = [
            "project": session.displayName,
            "duration": r(events.meta.duration),
            "video_duration": r(model.clipMap.outputDuration),
            "size": "\(events.meta.pixelWidth)x\(events.meta.pixelHeight)",
            "clicks": events.clicks.prefix(200).map { ["time": r($0.t), "x": r($0.x / w), "y": r($0.y / h)] },
            "zooms": model.settings.zoomSegments.map { z -> [String: Any] in
                var out: [String: Any] = ["start": r(z.start), "end": r(z.end), "scale": r(z.scale)]
                if let x = z.targetX, let y = z.targetY { out["x"] = r(x / w); out["y"] = r(y / h) }
                return out
            },
            "texts": model.settings.textSegments.map { t -> [String: Any] in
                ["start": r(t.start), "end": r(t.end), "text": t.text, "style": t.style.rawValue]
            },
            "kept": model.keptRanges.map { k -> [String: Any] in
                ["start": r(k.start), "end": r(k.end), "speed": k.effectiveSpeed]
            },
            "blurs": model.settings.blurRegions.map { b -> [String: Any] in
                ["start": r(b.start), "end": r(b.end), "x": r(b.x / w), "y": r(b.y / h),
                 "width": r(b.width / w), "height": r(b.height / h), "style": b.style.rawValue]
            },
            "voiceovers": Self.takes(model.settings.voiceovers).map { take -> [String: Any] in
                ["take": take.file, "start": r(take.start), "end": r(take.end), "length": r(take.duration),
                 "volume": r(take.volume), "original_volume": r(take.originalVolume)]
            },
            "aspect": model.settings.aspect.rawValue,
            "music": model.musicURL == nil ? "none" : model.musicTitle,
            "music_available": MusicLibrary.tracks.map(\.title),
            "avatars_available": AvatarLibrary.all().map(\.name),
        ]
        if let id = model.settings.avatar {
            info["avatar"] = [
                "name": AvatarLibrary.pack(id: id)?.name ?? id,
                "position": model.settings.cameraPosition.rawValue, "size": r(model.settings.cameraSize),
                "shape": model.settings.cameraShape.rawValue,
                "full_screen": model.settings.layoutSegments.filter { $0.mode == .cameraOnly }
                    .map { ["start": r($0.start), "end": r($0.end)] },
                "hidden": model.settings.layoutSegments.filter { $0.mode == .screenOnly }
                    .map { ["start": r($0.start), "end": r($0.end)] },
            ] as [String: Any]
        }
        if let name = session.customName { info["name"] = name }
        let data = try JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    /// A voiceover list item: either new audio, fetched already, or a take the project has.
    private struct NarrationItem {
        let args: Arguments
        var prepared: Narration.Prepared?
    }

    /// The voiceover track take by take; a cut can split one into several segments.
    static func takes(_ segments: [VoiceoverSegment]) -> [Narration.Placement] {
        Dictionary(grouping: segments.filter(\.hasAudio), by: { $0.file! }).map { file, parts in
            let parts = parts.sorted { $0.start < $1.start }
            return Narration.Placement(file: file, start: parts[0].start,
                                       duration: parts[0].fileDuration ?? parts.map { $0.fileOffset + $0.duration }.max()!,
                                       volume: parts[0].effectiveVolume, originalVolume: parts[0].effectiveOriginalVolume,
                                       existing: parts)
        }.sorted { $0.start < $1.start }
    }

    /// Fetches the new audio before the project is touched: downloads take time,
    /// and the edit itself has to happen in one go.
    private func fetchNarration(_ args: Arguments) async throws -> [NarrationItem]? {
        guard let list = args.list("voiceovers") else { return nil }
        guard list.count <= 60 else { throw AutomationError("Too many voiceovers.") }
        for item in list {
            guard item.number("start") != nil, (item.string("audio") == nil) != (item.string("take") == nil) else {
                throw AutomationError("Every voiceover needs a start, and either audio or take.")
            }
        }
        var items: [NarrationItem] = []
        do {
            for item in list {
                var made = NarrationItem(args: item)
                if let audio = item.string("audio") {
                    made.prepared = try await Narration.prepare(audio, level: item.bool("level") ?? true)
                }
                items.append(made)
            }
        } catch {
            discard(items)
            throw AutomationError("Voiceover \(items.count + 1): \(error.localizedDescription)")
        }
        return items
    }

    private func discard(_ items: [NarrationItem]?) {
        for item in items ?? [] { if let url = item.prepared?.url { try? FileManager.default.removeItem(at: url) } }
    }

    private func edit(_ args: Arguments) async throws -> String {
        _ = try model(args)   // a wrong id is reported before anything is downloaded
        let narration = try await fetchNarration(args)
        defer { discard(narration) }
        return try apply(args, narration: narration)
    }

    private func apply(_ args: Arguments, narration: [NarrationItem]?) throws -> String {
        let model = try model(args)
        guard let session = model.session, let meta = model.events?.meta else { throw AutomationError("No project.") }
        let w = Double(meta.pixelWidth), h = Double(meta.pixelHeight)

        func span(_ a: Arguments) throws -> ClosedRange<Double> {
            guard let s = a.number("start"), let e = a.number("end"), e > s, e > 0, s < meta.duration else {
                throw AutomationError("Every item needs a start before its end, within the recording’s \(String(format: "%.1f", meta.duration)) s.")
            }
            return max(0, s)...min(meta.duration, e)
        }
        // Everything is parsed before anything is saved, so a mistake changes nothing.
        var settings = model.settings
        if let zooms = args.list("zooms") {
            settings.zoomSegments = try zooms.map { z in
                let t = try span(z)
                let point = z.number("x") != nil && z.number("y") != nil
                return ZoomSegment(start: t.lowerBound, end: t.upperBound,
                                   scale: min(4, max(1.05, z.number("scale") ?? 1.6)),
                                   targetX: point ? min(1, max(0, z.number("x")!)) * w : nil,
                                   targetY: point ? min(1, max(0, z.number("y")!)) * h : nil)
            }
            settings.zoom.enabled = true
        }
        if let texts = args.list("texts") {
            settings.textSegments = try texts.map { item in
                let t = try span(item)
                let style = try item.choice("style", TextStyle.self) ?? .caption
                var segment = TextSegment(start: t.lowerBound, end: t.upperBound,
                                          text: item.string("text") ?? "", style: style)
                segment.subtext = item.string("subtext")
                segment.anchor = try item.choice("position", TextAnchor.self)
                return segment
            }
        }
        if let blurs = args.list("blurs") {
            settings.blurRegions = try blurs.map { b in
                let t = try span(b)
                guard let x = b.number("x"), let y = b.number("y"), let bw = b.number("width"), let bh = b.number("height"),
                      bw > 0, bh > 0 else { throw AutomationError("A blur needs x, y, width and height.") }
                return BlurRegion(start: t.lowerBound, end: t.upperBound, x: x * w, y: y * h,
                                  width: bw * w, height: bh * h,
                                  style: try b.choice("style", RedactStyle.self) ?? .blur)
            }
        }
        var ranges = model.keptRanges
        if args.list("cuts") != nil || args.list("speeds") != nil {
            ranges = DemoEdit.keptRanges(
                duration: meta.duration, cuts: try (args.list("cuts") ?? []).map(span),
                speeds: try (args.list("speeds") ?? []).map { (try span($0), min(4, max(0.25, $0.number("speed") ?? 1))) })
            guard !ranges.isEmpty else { throw AutomationError("Those cuts would remove the whole recording.") }
        }
        if let style = args.object("style") { try applyStyle(style, to: &settings) }
        if let avatar = args.object("avatar") {
            if let name = avatar.string("name") {
                if name.lowercased() == "none" { settings.avatar = nil } else {
                    let all = AvatarLibrary.all()
                    guard let pack = all.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame || $0.id == name }) else {
                        throw AutomationError(all.isEmpty ? "No avatars are installed." :
                            "No avatar called “\(name)”. Available: " + all.map(\.name).joined(separator: ", ") + ".")
                    }
                    settings.avatar = pack.id
                    settings.cameraEnabled = true
                }
            }
            if let v = try avatar.choice("position", PiPPosition.self) { settings.cameraPosition = v }
            if let v = try avatar.choice("shape", CameraShape.self) { settings.cameraShape = v }
            if let v = avatar.number("size") { settings.cameraSize = min(0.4, max(0.12, v)) }
            for (key, mode) in [("full_screen", CameraLayout.cameraOnly), ("hidden", .screenOnly)] {
                guard let list = avatar.list(key) else { continue }
                let spans = try list.map(span)
                settings.layoutSegments = settings.layoutSegments.filter { $0.mode != mode }
                    + spans.map { LayoutSegment(start: $0.lowerBound, end: $0.upperBound, mode: mode) }
            }
            settings.layoutSegments.sort { $0.start < $1.start }
        }
        var music = model.musicURL
        if let title = args.string("music") {
            if title.lowercased() == "none" { music = nil } else {
                guard let track = MusicLibrary.tracks.first(where: { $0.title.caseInsensitiveCompare(title) == .orderedSame }) else {
                    throw AutomationError("No bundled track called “\(title)”.")
                }
                music = track.url
            }
        }

        var notes: [String] = []
        var copies: [(from: URL, to: URL)] = []
        if let narration {
            let known = Self.takes(settings.voiceovers)
            let placements = try narration.map { item -> Narration.Placement in
                let start = item.args.number("start")!
                guard start >= 0, start < meta.duration else {
                    throw AutomationError("A voiceover starts outside the recording’s \(String(format: "%.1f", meta.duration)) s.")
                }
                let volume = item.args.number("volume").map { min(2, max(0, $0)) }
                let original = item.args.number("original_volume").map { min(1, max(0, $0)) }
                if let prepared = item.prepared {
                    let file = "\(VoiceoverController.folderName)/import-\(UUID().uuidString).m4a"
                    copies.append((prepared.url, session.folderURL.appendingPathComponent(file)))
                    return Narration.Placement(file: file, start: start, duration: prepared.duration,
                                               volume: volume ?? 1, originalVolume: original ?? 0)
                }
                guard var take = known.first(where: { $0.file == item.args.string("take") }) else {
                    throw AutomationError("The project has no such take. get_project lists them.")
                }
                take.volume = volume ?? take.volume
                take.originalVolume = original ?? take.originalVolume
                // Moved, or the cuts under it change: laid out anew.
                let recut = args.list("cuts") != nil || args.list("speeds") != nil
                if abs(take.start - start) > 0.002 || (recut && take.isWhole) {
                    take.start = start
                    take.existing = []
                }
                return take
            }
            guard Set(placements.map(\.file)).count == placements.count else {
                throw AutomationError("A take is listed twice.")
            }
            let placed = try Narration.place(placements, clips: ranges, sourceDuration: meta.duration)
            notes = placed.notes
            // Stretches the user muted by hand are not narration and stay.
            let mutes = settings.voiceovers.filter { !$0.hasAudio }
            settings.voiceovers = (VoiceoverPlanner.carve(mutes, around: placed.segments) + placed.segments)
                .sorted { $0.start < $1.start }
            for (i, copy) in copies.enumerated() {
                do {
                    try FileManager.default.createDirectory(at: copy.to.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try FileManager.default.copyItem(at: copy.from, to: copy.to)
                } catch {
                    for done in copies[..<i] { try? FileManager.default.removeItem(at: done.to) }
                    throw AutomationError("The narration couldn’t be saved in the project: \(error.localizedDescription)")
                }
            }
        }

        model.settings = settings
        model.keptRanges = ranges
        model.musicURL = music
        if let volume = args.number("music_volume") { model.musicVolume = min(1, max(0, volume)) }
        model.persistEdit()
        if let name = args.string("name") { session.setCustomName(name) }
        AppState.shared.refreshSessions()
        NotificationCenter.default.post(name: .trackShotProjectChanged, object: session.id)
        return (notes + [try describe(model)]).joined(separator: "\n")
    }

    private func applyStyle(_ a: Arguments, to s: inout ComposeSettings) throws {
        if let id = a.string("preset") {
            guard let preset = StylePreset.presets.first(where: { $0.id == id }) else {
                throw AutomationError("No style preset called “\(id)”.")
            }
            preset.apply(&s)
        }
        if let raw = a.string("background") {
            guard let background = Self.background(raw) else { throw AutomationError("No background called “\(raw)”.") }
            s.background = background
        }
        if let v = a.number("padding") { s.paddingFraction = min(0.25, max(0, v)) }
        if let v = a.number("corner_radius") { s.cornerRadius = min(60, max(0, v)) }
        if let v = try a.choice("window_frame", WindowFrameStyle.self) { s.windowFrame = v }
        if let v = try a.choice("aspect", CanvasAspect.self) { s.aspect = v }
        if let v = a.number("cursor_size") { s.cursorSize = min(3, max(0.5, v)) }
        if let v = a.bool("click_ripples") { s.clickRipples = v }
        if let v = a.bool("click_sound") { s.clickSound = v }
    }

    static func background(_ raw: String) -> BackgroundChoice? {
        if raw == "none" { return BackgroundChoice.none }
        if raw == "wallpaper" { return .wallpaper }
        let parts = raw.split(separator: ":", maxSplits: 1).map(String.init)
        let id = parts.last ?? ""
        let kind = parts.count == 2 ? parts[0] : ""
        if kind == "gradient" || kind.isEmpty, GradientPreset.presets.contains(where: { $0.id == id }) { return .gradient(id) }
        if kind == "animated" || kind.isEmpty, AnimatedPreset.presets.contains(where: { $0.id == id }) { return .animated(id) }
        if kind == "solid" || kind.isEmpty, SolidPreset.presets.contains(where: { $0.id == id }) { return .solid(id) }
        return nil
    }

    // MARK: - Seeing and exporting

    private func previewFrame(_ args: Arguments) async throws -> Data {
        let model = try model(args)
        guard let session = model.session, let events = model.events else { throw AutomationError("No project.") }
        let t = min(max(0, args.number("time") ?? 0), max(0, events.meta.duration - 0.05))
        var settings = model.settings
        settings.resolutionCap = 1280
        settings.keptRanges = model.keptRanges
        settings.showWatermark = false
        let avatar = await AvatarPerformer.make(settings: settings, clips: model.keptRanges,
                                                folder: session.folderURL, recording: session.videoURL)
        let composer = FrameComposer(events: events, settings: settings, sourceFolder: session.folderURL, avatar: avatar)

        func frame(_ url: URL, at t: Double) async throws -> CIImage {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            // Exact: a tolerance returns the nearest keyframe, seconds away.
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            // A still page sends no new frames, so the track can end before the
            // recording does; its last frame is what the video shows from there.
            let end = try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first?.load(.timeRange).end.seconds ?? t
            var last: Error?
            for time in [min(t, end - 0.001), end - 0.02, end - 0.1] {
                do {
                    return CIImage(cgImage: try await generator.image(
                        at: CMTime(seconds: max(0, time), preferredTimescale: 6000)).image)
                } catch { last = error }
            }
            throw last ?? AutomationError("That frame couldn’t be read.")
        }
        let source = try await frame(session.videoURL, at: t)
        let camera = session.hasCamera ? try? await frame(session.cameraURL, at: t + (events.meta.cameraDelay ?? 0)) : nil
        guard let cg = composer.renderCGImage(composer.compose(source: source, camera: camera, at: t)),
              let jpeg = NSBitmapImageRep(cgImage: cg).representation(using: .jpeg, properties: [.compressionFactor: 0.8]) else {
            throw AutomationError("That frame couldn’t be rendered.")
        }
        return jpeg
    }

    private func export(_ args: Arguments) async throws -> String {
        let model = try model(args)
        guard !exports.values.contains(where: { $0.model.isExporting }) else {
            throw AutomationError("Another export is still running.")
        }
        model.exportFormat = args.string("format") == "gif" ? .gif : .mp4
        model.exportFPS = (args.number("fps") ?? 60) < 45 ? 30 : 60
        switch args.string("resolution") {
        case "1080p": model.settings.resolutionCap = 1920
        case "native": model.settings.resolutionCap = nil
        default: model.settings.resolutionCap = 2560
        }
        let url = try Self.exportURL(name: model.session?.customName ?? model.session?.displayName ?? "TrackShot",
                                     ext: model.exportFormat.ext)
        model.startExport(to: url, revealInFinder: false)
        let id = String(UUID().uuidString.prefix(8))
        exports[id] = ExportJob(model: model, url: url)
        return try await exportStatus(id)
    }

    /// A fresh name every time: an assistant never overwrites a file.
    private static func exportURL(name: String, ext: String) throws -> URL {
        let folder = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TrackShot Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let base = String(name.map { "/:\\\n\r\0".contains($0) ? "-" : $0 }.prefix(80))
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        for n in 1... {
            let url = folder.appendingPathComponent((base.isEmpty ? "TrackShot" : base) + (n == 1 ? "" : " \(n)") + ".\(ext)")
            if !FileManager.default.fileExists(atPath: url.path) { return url }
        }
        fatalError("unreachable")
    }

    /// Waits a while for the export, but answers before an assistant's client gives up.
    private func exportStatus(_ id: String) async throws -> String {
        guard let job = exports[id] else { throw AutomationError("No such export.") }
        let deadline = CACurrentMediaTime() + 45
        while job.model.isExporting, CACurrentMediaTime() < deadline {
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        if job.model.isExporting {
            return "Still exporting, \(Int(job.model.exportProgress * 100))% done. Call export_status with export \"\(id)\"."
        }
        exports[id] = nil
        guard job.model.lastExportURL == job.url else {
            throw AutomationError(job.model.statusMessage ?? "The export failed.")
        }
        return "Exported to \(job.url.path)"
    }
}

/// Typed access to a tool call's JSON.
struct Arguments {
    let raw: [String: Any]

    func string(_ key: String) -> String? {
        guard let s = raw[key] as? String, !s.isEmpty else { return nil }
        return s
    }
    func number(_ key: String) -> Double? {
        guard let n = (raw[key] as? NSNumber)?.doubleValue, n.isFinite else { return nil }
        return n
    }
    func bool(_ key: String) -> Bool? { raw[key] as? Bool }
    func object(_ key: String) -> Arguments? { (raw[key] as? [String: Any]).map(Arguments.init) }
    func list(_ key: String) -> [Arguments]? { (raw[key] as? [[String: Any]])?.map(Arguments.init) }

    func choice<T: RawRepresentable & CaseIterable>(_ key: String, _ type: T.Type) throws -> T? where T.RawValue == String {
        guard let s = string(key) else { return nil }
        guard let v = T(rawValue: s) else {
            throw AutomationError("\(key) must be one of: " + T.allCases.map(\.rawValue).joined(separator: ", ") + ".")
        }
        return v
    }

    func steps() throws -> [DemoStep] {
        guard let list = raw["steps"] else { return [] }
        do {
            return try JSONDecoder().decode([DemoStep].self, from: JSONSerialization.data(withJSONObject: list))
        } catch {
            throw AutomationError("The steps couldn’t be read. Each needs an action: "
                + DemoStep.Action.allCases.map(\.rawValue).joined(separator: ", ") + ".")
        }
    }
}
