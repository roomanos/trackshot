import AppKit
import CoreImage

// MARK: - Packs

/// A talking presenter: one drawing, a sheet of mouths and a sheet of eyes.
///
/// A pack is a folder in `Application Support/TrackShot/Avatars` (or in the
/// app's `Resources/Avatars`) holding
/// - `avatar.json` — this struct,
/// - `base.png` — the character, transparent, complete (mouth shut, eyes open),
/// - `mouth.png` — `wide` rows (rounded → spread) of `open` columns (shut → open),
/// - `eyes.png` — `frames` columns (open → shut).
struct AvatarPack: Codable, Equatable, Identifiable {
    struct Patch: Codable, Equatable {
        /// x, y (from the top-left), width, height in the base image.
        var rect: [Int]
        var open: Int?
        var wide: Int?
        var frames: Int?
    }
    var name: String
    var size: [Int]
    /// Two hex colours, top to bottom.
    var background: [String]
    var mouth: Patch
    var eyes: Patch

    /// Folder name; what a project stores.
    var id: String { folder?.lastPathComponent ?? name }
    var folder: URL?

    private enum CodingKeys: String, CodingKey { case name, size, background, mouth, eyes }

    static func load(_ folder: URL) -> AvatarPack? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("avatar.json")),
              var pack = try? JSONDecoder().decode(AvatarPack.self, from: data), pack.isSound else { return nil }
        pack.folder = folder
        return pack
    }

    /// Hand-made files: every number is checked before anything indexes with it.
    var isSound: Bool {
        func inside(_ r: [Int]) -> Bool {
            r.count == 4 && r.allSatisfy { (0...8192).contains($0) } && r[2] > 0 && r[3] > 0
                && r[0] + r[2] <= size[0] && r[1] + r[3] <= size[1]
        }
        return size.count == 2 && size.allSatisfy { (16...8192).contains($0) } && background.count == 2
            && inside(mouth.rect) && inside(eyes.rect)
            && (2...32).contains(mouth.open ?? 0) && (1...16).contains(mouth.wide ?? 0)
            && (1...16).contains(eyes.frames ?? 0)
    }
}

enum AvatarLibrary {
    static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TrackShot/Avatars", isDirectory: true)
    }

    static func all() -> [AvatarPack] {
        let bundled = Bundle.main.resourceURL?.appendingPathComponent("Avatars", isDirectory: true)
        var seen = Set<String>()
        return [folder, bundled].compactMap { $0 }
            .flatMap { (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? [] }
            .compactMap(AvatarPack.load)
            .filter { seen.insert($0.id).inserted }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func pack(id: String) -> AvatarPack? { all().first { $0.id == id } }
}

// MARK: - Drawing

/// The pack's pictures, cut up and ready to be put together for any pose.
final class AvatarArt {
    let extent: CGRect
    private let base: CIImage
    private let backdrop: CIImage
    private let mouths: [[CIImage]]   // [wide][open]
    private let eyes: [CIImage]

    init?(_ pack: AvatarPack) {
        guard pack.isSound, let folder = pack.folder else { return nil }
        func picture(_ name: String, _ w: Int, _ h: Int) -> CGImage? {
            guard let source = CGImageSourceCreateWithURL(folder.appendingPathComponent(name) as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
                  image.width == w, image.height == h else { return nil }
            return image
        }
        let m = pack.mouth.rect, e = pack.eyes.rect
        let open = pack.mouth.open!, wide = pack.mouth.wide!, frames = pack.eyes.frames!
        guard let body = picture("base.png", pack.size[0], pack.size[1]),
              let mouthSheet = picture("mouth.png", m[2] * open, m[3] * wide),
              let eyeSheet = picture("eyes.png", e[2] * frames, e[3]) else { return nil }
        let height = pack.size[1]
        func cell(_ sheet: CGImage, _ column: Int, _ row: Int, _ r: [Int]) -> CIImage? {
            sheet.cropping(to: CGRect(x: column * r[2], y: row * r[3], width: r[2], height: r[3])).flatMap(Self.softened).map {
                CIImage(cgImage: $0).transformed(by: CGAffineTransform(
                    translationX: CGFloat(r[0]), y: CGFloat(height - r[1] - r[3])))
            }
        }
        extent = CGRect(x: 0, y: 0, width: pack.size[0], height: height)
        base = CIImage(cgImage: body)
        mouths = (0..<wide).map { row in (0..<open).compactMap { cell(mouthSheet, $0, row, m) } }
        eyes = (0..<frames).compactMap { cell(eyeSheet, $0, 0, e) }
        guard mouths.allSatisfy({ $0.count == open }), eyes.count == frames else { return nil }
        let gradient = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: extent.maxY), "inputPoint1": CIVector(x: 0, y: 0),
            "inputColor0": Self.color(pack.background[0]), "inputColor1": Self.color(pack.background[1]),
        ])
        backdrop = (gradient?.outputImage ?? CIImage(color: .gray)).cropped(to: extent)
    }

    /// Fades the outermost pixels out. The picture underneath is the same
    /// there, and a hard edge would show as a hairline once the avatar sways.
    private static func softened(_ image: CGImage) -> CGImage? {
        let w = image.width, h = image.height, fade = max(1, min(8, min(w, h) / 6))
        guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let bytes = c.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        for y in 0..<h {
            for x in 0..<w {
                let edge = min(x, y, w - 1 - x, h - 1 - y)
                guard edge < fade else { continue }
                for i in 0..<4 { bytes[(y * w + x) * 4 + i] = UInt8(Int(bytes[(y * w + x) * 4 + i]) * edge / fade) }
            }
        }
        return c.makeImage()
    }

    private static func color(_ hex: String) -> CIColor {
        let v = UInt32(hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) ?? 0x202840
        return CIColor(red: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255,
                       blue: CGFloat(v & 255) / 255, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) ?? .gray
    }

    /// - Parameter scene: what to put behind the character instead of its own colours.
    func frame(_ pose: AvatarPose, over scene: CIImage? = nil) -> CIImage {
        func index(_ v: Double, _ n: Int) -> Int { min(n - 1, max(0, Int((v * Double(n - 1)).rounded()))) }
        let row = mouths[index(pose.wide, mouths.count)]
        // The patches meet the picture pixel on pixel; only then does it move.
        let character = row[index(pose.open, row.count)]
            .composited(over: eyes[index(pose.blink, eyes.count)].composited(over: base))
        let w = extent.width, h = extent.height
        // From the feet, a touch too large, so that no edge ever comes into view.
        let sway = CGAffineTransform(translationX: -w / 2, y: 0)
            .concatenating(CGAffineTransform(scaleX: 1.03 + pose.lift * 0.008, y: 1.03 + pose.lift * 0.008))
            .concatenating(CGAffineTransform(rotationAngle: pose.tilt))
            .concatenating(CGAffineTransform(translationX: w / 2 + pose.shift * w, y: -0.02 * h))
        return character.transformed(by: sway).composited(over: scene ?? backdrop).cropped(to: extent)
    }
}

struct AvatarPose: Equatable {
    /// 0 shut … 1 wide open.
    var open = 0.0
    /// 0 rounded (o, u) … 0.5 (a) … 1 spread (e, i).
    var wide = 0.5
    /// 0 open … 1 shut.
    var blink = 0.0
    var tilt = 0.0
    var shift = 0.0
    var lift = 0.0
}

// MARK: - Performance

/// An avatar and what it says: gives the picture for any moment of the
/// recording. Built once per preview or export, then only read.
final class AvatarPerformer {
    private let art: AvatarArt
    private let segments: [VoiceoverSegment]
    private let takes: [String: MouthTrack]
    private let recording: MouthTrack?
    private let clips: [KeptRange]

    init(art: AvatarArt, segments: [VoiceoverSegment], takes: [String: MouthTrack],
         recording: MouthTrack?, clips: [KeptRange]) {
        self.art = art
        self.segments = segments
        self.takes = takes
        self.recording = recording
        self.clips = clips
    }

    /// Reads the narration it needs; nil when the project has no avatar.
    static func make(settings: ComposeSettings, clips: [KeptRange], folder: URL?, recording: URL?) async -> AvatarPerformer? {
        guard settings.cameraEnabled, let id = settings.avatar, let pack = AvatarLibrary.pack(id: id),
              let art = AvatarArt(pack) else { return nil }
        var takes: [String: MouthTrack] = [:]
        for file in Set(settings.voiceovers.compactMap(\.file)) {
            if let url = folder?.appendingPathComponent(file) { takes[file] = await MouthTrack.of(url) }
        }
        // Without narration the avatar speaks with the recording's own sound.
        let own = takes.isEmpty ? recording : nil
        var track: MouthTrack?
        if let own { track = await MouthTrack.of(own) }
        return AvatarPerformer(art: art, segments: settings.voiceovers, takes: takes, recording: track, clips: clips)
    }

    func image(at t: Double, over scene: CIImage? = nil) -> CIImage { art.frame(pose(at: t), over: scene) }
    var extent: CGRect { art.extent }

    func pose(at t: Double) -> AvatarPose {
        var pose = AvatarPose()
        // Sped-up clips are silent, so nobody talks in them.
        let audible = clips.isEmpty || clips.contains { t >= $0.start && t < $0.end && $0.playsAudio }
        if audible {
            if let seg = segments.first(where: { t >= $0.start && t < $0.end && $0.file.map { takes[$0] != nil } == true }),
               seg.effectiveVolume > 0.01 {
                takes[seg.file!]!.apply(at: seg.fileOffset + (t - seg.start), to: &pose)
            } else if let recording, !segments.contains(where: { t >= $0.start && t < $0.end && $0.effectiveOriginalVolume < 0.1 }) {
                recording.apply(at: t, to: &pose)
            }
        }
        pose.blink = Self.blink(at: t)
        pose.tilt = 0.006 * sin(t * 0.83) + 0.004 * sin(t * 1.71 + 1)
        pose.shift = 0.0035 * sin(t * 0.57 + 2)
        pose.lift += 0.25 + 0.25 * sin(t * 1.4)
        return pose
    }

    /// One blink in every 3.4 s, at an uneven moment. Depends on time alone,
    /// so preview, export and a seek all agree.
    static func blink(at t: Double) -> Double {
        let every = 3.4, k = (t / every).rounded(.down)
        let noise = abs(sin(k * 12.9898 + 4.1) * 43758.5453).truncatingRemainder(dividingBy: 1)
        let x = t - k * every - (0.4 + noise * 2.4)
        switch x {
        case 0..<0.06: return x / 0.06
        case 0.06..<0.11: return 1
        case 0.11..<0.20: return 1 - (x - 0.11) / 0.09
        default: return 0
        }
    }
}
