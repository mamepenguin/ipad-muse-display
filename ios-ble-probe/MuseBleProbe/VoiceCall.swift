import Foundation

enum VoiceCallEvent {
    case ready
    case workingChanged(Bool)
    case transcriptDelta(responseId: String?, text: String)
    case transcriptDone(responseId: String?, text: String)
    case audioLevel(micRms: Int, speaking: Bool)
    case playbackFlushed
    case inputSuppressed
}

protocol VoicePcmSource: AnyObject {
    func nextFrame(timeout: TimeInterval) -> Data?
    func backlogBytes() -> Int?
}

protocol VoicePcmSink: AnyObject {
    var queueCapacityBytes: Int { get }
    var queuedBytes: Int { get }
    func writePcm(_ pcm: Data) -> Int
    @discardableResult func flushPcm() -> Int
}

final class CallSilenceTimer {
    private let timeoutSeconds: TimeInterval
    private let warnSeconds: TimeInterval
    private let onCountdown: ((Int?) -> Void)?
    private let lock = NSLock()
    private var lastActivity = Date()
    private var lastReported: Int?

    init(timeoutSeconds: TimeInterval = 12.0, warnSeconds: TimeInterval = 5.0, onCountdown: ((Int?) -> Void)? = nil) {
        self.timeoutSeconds = timeoutSeconds
        self.warnSeconds = warnSeconds
        self.onCountdown = onCountdown
    }

    func reset() {
        var emitClear = false
        lock.lock()
        lastActivity = Date()
        if lastReported != nil {
            lastReported = nil
            emitClear = true
        }
        lock.unlock()
        if emitClear {
            onCountdown?(nil)
        }
    }

    func speech() {
        reset()
    }

    func expired(hold: Bool) -> Bool {
        var reportValue: Int?
        var shouldReport = false
        let expired: Bool

        lock.lock()
        if hold {
            lastActivity = Date()
            if lastReported != nil {
                lastReported = nil
                reportValue = nil
                shouldReport = true
            }
            expired = false
        } else {
            let elapsed = Date().timeIntervalSince(lastActivity)
            let remaining = timeoutSeconds - elapsed
            if remaining <= warnSeconds && remaining > 0 {
                let sec = Int(ceil(remaining))
                if lastReported != sec {
                    lastReported = sec
                    reportValue = sec
                    shouldReport = true
                }
            } else if lastReported != nil && remaining > warnSeconds {
                lastReported = nil
                reportValue = nil
                shouldReport = true
            }
            expired = elapsed >= timeoutSeconds
        }
        lock.unlock()

        if shouldReport {
            onCountdown?(reportValue)
        }
        return expired
    }
}

final class SpeechActivity {
    private let frameMs: Int64
    private let thresholdRms: Int
    private let minActiveMs: Int64
    private var activeMs: Int64 = 0

    init(frameMs: Int64 = 40, thresholdRms: Int = 550, minActiveMs: Int64 = 160) {
        self.frameMs = frameMs
        self.thresholdRms = thresholdRms
        self.minActiveMs = minActiveMs
    }

    func reset() {
        activeMs = 0
    }

    func update(rms: Int) -> Bool {
        if rms >= thresholdRms {
            activeMs += frameMs
            return activeMs >= minActiveMs
        }
        activeMs = 0
        return false
    }
}

final class ReplyGate {
    static let maxIds = 128
    static let stateStale = 0
    static let stateWaiting = 1
    static let statePlaying = 2
    static let stateContinuing = 3

    static let verdictDrop = 0
    static let verdictHold = 1
    static let verdictPlay = 2

    private(set) var ids: [String: Int] = [:]
    private var items: Set<String> = []
    private(set) var fenced = false
    private(set) var item: String?
    private(set) var confirmed = false
    private(set) var blocked = false
    private var turnFresh = false
    private var flushPlaying = false
    private var flushWaiting = false
    private(set) var openResponse: String?
    private var wordsFenced = false
    private var wordsIds: [String] = []

    static func identifier(_ value: Any?) -> String? {
        guard let s = value as? String, !s.isEmpty, !s.contains("\0"), s.utf8.count <= 128 else {
            return nil
        }
        return s
    }

    static func providerId(_ event: [String: Any]) -> String? {
        guard (event["type"] as? String) == "continuous_audio_video.delta" else { return nil }
        return identifier(event["response_id"])
    }

    var waiting: Bool { return ids.values.contains(Self.stateWaiting) }
    var playing: Bool { return ids.values.contains { $0 == Self.statePlaying || $0 == Self.stateContinuing } }
    var holding: Bool { return fenced && item != nullIfNeeded && !blocked && !confirmed }
    private var nullIfNeeded: String? { return nil }

    func interrupt(newItem: String? = nil) {
        fenced = true
        wordsFenced = true
        for k in Array(ids.keys) {
            ids[k] = Self.stateStale
        }
        item = newItem
        confirmed = false
        blocked = false
        turnFresh = false
        openResponse = nil
        flushPlaying = true
        flushWaiting = true
    }

    private func replaceStates(_ targets: Set<Int>, with replacement: Int) {
        for (k, v) in ids where targets.contains(v) {
            ids[k] = replacement
        }
    }

    func takeFlush() -> (playing: Bool, waiting: Bool) {
        let res = (flushPlaying, flushWaiting)
        flushPlaying = false
        flushWaiting = false
        return res
    }

    func onEvent(_ event: [String: Any]) {
        let kind = (event["type"] as? String) ?? ""
        switch kind {
        case "input_audio_buffer.speech_started":
            let itId = Self.identifier(event["item_id"])
            if let id = itId {
                if items.contains(id) { return }
                if items.count < Self.maxIds {
                    items.insert(id)
                }
            }
            interrupt(newItem: itId)

        case "hatch.voice.turn_started":
            guard let curItem = item,
                  let itId = Self.identifier(event["item_id"]),
                  Self.identifier(event["submission_message_id"]) != nil else {
                return
            }
            if itId != curItem {
                flushWaiting = flushWaiting || waiting
                flushPlaying = flushPlaying || ids.values.contains(Self.stateContinuing)
                replaceStates([Self.stateWaiting, Self.stateContinuing], with: Self.stateStale)
                blocked = true
                turnFresh = false
                return
            }
            let hadReply = waiting || playing
            replaceStates([Self.stateWaiting, Self.stateContinuing], with: Self.statePlaying)
            confirmed = true
            blocked = false
            turnFresh = !hadReply

        case "hatch.voice.input_suppressed":
            if item != nil && Self.identifier(event["item_id"]) == item {
                interrupt(newItem: nil)
            }

        case "response.created", "response.done", "response.completed":
            if kind == "response.created" {
                wordsFenced = false
                wordsIds = []
            }
            if let respId = Self.identifier((event["response"] as? [String: Any])?["id"]) {
                if kind == "response.created" {
                    openResponse = respId
                } else if respId == openResponse {
                    openResponse = nil
                }
            }

        default:
            break
        }
    }

    func wordsVerdict() -> Int {
        if wordsFenced { return Self.verdictDrop }
        if !wordsIds.isEmpty {
            let states = Set(wordsIds.compactMap { ids[$0] })
            if states.contains(Self.statePlaying) || states.contains(Self.stateContinuing) {
                return Self.verdictPlay
            }
            return states.contains(Self.stateWaiting) ? Self.verdictHold : Self.verdictDrop
        }
        if fenced && (item == nil || blocked) { return Self.verdictDrop }
        return holding ? Self.verdictHold : Self.verdictPlay
    }

    func audioVerdict(_ event: [String: Any]) -> Int {
        guard let respId = Self.providerId(event) else {
            return fenced ? Self.verdictDrop : Self.verdictPlay
        }
        if let existing = ids[respId] {
            switch existing {
            case Self.stateWaiting: return Self.verdictHold
            case Self.stateStale: return Self.verdictDrop
            default: return Self.verdictPlay
            }
        }
        guard ids.count < Self.maxIds else { return Self.verdictDrop }
        let state: Int
        if !fenced {
            state = Self.statePlaying
        } else if item == nil || blocked {
            state = Self.stateStale
        } else if confirmed {
            flushPlaying = flushPlaying || playing
            replaceStates([Self.statePlaying, Self.stateContinuing], with: Self.stateStale)
            state = turnFresh ? Self.statePlaying : Self.stateContinuing
            turnFresh = false
        } else {
            flushWaiting = flushWaiting || waiting
            replaceStates([Self.stateWaiting], with: Self.stateStale)
            state = Self.stateWaiting
        }
        ids[respId] = state
        wordsIds.append(respId)
        switch state {
        case Self.stateWaiting: return Self.verdictHold
        case Self.stateStale: return Self.verdictDrop
        default: return Self.verdictPlay
        }
    }
}

final class RealtimeVoiceCall {
    static let sampleRate = 24000
    static let frameSamples = 960
    static let frameBytes = frameSamples * 2 // 1920B = 40ms
    static let frameMs: Int64 = 40
    static let maxAudioBytes = sampleRate * 2 * 4
    static let maxPlaybackBytes = sampleRate * 2 * 5
    static let settleMs: Int64 = 250
    static let catchUpRate: Double = 3.0
    static let prebufferFrames = 4 // 160ms jitter buffer on reply onset
    static let prebufferMaxWaitMs: Int64 = 140
    static let leadInSilenceBytes = 1536 // 32ms @ 24kHz PCM16LE mono

    let callId: String = UUID().uuidString.lowercased()
    private let session: LinkSession
    private let deviceId: String
    private let silenceTimer: CallSilenceTimer
    private let halfDuplex: Bool
    private let overallTimeoutSec: TimeInterval
    private let onEvent: (VoiceCallEvent) -> Void

    private let startedAt = Date()
    private let lock = NSLock()
    private let replyGate = ReplyGate()
    private var stream: DuplexNoiseStream?
    private var admissionSent = false
    private var ready = false
    private let readySem = DispatchSemaphore(value: 0)
    private var readySignaled = false
    private var remoteEnded = false
    private var heldByServer = false
    private var micEpoch = 0
    private var playingUntilMs: Int64 = 0
    private var stopReason: String?
    private let stopSem = DispatchSemaphore(value: 0)
    private var fatalError: Error?

    private var activeTurns: [String: String] = [:]
    private var settledTurns: [String: String] = [:]
    private var latestResponseId: String?
    private var working = false

    private struct QueuedFrame {
        let pcm: Data
        let audible: Bool
    }
    private enum HeldItem {
        case audio(Data)
        case event(VoiceCallEvent)
    }

    private var playbackQueue: [QueuedFrame] = []
    private var playbackBytes = 0
    private var audibleFrames = 0
    private var waitingItems: [HeldItem] = []
    private var waitingBytes = 0
    private weak var sinkRef: VoicePcmSink?

    private static let isoFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"
        return fmt
    }()

    static func pcmRms(_ pcm: Data) -> Int {
        let count = pcm.count / 2
        guard count > 0 else { return 0 }
        var sumSq: Double = 0
        pcm.withUnsafeBytes { buf in
            let ptr = buf.bindMemory(to: UInt8.self).baseAddress!
            for i in 0..<count {
                let lo = UInt16(ptr[i * 2])
                let hi = UInt16(ptr[i * 2 + 1]) << 8
                let sample = Int16(bitPattern: lo | hi)
                let d = Double(sample)
                sumSq += d * d
            }
        }
        return Int((sumSq / Double(count)).squareRoot())
    }

    static func extractAudio(from event: [String: Any]) -> Data? {
        let kind = (event["type"] as? String) ?? ""
        let encoded: String
        switch kind {
        case "continuous_audio_video.delta":
            guard let audio = event["audio_delta"] as? [String: Any] else { return nil }
            if let fmt = audio["format"] as? [String: Any] {
                let t = (fmt["type"] as? String) ?? ""
                if !t.isEmpty && t != "audio/pcm" { return nil }
                if let rate = fmt["rate"] as? Int, rate != sampleRate { return nil }
            }
            if let ch = audio["num_channels"] as? Int, ch != 1 { return nil }
            encoded = (audio["audio_frames"] as? String) ?? ""
        case "response.output_audio.delta", "response.audio.delta":
            encoded = (event["delta"] as? String) ?? ""
        default:
            return nil
        }
        guard !encoded.isEmpty, let pcm = Data(base64Encoded: encoded) else { return nil }
        guard pcm.count % 2 == 0, pcm.count <= maxAudioBytes else { return nil }
        return pcm
    }

    private static func nowMs() -> Int64 {
        return Int64(Date().timeIntervalSince1970 * 1000.0)
    }

    init(
        session: LinkSession,
        deviceId: String,
        silenceTimer: CallSilenceTimer = CallSilenceTimer(timeoutSeconds: 12.0),
        halfDuplex: Bool = true,
        overallTimeoutSec: TimeInterval = 300.0,
        onEvent: @escaping (VoiceCallEvent) -> Void
    ) {
        self.session = session
        self.deviceId = deviceId
        self.silenceTimer = silenceTimer
        self.halfDuplex = halfDuplex
        self.overallTimeoutSec = overallTimeoutSec
        self.onEvent = onEvent
    }

    func requestHangup(reason: String = "user_hangup") {
        lock.lock()
        let first = (stopReason == nil)
        if first { stopReason = reason }
        remoteEnded = true
        let sigReady = !readySignaled
        readySignaled = true
        lock.unlock()
        if sigReady { readySem.signal() }
        if first { stopSem.signal() }
    }

    func bargeIn() {
        lock.lock()
        let openResp = replyGate.openResponse
        replyGate.interrupt(newItem: nil)
        applyReplyFlushLocked()
        let ended = remoteEnded
        lock.unlock()

        onEvent(.playbackFlushed)
        if let respId = openResp, !ended {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                try? self?.sendEvent(["type": "response.cancel", "response_id": respId])
            }
        }
    }

    func runBlocking(source: VoicePcmSource, sink: VoicePcmSink) throws -> String {
        self.sinkRef = sink
        let startMs = Self.nowMs()
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer { group.leave() }
            self?.receiveLoop()
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer { group.leave() }
            self?.inputLoop(source: source)
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer { group.leave() }
            self?.playLoop()
        }

        group.enter()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            defer { group.leave() }
            self?.watchdogLoop(startedMs: startMs)
        }

        stopSem.wait()
        lock.lock()
        remoteEnded = true
        let reason = stopReason ?? "remote_end"
        let err = fatalError
        let sigReady = !readySignaled
        readySignaled = true
        lock.unlock()
        if sigReady { readySem.signal() }

        _ = group.wait(timeout: .now() + 0.8)
        flushAllPlayback()
        cleanupRemoteCall()

        if let err = err { throw err }
        return reason
    }

    private func startStream() throws {
        let encodedId = callId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? callId
        let s = try session.openStreamRequest(
            method: "POST",
            path: "/voice/realtime?call_id=\(encodedId)",
            headers: [NoiseHeader(key: "Content-Type", value: "application/x-ndjson; charset=utf-8")]
        )
        lock.lock()
        self.stream = s
        self.admissionSent = true
        lock.unlock()

        try sendEvent([
            "type": "hatch.voice.call.start",
            "call_id": callId,
            "device_id": deviceId,
            "call_media_type": "audio",
            "proactive_greeting_enabled": false,
        ])
        try sendEvent([
            "type": "hatch.voice.capability.offer",
            "end_call_stop": 1,
        ])
        _ = try s.waitResponse(timeout: 20.0)
    }

    private func sendEvent(_ event: [String: Any]) throws {
        lock.lock()
        let s = stream
        lock.unlock()
        guard let activeStream = s else {
            throw NoiseError.protocolFailure("Voice stream not open")
        }
        var data = try JSONSerialization.data(withJSONObject: event, options: [])
        data.append(0x0A)
        try activeStream.sendBody(data, endBody: false)
    }

    private func isMicGated() -> Bool {
        lock.lock()
        let ended = remoteEnded
        let held = heldByServer
        let hasAudible = audibleFrames > 0
        let until = playingUntilMs
        lock.unlock()
        if ended || held { return true }
        if !halfDuplex { return false }
        let sinkQueued = sinkRef?.queuedBytes ?? 0
        return hasAudible || sinkQueued > 0 || Self.nowMs() < until
    }

    private func receiveLoop() {
        do {
            try startStream()
            lock.lock()
            let s = stream
            lock.unlock()
            guard let activeStream = s else { return }

            var lineBuf = Data()
            while !isRemoteEnded() {
                let (chunkOpt, eof) = try activeStream.readChunk(timeout: 0.25)
                if let chunk = chunkOpt, !chunk.isEmpty {
                    var offset = chunk.startIndex
                    while offset < chunk.endIndex {
                        let nl = chunk[offset...].firstIndex(of: 0x0A)
                        let end = nl.map { $0 + 1 } ?? chunk.endIndex
                        guard lineBuf.count + (end - offset) <= 1024 * 1024 else {
                            throw NoiseError.protocolFailure("NDJSON line exceeded 1 MiB")
                        }
                        lineBuf.append(contentsOf: chunk[offset..<end])
                        offset = end
                        if nl != nil {
                            if let line = String(data: lineBuf, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                               !line.isEmpty,
                               let json = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] {
                                try handleNdjsonEvent(json)
                            }
                            lineBuf.removeAll(keepingCapacity: true)
                        }
                    }
                }
                if eof { break }
            }
            if !isRemoteEnded() {
                if !isReady() {
                    throw NoiseError.protocolFailure("Voice stream ended before readiness")
                }
                drainPlayback()
                requestHangup(reason: "remote_end")
            }
        } catch {
            lock.lock()
            if !remoteEnded { fatalError = error }
            lock.unlock()
            requestHangup(reason: "error")
        }
    }

    private func handleNdjsonEvent(_ event: [String: Any]) throws {
        let kind = (event["type"] as? String) ?? ""
        switch kind {
        case "error":
            let code = ((event["error"] as? [String: Any])?["code"] as? String) ?? ""
            if !isReady() || code == "session_dead" {
                throw NoiseError.protocolFailure("Voice session error: \(code)")
            }
            return

        case "hatch.voice.session":
            guard !isReady(), (event["call_id"] as? String) == callId,
                  let sid = (event["session_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !sid.isEmpty else {
                throw NoiseError.protocolFailure("Invalid voice session identity")
            }
            lock.lock()
            ready = true
            let sig = !readySignaled
            readySignaled = true
            lock.unlock()
            if sig { readySem.signal() }
            onEvent(.ready)

        case "hatch.voice.switch_input_hold":
            let held = (event["held"] as? Bool) ?? false
            lock.lock()
            if heldByServer != held { micEpoch += 1 }
            heldByServer = held
            lock.unlock()

        case "input_audio_buffer.speech_started":
            silenceTimer.speech()

        case "conversation.item.added":
            if let item = event["item"] as? [String: Any],
               (item["type"] as? String) == "session_control",
               let ctrlId = item["call_id"] as? String, (1...128).contains(ctrlId.count),
               ((item["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "stop" {
                drainPlayback()
                requestHangup(reason: "remote_stop")
                return
            }

        case "hatch.voice.turn_started":
            if let subId = ReplyGate.identifier(event["submission_message_id"]),
               let itemId = ReplyGate.identifier(event["item_id"]) {
                silenceTimer.speech()
                lock.lock()
                if activeTurns[subId] == nil && settledTurns[subId] == nil {
                    activeTurns[subId] = itemId
                }
                let changed = updateWorkingLocked(true)
                lock.unlock()
                if changed { onEvent(.workingChanged(true)) }
            }

        case "hatch.voice.turn_settled":
            let msgId = ReplyGate.identifier(event["response_message_id"])
            let pending = (event["async_handoffs_pending"] as? Int) ?? 0
            lock.lock()
            if let msgId = msgId, let itemId = activeTurns[msgId] {
                var toSettle: [String] = []
                for (k, v) in activeTurns where v == itemId {
                    toSettle.append(k)
                    if k == msgId { break }
                }
                for k in toSettle {
                    settledTurns[k] = activeTurns.removeValue(forKey: k)
                }
            } else if pending == 0 {
                activeTurns.removeAll()
            }
            let changed = updateWorkingLocked(pending == 0 && !activeTurns.isEmpty)
            let w = working
            lock.unlock()
            if changed { onEvent(.workingChanged(w)) }

        case "response.created":
            lock.lock()
            latestResponseId = ReplyGate.identifier((event["response"] as? [String: Any])?["id"])
            lock.unlock()

        case "response.done", "response.completed":
            lock.lock()
            let changed = activeTurns.isEmpty ? updateWorkingLocked(false) : false
            lock.unlock()
            if changed { onEvent(.workingChanged(false)) }

        case "response.output_audio_transcript.delta":
            if let delta = event["delta"] as? String, !delta.isEmpty {
                handleWords(.transcriptDelta(responseId: latestResponseId, text: delta))
            }

        case "response.output_audio_transcript.done":
            if let text = event["transcript"] as? String {
                handleWords(.transcriptDone(responseId: latestResponseId, text: text))
            }

        default:
            break
        }

        var toEmit: [VoiceCallEvent] = []
        var suppressed = false
        lock.lock()
        let wasHolding = replyGate.holding
        let prevItem = replyGate.item
        replyGate.onEvent(event)
        applyReplyFlushLocked()
        if wasHolding && !replyGate.holding {
            if replyGate.confirmed && !waitingItems.isEmpty {
                for h in waitingItems {
                    switch h {
                    case .audio(let pcm): queuePcmLocked(pcm)
                    case .event(let ev): toEmit.append(ev)
                    }
                }
            }
            waitingItems.removeAll()
            waitingBytes = 0
        }
        if kind == "hatch.voice.input_suppressed" && prevItem != nil && replyGate.item == nil {
            suppressed = true
        }
        lock.unlock()

        for ev in toEmit { onEvent(ev) }
        if suppressed { onEvent(.inputSuppressed) }

        if let pcm = Self.extractAudio(from: event), !pcm.isEmpty {
            let allZero = pcm.allSatisfy { $0 == 0 }
            lock.lock()
            if allZero && playbackBytes == 0 && waitingBytes == 0 {
                if ready {
                    _ = replyGate.audioVerdict(event)
                    applyReplyFlushLocked()
                }
                lock.unlock()
                return
            }
            let verdict = replyGate.audioVerdict(event)
            applyReplyFlushLocked()
            switch verdict {
            case ReplyGate.verdictDrop:
                break
            case ReplyGate.verdictHold:
                if waitingBytes + pcm.count <= Self.maxPlaybackBytes {
                    waitingItems.append(.audio(pcm))
                    waitingBytes += pcm.count
                }
            default:
                queuePcmLocked(pcm)
            }
            lock.unlock()
        }
    }

    private func updateWorkingLocked(_ nowWorking: Bool) -> Bool {
        guard working != nowWorking else { return false }
        working = nowWorking
        return true
    }

    private func handleWords(_ ev: VoiceCallEvent) {
        lock.lock()
        let verdict = replyGate.wordsVerdict()
        if verdict == ReplyGate.verdictHold {
            waitingItems.append(.event(ev))
        }
        lock.unlock()
        if verdict == ReplyGate.verdictPlay {
            onEvent(ev)
        }
    }

    private func queuePcmLocked(_ pcm: Data) {
        guard playbackBytes + pcm.count <= Self.maxPlaybackBytes else { return }
        var offset = pcm.startIndex
        while offset < pcm.endIndex {
            let end = min(offset + Self.frameBytes, pcm.endIndex)
            let part = pcm.subdata(in: offset..<end)
            let audible = Self.pcmRms(part) >= 300
            playbackQueue.append(QueuedFrame(pcm: part, audible: audible))
            if audible {
                audibleFrames += 1
                if halfDuplex { micEpoch += 1 }
            }
            offset = end
        }
        playbackBytes += pcm.count
    }

    private func applyReplyFlushLocked() {
        let flush = replyGate.takeFlush()
        if flush.playing {
            flushAllPlaybackLocked()
        } else if flush.waiting {
            waitingItems.removeAll()
            waitingBytes = 0
        }
    }

    private func flushAllPlayback() {
        lock.lock()
        let had = !playbackQueue.isEmpty || (sinkRef?.queuedBytes ?? 0) > 0
        flushAllPlaybackLocked()
        lock.unlock()
        if had { onEvent(.playbackFlushed) }
    }

    private func flushAllPlaybackLocked() {
        waitingItems.removeAll()
        waitingBytes = 0
        playbackQueue.removeAll()
        playbackBytes = 0
        audibleFrames = 0
        playingUntilMs = 0
        _ = sinkRef?.flushPcm()
    }

    private func drainPlayback() {
        lock.lock()
        remoteEnded = true
        lock.unlock()
        let deadline = Self.nowMs() + 5200
        while Self.nowMs() < deadline {
            lock.lock()
            let hasQ = !playbackQueue.isEmpty
            let until = playingUntilMs
            lock.unlock()
            if !hasQ && (sinkRef?.queuedBytes ?? 0) <= 0 && Self.nowMs() >= until {
                break
            }
            Thread.sleep(forTimeInterval: 0.04)
        }
    }

    private func isSpeakingOrOpen() -> Bool {
        lock.lock()
        let flag = audibleFrames > 0 || replyGate.openResponse != nil
        let until = playingUntilMs
        lock.unlock()
        return flag || (sinkRef?.queuedBytes ?? 0) > 0 || Self.nowMs() < until
    }

    private func inputLoop(source: VoicePcmSource) {
        readySem.wait()
        let activity = SpeechActivity(frameMs: Self.frameMs)
        var nextSendMs = Self.nowMs()
        while !isRemoteEnded() {
            guard let frame = source.nextFrame(timeout: 0.1) else {
                continue
            }
            if isMicGated() {
                activity.reset()
                onEvent(.audioLevel(micRms: 0, speaking: true))
                continue
            }
            lock.lock()
            let epochSnap = micEpoch
            lock.unlock()

            let rms = Self.pcmRms(frame)
            onEvent(.audioLevel(micRms: rms, speaking: isSpeakingOrOpen()))
            if activity.update(rms: rms) {
                silenceTimer.speech()
            }

            let backlog = source.backlogBytes()
            if backlog != nil {
                let sleepMs = nextSendMs - Self.nowMs()
                if sleepMs > 0 {
                    Thread.sleep(forTimeInterval: Double(sleepMs) / 1000.0)
                }
            }

            lock.lock()
            let changedEpoch = (epochSnap != micEpoch)
            lock.unlock()
            if changedEpoch || isMicGated() { continue }

            let event: [String: Any] = [
                "type": "input_audio_buffer.append",
                "audio": frame.base64EncodedString(),
                "send_timestamp_ms": Self.nowMs(),
            ]
            do {
                try sendEvent(event)
            } catch {
                if !isRemoteEnded() {
                    requestHangup(reason: "error")
                }
                return
            }

            let durMs = Int64((frame.count * 1000) / (Self.sampleRate * 2))
            if let bl = backlog {
                let step = (bl > Self.frameBytes) ? Int64(Double(durMs) / Self.catchUpRate) : durMs
                nextSendMs = max(nextSendMs + step, Self.nowMs() - durMs)
            } else {
                nextSendMs = Self.nowMs() + durMs
            }
        }
    }

    private func playLoop() {
        var reportedSpeaking = false
        var burstActive = false
        var bufferWaitStartedMs: Int64 = 0

        while true {
            lock.lock()
            let ended = remoteEnded
            let queuedCount = playbackQueue.count
            lock.unlock()

            if ended && queuedCount == 0 { break }

            guard let sink = sinkRef, queuedCount > 0 else {
                let speaking = isSpeakingOrOpen()
                if reportedSpeaking && !speaking {
                    reportedSpeaking = false
                    burstActive = false
                    bufferWaitStartedMs = 0
                    onEvent(.audioLevel(micRms: 0, speaking: false))
                } else if !speaking {
                    burstActive = false
                    bufferWaitStartedMs = 0
                }
                Thread.sleep(forTimeInterval: 0.01)
                continue
            }

            // Hold playback briefly when starting from idle so the first syllable does not underrun.
            if !burstActive && !ended {
                let now = Self.nowMs()
                if bufferWaitStartedMs == 0 {
                    bufferWaitStartedMs = now
                }
                if queuedCount < Self.prebufferFrames && (now - bufferWaitStartedMs) < Self.prebufferMaxWaitMs {
                    Thread.sleep(forTimeInterval: 0.01)
                    continue
                }
            }

            var merged = Data()
            var anyAudible = false
            var taken = false

            if !burstActive && sink.queuedBytes == 0 {
                merged.append(Data(count: Self.leadInSilenceBytes))
            }

            let maxBatch = burstActive ? 1 : max(1, min(queuedCount, Self.prebufferFrames))
            lock.lock()
            let peekSize = playbackQueue.prefix(maxBatch).reduce(0) { $0 + $1.pcm.count }
            if sink.queuedBytes + merged.count + peekSize <= sink.queueCapacityBytes {
                var drained = 0
                while drained < maxBatch && !playbackQueue.isEmpty {
                    let removed = playbackQueue.removeFirst()
                    playbackBytes -= removed.pcm.count
                    if removed.audible {
                        audibleFrames -= 1
                        anyAudible = true
                    }
                    merged.append(removed.pcm)
                    drained += 1
                    taken = true
                }
            }
            lock.unlock()

            guard taken else {
                Thread.sleep(forTimeInterval: 0.01)
                continue
            }

            burstActive = true
            bufferWaitStartedMs = 0
            let pendingBytes = sink.writePcm(merged)
            let heldMs = Int64((pendingBytes * 1000) / (Self.sampleRate * 2))
            if anyAudible {
                lock.lock()
                playingUntilMs = max(playingUntilMs, Self.nowMs() + heldMs + Self.settleMs)
                lock.unlock()
                reportedSpeaking = true
                onEvent(.audioLevel(micRms: 0, speaking: true))
            }
        }
    }

    private func watchdogLoop(startedMs: Int64) {
        let readyDeadline = startedMs + 35_000
        let overallMs = Int64(overallTimeoutSec * 1000.0)
        while !isRemoteEnded() {
            let now = Self.nowMs()
            if now - startedMs >= overallMs {
                requestHangup(reason: "overall_timeout")
                return
            }
            if !isReady() && now >= readyDeadline {
                requestHangup(reason: "ready_timeout")
                return
            }
            lock.lock()
            let thinking = working || !activeTurns.isEmpty
            let held = heldByServer
            lock.unlock()
            if isReady() && silenceTimer.expired(hold: thinking || held || isSpeakingOrOpen()) {
                requestHangup(reason: "idle_timeout")
                return
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    private func cleanupRemoteCall() {
        lock.lock()
        let admitted = admissionSent
        let s = stream
        lock.unlock()
        if admitted && session.isReadyAndOpen {
            let endedAt = max(Date(), startedAt.addingTimeInterval(0.001))
            let bodyObj: [String: Any] = [
                "call_id": callId,
                "call_started_at": Self.isoFormatter.string(from: startedAt),
                "call_ended_at": Self.isoFormatter.string(from: endedAt),
            ]
            if let body = try? JSONSerialization.data(withJSONObject: bodyObj, options: []) {
                _ = try? session.request(
                    method: "POST",
                    path: "/voice/end-call",
                    body: body,
                    headers: [NoiseHeader(key: "Content-Type", value: "application/json")],
                    timeout: 4.5
                )
            }
        }
        s?.close()
    }

    private func isRemoteEnded() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return remoteEnded
    }

    private func isReady() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return ready
    }
}
