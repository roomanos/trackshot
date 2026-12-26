import AVFoundation
import ScreenCaptureKit
import AppKit
import QuartzCore
import IOKit.hid

struct DisplayInfo: Identifiable, Hashable {
    let id: CGDirectDisplayID
    let name: String
    let width: Int
    let height: Int
}

/// Records the screen with ScreenCaptureKit (cursor hidden), optionally with
/// system audio and microphone, while collecting mouse data in parallel.
///
/// Threading: every SCStream output (screen + audio + microphone) is delivered
/// on a **single serial queue** (`outputQueue`), and all writer/PTS state is
/// touched only there. `stop()` reads the final PTS values via `outputQueue.sync`
/// *after* `stopCapture()` guarantees no more callbacks — so there is no data race
/// between the capture callbacks and stop.
final class CaptureEngine: NSObject, ObservableObject, SCStreamDelegate, SCStreamOutput {

    enum CaptureState: Equatable {
        case idle
        case preparing
        case recording(startedAt: Date)
        case stopping
    }

    @Published private(set) var state: CaptureState = .idle
    /// The active session's folder name ("yyyy-MM-dd HH.mm.ss"), shown in the
    /// recording HUD so you can see what the take will be saved as.
    @Published private(set) var currentSessionName: String?
    @Published var lastError: String?
    /// True when the last failure was a denied Screen Recording permission,
    /// so the UI can offer a "Open System Settings" recovery path.
    @Published var permissionDenied = false
    @Published var availableDisplays: [DisplayInfo] = []
    @Published var selectedDisplayID: CGDirectDisplayID?
    /// What the running (or last) recording captures — a whole screen, one
    /// window, or a dragged-out area. Drives the HUD border and the countdown.
    @Published private(set) var currentTarget: CaptureTarget?

    private static let savedDisplayIDKey = "selectedDisplayID"
    private static let savedDisplayNameKey = "selectedDisplayName"

    /// The user's explicit display choice — selects it now and remembers it
    /// across launches (by ID, with the name as fallback because display IDs
    /// can change across reboots or replugging).
    @MainActor
    func selectDisplay(_ id: CGDirectDisplayID) {
        selectedDisplayID = id
        let d = UserDefaults.standard
        d.set(Int(id), forKey: Self.savedDisplayIDKey)
        if let name = availableDisplays.first(where: { $0.id == id })?.name {
            d.set(name, forKey: Self.savedDisplayNameKey)
        }
    }

    /// Which display to select given what's connected: the current pick if
    /// still there, else the remembered ID, else the remembered name, else the
    /// first display. Pure so it's unit-testable.
    static func resolveSelection(current: CGDirectDisplayID?,
                                 savedID: CGDirectDisplayID?,
                                 savedName: String?,
                                 displays: [DisplayInfo]) -> CGDirectDisplayID? {
        if let current, displays.contains(where: { $0.id == current }) { return current }
        if let savedID, displays.contains(where: { $0.id == savedID }) { return savedID }
        if let savedName, let match = displays.first(where: { $0.name == savedName }) { return match.id }
        return displays.first?.id
    }

    var isRecording: Bool {
        if case .recording = state { return true }
        return false
    }

    static var supportsMicrophoneCapture: Bool {
        if #available(macOS 15.0, *) { return true }
        return false
    }

    /// The keystroke overlay needs Input Monitoring. Prompts on first call.
    static func requestKeystrokeAccess() {
        _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
    }

    private var stream: SCStream?
    private var sessionFolder: URL?
    private var pixelWidth = 0
    private var pixelHeight = 0
    private var captureScale = 2.0

    // --- State below is confined to outputQueue while recording ---
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var systemAudioInput: AVAssetWriterInput?
    private var micAudioInput: AVAssetWriterInput?
    private var firstPTS: CMTime?
    private var lastPTS: CMTime?
    private var writerFailed = false
    // -------------------------------------------------------------

    private let outputQueue = DispatchQueue(label: "com.trackshot.capture")
    let mouse = MouseTracker()
    /// Host time of the finished take's first frame: maps host-clock moments
    /// (the automation presenter's steps) onto the recording.
    private(set) var lastZeroTime: Double = 0
    private var cameraRecorder: CameraRecorder?

    static func requestCameraAccess() async -> Bool { await CameraRecorder.requestAccess() }

    /// Estimated bytes-per-second at 60 fps HEVC, used for the low-disk guard.
    private func estimatedBytesPerSecond(width: Int, height: Int) -> Int {
        min(80_000_000, max(12_000_000, Int(Double(width * height) * 60.0 * 0.055))) / 8 + 400_000
    }

    // MARK: - Permission & display list

    func refreshDisplays() async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let infos = content.displays.map { d in
                DisplayInfo(id: d.displayID,
                            name: Self.screenName(for: d.displayID) ?? "Display",
                            width: d.width, height: d.height)
            }
            await MainActor.run {
                self.availableDisplays = infos
                let d = UserDefaults.standard
                self.selectedDisplayID = Self.resolveSelection(
                    current: self.selectedDisplayID,
                    savedID: (d.object(forKey: Self.savedDisplayIDKey) as? Int).map(CGDirectDisplayID.init),
                    savedName: d.string(forKey: Self.savedDisplayNameKey),
                    displays: infos)
                self.lastError = nil
                self.permissionDenied = false
            }
        } catch {
            await MainActor.run {
                self.permissionDenied = true
                self.lastError = "Screen recording permission is required."
            }
        }
    }

    static func screenName(for displayID: CGDirectDisplayID) -> String? {
        for screen in NSScreen.screens {
            if let n = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
               n.uint32Value == displayID {
                return screen.localizedName
            }
        }
        return nil
    }

    // MARK: - Recording

    func start(target: CaptureTarget, systemAudio: Bool, microphone: Bool,
               keystrokes: Bool = false, camera: Bool = false, virtualCursor: Bool = false) async {
        // Atomic check-and-set so two concurrent start() calls can't both proceed.
        let proceed = await MainActor.run { () -> Bool in
            guard self.state == .idle else { return false }
            self.state = .preparing
            self.lastError = nil
            self.permissionDenied = false
            return true
        }
        guard proceed else { return }

        // If the mic was requested but denied, record without it rather than failing.
        var micWanted = microphone
        if micWanted {
            let status = AVCaptureDevice.authorizationStatus(for: .audio)
            if status == .denied || status == .restricted {
                micWanted = false
            } else if status == .notDetermined {
                micWanted = await AVCaptureDevice.requestAccess(for: .audio)
            }
        }

        // Same for the camera: ask when undetermined instead of silently
        // skipping it (the old behaviour — the toggle looked on but no
        // camera.mov was produced). Denied → record without camera, but log it.
        var camWanted = camera
        if camWanted {
            let status = AVCaptureDevice.authorizationStatus(for: .video)
            if status == .notDetermined {
                camWanted = await AVCaptureDevice.requestAccess(for: .video)
            } else if status != .authorized {
                camWanted = false
            }
            if !camWanted { Diagnostics.log("camera skipped — permission not granted") }
        }

        do {
            // Every window, not only on-screen ones. In practice an app with no
            // window in the list is left out of `applications` as well, and
            // TrackShot often has no on-screen window as a take starts: the
            // picker and the countdown have just closed, the editor may be
            // closed or on another Space, and on macOS 26 not even the menu-bar
            // item counts. An on-screen-only list then dropped TrackShot, the
            // filter below excluded nothing, and the recording HUD that opens a
            // moment later was burned into the video.
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)

            // Exclude our whole app, so windows created *after* the filter (the
            // recording HUD, popover) also stay out of the capture. Optionally
            // exclude Notification Center too: macOS suppresses banners during
            // display capture by default, but the user can re-allow them
            // system-wide — excluding the app guarantees a clean video either
            // way. (Note: on recent macOS this process also draws desktop
            // widgets, so those stay out of the recording as well.)
            let hideNotifications = UserDefaults.standard.bool(forKey: "hideNotificationsWhileRecording")
            let excludedApps = Self.appsToExclude(from: content, hideNotifications: hideNotifications)
            let excludesOwnApp = excludedApps.contains { $0.processID == Self.ownPID }
            func displayFilter(_ display: SCDisplay) -> SCContentFilter {
                excludedApps.isEmpty
                    ? SCContentFilter(display: display, excludingWindows: [])
                    : SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])
            }
            func display(for id: CGDirectDisplayID) throws -> SCDisplay {
                guard let d = content.displays.first(where: { $0.displayID == id })
                        ?? content.displays.first else {
                    throw NSError(domain: "TrackShot", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "No display found to record."])
                }
                return d
            }

            let filter: SCContentFilter
            /// The captured region in AppKit global points — the cursor track is
            /// mapped through this, so it must describe exactly what SCK sends.
            let contentRect: CGRect
            let displayID: CGDirectDisplayID
            /// Crop rectangle handed to SCK (only for an area capture).
            var crop: CGRect?
            var followWindow: CGWindowID?
            /// Points→pixels for this capture. SCK's own `pointPixelScale` is
            /// right for a display filter, but a **window** filter reports 1
            /// with a content rect that is already in pixels — trusting it
            /// stamped `scale: 1` into events.json for a 2× window recording,
            /// which then drew the synthetic cursor at half size. A window is
            /// therefore sized from its own point frame × its screen's scale.
            var pointScale: Double?

            switch target {
            case .display(let id):
                let d = try display(for: id)
                displayID = d.displayID
                filter = displayFilter(d)
                // NSScreen is main-thread state and this method runs off the
                // main actor, so every screen read hops. NSScreen can also lag
                // behind a hot-plug; CoreGraphics still knows where the display
                // is, and the cursor mapping needs its real global origin —
                // (0,0) is only right for the primary display.
                let screen = await MainActor.run { () -> (frame: CGRect, recorded: CGRect)? in
                    NSScreen.screen(withDisplayID: d.displayID).map {
                        (frame: $0.frame, recorded: CaptureTarget.recordedRegion(of: $0))
                    }
                }
                if let screen, screen.recorded != screen.frame {
                    // "Hide menu bar": the strip is cropped off exactly like an
                    // area take, so nothing drawn in it can reach the video.
                    contentRect = screen.recorded
                    crop = CaptureTarget.sourceRect(for: screen.recorded, onScreen: screen.frame)
                        .offsetBy(dx: filter.contentRect.minX, dy: filter.contentRect.minY)
                } else {
                    contentRect = screen?.frame
                        ?? CaptureTarget.appKitFrame(ofDisplay: d.displayID)
                        ?? CGRect(x: 0, y: 0, width: d.width, height: d.height)
                }

            case .area(let id, let rect):
                // No falling back to another display here: the area's numbers
                // only mean anything on the screen it was drawn on.
                guard let d = content.displays.first(where: { $0.displayID == id }),
                      let screenFrame = await MainActor.run(resultType: CGRect?.self, body: {
                          NSScreen.screen(withDisplayID: id)?.frame
                      }) else {
                    throw NSError(domain: "TrackShot", code: 3, userInfo: [NSLocalizedDescriptionKey:
                        "That screen is no longer connected. Press record again to pick a new area."])
                }
                displayID = d.displayID
                filter = displayFilter(d)
                let clamped = CaptureTarget.clampArea(rect, to: screenFrame)
                contentRect = clamped
                // SCK wants points in the display's coordinate system, y down.
                // A display filter reports contentRect at (0,0), so the offset
                // below is a no-op today; it is kept so the crop stays correct
                // if SCK ever reports the display's global origin there — the
                // two rects are documented as living in the same space.
                crop = CaptureTarget.sourceRect(for: clamped, onScreen: screenFrame)
                    .offsetBy(dx: filter.contentRect.minX, dy: filter.contentRect.minY)

            case .window(let w):
                // `isOnScreen`: the list holds off-screen windows too now, and a
                // window minimised or moved to another Space since it was picked
                // cannot be recorded.
                guard let scWindow = content.windows.first(where: { $0.windowID == w.id && $0.isOnScreen }) else {
                    throw NSError(domain: "TrackShot", code: 4, userInfo: [NSLocalizedDescriptionKey:
                        "That window isn’t open any more. Press record again and pick another one."])
                }
                filter = SCContentFilter(desktopIndependentWindow: scWindow)
                let resolved = await MainActor.run { () -> (CGRect, CGDirectDisplayID, Double) in
                    let frame = WindowLister.frame(of: w.id) ?? w.frame
                    let screen = NSScreen.screen(containing: frame)
                    return (frame,
                            screen?.displayID ?? CGMainDisplayID(),
                            Double(screen?.backingScaleFactor
                                   ?? NSScreen.main?.backingScaleFactor ?? 2))
                }
                contentRect = resolved.0
                displayID = resolved.1
                pointScale = resolved.2
                followWindow = w.id
            }

            // A window take records that one window and nothing else, so only a
            // display or area take depends on the exclusion — logged, because
            // when it is missing nothing shows it until the HUD is in a video.
            if case .window = target {
                ownWindowsExcluded = true
            } else {
                ownWindowsExcluded = excludesOwnApp
                let ncExcluded = excludedApps.contains { $0.bundleIdentifier == Self.notificationCenterBundleID }
                Diagnostics.log("capture exclusion — TrackShot "
                    + (excludesOwnApp ? "excluded" : "NOT listed, retrying once the HUD is up")
                    + " · notifications " + (hideNotifications ? (ncExcluded ? "excluded" : "not listed") : "allowed"))
            }

            // Immutable copies for the concurrent hops below.
            let followedWindow = followWindow
            let scale = pointScale ?? Double(filter.pointPixelScale)
            // The region in points: a crop defines its own, a window uses its
            // window-server frame, and a display uses SCK's content rect.
            let regionPoints = crop?.size
                ?? (pointScale != nil ? contentRect.size : filter.contentRect.size)
            let (w, h) = CaptureTarget.evenPixelSize(regionPoints, scale: scale)
            Diagnostics.log("capture \(target.mode.rawValue) — region "
                + "\(Int(contentRect.width))×\(Int(contentRect.height)) pt → video \(w)×\(h) px "
                + "@\(scale)× (SCK rect \(Int(filter.contentRect.width))×\(Int(filter.contentRect.height)) "
                + "@\(filter.pointPixelScale)×)")
            pixelWidth = w
            pixelHeight = h
            captureScale = scale

            // Low-disk guard: refuse to start if there is not enough headroom
            // for ~30 s, so we never fill the disk mid-recording.
            if let space = try? RecordingSession.libraryURL
                .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                .volumeAvailableCapacityForImportantUsage,
               space < Int64(estimatedBytesPerSecond(width: w, height: h) * 30) {
                throw NSError(domain: "TrackShot", code: 20, userInfo: [NSLocalizedDescriptionKey:
                    "Not enough free disk space to record. Free up some space and try again."])
            }

            let config = SCStreamConfiguration()
            config.width = w
            config.height = h
            config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
            config.showsCursor = false
            config.pixelFormat = kCVPixelFormatType_32BGRA
            if let crop {
                config.sourceRect = crop
                config.scalesToFit = false      // crop 1:1, never letterbox
            }
            if case .window = target {
                // Independent window capture: no drop shadow, follow the window
                // if it is resized, and keep its sheets/popovers in frame.
                config.ignoreShadowsSingleWindow = true
                config.scalesToFit = true
                // Resizing the window mid-take must never stretch the picture:
                // SCK fits it into the fixed frame and letterboxes the rest.
                // `CaptureTarget.videoPixel` maps the cursor through exactly
                // that box, so the two stay in agreement.
                config.preservesAspectRatio = true
                // NOT shouldBeOpaque: the SDK backs transparent areas with solid
                // *white*, which would put white squares in a window's rounded
                // corners and wash out every translucent sidebar. Left clear,
                // those pixels encode as black and disappear under the editor's
                // own corner radius.
                // A window hanging off the edge of the screen is captured whole
                // rather than clipped, so the video matches the window frame the
                // cursor track is mapped through.
                config.ignoreGlobalClipSingleWindow = true
                if #available(macOS 14.2, *) { config.includeChildWindows = true }
            }
            config.colorSpaceName = CGColorSpace.sRGB   // pin SDR/sRGB for consistent color
            config.queueDepth = 8
            if systemAudio {
                config.capturesAudio = true
                config.excludesCurrentProcessAudio = true
                config.sampleRate = 48_000
                config.channelCount = 2
            }
            if micWanted, #available(macOS 15.0, *) {
                config.captureMicrophone = true
            }

            let folder = try RecordingSession.newSessionFolder()
            sessionFolder = folder
            await MainActor.run { self.currentSessionName = folder.lastPathComponent }

            // Start the camera before the screen so its first frame is ready.
            // camWanted already reflects a granted (or just-requested) permission.
            if camWanted {
                let cam = CameraRecorder()
                if cam.start(to: folder.appendingPathComponent("camera.mov")) {
                    cameraRecorder = cam
                } else {
                    Diagnostics.log("camera skipped — CameraRecorder failed to start")
                }
            }

            let writer = try AVAssetWriter(outputURL: folder.appendingPathComponent("capture.mov"), fileType: .mov)
            // Fragmented movie: periodically flush so a crash mid-recording still
            // leaves a playable, recoverable file.
            writer.movieFragmentInterval = CMTime(value: 5, timescale: 1)
            let bitrate = min(80_000_000, max(12_000_000, Int(Double(w * h) * 60.0 * 0.055)))
            let videoSettings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: w,
                AVVideoHeightKey: h,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: bitrate,
                    AVVideoExpectedSourceFrameRateKey: 60,
                    AVVideoMaxKeyFrameIntervalKey: 120
                ]
            ]
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            input.expectsMediaDataInRealTime = true
            writer.add(input)

            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 192_000
            ]
            if systemAudio {
                let a = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
                a.expectsMediaDataInRealTime = true
                writer.add(a)
                systemAudioInput = a
            }
            if micWanted, #available(macOS 15.0, *) {
                let a = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
                a.expectsMediaDataInRealTime = true
                writer.add(a)
                micAudioInput = a
            }

            guard writer.startWriting() else {
                throw writer.error ?? NSError(domain: "TrackShot", code: 2,
                                              userInfo: [NSLocalizedDescriptionKey: "Could not start the video writer."])
            }
            self.writer = writer
            self.videoInput = input
            self.firstPTS = nil
            self.lastPTS = nil
            self.writerFailed = false

            let stream = SCStream(filter: filter, configuration: config, delegate: self)
            // All outputs share one serial queue to avoid races on writer state.
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: outputQueue)
            if systemAudio {
                try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: outputQueue)
            }
            if micWanted, #available(macOS 15.0, *) {
                try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: outputQueue)
            }
            self.stream = stream

            await MainActor.run {
                self.mouse.start(contentRect: contentRect,
                                 videoSize: CGSize(width: w, height: h),
                                 followWindow: followedWindow, captureKeys: keystrokes,
                                 virtual: virtualCursor)
            }
            try await stream.startCapture()
            // Before the state flips: whatever reacts to `.recording` (the HUD,
            // and `ensureOwnWindowsExcluded` right behind it) reads these.
            recordedDisplayID = displayID
            recordedWindowID = followedWindow
            recordedDisplayBounds = CGDisplayBounds(displayID)
            await MainActor.run {
                self.currentTarget = target
                self.state = .recording(startedAt: Date())
            }
            installInterruptionObservers()
        } catch {
            let denied = Self.isPermissionError(error)
            await MainActor.run {
                self.mouse.stop()
                self.state = .idle
                self.permissionDenied = denied
                self.lastError = Self.friendlyError(error)
            }
            cleanupFailedStart()
        }
    }

    func stop() async -> RecordingSession? {
        // Atomic check-and-set on the main actor so a user stop and a
        // system-initiated stop (didStopWithError) can never both proceed.
        let proceed = await MainActor.run { () -> Bool in
            guard self.isRecording else { return false }
            self.state = .stopping
            self.mouse.stop()
            return true
        }
        guard proceed else { return nil }
        removeInterruptionObservers()
        let stopHostTime = CACurrentMediaTime()

        if let stream {
            try? await stream.stopCapture()   // guarantees no further output callbacks
        }
        stream = nil

        let cameraFirstPTS = await cameraRecorder?.stop()
        cameraRecorder = nil

        // Read the capture-confined state now that callbacks have stopped.
        let (first, last, failed): (CMTime?, CMTime?, Bool) = outputQueue.sync {
            (self.firstPTS, self.lastPTS, self.writerFailed)
        }

        videoInput?.markAsFinished()
        systemAudioInput?.markAsFinished()
        micAudioInput?.markAsFinished()
        if let writer, writer.status == .writing {
            await writer.finishWriting()
        }
        // A failure during finishWriting() itself (e.g. out of space or an I/O
        // error while flushing the moov atom) never trips `writerFailed` (that
        // only fires on a later sample callback), so check the writer's own
        // status too, and keep its error for an accurate message.
        let writerFailedNow = (writer?.status == .failed)
        let writerError = writer?.error
        let writerOK = (writer?.status == .completed) && !failed

        var result: RecordingSession?
        if writerOK, let folder = sessionFolder, let first, last != nil {
            // Use the stop moment, not the last frame: with a static screen
            // ScreenCaptureKit stops sending frames, but the recording still
            // ran until stop. The exporter fills that tail on a fixed time grid.
            let duration = max(0.1, stopHostTime - first.seconds)
            let (mouseData, cursorData, keystrokes) = await MainActor.run {
                (self.mouse.collect(zeroTime: first.seconds, duration: duration),
                 self.mouse.collectCursors(zeroTime: first.seconds, duration: duration),
                 self.mouse.collectKeystrokes(zeroTime: first.seconds, duration: duration))
            }
            lastZeroTime = first.seconds
            let samples = mouseData.samples
            let clicks = mouseData.clicks
            // Persist unique cursor images as PNGs alongside the recording.
            var cursorShapes: [CursorShape]?
            var cursorTrack: [CursorSample]?
            if let cursorData {
                let cursorsDir = folder.appendingPathComponent("cursors", isDirectory: true)
                try? FileManager.default.createDirectory(at: cursorsDir, withIntermediateDirectories: true)
                var shapes: [CursorShape] = []
                for (i, s) in cursorData.shapes.enumerated() {
                    let name = "cursors/\(i).png"
                    guard let tiff = s.image.tiffRepresentation,
                          let rep = NSBitmapImageRep(data: tiff),
                          let png = rep.representation(using: .png, properties: [:]) else { continue }
                    try? png.write(to: folder.appendingPathComponent(name))
                    shapes.append(CursorShape(file: name, pxW: rep.pixelsWide, pxH: rep.pixelsHigh,
                                              ptW: Double(s.image.size.width), ptH: Double(s.image.size.height),
                                              hotX: Double(s.hotspot.x), hotY: Double(s.hotspot.y)))
                }
                if !shapes.isEmpty {
                    cursorShapes = shapes
                    cursorTrack = cursorData.track.filter { $0.shape < shapes.count }
                }
            }
            // Align camera.mov to source time: cameraAssetTime(t) = t + cameraDelay.
            var cameraDelay: Double?
            if let cameraFirstPTS, FileManager.default.fileExists(
                atPath: folder.appendingPathComponent("camera.mov").path) {
                cameraDelay = first.seconds - cameraFirstPTS.seconds
            }
            let events = EventsFile(
                meta: SessionMeta(pixelWidth: pixelWidth, pixelHeight: pixelHeight,
                                  scale: captureScale, duration: duration, createdAt: Date(),
                                  cameraDelay: cameraDelay),
                samples: samples, clicks: clicks,
                cursorShapes: cursorShapes, cursorTrack: cursorTrack,
                keystrokes: keystrokes)
            if let data = try? JSONEncoder().encode(events) {
                try? data.write(to: folder.appendingPathComponent("events.json"))
            }
            result = RecordingSession(folderURL: folder)
        } else if let folder = sessionFolder {
            // No usable frames (or writer failed): clean up the empty folder.
            try? FileManager.default.removeItem(at: folder)
            if failed || writerFailedNow {
                let msg = Self.saveFailureMessage(writerError)
                await MainActor.run { self.lastError = msg }
            }
        }

        writer = nil
        videoInput = nil
        systemAudioInput = nil
        micAudioInput = nil
        sessionFolder = nil
        recordedDisplayID = nil
        recordedWindowID = nil
        recordedDisplayBounds = nil
        await MainActor.run {
            self.currentSessionName = nil
            self.currentTarget = nil
            self.state = .idle
        }
        return result
    }

    private func cleanupFailedStart() {
        if let cameraRecorder { Task { _ = await cameraRecorder.stop() } }
        cameraRecorder = nil
        stream = nil
        writer?.cancelWriting()
        writer = nil
        videoInput = nil
        systemAudioInput = nil
        micAudioInput = nil
        if let folder = sessionFolder {
            try? FileManager.default.removeItem(at: folder)
        }
        sessionFolder = nil
        recordedDisplayID = nil
        recordedWindowID = nil
        recordedDisplayBounds = nil
        Task { @MainActor in
            self.currentSessionName = nil
            self.currentTarget = nil
        }
    }

    // MARK: - Keeping TrackShot out of the video

    private static let ownPID = ProcessInfo.processInfo.processIdentifier
    private static let notificationCenterBundleID = "com.apple.notificationcenterui"

    /// Whether the running take's filter keeps TrackShot's own windows out.
    /// Set before the stream starts; always true for a window take.
    private var ownWindowsExcluded = true

    /// The apps a display or area take keeps out of the video: TrackShot itself
    /// — matched by process, so another running copy of the app (a dev build
    /// shares the bundle id) is never taken for this one — and, when asked,
    /// Notification Center.
    private static func appsToExclude(from content: SCShareableContent,
                                      hideNotifications: Bool) -> [SCRunningApplication] {
        content.applications.filter {
            $0.processID == ownPID
                || (hideNotifications && $0.bundleIdentifier == notificationCenterBundleID)
        }
    }

    /// Second line of defence, run once the recording HUD is on screen: if
    /// TrackShot was missing from the shareable content when the filter was
    /// built, look again — the HUD is an on-screen window of ours by now — and
    /// swap the corrected filter into the live stream.
    @MainActor
    func ensureOwnWindowsExcluded() async {
        guard !ownWindowsExcluded, isRecording, let stream, let displayID = recordedDisplayID else { return }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            let apps = Self.appsToExclude(from: content, hideNotifications:
                UserDefaults.standard.bool(forKey: "hideNotificationsWhileRecording"))
            guard apps.contains(where: { $0.processID == Self.ownPID }),
                  let display = content.displays.first(where: { $0.displayID == displayID }) else {
                Diagnostics.log("capture exclusion — TrackShot still not listed; the HUD may show in this take")
                return
            }
            // The take may have ended while the content was being fetched.
            guard isRecording, self.stream === stream else { return }
            try await stream.updateContentFilter(
                SCContentFilter(display: display, excludingApplications: apps, exceptingWindows: []))
            ownWindowsExcluded = true
            Diagnostics.log("capture exclusion — TrackShot excluded once the HUD was up")
        } catch {
            Diagnostics.log("capture exclusion — could not update the filter: \(error.localizedDescription)")
        }
    }

    // MARK: - Interruptions (display change / sleep)

    private var interruptionObservers: [NSObjectProtocol] = []
    /// The recorded display's pixel bounds at record start; if these change
    /// mid-recording (resolution/scale/arrangement) the fixed capture size and
    /// the cursor/zoom coordinate mapping go stale, so we finalize.
    private var recordedDisplayBounds: CGRect?
    private var recordedDisplayID: CGDirectDisplayID?
    /// Set only for a window recording, which follows its window across
    /// displays and therefore must not be stopped by a screen change.
    private var recordedWindowID: CGWindowID?

    private func installInterruptionObservers() {
        let center = NotificationCenter.default
        let sleep = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in _ = await self?.stop() }
        }
        let screens = center.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            // A window recording follows its window (SCK re-targets it), so a
            // screen change is not a reason to end it.
            guard let self, self.isRecording, self.recordedWindowID == nil,
                  let id = self.recordedDisplayID else { return }
            let gone = !NSScreen.screens.contains(where: {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
            })
            // Finalize cleanly if the recorded display disappeared OR its geometry
            // changed (resolution/scale/arrangement): the capture size is fixed at
            // start and the cursor/zoom mapping would otherwise become misaligned.
            let geometryChanged = self.recordedDisplayBounds.map { CGDisplayBounds(id) != $0 } ?? false
            if gone || geometryChanged {
                Task { @MainActor in _ = await self.stop() }
            }
        }
        interruptionObservers = [sleep, screens]
    }

    private func removeInterruptionObservers() {
        for o in interruptionObservers {
            NotificationCenter.default.removeObserver(o)
            NSWorkspace.shared.notificationCenter.removeObserver(o)
        }
        interruptionObservers.removeAll()
    }

    // MARK: - Errors

    private static func isPermissionError(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == SCStreamErrorDomain && (ns.code == -3801 || ns.code == -3802)
    }

    private static func friendlyError(_ error: Error) -> String {
        if isPermissionError(error) {
            return "Screen recording permission is required. Enable \"TrackShot\" in System Settings → Privacy & Security → Screen Recording, then try again."
        }
        let ns = error as NSError
        if ns.domain == "TrackShot" { return ns.localizedDescription }
        return "Could not start recording: \(error.localizedDescription)"
    }

    /// An accurate "couldn't save" message: only blames the disk when the
    /// underlying error really is out-of-space; otherwise reports the real
    /// reason (or a neutral message when none is available).
    static func saveFailureMessage(_ error: Error?) -> String {
        let ns = error as NSError?
        let outOfSpace = (ns?.domain == NSCocoaErrorDomain && ns?.code == NSFileWriteOutOfSpaceError)
            || (ns?.domain == NSPOSIXErrorDomain && ns?.code == Int(ENOSPC))
        if outOfSpace {
            return "The recording could not be saved — the disk is out of space."
        }
        if let d = ns?.localizedDescription, !d.isEmpty {
            return "The recording could not be saved: \(d)"
        }
        return "The recording could not be saved."
    }

    // MARK: - SCStreamOutput (all on outputQueue)

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid, let writer else { return }
        if writer.status == .failed {
            writerFailed = true
            return
        }
        guard writer.status == .writing else { return }

        switch type {
        case .screen:
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                      as? [[SCStreamFrameInfo: Any]],
                  let statusRaw = attachments.first?[.status] as? Int,
                  SCFrameStatus(rawValue: statusRaw) == .complete,
                  let videoInput else { return }

            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            if firstPTS == nil {
                firstPTS = pts
                writer.startSession(atSourceTime: pts)
            }
            lastPTS = pts
            if videoInput.isReadyForMoreMediaData {
                videoInput.append(sampleBuffer)
            }
        case .audio:
            appendAudio(sampleBuffer, to: systemAudioInput)
        default:
            appendAudio(sampleBuffer, to: micAudioInput)   // .microphone on macOS 15+
        }
    }

    private func appendAudio(_ sampleBuffer: CMSampleBuffer, to input: AVAssetWriterInput?) {
        // Video defines the session start; drop audio that arrives before the first frame.
        guard let input, firstPTS != nil, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        if input.isReadyForMoreMediaData {
            input.append(sampleBuffer)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in
            if self.isRecording {
                self.lastError = "Recording was stopped by the system: \(error.localizedDescription)"
                _ = await self.stop()
            }
        }
    }
}
