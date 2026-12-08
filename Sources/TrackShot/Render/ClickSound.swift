import AVFoundation

/// The short "tick" mixed into preview + export audio at every click when the
/// Click sound setting is on. Synthesised deterministically on first use and
/// cached in Application Support, so the app bundle ships no audio resource
/// and the packaging/notarization flow is untouched.
///
/// WAV (48 kHz mono 16-bit) rather than a compressed format: codec priming
/// delay would shift a 60 ms sound audibly off the visual click.
enum ClickSoundLibrary {
    static let sampleRate = 48_000
    static let duration = 0.06

    /// Bump when the synthesis below changes so stale cached files regenerate.
    private static let fileName = "click-tick-v2.wav"

    /// URL of the generated tick, writing it if missing. Nil only if the
    /// Application Support directory is unwritable.
    static var url: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first else { return nil }
        let dir = base.appendingPathComponent("TrackShot", isDirectory: true)
        let file = dir.appendingPathComponent(fileName)
        if FileManager.default.fileExists(atPath: file.path) { return file }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try wavData(samples: synthesize()).write(to: file, options: .atomic)
            return file
        } catch {
            return nil
        }
    }

    static var asset: AVURLAsset? { url.map { AVURLAsset(url: $0) } }

    /// A soft mechanical "tock": a seeded-noise transient for the attack plus
    /// two exponentially decaying sines for the body. Fully deterministic.
    private static func synthesize() -> [Int16] {
        let n = Int(Double(sampleRate) * duration)
        var seed: UInt64 = 0x5EED_C11C
        func noise() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            // Top 53 bits → [0, 1) → recentre to zero-mean [-1, 1).
            return Double(seed >> 11) / Double(1 << 53) * 2 - 1
        }
        var out = [Int16](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / Double(sampleRate)
            var s = 0.8 * sin(2 * .pi * 1750 * t) * exp(-t / 0.008)
            s += 0.5 * sin(2 * .pi * 820 * t) * exp(-t / 0.016)
            if t < 0.003 { s += 0.5 * noise() * exp(-t / 0.0012) }
            // Short fades kill the start/end pops.
            if t < 0.001 { s *= t / 0.001 }
            let remaining = duration - t
            if remaining < 0.012 { s *= remaining / 0.012 }
            s = max(-1, min(1, s * 0.55))
            out[i] = Int16(s * Double(Int16.max))
        }
        return out
    }

    /// Minimal RIFF/WAVE container: 44-byte header + little-endian PCM.
    private static func wavData(samples: [Int16]) -> Data {
        var data = Data(capacity: 44 + samples.count * 2)
        func put(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func put(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        let byteCount = UInt32(samples.count * 2)
        data.append(contentsOf: Array("RIFF".utf8)); put(36 + byteCount)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); put(UInt32(16))
        put(UInt16(1))                       // PCM
        put(UInt16(1))                       // mono
        put(UInt32(sampleRate))
        put(UInt32(sampleRate * 2))          // byte rate
        put(UInt16(2))                       // block align
        put(UInt16(16))                      // bits per sample
        data.append(contentsOf: Array("data".utf8)); put(byteCount)
        for s in samples { withUnsafeBytes(of: s.littleEndian) { data.append(contentsOf: $0) } }
        return data
    }
}
