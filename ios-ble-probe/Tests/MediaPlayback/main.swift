import AVFoundation
import Foundation

let mediaDirectory = URL(fileURLWithPath: CommandLine.arguments[1])
var checks = 0
var failures = 0

func check(_ ok: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
    checks += 1
    if !ok {
        failures += 1
        print("FAIL \(name) \(detail())")
    }
}

func spin(_ seconds: Double) {
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
}

// MARK: Path

func testPaths() {
    let accepted = [
        "workspace/song.mp3", "a.wav", "workspace/日本語 の曲#1.M4A", "a/b/c.aiff", "x/50%.mp3", "a..b/c.mp3", "clip.mp4", "a/b.MOV", "c.m4v",
    ]
    for path in accepted {
        check(VmMediaPath.problem(path) == nil, "accepts \(path)", VmMediaPath.problem(path) ?? "")
    }

    let refused = [
        "", "/workspace/a.mp3", "~/a.mp3",
        "http://192.168.0.1/a.mp3", "https://example.com/a.mp3", "file:///a.mp3",
        "../a.mp3", "a/../b.mp3", "a//b.mp3", "./a.mp3", "a/",
        "workspace", "a.txt", "a.webm", "a.mkv", "a.loft", "a.mp3\n", "a\u{0}.mp3",
        String(repeating: "a", count: 252) + ".mp3",
    ]
    for path in refused {
        check(VmMediaPath.problem(path) != nil, "refuses \(path.prefix(30).debugDescription)")
    }

    let plain = VmMediaPath.requestPath("workspace/song.mp3")
    check(plain == "/fs/raw/workspace/song.mp3", "plain request path", plain)
    let escaped = VmMediaPath.requestPath("w/あ b#?%.mp3")
    check(escaped == "/fs/raw/w/%E3%81%82%20b%23%3F%25.mp3", "escaped request path", escaped)
}

func testSources() {
    func parse(_ params: [String: Any]) -> (source: MediaSource?, error: String) {
        do {
            return (try MediaSource.parse(params), "")
        } catch {
            return (nil, (error as? MediaFailure)?.message ?? "\(error)")
        }
    }
    check(parse(["path": "a/b.mp3"]).source == .vmAudio(path: "a/b.mp3"), "audio path")
    check(parse(["path": "a/b.MP4"]).source == .vmVideo(path: "a/b.MP4"), "video path")
    check(parse(["file_id": "aB3dE6gHTnbz"]).source == .litloft(fileID: "aB3dE6gHTnbz"), "file_id")
    check(parse(["youtube_id": "a-_4567890Z"]).source == .youTube(videoID: "a-_4567890Z"), "youtube_id")
    check(parse([:]).source == nil && parse([:]).error == "", "no source")

    for pair in [["path", "file_id"], ["path", "youtube_id"], ["file_id", "youtube_id"]] {
        let valid = ["path": "a.mp3", "file_id": "aB3dE6gHTnbz", "youtube_id": "a-_4567890Z"]
        let params = valid.filter { pair.contains($0.key) }
        check(parse(params).error.hasPrefix("invalid_params"), "refuses \(pair.joined(separator: " with "))")
    }
    for id in ["", "aB3dE6gHTnb", "aB3dE6gHTnbzz", "../../admin1", "aB3dE6gH/nbz", "aB3dE6gH?nbz", "aB3dE6gHTnbあ"] {
        check(parse(["file_id": id]).error.hasPrefix("invalid_file_id"), "refuses file_id \(id.debugDescription)")
    }
    for id in ["", "a-_4567890", "a-_4567890ZZ", "https://youtu.be/a-_4567890Z", "a-_456789'Z", "a-_45678&=Z"] {
        check(parse(["youtube_id": id]).error.hasPrefix("invalid_youtube_id"), "refuses youtube_id \(id.debugDescription)")
    }
    check(parse(["file_id": 3]).error.hasPrefix("invalid_file_id"), "file_id is not a string")
}

// MARK: Litloft

func testLitloft() {
    var asked: [String] = []
    func resolve(_ status: Int, _ file: [String: Any], link: [String: Any] = [:]) -> (item: LitloftVideo.Item?, error: String) {
        do {
            let item = try LitloftVideo.resolve(fileID: "aB3dE6gHTnbz") { url in
                asked.append(url.absoluteString)
                let isLink = url.lastPathComponent == "stream"
                return (status, try JSONSerialization.data(withJSONObject: isLink ? link : file))
            }
            return (item, "")
        } catch {
            return (nil, (error as? MediaFailure)?.message ?? "\(error)")
        }
    }
    let video: [String: Any] = ["drive": "main", "mime_type": "video/mp4", "missing_since": NSNull()]
    func changed(_ key: String, _ value: Any) -> [String: Any] {
        return video.merging([key: value]) { $1 }
    }

    let found = resolve(200, video)
    check(found.item == .video(URL(string: "http://mac-mini.local:8000/api/files/aB3dE6gHTnbz/stream")!), "stream URL", "\(found)")
    check(asked == ["http://mac-mini.local:8000/api/files/aB3dE6gHTnbz"], "asks for the file first", "\(asked)")
    check(resolve(200, changed("drive", "videos")).error.hasPrefix("not_found"), "refuses another drive")
    check(resolve(200, ["mime_type": "video/mp4"]).error.hasPrefix("not_found"), "refuses an unknown drive")
    check(resolve(200, changed("missing_since", "2026-01-01")).error.hasPrefix("not_found"), "missing file")
    check(resolve(404, [:]).error.hasPrefix("not_found"), "Litloft 404")
    check(resolve(500, [:]).error.hasPrefix("litloft_failed"), "Litloft 500")

    let loft = changed("mime_type", LitloftVideo.linkType)
    for url in [
        "https://www.youtube.com/watch?v=a-_4567890Z",
        "https://www.youtube.com/watch?v=a-_4567890Z&t=118s",
        "https://youtu.be/a-_4567890Z?si=9m2cxAAAAAAAAAAA",
    ] {
        let linked = resolve(200, loft, link: ["provider": "youtube", "url": url])
        check(linked.item == .youTube(videoID: "a-_4567890Z"), "links to \(url)", "\(linked)")
    }
    for link in [
        ["provider": "x", "url": "https://x.com/a/status/1?v=a-_4567890Z"],
        ["provider": "youtube", "url": "https://www.youtube.com/@channel"],
        ["provider": "youtube", "url": "https://www.youtube.com/watch?v=a-_456789'Z"],
        [:],
    ] {
        check(resolve(200, loft, link: link).error.hasPrefix("unsupported_link"), "refuses link \(link)")
    }
    asked = []
    let foreign = loft.merging(["drive": "videos"]) { $1 }
    check(resolve(200, foreign, link: ["provider": "youtube", "url": "https://youtu.be/a-_4567890Z"]).error.hasPrefix("not_found"), "a .loft on another drive")
    check(asked.count == 1, "does not read a link on another drive", "\(asked)")
    check(resolve(200, changed("mime_type", "video/webm")).error.hasPrefix("unsupported_format"), "webm")

    do {
        _ = try LitloftVideo.resolve(fileID: "aB3dE6gHTnbz") { _ in throw URLError(.cannotFindHost) }
        check(false, "unreachable Litloft throws")
    } catch {
        let message = (error as? MediaFailure)?.message ?? ""
        check(message.hasPrefix("litloft_unreachable") && message.contains("-1003"), "unreachable Litloft", message)
    }
}

// MARK: Download

let chunk = VmMediaDownload.chunkBytes
let downloadLimit = 4 * chunk

func firstByte(_ range: String) -> Int {
    return Int(range.dropFirst("bytes=".count).split(separator: "-")[0])!
}

func reply(_ status: Int32, _ headers: [String: String] = [:], _ body: Data = Data()) -> VmMediaDownload.Reply {
    return VmMediaDownload.Reply(status: status, headers: headers, body: body)
}

func rangeServer(
    _ file: Data,
    sendsContentRange: Bool = true,
    partLimit: Int = chunk,
    claimedTotal: Int? = nil,
    etag: ((_ requestNumber: Int) -> String)? = nil
) -> VmMediaDownload.RangeRequest {
    var requests = 0
    return { _, range in
        let first = firstByte(range)
        guard first < file.count else { return reply(416) }
        let end = min(first + min(partLimit, chunk), file.count)
        var headers: [String: String] = [:]
        if sendsContentRange {
            headers["content-range"] = "bytes \(first)-\(end - 1)/\(claimedTotal ?? file.count)"
        }
        headers["etag"] = etag?(requests)
        requests += 1
        return reply(206, headers, file.subdata(in: first..<end))
    }
}

func download(
    load: MediaLoad = MediaLoad(),
    _ request: VmMediaDownload.RangeRequest
) -> (data: Data?, error: String) {
    do {
        var data = Data()
        try VmMediaDownload.run(path: "a.mp3", maxBytes: downloadLimit, load: load, request: request) { data.append($0) }
        return (data, "")
    } catch {
        return (nil, (error as? MediaFailure)?.message ?? "\(error)")
    }
}

func testDownloads() {
    for size in [1, 270_000, chunk - 1, chunk, chunk + 1, 2 * chunk, 2 * chunk + 77] {
        let file = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) })
        check(download(rangeServer(file)).data == file, "ranges, \(size) bytes")
        check(download(rangeServer(file, sendsContentRange: false)).data == file, "no Content-Range, \(size) bytes")
        check(download(rangeServer(file, partLimit: 100_000)).data == file, "short parts, \(size) bytes")
        check(download { _, _ in reply(200, [:], file) }.data == file, "whole file in a 200, \(size) bytes")
    }

    let large = Data(count: 3 * chunk)
    let part = Data(count: chunk)
    check(download(rangeServer(large, etag: { "v\($0)" })).error.contains("changed"), "ETag changes midway")
    check(download { _, _ in
        reply(206, ["content-range": "bytes 0-\(chunk - 1)/\(large.count)"], part)
    }.data == nil, "the same part sent again")
    var grown = large.count
    check(download { _, range in
        grown += 1
        let first = firstByte(range)
        return reply(206, ["content-range": "bytes \(first)-\(first + chunk - 1)/\(grown)"], part)
    }.data == nil, "total changes midway")

    check(download(rangeServer(large, claimedTotal: downloadLimit + 1)).error.hasPrefix("too_large"), "over the size limit")
    let unannounced = Data(count: downloadLimit + 1)
    check(download(rangeServer(unannounced, sendsContentRange: false)).error.hasPrefix("too_large"), "over the limit without a total")
    check(download { _, _ in reply(404) }.error.hasPrefix("not_found"), "404")
    check(download { _, _ in reply(403) }.error.contains("403"), "403")
    check(download { _, _ in throw MediaFailure(message: "x") }.error.hasPrefix("download_failed"), "link error")

    let cancelled = MediaLoad()
    cancelled.cancel()
    check(download(load: cancelled, rangeServer(large)).data == nil, "cancelled")
}

func testTemporaryFile() {
    var file = try? TemporaryMediaFile(fileExtension: "mp4")
    let url = file!.url
    let parts = [Data(count: 300_000), Data([1, 2, 3]), Data()]
    for part in parts { try? file!.append(part) }
    file!.finish()
    check((try? Data(contentsOf: url)) == parts.reduce(Data(), +), "temporary file holds every part")
    file = nil
    check(!FileManager.default.fileExists(atPath: url.path), "temporary file goes with its owner")
}

// MARK: Player with its own controls

func testIntent() {
    var quick = RemotePlayerIntent()
    quick.command(.play)
    quick.command(.pause)
    check(quick.report(.play) == .outdated, "a late start is not a tap")
    check(quick.report(.pause) == .expected, "the pause arrives")
    check(quick.report(.play) == .tapped && quick.wish == .play, "then a start is a tap")

    var call = RemotePlayerIntent()
    call.command(.play)
    _ = call.report(.play)
    call.command(.pause)
    call.command(.play)
    check(call.report(.pause) == .outdated, "a pause from a call that ended is not a tap")
    check(call.report(.play) == .expected, "the resume arrives")
    check(call.report(.pause) == .tapped, "then a pause is a tap")
}

/// Stands in for the YouTube player, which needs iOS and the network.
final class FakeYouTube: MediaBackend {
    var onEvent: ((MediaBackendEvent) -> Void)?
    let reportsInterruptions = true
    var status = MediaBackendStatus.loading
    var position = 0.0
    var duration: Double?
    var commands: [String] = []

    func setVolume(_ volume: Int) { commands.append("volume \(volume)") }
    func play() -> Bool { commands.append("play"); return true }
    func pause() { commands.append("pause") }
    func rewind() { commands.append("rewind") }
    func close() { commands.append("close") }

    func become(_ status: MediaBackendStatus, at position: Double = 0, _ event: MediaBackendEvent = .changed) {
        self.status = status
        self.position = position
        onEvent?(event)
    }
}

func testYouTube() {
    let player = Player()
    var fake = FakeYouTube()
    var opened: [String] = []
    player.media.makeYouTube = { opened.append($0); fake = FakeYouTube(); return fake }
    let video = ["youtube_id": "a-_4567890Z"]

    check(player.send("play", ["youtube_id": "a-_4567890Z", "volume": 40]).hasPrefix("invalid_volume"), "YouTube at 40")
    player.isNow("idle", "a refused YouTube request changes nothing")
    player.send("play", ["volume": 40])
    player.send("play", video)
    check(opened == ["a-_4567890Z"], "opens the video")
    check(player.volume == 100, "reports the volume YouTube really has", "\(player.volume)")
    check(player.status["source"] as? String == "youtube", "source")
    player.isNow("loading", "YouTube loads")
    fake.become(.playing)
    player.isNow("playing", "YouTube plays")
    check(player.media.snapshot.showsVideo, "YouTube is on the screen")
    check(player.send("play", ["volume": 50]).hasPrefix("invalid_volume"), "YouTube volume change")
    check(player.send("play", ["volume": 0]) == "" && player.volume == 0, "YouTube mute")

    player.media.interruptionBegan()
    player.stays("playing", "its own interruption does not pause YouTube")
    fake.become(.paused, at: 3, .pausedOutside)
    player.isNow("paused:interruption", "a pause right after an interruption")
    fake.become(.playing, at: 3, .playedOutside)
    player.isNow("playing", "play from its own controls")

    player.startCall()
    player.isNow("paused:call", "a call pauses YouTube")
    check(!player.media.snapshot.showsVideo, "a call takes the screen")
    check(fake.commands.last == "pause", "YouTube is told to pause", "\(fake.commands)")
    fake.become(.playing, at: 3, .playedOutside)
    check(fake.commands.last == "pause", "YouTube cannot start in a call", "\(fake.commands)")
    player.endCall()
    spin(0.1)
    check(fake.commands.last == "play", "YouTube resumes after the call", "\(fake.commands)")

    fake.become(.playing, at: 60, .ended)
    player.isNow("ended", "YouTube ends")
    check(!player.media.snapshot.showsVideo, "an ended video leaves the screen")
    let old = fake
    player.startCall()
    player.send("play", video)
    player.isNow("waiting_call", "YouTube asked for in a call waits")
    check(old.commands.last == "close", "the old player is closed")
    check(!fake.commands.contains("play"), "nothing loads in the call", "\(fake.commands)")
    old.onEvent?(.failed("late"))
    player.isNow("waiting_call", "a closed player is ignored")
    player.endCall()
    spin(0.1)
    check(fake.commands.last == "play", "YouTube starts after the call")
    fake.onEvent?(.failed("youtube_not_embeddable: x"))
    player.isNow("failed", "YouTube fails")
    check(player.status["error"] as? String == "youtube_not_embeddable: x", "YouTube error text")
}

func testLoftLink() {
    let player = Player()
    let fake = FakeYouTube()
    var opened: [String] = []
    player.media.makeYouTube = { opened.append($0); return fake }
    player.media.litloftGet = { url in
        let body = url.lastPathComponent == "stream"
            ? #"{"provider": "youtube", "url": "https://www.youtube.com/watch?v=a-_4567890Z"}"#
            : #"{"drive": "main", "mime_type": "\#(LitloftVideo.linkType)", "missing_since": null}"#
        return (200, Data(body.utf8))
    }
    player.startCall()
    player.send("play", ["file_id": "aB3dE6gHTnbz"])
    check(player.status["source"] as? String == "litloft", "a file_id starts as Litloft")
    player.stays("waiting_call", "a .loft asked for in a call waits")
    check(opened == ["a-_4567890Z"], "a .loft opens its YouTube video", "\(opened)")
    check(player.status["source"] as? String == "youtube", "a .loft becomes YouTube")
    check(!fake.commands.contains("play"), "a .loft does not start in the call", "\(fake.commands)")
    player.endCall()
    spin(0.1)
    check(fake.commands.last == "play", "a .loft starts after the call")
    fake.become(.playing)
    check(player.send("play", ["volume": 50]).hasPrefix("invalid_volume"), "a .loft has YouTube's volume limits")
}

// MARK: Playback

final class Player {
    let media = MediaPlaybackController()

    init(fetchDelay: Double = 0) {
        media.fetchFile = { path, _, _, write in
            Thread.sleep(forTimeInterval: fetchDelay)
            let name = (path as NSString).lastPathComponent
            if name == "missing.mp3" { throw MediaFailure(message: "not_found: x") }
            if name.hasPrefix("junk.") { return try write(Data("not audio".utf8)) }
            try write(try Data(contentsOf: mediaDirectory.appendingPathComponent(name)))
        }
    }

    static func playing() -> Player {
        let player = Player()
        player.play("long.mp3")
        player.reaches("playing", "setup")
        return player
    }

    var status: [String: Any] { return media.perform("media.status", params: [:])["payload"] as! [String: Any] }
    var position: Double { return status["position_s"] as! Double }
    var volume: Int { return status["volume"] as! Int }

    /// `state`, or `state:pause_reason` when there is a reason.
    var state: String {
        let status = self.status
        let reason = (status["pause_reason"] as? String).map { ":\($0)" } ?? ""
        return (status["state"] as! String) + reason
    }

    /// Returns the error, or "" when the command was accepted.
    @discardableResult
    func send(_ command: String, _ params: [String: Any] = [:]) -> String {
        let result = media.perform("media.\(command)", params: params)
        return (result["ok"] as! Bool) ? "" : (result["error"] as! String)
    }

    func play(_ name: String) {
        send("play", ["path": "workspace/\(name)"])
    }

    func startCall() {
        media.callWillStart()
        spin(0.1)
    }

    func endCall() {
        media.callDidEnd()
    }

    func isNow(_ expected: String, _ name: String) {
        let actual = state
        check(actual == expected, name, "got \(actual), want \(expected)")
    }

    func reaches(_ expected: String, _ name: String) {
        let deadline = Date().addingTimeInterval(4)
        while state != expected && Date() < deadline { spin(0.02) }
        isNow(expected, name)
    }

    func stays(_ expected: String, _ name: String) {
        spin(0.3)
        isNow(expected, name)
    }
}

func testRequests() {
    let player = Player(fetchDelay: 0.3)
    player.isNow("idle", "initial state")
    check(player.volume == 100, "initial volume", "\(player.volume)")
    let fields: Set = ["state", "source", "position_s", "duration_s", "volume", "pause_reason", "error"]
    check(Set(player.status.keys) == fields, "status fields", "\(player.status.keys)")
    check(JSONSerialization.isValidJSONObject(player.status), "status is JSON")

    check(player.send("play").hasPrefix("nothing_to_resume"), "resume with nothing loaded")
    check(player.send("play", ["url": "http://example.com/a.mp3"]).hasPrefix("invalid_params"), "url")
    check(player.send("play", ["path": 3]).hasPrefix("invalid_path"), "path is not a string")
    for volume: Any in [-1, 101, true, "50"] {
        let error = player.send("play", ["path": "a.mp3", "volume": volume])
        check(error.hasPrefix("invalid_volume"), "volume \(volume)", error)
    }
    player.isNow("idle", "refused requests change nothing")

    player.play("long.mp3")
    player.isNow("loading", "play answers before the download ends")
    check(player.status["duration_s"] is NSNull, "duration unknown while loading")
    player.reaches("playing", "plays once loaded")
    check((player.status["duration_s"] as? Double ?? 0) > 79, "duration")
    check(player.send("play", ["url": "http://example.com/a.mp3"]) != "", "url while playing")
    player.isNow("playing", "a refused request leaves the sound alone")
}

func testPauseAndVolume() {
    let player = Player.playing()
    player.send("pause")
    player.isNow("paused:user", "pause")
    let held = player.position
    player.send("play", ["volume": 45])
    player.stays("paused:user", "volume alone leaves a pause")
    check(player.position == held, "position holds while paused")
    player.send("play", ["path": NSNull()])
    player.reaches("playing", "resume")
    check(player.position >= held, "resumes in place")
    check(player.volume == 45, "volume is kept")
    player.send("play", ["volume": 44])
    player.isNow("playing", "volume alone keeps playing")
    player.send("stop")
    player.isNow("idle", "stop")
    check(player.send("play", ["volume": 20]) == "" && player.volume == 20, "volume while idle")
    player.stays("idle", "volume while idle plays nothing")
}

func testCallWhilePlaying() {
    let player = Player.playing()
    player.startCall()
    player.isNow("paused:call", "a call pauses")
    let held = player.position
    player.send("play", ["volume": 45])
    player.stays("paused:call", "volume alone in a call")
    check(player.position == held, "silent in a call")
    player.endCall()
    player.reaches("playing", "resumes after the call")
    check(player.position >= held && player.position < held + 1.5, "resumes where the call began")

    player.media.callWillStart()
    player.media.callDidEnd()
    player.startCall()
    player.isNow("paused:call", "back-to-back calls")
    player.send("pause")
    player.send("play", ["volume": 46])
    player.isNow("paused:user", "pause in a call")
    player.endCall()
    player.stays("paused:user", "pause in a call cancels the resume")

    player.startCall()
    player.endCall()
    player.stays("paused:user", "a pause from before the call survives it")

    player.send("play")
    player.reaches("playing", "resume before the last call")
    player.startCall()
    player.send("stop")
    player.endCall()
    player.stays("idle", "stop in a call cancels the resume")
}

func testPlayDuringCall() {
    let player = Player()
    player.startCall()
    player.play("long.mp3")
    player.isNow("waiting_call", "play in a call waits")
    player.stays("waiting_call", "still waits once loaded")
    check(player.position == 0, "silent while waiting")
    player.endCall()
    player.reaches("playing", "starts after the call")

    player.startCall()
    player.send("play")
    player.isNow("waiting_call", "resume in a call waits")
    player.endCall()
    player.reaches("playing", "resume in a call plays after it")

    player.startCall()
    player.play("long.mp3")
    player.send("pause")
    player.endCall()
    player.stays("paused:user", "pause cancels the wait")
    check(player.position == 0, "a cancelled wait never sounds")
    player.send("play")
    player.reaches("playing", "resume after a cancelled wait")
}

func testDownloadRaces() {
    let player = Player(fetchDelay: 0.3)
    player.play("long.mp3")
    player.startCall()
    player.isNow("waiting_call", "a call begins while loading")
    spin(0.4)
    player.endCall()
    player.reaches("playing", "the download ended in the call")

    player.play("long.mp3")
    player.send("stop")
    spin(0.3)
    player.stays("idle", "a download that ends after stop is dropped")

    player.play("missing.mp3")
    player.play("long.mp3")
    player.reaches("playing", "the newer request plays")
    player.stays("playing", "the failure of a replaced request is ignored")
}

func testInterruption() {
    let player = Player.playing()
    player.media.interruptionBegan()
    player.reaches("paused:interruption", "an interruption pauses")
    player.startCall()
    player.endCall()
    player.stays("paused:interruption", "a call does not resume an interrupted sound")
}

func testFailures() {
    let player = Player()
    for name in ["missing.mp3", "junk.mp3", "junk.mp4"] {
        player.play(name)
        player.reaches("failed", name)
        check(player.status["error"] is String, "error text for \(name)")
        check(player.send("play").hasPrefix("nothing_to_resume"), "resume after \(name)")
    }
}

func testFormatsAndEnd() {
    let player = Player()
    var stoppable: [Bool] = []
    player.media.onChange = { stoppable.append($0.isStoppable) }
    for ext in VmMediaPath.audioExtensions + VmMediaPath.videoExtensions {
        player.play("short.\(ext)")
        player.reaches("playing", "plays \(ext)")
    }
    player.reaches("ended", "reaches the end")
    check(stoppable.first == true && stoppable.last == false, "the stop button follows", "\(stoppable)")
    player.send("pause")
    player.isNow("ended", "pause after the end")
    player.send("play", ["volume": 40])
    player.stays("ended", "volume alone after the end")
    player.send("play")
    player.reaches("playing", "replay")
    check(player.position < 1, "replays from the start", "\(player.position)")
}

func temporaryFiles() -> Int {
    return (try? FileManager.default.contentsOfDirectory(atPath: TemporaryMediaFile.directory.path))?.count ?? 0
}

func testVideoFile() {
    let player = Player()
    player.play("clip.mp4")
    player.reaches("playing", "video plays")
    check(player.media.snapshot.showsVideo, "video is on the screen")
    check(player.status["source"] as? String == "vm", "video source")
    check(abs((player.status["duration_s"] as? Double ?? 0) - 4) < 0.3, "video duration", "\(player.status)")
    player.send("pause")
    let held = player.position
    player.stays("paused:user", "video pause")
    check(player.position == held, "video holds its position")
    player.send("play")
    player.reaches("playing", "video resume")
    player.startCall()
    player.isNow("paused:call", "a call pauses video")
    check(!player.media.snapshot.showsVideo, "a call hides video")
    player.endCall()
    player.reaches("playing", "video resumes after the call")
    player.media.interruptionBegan()
    player.reaches("paused:interruption", "an interruption pauses video")
    player.send("play")
    player.reaches("ended", "video ends")
    check(!player.media.snapshot.showsVideo, "ended video leaves the screen")
    player.send("play")
    player.reaches("playing", "video replay")
    check(player.position < 1, "video replays from the start", "\(player.position)")
    check(temporaryFiles() == 1, "one file on disk while playing", "\(temporaryFiles())")
    player.send("stop")
    spin(0.2)
    check(temporaryFiles() == 0, "stop deletes the file", "\(temporaryFiles())")

    player.play("undecodable.mov")
    player.reaches("failed", "a picture that cannot be decoded")
    check((player.status["error"] as? String ?? "").hasPrefix("unsupported_format"), "says so", "\(player.status)")
}

// Test runs side by side would delete each other's files in the shared temporary folder.
TemporaryMediaFile.directory = mediaDirectory.appendingPathComponent("downloads")

testPaths()
testSources()
testLitloft()
testIntent()
testYouTube()
testLoftLink()
testTemporaryFile()
testDownloads()
testVideoFile()
testRequests()
testPauseAndVolume()
testCallWhilePlaying()
testPlayDuringCall()
testDownloadRaces()
testInterruption()
testFailures()
testFormatsAndEnd()

print("\(checks - failures)/\(checks) passed")
exit(failures == 0 ? 0 : 1)
