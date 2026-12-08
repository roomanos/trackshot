import Foundation

/// How a text arrives on screen — the "Basic" entrance set from Canva. The exit
/// is always a short fade (an instant cut for `.none`), so a caption never
/// lingers. One pure function drives both the export and the picker's live
/// previews, so what the tile shows is what the video gets.
enum TextAnimation: String, Codable, CaseIterable, Identifiable {
    case none, fade, rise, pan, pop, wipe, blur, breathe, baseline, drift, tumble, typewriter

    var id: String { rawValue }

    var label: String {
        switch self {
        case .none: return "None"
        case .fade: return "Fade"
        case .rise: return "Rise"
        case .pan: return "Pan"
        case .pop: return "Pop"
        case .wipe: return "Wipe"
        case .blur: return "Blur"
        case .breathe: return "Breathe"
        case .baseline: return "Baseline"
        case .drift: return "Drift"
        case .tumble: return "Tumble"
        case .typewriter: return "Typewriter"
        }
    }

    /// Entrance length in seconds. Typewriter paces itself by the text's length.
    func entranceDuration(characters: Int) -> Double {
        switch self {
        case .none: return 0
        case .fade: return 0.4
        case .rise, .pan, .baseline: return 0.6
        case .pop: return 0.5
        case .wipe, .blur, .tumble: return 0.7
        case .breathe: return 0.9
        case .drift: return 1.2
        case .typewriter: return min(3.0, max(0.4, Double(characters) * 0.045))
        }
    }

    /// The text's state `p` of the way through its entrance (0 = start, 1 = settled).
    func frame(at p: Double) -> TextAnimationFrame {
        guard p < 1 else { return TextAnimationFrame() }   // settled exactly, no float residue
        let p = max(0, p)
        let out = Self.easeOutCubic(p)
        var f = TextAnimationFrame()
        switch self {
        case .none:
            break
        case .fade:
            f.alpha = p * p * (3 - 2 * p)
        case .rise:
            f.dy = -(1 - out) * 60
            f.alpha = min(1, Self.easeOutCubic(p * 1.6))
        case .pan:
            f.dx = -(1 - out) * 140
            f.alpha = min(1, Self.easeOutCubic(p * 1.8))
        case .pop:
            f.scale = 0.4 + 0.6 * Self.easeOutBack(p)
            f.alpha = min(1, p * 3)
        case .wipe:
            f.reveal = p < 0.5 ? 4 * p * p * p : 1 - pow(-2 * p + 2, 3) / 2
        case .blur:
            f.blur = (1 - out) * 24
            f.scale = 1 + (1 - out) * 0.04
            f.alpha = out
        case .breathe:
            f.scale = 0.86 + 0.14 * out
            f.alpha = min(1, Self.easeOutCubic(p * 1.4))
        case .baseline:
            f.clipRise = 1 - out
        case .drift:
            f.dx = -(1 - out) * 60
            f.alpha = out
        case .tumble:
            f.rotation = -(1 - out) * 0.35
            f.scale = 0.7 + 0.3 * out
            f.alpha = min(1, p * 2)
        case .typewriter:
            f.typed = p
            f.alpha = min(1, p * 10)   // the card itself appears at once
        }
        return f
    }

    private static func easeOutCubic(_ x: Double) -> Double {
        let x = min(1, max(0, x))
        return 1 - pow(1 - x, 3)
    }

    /// Ease-out with a small overshoot (peaks ~6% past the end) — Canva's "Pop".
    private static func easeOutBack(_ x: Double) -> Double {
        let c1 = 1.2, c3 = c1 + 1
        return 1 + c3 * pow(x - 1, 3) + c1 * pow(x - 1, 2)
    }
}

/// One moment of a text entrance. Distances are reference pixels on a
/// 1920-wide canvas (the renderer scales them to the real canvas).
struct TextAnimationFrame: Equatable {
    var alpha: Double = 1
    var dx: Double = 0          // + right
    var dy: Double = 0          // + up
    var scale: Double = 1       // about the card's centre
    var rotation: Double = 0    // radians, + counter-clockwise, about the centre
    var blur: Double = 0        // Gaussian sigma
    var reveal: Double = 1      // wipe: share of the width shown, left to right
    var clipRise: Double = 0    // baseline: share of the card still below its own bottom edge
    var typed: Double = 1       // typewriter: share of the characters shown

    var isSettled: Bool { self == TextAnimationFrame() }
}
