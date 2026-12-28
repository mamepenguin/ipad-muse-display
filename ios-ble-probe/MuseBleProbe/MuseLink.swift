import Foundation

struct MuseVmEntry {
    let vmUrl: String
    let vmAuthToken: String
    let vmName: String
    let vmId: String
    let isDefault: Bool
}

struct WakeVmAnswer {
    let status: Int?
    let retryAfterSeconds: Double?
    let bodyPreview: String
}

struct TokenRefreshAnswer {
    let accessToken: String?
    let refreshToken: String?
    let status: Int?
}

enum MuseApi {
    static let fetchPath = "/fetch_vms"
    static let refreshPath = "/device_token/refresh"
    static let wakePath = "/vm/wake"
    static let noAnswer = 0

    static func vmSessionId(_ vm: MuseVmEntry) -> String {
        if !vm.vmId.isEmpty { return vm.vmId }
        guard let schemeRange = vm.vmUrl.range(of: "://") else { return "" }
        let hostPart = vm.vmUrl[schemeRange.upperBound...]
        guard let dot = hostPart.firstIndex(of: ".") else { return "" }
        let label = String(hostPart[..<dot])
        guard !label.isEmpty else { return "" }
        let ok = label.unicodeScalars.allSatisfy { s in
            (s.value >= 0x41 && s.value <= 0x5A) ||
            (s.value >= 0x61 && s.value <= 0x7A) ||
            (s.value >= 0x30 && s.value <= 0x39) ||
            s.value == 0x2D
        }
        return ok ? label : ""
    }

    static func selectVm(_ vms: [MuseVmEntry], preferredVmId: String?) -> MuseVmEntry? {
        if let pref = preferredVmId, !pref.isEmpty {
            if let match = vms.first(where: { vmSessionId($0) == pref }) {
                return match
            }
        }
        return vms.first(where: { $0.isDefault }) ?? vms.first
    }

    static func mayHaveRotated(status: Int?) -> Bool {
        guard let status = status else { return false }
        if (300...499).contains(status) || status == 503 { return false }
        return status == noAnswer || status >= 500
    }

    static func fetchVms(accessToken: String, apiRoot: String = ServerHosts.defaultApiBase) -> (vms: [MuseVmEntry], status: Int?) {
        guard let url = URL(string: apiRoot.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + fetchPath) else {
            return ([], nil)
        }
        var req = URLRequest(url: url, timeoutInterval: 15.0)
        req.httpMethod = "GET"
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue("1.0.0", forHTTPHeaderField: "X-API-Version")
        req.setValue(MuseApiClient.userAgent, forHTTPHeaderField: "User-Agent")

        let (data, status) = performRequest(req)
        guard let code = status else { return ([], nil) }
        guard (200...299).contains(code), let data = data,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return ([], code)
        }
        if let t = root["error_title"] as? String, !t.isEmpty { return ([], code) }
        if let c = root["backend_error_code"] as? String, !c.isEmpty { return ([], code) }
        guard let arr = root["vm_list"] as? [[String: Any]] else { return ([], code) }

        var list: [MuseVmEntry] = []
        for entry in arr {
            let vmUrl = (entry["vm_ws_url"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? (entry["vm_url"] as? String) ?? ""
            let token = (entry["vm_auth_token"] as? String) ?? ""
            if !vmUrl.isEmpty && !token.isEmpty {
                list.append(MuseVmEntry(
                    vmUrl: vmUrl,
                    vmAuthToken: token,
                    vmName: (entry["vm_name"] as? String) ?? "",
                    vmId: (entry["vm_id"] as? String) ?? "",
                    isDefault: (entry["default"] as? Bool) ?? false
                ))
            }
        }
        return (list, code)
    }

    static func wakeVm(accessToken: String, vmId: String, apiRoot: String = ServerHosts.defaultApiBase) -> WakeVmAnswer {
        guard let url = URL(string: apiRoot.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + wakePath) else {
            return WakeVmAnswer(status: nil, retryAfterSeconds: nil, bodyPreview: "invalid_url")
        }
        var req = URLRequest(url: url, timeoutInterval: 15.0)
        req.httpMethod = "POST"
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue("1.0.0", forHTTPHeaderField: "X-API-Version")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(MuseApiClient.userAgent, forHTTPHeaderField: "User-Agent")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["vm_id": vmId], options: [])

        let (data, status, retryAfter) = performRequestWithRetryHeader(req)
        let preview = data.flatMap { String(data: $0.prefix(180), encoding: .utf8) }?
            .replacingOccurrences(of: "\n", with: " ") ?? ""
        return WakeVmAnswer(status: status, retryAfterSeconds: retryAfter, bodyPreview: preview)
    }

    static func refreshDeviceToken(
        refreshToken: String,
        deviceId: String,
        apiRoot: String = ServerHosts.defaultApiBase,
        sdkToken: String? = nil
    ) -> TokenRefreshAnswer {
        guard let url = URL(string: apiRoot.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + refreshPath) else {
            return TokenRefreshAnswer(accessToken: nil, refreshToken: nil, status: nil)
        }
        let rawRefresh = refreshToken.split(separator: ":").last.map(String.init) ?? refreshToken
        var body: [String: Any] = ["device_id": deviceId]
        if let st = sdkToken?.trimmingCharacters(in: .whitespacesAndNewlines), !st.isEmpty {
            body["sdk_token"] = st
        }
        var req = URLRequest(url: url, timeoutInterval: 15.0)
        req.httpMethod = "POST"
        req.setValue("Bearer hatch_refresh:\(rawRefresh)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(MuseApiClient.userAgent, forHTTPHeaderField: "User-Agent")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [])

        let (data, status) = performRequest(req)
        guard let code = status else { return TokenRefreshAnswer(accessToken: nil, refreshToken: nil, status: nil) }
        guard (200...299).contains(code) else {
            return TokenRefreshAnswer(accessToken: nil, refreshToken: nil, status: code)
        }
        guard let data = data,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return TokenRefreshAnswer(accessToken: nil, refreshToken: nil, status: noAnswer)
        }
        let payload = (root["payload"] as? [String: Any]) ?? root
        let newAccess = (payload["access_token"] as? String) ?? ""
        let newRefresh = (payload["refresh_token"] as? String) ?? ""
        if !newAccess.isEmpty && !newRefresh.isEmpty {
            return TokenRefreshAnswer(accessToken: newAccess, refreshToken: newRefresh, status: 200)
        }
        return TokenRefreshAnswer(accessToken: nil, refreshToken: nil, status: noAnswer)
    }

    private static func performRequest(_ request: URLRequest) -> (Data?, Int?) {
        let (data, status, _) = performRequestWithRetryHeader(request)
        return (data, status)
    }

    private static let sharedRedirectDelegate = SameOriginRedirectDelegate()
    private static let sharedSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config, delegate: sharedRedirectDelegate, delegateQueue: nil)
    }()

    private static func performRequestWithRetryHeader(_ request: URLRequest) -> (Data?, Int?, Double?) {
        let sem = DispatchSemaphore(value: 0)
        var outData: Data?
        var outStatus: Int?
        var outRetry: Double?

        let task = sharedSession.dataTask(with: request) { data, response, _ in
            defer { sem.signal() }
            if let http = response as? HTTPURLResponse {
                outStatus = http.statusCode
                outData = data
                if http.statusCode == 429 || http.statusCode == 503 {
                    if let raw = http.allHeaderFields["Retry-After"] as? String,
                       let sec = Double(raw.trimmingCharacters(in: .whitespaces)) {
                        outRetry = min(max(sec, 0), 86400)
                    }
                }
            }
        }
        task.resume()
        _ = sem.wait(timeout: .now() + 20.0)
        return (outData, outStatus, outRetry)
    }
}

enum ControlFraming {
    static let maxInboundMessage = 4 * 1024 * 1024

    static func encodeMessage(_ obj: [String: Any]) throws -> Data {
        let raw = try JSONSerialization.data(withJSONObject: obj, options: [])
        var lenLE = UInt32(raw.count).littleEndian
        var out = Data(capacity: 4 + raw.count)
        withUnsafeBytes(of: &lenLE) { out.append(contentsOf: $0) }
        out.append(raw)
        return out
    }

    final class Decoder {
        private var buffer = Data()

        func feed(_ chunk: Data) throws -> [[String: Any]] {
            buffer.append(chunk)
            var result: [[String: Any]] = []
            var offset = 0
            while buffer.count - offset >= 4 {
                let s = buffer.startIndex + offset
                let len = Int(UInt32(buffer[s]) |
                    (UInt32(buffer[s + 1]) << 8) |
                    (UInt32(buffer[s + 2]) << 16) |
                    (UInt32(buffer[s + 3]) << 24))
                guard len >= 0 && len <= ControlFraming.maxInboundMessage else {
                    buffer.removeAll()
                    throw NoiseError.protocolFailure("Control message too large: \(len)")
                }
                guard buffer.count - offset >= 4 + len else { break }
                offset += 4
                if len > 0 {
                    let start = buffer.startIndex + offset
                    let slice = buffer.subdata(in: start..<(start + len))
                    offset += len
                    if let obj = (try? JSONSerialization.jsonObject(with: slice)) as? [String: Any] {
                        result.append(obj)
                    }
                }
            }
            if offset > 0 {
                buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + offset))
            }
            return result
        }
    }
}

final class DuplexNoiseStream {
    let streamId: Int64
    private let service: NoiseServiceType
    private weak var session: LinkSession?

    private let lock = NSLock()
    private var chunks: [Data] = []
    private var closed = false
    private var inputClosed = false
    private var streamError: Error?
    private var responseStatus: Int32?
    private let responseSem = DispatchSemaphore(value: 0)
    private var responseSignaled = false
    private let chunkSem = DispatchSemaphore(value: 0)

    init(session: LinkSession, streamId: Int64, service: NoiseServiceType = .daemon) {
        self.session = session
        self.streamId = streamId
        self.service = service
    }

    func onFrame(_ value: ServiceFrameValue) {
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        var shouldSignalResp = false
        var shouldSignalChunk = false
        switch value {
        case let .response(status, _, body, endBody):
            responseStatus = status
            if !responseSignaled {
                responseSignaled = true
                shouldSignalResp = true
            }
            if !body.isEmpty {
                chunks.append(body)
                shouldSignalChunk = true
            }
            if endBody {
                closed = true
                shouldSignalChunk = true
            }
        case let .bodyChunk(data, endBody):
            if !data.isEmpty {
                if chunks.count < 256 {
                    chunks.append(data)
                    shouldSignalChunk = true
                } else {
                    streamError = NoiseError.protocolFailure("Response stream buffer full")
                    closed = true
                    shouldSignalChunk = true
                }
            }
            if endBody {
                closed = true
                shouldSignalChunk = true
            }
        case let .reset(code, reason):
            streamError = NoiseError.protocolFailure("Stream reset: \(code) \(reason)")
            closed = true
            if !responseSignaled {
                responseSignaled = true
                shouldSignalResp = true
            }
            shouldSignalChunk = true
        case .request:
            break
        }
        lock.unlock()
        if shouldSignalResp { responseSem.signal() }
        if shouldSignalChunk { chunkSem.signal() }
    }

    func fail(_ error: Error) {
        lock.lock()
        if streamError == nil { streamError = error }
        closed = true
        let sigResp = !responseSignaled
        responseSignaled = true
        lock.unlock()
        if sigResp { responseSem.signal() }
        chunkSem.signal()
    }

    func waitResponse(timeout: TimeInterval = 20.0) throws -> Int32 {
        guard responseSem.wait(timeout: .now() + timeout) == .success else {
            throw NoiseError.protocolFailure("Response timeout")
        }
        lock.lock()
        let status = responseStatus
        let err = streamError
        lock.unlock()
        if let err = err { throw err }
        guard let st = status, (200...299).contains(st) else {
            throw NoiseError.protocolFailure("Request refused: HTTP \(status ?? 0)")
        }
        return st
    }

    func readChunk(timeout: TimeInterval = 0.5) throws -> (data: Data?, eof: Bool) {
        while true {
            lock.lock()
            if !chunks.isEmpty {
                let first = chunks.removeFirst()
                lock.unlock()
                return (first, false)
            }
            if let err = streamError {
                lock.unlock()
                throw err
            }
            if closed {
                lock.unlock()
                return (nil, true)
            }
            lock.unlock()

            if chunkSem.wait(timeout: .now() + timeout) == .timedOut {
                return (nil, false)
            }
        }
    }

    func sendBody(_ data: Data, endBody: Bool = false) throws {
        lock.lock()
        let canSend = !closed && !inputClosed
        if endBody { inputClosed = true }
        lock.unlock()
        guard canSend else { throw NoiseError.protocolFailure("Stream input already closed") }
        guard data.count <= 65536 else { throw NoiseError.protocolFailure("Chunk exceeds 64 KiB") }
        guard let session = session else { throw NoiseError.protocolFailure("Session gone") }
        try session.sendStreamChunk(streamId: streamId, data: data, service: service, endBody: endBody)
    }

    func close() {
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        closed = true
        lock.unlock()
        chunkSem.signal()
        try? session?.sendStreamReset(streamId: streamId, service: service, reason: "client closed stream")
        session?.removeStream(streamId)
    }
}

enum LinkOutcome: String {
    case closed
    case authRejected
    case forbidden
    case unreachable
    case unpaired
    case stopped
}

struct DeviceDescription {
    let nodeId: String
    let displayName: String
    let version: String
    let modelId: String
    let modelName: String
    let guide: String
    let commands: [String: [String: Any]]

    func registerMessage(requestId: String) -> [String: Any] {
        var cmds = commands
        cmds["device.guide"] = [
            "description": "Return the Markdown guide describing this iPad mini 2 Muse gadget.",
            "required": [String: Any](),
            "optional": [String: Any](),
        ]
        let params: [String: Any] = [
            "node_id": nodeId,
            "display_name": displayName,
            "platform": "linux",
            "version": version,
            "device_family": "gadget",
            "model_id": modelId,
            "metadata": ["model_name": modelName],
            "is_wakeup_supported": false,
            "commands_v2": cmds,
        ]
        return [
            "type": "req",
            "id": requestId,
            "method": "link.register",
            "params": params,
        ]
    }
}

final class LinkSession {
    private let noiseHost: String
    private let vmId: String
    private let vmAuthToken: String
    private let device: DeviceDescription
    private let registerDevice: Bool
    private let appId: String?
    private let onRegistered: (String?) -> Void
    private let onLog: (String) -> Void
    private let onCommand: (String, [String: Any]) -> [String: Any]

    private let stateLock = NSLock()
    private let sendLock = NSLock()
    private var ws: MuseWebSocket?
    private var transport: NoiseTransport?
    private var streams: [Int64: DuplexNoiseStream] = [:]
    private var bufferedCalls: [Int64: BufferedCall] = [:]
    private var controlStreamId: Int64 = 0
    private var registerReqId = ""
    private let controlDecoder = ControlFraming.Decoder()
    private let ioQueue = DispatchQueue(label: "muse.link.io", qos: .userInitiated)
    private let outcomeSem = DispatchSemaphore(value: 0)
    private var finalOutcome: LinkOutcome?
    private var handshaking = true
    private var handshakeBuf: [Data] = []
    private let handshakeSem = DispatchSemaphore(value: 0)
    private let readySem = DispatchSemaphore(value: 0)
    private var readySignaled = false
    private var stopped = false
    private(set) var museName: String?

    var isReadyAndOpen: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return !stopped && !handshaking && transport != nil && finalOutcome == nil
    }

    private final class BufferedCall {
        var status: Int32 = 0
        var headers: [NoiseHeader] = []
        var body = Data()
        var error: Error?
        let sem = DispatchSemaphore(value: 0)
        var done = false
    }

    init(
        noiseHost: String,
        vmId: String,
        vmAuthToken: String,
        device: DeviceDescription,
        registerDevice: Bool = true,
        appId: String? = nil,
        onRegistered: @escaping (String?) -> Void,
        onLog: @escaping (String) -> Void,
        onCommand: @escaping (String, [String: Any]) -> [String: Any]
    ) {
        self.noiseHost = noiseHost
        self.vmId = vmId
        self.vmAuthToken = vmAuthToken
        self.device = device
        self.registerDevice = registerDevice
        self.appId = appId
        self.onRegistered = onRegistered
        self.onLog = onLog
        self.onCommand = onCommand
    }

    private func buildNoiseURL() -> URL? {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=")
        let encoded = vmId.addingPercentEncoding(withAllowedCharacters: allowed) ?? vmId
        var base = "wss://\(noiseHost)/v1/noise?vm_id=\(encoded)"
        if let appId = appId, !appId.isEmpty {
            let encodedApp = appId.addingPercentEncoding(withAllowedCharacters: allowed) ?? appId
            base += "&app_id=\(encodedApp)"
        }
        return URL(string: base)
    }

    func waitReady(timeout: TimeInterval = 20.0) -> Bool {
        if isReadyAndOpen { return true }
        _ = readySem.wait(timeout: .now() + timeout)
        return isReadyAndOpen
    }

    func stop() {
        stateLock.lock()
        stopped = true
        let socket = ws
        stateLock.unlock()
        socket?.close()
        finish(.stopped)
    }

    func runBlocking() -> LinkOutcome {
        guard let url = buildNoiseURL() else {
            return .closed
        }
        let openSem = DispatchSemaphore(value: 0)
        var openStatus = 0
        let socket = MuseWebSocket(url: url, headers: [
            "Authorization": "Bearer \(vmAuthToken)",
            "User-Agent": MuseApiClient.userAgent,
        ])
        self.ws = socket

        socket.onOpen = { status in
            openStatus = status
            openSem.signal()
        }
        socket.onHandshakeError = { [weak self] code, preview in
            if !preview.isEmpty {
                self?.onLog("WS HTTP \(code) body: \(preview)")
            }
        }
        socket.onBinary = { [weak self] data in
            self?.handleInboundBinary(data)
        }
        socket.onClose = { [weak self] err in
            guard let self = self else { return }
            if openStatus == 0 {
                openSem.signal()
            }
            self.handshakeSem.signal()
            if let err = err {
                self.onLog("WS closed: \(err.localizedDescription)")
            }
            self.finish(self.stopped ? .stopped : .closed)
        }
        socket.connect()

        guard openSem.wait(timeout: .now() + 20.0) == .success else {
            socket.close()
            return .closed
        }
        if openStatus == 401 {
            onLog("WS upgrade HTTP 401 (host=\(noiseHost))")
            socket.close(); return .authRejected
        }
        if openStatus == 403 {
            onLog("WS upgrade HTTP 403 (host=\(noiseHost))")
            socket.close(); return .forbidden
        }
        if [502, 503, 504].contains(openStatus) {
            onLog("WS upgrade HTTP \(openStatus) (host=\(noiseHost))")
            socket.close(); return .unreachable
        }
        guard openStatus == 101 else {
            onLog("WS upgrade HTTP \(openStatus) (host=\(noiseHost))")
            socket.close(); return .closed
        }

        // Noise XX handshake
        do {
            let initiator = NoiseXX.Initiator()
            initiator.initialize()
            let msg1 = try initiator.writeMessage1()
            guard sendRawBinarySync(msg1, on: socket) else { socket.close(); return .closed }

            guard handshakeSem.wait(timeout: .now() + 20.0) == .success else {
                socket.close()
                return .closed
            }
            stateLock.lock()
            let msg2 = handshakeBuf.isEmpty ? nil : handshakeBuf.removeFirst()
            stateLock.unlock()
            guard let msg2Data = msg2 else { socket.close(); return .closed }

            _ = try initiator.readMessage2(msg2Data)
            let msg3 = try initiator.writeMessage3()
            guard sendRawBinarySync(msg3, on: socket) else { socket.close(); return .closed }
            let pair = try initiator.split()

            stateLock.lock()
            self.transport = NoiseTransport(sendCipher: pair.send, recvCipher: pair.recv)
            self.handshaking = false
            let backlog = self.handshakeBuf
            self.handshakeBuf.removeAll()
            let shouldSignalReady = !self.readySignaled
            self.readySignaled = true
            stateLock.unlock()

            if registerDevice {
                try openControlStream()
                onLog("Noise XX established; link.register sent")
            } else {
                onLog("Voice Noise XX established (app_id=\(appId ?? "none"))")
            }
            if shouldSignalReady { readySem.signal() }

            for extra in backlog {
                handleInboundBinary(extra)
            }
        } catch {
            onLog("Noise XX handshake failed: \(error)")
            socket.close()
            return .closed
        }

        outcomeSem.wait()
        cleanupAll()
        stateLock.lock()
        let result = finalOutcome ?? .closed
        stateLock.unlock()
        return result
    }

    private func sendRawBinarySync(_ data: Data, on socket: MuseWebSocket) -> Bool {
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        socket.sendBinary(data) { success in
            ok = success
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 10.0)
        return ok
    }

    private func openControlStream() throws {
        let enc = try sendEncryptedFrames { t in
            try t.startStreamRequest(method: "POST", path: "/api/gadget/control", service: .gadget)
        }
        stateLock.lock()
        controlStreamId = enc.streamId
        registerReqId = UUID().uuidString.lowercased()
        let reqId = registerReqId
        stateLock.unlock()

        let reg = device.registerMessage(requestId: reqId)
        let payload = try ControlFraming.encodeMessage(reg)
        try sendEncryptedList { t in
            try t.encryptBodyChunk(streamId: enc.streamId, data: payload, service: .gadget, endBody: false)
        }
    }

    private func handleInboundBinary(_ data: Data) {
        stateLock.lock()
        if handshaking {
            handshakeBuf.append(data)
            stateLock.unlock()
            handshakeSem.signal()
            return
        }
        guard let t = transport else {
            stateLock.unlock()
            return
        }
        let ctrlId = controlStreamId
        stateLock.unlock()

        do {
            guard let frame = try t.decryptFrame(data), let value = frame.value else { return }
            let sid = frame.streamId

            if registerDevice && sid == ctrlId {
                switch value {
                case let .response(status, _, body, _):
                    if !(200...299).contains(status) {
                        onLog("Control stream HTTP \(status)")
                        finish(.closed)
                        return
                    }
                    if !body.isEmpty { try handleControlBytes(body) }
                case let .bodyChunk(chunk, endBody):
                    if !chunk.isEmpty { try handleControlBytes(chunk) }
                    if endBody { finish(.closed) }
                case .reset:
                    finish(.closed)
                case .request:
                    break
                }
                return
            }

            stateLock.lock()
            let stream = streams[sid]
            let call = bufferedCalls[sid]
            stateLock.unlock()

            if let stream = stream {
                stream.onFrame(value)
                return
            }

            if let call = call {
                switch value {
                case let .response(status, headers, body, endBody):
                    call.status = status
                    call.headers = headers
                    if !body.isEmpty { call.body.append(body) }
                    if endBody { completeBufferedCall(sid: sid, call: call) }
                case let .bodyChunk(chunk, endBody):
                    if !chunk.isEmpty {
                        if call.body.count + chunk.count > 1024 * 1024 {
                            call.error = NoiseError.protocolFailure("Response exceeded 1 MiB")
                            completeBufferedCall(sid: sid, call: call)
                            return
                        }
                        call.body.append(chunk)
                    }
                    if endBody { completeBufferedCall(sid: sid, call: call) }
                case .reset:
                    call.error = NoiseError.protocolFailure("Request reset")
                    completeBufferedCall(sid: sid, call: call)
                case .request:
                    break
                }
            }
        } catch {
            onLog("Noise decrypt error: \(error)")
            finish(.closed)
        }
    }

    private func completeBufferedCall(sid: Int64, call: BufferedCall) {
        stateLock.lock()
        bufferedCalls.removeValue(forKey: sid)
        let shouldSignal = !call.done
        call.done = true
        stateLock.unlock()
        if shouldSignal { call.sem.signal() }
    }

    private func handleControlBytes(_ bytes: Data) throws {
        let msgs = try controlDecoder.feed(bytes)
        for msg in msgs {
            let method = (msg["method"] as? String) ?? ""
            let event = (msg["event"] as? String) ?? ""
            let id = (msg["id"] as? String) ?? ""

            if id == registerReqId && method.isEmpty {
                let hasErr = msg["error"] != nil && !(msg["error"] is NSNull)
                let okField = (msg["ok"] as? Bool) ?? true
                if !hasErr && okField {
                    onRegistered(museName)
                    ioQueue.async { [weak self] in
                        self?.fetchMuseName()
                    }
                }
            } else if event == "link.unpaired" || event == "node.unpaired" || method == "link.unpaired" {
                finish(.unpaired)
                return
            } else if method == "link.invoke" {
                let nested = msg["params"] as? [String: Any]
                let cmdName: String
                if let direct = msg["command"] as? String, !direct.isEmpty {
                    cmdName = direct
                } else {
                    cmdName = (nested?["command"] as? String) ?? (nested?["name"] as? String) ?? ""
                }
                let args: [String: Any]
                if msg["command"] != nil {
                    args = (msg["params"] as? [String: Any]) ?? [:]
                } else {
                    args = (nested?["params"] as? [String: Any]) ?? (nested?["arguments"] as? [String: Any]) ?? [:]
                }
                ioQueue.async { [weak self] in
                    self?.handleInvoke(id: id, command: cmdName, args: args)
                }
            }
        }
    }

    private func handleInvoke(id: String, command: String, args: [String: Any]) {
        guard !id.isEmpty else { return }
        let res: [String: Any]
        if command == "device.guide" {
            res = [
                "ok": true,
                "payload": [
                    "format": "markdown",
                    "guide": device.guide,
                ],
            ]
        } else {
            res = onCommand(command, args)
        }
        let ok = (res["ok"] as? Bool) ?? false
        var reply: [String: Any] = [
            "method": "link.result",
            "id": id,
            "ok": ok,
        ]
        if ok {
            reply["payload"] = res["payload"] ?? [String: Any]()
        } else {
            reply["error"] = (res["error"] as? String) ?? "command failed"
        }
        if let encoded = try? ControlFraming.encodeMessage(reply) {
            stateLock.lock()
            let ctrlId = controlStreamId
            stateLock.unlock()
            try? sendEncryptedList { t in
                try t.encryptBodyChunk(streamId: ctrlId, data: encoded, service: .gadget, endBody: false)
            }
        }
    }

    private func fetchMuseName() {
        do {
            let (status, body) = try request(
                method: "GET",
                path: "/api/gadget/me",
                headers: [
                    NoiseHeader(key: "x-request-id", value: UUID().uuidString.lowercased()),
                    NoiseHeader(key: "x-app-id", value: "musegadget"),
                ],
                service: .gadget,
                timeout: 15.0
            )
            if (200...299).contains(status),
               let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
               let name = ((json["result"] as? [String: Any])?["muse_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !name.isEmpty {
                stateLock.lock()
                self.museName = name
                stateLock.unlock()
                onRegistered(name)
            }
        } catch {
            // Non-fatal metadata fetch
        }
    }

    func request(
        method: String,
        path: String,
        body: Data = Data(),
        headers: [NoiseHeader] = [],
        service: NoiseServiceType = .daemon,
        timeout: TimeInterval = 30.0
    ) throws -> (status: Int32, body: Data) {
        let reply = try requestWithHeaders(
            method: method, path: path, body: body, headers: headers, service: service, timeout: timeout
        )
        return (reply.status, reply.body)
    }

    func requestWithHeaders(
        method: String,
        path: String,
        body: Data = Data(),
        headers: [NoiseHeader] = [],
        service: NoiseServiceType = .daemon,
        timeout: TimeInterval = 30.0
    ) throws -> (status: Int32, headers: [NoiseHeader], body: Data) {
        let call = BufferedCall()
        var sid: Int64 = 0
        defer {
            if sid != 0 {
                stateLock.lock()
                bufferedCalls.removeValue(forKey: sid)
                stateLock.unlock()
            }
        }
        let enc = try sendEncryptedFrames { t in
            let e = try t.encryptHttpRequest(method: method, path: path, body: body, service: service, headers: headers)
            self.stateLock.lock()
            self.bufferedCalls[e.streamId] = call
            self.stateLock.unlock()
            return e
        }
        sid = enc.streamId
        guard call.sem.wait(timeout: .now() + timeout) == .success else {
            throw NoiseError.protocolFailure("Request timeout: \(path)")
        }
        if let err = call.error { throw err }
        return (call.status, call.headers, call.body)
    }

    func openStreamRequest(
        method: String,
        path: String,
        headers: [NoiseHeader] = [],
        service: NoiseServiceType = .daemon
    ) throws -> DuplexNoiseStream {
        var created: DuplexNoiseStream?
        _ = try sendEncryptedFrames { t in
            let enc = try t.startStreamRequest(method: method, path: path, service: service, headers: headers)
            let s = DuplexNoiseStream(session: self, streamId: enc.streamId, service: service)
            self.stateLock.lock()
            self.streams[enc.streamId] = s
            self.stateLock.unlock()
            created = s
            return enc
        }
        return created!
    }

    func sendStreamChunk(streamId: Int64, data: Data, service: NoiseServiceType, endBody: Bool) throws {
        try sendEncryptedList { t in
            try t.encryptBodyChunk(streamId: streamId, data: data, service: service, endBody: endBody)
        }
    }

    func sendStreamReset(streamId: Int64, service: NoiseServiceType, reason: String) throws {
        try sendEncryptedList { t in
            try t.encryptReset(streamId: streamId, service: service, reason: reason)
        }
    }

    func removeStream(_ streamId: Int64) {
        stateLock.lock()
        streams.removeValue(forKey: streamId)
        stateLock.unlock()
    }

    private func sendEncryptedFrames(_ build: (NoiseTransport) throws -> (streamId: Int64, frames: [Data])) throws -> (streamId: Int64, frames: [Data]) {
        sendLock.lock()
        defer { sendLock.unlock() }
        stateLock.lock()
        guard !stopped, let t = transport, let socket = ws else {
            stateLock.unlock()
            throw NoiseError.protocolFailure("LinkSession not connected")
        }
        stateLock.unlock()

        let enc = try build(t)
        for frame in enc.frames {
            guard sendRawBinarySync(frame, on: socket) else {
                throw NoiseError.protocolFailure("WebSocket send failed")
            }
        }
        return enc
    }

    private func sendEncryptedList(_ build: (NoiseTransport) throws -> [Data]) throws {
        sendLock.lock()
        defer { sendLock.unlock() }
        stateLock.lock()
        guard !stopped, let t = transport, let socket = ws else {
            stateLock.unlock()
            throw NoiseError.protocolFailure("LinkSession not connected")
        }
        stateLock.unlock()

        let frames = try build(t)
        for frame in frames {
            guard sendRawBinarySync(frame, on: socket) else {
                throw NoiseError.protocolFailure("WebSocket send failed")
            }
        }
    }

    private func finish(_ outcome: LinkOutcome) {
        stateLock.lock()
        let first = (finalOutcome == nil)
        if first { finalOutcome = outcome }
        let sigReady = !readySignaled
        readySignaled = true
        stateLock.unlock()
        if sigReady { readySem.signal() }
        if first {
            outcomeSem.signal()
        }
    }

    private func cleanupAll() {
        let err = NoiseError.protocolFailure("Noise session ended")
        stateLock.lock()
        let activeStreams = Array(streams.values)
        streams.removeAll()
        let activeCalls = Array(bufferedCalls.values)
        bufferedCalls.removeAll()
        let socket = ws
        ws = nil
        stateLock.unlock()

        for s in activeStreams { s.fail(err) }
        for c in activeCalls {
            if c.error == nil { c.error = err }
            if !c.done {
                c.done = true
                c.sem.signal()
            }
        }
        socket?.close()
    }
}
