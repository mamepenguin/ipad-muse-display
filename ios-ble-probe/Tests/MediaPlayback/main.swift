import AVFoundation
import Foundation

let audioDirectory = URL(fileURLWithPath: CommandLine.arguments[1])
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
        "workspace/song.mp3", "a.wav", "workspace/日本語 の曲#1.M4A", "a/b/c.aiff", "x/50%.mp3", "a..b/c.mp3",
    ]
    for path in accepted {
        check(VmAudioPath.problem(path) == nil, "accepts \(path)", VmAudioPath.problem(path) ?? "")
    }

    let refused = [
        "", "/workspace/a.mp3", "~/a.mp3",
        "http://192.168.0.1/a.mp3", "https://example.com/a.mp3", "file:///a.mp3",
        "../a.mp3", "a/../b.mp3", "a//b.mp3", "./a.mp3", "a/",
        "workspace", "a.txt", "a.mp3\n", "a\u{0}.mp3",
        String(repeating: "a", count: 252) + ".mp3",
    ]
    for path in refused {
        check(VmAudioPath.problem(path) != nil, "refuses \(path.prefix(30).debugDescription)")
    }

    let plain = VmAudioPath.requestPath("workspace/song.mp3")
    check(plain == "/fs/raw/workspace/song.mp3", "plain request path", plain)
    let escaped = VmAudioPath.requestPath("w/あ b#?%.mp3")
    check(escaped == "/fs/raw/w/%E3%81%82%20b%23%3F%25.mp3", "escaped request path", escaped)
}

// MARK: Download

let chunk = VmAudioDownload.chunkBytes

func firstByte(_ range: String) -> Int {
    return Int(range.dropFirst("bytes=".count).split(separator: "-")[0])!
}

func reply(_ status: Int32, _ headers: [String: String] = [:], _ body: Data = Data()) -> VmAudioDownload.Reply {
    return VmAudioDownload.Reply(status: status, headers: headers, body: body)
}

func rangeServer(
    _ file: Data,
    sendsContentRange: Bool = true,
    partLimit: Int = chunk,
    claimedTotal: Int? = nil,
    etag: ((_ requestNumber: Int) -> String)? = nil
) -> VmAudioDownload.RangeRequest {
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
    _ request: VmAudioDownload.RangeRequest
) -> (data: Data?, error: String) {
    do {
        return (try VmAudioDownload.run(path: "a.mp3", load: load, request: request), "")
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

    let overLimit = VmAudioDownload.maxBytes + 1
    check(download(rangeServer(large, claimedTotal: overLimit)).error.hasPrefix("too_large"), "over the size limit")
    check(download { _, _ in reply(404) }.error.hasPrefix("not_found"), "404")
    check(download { _, _ in reply(403) }.error.contains("403"), "403")
    check(download { _, _ in throw MediaFailure(message: "x") }.error.hasPrefix("download_failed"), "link error")

    let cancelled = MediaLoad()
    cancelled.cancel()
    check(download(load: cancelled, rangeServer(large)).data == nil, "cancelled")
}

// MARK: Playback

final class Player {
    let media = MediaPlaybackController()

    init(fetchDelay: Double = 0) {
        media.fetchFile = { path, _ in
            Thread.sleep(forTimeInterval: fetchDelay)
            let name = (path as NSString).lastPathComponent
            if name == "missing.mp3" { throw MediaFailure(message: "not_found: x") }
            if name == "junk.mp3" { return Data("not audio".utf8) }
            return try Data(contentsOf: audioDirectory.appendingPathComponent(name))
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
    let fields: Set = ["state", "position_s", "duration_s", "volume", "pause_reason", "error"]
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
    for name in ["missing.mp3", "junk.mp3"] {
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
    for ext in VmAudioPath.extensions {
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

testPaths()
testDownloads()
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
