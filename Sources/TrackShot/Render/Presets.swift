import Foundation

/// One-tap output target: resolution + frame rate + codec (+ optional aspect).
/// `aspect == nil` keeps the current aspect (quality presets shouldn't reshape).
struct ExportPreset: Identifiable, Hashable {
    let id: String
    let name: String
    let subtitle: String
    let aspect: CanvasAspect?
    let resolutionCap: Int?
    let fps: Int
    let hevc: Bool

    /// True when the current export settings already match this preset — used to
    /// highlight the active preset pill.
    func matches(resolutionCap cap: Int?, fps f: Int, hevc h: Bool, aspect a: CanvasAspect) -> Bool {
        resolutionCap == cap && fps == f && hevc == h && (aspect == nil || aspect == a)
    }

    static let presets: [ExportPreset] = [
        ExportPreset(id: "fast",     name: "Fast",     subtitle: "1080p · 30",   aspect: nil,       resolutionCap: 1920, fps: 30, hevc: false),
        ExportPreset(id: "standard", name: "Standard", subtitle: "1440p · 60",   aspect: nil,       resolutionCap: 2560, fps: 60, hevc: false),
        ExportPreset(id: "high",     name: "High",     subtitle: "Native · HEVC", aspect: nil,      resolutionCap: nil,  fps: 60, hevc: true),
        ExportPreset(id: "square",   name: "Square",   subtitle: "1:1 · 1080",   aspect: .square,   resolutionCap: 1080, fps: 60, hevc: false),
        ExportPreset(id: "vertical", name: "Vertical", subtitle: "9:16 · 1080",  aspect: .vertical, resolutionCap: 1920, fps: 60, hevc: false),
    ]
}

/// One-tap look: a curated bundle of compositing settings the user can start
/// from, then fine-tune. Applied over the current settings so trim/aspect
/// choices already made are preserved.
struct StylePreset: Identifiable {
    let id: String
    let name: String
    /// Representative background for the panel's mini preview card.
    let previewBackground: BackgroundChoice
    let apply: (inout ComposeSettings) -> Void

    static let presets: [StylePreset] = [
        StylePreset(id: "clean", name: "Clean", previewBackground: .gradient("graphite")) { s in
            s.background = .gradient("graphite")
            s.aspect = .auto
            s.paddingFraction = 0.06
            s.cornerRadius = 20
            s.shadow = true
            s.cursorSpotlight = false
            s.zoom.enabled = true
            s.zoom.maxZoom = 1.7
        },
        StylePreset(id: "vibrant", name: "Vibrant", previewBackground: .gradient("candy")) { s in
            s.background = .gradient("candy")
            s.aspect = .auto
            s.paddingFraction = 0.09
            s.cornerRadius = 28
            s.shadow = true
            s.cursorSpotlight = false
            s.zoom.enabled = true
            s.zoom.maxZoom = 1.9
        },
        StylePreset(id: "focus", name: "Focus", previewBackground: .solid("black")) { s in
            s.background = .solid("black")
            s.aspect = .auto
            s.paddingFraction = 0.05
            s.cornerRadius = 16
            s.shadow = false
            s.cursorSpotlight = true
            s.spotlightDim = 0.5
            s.zoom.enabled = true
            s.zoom.maxZoom = 2.1
        },
        StylePreset(id: "social", name: "Social", previewBackground: .gradient("sunset")) { s in
            s.background = .gradient("sunset")
            s.aspect = .vertical
            s.paddingFraction = 0.08
            s.cornerRadius = 30
            s.shadow = true
            s.cursorSpotlight = false
            s.zoom.enabled = true
            s.zoom.maxZoom = 2.0
        },
    ]
}
