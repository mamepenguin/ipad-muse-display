import Foundation
import Network

enum BleFraming {
    static let chunkMagic: UInt8 = 0xFE
    static let headerBytes = 3
    static let maxPacketBytes = 160
    static let maxChunks = 255
    static let maxMessageBytes = 8192
    static let defaultAttMtu = 23
    static let chunkStaggerInterval: TimeInterval = 0.05

    static func encodeChunks(_ data: Data, mtu: Int = defaultAttMtu) -> [Data] {
        let notifyMax = min(mtu > 3 ? mtu - 3 : 20, maxPacketBytes)
        let usable = notifyMax - headerBytes
        guard usable > 0 else { return [] }

        var fragments: [Data] = []
        if data.isEmpty {
            fragments.append(Data())
        } else {
            var offset = 0
            while offset < data.count {
                let end = min(offset + usable, data.count)
                fragments.append(data.subdata(in: offset..<end))
                offset = end
            }
        }
        guard fragments.count <= maxChunks else { return [] }

        let total = UInt8(fragments.count)
        return fragments.enumerated().map { idx, frag in
            var pkt = Data(capacity: headerBytes + frag.count)
            pkt.append(chunkMagic)
            pkt.append(UInt8(idx))
            pkt.append(total)
            pkt.append(frag)
            return pkt
        }
    }

    final class ChunkAssembler {
        private let maxBytes: Int
        private var buffer = Data()
        private var total = 0
        private var next = 0

        init(maxBytes: Int = BleFraming.maxMessageBytes) {
            self.maxBytes = maxBytes
        }

        func reset() {
            buffer.removeAll(keepingCapacity: true)
            total = 0
            next = 0
        }

        func feed(_ packet: Data) -> Data? {
            guard packet.count >= BleFraming.headerBytes, packet[packet.startIndex] == BleFraming.chunkMagic else {
                return Data(packet)
            }
            let index = Int(packet[packet.startIndex + 1])
            let pktTotal = Int(packet[packet.startIndex + 2])
            let fragLen = packet.count - BleFraming.headerBytes
            guard pktTotal > 0 else {
                reset()
                return nil
            }
            if index == 0 || pktTotal != total {
                reset()
                total = pktTotal
            }
            guard index == next, index < total else {
                reset()
                return nil
            }
            guard buffer.count + fragLen <= maxBytes else {
                reset()
                return nil
            }
            buffer.append(packet.subdata(in: (packet.startIndex + BleFraming.headerBytes)..<packet.endIndex))
            next = index + 1
            if next < total {
                return nil
            }
            let complete = buffer
            reset()
            return complete
        }
    }
}

enum PairingState {
    case idle
    case waitClientFinished
    case ready
    case provisioning
}

struct PairingError: Error {
    let status: String
}

final class PairingSession {
    private let lock = NSLock()
    private let nodeId: String
    private let deviceId: String
    private let mac: String
    private let firmwareVersion: String
    private let sdkTokenProvider: () -> String?
    private let clockMs: () -> Int64
    private let keyGenerator: () throws -> P256KeyPair
    private let randomBytes: (Int) -> Data

    private var generation = 0
    private var state: PairingState = .idle
    private var deadlineMs: Int64 = 0
    private var rxKey: Data?
    private var txKey: Data?
    private var sessionIdB64 = ""
    private var rxCounter: UInt64 = 0
    private var txCounter: UInt64 = 0

    init(
        nodeId: String,
        deviceId: String,
        mac: String,
        firmwareVersion: String,
        sdkTokenProvider: @escaping () -> String?,
        clockMs: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000.0) },
        keyGenerator: @escaping () throws -> P256KeyPair = { try PairingCrypto.generateP256KeyPair() },
        randomBytes: @escaping (Int) -> Data = { PairingCrypto.randomBytes($0) }
    ) {
        self.nodeId = nodeId
        self.deviceId = deviceId
        self.mac = mac
        self.firmwareVersion = firmwareVersion
        self.sdkTokenProvider = sdkTokenProvider
        self.clockMs = clockMs
        self.keyGenerator = keyGenerator
        self.randomBytes = randomBytes
        resetLocked()
    }

    func deviceInfoFields() -> [String: Any] {
        return [
            "device_id": deviceId,
            "mac": mac,
            "model": PairingCrypto.pairingModel,
            "pairing_protocol": PairingCrypto.pairingVersion,
            "pairing_auth": PairingCrypto.authCommunity,
            "pairing_auth_epoch": 0,
            "pairing_policy": PairingCrypto.policyApp,
        ]
    }

    var confirmed: Bool {
        lock.lock()
        defer { lock.unlock() }
        _ = expireLocked()
        return state == .ready || state == .provisioning
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        resetLocked()
    }

    private static func isPairingVersionFive(_ value: Any?) -> Bool {
        guard let num = value as? NSNumber else { return false }
        if CFGetTypeID(num) == CFBooleanGetTypeID() { return false }
        return num.doubleValue == Double(PairingCrypto.pairingVersion)
    }

    func handleHello(_ message: [String: Any]) throws -> [String: Any] {
        guard Self.isPairingVersionFive(message["version"]),
              (message["pairing_auth"] as? String) == PairingCrypto.authCommunity,
              (message["pairing_policy"] as? String) == PairingCrypto.policyApp else {
            throw PairingError(status: PairingCrypto.errorInvalidHello)
        }

        lock.lock()
        defer { lock.unlock() }
        resetLocked()

        let mobilePub: Data
        let mobileNonce: Data
        do {
            mobilePub = try PairingCrypto.b64UrlDecode(message["mobile_pub"] as? String)
            mobileNonce = try PairingCrypto.b64UrlDecode(message["mobile_nonce"] as? String)
            guard mobilePub.count == 65, mobilePub.first == 0x04, mobileNonce.count == 16 else {
                throw PairingCryptoError.invalidKeyMaterial
            }
            _ = try PairingCrypto.importP256PublicKey(mobilePub)
        } catch {
            resetLocked()
            throw PairingError(status: PairingCrypto.errorInvalidHello)
        }

        let deviceKp: P256KeyPair
        let ecdhSecret: Data
        let transcript: String
        let deviceNonce = randomBytes(16)
        let fw = firmwareVersion.isEmpty ? "unknown" : firmwareVersion
        do {
            deviceKp = try keyGenerator()
            transcript = try PairingCrypto.buildTranscript(
                community: true,
                authEpoch: 0,
                policy: PairingCrypto.policyApp,
                deviceId: deviceId,
                nodeId: nodeId,
                mac: mac,
                firmwareVersion: fw,
                mobilePub: PairingCrypto.b64UrlEncode(mobilePub),
                devicePub: PairingCrypto.b64UrlEncode(deviceKp.publicKeyBytes),
                mobileNonce: PairingCrypto.b64UrlEncode(mobileNonce),
                deviceNonce: PairingCrypto.b64UrlEncode(deviceNonce)
            )
            ecdhSecret = try PairingCrypto.computeP256Ecdh(privateKey: deviceKp.privateKey, peerUncompressed65: mobilePub)
        } catch {
            resetLocked()
            throw PairingError(status: PairingCrypto.errorInvalidHello)
        }

        let transcriptHash = PairingCrypto.sha256(Data(transcript.utf8))
        let derived = PairingCrypto.deriveSessionKeys(
            ecdhSecret: ecdhSecret,
            mobileNonce: mobileNonce,
            deviceNonce: deviceNonce,
            transcriptHash: transcriptHash
        )

        rxKey = derived.mobileTxKey
        txKey = derived.mobileRxKey
        sessionIdB64 = PairingCrypto.b64UrlEncode(derived.sessionId)
        rxCounter = 0
        txCounter = 0
        state = .waitClientFinished
        deadlineMs = clockMs() + 60_000

        return [
            "type": "pairing_ready",
            "version": PairingCrypto.pairingVersion,
            "device_id": deviceId,
            "node_id": nodeId,
            "mac": mac,
            "model": PairingCrypto.pairingModel,
            "firmware_version": fw,
            "pairing_auth": PairingCrypto.authCommunity,
            "pairing_auth_epoch": 0,
            "pairing_policy": PairingCrypto.policyApp,
            "device_pub": PairingCrypto.b64UrlEncode(deviceKp.publicKeyBytes),
            "device_nonce": PairingCrypto.b64UrlEncode(deviceNonce),
            "transcript_hash": PairingCrypto.b64UrlEncode(transcriptHash),
            "session_id": sessionIdB64,
        ]
    }

    func decrypt(_ envelope: [String: Any]) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        guard !expireLocked(), state != .idle, let key = rxKey else {
            resetLocked()
            throw PairingError(status: PairingCrypto.errorDecrypt)
        }
        do {
            guard (envelope["session_id"] as? String) == sessionIdB64 else {
                throw PairingCryptoError.invalidKeyMaterial
            }
            let counter = try PairingCrypto.parseCounter(envelope["counter"] as? String)
            guard counter == rxCounter else {
                throw PairingCryptoError.invalidCounter
            }
            let ct = try PairingCrypto.b64UrlDecode(envelope["ciphertext"] as? String, maxChars: 16384)
            let tag = try PairingCrypto.b64UrlDecode(envelope["tag"] as? String)
            let plaintext = try PairingCrypto.aesGcmDecrypt(
                key: key,
                nonce12: PairingCrypto.recordNonce(direction: PairingCrypto.directionToDevice, counter: counter),
                ciphertext: ct,
                tag: tag,
                aad: PairingCrypto.recordAad(sessionIdB64: sessionIdB64, direction: PairingCrypto.directionToDevice, counter: counter)
            )
            rxCounter += 1
            return plaintext
        } catch {
            resetLocked()
            throw PairingError(status: PairingCrypto.errorDecrypt)
        }
    }

    func handleClientFinished(_ command: [String: Any]) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let exactKeys = command.count == 1 && (command["action"] as? String) == "pairing_client_finished"
        let ok = exactKeys && !expireLocked() && state == .waitClientFinished && rxCounter == 1
        guard ok else {
            resetLocked()
            return 0
        }
        generation += 1
        state = .ready
        deadlineMs = clockMs() + 120_000
        return generation
    }

    func markProvisioning() -> Int {
        lock.lock()
        defer { lock.unlock() }
        if !expireLocked() && state == .ready {
            generation += 1
            state = .provisioning
            deadlineMs = clockMs() + 120_000
        }
        return state == .provisioning ? generation : 0
    }

    func extendProvisioning(gen: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let valid = provisioningLocked(gen: gen)
        if valid {
            deadlineMs = clockMs() + 120_000
        }
        return valid
    }

    func commitProvisioning(gen: Int, commit: () -> Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return provisioningLocked(gen: gen) && commit()
    }

    func encryptJson(_ object: [String: Any], gen: Int = 0) -> [String: Any]? {
        lock.lock()
        defer { lock.unlock() }
        guard (gen == 0 || gen == generation), !expireLocked(), state != .idle, let key = txKey else {
            return nil
        }
        guard let plaintext = try? JSONSerialization.data(withJSONObject: object, options: []) else {
            return nil
        }
        let counter = txCounter
        guard let sealed = try? PairingCrypto.aesGcmEncrypt(
            key: key,
            nonce12: PairingCrypto.recordNonce(direction: PairingCrypto.directionFromDevice, counter: counter),
            plaintext: plaintext,
            aad: PairingCrypto.recordAad(sessionIdB64: sessionIdB64, direction: PairingCrypto.directionFromDevice, counter: counter)
        ) else {
            return nil
        }
        txCounter += 1
        return [
            "type": "pairing_encrypted",
            "session_id": sessionIdB64,
            "counter": String(counter),
            "ciphertext": PairingCrypto.b64UrlEncode(sealed.ciphertext),
            "tag": PairingCrypto.b64UrlEncode(sealed.tag),
        ]
    }

    func encryptStatus(_ status: String, gen: Int = 0) -> [String: Any]? {
        var msg: [String: Any] = [
            "type": "status",
            "status": status,
        ]
        if status == "pairing_confirmed",
           let token = sdkTokenProvider()?.trimmingCharacters(in: .whitespacesAndNewlines),
           !token.isEmpty {
            msg["sdk_token"] = token
        }
        return encryptJson(msg, gen: gen)
    }

    private func provisioningLocked(gen: Int) -> Bool {
        return gen != 0 && gen == generation && !expireLocked() && state == .provisioning
    }

    private func resetLocked() {
        generation += 1
        clearLocked()
    }

    private func clearLocked() {
        state = .idle
        deadlineMs = 0
        rxKey = nil
        txKey = nil
        sessionIdB64 = ""
        rxCounter = 0
        txCounter = 0
    }

    private func expireLocked() -> Bool {
        if state == .idle || clockMs() <= deadlineMs {
            return false
        }
        clearLocked()
        return true
    }
}

enum ServerHosts {
    static let allowedApiUrls: Set<String> = ["https://api.muse.ai", "https://hatch-api.meta.ai"]
    static let defaultApiBase = "https://api.muse.ai"
    static let defaultNoiseHost = "hatch.metaaivm.com"
    static let allowedNoiseHosts: Set<String> = [defaultNoiseHost]

    static func apiAllowed(_ url: String?) -> Bool {
        guard let url = url, !url.isEmpty else { return true }
        return allowedApiUrls.contains(url)
    }

    static func noiseAllowed(_ host: String?) -> Bool {
        guard let host = host, !host.isEmpty else { return true }
        return allowedNoiseHosts.contains(host)
    }

    static func apiRoot(_ apiUrlV2: String?) -> String {
        let base: String
        if let v2 = apiUrlV2, !v2.isEmpty, apiAllowed(v2) {
            base = v2
        } else {
            base = defaultApiBase
        }
        return base.hasSuffix("/") ? String(base.dropLast()) : base
    }
}

struct BleProvisionCredentials {
    let accessToken: String
    let refreshToken: String
    let username: String
    let apiUrl: String
    let apiUrlV2: String
    let noiseHost: String
    let preferredVmId: String
}

struct GadgetIdentity: Codable {
    let mac: String

    var suffix: String {
        return String(mac.replacingOccurrences(of: ":", with: "").suffix(6))
    }

    var setupNodeId: String {
        return "gadget-\(suffix)"
    }

    var deviceId: String {
        return "hatch-link:\(mac)"
    }

    func bleName(withHyphen: Bool) -> String {
        return withHyphen ? "MuseGadget-\(suffix.uppercased())" : "MuseGadget\(suffix.uppercased())"
    }

    static func generateMac(suffixHex6: String? = nil) -> String {
        var bytes = [UInt8](PairingCrypto.randomBytes(6))
        bytes[0] = (bytes[0] & 0xFC) | 0x02 // locally administered unicast
        if let suffix = suffixHex6?.lowercased(), suffix.count == 6,
           let b3 = UInt8(suffix.prefix(2), radix: 16),
           let b4 = UInt8(suffix.dropFirst(2).prefix(2), radix: 16),
           let b5 = UInt8(suffix.suffix(2), radix: 16) {
            bytes[3] = b3
            bytes[4] = b4
            bytes[5] = b5
        }
        return bytes.map { String(format: "%02x", $0) }.joined(separator: ":")
    }
}

struct SavedPairing: Codable {
    let accessToken: String
    let refreshToken: String
    let tokenType: String
    let username: String
    let apiUrl: String
    let apiUrlV2: String
    let noiseHost: String
    let accessTokenSavedAt: Int64
    let sdkTokenHint: String
    let nodeId: String
    let preferredVmId: String

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case tokenType = "token_type"
        case username
        case apiUrl = "api_url"
        case apiUrlV2 = "api_url_v2"
        case noiseHost = "noise_host"
        case accessTokenSavedAt = "access_token_saved_at"
        case sdkTokenHint = "sdk_token_hint"
        case nodeId = "node_id"
        case preferredVmId = "preferred_vm_id"
    }
}

final class GadgetStateStore {
    private let dir: URL
    private let lock = NSLock()
    private var identityURL: URL { return dir.appendingPathComponent("identity.json") }
    private var sdkTokenURL: URL { return dir.appendingPathComponent("sdk_token") }
    private var pairingURL: URL { return dir.appendingPathComponent("pairing.json") }

    init(directory: URL? = nil) {
        if let directory = directory {
            self.dir = directory
        } else {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            self.dir = docs.appendingPathComponent("muse_gadget", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    var baseDirectory: URL {
        return dir
    }

    var pairingFilePath: String {
        return pairingURL.path
    }

    private var displayCardURL: URL { return dir.appendingPathComponent("display_card.txt") }

    func loadDisplayCard() -> String {
        lock.lock()
        defer { lock.unlock() }
        guard let text = try? String(contentsOf: displayCardURL, encoding: .utf8) else { return "" }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func saveDisplayCard(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            try? FileManager.default.removeItem(at: displayCardURL)
        } else {
            try? Data(trimmed.utf8).write(to: displayCardURL, options: [.atomic])
        }
    }

    func loadOrCreateIdentity(preferredSuffix: String? = nil) -> GadgetIdentity {
        lock.lock()
        defer { lock.unlock() }
        if let data = try? Data(contentsOf: identityURL),
           let id = try? JSONDecoder().decode(GadgetIdentity.self, from: data),
           id.mac.count == 17 {
            return id
        }
        let mac = GadgetIdentity.generateMac(suffixHex6: preferredSuffix)
        let id = GadgetIdentity(mac: mac)
        if let data = try? JSONEncoder().encode(id) {
            try? data.write(to: identityURL, options: [.atomic])
        }
        return id
    }

    func loadSdkToken() -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let text = try? String(contentsOf: sdkTokenURL, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func saveSdkToken(_ token: String) {
        lock.lock()
        defer { lock.unlock() }
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            try? FileManager.default.removeItem(at: sdkTokenURL)
        } else {
            try? Data(trimmed.utf8).write(to: sdkTokenURL, options: [.atomic])
        }
    }

    func loadPairing() -> SavedPairing? {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: pairingURL) else { return nil }
        return try? JSONDecoder().decode(SavedPairing.self, from: data)
    }

    @discardableResult
    func savePairing(_ record: SavedPairing) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(record) else { return false }
        do {
            try data.write(to: pairingURL, options: [.atomic])
            return true
        } catch {
            return false
        }
    }

    func clearPairing() {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: pairingURL)
    }

    static func sdkTokenHint(_ token: String?) -> String {
        guard let token = token?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty else {
            return "none"
        }
        if token.count <= 10 {
            return token
        }
        return "\(token.prefix(9))...\(token.suffix(4))"
    }
}

final class SameOriginRedirectDelegate: NSObject, URLSessionTaskDelegate {
    private let maxRedirects = 5
    private let lock = NSLock()
    private var counts: [Int: Int] = [:]

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        lock.lock()
        let count = counts[task.taskIdentifier, default: 0]
        guard count < maxRedirects,
              let orig = task.currentRequest?.url,
              let next = request.url,
              orig.scheme?.lowercased() == next.scheme?.lowercased(),
              orig.host?.lowercased() == next.host?.lowercased(),
              (orig.port ?? 443) == (next.port ?? 443) else {
            lock.unlock()
            completionHandler(nil)
            return
        }
        counts[task.taskIdentifier] = count + 1
        lock.unlock()
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        counts.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
    }
}

enum MuseApiClient {
    static let appVersion = "0.1.0"
    static let userAgent = "musegadget/\(appVersion) (iPad mini 2; iOS 12.5.7 arm64)"

    static func isApiReachableNow(timeout: TimeInterval = 4.0) -> Bool {
        let sem = DispatchSemaphore(value: 0)
        var reachable = false
        let conn = NWConnection(host: "api.muse.ai", port: 443, using: .tcp)
        let queue = DispatchQueue(label: "muse.net.probe")
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                reachable = true
                conn.cancel()
                sem.signal()
            case .failed, .cancelled:
                sem.signal()
            default:
                break
            }
        }
        conn.start(queue: queue)
        _ = sem.wait(timeout: .now() + timeout)
        conn.cancel()
        return reachable
    }

    static func verifyTokenAndFetchVmCount(accessToken: String, apiRoot: String) -> (vmCount: Int, statusCode: Int?) {
        guard let url = URL(string: apiRoot + "/fetch_vms") else {
            return (0, nil)
        }
        var req = URLRequest(url: url, timeoutInterval: 15.0)
        req.httpMethod = "GET"
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue("1.0.0", forHTTPHeaderField: "X-API-Version")
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        let config = URLSessionConfiguration.ephemeral
        let delegate = SameOriginRedirectDelegate()
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let sem = DispatchSemaphore(value: 0)
        var vmCount = 0
        var statusCode: Int?

        let task = session.dataTask(with: req) { data, response, _ in
            defer { sem.signal() }
            if let http = response as? HTTPURLResponse {
                statusCode = http.statusCode
                guard (200...299).contains(http.statusCode), let data = data else { return }
                if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    if let errTitle = json["error_title"] as? String, !errTitle.isEmpty { return }
                    if let errCode = json["backend_error_code"] as? String, !errCode.isEmpty { return }
                    if let list = json["vm_list"] as? [[String: Any]] {
                        let valid = list.filter { entry in
                            let u = (entry["vm_ws_url"] as? String) ?? (entry["vm_url"] as? String) ?? ""
                            let t = (entry["vm_auth_token"] as? String) ?? ""
                            return !u.isEmpty && !t.isEmpty
                        }
                        vmCount = valid.count
                    }
                }
            }
        }
        task.resume()
        _ = sem.wait(timeout: .now() + 20.0)
        return (vmCount, statusCode)
    }
}

protocol BleSetupTransport: AnyObject {
    func currentMtu() -> Int
    func sendPackets(_ packets: [Data])
    func resetConnectionNote()
}

final class BleSetupController {
    private static let sensitiveActions: Set<String> = [
        "provision", "provision_v2", "wifi_scan", "ota", "device.ota",
        "unpair", "set_wifi", "set_auth",
    ]
    private static let plaintextStatuses: Set<String> = [
        "error_encryption_required",
        "error_pairing_invalid_hello",
        "error_pairing_unavailable",
        "error_pairing_decrypt",
    ]

    private let pairing: PairingSession
    private let identity: GadgetIdentity
    private let version: String
    private weak var transport: BleSetupTransport?
    private let onStatusLog: (String) -> Void
    private let onProvision: (BleProvisionCredentials, (() -> Bool) -> Bool) throws -> Int
    private let onComplete: () -> Void
    private let isOnlineNow: () -> Bool

    private let assembler = BleFraming.ChunkAssembler()
    private let worker = DispatchQueue(label: "muse.ble.setup.worker")
    private let txLock = NSLock()
    private let stateLock = NSLock()
    private var plaintextBlocked = false
    private var provisioning = false
    private var onlineCached = false

    init(
        pairing: PairingSession,
        identity: GadgetIdentity,
        version: String,
        transport: BleSetupTransport,
        isOnlineNow: @escaping () -> Bool = { MuseApiClient.isApiReachableNow() },
        onStatusLog: @escaping (String) -> Void,
        onProvision: @escaping (BleProvisionCredentials, (() -> Bool) -> Bool) throws -> Int,
        onComplete: @escaping () -> Void
    ) {
        self.pairing = pairing
        self.identity = identity
        self.version = version
        self.transport = transport
        self.isOnlineNow = isOnlineNow
        self.onStatusLog = onStatusLog
        self.onProvision = onProvision
        self.onComplete = onComplete
        refreshOnlineCache()
    }

    func refreshOnlineCache() {
        worker.async { [weak self] in
            guard let self = self else { return }
            let ok = self.isOnlineNow()
            self.stateLock.lock()
            self.onlineCached = ok
            self.stateLock.unlock()
        }
    }

    func onWrite(_ packet: Data) {
        stateLock.lock()
        let complete = assembler.feed(packet)
        stateLock.unlock()
        guard let message = complete else { return }
        worker.async { [weak self] in
            self?.handleMessage(message, decrypted: false)
        }
    }

    func onDisconnect() {
        stateLock.lock()
        assembler.reset()
        plaintextBlocked = false
        provisioning = false
        stateLock.unlock()
        pairing.reset()
    }

    func handleMessage(_ raw: Data, decrypted: Bool) {
        guard let command = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] else {
            sendStatus("error_invalid_command")
            return
        }
        let action = (command["action"] as? String) ?? ""
        stateLock.lock()
        let blocked = plaintextBlocked
        stateLock.unlock()

        onStatusLog("CMD(\(decrypted ? "enc" : "plain")): \(action.isEmpty ? "<empty>" : action)")

        if !decrypted && action == "pairing_client_hello" {
            handleHello(command)
        } else if !decrypted && action == "pairing_encrypted" {
            handleEncryptedRecord(command)
        } else if action == "get_device_info" {
            sendJson(buildDeviceInfo())
        } else if !decrypted && blocked {
            return
        } else if !decrypted && Self.sensitiveActions.contains(action) {
            sendStatus("error_encryption_required")
        } else if decrypted && action == "pairing_client_finished" {
            handleClientFinished(command)
        } else if decrypted && Self.sensitiveActions.contains(action) && !pairing.confirmed {
            sendStatus("error_pairing_confirm_required")
        } else if decrypted && action == "wifi_scan" {
            handleWifiScan()
        } else if decrypted && action == "provision_v2" {
            handleProvision(command)
        } else {
            sendStatus("error_unknown_action")
        }
    }

    private func buildDeviceInfo() -> [String: Any] {
        stateLock.lock()
        let online = onlineCached
        stateLock.unlock()

        var msg: [String: Any] = [
            "type": "device_info",
            "node_id": identity.setupNodeId,
            "version": version,
            "build_sha": "",
            "network_ready": online,
        ]
        for (k, v) in pairing.deviceInfoFields() {
            msg[k] = v
        }
        return msg
    }

    private func handleHello(_ command: [String: Any]) {
        do {
            let ready = try pairing.handleHello(command)
            stateLock.lock()
            plaintextBlocked = true
            stateLock.unlock()
            onStatusLog("Handshake: pairing_ready sent (P-256 ECDH OK)")
            sendJson(ready)
        } catch let err as PairingError {
            onStatusLog("Handshake ERROR: \(err.status)")
            sendStatus(err.status)
        } catch {
            sendStatus(PairingCrypto.errorInvalidHello)
        }
    }

    private func handleEncryptedRecord(_ envelope: [String: Any]) {
        do {
            let plaintext = try pairing.decrypt(envelope)
            handleMessage(plaintext, decrypted: true)
        } catch let err as PairingError {
            onStatusLog("Decrypt ERROR: \(err.status)")
            sendStatus(err.status)
            transport?.resetConnectionNote()
        } catch {
            sendStatus(PairingCrypto.errorDecrypt)
            transport?.resetConnectionNote()
        }
    }

    private func handleClientFinished(_ command: [String: Any]) {
        let gen = pairing.handleClientFinished(command)
        guard gen != 0 else {
            onStatusLog("Client finished rejected")
            sendStatus(PairingCrypto.errorDecrypt)
            transport?.resetConnectionNote()
            return
        }
        onStatusLog("Confirmed! Sending pairing_confirmed (with sdk_token)")
        sendStatus("pairing_confirmed", gen: gen)
    }

    private func handleWifiScan() {
        var online = false
        stateLock.lock()
        online = onlineCached
        stateLock.unlock()
        if !online {
            online = isOnlineNow()
            stateLock.lock()
            onlineCached = online
            stateLock.unlock()
        }
        var networks: [[String: Any]] = []
        if online {
            networks.append([
                "ssid": "Use current connection",
                "rssi": -40,
                "secure": false,
            ])
        }
        onStatusLog("wifi_scan -> \(networks.count) option(s) (online=\(online))")
        sendEncryptedJson([
            "type": "wifi_scan_result",
            "networks": networks,
        ])
    }

    private func handleProvision(_ command: [String: Any]) {
        guard command["ssid"] is String,
              command["password"] is String,
              let access = command["access_token"] as? String, !access.isEmpty,
              let refresh = command["refresh_token"] as? String, !refresh.isEmpty,
              (command["token_type"] as? String) == "device" else {
            onStatusLog("provision_v2 rejected: missing credentials")
            sendStatus("error_missing_credentials")
            return
        }
        let apiUrl = (command["api_url"] as? String) ?? ""
        let apiUrlV2 = (command["api_url_v2"] as? String) ?? ""
        let noiseHost = (command["noise_host"] as? String) ?? ""
        guard ServerHosts.apiAllowed(apiUrl), ServerHosts.apiAllowed(apiUrlV2), ServerHosts.noiseAllowed(noiseHost) else {
            onStatusLog("provision_v2 rejected: invalid host")
            sendStatus("error_invalid_host")
            return
        }

        var gen = 0
        var refusal: String?
        stateLock.lock()
        if provisioning {
            refusal = "error_operation_in_progress"
        } else {
            gen = pairing.markProvisioning()
            provisioning = (gen != 0)
            if gen == 0 {
                refusal = "error_pairing_confirm_required"
            }
        }
        stateLock.unlock()

        if let refusal = refusal {
            sendStatus(refusal)
            return
        }

        let rawPref = (command["preferred_vm_id"] as? String) ?? ""
        let prefValid = (1...64).contains(rawPref.count) && rawPref.unicodeScalars.allSatisfy { $0.value >= 0x21 && $0.value <= 0x7E }
        let creds = BleProvisionCredentials(
            accessToken: access,
            refreshToken: refresh,
            username: (command["username"] as? String) ?? "",
            apiUrl: apiUrl,
            apiUrlV2: apiUrlV2,
            noiseHost: noiseHost,
            preferredVmId: prefValid ? rawPref : ""
        )

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            defer {
                self.stateLock.lock()
                self.provisioning = false
                self.stateLock.unlock()
            }
            self.onStatusLog("Verifying network & device token via /fetch_vms...")
            self.sendStatus("wifi_connecting", gen: gen)
            if !self.isOnlineNow() {
                _ = self.pairing.extendProvisioning(gen: gen)
                self.onStatusLog("wifi_failed: api.muse.ai unreachable")
                self.sendStatus("wifi_failed", gen: gen)
                return
            }
            self.sendStatus("wifi_connected", gen: gen)
            let commitFn: (() -> Bool) -> Bool = { save in
                return self.pairing.commitProvisioning(gen: gen, commit: save)
            }
            do {
                let vmCount = try self.onProvision(creds, commitFn)
                self.onStatusLog("Token verified (vm_count=\(vmCount)) and pairing.json saved")
                self.sendStatus("auth_ok", gen: gen)
                self.onComplete()
            } catch let err as PairingError {
                self.onStatusLog("Provision ERROR: \(err.status)")
                self.sendStatus(err.status, gen: gen)
                self.transport?.resetConnectionNote()
            } catch {
                self.onStatusLog("Provision ERROR: auth_failed")
                self.sendStatus("auth_failed", gen: gen)
                self.transport?.resetConnectionNote()
            }
        }
    }

    func sendStatus(_ status: String, gen: Int = 0) {
        txLock.lock()
        defer { txLock.unlock() }
        if let env = pairing.encryptStatus(status, gen: gen) {
            sendLocked(env)
            return
        }
        stateLock.lock()
        let blocked = plaintextBlocked
        stateLock.unlock()
        if gen != 0 || blocked || !Self.plaintextStatuses.contains(status) {
            return
        }
        transport?.sendPackets([Data(status.utf8)])
    }

    private func sendJson(_ obj: [String: Any]) {
        txLock.lock()
        defer { txLock.unlock() }
        sendLocked(obj)
    }

    private func sendEncryptedJson(_ obj: [String: Any], gen: Int = 0) {
        txLock.lock()
        defer { txLock.unlock() }
        guard let env = pairing.encryptJson(obj, gen: gen) else { return }
        sendLocked(env)
    }

    private func sendLocked(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: []) else { return }
        let mtu = transport?.currentMtu() ?? BleFraming.defaultAttMtu
        let packets = BleFraming.encodeChunks(data, mtu: mtu)
        if !packets.isEmpty {
            transport?.sendPackets(packets)
        }
    }
}
