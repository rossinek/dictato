import os
import UIKit
import WebKit

private let log = Logger(subsystem: "com.dictascade.app", category: "KeyboardCapture")

/// Microphone capture for the keyboard extension. A keyboard can't record with
/// AVAudioSession ("doesn't have entitlements to record audio"), but WebKit's
/// getUserMedia runs in WebKit's own processes and uses the containing app's
/// microphone permission. The web view must stay in the keyboard's window
/// (WebKit throttles views outside a window), so it is 1 pt and nearly
/// transparent. Undocumented behavior (iOS 26.5–27.2 reported working).
@MainActor
final class WebAudioCapture: NSObject, WKScriptMessageHandler, WKUIDelegate, WKNavigationDelegate {
    enum Event {
        case started(sampleRate: Double, latency: TimeInterval)
        /// Loudness above the room's noise floor, 0…1, ~30 Hz.
        case level(Float)
        case failed(String)
        case stopped
    }

    let webView: WKWebView
    var onEvent: ((Event) -> Void)?

    /// 16 kHz mono samples since the last `start()`.
    private(set) var samples: [Float] = []
    private var isLoaded = false
    private var pendingStart = false
    private var heartbeat: Timer?
    private var startRequestedAt: Date?

    override init() {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        let controller = WKUserContentController()
        config.userContentController = controller
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
        super.init()
        // Weak proxy: the controller retains its handlers.
        controller.add(WeakMessageHandler(self), name: "capture")
        webView.uiDelegate = self
        webView.navigationDelegate = self
        webView.alpha = 0.01
        webView.isUserInteractionEnabled = false
        webView.isOpaque = false
        // A secure origin is required for getUserMedia.
        webView.loadHTMLString(Self.html, baseURL: URL(string: "https://dictascade-keyboard.invalid/"))
    }

    func start() {
        samples.removeAll(keepingCapacity: true)
        startRequestedAt = Date()
        guard isLoaded else {
            pendingStart = true
            return
        }
        heartbeat?.invalidate()
        heartbeat = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.webView.evaluateJavaScript("captureHeartbeat()") }
        }
        webView.evaluateJavaScript("captureHeartbeat(); startCapture()")
    }

    func stop() {
        pendingStart = false
        heartbeat?.invalidate()
        heartbeat = nil
        webView.evaluateJavaScript("stopCapture()")
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoaded = true
        if pendingStart {
            pendingStart = false
            start()
        }
    }

    // MARK: - WKUIDelegate

    /// Skips WebKit's per-origin prompt; the app's microphone permission applies.
    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        decisionHandler(type == .microphone ? .grant : .deny)
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        switch type {
        case "chunk":
            guard let base64 = body["data"] as? String, let data = Data(base64Encoded: base64) else { return }
            data.withUnsafeBytes { raw in
                for value in raw.bindMemory(to: Int16.self) {
                    samples.append(Float(value) / 32768)
                }
            }
        case "level":
            onEvent?(.level(Float(body["level"] as? Double ?? 0)))
        case "started":
            let rate = body["sampleRate"] as? Double ?? 0
            let latency = startRequestedAt.map { Date().timeIntervalSince($0) } ?? 0
            log.notice("Capture started: \(rate) Hz after \(Int(latency * 1000)) ms")
            onEvent?(.started(sampleRate: rate, latency: latency))
        case "error":
            let text = body["message"] as? String ?? "unknown"
            log.error("Capture failed: \(text, privacy: .public)")
            heartbeat?.invalidate()
            onEvent?(.failed(text))
        case "stopped":
            log.notice("Capture stopped: \(self.samples.count) samples")
            onEvent?(.stopped)
        default:
            break
        }
    }

    /// Downsamples to 16 kHz Int16 in JavaScript (base64 chunks), stops the
    /// microphone itself when the keyboard stops sending heartbeats for 3 s.
    private static let html = """
    <!doctype html><html><head><meta name="viewport" content="width=device-width"></head><body><script>
    let ctx = null, stream = null, node = null, source = null, analyser = null, meter = null, lastBeat = Date.now(), carry = 0;
    function post(m) { window.webkit.messageHandlers.capture.postMessage(m); }
    function captureHeartbeat() { lastBeat = Date.now(); }
    setInterval(() => { if (stream && Date.now() - lastBeat > 3000) stopCapture(); }, 500);
    async function startCapture() {
      if (stream) return;
      try {
        stream = await navigator.mediaDevices.getUserMedia({ audio: {
          channelCount: 1, echoCancellation: false, noiseSuppression: false, autoGainControl: false } });
        ctx = new AudioContext();
        source = ctx.createMediaStreamSource(stream);
        node = ctx.createScriptProcessor(4096, 1, 1);
        const ratio = ctx.sampleRate / 16000;
        carry = 0;
        node.onaudioprocess = (e) => {
          const input = e.inputBuffer.getChannelData(0);
          const out = [];
          let pos = carry;
          for (; pos < input.length; pos += ratio) {
            const i = Math.floor(pos), f = pos - i;
            const a = input[i], b = i + 1 < input.length ? input[i + 1] : a;
            const v = Math.max(-1, Math.min(1, a + (b - a) * f));
            out.push(v < 0 ? v * 32768 : v * 32767);
          }
          carry = pos - input.length;
          const pcm = new Int16Array(out);
          const bytes = new Uint8Array(pcm.buffer);
          let bin = '';
          for (let i = 0; i < bytes.length; i += 0x8000) bin += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
          post({ type: 'chunk', data: btoa(bin) });
        };
        analyser = ctx.createAnalyser();
        analyser.fftSize = 1024;
        analyser.smoothingTimeConstant = 0.3;
        // In the chain: WebKit doesn't process a node that doesn't lead to
        // the destination (its data stays frozen).
        source.connect(analyser);
        analyser.connect(node);
        const wave = new Float32Array(analyser.fftSize);
        const unit = (db, lo, hi) => Math.max(0, Math.min(1, (db - lo) / (hi - lo)));
        // Loudness above the room's noise floor: the floor follows quiet
        // moments at once and rises only 3 dB/s, so speech barely lifts it.
        let floor = null;
        meter = setInterval(() => {
          analyser.getFloatTimeDomainData(wave);
          let sum = 0;
          for (let i = 0; i < wave.length; i++) sum += wave[i] * wave[i];
          const db = 10 * Math.log10(sum / wave.length + 1e-12);
          // Skip digital silence while the input starts.
          if (db > -100) floor = floor === null ? db : Math.min(db, floor + 3 * 0.033);
          if (floor === null) floor = -70;
          const level = unit(db, Math.max(floor, -70) + 4, Math.max(floor, -70) + 36);
          post({ type: 'level', level });
        }, 33);
        node.connect(ctx.destination);
        stream.getAudioTracks()[0].onended = () => stopCapture();
        post({ type: 'started', sampleRate: ctx.sampleRate });
      } catch (err) {
        stream = null;
        post({ type: 'error', message: String(err && err.name ? err.name + ': ' + err.message : err) });
      }
    }
    function stopCapture() {
      if (!stream) return;
      if (meter) { clearInterval(meter); meter = null; }
      try { node && node.disconnect(); source && source.disconnect(); analyser && analyser.disconnect(); } catch (e) {}
      stream.getTracks().forEach(t => t.stop());
      stream = null;
      if (ctx) { ctx.close(); ctx = null; }
      post({ type: 'stopped' });
    }
    window.addEventListener('pagehide', stopCapture);
    </script></body></html>
    """
}

/// `WKUserContentController` retains its handlers strongly.
private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}
