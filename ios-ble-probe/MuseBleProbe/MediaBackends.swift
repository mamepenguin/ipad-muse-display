import AVFoundation
import Foundation

enum MediaBackendStatus {
    /// Not ready yet, or waiting for more data.
    case loading
    case playing
    case paused
}

enum MediaBackendEvent {
    case changed
    case ended
    case failed(String)
    /// The player's own controls were used, or the system stopped the player.
    case pausedOutside
    case playedOutside
}

/// Something that can play one item. Main-thread only.
protocol MediaBackend: AnyObject {
    var onEvent: ((MediaBackendEvent) -> Void)? { get set }
    var status: MediaBackendStatus { get }
    var position: Double { get }
    var duration: Double? { get }
    /// Whether the player reports a system pause itself, as `pausedOutside`.
    var reportsInterruptions: Bool { get }

    /// 0 to 100.
    func setVolume(_ volume: Int)
    /// Returns false when the sound cannot start. Harmless when already playing.
    func play() -> Bool
    func pause()
    func rewind()
    func close()
}

final class AudioFileBackend: NSObject, MediaBackend, AVAudioPlayerDelegate {
    var onEvent: ((MediaBackendEvent) -> Void)?
    let reportsInterruptions = false
    private let player: AVAudioPlayer

    init(data: Data) throws {
        do {
            player = try AVAudioPlayer(data: data)
        } catch {
            throw MediaFailure(message: "unsupported_format: the iPad cannot play this file")
        }
        super.init()
        player.delegate = self
    }

    var status: MediaBackendStatus { return player.isPlaying ? .playing : .paused }
    var position: Double { return player.currentTime }
    var duration: Double? { return player.duration }

    func setVolume(_ volume: Int) {
        player.volume = Float(volume) / 100
    }

    func play() -> Bool {
        return player.isPlaying || player.play()
    }

    func pause() {
        player.pause()
    }

    func rewind() {
        player.currentTime = 0
    }

    func close() {
        onEvent = nil
        player.delegate = nil
        player.stop()
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async {
            self.onEvent?(flag ? .ended : .failed("playback_failed: the file could not be decoded"))
        }
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        DispatchQueue.main.async {
            self.onEvent?(.failed("playback_failed: the file could not be decoded"))
        }
    }
}

/// Plays a video file from disk or from Litloft. The screen shows `player` in an AVPlayerLayer.
final class VideoBackend: MediaBackend {
    var onEvent: ((MediaBackendEvent) -> Void)?
    let reportsInterruptions = false
    let player: AVPlayer
    private let item: AVPlayerItem
    private let file: TemporaryMediaFile?
    private var valueObservers: [NSKeyValueObservation] = []
    private var notificationObservers: [NSObjectProtocol] = []

    init(url: URL, file: TemporaryMediaFile? = nil) {
        self.file = file
        item = AVPlayerItem(url: url)
        player = AVPlayer(playerItem: item)

        valueObservers = [
            item.observe(\.status) { [weak self] _, _ in
                DispatchQueue.main.async { self?.itemStatusChanged() }
            },
            player.observe(\.timeControlStatus) { [weak self] _, _ in
                DispatchQueue.main.async { self?.onEvent?(.changed) }
            },
        ]
        let center = NotificationCenter.default
        notificationObservers = [
            center.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
                self?.onEvent?(.ended)
            },
            center.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] note in
                let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
                self?.onEvent?(.failed(Self.describe(error)))
            },
        ]
    }

    deinit {
        notificationObservers.forEach(NotificationCenter.default.removeObserver)
    }

    var status: MediaBackendStatus {
        guard item.status == .readyToPlay else { return .loading }
        switch player.timeControlStatus {
        case .playing: return .playing
        case .waitingToPlayAtSpecifiedRate: return .loading
        default: return .paused
        }
    }

    var position: Double {
        let seconds = player.currentTime().seconds
        return seconds.isFinite ? max(0, seconds) : 0
    }

    var duration: Double? {
        let seconds = item.duration.seconds
        return seconds.isFinite ? seconds : nil
    }

    func setVolume(_ volume: Int) {
        player.volume = Float(volume) / 100
    }

    func play() -> Bool {
        player.play()
        return true
    }

    func pause() {
        player.pause()
    }

    func rewind() {
        player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func close() {
        onEvent = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    private func itemStatusChanged() {
        switch item.status {
        case .failed:
            onEvent?(.failed(Self.describe(item.error)))
        case .readyToPlay:
            // An undecodable picture does not fail the item: the sound would play over a black screen.
            if item.asset.tracks(withMediaType: .video).contains(where: { !$0.isDecodable }) {
                onEvent?(.failed("unsupported_format: the iPad cannot decode this video"))
            } else {
                onEvent?(.changed)
            }
        default:
            break
        }
    }

    private static func describe(_ error: Error?) -> String {
        guard let error = error as NSError? else { return "playback_failed: unknown error" }
        if error.domain == AVFoundationErrorDomain,
           [AVError.fileFormatNotRecognized, .decoderNotFound, .decodeFailed].contains(AVError.Code(rawValue: error.code)) {
            return "unsupported_format: the iPad cannot play this video (\(error.code))"
        }
        let cause = error.userInfo[NSUnderlyingErrorKey] as? NSError
        return "playback_failed: \(error.domain) \(error.code)" + (cause.map { ", \($0.domain) \($0.code)" } ?? "")
    }
}

/// Tells commands apart from taps on a player that has its own controls and reports back late.
///
/// A report that contradicts the last command is only a tap once the player has obeyed that command;
/// before that it is an older command still taking effect.
struct RemotePlayerIntent {
    enum Wish {
        case play
        case pause
    }

    enum Report {
        case expected
        case outdated
        case tapped
    }

    private(set) var wish = Wish.pause
    private var obeyed = true

    mutating func command(_ next: Wish) {
        guard next != wish else { return }
        wish = next
        obeyed = false
    }

    mutating func report(_ actual: Wish) -> Report {
        if actual == wish {
            obeyed = true
            return .expected
        }
        guard obeyed else { return .outdated }
        wish = actual
        return .tapped
    }
}
