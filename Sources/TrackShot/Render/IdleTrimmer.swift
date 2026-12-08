import Foundation

/// Finds the "active" stretches of a recording (mouse movement, clicks, or
/// keystrokes) and returns kept ranges that cut out long idle pauses — the
/// one-button "remove dead air" feature. Works purely from events.json, so it
/// needs no audio decoding.
enum IdleTrimmer {
    /// - minPause: idle stretches longer than this (seconds) are cut.
    /// - padding: keep this much time around each active moment for breathing room.
    static func activeRanges(events: EventsFile, minPause: Double = 1.2, padding: Double = 0.3) -> [KeptRange] {
        let duration = max(0.1, events.meta.duration)
        let moveThreshold = max(3.0, Double(events.meta.pixelWidth) * 0.004)   // ignore tiny jitter

        // Timestamps where something happened.
        var active: [Double] = []
        let samples = events.samples
        if let first = samples.first {
            var lastX = first.x, lastY = first.y
            for s in samples where hypot(s.x - lastX, s.y - lastY) > moveThreshold {
                active.append(s.t)
                lastX = s.x; lastY = s.y
            }
        }
        active.append(contentsOf: events.clicks.map { $0.t })
        active.append(contentsOf: (events.keystrokes ?? []).map { $0.t })
        active.sort()

        guard let firstActive = active.first else {
            return [KeptRange(start: 0, end: duration)]
        }

        // Group activity into ranges, cutting gaps longer than minPause.
        var ranges: [KeptRange] = []
        var rangeStart = max(0, firstActive - padding)
        var lastActive = firstActive
        for t in active.dropFirst() {
            if t - lastActive > minPause {
                ranges.append(KeptRange(start: rangeStart, end: min(duration, lastActive + padding)))
                rangeStart = max(0, t - padding)
            }
            lastActive = t
        }
        ranges.append(KeptRange(start: rangeStart, end: min(duration, lastActive + padding)))

        // Merge ranges that now touch or overlap after padding.
        var merged: [KeptRange] = []
        for r in ranges.sorted(by: { $0.start < $1.start }) {
            if var last = merged.last, r.start <= last.end + 0.05 {
                last.end = max(last.end, r.end)
                merged[merged.count - 1] = last
            } else {
                merged.append(r)
            }
        }
        return merged.filter { $0.duration > 0.1 }
    }
}
