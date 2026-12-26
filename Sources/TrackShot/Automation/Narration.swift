import AVFoundation

/// Brings an assistant's narration into a project: fetches the audio, evens out
/// its level and places it on the Voiceover track.
enum Narration {
    /// A take ready to be copied into a project, waiting in the temporary folder.
    struct Prepared {
        var url: URL
        var duration: Double
    }

    /// One take to be placed; several segments when a cut runs through it.
    struct Placement {
        var file: String
        var start: Double
        var duration: Double
        var volume: Double
        var originalVolume: Double
        /// What the user (or an earlier call) already had for this take at this
        /// very start: kept as it is, trims included.
        var existing: [VoiceoverSegment] = []

        var end: Double { existing.map(\.end).max() ?? start + duration }
        /// Every sample of the take plays: nobody trimmed it.
        var isWhole: Bool { existing.reduce(0) { $0 + $1.duration } > duration - 0.05 }
    }

    static let extensions: Set<String> = ["mp3", "m4a", "wav", "aac", "aif", "aiff", "caf", "flac"]
    static let maxBytes = 100_000_000
    static let maxDuration = 900.0

    enum Source: Equatable { case file(URL), web(URL) }

    /// An audio file on this Mac, or an https link to one (voice services hand
    /// those out). Nothing else: no http, no other file types.
    static func source(_ raw: String) -> Source? {
        if raw.lowercased().hasPrefix("https://") {
            guard let url = URL(string: raw), url.host?.isEmpty == false else { return nil }
            return .web(url)
        }
        let path = (raw as NSString).expandingTildeInPath
        guard path.hasPrefix("/"), extensions.contains((path as NSString).pathExtension.lowercased()) else { return nil }
        return .file(URL(fileURLWithPath: path))
    }

    static func prepare(_ raw: String, level: Bool) async throws -> Prepared {
        guard let source = source(raw) else {
            throw AutomationError("audio must be an https link or the full path of an audio file (\(extensions.sorted().joined(separator: ", "))).")
        }
        switch source {
        case .file(let url):
            return try await convert(url, level: level)
        case .web(let url):
            let local = try await download(url)
            defer { try? FileManager.default.removeItem(at: local) }
            return try await convert(local, level: level)
        }
    }

    private static func download(_ url: URL) async throws -> URL {
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpShouldHandleCookies = false
        let temp: URL, response: URLResponse
        do { (temp, response) = try await URLSession.shared.download(for: request) } catch {
            throw AutomationError("The narration couldn’t be downloaded: \(error.localizedDescription)")
        }
        defer { try? FileManager.default.removeItem(at: temp) }
        if let status = (response as? HTTPURLResponse)?.statusCode, status != 200 {
            throw AutomationError("The narration couldn’t be downloaded: the server answered \(status). The link may have expired.")
        }
        // The reader goes by the extension.
        let named = (response.suggestedFilename ?? "") as NSString
        let ext = [named.pathExtension, url.pathExtension].map { $0.lowercased() }.first(where: extensions.contains) ?? "mp3"
        let kept = FileManager.default.temporaryDirectory.appendingPathComponent("narration-\(UUID().uuidString).\(ext)")
        try FileManager.default.moveItem(at: temp, to: kept)
        return kept
    }

    /// Rewrites the audio as AAC, so a project holds only what TrackShot itself
    /// made from the file, never a copy of an arbitrary one.
    private static func convert(_ url: URL, level: Bool) async throws -> Prepared {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("narration-\(UUID().uuidString).m4a")
        do {
            let duration = try await Task.detached(priority: .utility) {
                let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard bytes > 0, bytes <= maxBytes else { throw AutomationError("too large or empty") }
                let input = try AVAudioFile(forReading: url)
                let format = input.processingFormat
                let seconds = Double(input.length) / format.sampleRate
                guard seconds > 0.05, seconds <= maxDuration, format.channelCount <= 2,
                      let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(input.length)) else {
                    throw AutomationError("unsupported length or channels")
                }
                // One read may stop short of the end, so read until nothing comes.
                guard let part = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 65_536),
                      let from = part.floatChannelData, let to = buffer.floatChannelData else {
                    throw AutomationError("unsupported format")
                }
                while buffer.frameLength < buffer.frameCapacity, input.framePosition < input.length {
                    try input.read(into: part, frameCount: min(part.frameCapacity, buffer.frameCapacity - buffer.frameLength))
                    guard part.frameLength > 0 else { break }
                    for c in 0..<Int(format.channelCount) {
                        (to[c] + Int(buffer.frameLength)).update(from: from[c], count: Int(part.frameLength))
                    }
                    buffer.frameLength += part.frameLength
                }
                if level { Self.level(buffer) }
                let output = try AVAudioFile(forWriting: out, settings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: format.sampleRate,
                    AVNumberOfChannelsKey: format.channelCount,
                ])
                try output.write(from: buffer)
                return Double(buffer.frameLength) / format.sampleRate
            }.value
            return Prepared(url: out, duration: duration)
        } catch {
            try? FileManager.default.removeItem(at: out)
            // One answer for every cause: which files exist is not the assistant's business.
            throw AutomationError("TrackShot can’t read that as audio (at most 15 minutes and 100 MB, mono or stereo).")
        }
    }

    /// Generated speech is often far quieter than a finished video should be.
    /// Raises or lowers it to an even speaking level and rounds off the peaks.
    static func level(_ buffer: AVAudioPCMBuffer) {
        guard let data = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength), channels = Int(buffer.format.channelCount)
        guard let gain = gain(for: UnsafeBufferPointer(start: data[0], count: frames),
                              sampleRate: buffer.format.sampleRate) else { return }
        for c in 0..<channels {
            for i in 0..<frames { data[c][i] = rounded(data[c][i] * gain) }
        }
    }

    /// Measured over the spoken parts only, so pauses don't make a take louder.
    static func gain(for samples: UnsafeBufferPointer<Float>, sampleRate: Double) -> Float? {
        let block = max(1, Int(sampleRate * 0.1))
        var powers: [Float] = []
        var i = 0
        while i < samples.count {
            let end = min(samples.count, i + block)
            var sum: Float = 0
            for j in i..<end { sum += samples[j] * samples[j] }
            powers.append(sum / Float(end - i))
            i = end
        }
        guard let loudest = powers.max(), loudest > 1e-7 else { return nil }   // silence stays silence
        let spoken = powers.filter { $0 > loudest * 0.01 }
        let rms = (spoken.reduce(0, +) / Float(spoken.count)).squareRoot()
        return min(6, max(0.25, 0.14 / rms))   // about −17 dBFS
    }

    /// Straight through up to 0.6, then bending towards 0.9: never clips.
    static func rounded(_ x: Float) -> Float {
        let knee: Float = 0.6, room: Float = 0.3
        guard abs(x) > knee else { return x }
        return (x < 0 ? -1 : 1) * (knee + room * tanh((abs(x) - knee) / room))
    }

    // MARK: - Placing

    /// Puts takes on the timeline. A take starts at its moment of the recording
    /// and then plays on without losing words, across cuts.
    /// - Returns: the segments and remarks worth telling the assistant.
    static func place(_ placements: [Placement], clips: [KeptRange],
                      sourceDuration: Double) throws -> (segments: [VoiceoverSegment], notes: [String]) {
        let map = ClipMap(ranges: clips, fullDuration: sourceDuration)
        func f(_ v: Double) -> String { String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), v) }
        var segments: [VoiceoverSegment] = [], notes: [String] = []
        var previous: (end: Double, start: Double)?
        for p in placements.sorted(by: { $0.start < $1.start }) {
            if !p.existing.isEmpty {
                segments += p.existing.map { seg in
                    var seg = seg
                    seg.volume = p.volume
                    seg.originalVolume = p.originalVolume
                    return seg
                }
                previous = (map.collapsedOutputTime(forSource: p.end), p.start)
                continue
            }
            let from = map.collapsedOutputTime(forSource: p.start)
            if let previous, from < previous.end - 0.05 {
                throw AutomationError("The narration at \(f(p.start)) s starts \(f(previous.end - from)) s before the one at \(f(previous.start)) s has finished.")
            }
            let to = min(map.outputDuration, from + p.duration)
            let plan = VoiceoverPlanner.segments(recordedFrom: from, to: to, clips: clips, sourceDuration: sourceDuration,
                                                 file: p.file, fileOffsetAtStart: 0, fileDuration: p.duration,
                                                 originalVolume: p.originalVolume)
            guard !plan.segments.isEmpty else {
                throw AutomationError("The narration at \(f(p.start)) s would be silent: that part is cut out or sped up.")
            }
            if from + p.duration > map.outputDuration + 0.05 {
                notes.append("The narration at \(f(p.start)) s is cut off: it lasts \(f(from + p.duration - map.outputDuration)) s longer than the video.")
            }
            if plan.droppedSeconds > 0.05 {
                notes.append("\(f(plan.droppedSeconds)) s of the narration at \(f(p.start)) s fall on sped-up parts, which are silent.")
            }
            segments += plan.segments.map { seg in
                var seg = seg
                seg.volume = p.volume
                return seg
            }
            previous = (to, p.start)
        }
        return (segments, notes)
    }
}
