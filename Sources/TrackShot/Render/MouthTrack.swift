import Accelerate
import AVFoundation

/// How the mouth moves to a piece of speech, 100 steps a second.
///
/// Worked out from the sound itself, on this Mac, in any language: loudness
/// opens the mouth, the vowel's first resonance opens it further (a against i
/// and u), the second one spreads or rounds it (e, i against o, u), and hissing
/// sounds bring the teeth together. Everything is measured against the
/// speaker's own range, so high and low voices work alike.
struct MouthTrack: Equatable {
    static let rate = 100.0
    var open: [Float]
    var wide: [Float]
    /// Slow loudness; moves the body a little.
    var energy: [Float]

    func apply(at t: Double, to pose: inout AvatarPose) {
        // The mouth takes its shape slightly before the sound is heard.
        let x = (t + 0.03) * Self.rate
        guard x >= 0, x < Double(open.count - 1) else { return }
        let i = Int(x), f = Float(x - Double(i))
        func at(_ v: [Float]) -> Double { Double(v[i] * (1 - f) + v[i + 1] * f) }
        pose.open = at(open)
        pose.wide = at(wide)
        pose.lift = at(energy)
    }

    // MARK: Reading

    private actor Cache {
        static let shared = Cache()
        private var tracks: [String: MouthTrack] = [:]
        func track(_ key: String) -> MouthTrack? { tracks[key] }
        func keep(_ track: MouthTrack, _ key: String) {
            if tracks.count > 80 { tracks.removeAll() }
            tracks[key] = track
        }
    }

    /// nil when the file has no sound that can be read.
    static func of(_ url: URL) async -> MouthTrack? {
        let info = try? FileManager.default.attributesOfItem(atPath: url.path)
        let key = "\(url.path)|\(info?[.size] ?? 0)|\((info?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
        if let known = await Cache.shared.track(key) { return known }
        guard let samples = await read(url) else { return nil }
        let track = await Task.detached(priority: .utility) { analyse(samples) }.value
        await Cache.shared.keep(track, key)
        return track
    }

    static let sampleRate = 16_000.0

    private static func read(_ url: URL) async -> [Float]? {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio), !tracks.isEmpty,
              let seconds = try? await asset.load(.duration).seconds, seconds.isFinite, seconds > 0,
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
            AVNumberOfChannelsKey: 1, AVSampleRateKey: sampleRate,
        ])
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }
        var samples = [Float](repeating: 0, count: Int(min(seconds, 4 * 3600) * sampleRate) + 1)
        while let sb = output.copyNextSampleBuffer() {
            if Task.isCancelled { reader.cancelReading(); return nil }
            // By timestamp: a track may start late or have gaps.
            let pts = CMSampleBufferGetPresentationTimeStamp(sb).seconds
            guard pts.isFinite else { continue }
            let start = Int((pts * sampleRate).rounded())
            try? sb.withAudioBufferList { list, _ in
                guard let raw = list.first?.mData else { return }
                let count = Int(list[0].mDataByteSize) / MemoryLayout<Float>.size
                let p = raw.assumingMemoryBound(to: Float.self)
                for i in 0..<count where start + i >= 0 && start + i < samples.count { samples[start + i] = p[i] }
            }
        }
        return reader.status == .completed ? samples : nil
    }

    // MARK: Listening

    static func analyse(_ samples: [Float]) -> MouthTrack {
        let hop = Int(sampleRate / rate), size = 512
        let count = max(2, samples.count / hop + 1)
        let log2n = vDSP_Length(9)
        guard let fft = vDSP.FFT(log2n: log2n, radix: .radix2, ofType: DSPSplitComplex.self) else {
            return MouthTrack(open: .init(repeating: 0, count: count), wide: .init(repeating: 0.5, count: count),
                              energy: .init(repeating: 0, count: count))
        }
        let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: size, isHalfWindow: false)
        var level = [Float](repeating: -100, count: count)     // dB
        var height = level, front = level, hiss = level
        var chunk = [Float](repeating: 0, count: size)
        var re = [Float](repeating: 0, count: size / 2), im = re, power = re
        func band(_ lo: Double, _ hi: Double) -> Float {
            let a = Int(lo / sampleRate * Double(size)), b = min(size / 2 - 1, Int(hi / sampleRate * Double(size)))
            return power[a...b].reduce(1e-9, +)
        }
        for k in 0..<count {
            let first = k * hop - size / 2
            for i in 0..<size {
                let j = first + i
                chunk[i] = j >= 0 && j < samples.count ? samples[j] : 0
            }
            // Loudness from the middle only, to catch the brief closing of p, b and m.
            let core = chunk[(size / 2 - 160)..<(size / 2 + 160)]
            level[k] = 10 * log10(core.reduce(0) { $0 + $1 * $1 } / 320 + 1e-10)
            guard level[k] > -70 else { continue }
            vDSP.multiply(chunk, window, result: &chunk)
            re.withUnsafeMutableBufferPointer { r in
                im.withUnsafeMutableBufferPointer { m in
                    var split = DSPSplitComplex(realp: r.baseAddress!, imagp: m.baseAddress!)
                    chunk.withUnsafeBytes {
                        vDSP_ctoz($0.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(size / 2))
                    }
                    fft.forward(input: split, output: &split)
                    vDSP.squareMagnitudes(split, result: &power)
                }
            }
            height[k] = log10(band(600, 1100) / band(200, 450))
            front[k] = log10(band(1600, 3000) / band(500, 1150))
            hiss[k] = log10(band(4200, 7600) / band(200, 3000))
        }

        let heard = level.filter { $0 > -60 }.sorted()
        guard heard.count > 5 else {
            return MouthTrack(open: .init(repeating: 0, count: count), wide: .init(repeating: 0.5, count: count),
                              energy: .init(repeating: 0, count: count))
        }
        let loud = heard[Int(Double(heard.count - 1) * 0.92)]
        let voiced = (0..<count).filter { level[$0] > loud - 18 && hiss[$0] < 0 }
        /// Where a value lies in this speaker's own range, 0…1.
        func scale(_ values: [Float]) -> (Float) -> Float {
            let sorted = voiced.map { values[$0] }.sorted()
            guard sorted.count > 10 else { return { _ in 0.5 } }
            let lo = sorted[sorted.count / 10], hi = sorted[sorted.count * 9 / 10]
            // A single held sound has no range to speak of; it sits in the middle.
            guard hi - lo > 0.15 else { return { _ in 0.5 } }
            return { min(1, max(0, ($0 - lo) / (hi - lo))) }
        }
        let tall = scale(height), forward = scale(front)
        var open = [Float](repeating: 0, count: count), wide = [Float](repeating: 0.5, count: count), energy = open
        for k in 0..<count {
            let strength = min(1, max(0, (level[k] - loud + 24) / 24))
            energy[k] = strength
            if hiss[k] > 0.1, level[k] > -60 {
                open[k] = 0.18 * min(1, strength * 2)
                wide[k] = 0.8
            } else if strength > 0 {
                open[k] = min(1, pow(strength, 1.1) * (0.45 + 0.65 * tall(height[k])))
                wide[k] = 0.5 + (forward(front[k]) - 0.5) * min(1, strength * 2)
            }
        }
        return MouthTrack(open: smooth(open, rise: 0.018, fall: 0.022), wide: smooth(wide, rise: 0.06, fall: 0.06),
                          energy: smooth(energy, rise: 0.25, fall: 0.4))
    }

    /// Forwards and backwards, so that smoothing doesn't delay anything.
    private static func smooth(_ v: [Float], rise: Double, fall: Double) -> [Float] {
        let up = Float(1 - exp(-1 / (rate * rise))), down = Float(1 - exp(-1 / (rate * fall)))
        func pass(_ v: some Sequence<Float>) -> [Float] {
            var y: Float?
            return v.map { x in
                let next = y.map { $0 + (x - $0) * (x > $0 ? up : down) } ?? x
                y = next
                return next
            }
        }
        return pass(pass(v).reversed()).reversed()
    }
}
