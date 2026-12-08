import SwiftUI

// MARK: - Camera bubble shape

/// The bubble's outline as a SwiftUI shape, drawn from the same points the
/// renderer uses — the picker shows exactly what the video gets.
struct CameraShapeOutline: Shape {
    let shape: CameraShape

    func path(in rect: CGRect) -> Path {
        // Fit the shape's own aspect inside the rect.
        var box = rect
        if rect.width / rect.height > shape.aspect {
            box.size.width = rect.height * shape.aspect
        } else {
            box.size.height = rect.width / shape.aspect
        }
        box.origin = CGPoint(x: rect.midX - box.width / 2, y: rect.midY - box.height / 2)
        // Unit space is y-up; SwiftUI is y-down.
        let points = shape.outline(in: CGRect(x: -1, y: -1, width: 2, height: 2), count: 120,
                                   cornerRadius: 0.22)
            .map { CGPoint(x: box.midX + $0.x * box.width / 2, y: box.midY - $0.y * box.height / 2) }
        var path = Path()
        path.addLines(points)
        path.closeSubpath()
        return path
    }
}

struct CameraShapePicker: View {
    @Binding var selection: CameraShape

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Shape")
            HStack(spacing: 6) {
                ForEach(CameraShape.allCases) { shape in
                    ShapeTile(shape: shape, isSelected: selection == shape) { selection = shape }
                }
            }
        }
    }

    private struct ShapeTile: View {
        let shape: CameraShape
        let isSelected: Bool
        let action: () -> Void
        @State private var hovering = false

        var body: some View {
            Button(action: action) {
                VStack(spacing: 4) {
                    CameraShapeOutline(shape: shape)
                        .fill(LinearGradient(colors: isSelected
                                                ? [Color.accentColor, Color.accentColor.opacity(0.7)]
                                                : [Color.primary.opacity(0.55), Color.primary.opacity(0.32)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 30, height: 26)
                    Text(shape.label)
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(isSelected ? .primary : .secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(isSelected ? 0.10 : (hovering ? 0.07 : 0.04))))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Color.accentColor, lineWidth: 1.5)
                    .opacity(isSelected ? 1 : 0))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .help(shape.label)
        }
    }
}

// MARK: - Camera bubble rim

struct CameraBorderPicker: View {
    @Binding var selection: CameraBorder

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Border")
            HStack(spacing: 7) {
                ForEach(CameraBorder.allCases) { border in
                    RimSwatch(border: border, isSelected: selection == border) { selection = border }
                }
            }
        }
    }

    private struct RimSwatch: View {
        let border: CameraBorder
        let isSelected: Bool
        let action: () -> Void
        @State private var hovering = false

        var body: some View {
            ZStack {
                if border.enabled {
                    Circle().fill(LinearGradient(
                        colors: border.colors.map { Color(red: $0.r, green: $0.g, blue: $0.b) },
                        startPoint: .topLeading, endPoint: .bottomTrailing))
                } else {
                    Circle().fill(Color.primary.opacity(0.06))
                    Image(systemName: "slash.circle")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 22, height: 22)
            .overlay(Circle().stroke(Color.primary.opacity(0.15), lineWidth: 0.5))
            .padding(2.5)
            .overlay(Circle().stroke(Color.accentColor, lineWidth: 2).opacity(isSelected ? 1 : 0))
            .scaleEffect(hovering ? 1.08 : 1)
            .animation(.easeOut(duration: 0.12), value: hovering)
            .contentShape(Circle())
            .onHover { hovering = $0 }
            .onTapGesture(perform: action)
            .help(border.label)
        }
    }
}

// MARK: - Text entrance animation

/// A grid of entrance animations, Canva-style: each tile plays its animation
/// while hovered (and the chosen one loops), so you see it before picking.
struct TextAnimationPicker: View {
    let selection: TextAnimation
    let onPick: (TextAnimation) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Entrance")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(74), spacing: 8), count: 4), spacing: 8) {
                ForEach(TextAnimation.allCases) { anim in
                    AnimationTile(animation: anim, isSelected: anim == selection) { onPick(anim) }
                }
            }
            Text("The text leaves with a short fade.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(14)
    }

    private struct AnimationTile: View {
        let animation: TextAnimation
        let isSelected: Bool
        let action: () -> Void
        @State private var playingSince: Date?

        var body: some View {
            Button(action: action) {
                VStack(spacing: 5) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.primary.opacity(isSelected ? 0.12 : 0.06))
                        TimelineView(.animation(paused: playingSince == nil)) { context in
                            AnimatedSample(animation: animation, frame: frame(at: context.date))
                        }
                    }
                    .frame(width: 74, height: 50)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(Color.accentColor, lineWidth: 2)
                        .opacity(isSelected ? 1 : 0))
                    Text(animation.label)
                        .font(.caption2.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? .primary : .secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { inside in playingSince = inside ? Date() : nil }
        }

        /// Loops the entrance with a short hold on the settled text.
        private func frame(at date: Date) -> TextAnimationFrame {
            guard let start = playingSince else { return TextAnimationFrame() }
            let duration = animation.entranceDuration(characters: AnimatedSample.text.count)
            guard duration > 0 else { return TextAnimationFrame() }
            let elapsed = date.timeIntervalSince(start).truncatingRemainder(dividingBy: duration + 0.8)
            return animation.frame(at: elapsed / duration)
        }
    }

    /// "Aa" posed by one animation frame — the renderer's math, at tile scale.
    private struct AnimatedSample: View {
        static let text = "Aa"
        let animation: TextAnimation
        let frame: TextAnimationFrame
        /// Reference pixels (1920-wide canvas) → tile points.
        private let k: CGFloat = 0.2

        var body: some View {
            let f = frame
            let shown = Int((f.typed * Double(Self.text.count)).rounded(.down))
            (Text(String(Self.text.prefix(shown)))
                + Text(String(Self.text.dropFirst(shown))).foregroundColor(.clear))
                .font(.system(size: 20, weight: .bold, design: .rounded))
                .foregroundColor(.primary)
                .mask(wipeMask(f.reveal))
                .offset(y: CGFloat(f.clipRise) * 26)
                .frame(height: 26)
                .clipped()
                .blur(radius: CGFloat(f.blur) * k)
                .scaleEffect(f.scale)
                .rotationEffect(.radians(-f.rotation))   // renderer is y-up
                .offset(x: CGFloat(f.dx) * k, y: -CGFloat(f.dy) * k)
                .opacity(f.alpha)
        }

        private func wipeMask(_ reveal: Double) -> some View {
            let edge = reveal * 1.25
            let solid = min(1, max(0, edge - 0.25))
            return LinearGradient(stops: [
                .init(color: .white, location: solid),
                .init(color: .white.opacity(0), location: min(1, max(solid + 0.0001, edge))),
            ], startPoint: .leading, endPoint: .trailing)
        }
    }
}
