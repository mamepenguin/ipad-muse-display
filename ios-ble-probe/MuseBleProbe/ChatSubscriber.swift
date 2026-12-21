import Foundation

struct ChatMessageUpdate {
    let messageId: String
    let text: String
    let isDone: Bool
}

struct ChatImageUpdate {
    let messageId: String
    let caption: String
    let imageData: Data
}

struct ChatActivityUpdate {
    let code: String
    let text: String?
    let isActive: Bool
}

/// Subscribes to Muse's main chat NDJSON stream (`POST /chat/subscribe`) over an existing LinkSession.
/// Reports live assistant replies, agent activity, and JPEG thumbnails for `delta.presentation` images.
final class MainChatSubscriber {
    private static let subscribePath = "/chat/subscribe"
    private static let mediaListPath = "/api/gadget/media?limit=5"
    private static let thumbnailPrefix = "/api/gadget/media/thumbnail"
    private static let maxEventBytes = 256 * 1024
    private static let maxImageBytes = 4 * 1024 * 1024
    private static let maxMessages = 32
    private static let activeCodes: Set<String> = [
        "working", "responding", "thinking", "researching",
        "planning", "processing", "generating", "executing",
    ]
    private static let terminalStatuses: Set<String> = [
        "completed", "failed", "errored", "cancelled", "canceled", "idle", "online",
    ]

    var onAssistantMessage: ((ChatMessageUpdate) -> Void)?
    var onAssistantImage: ((ChatImageUpdate) -> Void)?
    var onActivity: ((ChatActivityUpdate) -> Void)?
    var onLog: ((String) -> Void)?

    private let lock = NSLock()
    private var stopped = false
    private var activeStream: DuplexNoiseStream?
    private weak var activeSession: LinkSession?
    private var messages: [String: String] = [:]
    private var messageOrder: [String] = []
    private var doneIds: Set<String> = []
    private var fetchedImageKeys: Set<String> = []
    private var lastDeltaSeq: Int?
    private var lastRowSeq: Int?

    func stop() {
        lock.lock()
        stopped = true
        let s = activeStream
        activeStream = nil
        lock.unlock()
        s?.close()
    }

    func runBlocking(session: LinkSession) {
        lock.lock()
        activeSession = session
        lock.unlock()

        var backoff: TimeInterval = 2.0
        while !isStopped() && session.isReadyAndOpen {
            let startedAt = Date()
            do {
                let s = try session.openStreamRequest(
                    method: "POST",
                    path: Self.subscribePath,
                    headers: [
                        NoiseHeader(key: "Content-Type", value: "application/json"),
                        NoiseHeader(key: "Accept", value: "application/x-ndjson"),
                        NoiseHeader(key: "x-request-id", value: UUID().uuidString.lowercased()),
                        NoiseHeader(key: "x-app-id", value: "musegadget"),
                    ],
                    service: .daemon
                )
                lock.lock()
                if stopped {
                    lock.unlock()
                    s.close()
                    return
                }
                activeStream = s
                lock.unlock()

                try s.sendBody(Data("{}".utf8), endBody: true)
                let status = try s.waitResponse(timeout: 20.0)
                onLog?("chat.subscribe connected (HTTP \(status))")
                backoff = 2.0

                var lineBuf = Data()
                while !isStopped() && session.isReadyAndOpen {
                    let (chunkOpt, eof) = try s.readChunk(timeout: 0.5)
                    if let chunk = chunkOpt, !chunk.isEmpty {
                        var offset = chunk.startIndex
                        while offset < chunk.endIndex {
                            let nl = chunk[offset...].firstIndex(of: 0x0A)
                            let end = nl.map { $0 + 1 } ?? chunk.endIndex
                            guard lineBuf.count + (end - offset) <= Self.maxEventBytes else {
                                lineBuf.removeAll(keepingCapacity: true)
                                if nl != nil { offset = end }
                                continue
                            }
                            lineBuf.append(contentsOf: chunk[offset..<end])
                            offset = end
                            if nl != nil {
                                handleLine(lineBuf)
                                lineBuf.removeAll(keepingCapacity: true)
                            }
                        }
                    }
                    if eof { break }
                }
                if !lineBuf.isEmpty {
                    handleLine(lineBuf)
                }
                s.close()
            } catch {
                if !isStopped() && session.isReadyAndOpen {
                    onLog?("chat.subscribe ended: \(error.localizedDescription)")
                }
            }

            lock.lock()
            activeStream = nil
            lock.unlock()

            if isStopped() || !session.isReadyAndOpen { return }
            if Date().timeIntervalSince(startedAt) > 30.0 {
                backoff = 2.0
            }
            sleepInterruptibly(backoff)
            backoff = min(backoff * 2.0, 30.0)
        }
    }

    private func isStopped() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func sleepInterruptibly(_ seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while !isStopped() && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.2)
        }
    }

    private func handleLine(_ data: Data) {
        guard let line = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !line.isEmpty,
              let root = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
              (root["type"] as? String) == "event",
              let name = root["event"] as? String,
              let payload = root["payload"] as? [String: Any] else {
            return
        }

        switch name {
        case "agent.status", "task.status":
            handleStatusEvent(payload)
        case "delta.message_start", "delta.text_append", "delta.message_done", "message.assistant":
            handleAssistantEvent(name: name, root: root, payload: payload)
        case "delta.presentation":
            handlePresentationEvent(payload)
        default:
            break
        }
    }

    private func handleStatusEvent(_ payload: [String: Any]) {
        let rawCode = ((payload["activity_code"] as? String) ?? (payload["status"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let rawText = (payload["activity_text"] as? String)
            .map(Self.stripControls)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let text = (rawText?.isEmpty == false) ? rawText : nil

        if Self.activeCodes.contains(rawCode) {
            onActivity?(ChatActivityUpdate(code: rawCode, text: text, isActive: true))
        } else if Self.terminalStatuses.contains(rawCode) {
            onActivity?(ChatActivityUpdate(code: rawCode, text: nil, isActive: false))
        }
    }

    private func handleAssistantEvent(name: String, root: [String: Any], payload: [String: Any]) {
        if let seq = root["seq"] as? Int {
            lock.lock()
            let last = (name == "message.assistant") ? lastRowSeq : lastDeltaSeq
            if let last = last, seq <= last {
                lock.unlock()
                return
            }
            if name == "message.assistant" {
                lastRowSeq = seq
            } else {
                lastDeltaSeq = seq
            }
            lock.unlock()
        }

        if let role = payload["role"] as? String, role != "assistant" {
            return
        }
        guard let rawId = (payload["message_id"] as? String) ?? (root["message_id"] as? String) ?? (payload["id"] as? String),
              !rawId.isEmpty, rawId.utf8.count <= 512 else {
            return
        }
        let msgId = Self.bareMessageId(rawId)

        var emitUpdate: ChatMessageUpdate?
        lock.lock()
        var current = messages[msgId] ?? ""
        var isDone = doneIds.contains(msgId)
        let previous = current
        let wasDone = isDone

        if name == "delta.text_append", !isDone, let delta = payload["text"] as? String, !delta.isEmpty {
            current += Self.stripControls(delta)
        } else if name == "message.assistant" || (name == "delta.message_done" && !isDone) {
            let ready = (name == "delta.message_done") || ((payload["display_text_ready"] as? Bool) != false)
            if let completed = Self.finalText(payload: payload, messageId: msgId),
               (ready || (!completed.isEmpty && !isDone)) {
                current = Self.stripControls(completed)
            }
            if ready {
                isDone = true
            }
        }

        if current.count > 1000 {
            current = String(current.prefix(1000))
        }

        messages[msgId] = current
        if isDone { doneIds.insert(msgId) }
        if let idx = messageOrder.firstIndex(of: msgId) {
            messageOrder.remove(at: idx)
        }
        messageOrder.append(msgId)
        while messageOrder.count > Self.maxMessages {
            let evicted = messageOrder.removeFirst()
            messages.removeValue(forKey: evicted)
            doneIds.remove(evicted)
        }

        if !current.isEmpty && (current != previous || isDone != wasDone) {
            emitUpdate = ChatMessageUpdate(messageId: msgId, text: current, isDone: isDone)
        }
        lock.unlock()

        if let update = emitUpdate {
            onAssistantMessage?(update)
        }
    }

    private func handlePresentationEvent(_ payload: [String: Any]) {
        let kind = (payload["kind"] as? String) ?? ""
        let rawDisplay = (payload["display_text"] as? String) ?? ""
        let rawFallback = (payload["fallback_text"] as? String) ?? ""
        let dataDict = payload["data"] as? [String: Any]
        let dataFallback = (dataDict?["fallback_text"] as? String) ?? ""

        let rawText = !rawDisplay.isEmpty ? rawDisplay : (!rawFallback.isEmpty ? rawFallback : dataFallback)
        let cleanedCaption = Self.cleanMarkdownImageCaption(Self.stripControls(rawText))
        let msgId = (payload["id"] as? String) ?? (payload["message_id"] as? String) ?? UUID().uuidString

        guard kind == "image" else {
            if !cleanedCaption.isEmpty {
                onAssistantMessage?(ChatMessageUpdate(messageId: "pres-\(msgId)", text: String(cleanedCaption.prefix(1000)), isDone: true))
            }
            return
        }

        let images = dataDict?["images"] as? [[String: Any]]
        let firstImage = images?.first
        let rawPath = (firstImage?["path"] as? String) ?? (payload["image_path"] as? String) ?? ""
        let fileName = URL(fileURLWithPath: rawPath.replacingOccurrences(of: "sandbox://", with: "")).lastPathComponent
        let labelCaption = (firstImage?["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let caption = !labelCaption.isEmpty ? labelCaption : cleanedCaption

        let dedupKey = !fileName.isEmpty ? fileName : msgId
        lock.lock()
        let alreadyFetched = fetchedImageKeys.contains(dedupKey)
        if !alreadyFetched {
            fetchedImageKeys.insert(dedupKey)
            if fetchedImageKeys.count > 64 {
                fetchedImageKeys.removeFirst()
            }
        }
        let sess = activeSession
        lock.unlock()

        if alreadyFetched {
            return
        }
        guard let session = sess, session.isReadyAndOpen else {
            return
        }

        fetchThumbnailAsync(session: session, messageId: msgId, fileName: fileName, caption: caption)
    }

    private func fetchThumbnailAsync(session: LinkSession, messageId: String, fileName: String, caption: String) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let headers = [
                NoiseHeader(key: "x-request-id", value: UUID().uuidString.lowercased()),
                NoiseHeader(key: "x-app-id", value: "musegadget"),
            ]

            var thumbUrl: String?
            for attempt in 0..<2 {
                if self.isStopped() || !session.isReadyAndOpen { return }
                if let (st, body) = try? session.request(method: "GET", path: Self.mediaListPath, headers: headers, service: .gadget, timeout: 10.0),
                   (200...299).contains(st),
                   let root = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
                   let result = root["result"] as? [String: Any],
                   let entries = result["entries"] as? [[String: Any]] {
                    if !fileName.isEmpty,
                       let match = entries.first(where: { ($0["name"] as? String) == fileName }),
                       let url = match["thumbnail_url"] as? String,
                       url.hasPrefix(Self.thumbnailPrefix) {
                        thumbUrl = url
                        break
                    }
                    if attempt == 1,
                       let first = entries.first,
                       let url = first["thumbnail_url"] as? String,
                       url.hasPrefix(Self.thumbnailPrefix) {
                        thumbUrl = url
                        break
                    }
                }
                if attempt == 0 {
                    Thread.sleep(forTimeInterval: 1.0)
                }
            }

            guard let validThumbUrl = thumbUrl, !self.isStopped(), session.isReadyAndOpen else {
                self.onLog?("chat.image thumbnail not found (\(fileName.prefix(32)))")
                if !caption.isEmpty {
                    self.onAssistantMessage?(ChatMessageUpdate(messageId: "pres-\(messageId)", text: caption, isDone: true))
                }
                return
            }

            do {
                let (st, data) = try session.request(method: "GET", path: validThumbUrl, headers: headers, service: .gadget, timeout: 15.0)
                guard (200...299).contains(st), !data.isEmpty, data.count <= Self.maxImageBytes else {
                    self.onLog?("chat.image fetch failed (HTTP \(st), \(data.count)B)")
                    return
                }
                self.onLog?("chat.image loaded (\(data.count / 1024) KB)")
                self.onAssistantImage?(ChatImageUpdate(messageId: messageId, caption: caption, imageData: data))
            } catch {
                self.onLog?("chat.image fetch error: \(error.localizedDescription)")
            }
        }
    }

    /// Converts `![caption](sandbox://...)` into plain `caption`, leaving non-image text intact.
    private static func cleanMarkdownImageCaption(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("!["),
              let closeBracket = trimmed.range(of: "]("),
              let closeParen = trimmed.range(of: ")", range: closeBracket.upperBound..<trimmed.endIndex) else {
            return trimmed
        }
        let alt = String(trimmed[trimmed.index(trimmed.startIndex, offsetBy: 2)..<closeBracket.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let after = String(trimmed[closeParen.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        if !alt.isEmpty && !after.isEmpty {
            return alt + "\n" + after
        }
        return !alt.isEmpty ? alt : after
    }

    private static func bareMessageId(_ id: String) -> String {
        if id.hasPrefix("assistant-msg-") {
            return String(id.dropFirst("assistant-msg-".count))
        }
        return id
    }

    private static func finalText(payload: [String: Any], messageId: String) -> String? {
        if let display = payload["display_text"] as? String {
            return display
        }
        if let transcript = payload["transcript"] as? String {
            return transcript
        }
        if let rows = payload["transcript"] as? [[String: Any]] {
            for row in rows {
                let rowId = (row["message_id"] as? String) ?? (row["id"] as? String) ?? ""
                if bareMessageId(rowId) == messageId {
                    if let text = row["display_text"] as? String { return text }
                    if let text = row["content"] as? String { return text }
                    if let text = row["text"] as? String { return text }
                }
            }
        }
        if let content = payload["content"] as? String, !content.isEmpty {
            return content
        }
        return nil
    }

    private static func stripControls(_ text: String) -> String {
        let filtered = text.unicodeScalars.filter { scalar in
            let v = scalar.value
            return v == 0x09 || v == 0x0A || (v >= 0x20 && v != 0x7F && !(v >= 0x80 && v <= 0x9F))
        }
        return String(String.UnicodeScalarView(filtered))
    }
}
