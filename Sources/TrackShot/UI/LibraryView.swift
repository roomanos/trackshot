import SwiftUI
import AVKit

/// The app's home screen: a grid of recordings to pick from, plus a New
/// Recording button. Shown in the main window whenever no clip is being edited.
struct LibraryView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject private var thumbs = ThumbnailStore.shared
    @Environment(\.colorScheme) private var scheme
    @AppStorage("libraryFavoritesOnly") private var favoritesOnly = false
    /// The one sheet this screen can show — see the single `.sheet` below.
    @State private var activeSheet: LibrarySheet?

    private enum LibrarySheet: Identifiable {
        case update(AppUpdate)
        /// A recording being previewed (plain playback, no editor).
        case preview(RecordingSession)

        var id: String {
            switch self {
            case .update(let u): return "update-\(u.version)"
            case .preview(let s): return "preview-\(s.id)"
            }
        }
    }

    private let columns = [GridItem(.adaptive(minimum: 260, maximum: 320), spacing: 20)]

    private var visibleSessions: [RecordingSession] {
        favoritesOnly ? appState.sessions.filter(\.isFavorite) : appState.sessions
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if appState.sessions.isEmpty {
                emptyState
            } else if visibleSessions.isEmpty {
                noFavoritesState
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 22) {
                        ForEach(visibleSessions) { session in
                            RecordingCard(session: session,
                                          item: thumbs.item(for: session),
                                          onPlay: { activeSheet = .preview(session) },
                                          onOpen: { open(session) },
                                          onReveal: { NSWorkspace.shared.activateFileViewerSelecting([session.folderURL]) },
                                          onRename: { rename(session) },
                                          onDelete: { delete(session) },
                                          onToggleFavorite: { toggleFavorite(session) })
                        }
                    }
                    .padding(28)
                    .frame(maxWidth: 1400)
                    .frame(maxWidth: .infinity)   // center the grid on wide windows
                }
            }
        }
        .background(EditorPalette.canvas(scheme).ignoresSafeArea())
        .task { appState.refreshSessions() }
        .animation(.easeInOut(duration: 0.25), value: appState.updateChecker.available)
        // ONE sheet modifier, switched by case. Stacking two `.sheet`s on the
        // same view is undefined in SwiftUI — only one of them reliably
        // presents — so update-vs-preview must share a single presentation.
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .update(let upd):
                UpdateSheet(
                    update: upd,
                    onDownload: {
                        NSWorkspace.shared.open(upd.url)
                        activeSheet = nil
                    },
                    onSkip: {
                        appState.updateChecker.skip(upd.version)
                        activeSheet = nil
                    },
                    onLater: { activeSheet = nil })
            case .preview(let session):
                PreviewSheet(
                    session: session,
                    onEdit: {
                        activeSheet = nil
                        open(session)
                    },
                    onClose: { activeSheet = nil })
            }
        }
    }

    private var header: some View {
        VStack(alignment: .trailing, spacing: 6) {
            HStack(spacing: 14) {
                // The .icns artwork already carries its squircle shape plus ~8.5%
                // transparent margins per side, so render it a touch larger and trim
                // the margin — the visible tile then fills a crisp 40×40 slot.
                AppIconBadge(size: 48)
                    .padding(-4)
                    .shadow(color: .black.opacity(0.18), radius: 4, y: 2)
                VStack(alignment: .leading, spacing: 1) {
                    Text("TrackShot").font(.title2.weight(.bold))
                    Text(appState.sessions.isEmpty ? "Screen recorder"
                         : "^[\(appState.sessions.count) recording](inflect: true)")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                if let upd = appState.updateChecker.available {
                    Button {
                        activeSheet = .update(upd)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.up.circle.fill")
                            Text("Update to \(upd.version)")
                        }
                        .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .help("A newer version of TrackShot is available")
                    .transition(.opacity)
                }
                Button {
                    favoritesOnly.toggle()
                } label: {
                    Image(systemName: favoritesOnly ? "heart.fill" : "heart")
                        .font(.body)
                        .foregroundStyle(favoritesOnly ? Color.pink : Color.secondary)
                }
                .buttonStyle(.plain)
                .help(favoritesOnly ? "Show all recordings" : "Show favorites only")
                Button {
                    Task { await appState.importVideo() }
                } label: {
                    if appState.isImportingVideo {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Open Video…", systemImage: "square.and.arrow.down")
                            .fontWeight(.medium)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(appState.isImportingVideo)
                .help("Edit an existing video file — add backgrounds, zoom, captions and export")
                Button {
                    Task { await appState.startRecording() }
                } label: {
                    Label("New Recording", systemImage: "record.circle.fill")
                        .fontWeight(.semibold)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut("r", modifiers: [.command, .shift])
            }
            // The record hotkey on its own line under the buttons, flush with the
            // window's right edge. It used to hang off the New Recording button in
            // an overlay: wider than the button, it ran past the window edge, and
            // the offset meant to drop it below the button stopped applying, so
            // it sat over the buttons. In the layout it can do neither. The empty
            // library carries its own copy under the big button, so skip it there.
            if !appState.sessions.isEmpty {
                RecordShortcutHint()
            }
        }
        .padding(.horizontal, 28)
        .padding(.top, 20)
        .padding(.bottom, 14)
    }

    private var emptyState: some View {
        VStack(spacing: 18) {
            Spacer()
            ZStack {
                Circle().fill(Color.accentColor.opacity(0.12)).frame(width: 110, height: 110)
                Image(systemName: "record.circle")
                    .font(.system(size: 46, weight: .regular))
                    .foregroundStyle(.tint)
            }
            Text("Capture your first recording")
                .font(.title2.weight(.semibold))
            Text("Record your screen — your recordings appear\nhere to edit and export.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            VStack(spacing: 7) {
                Button {
                    Task { await appState.startRecording() }
                } label: {
                    Label("New Recording", systemImage: "record.circle.fill")
                        .fontWeight(.semibold)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                RecordShortcutHint()
            }
            .padding(.top, 4)
            Button {
                Task { await appState.importVideo() }
            } label: {
                if appState.isImportingVideo {
                    ProgressView().controlSize(.small)
                } else {
                    Text("or open an existing video…")
                }
            }
            .buttonStyle(.link)
            .disabled(appState.isImportingVideo)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Shown when the favorites filter is on but nothing is favorited (yet).
    private var noFavoritesState: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "heart")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text("No favorites yet")
                .font(.title3.weight(.semibold))
            Text("Hover a recording and click the heart to keep it here.")
                .foregroundStyle(.secondary)
            Button("Show All Recordings") { favoritesOnly = false }
                .padding(.top, 4)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func toggleFavorite(_ session: RecordingSession) {
        session.setFavorite(!session.isFavorite)
        appState.refreshSessions()
    }

    private func open(_ session: RecordingSession) { appState.editingSession = session }

    private func rename(_ session: RecordingSession) {
        let alert = NSAlert()
        alert.messageText = "Rename Recording"
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = session.customName ?? session.dateTitle
        field.placeholderString = session.dateTitle
        alert.accessoryView = field
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            session.setCustomName(field.stringValue)
            appState.refreshSessions()
        }
    }

    private func delete(_ session: RecordingSession) {
        if appState.editingSession == session { appState.editingSession = nil }
        NSWorkspace.shared.recycle([session.folderURL]) { _, _ in
            Task { @MainActor in appState.refreshSessions() }
        }
    }
}

/// A premium "What's New" update sheet — shown when a newer TrackShot is
/// available. No auto-installer; "Download Update" opens the download page.
private struct UpdateSheet: View {
    let update: AppUpdate
    let onDownload: () -> Void
    let onSkip: () -> Void
    let onLater: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                AppIconBadge(size: 52)
                    .padding(-4)
                    .shadow(color: .black.opacity(0.18), radius: 4, y: 2)
                VStack(alignment: .leading, spacing: 2) {
                    Text("TrackShot \(update.version) is available")
                        .font(.title3.weight(.bold))
                    Text(update.date.isEmpty
                         ? "You have \(UpdateChecker.currentVersion)"
                         : "You have \(UpdateChecker.currentVersion) · released \(update.date)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(20)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("What's New")
                        .font(.headline)
                    ForEach(Array(update.notes.enumerated()), id: \.offset) { _, note in
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "sparkles")
                                .font(.caption)
                                .foregroundStyle(.tint)
                                .padding(.top, 3)
                            Text(note)
                                .font(.callout)
                                .foregroundStyle(.primary.opacity(0.9))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if update.notes.isEmpty {
                        Text("Bug fixes and improvements.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            .frame(maxHeight: 260)

            Divider()

            HStack(spacing: 12) {
                Button("Skip This Version", action: onSkip)
                    .buttonStyle(.link)
                Spacer()
                Button("Later", action: onLater)
                    .keyboardShortcut(.cancelAction)
                Button(action: onDownload) {
                    Label("Download Update", systemImage: "arrow.down.circle.fill")
                        .fontWeight(.semibold)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
            .padding(20)
        }
        .frame(width: 460)
    }
}

/// Sizing rules for the preview sheet, kept pure so the overflow behaviour is
/// unit-testable: a 9:16 phone-shaped recording must not grow a sheet taller
/// than the display it opens on.
enum PreviewLayout {
    /// Widest the video area is ever drawn, regardless of screen size.
    static let maxWidth: CGFloat = 760
    /// The header (title + Edit/Done) needs room even when the video is narrow.
    static let minSheetWidth: CGFloat = 460
    /// Room the header and the sheet's own margins take off the screen.
    static let chromeHeight: CGFloat = 76

    /// The space a sheet may occupy on `screen` — deliberately short of the
    /// full visible frame so the sheet never touches the screen edges.
    static func availableArea(screen: CGSize) -> CGSize {
        CGSize(width: screen.width * 0.9,
               height: max(200, screen.height * 0.85 - chromeHeight))
    }

    /// Aspect-fits `video` into `available`, capped at `maxWidth`. Returns the
    /// on-screen size of the video area; never exceeds either bound.
    static func videoSize(video: CGSize, available: CGSize) -> CGSize {
        // Round DOWN, never up: rounding a fitted edge up by a fraction is
        // enough to push the sheet past the screen it was fitted to.
        guard video.width > 1, video.height > 1 else {
            let w = min(maxWidth, available.width)
            return CGSize(width: w.rounded(.down),
                          height: min(w * 9 / 16, available.height).rounded(.down))
        }
        let boxW = max(160, min(maxWidth, available.width))
        let boxH = max(120, available.height)
        let scale = min(boxW / video.width, boxH / video.height)
        return CGSize(width: (video.width * scale).rounded(.down),
                      height: (video.height * scale).rounded(.down))
    }

    /// Sheet width for a given video area — wide enough for the header even
    /// when the video itself is a narrow vertical strip.
    static func sheetWidth(videoWidth: CGFloat, available: CGSize) -> CGFloat {
        min(max(minSheetWidth, videoWidth), max(minSheetWidth, available.width))
    }

    /// Size a video is actually displayed at, honouring the rotation transform
    /// (`naturalSize` alone reports a rotated portrait clip as landscape).
    static func displaySize(naturalSize: CGSize, transform: CGAffineTransform) -> CGSize {
        let shown = naturalSize.applying(transform)
        return CGSize(width: abs(shown.width), height: abs(shown.height))
    }
}

/// Plain playback of the raw recording — AVKit's own transport gives play/pause
/// and a scrubber, which is all this needs: "which take is this?" answered
/// without loading the editor. Editing is one button away.
private struct PreviewSheet: View {
    let session: RecordingSession
    let onEdit: () -> Void
    let onClose: () -> Void

    /// Built once in `.task`, not in `init` — a SwiftUI view value is recreated
    /// on every parent body pass, and building an AVPlayer there would spawn
    /// (and strand) a decode session each time.
    @State private var player: AVPlayer?
    /// The video area's size, aspect-fitted to the screen (see PreviewLayout).
    /// One fully determined size: an aspectRatio + min-frames combination
    /// inside a fixed-width sheet leaves the window and its content
    /// negotiating a size forever.
    @State private var videoSize = CGSize(width: PreviewLayout.maxWidth,
                                          height: PreviewLayout.maxWidth * 9 / 16)
    @State private var unplayable = false

    /// Usable area on the display the sheet opens on.
    private var available: CGSize {
        let screen = NSApp.keyWindow?.screen ?? NSScreen.main ?? NSScreen.screens.first
        return PreviewLayout.availableArea(screen: screen?.visibleFrame.size
                                           ?? CGSize(width: 1440, height: 900))
    }

    /// Re-fitting an already-fitted size is a no-op, so this only bites on the
    /// first pass (before the real frame size is known) and on small displays —
    /// where it keeps the sheet on screen instead of overflowing it.
    private var fittedVideo: CGSize {
        PreviewLayout.videoSize(video: videoSize, available: available)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(session.title)
                        .font(.headline).lineLimit(1)
                    Text(session.dateTitle)
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(action: onEdit) {
                    Label("Edit", systemImage: "wand.and.stars")
                }
                .buttonStyle(.borderedProminent)
                Button("Done", action: onClose)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(14)

            ZStack {
                Color.black
                if let player {
                    VideoPlayer(player: player)
                } else if unplayable {
                    VStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.title2)
                        Text("This recording can't be played.")
                            .font(.callout)
                    }
                    .foregroundStyle(.white.opacity(0.8))
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            // Fixed height, full sheet width: a vertical clip is centred with
            // black either side rather than stretching the sheet to a strip.
            .frame(width: PreviewLayout.sheetWidth(videoWidth: fittedVideo.width,
                                                   available: available),
                   height: fittedVideo.height)
        }
        .frame(width: PreviewLayout.sheetWidth(videoWidth: fittedVideo.width,
                                               available: available))
        .task {
            guard FileManager.default.fileExists(atPath: session.videoURL.path) else {
                unplayable = true
                return
            }
            let asset = AVURLAsset(url: session.videoURL)
            if let track = try? await asset.loadTracks(withMediaType: .video).first,
               let size = try? await track.load(.naturalSize), size.height > 0 {
                // naturalSize ignores rotation; the transform carries it.
                let t = (try? await track.load(.preferredTransform)) ?? .identity
                videoSize = PreviewLayout.videoSize(
                    video: PreviewLayout.displaySize(naturalSize: size, transform: t),
                    available: available)
            }
            guard (try? await asset.load(.isPlayable)) == true else {
                unplayable = true
                return
            }
            let p = AVPlayer(playerItem: AVPlayerItem(asset: asset))
            player = p
            p.play()
        }
        .onDisappear {
            // Release the decode session, not just pause it.
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            player = nil
        }
    }
}

private struct RecordingCard: View {
    let session: RecordingSession
    let item: ThumbnailStore.Item
    let onPlay: () -> Void
    let onOpen: () -> Void
    let onReveal: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void
    let onToggleFavorite: () -> Void
    @State private var hovering = false
    @Environment(\.colorScheme) private var scheme

    /// "16 Jul 2026 at 16:38 · 3456×2234" — the date appears here when the
    /// title shows a custom name; the resolution once the metadata is loaded.
    private var subtitle: String? {
        var parts: [String] = []
        if session.customName != nil { parts.append(session.dateTitle) }
        if let p = item.pixelSize { parts.append("\(Int(p.width))×\(Int(p.height))") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // A clear 16:9 box (sized from the card width). The frame is shown
            // WHOLE — scaled to fit, floating over a blurred fill of itself —
            // so screen recordings (usually 16:10) are never cropped and every
            // aspect ratio "sits" cleanly in the uniform grid.
            Color.clear
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .overlay {
                    ZStack {
                        LinearGradient(colors: [Color(white: 0.22), Color(white: 0.12)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                        if let img = item.image {
                            // Blurred backdrop (overscanned so the blur never
                            // shows a translucent edge vignette).
                            // Purely decorative, and deliberately drawn far
                            // outside the box (fill + 1.2×). `.clipped()` hides
                            // that overflow but does NOT shrink its hit region,
                            // so without this an extreme aspect ratio (ultrawide
                            // or portrait) let one card swallow its neighbour's
                            // hover, clicks and right-click menu — renaming then
                            // landed on the wrong recording.
                            Image(nsImage: img).resizable()
                                .aspectRatio(contentMode: .fill)
                                .scaleEffect(1.2)
                                .blur(radius: 22, opaque: true)
                                .saturation(1.2)
                                .brightness(-0.08)
                                .allowsHitTesting(false)
                            // The actual frame, whole and sharp.
                            Image(nsImage: img).resizable()
                                .interpolation(.high)
                                .aspectRatio(contentMode: .fit)
                                .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 3, style: .continuous)
                                    .strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
                                .shadow(color: .black.opacity(0.4), radius: 7, y: 3)
                                .padding(10)
                                .allowsHitTesting(false)
                        } else {
                            Image(systemName: "film").font(.largeTitle).foregroundStyle(.white.opacity(0.4))
                        }
                        // Bottom scrim keeps the badges legible on any content.
                        LinearGradient(colors: [.clear, .black.opacity(0.28)],
                                       startPoint: .center, endPoint: .bottom)
                        // Clicking the thumbnail itself still opens the editor.
                        // This sits BELOW the hover buttons on purpose: z-order
                        // hit testing then guarantees a click on Play reaches
                        // Play, rather than relying on how SwiftUI arbitrates a
                        // card-wide tap gesture against a nested button.
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture(perform: onOpen)
                        // Two distinct actions: watch the raw recording to see
                        // which one it is, or take it into the editor. The old
                        // single play glyph did the latter, which read as
                        // "play" and surprised everyone.
                        if hovering {
                            Color.black.opacity(0.38)
                            HStack(spacing: 10) {
                                hoverPill("Play", icon: "play.fill",
                                          fill: .white, text: .black, action: onPlay)
                                    .help("Watch this recording")
                                hoverPill("Edit", icon: "wand.and.stars",
                                          fill: Color.accentColor, text: .white, action: onOpen)
                                    .help("Open in the editor — backgrounds, zoom, captions, export")
                            }
                        }
                        VStack {
                            if session.isFavorite {
                                HStack {
                                    Image(systemName: "heart.fill")
                                        .font(.caption)
                                        .foregroundStyle(.pink)
                                        .padding(5)
                                        .background(.black.opacity(0.55), in: Circle())
                                        .shadow(radius: 2)
                                    Spacer()
                                }
                                .padding(8)
                            }
                            Spacer()
                            HStack {
                                Spacer()
                                if let d = item.duration {
                                    Text(durationString(d))
                                        .font(.caption2.monospacedDigit().weight(.semibold))
                                        .padding(.horizontal, 6).padding(.vertical, 2)
                                        .background(.black.opacity(0.65), in: Capsule())
                                        .foregroundStyle(.white)
                                }
                            }
                            .padding(8)
                        }
                    }
                }
                .clipped()

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(session.title)
                        .font(.callout.weight(.medium)).lineLimit(1)
                    Spacer()
                    Button(action: onToggleFavorite) {
                        Image(systemName: session.isFavorite ? "heart.fill" : "heart")
                            .foregroundStyle(session.isFavorite ? Color.pink : Color.secondary)
                    }
                    .buttonStyle(.plain)
                    .opacity(hovering || session.isFavorite ? 1 : 0)
                    .help(session.isFavorite ? "Remove from Favorites" : "Add to Favorites")
                    Button(role: .destructive, action: onDelete) {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .opacity(hovering ? 1 : 0)
                    .help("Move to Trash")
                }
                if let sub = subtitle {
                    Text(sub)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .background(EditorPalette.card(scheme))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: .black.opacity(hovering ? 0.22 : 0.12),
                radius: hovering ? 12 : 6, x: 0, y: hovering ? 5 : 3)
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.white.opacity(0.06), lineWidth: 1))
        // `.clipped()`/`.clipShape()` clip DRAWING only — hit testing still
        // follows the raw content, and the thumbnail's blurred backdrop is
        // deliberately overscanned (aspectRatio .fill + 1.2×), so it reaches
        // far outside the card whenever the recording's aspect ratio is
        // extreme. A portrait (9:16) thumbnail overflowed a full row and stole
        // the hover from the card above it, which then never showed its
        // Play/Edit pills. Pin interaction to the card's own rectangle.
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .scaleEffect(hovering ? 1.02 : 1)
        .animation(.spring(response: 0.28, dampingFraction: 0.72), value: hovering)
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Play", action: onPlay)
            Button("Edit", action: onOpen)
            Button(session.isFavorite ? "Remove from Favorites" : "Add to Favorites",
                   action: onToggleFavorite)
            Button("Rename…", action: onRename)
            Button("Reveal in Finder", action: onReveal)
            Divider()
            Button("Move to Trash", role: .destructive, action: onDelete)
        }
    }

    /// Hand-drawn so the two actions stay legible on any thumbnail, whatever
    /// the artwork behind them.
    private func hoverPill(_ title: String, icon: String,
                           fill: Color, text: Color,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                Text(title)
            }
            .font(.system(size: 12, weight: .bold))
            .foregroundStyle(text)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Capsule().fill(fill))
            .overlay(Capsule().stroke(.black.opacity(0.15), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.35), radius: 5, y: 2)
        }
        .buttonStyle(.plain)
        .contentShape(Capsule())
    }
}
