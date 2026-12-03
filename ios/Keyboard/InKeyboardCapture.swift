// Adapted from Yapper (MIT), Copyright (c) 2026 Justin Gluska.
// See InKeyboardCapture-LICENSE.txt. No remote page or script is loaded.
import UIKit
import WebKit

/// The microphone, from inside the keyboard. A keyboard can't record through
/// AVAudioSession, but a web view inside it can ask WebKit for the mic
/// (`getUserMedia`): WebKit's own process records, under the system microphone permission. The page turns the audio into 16 kHz mono
/// and hands it over; nothing is loaded from or sent to the network.
///
/// iOS 26 and later only, and only with Full Access. Anything that goes wrong
/// (no permission, WebKit refusing, nothing after a few seconds) reports a
/// failure, and the keyboard falls back to opening the app.
@MainActor
final class InKeyboardCapture: NSObject {
    static let sampleRate: Double = 16_000

    /// 16 kHz mono samples, as they arrive.
    var onSamples: (@MainActor ([Float]) -> Void)?
    /// Recording really started (the mic is open).
    var onStarted: (@MainActor () -> Void)?
    /// The mic couldn't open, or closed by itself (the track ended, a call
    /// took the mic, the page's watchdog). The reason is for the log.
    var onFailed: (@MainActor (String) -> Void)?

    private var webView: WKWebView?
    /// The page has loaded; until then a start waits (`pendingStart`).
    private var pageReady = false
    private var pendingStart = false
    /// Every start and stop gets a new number. The page drops anything from
    /// an older number, so a start that was cancelled and finishes late
    /// closes its mic at once instead of recording.
    private var generation = 0
    private var heartbeat: Timer?
    private var startingTimeout: Task<Void, Never>?
    private var active = false

    /// Puts the (invisible) web view in the keyboard. It has to stay in the
    /// window: WebKit throttles web views that aren't. Called on the first
    /// dictation, not at every keyboard load, to keep memory down.
    func attach(to view: UIView) {
        guard webView == nil else { return }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        let handler = WeakHandler(self)
        config.userContentController.add(handler, name: "samples")
        config.userContentController.add(handler, name: "state")
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
        web.alpha = 0.01
        web.isUserInteractionEnabled = false
        web.accessibilityElementsHidden = true
        web.uiDelegate = self
        web.navigationDelegate = self
        view.addSubview(web)
        webView = web
        load()
    }

    var isAttached: Bool { webView != nil }

    func detach() {
        stop()
        pendingStart = false
        webView?.configuration.userContentController.removeAllScriptMessageHandlers()
        webView?.removeFromSuperview()
        webView = nil
        pageReady = false
    }

    private func load() {
        pageReady = false
        // A secure origin is needed for getUserMedia. The .invalid host is
        // reserved and never resolved: the page is inline.
        webView?.loadHTMLString(Self.page, baseURL: URL(string: "https://capture.invalid/"))
    }

    func start() {
        generation += 1
        active = true
        startingTimeout?.cancel()
        startingTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled, let self, self.active else { return }
            self.onFailed?("capture start timed out")
            self.detach()
        }
        guard webView != nil else { onFailed?("no web view"); return }
        guard pageReady else { pendingStart = true; return }
        run("start(\(generation))")
        heartbeat?.invalidate()
        // The page stops the mic by itself if these stop coming (the keyboard
        // was killed or suspended), so the mic is never left on.
        heartbeat = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.run("ping()") }
        }
    }

    func stop() {
        active = false
        startingTimeout?.cancel(); startingTimeout = nil
        heartbeat?.invalidate()
        heartbeat = nil
        pendingStart = false
        generation += 1
        if pageReady { run("stop(\(generation))") }
        // Also revoke capture from the native side; teardown must not rely on a responsive page.
        webView?.setMicrophoneCaptureState(.none)
    }

    /// Runs a page function. `void`: start() is async, and WebKit can't hand
    /// a Promise back. A call that fails (the page isn't there) is a failure.
    private func run(_ call: String) {
        webView?.evaluateJavaScript("void \(call)", completionHandler: { [weak self] _, error in
            guard error != nil else { return }
            MainActor.assumeIsolated { guard self?.active == true else { return }; self?.onFailed?("page unavailable") }
        })
    }

    fileprivate func receive(_ message: WKScriptMessage) {
        guard active, message.frameInfo.isMainFrame, message.webView === webView, let body = message.body as? [String: Any], let gen = body["g"] as? Int, gen == generation else { return }
        switch message.name {
        case "samples":
            guard let b64 = body["d"] as? String, b64.count <= 32768, let data = Data(base64Encoded: b64), data.count % 4 == 0 else { return }
            // Copied, not bound: the bytes needn't be aligned for Float.
            var samples = [Float](repeating: 0, count: data.count / MemoryLayout<Float>.size)
            _ = samples.withUnsafeMutableBytes { data.copyBytes(to: $0) }
            onSamples?(samples)
        case "state":
            guard let state = body["s"] as? String else { return }
            if state == "started" {
                startingTimeout?.cancel(); startingTimeout = nil
                onStarted?()
            } else if state.hasPrefix("error") || state == "ended" || state == "watchdog" {
                heartbeat?.invalidate()
                heartbeat = nil
                onFailed?(state)
            }
        default:
            break
        }
    }

    /// Captures, downsamples to 16 kHz by averaging, and posts Float32 chunks
    /// (base64). Every message carries its start's number; after every await
    /// the page checks it's still the current start, and if not, lets go.
    /// ScriptProcessorNode is old but works in every WebKit that has
    /// getUserMedia, with no extra file to load.
    private static let page = """
    <!doctype html><meta charset="utf-8">
    <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; connect-src 'none'">
    <script>
    let ctx = null, stream = null, node = null, src = null, gen = 0, lastPing = 0, watchdog = null;
    const post = (g, s) => webkit.messageHandlers.state.postMessage({ g: g, s: s });
    function release() {
      if (watchdog) { clearInterval(watchdog); watchdog = null; }
      if (node) { node.onaudioprocess = null; try { node.disconnect(); } catch (e) {} node = null; }
      if (src) { try { src.disconnect(); } catch (e) {} src = null; }
      if (stream) { stream.getTracks().forEach(t => { t.onended = null; t.stop(); }); stream = null; }
      if (ctx) { ctx.close(); ctx = null; }
    }
    async function start(g) {
      release(); gen = g; lastPing = Date.now();
      let s = null, c = null;
      try {
        watchdog = setInterval(() => { if (g === gen && Date.now() - lastPing > 3000) {
          gen++; release(); post(g, "watchdog");
        } }, 1000);
        s = await navigator.mediaDevices.getUserMedia({ audio: { channelCount: 1, echoCancellation: false, autoGainControl: false } });
        if (g !== gen) { s.getTracks().forEach(t => t.stop()); return; }
        stream = s;
        c = new AudioContext(); ctx = c;
        if (c.state !== "running") { await c.resume(); }
        if (g !== gen) { s.getTracks().forEach(t => t.stop()); c.close(); return; }
        stream = s; ctx = c;
        const ratio = ctx.sampleRate / 16000;
        src = ctx.createMediaStreamSource(stream);
        node = ctx.createScriptProcessor(2048, 1, 1);
        let carry = 0, acc = 0, n = 0;
        node.onaudioprocess = (e) => {
          if (g !== gen) return;
          const input = e.inputBuffer.getChannelData(0);
          const out = new Float32Array(Math.ceil(input.length / ratio) + 1);
          let k = 0;
          for (let i = 0; i < input.length; i++) {
            acc += input[i]; n++; carry += 1;
            if (carry >= ratio) { out[k++] = acc / n; acc = 0; n = 0; carry -= ratio; }
          }
          const bytes = new Uint8Array(out.buffer, 0, k * 4);
          let bin = ""; for (let i = 0; i < bytes.length; i++) bin += String.fromCharCode(bytes[i]);
          webkit.messageHandlers.samples.postMessage({ g: g, d: btoa(bin) });
        };
        src.connect(node); node.connect(ctx.destination);
        stream.getTracks().forEach(t => { t.onended = () => { if (g === gen) { release(); post(g, "ended"); } }; });
        post(g, "started");
      } catch (e) {
        if (s) s.getTracks().forEach(t => t.stop());
        if (c) c.close();
        if (g === gen) { release(); post(g, "error:" + (e && e.name ? e.name : "unknown")); }
      }
    }
    function ping() { lastPing = Date.now(); }
    function stop(g) { gen = g; release(); }
    </script>
    """
}

extension InKeyboardCapture: WKNavigationDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        // Only the inline document's initial about:blank navigation is allowed.
        let url = navigationAction.request.url?.absoluteString
        return !pageReady && (url == "about:blank" || url == "https://capture.invalid/") ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if active { onFailed?("page unavailable") }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pageReady = true
        if pendingStart {
            pendingStart = false
            start()
        }
    }

    /// WebKit's page process died (memory pressure): whatever was recording
    /// is gone. Load the page again for the next dictation.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard active, webView === self.webView else { return }
        heartbeat?.invalidate()
        heartbeat = nil
        let wasStarting = pendingStart
        pendingStart = false
        load()
        onFailed?(wasStarting ? "page process ended before start" : "page process ended")
    }
}

extension InKeyboardCapture: WKUIDelegate {
    /// The page asks for the mic; the keyboard only ever asks for the mic.
    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                 initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision {
        return active && webView === self.webView && frame.isMainFrame &&
            origin.protocol == "https" && origin.host == "capture.invalid" &&
            type == .microphone ? .grant : .deny
    }
}

/// WKUserContentController keeps its handlers strongly; this keeps the
/// capture from leaking.
private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: InKeyboardCapture?
    init(_ target: InKeyboardCapture) { self.target = target }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated { target?.receive(message) }
    }
}
