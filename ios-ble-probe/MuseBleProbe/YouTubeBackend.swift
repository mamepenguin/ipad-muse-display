import UIKit
import WebKit

/// Plays one YouTube video with the official IFrame player inside a web view.
///
/// Only the video ID varies. The embed host is fixed in the page, and the page cannot navigate away.
final class YouTubeBackend: NSObject, MediaBackend {
    var onEvent: ((MediaBackendEvent) -> Void)?
    var onLog: ((String) -> Void)?
    let reportsInterruptions = true

    /// Exists from the first `play()` until the end of the video. The page loads only then, because
    /// loading it during a voice call would take CPU from the call.
    private(set) var webView: WKWebView?

    private enum PlayerState: Int {
        case unstarted = -1
        case ended = 0
        case playing = 1
        case paused = 2
        case buffering = 3
        case cued = 5
    }

    // YouTube requires an embedding app to identify itself in the Referer, as https://<bundle ID>.
    // This is the public checkout's bundle ID; the one in Local.xcconfig stays on the device.
    private static let appOrigin = "https://com.example.museipad"
    private static let readyTimeout: TimeInterval = 30

    private let videoID: String
    private var intent = RemotePlayerIntent()
    private var isReady = false
    private var isMuted = false
    private var playerState: PlayerState?
    private var lastScriptError: String?
    private var readyTimer: Timer?
    private(set) var position = 0.0
    private(set) var duration: Double?

    init(videoID: String) {
        self.videoID = videoID
        super.init()
    }

    var status: MediaBackendStatus {
        switch playerState {
        case .playing?: return .playing
        // Told to play, but the player has not reported back yet.
        case .paused? where intent.wish == .play: return .loading
        case .paused?: return .paused
        default: return .loading
        }
    }

    func setVolume(_ volume: Int) {
        isMuted = volume == 0
        if isReady { applyMute() }
    }

    func play() -> Bool {
        intent.command(.play)
        if webView == nil {
            loadPage()
        } else if isReady {
            run("player.playVideo()")
        }
        return true
    }

    func pause() {
        intent.command(.pause)
        if isReady { run("player.pauseVideo()") }
    }

    // The page is gone once the video has ended, so the next play() starts from the beginning.
    func rewind() {}

    func close() {
        onEvent = nil
        unloadPage()
    }

    // MARK: Page

    private func loadPage() {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.allowsPictureInPictureMediaPlayback = false
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(MessageRelay(self), name: "player")

        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1024, height: 576), configuration: configuration)
        webView.navigationDelegate = self
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.backgroundColor = .black
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        self.webView = webView
        position = 0

        readyTimer = Timer.scheduledTimer(withTimeInterval: Self.readyTimeout, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            let detail = self.lastScriptError.map { ", script error: \($0)" } ?? ""
            self.onEvent?(.failed("youtube_timeout: the YouTube player was not ready after \(Int(Self.readyTimeout)) s\(detail)"))
        }
        webView.loadHTMLString(Self.page(videoID: videoID), baseURL: URL(string: Self.appOrigin))
    }

    private func unloadPage() {
        readyTimer?.invalidate()
        readyTimer = nil
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "player")
        webView?.navigationDelegate = nil
        webView?.stopLoading()
        // Dropping the view alone can leave its web process playing for a moment.
        webView?.loadHTMLString("", baseURL: nil)
        webView?.removeFromSuperview()
        webView = nil
        isReady = false
        playerState = nil
        intent = RemotePlayerIntent()
    }

    private static func page(videoID: String) -> String {
        return """
        <!doctype html>
        <html><head>
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta name="referrer" content="strict-origin-when-cross-origin">
        <style>html, body { margin: 0; height: 100%; background: #000; overflow: hidden }</style>
        </head><body><div id="player"></div>
        <script>
        function post(message) { window.webkit.messageHandlers.player.postMessage(message); }
        window.onerror = function (message) { post({ scriptError: String(message) }); };
        var player;
        function onYouTubeIframeAPIReady() {
          player = new YT.Player('player', {
            host: 'https://www.youtube-nocookie.com',
            videoId: '\(videoID)',
            width: '100%',
            height: '100%',
            playerVars: { playsinline: 1, fs: 0, rel: 0, origin: '\(appOrigin)' },
            events: {
              onReady: function () {
                post({ ready: true });
                setInterval(function () {
                  post({ position: player.getCurrentTime() || 0, duration: player.getDuration() || 0 });
                }, 500);
              },
              onStateChange: function (event) { post({ state: event.data }); },
              onError: function (event) { post({ playerError: event.data }); }
            }
          });
        }
        </script>
        <script src="https://www.youtube.com/iframe_api" onerror="post({ loadFailed: true })"></script>
        </body></html>
        """
    }

    private func run(_ script: String) {
        // The trailing null: a call that returns the player object cannot be converted and counts as an error.
        webView?.evaluateJavaScript(script + "; null") { [weak self] _, error in
            if let error = error { self?.onLog?("youtube: \(script) failed: \(error.localizedDescription)") }
        }
    }

    private func applyMute() {
        run(isMuted ? "player.mute()" : "player.unMute()")
    }

    // MARK: Messages from the page

    fileprivate func receive(_ message: [String: Any]) {
        if let position = message["position"] as? Double {
            self.position = position
            let duration = message["duration"] as? Double ?? 0
            self.duration = duration > 0 ? duration : nil
        } else if let raw = message["state"] as? Int {
            stateChanged(raw)
        } else if message["ready"] != nil {
            becameReady()
        } else if let code = message["playerError"] as? Int {
            onLog?("youtube: player error \(code)")
            onEvent?(.failed(Self.describe(code)))
        } else if message["loadFailed"] != nil {
            onEvent?(.failed("youtube_unreachable: the iPad could not load the YouTube player"))
        } else if let error = message["scriptError"] as? String {
            lastScriptError = error
            onLog?("youtube: script error: \(error)")
        }
    }

    private func becameReady() {
        readyTimer?.invalidate()
        readyTimer = nil
        isReady = true
        onLog?("youtube: player ready")
        applyMute()
        if intent.wish == .play { run("player.playVideo()") }
        onEvent?(.changed)
    }

    private func stateChanged(_ raw: Int) {
        onLog?("youtube: player state \(raw)")
        playerState = PlayerState(rawValue: raw)
        switch playerState {
        case .playing?:
            switch intent.report(.play) {
            case .tapped:
                onEvent?(.playedOutside)
            case .outdated:
                run("player.pauseVideo()")
                onEvent?(.changed)
            case .expected:
                onEvent?(.changed)
            }
        case .paused?:
            onEvent?(intent.report(.pause) == .tapped ? .pausedOutside : .changed)
        case .ended?:
            unloadPage()
            onEvent?(.ended)
        default:
            onEvent?(.changed)
        }
    }

    private static func describe(_ code: Int) -> String {
        switch code {
        case 2: return "youtube_invalid_id: YouTube does not accept this video ID"
        case 100: return "youtube_not_found: the video does not exist or is private"
        case 101, 150: return "youtube_not_embeddable: YouTube refuses to embed this video, the ID may be wrong or the owner may not allow it"
        case 5: return "youtube_playback_failed: the YouTube player cannot play this video on this iPad (5)"
        default: return "youtube_playback_failed: YouTube player error \(code)"
        }
    }
}

extension YouTubeBackend: WKNavigationDelegate {
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        // Subframes stay free: the player loads its own, such as ads, and blocking those breaks its terms.
        let isSubframe = navigationAction.targetFrame?.isMainFrame == false
        let isOwnPage = navigationAction.navigationType == .other
            && navigationAction.request.url?.absoluteString.hasPrefix(Self.appOrigin) == true
        decisionHandler(isSubframe || isOwnPage ? .allow : .cancel)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        onEvent?(.failed("youtube_crashed: the YouTube player ran out of memory or crashed"))
    }
}

/// WKUserContentController keeps its handler alive, which would keep the backend alive.
private final class MessageRelay: NSObject, WKScriptMessageHandler {
    private weak var backend: YouTubeBackend?

    init(_ backend: YouTubeBackend) {
        self.backend = backend
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any] else { return }
        backend?.receive(body)
    }
}
