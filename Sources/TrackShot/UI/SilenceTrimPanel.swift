import SwiftUI

/// The Remove Silence tool: a live-previewing panel rather than a blind menu
/// item. Every change to a slider re-plans immediately — the strip at the top
/// and the waveform track behind the panel both mark exactly what would go, and
/// the summary says what it costs — so the user commits to a result they have
/// already seen instead of applying, looking, and undoing.
struct SilenceTrimPanel: View {
    @Binding var options: SilenceOptions
    let envelope: AudioEnvelope?
    let plan: SilencePlan?
    let sourceDuration: Double
    /// Threshold the recording's own noise floor suggests; the Auto button
    /// snaps back to it.
    let suggestedThresholdDB: Double
    let onApply: () -> Void
    let onCancel: () -> Void

    @Environment(\.colorScheme) private var scheme

    private var canApply: Bool {
        guard let plan else { return false }
        return !plan.isEmpty && !plan.removesEverything
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            MiniWaveformStrip(envelope: envelope,
                              cuts: plan?.cuts ?? [],
                              thresholdDB: options.thresholdDB,
                              duration: max(0.1, sourceDuration))
                .frame(height: 54)
            summary
            Divider().opacity(0.5)
            controls
            footer
        }
        .padding(16)
        .frame(width: 372)
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "waveform.badge.minus")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.tint)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text("Remove Silence").font(.headline)
                Text("Cuts the quiet gaps and closes the timeline.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Summary

    @ViewBuilder
    private var summary: some View {
        let fill = RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color.primary.opacity(scheme == .dark ? 0.07 : 0.05))

        Group {
            if let plan, !plan.isEmpty, !plan.removesEverything {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("−\(Self.duration(plan.removedSeconds))")
                        .font(.system(size: 26, weight: .semibold, design: .rounded))
                        .foregroundStyle(.tint)
                        .contentTransition(.numericText())
                    VStack(alignment: .leading, spacing: 2) {
                        Text(plan.cuts.count == 1 ? "1 cut removed" : "\(plan.cuts.count) cuts removed")
                            .font(.caption.weight(.medium))
                        Text("\(Self.duration(plan.currentDuration)) → \(Self.duration(plan.resultDuration))")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.horizontal, 12).padding(.vertical, 10)
                .background(fill)
            } else {
                HStack(spacing: 9) {
                    Image(systemName: warningIcon)
                        .foregroundStyle(plan?.removesEverything == true ? .orange : .secondary)
                    Text(warningText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12).padding(.vertical, 10)
                .background(fill)
            }
        }
        .animation(.easeOut(duration: 0.18), value: plan?.removedSeconds ?? -1)
    }

    private var warningIcon: String {
        guard let plan else { return "hourglass" }
        return plan.removesEverything ? "exclamationmark.triangle" : "checkmark.circle"
    }

    private var warningText: String {
        guard let plan else { return "Reading the audio…" }
        if plan.removesEverything {
            return "Everything is below this threshold — lower “Silence below” to keep your quietest passages."
        }
        return "No silence to remove at this setting. Raise “Silence below” or shorten “Longer than”."
    }

    // MARK: Controls

    private var controls: some View {
        VStack(alignment: .leading, spacing: 12) {
            slider(title: "Silence below",
                   value: $options.thresholdDB,
                   range: SilenceOptions.thresholdRange,
                   readout: String(format: "%.0f dB", options.thresholdDB),
                   help: "Anything quieter than this counts as silence.") {
                Button("Auto") { options.thresholdDB = suggestedThresholdDB }
                    .buttonStyle(.link)
                    .font(.caption)
                    .help("Set from this recording’s own noise floor")
            }
            slider(title: "Longer than",
                   value: $options.minSilence,
                   range: SilenceOptions.minSilenceRange,
                   readout: String(format: "%.2f s", options.minSilence),
                   help: "Shorter pauses are breathing room and stay in.")
            slider(title: "Keep padding",
                   value: $options.padding,
                   range: SilenceOptions.paddingRange,
                   readout: String(format: "%.2f s", options.padding),
                   help: "Time kept on both sides of every sound, so words aren’t clipped.")
        }
    }

    /// Same row without an extra control next to the readout.
    private func slider(title: String, value: Binding<Double>,
                        range: ClosedRange<Double>, readout: String, help: String) -> some View {
        slider(title: title, value: value, range: range, readout: readout, help: help,
               trailing: { EmptyView() })
    }

    @ViewBuilder
    private func slider<Trailing: View>(title: String, value: Binding<Double>,
                                        range: ClosedRange<Double>, readout: String,
                                        help: String,
                                        @ViewBuilder trailing: () -> Trailing) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(title).font(.caption.weight(.medium))
                Spacer()
                trailing()
                Text(readout)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Slider(value: value, in: range).controlSize(.small)
        }
        .help(help)
    }

    // MARK: Footer

    private var footer: some View {
        HStack {
            Spacer()
            Button("Cancel", action: onCancel)
                .keyboardShortcut(.cancelAction)
            Button("Remove Silence", action: onApply)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canApply)
        }
    }

    /// mm:ss for anything a minute or longer, seconds with one decimal below —
    /// "−4.2 s" reads better than "−0:04" for a small saving.
    static func duration(_ t: Double) -> String {
        let v = max(0, t)
        if v < 60 { return String(format: "%.1f s", v) }
        return String(format: "%d:%02d", Int(v) / 60, Int(v.rounded()) % 60)
    }
}
