import Foundation

enum MediaPlaybackState: String {
    case idle
    case loading
    case waitingCall = "waiting_call"
    case playing
    case paused
    case ended
    case failed
}

enum MediaPauseReason: String {
    case user
    case call
    case interruption
}

struct MediaSnapshot {
    let state: MediaPlaybackState
    let source: MediaSource?
    let positionS: Double
    let durationS: Double?
    let volume: Int
    let pauseReason: MediaPauseReason?
    let error: String?
    let inCall: Bool

    /// Whether there is still something to stop: playing now, or able to start by itself or by a resume.
    var isStoppable: Bool {
        switch state {
        case .loading, .waitingCall, .playing, .paused: return true
        case .idle, .ended, .failed: return false
        }
    }

    /// Whether the picture belongs on the screen. A call takes the screen as well as the sound.
    var showsVideo: Bool {
        return isStoppable && !inCall && source?.isVideo == true
    }

    var payload: [String: Any] {
        return [
            "state": state.rawValue,
            "source": source?.name ?? NSNull(),
            "position_s": (positionS * 10).rounded() / 10,
            "duration_s": durationS.map { ($0 * 10).rounded() / 10 } ?? NSNull(),
            "volume": volume,
            "pause_reason": pauseReason?.rawValue ?? NSNull(),
            "error": error ?? NSNull(),
        ]
    }
}

/// Plays one sound or video at a time and yields to voice calls.
///
/// Main-thread only, except the methods documented otherwise. It never touches AVAudioSession:
/// the category the microphone needs is owned by `MuseAudioEngine`.
final class MediaPlaybackController {
    typealias FetchFile = (
        _ path: String, _ maxBytes: Int, _ load: MediaLoad, _ write: (Data) throws -> Void
    ) throws -> Void

    static let defaultVolume = 100

    /// Called on a background thread; blocks until the file is read.
    var fetchFile: FetchFile = { _, _, _, _ in
        throw MediaFailure(message: "download_failed: the link is not ready")
    }
    /// Called on a background thread.
    var litloftGet: LitloftVideo.Get = LitloftVideo.get
    var makeYouTube: ((_ videoID: String) -> MediaBackend)?
    var onChange: ((MediaSnapshot) -> Void)?

    private(set) var backend: MediaBackend?
    private var source: MediaSource?
    private var load: MediaLoad?
    private var failure: String?
    private var finished = false
    private var wantsPlay = false
    private var pauseReason = MediaPauseReason.user
    private var inCall = false
    private var pausedByCall = false
    private var interruptedAt: Date?
    private var volume = MediaPlaybackController.defaultVolume

    init() {
        TemporaryMediaFile.removeLeftovers()
    }

    var snapshot: MediaSnapshot {
        let (state, reason) = currentState()
        let duration = backend?.duration
        return MediaSnapshot(
            state: state,
            source: source,
            positionS: state == .ended ? (duration ?? 0) : (backend?.position ?? 0),
            durationS: duration,
            // iOS ignores a web page's volume, so a YouTube video is either muted or at the iPad's volume.
            volume: source?.isYouTube == true && volume > 0 ? 100 : volume,
            pauseReason: reason,
            error: failure,
            inCall: inCall
        )
    }

    // MARK: Commands

    func perform(_ command: String, params: [String: Any]) -> [String: Any] {
        dispatchPrecondition(condition: .onQueue(.main))
        switch command {
        case "media.play":
            do {
                try play(params)
            } catch {
                return ["ok": false, "error": (error as? MediaFailure)?.message ?? "\(error)"]
            }
        case "media.pause":
            pause()
        case "media.stop":
            stop()
        case "media.status":
            break
        default:
            return ["ok": false, "error": "unsupported command"]
        }
        return ["ok": true, "payload": snapshot.payload]
    }

    /// Throws why the request was refused; a refused request changes nothing.
    private func play(_ params: [String: Any]) throws {
        let given = params.filter { !($0.value is NSNull) }
        let newSource = try MediaSource.parse(given)

        var newVolume: Int?
        if let value = given["volume"] {
            guard let parsed = Self.parseVolume(value) else {
                throw MediaFailure(message: "invalid_volume: volume must be an integer from 0 to 100")
            }
            if (newSource ?? source)?.isYouTube == true, (1..<100).contains(parsed) {
                throw MediaFailure(message: "invalid_volume: a YouTube video plays at the iPad's own volume, only 0 (mute) and 100 work")
            }
            newVolume = parsed
        }

        if let newSource = newSource {
            volume = newVolume ?? volume
            start(newSource)
            return
        }

        // Without this, a request naming its source some other way (url) would resume the old item.
        if let unknown = given.keys.filter({ $0 != "volume" }).sorted().first {
            throw MediaFailure(message: "invalid_params: \(unknown) is not supported, media.play takes path, file_id or youtube_id, and volume")
        }
        if let newVolume = newVolume {
            volume = newVolume
            backend?.setVolume(newVolume)
            onChange?(snapshot)
            return
        }
        guard load != nil, failure == nil else {
            throw MediaFailure(message: "nothing_to_resume: give a path on this VM, a Litloft file_id or a youtube_id")
        }
        if finished {
            finished = false
            backend?.rewind()
        }
        wantsPlay = true
        pausedByCall = false
        reconcile()
    }

    private func pause() {
        guard load != nil, failure == nil, !finished else { return }
        wantsPlay = false
        pauseReason = .user
        reconcile()
    }

    func stop() {
        discard()
        onChange?(snapshot)
    }

    // MARK: Calls and interruptions

    /// Callable from any thread. Not `main.sync`: the wake word fires on a queue the settings screen
    /// waits for from the main thread.
    func callWillStart() {
        DispatchQueue.main.async {
            self.inCall = true
            let started = self.backend.map { $0.status != .loading || $0.position > 0 } ?? false
            self.pausedByCall = self.wantsPlay && started
            self.reconcile()
        }
    }

    /// Callable from any thread. Must be called before the next call can start, so the two stay in order.
    func callDidEnd() {
        DispatchQueue.main.async {
            self.inCall = false
            self.pausedByCall = false
            self.reconcile()
        }
    }

    /// Callable from any thread.
    func interruptionBegan() {
        DispatchQueue.main.async {
            guard self.wantsPlay, !self.inCall, let backend = self.backend else { return }
            // The web process starting YouTube's sound may itself interrupt this app's session.
            if backend.reportsInterruptions {
                self.interruptedAt = Date()
                return
            }
            self.wantsPlay = false
            self.pauseReason = .interruption
            self.reconcile()
        }
    }

    // MARK: Loading and playing

    private func start(_ newSource: MediaSource) {
        discard()
        let load = MediaLoad()
        self.load = load
        source = newSource
        wantsPlay = true

        if case .youTube(let videoID) = newSource {
            openYouTube(videoID)
            return
        }

        onChange?(snapshot)
        let fetchFile = self.fetchFile
        let litloftGet = self.litloftGet
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result {
                try Self.prepare(newSource, load: load, fetchFile: fetchFile, litloftGet: litloftGet)
            }
            DispatchQueue.main.async {
                self?.finishLoading(load, result)
            }
        }
    }

    /// What is left to do on the main thread once the blocking part is done.
    private enum Prepared {
        case backend(() throws -> MediaBackend)
        case youTube(videoID: String)
    }

    private static func prepare(
        _ source: MediaSource, load: MediaLoad, fetchFile: FetchFile, litloftGet: LitloftVideo.Get
    ) throws -> Prepared {
        switch source {
        case .vmAudio(let path):
            var data = Data()
            try fetchFile(path, VmMediaDownload.maxAudioBytes, load) { data.append($0) }
            return .backend { try AudioFileBackend(data: data) }
        case .vmVideo(let path):
            let file = try TemporaryMediaFile(fileExtension: VmMediaPath.fileExtension(path))
            try fetchFile(path, VmMediaDownload.maxVideoBytes, load, file.append)
            file.finish()
            return .backend { VideoBackend(url: file.url, file: file) }
        case .litloft(let fileID):
            switch try LitloftVideo.resolve(fileID: fileID, get: litloftGet) {
            case .video(let url): return .backend { VideoBackend(url: url) }
            case .youTube(let videoID): return .youTube(videoID: videoID)
            }
        case .youTube(let videoID):
            return .youTube(videoID: videoID)
        }
    }

    private func finishLoading(_ load: MediaLoad, _ result: Result<Prepared, Error>) {
        guard load === self.load else { return }
        do {
            switch try result.get() {
            case .backend(let make):
                attach(try make())
            case .youTube(let videoID):
                source = .youTube(videoID: videoID)
                openYouTube(videoID)
            }
        } catch {
            fail((error as? MediaFailure)?.message ?? "download_failed: \(error)")
        }
    }

    private func openYouTube(_ videoID: String) {
        guard let makeYouTube = makeYouTube else {
            fail("youtube_unavailable: this app cannot play YouTube")
            return
        }
        attach(makeYouTube(videoID))
    }

    private func attach(_ backend: MediaBackend) {
        self.backend = backend
        backend.setVolume(volume)
        backend.onEvent = { [weak self, weak backend] event in
            guard let self = self, let backend = backend, backend === self.backend else { return }
            self.handle(event, from: backend)
        }
        reconcile()
    }

    private func handle(_ event: MediaBackendEvent, from backend: MediaBackend) {
        switch event {
        case .changed:
            onChange?(snapshot)
        case .ended:
            finished = true
            wantsPlay = false
            onChange?(snapshot)
        case .failed(let message):
            fail(message)
        case .pausedOutside:
            guard wantsPlay, !inCall else { return }
            let interrupted = interruptedAt.map { Date().timeIntervalSince($0) < 3 } ?? false
            wantsPlay = false
            pauseReason = interrupted ? .interruption : .user
            onChange?(snapshot)
        case .playedOutside:
            if inCall {
                backend.pause()
            } else {
                wantsPlay = true
                onChange?(snapshot)
            }
        }
    }

    private func reconcile() {
        if let backend = backend {
            if wantsPlay && !inCall {
                if !backend.play() {
                    fail("playback_failed: the iPad could not start the sound")
                    return
                }
            } else {
                backend.pause()
            }
        }
        onChange?(snapshot)
    }

    private func fail(_ message: String) {
        failure = message
        wantsPlay = false
        closeBackend()
        onChange?(snapshot)
    }

    private func discard() {
        load?.cancel()
        load = nil
        closeBackend()
        source = nil
        failure = nil
        finished = false
        wantsPlay = false
        pausedByCall = false
        interruptedAt = nil
    }

    private func closeBackend() {
        backend?.close()
        backend = nil
    }

    private func currentState() -> (MediaPlaybackState, MediaPauseReason?) {
        if failure != nil { return (.failed, nil) }
        if load == nil { return (.idle, nil) }
        if finished { return (.ended, nil) }
        if !wantsPlay { return (.paused, pauseReason) }
        if inCall { return pausedByCall ? (.paused, .call) : (.waitingCall, nil) }
        switch backend?.status ?? .loading {
        case .loading: return (.loading, nil)
        case .playing: return (.playing, nil)
        // The system can silence the player without a notification reaching here.
        case .paused: return (.paused, .interruption)
        }
    }

    private static func parseVolume(_ value: Any) -> Int? {
        // A JSON true bridges to 1.
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard (0...100).contains(double) else { return nil }
        return Int(double.rounded())
    }
}
