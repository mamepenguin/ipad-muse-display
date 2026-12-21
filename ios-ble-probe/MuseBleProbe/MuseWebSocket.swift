import CommonCrypto
import Foundation
import Network

/// Minimal RFC 6455 binary WebSocket client built on Network.framework (iOS 12.0+).
final class MuseWebSocket {
    var onOpen: ((Int) -> Void)?
    var onHandshakeError: ((Int, String) -> Void)?
    var onBinary: ((Data) -> Void)?
    var onClose: ((Error?) -> Void)?

    private let url: URL
    private let headers: [String: String]
    private let queue = DispatchQueue(label: "muse.ws.client")
    private var connection: NWConnection?
    private var upgraded = false
    private var closed = false
    private var recvBuffer = Data()
    private var fragmentedOpcode: UInt8 = 0
    private var fragmentedPayload = Data()
    private var expectedAccept = ""
    private var pingTimer: DispatchSourceTimer?

    init(url: URL, headers: [String: String] = [:]) {
        self.url = url
        self.headers = headers
    }

    func connect() {
        guard let host = url.host else {
            onClose?(NSError(domain: "MuseWS", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid WebSocket URL"]))
            return
        }
        let isTLS = (url.scheme?.lowercased() == "wss")
        let portNum = UInt16(url.port ?? (isTLS ? 443 : 80))
        guard let port = NWEndpoint.Port(rawValue: portNum) else {
            onClose?(NSError(domain: "MuseWS", code: -2, userInfo: [NSLocalizedDescriptionKey: "Invalid port"]))
            return
        }

        let params: NWParameters = isTLS ? .tls : .tcp
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }

        let conn = NWConnection(host: NWEndpoint.Host(host), port: port, using: params)
        self.connection = conn

        conn.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                self.sendHandshake()
                self.receiveLoop()
            case .failed(let error):
                self.finish(error)
            case .cancelled:
                self.finish(nil)
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    func sendBinary(_ data: Data, completion: ((Bool) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self = self, self.upgraded, !self.closed, let conn = self.connection else {
                completion?(false)
                return
            }
            let frame = self.buildClientFrame(opcode: 0x02, payload: data)
            conn.send(content: frame, completion: .contentProcessed { err in
                completion?(err == nil)
            })
        }
    }

    func close() {
        queue.async { [weak self] in
            guard let self = self, !self.closed else { return }
            if self.upgraded, let conn = self.connection {
                let closeFrame = self.buildClientFrame(opcode: 0x08, payload: Data([0x03, 0xE8]))
                conn.send(content: closeFrame, completion: .contentProcessed { [weak self] _ in
                    self?.finish(nil)
                })
            } else {
                self.finish(nil)
            }
        }
    }

    private func sendHandshake() {
        let keyBytes = PairingCrypto.randomBytes(16)
        let wsKey = keyBytes.base64EncodedString()
        let acceptInput = wsKey + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        expectedAccept = Self.sha1Base64(Data(acceptInput.utf8))

        let path = url.path.isEmpty ? "/" : url.path
        let target = url.query.map { "\(path)?\($0)" } ?? path
        let hostHeader: String
        if let port = url.port {
            hostHeader = "\(url.host ?? ""):\(port)"
        } else {
            hostHeader = url.host ?? ""
        }

        var lines = [
            "GET \(target) HTTP/1.1",
            "Host: \(hostHeader)",
            "Upgrade: websocket",
            "Connection: Upgrade",
            "Sec-WebSocket-Key: \(wsKey)",
            "Sec-WebSocket-Version: 13",
        ]
        for (k, v) in headers {
            lines.append("\(k): \(v)")
        }
        lines.append("")
        lines.append("")
        let requestData = Data(lines.joined(separator: "\r\n").utf8)
        connection?.send(content: requestData, completion: .contentProcessed { [weak self] err in
            if let err = err {
                self?.finish(err)
            }
        })
    }

    private func receiveLoop() {
        guard !closed, let conn = connection else { return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self, !self.closed else { return }
            if let data = data, !data.isEmpty {
                self.recvBuffer.append(data)
                if !self.upgraded {
                    if !self.parseHandshakeResponse() { return }
                }
                if self.upgraded {
                    if !self.parseFrames() { return }
                }
            }
            if let error = error {
                self.finish(error)
                return
            }
            if isComplete {
                self.finish(nil)
                return
            }
            self.receiveLoop()
        }
    }

    private func parseHandshakeResponse() -> Bool {
        let sep = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard let range = recvBuffer.range(of: sep) else {
            if recvBuffer.count > 16384 {
                finish(NSError(domain: "MuseWS", code: -3, userInfo: [NSLocalizedDescriptionKey: "HTTP header too large"]))
                return false
            }
            return true
        }
        let headerData = recvBuffer.subdata(in: recvBuffer.startIndex..<range.lowerBound)
        recvBuffer.removeSubrange(recvBuffer.startIndex..<range.upperBound)

        guard let headerText = String(data: headerData, encoding: .utf8) else {
            finish(NSError(domain: "MuseWS", code: -4, userInfo: [NSLocalizedDescriptionKey: "Invalid HTTP header"]))
            return false
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else {
            finish(NSError(domain: "MuseWS", code: -5, userInfo: [NSLocalizedDescriptionKey: "Empty HTTP status"]))
            return false
        }
        let parts = statusLine.split(separator: " ")
        let statusCode = parts.count >= 2 ? (Int(parts[1]) ?? 0) : 0
        guard statusCode == 101 else {
            let bodyPreview = String(data: recvBuffer.prefix(200), encoding: .utf8)?
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ") ?? ""
            onHandshakeError?(statusCode, bodyPreview)
            onOpen?(statusCode)
            finish(nil)
            return false
        }

        var acceptValue = ""
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if name == "sec-websocket-accept" {
                    acceptValue = value
                }
            }
        }
        guard acceptValue == expectedAccept else {
            finish(NSError(domain: "MuseWS", code: -6, userInfo: [NSLocalizedDescriptionKey: "Invalid Sec-WebSocket-Accept"]))
            return false
        }

        upgraded = true
        startPingTimer()
        onOpen?(101)
        return true
    }

    private func parseFrames() -> Bool {
        while true {
            guard recvBuffer.count >= 2 else { return true }
            let s = recvBuffer.startIndex
            let b0 = recvBuffer[s]
            let b1 = recvBuffer[s + 1]
            let fin = (b0 & 0x80) != 0
            let opcode = b0 & 0x0F
            let masked = (b1 & 0x80) != 0
            var payloadLen = UInt64(b1 & 0x7F)
            var offset = 2

            if payloadLen == 126 {
                guard recvBuffer.count >= offset + 2 else { return true }
                payloadLen = (UInt64(recvBuffer[s + offset]) << 8) | UInt64(recvBuffer[s + offset + 1])
                offset += 2
            } else if payloadLen == 127 {
                guard recvBuffer.count >= offset + 8 else { return true }
                payloadLen = 0
                for i in 0..<8 {
                    payloadLen = (payloadLen << 8) | UInt64(recvBuffer[s + offset + i])
                }
                offset += 8
            }

            guard payloadLen <= 16 * 1024 * 1024 else {
                finish(NSError(domain: "MuseWS", code: -7, userInfo: [NSLocalizedDescriptionKey: "Frame too large"]))
                return false
            }

            var maskKey = Data()
            if masked {
                guard recvBuffer.count >= offset + 4 else { return true }
                maskKey = recvBuffer.subdata(in: (s + offset)..<(s + offset + 4))
                offset += 4
            }

            let totalLen = offset + Int(payloadLen)
            guard recvBuffer.count >= totalLen else { return true }
            var payload = recvBuffer.subdata(in: (s + offset)..<(s + totalLen))
            recvBuffer.removeSubrange(s..<(s + totalLen))

            if masked && !payload.isEmpty {
                for i in 0..<payload.count {
                    payload[payload.startIndex + i] ^= maskKey[maskKey.startIndex + (i % 4)]
                }
            }

            switch opcode {
            case 0x00: // continuation
                fragmentedPayload.append(payload)
                if fin {
                    let complete = fragmentedPayload
                    let op = fragmentedOpcode
                    fragmentedPayload = Data()
                    fragmentedOpcode = 0
                    if op == 0x02 {
                        onBinary?(complete)
                    } else if op == 0x01 {
                        finish(NSError(domain: "MuseWS", code: -8, userInfo: [NSLocalizedDescriptionKey: "Unexpected text frame"]))
                        return false
                    }
                }
            case 0x01: // text
                if fin {
                    finish(NSError(domain: "MuseWS", code: -8, userInfo: [NSLocalizedDescriptionKey: "Unexpected text frame"]))
                    return false
                }
                fragmentedOpcode = 0x01
                fragmentedPayload = payload
            case 0x02: // binary
                if fin {
                    onBinary?(payload)
                } else {
                    fragmentedOpcode = 0x02
                    fragmentedPayload = payload
                }
            case 0x08: // close
                finish(nil)
                return false
            case 0x09: // ping
                let pong = buildClientFrame(opcode: 0x0A, payload: payload)
                connection?.send(content: pong, completion: .idempotent)
            case 0x0A: // pong
                break
            default:
                break
            }
        }
    }

    private func buildClientFrame(opcode: UInt8, payload: Data) -> Data {
        var frame = Data(capacity: payload.count + 14)
        frame.append(0x80 | (opcode & 0x0F))
        let len = payload.count
        if len < 126 {
            frame.append(0x80 | UInt8(len))
        } else if len <= 0xFFFF {
            frame.append(0x80 | 126)
            frame.append(UInt8((len >> 8) & 0xFF))
            frame.append(UInt8(len & 0xFF))
        } else {
            frame.append(0x80 | 127)
            var be = UInt64(len).bigEndian
            withUnsafeBytes(of: &be) { frame.append(contentsOf: $0) }
        }
        let mask = PairingCrypto.randomBytes(4)
        frame.append(mask)
        if !payload.isEmpty {
            var masked = Data(count: payload.count)
            payload.withUnsafeBytes { pPtr in
                mask.withUnsafeBytes { mPtr in
                    masked.withUnsafeMutableBytes { outPtr in
                        let p = pPtr.bindMemory(to: UInt8.self).baseAddress!
                        let m = mPtr.bindMemory(to: UInt8.self).baseAddress!
                        let o = outPtr.bindMemory(to: UInt8.self).baseAddress!
                        for i in 0..<len {
                            o[i] = p[i] ^ m[i & 3]
                        }
                    }
                }
            }
            frame.append(masked)
        }
        return frame
    }

    private func startPingTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 20.0, repeating: 20.0)
        timer.setEventHandler { [weak self] in
            guard let self = self, self.upgraded, !self.closed, let conn = self.connection else { return }
            let ping = self.buildClientFrame(opcode: 0x09, payload: Data())
            conn.send(content: ping, completion: .idempotent)
        }
        timer.resume()
        pingTimer = timer
    }

    private func finish(_ error: Error?) {
        if closed { return }
        closed = true
        pingTimer?.cancel()
        pingTimer = nil
        connection?.cancel()
        connection = nil
        let cb = onClose
        onOpen = nil
        onHandshakeError = nil
        onBinary = nil
        onClose = nil
        cb?(error)
    }

    private static func sha1Base64(_ data: Data) -> String {
        var digest = [UInt8](repeating: 0, count: 20)
        data.withUnsafeBytes { buf in
            _ = CC_SHA1(buf.baseAddress, CC_LONG(data.count), &digest)
        }
        return Data(digest).base64EncodedString()
    }
}
