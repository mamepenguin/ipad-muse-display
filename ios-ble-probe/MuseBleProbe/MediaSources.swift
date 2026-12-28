import Foundation

struct MediaFailure: Error {
    let message: String
}

/// What `media.play` can be asked to play. There is no URL case on purpose: a caller that could name
/// any address would turn the iPad into a way into the home network.
enum MediaSource: Equatable {
    case vmAudio(path: String)
    case vmVideo(path: String)
    case litloft(fileID: String)
    case youTube(videoID: String)

    static let parameterNames = ["path", "file_id", "youtube_id"]

    var name: String {
        switch self {
        case .vmAudio, .vmVideo: return "vm"
        case .litloft: return "litloft"
        case .youTube: return "youtube"
        }
    }

    var isVideo: Bool {
        if case .vmAudio = self { return false }
        return true
    }

    var isYouTube: Bool {
        if case .youTube = self { return true }
        return false
    }

    /// nil when `params` names no source.
    static func parse(_ params: [String: Any]) throws -> MediaSource? {
        let given = parameterNames.filter { params[$0] != nil }
        guard let name = given.first else { return nil }
        guard given.count == 1 else {
            throw MediaFailure(message: "invalid_params: give only one of path, file_id and youtube_id")
        }
        guard let value = params[name] as? String else {
            throw MediaFailure(message: "invalid_\(name): \(name) must be a string")
        }
        switch name {
        case "path":
            if let problem = VmMediaPath.problem(value) {
                throw MediaFailure(message: "invalid_path: \(problem)")
            }
            return VmMediaPath.isVideo(value) ? .vmVideo(path: value) : .vmAudio(path: value)
        case "file_id":
            guard isID(value, length: 12) else {
                throw MediaFailure(message: "invalid_file_id: a Litloft file ID is 12 letters, digits, - or _")
            }
            return .litloft(fileID: value)
        default:
            guard isID(value, length: 11) else {
                throw MediaFailure(message: "invalid_youtube_id: give only the 11-character video ID, not a URL")
            }
            return .youTube(videoID: value)
        }
    }

    private static let idCharacters = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")

    fileprivate static func isID(_ value: String, length: Int) -> Bool {
        return value.count == length && value.allSatisfy(idCharacters.contains)
    }
}

/// A path to a media file on the Muse VM, relative to the VM's file root.
enum VmMediaPath {
    static let maxBytes = 255
    static let audioExtensions = ["mp3", "m4a", "aac", "wav", "aif", "aiff"]
    static let videoExtensions = ["mp4", "m4v", "mov"]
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
        let extensions = audioExtensions + videoExtensions
        if !extensions.contains(fileExtension(path)) {
            return "the file name must end in .\(extensions.joined(separator: ", ."))"
        }
        return nil
    }

    static func isVideo(_ path: String) -> Bool {
        return videoExtensions.contains(fileExtension(path))
    }

    static func fileExtension(_ path: String) -> String {
        return (path as NSString).pathExtension.lowercased()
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
enum VmMediaDownload {
    static let maxAudioBytes = 20 * 1024 * 1024
    static let maxVideoBytes = 100 * 1024 * 1024
    static let chunkBytes = 512 * 1024

    /// Header names in `headers` are lowercase.
    struct Reply {
        let status: Int32
        let headers: [String: String]
        let body: Data
    }

    typealias RangeRequest = (_ requestPath: String, _ range: String) throws -> Reply

    /// Returns once every byte went to `write`; a file that could be incomplete throws instead.
    static func run(
        path: String,
        maxBytes: Int,
        load: MediaLoad,
        request: RangeRequest,
        write: (Data) throws -> Void
    ) throws {
        let requestPath = VmMediaPath.requestPath(path)
        let tooLarge = MediaFailure(message: "too_large: the file is over \(maxBytes / 1024 / 1024) MB")
        var received = 0
        var total: Int?
        var etag: String?

        while !load.isCancelled {
            let reply: Reply
            do {
                reply = try request(requestPath, "bytes=\(received)-\(received + chunkBytes - 1)")
            } catch {
                throw MediaFailure(message: "download_failed: \(error)")
            }

            switch reply.status {
            case 200 where received == 0:
                guard reply.body.count <= maxBytes else { throw tooLarge }
                try write(reply.body)
                return
            case 206:
                break
            case 404:
                throw MediaFailure(message: "not_found: no such file on this VM, check the path")
            case 416 where total == nil:
                return
            default:
                throw MediaFailure(message: "download_failed: the VM answered HTTP \(reply.status)")
            }

            if let tag = reply.headers["etag"] {
                if let known = etag, known != tag { throw changed }
                etag = tag
            }
            if let range = reply.headers["content-range"].flatMap(parseContentRange) {
                guard range.first == received, total == nil || total == range.total else { throw changed }
                total = range.total
            }
            guard (total ?? 0) <= maxBytes, received + reply.body.count <= maxBytes else { throw tooLarge }
            try write(reply.body)
            received += reply.body.count

            if let total = total {
                if received >= total { return }
                guard !reply.body.isEmpty else {
                    throw MediaFailure(message: "download_failed: the VM sent an empty part")
                }
            } else if reply.body.count < chunkBytes {
                return
            }
        }
        throw MediaFailure(message: "cancelled")
    }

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

/// A downloaded video on disk, deleted with its last owner. AVPlayer can only read from a URL.
final class TemporaryMediaFile {
    static var directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("media")

    let url: URL
    private let stream: OutputStream

    init(fileExtension: String) throws {
        try? FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        url = Self.directory.appendingPathComponent("\(UUID().uuidString).\(fileExtension)")
        guard let stream = OutputStream(url: url, append: false) else { throw Self.writeFailed }
        self.stream = stream
        stream.open()
    }

    deinit {
        stream.close()
        try? FileManager.default.removeItem(at: url)
    }

    // Not FileHandle: on iOS 12 it raises an uncatchable exception when the disk is full.
    func append(_ data: Data) throws {
        var rest = data
        while !rest.isEmpty {
            let written = rest.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Int in
                guard let base = bytes.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                return stream.write(base, maxLength: bytes.count)
            }
            guard written > 0 else { throw Self.writeFailed }
            rest = rest.dropFirst(written)
        }
    }

    func finish() {
        stream.close()
    }

    /// Files left by a run that ended without closing its player.
    static func removeLeftovers() {
        try? FileManager.default.removeItem(at: directory)
    }

    private static let writeFailed = MediaFailure(
        message: "storage_failed: the iPad could not save the video, its storage may be full")
}

/// Videos in the owner's Litloft. The server and the drive are fixed here, never taken from a request.
enum LitloftVideo {
    static let origin = "http://mac-mini.local:8000"
    static let drive = "main"
    static let playableTypes = ["video/mp4", "video/quicktime", "video/x-m4v"]
    static let linkType = "application/vnd.litloft.loft+json"

    typealias Get = (URL) throws -> (status: Int, body: Data)

    enum Item: Equatable {
        case video(URL)
        case youTube(videoID: String)
    }

    /// Asks Litloft what `fileID` is before playing it: the stream endpoint also serves other drives.
    static func resolve(fileID: String, get: Get) throws -> Item {
        guard let fileURL = URL(string: "\(origin)/api/files/\(fileID)") else {
            throw MediaFailure(message: "invalid_file_id: \(fileID)")
        }
        let streamURL = fileURL.appendingPathComponent("stream")
        let file = try getObject(fileURL, get)
        guard file["drive"] as? String == drive, !(file["missing_since"] is String) else { throw notFound }

        let type = file["mime_type"] as? String ?? "unknown"
        if type == linkType {
            let link = try getObject(streamURL, get)
            guard let videoID = youTubeID(link) else {
                throw MediaFailure(message: "unsupported_link: this .loft file does not link to a YouTube video, and only YouTube links can be played")
            }
            return .youTube(videoID: videoID)
        }
        guard playableTypes.contains(type) else {
            throw MediaFailure(message: "unsupported_format: the iPad plays mp4, m4v and mov, this file is \(type)")
        }
        return .video(streamURL)
    }

    private static let notFound = MediaFailure(message: "not_found: no such file on Litloft's \(drive) drive")

    private static func getObject(_ url: URL, _ get: Get) throws -> [String: Any] {
        let reply: (status: Int, body: Data)
        do {
            reply = try get(url)
        } catch {
            let cause = error as NSError
            throw MediaFailure(message: "litloft_unreachable: the iPad could not reach Litloft (\(cause.domain) \(cause.code))")
        }
        if [401, 403, 404].contains(reply.status) { throw notFound }
        guard reply.status == 200,
              let object = (try? JSONSerialization.jsonObject(with: reply.body)) as? [String: Any] else {
            throw MediaFailure(message: "litloft_failed: Litloft answered HTTP \(reply.status)")
        }
        return object
    }

    /// Takes only the video ID out of a .loft link; the link itself is never opened.
    private static func youTubeID(_ link: [String: Any]) -> String? {
        guard link["provider"] as? String == "youtube",
              let url = (link["url"] as? String).flatMap({ URLComponents(string: $0) }) else {
            return nil
        }
        let id = url.host == "youtu.be"
            ? String(url.path.dropFirst())
            : url.queryItems?.first(where: { $0.name == "v" })?.value
        return id.flatMap { MediaSource.isID($0, length: 11) ? $0 : nil }
    }

    static func get(_ url: URL) throws -> (status: Int, body: Data) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 10
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        let done = DispatchSemaphore(value: 0)
        var result: Result<(status: Int, body: Data), Error> = .failure(URLError(.unknown))
        session.dataTask(with: url) { data, response, error in
            if let error = error {
                result = .failure(error)
            } else if let http = response as? HTTPURLResponse {
                result = .success((http.statusCode, data ?? Data()))
            }
            done.signal()
        }.resume()
        done.wait()
        return try result.get()
    }
}
