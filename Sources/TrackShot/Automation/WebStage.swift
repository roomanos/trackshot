import AppKit
import WebKit

struct AutomationError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// The browser window a web demo is filmed in, plus the "hand" that uses it.
///
/// The hand never touches the user's mouse: events go straight to the web view,
/// so pages react as they would to a person (hover states included), while the
/// pointer in the video is drawn by the compositor from the positions reported
/// through `onCursor` / `onClick`.
@MainActor
final class WebStage: NSObject, WKNavigationDelegate, WKUIDelegate {
    let size: CGSize
    private let window: StageWindow
    private let webView: WKWebView
    private var loadError: Error?
    private var eventNumber = 0

    /// Viewport points, top-left origin.
    private(set) var cursor: CGPoint
    var onCursor: ((CGPoint) -> Void)?
    var onClick: ((CGPoint) -> Void)?
    var onShape: ((NSCursor) -> Void)?
    var onClose: (() -> Void)?
    /// Polled between movements, so the HUD's Stop button ends the take promptly.
    var shouldStop: () -> Bool = { false }

    init(size: CGSize, dark: Bool?) {
        self.size = size
        cursor = CGPoint(x: size.width * 0.5, y: size.height * 0.62)

        let config = WKWebViewConfiguration()
        // Sites decide what to serve by the Safari token, which a bare web view lacks.
        config.applicationNameForUserAgent = "Version/18.0 Safari/605.1.15"
        config.userContentController.addUserScript(WKUserScript(
            source: """
            const s = document.createElement('style');
            s.textContent = '::-webkit-scrollbar{display:none!important}';
            document.documentElement.appendChild(s);
            """,
            injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        webView = WKWebView(frame: CGRect(origin: .zero, size: size), configuration: config)

        // Borderless: the window is exactly the viewport, so the video is too.
        window = StageWindow(contentRect: CGRect(origin: .zero, size: size),
                             styleMask: [.borderless], backing: .buffered, defer: false)
        super.init()
        window.isReleasedWhenClosed = false
        window.title = "TrackShot Browser"
        window.backgroundColor = .white
        window.collectionBehavior = [.canJoinAllSpaces]
        if let dark { window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua) }
        window.contentView = webView
        window.onUserClose = { [weak self] in self?.close(); self?.onClose?() }
        webView.navigationDelegate = self
        webView.uiDelegate = self
        // Keep rendering while other windows cover the stage: the user goes on
        // working during a take, and WebKit would otherwise pause animations.
        let keepRendering = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
        if webView.responds(to: keepRendering), let method = webView.method(for: keepRendering) {
            typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
            unsafeBitCast(method, to: Setter.self)(webView, keepRendering, false)
        }
        if let screen = NSScreen.main?.visibleFrame {
            window.setFrameOrigin(NSPoint(x: (screen.midX - size.width / 2).rounded(),
                                          y: (screen.midY - size.height / 2).rounded()))
        }
        window.orderFrontRegardless()
        window.makeFirstResponder(webView)
    }

    var captureWindow: CapturableWindow {
        CapturableWindow(id: CGWindowID(window.windowNumber), pid: ProcessInfo.processInfo.processIdentifier,
                         appName: "TrackShot Browser", title: webView.title ?? "", frame: window.frame)
    }
    var pageTitle: String { webView.title ?? "" }
    var pageURL: String { webView.url?.absoluteString ?? "" }

    /// While driving, the real mouse passes through the window: a stray pointer
    /// over it would fight the virtual one.
    var isDriving = false {
        didSet {
            window.isDriving = isDriving
            window.ignoresMouseEvents = isDriving
            if isDriving { window.orderFrontRegardless(); window.makeFirstResponder(webView) }
        }
    }

    func close() {
        webView.stopLoading()
        window.orderOut(nil)
        window.close()
    }

    func placeCursorAtRest() {
        cursor = CGPoint(x: size.width * 0.5, y: size.height * 0.62)
        onCursor?(cursor)
        onShape?(.arrow)
        send(.mouseMoved, at: cursor)
    }

    // MARK: - Pages

    func open(_ url: URL) async throws {
        loadError = nil
        webView.load(URLRequest(url: url))
        try await waitUntilLoaded()
    }

    /// A page that isn’t on the web, for tests.
    func open(html: String) async throws {
        webView.loadHTMLString(html, baseURL: nil)
        try await waitUntilLoaded()
    }

    private func waitUntilLoaded() async throws {
        let deadline = CACurrentMediaTime() + 25
        // Some pages never finish loading (long polling); film what is there.
        while webView.isLoading, CACurrentMediaTime() < deadline { try await pause(0.05) }
        if let loadError {
            self.loadError = nil
            throw AutomationError("The page couldn’t be opened: \(loadError.localizedDescription)")
        }
        _ = try? await js("""
            await Promise.race([document.fonts.ready, new Promise(r => setTimeout(r, 1500))]);
            return true;
            """, timeout: 3)
        try await pause(0.25)
    }

    func screenshot(maxWidth: CGFloat = 1000) async throws -> Data {
        let config = WKSnapshotConfiguration()
        config.snapshotWidth = NSNumber(value: Double(min(maxWidth, size.width) / window.backingScaleFactor))
        let image = try await webView.takeSnapshot(configuration: config)
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.75]) else {
            throw AutomationError("The page couldn’t be captured as an image.")
        }
        return jpeg
    }

    /// Headings and controls, one per line, for an assistant to aim at.
    func outline() async throws -> String {
        let raw = try await js(Self.helpers + """
            const out = [];
            for (const e of document.querySelectorAll('h1,h2,h3,' + CONTROLS)) {
              if (out.length >= 90) break;
              if (!visible(e)) continue;
              const name = label(e).slice(0, 80);
              if (!name) continue;
              const r = e.getBoundingClientRect();
              const kind = e.tagName.toLowerCase() + (e.type && e.tagName === 'INPUT' ? ':' + e.type : '');
              const on = r.bottom > 0 && r.top < innerHeight ? '' : ' (off-screen)';
              out.push(`${kind} "${name}" → ${path(e)} @${Math.round(r.left + r.width / 2)},${Math.round(r.top + r.height / 2)}${on}`);
            }
            const box = mainScroller();
            out.unshift(`page height ${box.scrollHeight}, scrolled ${Math.round(box.scrollTop)}, viewport ${innerWidth}×${innerHeight}`);
            return out.join('\\n');
            """)
        return raw as? String ?? ""
    }

    // MARK: - Performing

    /// Does one step. `quick` skips the choreography (rehearsal).
    /// Times are host-clock seconds.
    func perform(_ step: DemoStep, quick: Bool) async throws -> StepTiming {
        if let problem = step.problem() { throw AutomationError(problem) }
        var timing = StepTiming(start: CACurrentMediaTime(), end: 0)

        func aim() async throws -> Target {
            let target = try await locate(step, quick: quick)
            timing.start = CACurrentMediaTime()   // a zoom starts once the target is in view
            timing.focus = CGPoint(x: target.point.x / size.width, y: target.point.y / size.height)
            try await moveCursor(to: target.point, shape: target.shape, quick: quick)
            return target
        }

        switch step.action {
        case .goto:
            guard let url = WebAddress.parse(step.url) else { throw AutomationError("Not a web address.") }
            let began = CACurrentMediaTime()
            try await open(url)
            timing.loading.append(began...CACurrentMediaTime())
            timing.start = CACurrentMediaTime()

        case .hover, .move:
            _ = try await aim()

        case .click:
            let target = try await aim()
            if target.tag == "SELECT" {
                throw AutomationError("That is a native menu — use the “select” action with a value.")
            }
            if let cover = target.coveredBy {
                throw AutomationError("Something is on top of that element: \(cover). Dismiss it first.")
            }
            try await click(quick: quick)
            try await settleNavigation(into: &timing)

        case .type:
            if step.hasElement || step.hasPoint {
                _ = try await aim()
                try await click(quick: quick)
            }
            try await type(step.value ?? "", quick: quick)

        case .select:
            _ = try await aim()
            let ok = try await js(Self.helpers + """
                let e = find(selector, text);
                if (e && e.tagName === 'LABEL') e = e.control;
                if (!e || e.tagName !== 'SELECT') return false;
                const want = value.trim().toLowerCase();
                const o = [...e.options].find(o => o.value.toLowerCase() === want || o.label.trim().toLowerCase() === want);
                if (!o) return false;
                e.value = o.value;
                e.dispatchEvent(new Event('input', {bubbles: true}));
                e.dispatchEvent(new Event('change', {bubbles: true}));
                return true;
                """, ["selector": step.selector ?? "", "text": step.text ?? "", "value": step.value ?? ""])
            guard ok as? Bool == true else { throw AutomationError("No menu with an option called “\(step.value ?? "")” there.") }
            onClick?(cursor)
            try await settleNavigation(into: &timing)

        case .press:
            if let key = PageKey(rawValue: (step.key ?? "").lowercased()) {
                press(key)
                try await settleNavigation(into: &timing)
            }

        case .scroll:
            if step.hasElement {
                let target = try await locate(step, quick: quick, alwaysCentre: true)
                timing.focus = CGPoint(x: target.point.x / size.width, y: target.point.y / size.height)
            } else {
                try await glide(to: step.to, by: step.by, quick: quick)
            }
            await refreshShape()

        case .wait:
            break
        }

        try await pause(quick ? 0.15 : step.holdSeconds)
        timing.end = CACurrentMediaTime()
        return timing
    }

    private struct Target {
        var point: CGPoint
        var shape: NSCursor
        var tag: String
        var coveredBy: String?
    }

    private func locate(_ step: DemoStep, quick: Bool, alwaysCentre: Bool = false) async throws -> Target {
        guard step.hasElement else {
            let p = CGPoint(x: min(size.width - 1, max(0, step.x ?? 0)), y: min(size.height - 1, max(0, step.y ?? 0)))
            return Target(point: p, shape: await shape(at: p), tag: "")
        }
        // Elements often appear a moment after the click that reveals them.
        let deadline = CACurrentMediaTime() + 5
        var found: [String: Any]?
        while found == nil {
            found = try await js(Self.helpers + """
                const e = find(selector, text);
                if (!e) return false;
                await reveal(e, ms, centre);
                let r = wordBox(e);
                let x = r.left + r.width / 2, y = r.top + r.height / 2;
                const inside = (a, b) => a && b && (a === b || a.contains(b) || b.contains(a) || a.shadowRoot?.contains(b) || a.control === b || b.control === a);
                let hit = document.elementFromPoint(x, y);
                if (!inside(e, hit) && e.getClientRects().length > 1) {
                  r = e.getClientRects()[0];                 // a link broken over two lines
                  x = r.left + r.width / 2; y = r.top + r.height / 2;
                  hit = document.elementFromPoint(x, y);
                }
                const covered = hit && !inside(e, hit)
                  ? hit.tagName.toLowerCase() + ' "' + label(hit).slice(0, 60) + '"' : '';
                return {x, y, tag: e.tagName, shape: pointer(hit || e), covered};
                """, ["selector": step.selector ?? "", "text": step.text ?? "",
                      "ms": quick ? 0 : 1, "centre": alwaysCentre], timeout: 12) as? [String: Any]
            if found == nil {
                guard CACurrentMediaTime() < deadline else {
                    throw AutomationError("Couldn’t find \(step.selector.map { "“\($0)”" } ?? "text “\(step.text ?? "")”") on the page.")
                }
                try await pause(0.25)
            }
        }
        let f = found ?? [:]
        let covered = f["covered"] as? String ?? ""
        let x = (f["x"] as? NSNumber)?.doubleValue ?? 0, y = (f["y"] as? NSNumber)?.doubleValue ?? 0
        return Target(point: CGPoint(x: min(size.width - 1, max(0, x)), y: min(size.height - 1, max(0, y))),
                      shape: Self.nsCursor(f["shape"] as? String), tag: f["tag"] as? String ?? "",
                      coveredBy: covered.isEmpty ? nil : covered)
    }

    private func moveCursor(to point: CGPoint, shape: NSCursor, quick: Bool) async throws {
        let path = CursorPath(from: cursor, to: point)
        let duration = quick ? 0 : path.duration
        let began = CACurrentMediaTime()
        var arrow = false
        while duration > 0 {
            let u = (CACurrentMediaTime() - began) / duration
            if u >= 1 { break }
            cursor = path.point(at: u)
            onCursor?(cursor)
            send(.mouseMoved, at: cursor)
            if !arrow, u > 0.2 { arrow = true; onShape?(.arrow) }
            try await pause(1.0 / 90)
        }
        cursor = point
        onCursor?(cursor)
        send(.mouseMoved, at: cursor)
        onShape?(shape)
    }

    private func click(quick: Bool) async throws {
        // The drawn cursor trails the real one a little (smoothing); let it land.
        try await pause(quick ? 0.03 : 0.22)
        onClick?(cursor)
        send(.leftMouseDown, at: cursor)
        try await pause(0.07)
        send(.leftMouseUp, at: cursor)
        try await pause(0.05)
    }

    /// A click or key may have started a navigation; wait for it and note how long it took.
    private func settleNavigation(into timing: inout StepTiming) async throws {
        try await pause(0.15)
        guard webView.isLoading else { return }
        let began = CACurrentMediaTime()
        try await waitUntilLoaded()
        timing.loading.append(began...CACurrentMediaTime())
        await refreshShape()   // another page is under the pointer now
    }

    private func type(_ text: String, quick: Bool) async throws {
        let ready = try await js("""
            const e = document.activeElement;
            if (!e || !(e.isContentEditable || e.tagName === 'INPUT' || e.tagName === 'TEXTAREA')) return false;
            if (e.select) e.select();
            return true;
            """)
        guard ready as? Bool == true else {
            throw AutomationError("No text field is focused — give “type” the field’s selector or label.")
        }
        // execCommand goes through the browser's own editing path, so frameworks
        // see the same input events as for a person typing.
        for (i, ch) in (quick ? [text] : text.map(String.init)).enumerated() {
            let ok = try await js("return document.execCommand('insertText', false, s);", ["s": ch])
            guard ok as? Bool == true else { throw AutomationError("That field doesn’t accept typed text.") }
            if !quick { try await pause(ch == " " ? 0.1 : 0.05 + 0.015 * Double(i * 7 % 4)) }
        }
    }

    private func press(_ key: PageKey) {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
                                           timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil,
                                           characters: key.characters, charactersIgnoringModifiers: key.characters,
                                           isARepeat: false, keyCode: key.keyCode) else { continue }
            if type == .keyDown { webView.keyDown(with: e) } else { webView.keyUp(with: e) }
        }
    }

    private func glide(to edge: String?, by: Double?, quick: Bool) async throws {
        _ = try await js(Self.helpers + """
            const box = mainScroller();
            const delta = to === 'top' ? -box.scrollTop : to === 'bottom' ? box.scrollHeight : by;
            await glide(box, delta, ms);
            return true;
            """, ["to": edge ?? "", "by": by ?? 0, "ms": quick ? 0 : 1], timeout: 12)
    }

    private func refreshShape() async { onShape?(await shape(at: cursor)) }

    private func shape(at p: CGPoint) async -> NSCursor {
        let name = try? await js(Self.helpers + "return pointer(document.elementFromPoint(x, y));",
                                 ["x": Double(p.x), "y": Double(p.y)])
        return Self.nsCursor(name as? String)
    }

    private static func nsCursor(_ name: String?) -> NSCursor {
        switch name {
        case "pointer": return .pointingHand
        case "text": return .iBeam
        default: return .arrow
        }
    }

    private func send(_ type: NSEvent.EventType, at p: CGPoint) {
        eventNumber += 1
        guard let e = NSEvent.mouseEvent(
            with: type, location: NSPoint(x: p.x, y: size.height - p.y), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: eventNumber, clickCount: type == .mouseMoved ? 0 : 1,
            pressure: type == .leftMouseDown ? 1 : 0) else { return }
        switch type {
        case .leftMouseDown: webView.mouseDown(with: e)
        case .leftMouseUp: webView.mouseUp(with: e)
        default: webView.mouseMoved(with: e)
        }
    }

    private func pause(_ seconds: Double) async throws {
        let end = CACurrentMediaTime() + seconds
        repeat {
            if shouldStop() { throw AutomationError("The recording was stopped.") }
            let left = end - CACurrentMediaTime()
            if left > 0 { try await Task.sleep(nanoseconds: UInt64(min(left, 0.2) * 1e9)) }
        } while CACurrentMediaTime() < end
    }

    // MARK: - Page scripts

    /// Runs in an isolated world, out of the page's reach. A page can still
    /// block its own main thread, hence the timeout.
    private func js(_ body: String, _ arguments: [String: Any] = [:], timeout: Double = 8) async throws -> Any {
        try await withCheckedThrowingContinuation { continuation in
            var finished = false
            webView.callAsyncJavaScript(body, arguments: arguments, in: nil, in: .defaultClient) { result in
                guard !finished else { return }
                finished = true
                continuation.resume(with: result.mapError { error in
                    let detail = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String
                    return AutomationError(detail ?? error.localizedDescription)
                })
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                guard !finished else { return }
                finished = true
                continuation.resume(throwing: AutomationError("The page stopped responding."))
            }
        }
    }

    private static let helpers = """
        const CONTROLS = 'a[href],button,input:not([type=hidden]),select,textarea,summary,label,[role=button],[role=link],[role=tab],[role=menuitem],[role=checkbox],[role=switch],[contenteditable=true]';
        function visible(e) {
          const r = e.getBoundingClientRect(), s = getComputedStyle(e);
          return r.width > 1 && r.height > 1 && s.visibility !== 'hidden' && s.display !== 'none' && +s.opacity > 0.05;
        }
        // A heading's box spans the page; a person points at its words.
        function wordBox(e) {
          const r = e.getBoundingClientRect();
          if (e.matches(CONTROLS)) return r;
          const words = document.createRange();
          words.selectNodeContents(e);
          const t = words.getBoundingClientRect();
          return t.width > 1 && t.height > 1 && t.width < r.width ? t : r;
        }
        function label(e) {
          const button = e.tagName === 'INPUT' && /^(submit|button|reset)$/.test(e.type);
          return (e.getAttribute('aria-label') || e.innerText || (button ? e.value : '') || e.placeholder
            || e.title || e.alt || e.querySelector?.('img[alt]')?.alt || e.name || '').trim().replace(/\\s+/g, ' ');
        }
        function find(selector, text) {
          let list = [];
          if (selector) {
            try { list = [...document.querySelectorAll(selector)].filter(visible); }
            catch { throw new Error('Not a valid CSS selector: ' + selector); }
            if (!text) return list[0] || null;
          }
          const want = text.trim().replace(/\\s+/g, ' ').toLowerCase();
          const pick = els => {
            const named = els.filter(visible).map(e => [e, label(e).toLowerCase()]);
            const hit = named.find(n => n[1] === want) || named.find(n => n[1].startsWith(want)) || named.find(n => n[1].includes(want));
            return hit ? hit[0] : null;
          };
          if (selector) return pick(list);
          const control = pick([...document.querySelectorAll(CONTROLS)]);
          if (control) return control;
          // Plain text: the innermost element that holds it.
          const all = [...document.querySelectorAll('h1,h2,h3,h4,h5,h6,p,li,td,th,span,strong,em,figcaption,dt,dd,div,section')]
            .filter(e => (e.innerText || '').replace(/\\s+/g, ' ').toLowerCase().includes(want) && visible(e));
          return all.find(e => !all.some(o => o !== e && e.contains(o))) || null;
        }
        function path(e) {
          const parts = [];
          for (let n = e; n && n !== document.documentElement; n = n.parentElement) {
            if (n.id && document.querySelectorAll('#' + CSS.escape(n.id)).length === 1) { parts.unshift('#' + CSS.escape(n.id)); break; }
            if (n === document.body) { parts.unshift('body'); break; }
            const same = [...(n.parentElement?.children || [])].filter(c => c.tagName === n.tagName);
            parts.unshift(n.tagName.toLowerCase() + (same.length > 1 ? `:nth-of-type(${same.indexOf(n) + 1})` : ''));
          }
          return parts.join('>');
        }
        function pointer(e) {
          if (!e) return 'default';
          const c = getComputedStyle(e).cursor;
          if (c === 'pointer' || c === 'text') return c;
          if (c !== 'auto') return 'default';
          if (e.closest('a[href]')) return 'pointer';
          if (e.isContentEditable || e.tagName === 'TEXTAREA') return 'text';
          return e.tagName === 'INPUT' && !/^(submit|button|reset|checkbox|radio|range|color|file)$/.test(e.type) ? 'text' : 'default';
        }
        const root = document.scrollingElement || document.documentElement;
        const scrolls = e => /auto|scroll/.test(getComputedStyle(e).overflowY) && e.scrollHeight > e.clientHeight + 4;
        // With overflow set on <html> too, <body> scrolls inside it instead of lending its overflow to the window.
        const body = document.body;
        const bodyScrolls = () => body && body !== root && scrolls(body)
          && getComputedStyle(document.documentElement).overflowY !== 'visible';
        function mainScroller() {
          if (bodyScrolls()) return body;
          if (root.scrollHeight > innerHeight + 4) return root;
          let best = root, area = 0;
          for (const e of document.querySelectorAll('main,div,section,article,ul')) {
            const a = e.clientWidth * e.clientHeight;
            if (a > area && scrolls(e)) { best = e; area = a; }
          }
          return best;
        }
        // ms: 0 = jump, 1 = pick a duration that suits the distance.
        async function glide(box, delta, ms) {
          const from = box.scrollTop;
          const to = Math.max(0, Math.min(box.scrollHeight - box.clientHeight, from + delta));
          const set = y => box.scrollTo({top: y, behavior: 'instant'});
          if (ms && Math.abs(to - from) > 2) {
            ms = Math.min(2800, 550 + Math.abs(to - from) * 0.7);
            const t0 = performance.now();
            for (;;) {
              const t = (performance.now() - t0) / ms;
              if (t >= 1) break;
              set(from + (to - from) * t * t * t * (t * (t * 6 - 15) + 10));
              await Promise.race([new Promise(requestAnimationFrame), new Promise(r => setTimeout(r, 60))]);
            }
          }
          set(to);
          await new Promise(r => setTimeout(r, ms ? 120 : 40));
        }
        async function reveal(e, ms, centre) {
          const off = () => {
            const r = e.getBoundingClientRect(), y = r.height > innerHeight * 0.8 ? r.top + innerHeight * 0.3 : r.top + r.height / 2;
            const near = !centre && r.top > innerHeight * 0.06 && r.bottom < innerHeight * 0.94;
            return near ? 0 : y - innerHeight * 0.45;
          };
          for (let p = e.parentElement; p && p !== root; p = p.parentElement) {
            if ((p === body ? bodyScrolls() : scrolls(p)) && off()) { await glide(p, off(), ms); break; }
          }
          if (off()) await glide(root, off(), ms);
        }

        """

    // MARK: - WebKit delegates

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let scheme = action.request.url?.scheme?.lowercased() ?? ""
        let isMain = action.targetFrame?.isMainFrame ?? true
        // No mailto:, app links or local files in the main frame, and no downloads.
        let allowed = !isMain || ["http", "https", "about"].contains(scheme)
        decisionHandler(allowed && !action.shouldPerformDownload ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        decisionHandler(response.canShowMIMEType ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let e = error as NSError
        // Superseded or refused by the policy above: the current page stays.
        if e.code == NSURLErrorCancelled || e.domain == "WebKitErrorDomain" { return }
        loadError = error
    }

    /// target="_blank" stays in the one window being filmed.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url, WebAddress.parse(url.absoluteString) != nil {
            webView.load(action.request)
        }
        return nil
    }
}

/// A borderless window that can still be typed into (signing in by hand) and,
/// while driven, tells WebKit it is the active one without stealing the
/// keyboard from whatever the user is doing.
private final class StageWindow: NSWindow {
    var isDriving = false
    var onUserClose: (() -> Void)?
    override var canBecomeKey: Bool { !isDriving }
    override var canBecomeMain: Bool { false }
    override var isKeyWindow: Bool { isDriving || super.isKeyWindow }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if !isDriving, event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "w" {
            onUserClose?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
