import AVFoundation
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
    let positionS: Double
    let durationS: Double?
    let volume: Int
    let pauseReason: MediaPauseReason?
    let error: String?

    /// Whether there is still sound to stop: playing now, or able to start by itself or by a resume.
    var isStoppable: Bool {
        switch state {
        case .loading, .waitingCall, .playing, .paused: return true
        case .idle, .ended, .failed: return false
        }
    }

    var payload: [String: Any] {
        return [
            "state": state.rawValue,
            "position_s": (positionS * 10).rounded() / 10,
            "duration_s": durationS.map { ($0 * 10).rounded() / 10 } ?? NSNull(),
            "volume": volume,
            "pause_reason": pauseReason?.rawValue ?? NSNull(),
            "error": error ?? NSNull(),
        ]
    }
}

struct MediaFailure: Error {
    let message: String
}

/// A path to an audio file on the Muse VM, relative to the VM's file root.
enum VmAudioPath {
    static let maxBytes = 255
    static let extensions = ["mp3", "m4a", "aac", "wav", "aif", "aiff"]
    private static let example = "e.g. workspace/song.mp3"

    /// nil when `path` is acceptable, otherwise why it is not.
    static func problem(_ path: String) -> String? {
        if path.isEmpty {
            return "path is empty: \(example)"
        }
        if path.utf8.count > maxBytes {
            return "path is too long: \(maxBytes) bytes at most"
        }
        if path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) {
            return "path has a control character"
        }
        if path.contains("://") {
            return "URLs are not accepted: save the file on this VM and pass its path, \(example)"
        }
        if path.hasPrefix("/") || path.hasPrefix("~") {
            return "path must be relative to the VM's file root, without a leading / or ~: \(example)"
        }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        if segments.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) {
            return "path must not have empty, . or .. segments: \(example)"
        }
        let ext = (path as NSString).pathExtension.lowercased()
        if !extensions.contains(ext) {
            return "the file name must end in .\(extensions.joined(separator: ", ."))"
        }
        return nil
    }

    static func requestPath(_ path: String) -> String {
        let unreserved = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/")
        return "/fs/raw/" + (path.addingPercentEncoding(withAllowedCharacters: unreserved) ?? path)
    }
}

/// Marks a download as no longer wanted; read from the download's thread.
final class MediaLoad {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

/// Reads a whole VM file in Range requests, because one link response is capped at 1 MiB.
enum VmAudioDownload {
    static let maxBytes = 20 * 1024 * 1024
    static let chunkBytes = 512 * 1024

    /// Header names in `headers` are lowercase.
    struct Reply {
        let status: Int32
        let headers: [String: String]
        let body: Data
    }

    typealias RangeRequest = (_ requestPath: String, _ range: String) throws -> Reply

    static func run(path: String, load: MediaLoad, request: RangeRequest) throws -> Data {
        let requestPath = VmAudioPath.requestPath(path)
        var data = Data()
        var total: Int?
        var etag: String?

        while !load.isCancelled {
            let first = data.count
            let reply: Reply
            do {
                reply = try request(requestPath, "bytes=\(first)-\(first + chunkBytes - 1)")
            } catch {
                throw MediaFailure(message: "download_failed: \(error)")
            }

            switch reply.status {
            case 200 where first == 0:
                guard reply.body.count <= maxBytes else { throw tooLarge }
                return reply.body
            case 206:
                break
            case 404:
                throw MediaFailure(message: "not_found: no such file on this VM, check the path")
            case 416 where total == nil:
                return data
            default:
                throw MediaFailure(message: "download_failed: the VM answered HTTP \(reply.status)")
            }

            if let tag = reply.headers["etag"] {
                if let known = etag, known != tag { throw changed }
                etag = tag
            }
            if let range = reply.headers["content-range"].flatMap(parseContentRange) {
                guard range.first == first, total == nil || total == range.total else { throw changed }
                total = range.total
            }
            guard (total ?? 0) <= maxBytes, first + reply.body.count <= maxBytes else { throw tooLarge }
            data.append(reply.body)

            if let total = total {
                if data.count >= total { return data }
                guard !reply.body.isEmpty else {
                    throw MediaFailure(message: "download_failed: the VM sent an empty part")
                }
            } else if reply.body.count < chunkBytes {
                return data
            }
        }
        throw MediaFailure(message: "cancelled")
    }

    private static let tooLarge = MediaFailure(message: "too_large: the file is over \(maxBytes / 1024 / 1024) MB")
    private static let changed = MediaFailure(message: "download_failed: the file changed during the download, try again")

    private static func parseContentRange(_ value: String) -> (first: Int, total: Int)? {
        guard value.hasPrefix("bytes ") else { return nil }
        let parts = value.dropFirst("bytes ".count).split(separator: "/")
        guard parts.count == 2, let total = Int(parts[1]),
              let first = parts[0].split(separator: "-").first.flatMap({ Int($0) }) else {
            return nil
        }
        return (first, total)
    }
}

/// Plays one audio file from the Muse VM and yields to voice calls.
///
/// Main-thread only, except the methods documented otherwise. It never touches AVAudioSession:
/// the category the microphone needs is owned by `MuseAudioEngine`.
final class MediaPlaybackController: NSObject, AVAudioPlayerDelegate {
    typealias FetchFile = (_ path: String, _ load: MediaLoad) throws -> Data

    static let defaultVolume = 100

    /// Called on a background thread; blocks until the file is read.
    var fetchFile: FetchFile = { _, _ in throw MediaFailure(message: "download_failed: the link is not ready") }
    var onChange: ((MediaSnapshot) -> Void)?

    private var load: MediaLoad?
    private var player: AVAudioPlayer?
    private var failure: String?
    private var finished = false
    private var wantsPlay = false
    private var pauseReason = MediaPauseReason.user
    private var inCall = false
    private var pausedByCall = false
    private var volume = MediaPlaybackController.defaultVolume

    var snapshot: MediaSnapshot {
        let (state, reason) = currentState()
        let duration = player?.duration
        return MediaSnapshot(
            state: state,
            positionS: state == .ended ? (duration ?? 0) : (player?.currentTime ?? 0),
            durationS: duration,
            volume: volume,
            pauseReason: reason,
            error: failure
        )
    }

    // MARK: Commands

    func perform(_ command: String, params: [String: Any]) -> [String: Any] {
        dispatchPrecondition(condition: .onQueue(.main))
        switch command {
        case "media.play":
            if let problem = play(params) {
                return ["ok": false, "error": problem]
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

    /// Returns why the request was refused; a refused request changes nothing.
    private func play(_ params: [String: Any]) -> String? {
        let given = params.filter { !($0.value is NSNull) }

        var newVolume = volume
        if let value = given["volume"] {
            guard let parsed = Self.parseVolume(value) else {
                return "invalid_volume: volume must be an integer from 0 to 100"
            }
            newVolume = parsed
        }

        if let value = given["path"] {
            guard let path = value as? String else {
                return "invalid_path: path must be a string"
            }
            if let problem = VmAudioPath.problem(path) {
                return "invalid_path: \(problem)"
            }
            volume = newVolume
            startLoading(path)
            return nil
        }

        // Without this, a request naming its source some other way (url, file_id) would resume the old sound.
        if let unknown = given.keys.filter({ $0 != "volume" }).sorted().first {
            return "invalid_params: \(unknown) is not supported, media.play takes only path and volume"
        }
        if given["volume"] != nil {
            volume = newVolume
            player?.volume = Float(volume) / 100
            onChange?(snapshot)
            return nil
        }
        guard load != nil, failure == nil else {
            return "nothing_to_resume: give the path of an audio file on this VM, e.g. workspace/song.mp3"
        }
        if finished {
            finished = false
            player?.currentTime = 0
        }
        wantsPlay = true
        pausedByCall = false
        reconcile()
        return nil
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
            self.pausedByCall = self.wantsPlay && self.player != nil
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
            guard self.wantsPlay, !self.inCall, self.player != nil else { return }
            self.wantsPlay = false
            self.pauseReason = .interruption
            self.reconcile()
        }
    }

    // MARK: Loading and playing

    private func startLoading(_ path: String) {
        discard()
        let load = MediaLoad()
        self.load = load
        wantsPlay = true
        onChange?(snapshot)

        let fetchFile = self.fetchFile
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try fetchFile(path, load) }
            DispatchQueue.main.async {
                self?.finishLoading(load, result)
            }
        }
    }

    private func finishLoading(_ load: MediaLoad, _ result: Result<Data, Error>) {
        guard load === self.load else { return }
        switch result {
        case .success(let data):
            do {
                let player = try AVAudioPlayer(data: data)
                player.delegate = self
                self.player = player
                reconcile()
            } catch {
                fail("unsupported_format: the iPad cannot play this file")
            }
        case .failure(let error):
            fail((error as? MediaFailure)?.message ?? "download_failed: \(error)")
        }
    }

    private func reconcile() {
        if let player = player {
            player.volume = Float(volume) / 100
            if wantsPlay && !inCall {
                if !player.isPlaying && !player.play() {
                    fail("playback_failed: the iPad could not start the sound")
                    return
                }
            } else {
                player.pause()
            }
        }
        onChange?(snapshot)
    }

    private func fail(_ message: String) {
        failure = message
        wantsPlay = false
        releasePlayer()
        onChange?(snapshot)
    }

    private func discard() {
        load?.cancel()
        load = nil
        releasePlayer()
        failure = nil
        finished = false
        wantsPlay = false
        pausedByCall = false
    }

    private func releasePlayer() {
        player?.delegate = nil
        player?.stop()
        player = nil
    }

    private func currentState() -> (MediaPlaybackState, MediaPauseReason?) {
        if failure != nil { return (.failed, nil) }
        if load == nil { return (.idle, nil) }
        if finished { return (.ended, nil) }
        if !wantsPlay { return (.paused, pauseReason) }
        if inCall { return pausedByCall ? (.paused, .call) : (.waitingCall, nil) }
        guard let player = player else { return (.loading, nil) }
        // The system can silence the player without a notification reaching here.
        return player.isPlaying ? (.playing, nil) : (.paused, .interruption)
    }

    private static func parseVolume(_ value: Any) -> Int? {
        // A JSON true bridges to 1.
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard (0...100).contains(double) else { return nil }
        return Int(double.rounded())
    }

    // MARK: AVAudioPlayerDelegate

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async {
            guard player === self.player else { return }
            if flag {
                self.finished = true
                self.wantsPlay = false
                self.onChange?(self.snapshot)
            } else {
                self.fail("playback_failed: the file could not be decoded")
            }
        }
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        DispatchQueue.main.async {
            guard player === self.player else { return }
            self.fail("playback_failed: the file could not be decoded")
        }
    }
}
