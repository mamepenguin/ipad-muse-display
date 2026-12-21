import Foundation

struct AvatarAssets {
    var revision: String = ""
    var stillURL: URL?
    var idleClipURL: URL?
    var wakingClipURL: URL?
    var workingClipURL: URL?

    var hasAnyMedia: Bool {
        return stillURL != nil || idleClipURL != nil
    }
}

enum AvatarSync {
    private static let identityPath = "/api/gadget/identity"
    private static let avatarPrefix = "/api/gadget/identity/avatar?"
    private static let rangeChunkBytes = 262_144 // 256 KiB (< 1 MiB Noise buffer cap)
    private static let maxStillBytes = 4 * 1024 * 1024
    private static let maxClipBytes = 8 * 1024 * 1024

    private struct Manifest: Codable {
        var ownerKey: String
        var revision: String
        var stillUrl: String
        var idleUrl: String
        var wakingUrl: String
        var workingUrl: String

        enum CodingKeys: String, CodingKey {
            case ownerKey = "owner_key"
            case revision
            case stillUrl = "still_url"
            case idleUrl = "idle_url"
            case wakingUrl = "waking_url"
            case workingUrl = "working_url"
        }
    }

    private static func avatarDir(baseDir: URL) -> URL {
        return baseDir.appendingPathComponent("avatar", isDirectory: true)
    }

    private static func manifestURL(baseDir: URL) -> URL {
        return avatarDir(baseDir: baseDir).appendingPathComponent("manifest.json")
    }

    private static func existingFile(_ url: URL) -> URL? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber, size.int64Value > 0 else {
            return nil
        }
        return url
    }

    private static func loadManifest(baseDir: URL, ownerKey: String) -> Manifest? {
        let mf = manifestURL(baseDir: baseDir)
        guard let data = try? Data(contentsOf: mf),
              let m = try? JSONDecoder().decode(Manifest.self, from: data),
              m.ownerKey == ownerKey else {
            return nil
        }
        return m
    }

    static func loadCached(baseDir: URL, ownerKey: String) -> AvatarAssets {
        guard let m = loadManifest(baseDir: baseDir, ownerKey: ownerKey) else {
            return AvatarAssets()
        }
        let dir = avatarDir(baseDir: baseDir)
        return AvatarAssets(
            revision: m.revision,
            stillURL: existingFile(dir.appendingPathComponent("still.bin")),
            idleClipURL: existingFile(dir.appendingPathComponent("idle.mp4")),
            wakingClipURL: existingFile(dir.appendingPathComponent("waking.mp4")),
            workingClipURL: existingFile(dir.appendingPathComponent("working.mp4"))
        )
    }

    static func clearCache(baseDir: URL) {
        try? FileManager.default.removeItem(at: avatarDir(baseDir: baseDir))
    }

    private static func pickAppearanceUrl(_ obj: [String: Any]?) -> String? {
        guard let obj = obj else { return nil }
        for key in ["dark", "light"] {
            if let raw = (obj[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               raw.hasPrefix(avatarPrefix),
               raw.count < 1024,
               !raw.contains("\r"),
               !raw.contains("\n") {
                return raw
            }
        }
        return nil
    }

    private static func gadgetHeaders(_ extra: [NoiseHeader] = []) -> [NoiseHeader] {
        var list = extra
        list.append(NoiseHeader(key: "x-request-id", value: UUID().uuidString.lowercased()))
        list.append(NoiseHeader(key: "x-app-id", value: "musegadget"))
        return list
    }

    private static func shouldFetch(remote: String?, cached: String, file: URL?, rev: String, cachedRev: String) -> Bool {
        guard remote != nil else { return false }
        if file == nil { return true }
        if rev.isEmpty || rev != cachedRev { return true }
        return remote != cached
    }

    private static func downloadFile(session: LinkSession, path: String, maxBytes: Int, onLog: (String) -> Void) -> Data? {
        var out = Data()
        var offset = 0
        var pendingRetries = 0
        while offset < maxBytes {
            let end = min(offset + rangeChunkBytes - 1, maxBytes - 1)
            let headers = gadgetHeaders([NoiseHeader(key: "Range", value: "bytes=\(offset)-\(end)")])
            guard let (status, body) = try? session.request(method: "GET", path: path, headers: headers, service: .gadget, timeout: 20.0) else {
                onLog("Avatar chunk failed: \(path.prefix(48)) @ \(offset)")
                return nil
            }
            switch status {
            case 200:
                guard !body.isEmpty && body.count <= maxBytes else { return nil }
                return body
            case 206:
                if body.isEmpty {
                    return out.isEmpty ? nil : out
                }
                out.append(body)
                offset += body.count
                if body.count < rangeChunkBytes {
                    return out
                }
            case 416:
                return offset > 0 ? out : nil
            case 202:
                guard pendingRetries < 2 else { return nil }
                pendingRetries += 1
                Thread.sleep(forTimeInterval: 4.0)
            default:
                onLog("Avatar HTTP \(status)")
                return nil
            }
        }
        return out.isEmpty ? nil : out
    }

    private static func writeAtomic(data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic])
    }

    static func sync(
        session: LinkSession,
        baseDir: URL,
        ownerKey: String,
        onLog: (String) -> Void,
        onUpdate: (AvatarAssets) -> Void
    ) -> AvatarAssets {
        let dir = avatarDir(baseDir: baseDir)
        let prevManifest = loadManifest(baseDir: baseDir, ownerKey: ownerKey)
        var assets = loadCached(baseDir: baseDir, ownerKey: ownerKey)

        guard let (status, body) = try? session.request(
            method: "GET",
            path: identityPath,
            headers: gadgetHeaders(),
            service: .gadget,
            timeout: 15.0
        ), (200...299).contains(status), !body.isEmpty else {
            return assets
        }

        guard let root = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              (root["ok"] as? Bool) == true,
              let result = root["result"] as? [String: Any],
              let avatar = result["avatar"] as? [String: Any] else {
            return assets
        }

        let revision: String
        if let ms = result["updated_ms"] as? NSNumber {
            revision = String(ms.int64Value)
        } else {
            revision = ""
        }

        let stillUrl = pickAppearanceUrl(avatar["image"] as? [String: Any])
        let variants = avatar["video_variants"] as? [String: Any]
        let idleUrl = pickAppearanceUrl(variants?["idle"] as? [String: Any])
        let wakingUrl = pickAppearanceUrl(variants?["waking"] as? [String: Any])
        let workingUrl = pickAppearanceUrl(variants?["working"] as? [String: Any])

        let prevRev = prevManifest?.revision ?? ""
        var manifest = Manifest(
            ownerKey: ownerKey,
            revision: revision,
            stillUrl: prevManifest?.stillUrl ?? "",
            idleUrl: prevManifest?.idleUrl ?? "",
            wakingUrl: prevManifest?.wakingUrl ?? "",
            workingUrl: prevManifest?.workingUrl ?? ""
        )

        var changed = false
        let items: [(String, String?, String, URL?, Int, String)] = [
            ("still", stillUrl, manifest.stillUrl, assets.stillURL, maxStillBytes, "still.bin"),
            ("idle", idleUrl, manifest.idleUrl, assets.idleClipURL, maxClipBytes, "idle.mp4"),
            ("waking", wakingUrl, manifest.wakingUrl, assets.wakingClipURL, maxClipBytes, "waking.mp4"),
            ("working", workingUrl, manifest.workingUrl, assets.workingClipURL, maxClipBytes, "working.mp4"),
        ]

        for (label, remote, cachedUrl, cachedFile, maxBytes, filename) in items {
            guard let remote = remote,
                  shouldFetch(remote: remote, cached: cachedUrl, file: cachedFile, rev: revision, cachedRev: prevRev) else {
                continue
            }
            guard let bytes = downloadFile(session: session, path: remote, maxBytes: maxBytes, onLog: onLog) else {
                continue
            }
            let dest = dir.appendingPathComponent(filename)
            do {
                try writeAtomic(data: bytes, to: dest)
                assets.revision = revision
                switch label {
                case "still":
                    assets.stillURL = dest
                    manifest.stillUrl = remote
                case "idle":
                    assets.idleClipURL = dest
                    manifest.idleUrl = remote
                case "waking":
                    assets.wakingClipURL = dest
                    manifest.wakingUrl = remote
                case "working":
                    assets.workingClipURL = dest
                    manifest.workingUrl = remote
                default:
                    break
                }
                changed = true
                onLog("Avatar synced: \(filename) (\(bytes.count / 1024) KB)")
                onUpdate(assets)
            } catch {
                onLog("Avatar save failed: \(filename)")
            }
        }

        if changed || (prevManifest == nil && !revision.isEmpty) {
            if let encoded = try? JSONEncoder().encode(manifest) {
                try? writeAtomic(data: encoded, to: manifestURL(baseDir: baseDir))
            }
        }
        return assets
    }
}
