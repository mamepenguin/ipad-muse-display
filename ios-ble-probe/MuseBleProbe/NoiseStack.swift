import Foundation

enum NoiseError: LocalizedError {
    case proto(String)
    case protocolFailure(String)

    var errorDescription: String? {
        switch self {
        case .proto(let msg): return msg
        case .protocolFailure(let msg): return msg
        }
    }
}

enum NoiseProto {
    static let wireVarint = 0
    static let wireFixed64 = 1
    static let wireDelimited = 2
    static let wireFixed32 = 5
    private static let maxFieldNumber = (1 << 29) - 1

    private static func isValidFieldNumber(_ n: Int) -> Bool {
        return n >= 1 && n <= maxFieldNumber && !(19000...19999).contains(n)
    }

    static func encodeVarint(_ value: UInt64) -> Data {
        var out = Data()
        var v = value
        while true {
            let b = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 {
                out.append(b | 0x80)
            } else {
                out.append(b)
                return out
            }
        }
    }

    static func encodeKey(fieldNumber: Int, wireType: Int) throws -> Data {
        guard isValidFieldNumber(fieldNumber) else {
            throw NoiseError.proto("Invalid field number: \(fieldNumber)")
        }
        guard wireType == wireVarint || wireType == wireFixed64 || wireType == wireDelimited || wireType == wireFixed32 else {
            throw NoiseError.proto("Invalid wire type: \(wireType)")
        }
        return encodeVarint((UInt64(fieldNumber) << 3) | UInt64(wireType))
    }

    static func varintField(_ fieldNumber: Int, _ value: UInt64) throws -> Data {
        return try encodeKey(fieldNumber: fieldNumber, wireType: wireVarint) + encodeVarint(value)
    }

    static func int64Field(_ fieldNumber: Int, _ value: Int64) throws -> Data {
        return try varintField(fieldNumber, UInt64(bitPattern: value))
    }

    static func int32Field(_ fieldNumber: Int, _ value: Int32) throws -> Data {
        return try varintField(fieldNumber, UInt64(bitPattern: Int64(value)))
    }

    static func uint32Field(_ fieldNumber: Int, _ value: UInt32) throws -> Data {
        return try varintField(fieldNumber, UInt64(value))
    }

    static func boolField(_ fieldNumber: Int, _ value: Bool) throws -> Data {
        return try varintField(fieldNumber, value ? 1 : 0)
    }

    static func delimitedField(_ fieldNumber: Int, _ payload: Data) throws -> Data {
        return try encodeKey(fieldNumber: fieldNumber, wireType: wireDelimited) + encodeVarint(UInt64(payload.count)) + payload
    }

    static func stringField(_ fieldNumber: Int, _ value: String) throws -> Data {
        return try delimitedField(fieldNumber, Data(value.utf8))
    }

    static func bytesField(_ fieldNumber: Int, _ value: Data) throws -> Data {
        return try delimitedField(fieldNumber, value)
    }

    static func readVarint(_ data: Data, offset startOffset: Int) throws -> (UInt64, Int) {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        var offset = startOffset
        for i in 0..<10 {
            guard offset < data.count else { throw NoiseError.proto("Truncated varint") }
            let b = data[data.startIndex + offset]
            offset += 1
            if i == 9 && (b & 0xFE) != 0 {
                throw NoiseError.proto("Malformed varint")
            }
            value |= UInt64(b & 0x7F) << shift
            if (b & 0x80) == 0 {
                return (value, offset)
            }
            shift += 7
        }
        throw NoiseError.proto("Malformed varint")
    }

    static func readKey(_ data: Data, offset: Int) throws -> (fieldNumber: Int, wireType: Int, next: Int) {
        let (key, next) = try readVarint(data, offset: offset)
        guard key <= UInt64(Int32.max) else { throw NoiseError.proto("Invalid key") }
        let fn = Int(key >> 3)
        let wt = Int(key & 0x07)
        guard isValidFieldNumber(fn) else { throw NoiseError.proto("Invalid field number") }
        guard wt == wireVarint || wt == wireFixed64 || wt == wireDelimited || wt == wireFixed32 else {
            throw NoiseError.proto("Invalid wire type")
        }
        return (fn, wt, next)
    }

    static func readDelimited(_ data: Data, offset: Int) throws -> (Data, Int) {
        let (lenU64, bodyStart) = try readVarint(data, offset: offset)
        let remaining = data.count - bodyStart
        guard lenU64 <= UInt64(remaining) else { throw NoiseError.proto("Truncated delimited field") }
        let end = bodyStart + Int(lenU64)
        let s = data.startIndex + bodyStart
        let e = data.startIndex + end
        return (data.subdata(in: s..<e), end)
    }

    static func skipField(_ data: Data, offset: Int, wireType: Int) throws -> Int {
        switch wireType {
        case wireVarint:
            return try readVarint(data, offset: offset).1
        case wireFixed64:
            guard offset + 8 <= data.count else { throw NoiseError.proto("Truncated fixed64") }
            return offset + 8
        case wireDelimited:
            return try readDelimited(data, offset: offset).1
        case wireFixed32:
            guard offset + 4 <= data.count else { throw NoiseError.proto("Truncated fixed32") }
            return offset + 4
        default:
            throw NoiseError.proto("Invalid wire type")
        }
    }
}

struct NoiseTransportFrame {
    let chunkId: Int64
    let chunkIndex: UInt32
    let totalChunks: UInt32
    let payload: Data
}

enum NoiseFraming {
    static let maxChunkPayload = 65489
    static let maxPendingAssemblies = 16
    static let maxTotalChunks: UInt32 = 256
    static let maxAssemblyBytes = 16 * 1024 * 1024
    static let assemblyTtlSeconds: TimeInterval = 60.0

    static func encodeNoiseFrame(_ frame: NoiseTransportFrame) throws -> Data {
        var out = Data()
        if frame.chunkId != 0 { out.append(try NoiseProto.int64Field(1, frame.chunkId)) }
        if frame.chunkIndex != 0 { out.append(try NoiseProto.uint32Field(2, frame.chunkIndex)) }
        if frame.totalChunks != 0 { out.append(try NoiseProto.uint32Field(3, frame.totalChunks)) }
        if !frame.payload.isEmpty { out.append(try NoiseProto.bytesField(4, frame.payload)) }
        return out
    }

    static func decodeNoiseFrame(_ data: Data) throws -> NoiseTransportFrame {
        var chunkId: Int64 = 0
        var chunkIndex: UInt32 = 0
        var totalChunks: UInt32 = 1
        var payload = Data()
        var offset = 0
        while offset < data.count {
            let (fn, wt, next) = try NoiseProto.readKey(data, offset: offset)
            switch fn {
            case 1:
                guard wt == NoiseProto.wireVarint else { throw NoiseError.proto("chunk_id wrong wire") }
                let (v, n) = try NoiseProto.readVarint(data, offset: next)
                chunkId = Int64(bitPattern: v)
                offset = n
            case 2:
                guard wt == NoiseProto.wireVarint else { throw NoiseError.proto("chunk_index wrong wire") }
                let (v, n) = try NoiseProto.readVarint(data, offset: next)
                guard v <= UInt64(UInt32.max) else { throw NoiseError.proto("chunk_index overflow") }
                chunkIndex = UInt32(v)
                offset = n
            case 3:
                guard wt == NoiseProto.wireVarint else { throw NoiseError.proto("total_chunks wrong wire") }
                let (v, n) = try NoiseProto.readVarint(data, offset: next)
                guard v <= UInt64(UInt32.max) else { throw NoiseError.proto("total_chunks overflow") }
                totalChunks = UInt32(v)
                offset = n
            case 4:
                guard wt == NoiseProto.wireDelimited else { throw NoiseError.proto("payload wrong wire") }
                let (b, n) = try NoiseProto.readDelimited(data, offset: next)
                payload = b
                offset = n
            default:
                offset = try NoiseProto.skipField(data, offset: next, wireType: wt)
            }
        }
        return NoiseTransportFrame(chunkId: chunkId, chunkIndex: chunkIndex, totalChunks: totalChunks, payload: payload)
    }

    static func encodeNoiseFrames(_ data: Data, chunkId: Int64? = nil) throws -> [Data] {
        let selectedId: Int64
        if let cid = chunkId {
            selectedId = cid
        } else {
            let bytes = PairingCrypto.randomBytes(8)
            selectedId = bytes.withUnsafeBytes { $0.load(as: Int64.self) }
        }
        let total = max(1, (data.count + maxChunkPayload - 1) / maxChunkPayload)
        guard UInt32(total) <= maxTotalChunks else {
            throw NoiseError.protocolFailure("Payload too large for noise framing")
        }
        if data.isEmpty {
            return [try encodeNoiseFrame(NoiseTransportFrame(chunkId: selectedId, chunkIndex: 0, totalChunks: 1, payload: Data()))]
        }
        var frames: [Data] = []
        frames.reserveCapacity(total)
        for idx in 0..<total {
            let start = idx * maxChunkPayload
            let end = min(start + maxChunkPayload, data.count)
            let slice = data.subdata(in: (data.startIndex + start)..<(data.startIndex + end))
            frames.append(try encodeNoiseFrame(NoiseTransportFrame(
                chunkId: selectedId,
                chunkIndex: UInt32(idx),
                totalChunks: UInt32(total),
                payload: slice
            )))
        }
        return frames
    }

    final class Decoder {
        private final class Assembly {
            let total: Int
            let createdAt: Date
            var chunks: [Int: Data] = [:]
            var totalBytes = 0

            init(total: Int, createdAt: Date) {
                self.total = total
                self.createdAt = createdAt
            }
        }

        private var pending: [Int64: Assembly] = [:]
        private var poisoned = false

        func decode(_ frameBytes: Data) throws -> Data? {
            if poisoned { throw NoiseError.protocolFailure("NoiseFrameDecoder poisoned") }
            do {
                let frame = try decodeNoiseFrame(frameBytes)
                guard frame.totalChunks >= 1 && frame.totalChunks <= maxTotalChunks else {
                    throw NoiseError.protocolFailure("Invalid totalChunks")
                }
                guard frame.chunkIndex < frame.totalChunks else {
                    throw NoiseError.protocolFailure("chunkIndex out of range")
                }
                guard frame.payload.count <= maxChunkPayload else {
                    throw NoiseError.protocolFailure("Noise frame payload too large")
                }
                let now = Date()
                pending = pending.filter { now.timeIntervalSince($0.value.createdAt) <= assemblyTtlSeconds }

                let totalInt = Int(frame.totalChunks)
                let idxInt = Int(frame.chunkIndex)
                let asm: Assembly
                if let existing = pending[frame.chunkId] {
                    asm = existing
                } else {
                    guard pending.count < maxPendingAssemblies else {
                        throw NoiseError.protocolFailure("Too many pending noise assemblies")
                    }
                    let created = Assembly(total: totalInt, createdAt: now)
                    pending[frame.chunkId] = created
                    asm = created
                }
                guard asm.total == totalInt, asm.chunks[idxInt] == nil else {
                    pending.removeValue(forKey: frame.chunkId)
                    throw NoiseError.protocolFailure("Inconsistent or duplicate noise chunk")
                }
                asm.totalBytes += frame.payload.count
                guard asm.totalBytes <= maxAssemblyBytes else {
                    pending.removeValue(forKey: frame.chunkId)
                    throw NoiseError.protocolFailure("Noise assembly exceeded byte budget")
                }
                asm.chunks[idxInt] = frame.payload
                if asm.chunks.count < asm.total { return nil }
                pending.removeValue(forKey: frame.chunkId)
                if asm.total == 1 { return asm.chunks[0] }
                var out = Data(capacity: asm.totalBytes)
                for i in 0..<asm.total {
                    if let c = asm.chunks[i] { out.append(c) }
                }
                return out
            } catch {
                poisoned = true
                throw error
            }
        }
    }
}

enum NoiseServiceType: UInt64 {
    case daemon = 0
    case sentinel = 1
    case vault = 2
    case authd = 3
    case gadget = 6
}

enum NoiseResetCode: Int32 {
    case unspecified = 0
    case cancelled = 1
    case timeout = 2
    case protocolError = 3
    case refusedStream = 4
    case internalError = 5
    case serviceUnavailable = 6
}

struct NoiseHeader {
    let key: String
    let value: String
}

enum ServiceFrameValue {
    case request(verb: String, path: String, headers: [NoiseHeader], body: Data, endBody: Bool)
    case response(status: Int32, headers: [NoiseHeader], body: Data, endBody: Bool)
    case bodyChunk(data: Data, endBody: Bool)
    case reset(code: NoiseResetCode, reason: String)
}

struct ServiceFrame {
    let streamId: Int64
    let value: ServiceFrameValue?
}

enum NoiseEnvelope {
    static func encodeHeader(_ h: NoiseHeader) throws -> Data {
        var out = Data()
        if !h.key.isEmpty { out.append(try NoiseProto.stringField(1, h.key)) }
        if !h.value.isEmpty { out.append(try NoiseProto.stringField(2, h.value)) }
        return out
    }

    static func decodeHeader(_ data: Data) throws -> NoiseHeader {
        var k = ""
        var v = ""
        var off = 0
        while off < data.count {
            let (fn, wt, next) = try NoiseProto.readKey(data, offset: off)
            switch fn {
            case 1:
                guard wt == NoiseProto.wireDelimited else { throw NoiseError.proto("Header.key wrong wire") }
                let (b, n) = try NoiseProto.readDelimited(data, offset: next)
                k = String(data: b, encoding: .utf8) ?? ""
                off = n
            case 2:
                guard wt == NoiseProto.wireDelimited else { throw NoiseError.proto("Header.value wrong wire") }
                let (b, n) = try NoiseProto.readDelimited(data, offset: next)
                v = String(data: b, encoding: .utf8) ?? ""
                off = n
            default:
                off = try NoiseProto.skipField(data, offset: next, wireType: wt)
            }
        }
        return NoiseHeader(key: k, value: v)
    }

    static func encodeRequest(verb: String, path: String, headers: [NoiseHeader], body: Data, endBody: Bool) throws -> Data {
        var out = Data()
        if !verb.isEmpty { out.append(try NoiseProto.stringField(1, verb)) }
        if !path.isEmpty { out.append(try NoiseProto.stringField(2, path)) }
        for h in headers {
            out.append(try NoiseProto.delimitedField(3, encodeHeader(h)))
        }
        if !body.isEmpty { out.append(try NoiseProto.bytesField(4, body)) }
        if endBody { out.append(try NoiseProto.boolField(5, true)) }
        return out
    }

    static func decodeResponse(_ data: Data) throws -> ServiceFrameValue {
        var status: Int32 = 0
        var headers: [NoiseHeader] = []
        var body = Data()
        var endBody = false
        var off = 0
        while off < data.count {
            let (fn, wt, next) = try NoiseProto.readKey(data, offset: off)
            switch fn {
            case 1:
                guard wt == NoiseProto.wireVarint else { throw NoiseError.proto("Response.status wrong wire") }
                let (v, n) = try NoiseProto.readVarint(data, offset: next)
                status = Int32(truncatingIfNeeded: v)
                off = n
            case 2:
                guard wt == NoiseProto.wireDelimited else { throw NoiseError.proto("Response.headers wrong wire") }
                let (b, n) = try NoiseProto.readDelimited(data, offset: next)
                headers.append(try decodeHeader(b))
                off = n
            case 3:
                guard wt == NoiseProto.wireDelimited else { throw NoiseError.proto("Response.body wrong wire") }
                let (b, n) = try NoiseProto.readDelimited(data, offset: next)
                body = b
                off = n
            case 4:
                guard wt == NoiseProto.wireVarint else { throw NoiseError.proto("Response.endBody wrong wire") }
                let (v, n) = try NoiseProto.readVarint(data, offset: next)
                endBody = (v != 0)
                off = n
            default:
                off = try NoiseProto.skipField(data, offset: next, wireType: wt)
            }
        }
        return .response(status: status, headers: headers, body: body, endBody: endBody)
    }

    static func encodeBodyChunk(data: Data, endBody: Bool) throws -> Data {
        var out = Data()
        if !data.isEmpty { out.append(try NoiseProto.bytesField(1, data)) }
        if endBody { out.append(try NoiseProto.boolField(2, true)) }
        return out
    }

    static func decodeBodyChunk(_ data: Data) throws -> ServiceFrameValue {
        var chunkData = Data()
        var endBody = false
        var off = 0
        while off < data.count {
            let (fn, wt, next) = try NoiseProto.readKey(data, offset: off)
            switch fn {
            case 1:
                guard wt == NoiseProto.wireDelimited else { throw NoiseError.proto("BodyChunk.data wrong wire") }
                let (b, n) = try NoiseProto.readDelimited(data, offset: next)
                chunkData = b
                off = n
            case 2:
                guard wt == NoiseProto.wireVarint else { throw NoiseError.proto("BodyChunk.endBody wrong wire") }
                let (v, n) = try NoiseProto.readVarint(data, offset: next)
                endBody = (v != 0)
                off = n
            default:
                off = try NoiseProto.skipField(data, offset: next, wireType: wt)
            }
        }
        return .bodyChunk(data: chunkData, endBody: endBody)
    }

    static func encodeReset(code: NoiseResetCode, reason: String) throws -> Data {
        var out = Data()
        if code != .unspecified { out.append(try NoiseProto.int32Field(1, code.rawValue)) }
        if !reason.isEmpty { out.append(try NoiseProto.stringField(2, reason)) }
        return out
    }

    static func decodeReset(_ data: Data) throws -> ServiceFrameValue {
        var code: NoiseResetCode = .unspecified
        var reason = ""
        var off = 0
        while off < data.count {
            let (fn, wt, next) = try NoiseProto.readKey(data, offset: off)
            switch fn {
            case 1:
                guard wt == NoiseProto.wireVarint else { throw NoiseError.proto("Reset.code wrong wire") }
                let (v, n) = try NoiseProto.readVarint(data, offset: next)
                let raw = Int32(truncatingIfNeeded: v)
                code = NoiseResetCode(rawValue: raw) ?? .unspecified
                off = n
            case 2:
                guard wt == NoiseProto.wireDelimited else { throw NoiseError.proto("Reset.reason wrong wire") }
                let (b, n) = try NoiseProto.readDelimited(data, offset: next)
                reason = String(data: b, encoding: .utf8) ?? ""
                off = n
            default:
                off = try NoiseProto.skipField(data, offset: next, wireType: wt)
            }
        }
        return .reset(code: code, reason: reason)
    }

    static func encodeServiceFrame(_ frame: ServiceFrame) throws -> Data {
        var out = Data()
        if frame.streamId != 0 { out.append(try NoiseProto.int64Field(1, frame.streamId)) }
        if let v = frame.value {
            switch v {
            case let .request(verb, path, headers, body, endBody):
                out.append(try NoiseProto.delimitedField(2, encodeRequest(verb: verb, path: path, headers: headers, body: body, endBody: endBody)))
            case .response:
                throw NoiseError.proto("Client never encodes Response")
            case let .bodyChunk(data, endBody):
                out.append(try NoiseProto.delimitedField(4, encodeBodyChunk(data: data, endBody: endBody)))
            case let .reset(code, reason):
                out.append(try NoiseProto.delimitedField(5, encodeReset(code: code, reason: reason)))
            }
        }
        return out
    }

    static func decodeServiceFrame(_ data: Data) throws -> ServiceFrame {
        var streamId: Int64 = 0
        var value: ServiceFrameValue?
        var off = 0
        while off < data.count {
            let (fn, wt, next) = try NoiseProto.readKey(data, offset: off)
            switch fn {
            case 1:
                guard wt == NoiseProto.wireVarint else { throw NoiseError.proto("stream_id wrong wire") }
                let (v, n) = try NoiseProto.readVarint(data, offset: next)
                streamId = Int64(bitPattern: v)
                off = n
            case 2:
                throw NoiseError.protocolFailure("Unexpected request frame from server")
            case 3:
                guard wt == NoiseProto.wireDelimited else { throw NoiseError.proto("response wrong wire") }
                let (b, n) = try NoiseProto.readDelimited(data, offset: next)
                value = try decodeResponse(b)
                off = n
            case 4:
                guard wt == NoiseProto.wireDelimited else { throw NoiseError.proto("body_chunk wrong wire") }
                let (b, n) = try NoiseProto.readDelimited(data, offset: next)
                value = try decodeBodyChunk(b)
                off = n
            case 5:
                guard wt == NoiseProto.wireDelimited else { throw NoiseError.proto("reset wrong wire") }
                let (b, n) = try NoiseProto.readDelimited(data, offset: next)
                value = try decodeReset(b)
                off = n
            default:
                off = try NoiseProto.skipField(data, offset: next, wireType: wt)
            }
        }
        return ServiceFrame(streamId: streamId, value: value)
    }

    static func encodeServiceRequest(service: NoiseServiceType, payload: Data) throws -> Data {
        var out = Data()
        if service != .daemon {
            out.append(try NoiseProto.varintField(1, service.rawValue))
        }
        if !payload.isEmpty {
            out.append(try NoiseProto.bytesField(2, payload))
        }
        return out
    }

    static func decodeServiceResponse(_ data: Data) throws -> Data {
        var payload = Data()
        var off = 0
        while off < data.count {
            let (fn, wt, next) = try NoiseProto.readKey(data, offset: off)
            if fn == 1 {
                guard wt == NoiseProto.wireDelimited else { throw NoiseError.proto("ServiceResponse.payload wrong wire") }
                let (b, n) = try NoiseProto.readDelimited(data, offset: next)
                payload = b
                off = n
            } else {
                off = try NoiseProto.skipField(data, offset: next, wireType: wt)
            }
        }
        return payload
    }
}

enum NoiseXX {
    static let protocolName = Data("Noise_XX_25519_AESGCM_SHA256".utf8)
    static let dhKeyLen = 32
    static let aeadTagLen = 16
    static let minMsg2Len = dhKeyLen + (dhKeyLen + aeadTagLen) + aeadTagLen
    static let minMsg3Len = dhKeyLen + aeadTagLen + aeadTagLen
    private static let maxSafeNonce: UInt64 = (1 << 53) - 1
    private static let allZeros32 = Data(count: 32)

    private static let lowOrderPoints: [Data] = [
        Data(count: 32),
        { var d = Data(count: 32); d[0] = 1; return d }(),
        Data([0xE0, 0xEB, 0x7A, 0x7C, 0x3B, 0x41, 0xB8, 0xAE, 0x16, 0x56, 0xE3, 0xFA, 0xF1, 0x9F, 0xC4, 0x6A,
              0xDA, 0x09, 0x8D, 0xEB, 0x9C, 0x32, 0xB1, 0xFD, 0x86, 0x62, 0x05, 0x16, 0x5F, 0x49, 0xB8, 0x00]),
        Data([0x5F, 0x9C, 0x95, 0xBC, 0xA3, 0x50, 0x8C, 0x24, 0xB1, 0xD0, 0xB1, 0x55, 0x9C, 0x83, 0xEF, 0x5B,
              0x04, 0x44, 0x5C, 0xC4, 0x58, 0x1C, 0x8E, 0x86, 0xD8, 0x22, 0x4E, 0xDD, 0xD0, 0x9F, 0x11, 0x57]),
        Data((0..<32).map { $0 == 0 ? 0xEC : ($0 == 31 ? 0x7F : 0xFF) }),
        Data((0..<32).map { $0 == 0 ? 0xED : ($0 == 31 ? 0x7F : 0xFF) }),
        Data((0..<32).map { $0 == 0 ? 0xEE : ($0 == 31 ? 0x7F : 0xFF) }),
    ]

    struct KeyPair25519 {
        let privateKey: Data
        let publicKey: Data
    }

    static func generateKeyPair() -> KeyPair25519 {
        let priv = PairingCrypto.randomBytes(32)
        var pub = Data(count: 32)
        priv.withUnsafeBytes { pPtr in
            pub.withUnsafeMutableBytes { outPtr in
                muse_x25519_public_key(
                    outPtr.bindMemory(to: UInt8.self).baseAddress,
                    pPtr.bindMemory(to: UInt8.self).baseAddress
                )
            }
        }
        return KeyPair25519(privateKey: priv, publicKey: pub)
    }

    static func x25519Dh(privateKey: Data, peerPublicKey: Data) throws -> Data {
        guard privateKey.count == dhKeyLen, peerPublicKey.count == dhKeyLen else {
            throw NoiseError.protocolFailure("x25519: invalid key length")
        }
        for low in lowOrderPoints {
            if peerPublicKey == low {
                throw NoiseError.protocolFailure("x25519: rejected low-order public key")
            }
        }
        var shared = Data(count: 32)
        privateKey.withUnsafeBytes { sPtr in
            peerPublicKey.withUnsafeBytes { uPtr in
                shared.withUnsafeMutableBytes { outPtr in
                    muse_x25519(
                        outPtr.bindMemory(to: UInt8.self).baseAddress,
                        sPtr.bindMemory(to: UInt8.self).baseAddress,
                        uPtr.bindMemory(to: UInt8.self).baseAddress
                    )
                }
            }
        }
        if shared == allZeros32 {
            throw NoiseError.protocolFailure("x25519: DH produced all-zeros output")
        }
        return shared
    }

    private static func hkdf2(chainingKey: Data, ikm: Data) -> (Data, Data) {
        let tempKey = PairingCrypto.hmacSha256(key: chainingKey, message: ikm)
        let out1 = PairingCrypto.hmacSha256(key: tempKey, message: Data([0x01]))
        var in2 = Data(out1)
        in2.append(0x02)
        let out2 = PairingCrypto.hmacSha256(key: tempKey, message: in2)
        return (out1, out2)
    }

    private static func nonceIv(_ nonce: UInt64) -> Data {
        var iv = Data(count: 12)
        var be = nonce.bigEndian
        withUnsafeBytes(of: &be) { bytes in
            iv.replaceSubrange(4..<12, with: bytes)
        }
        return iv
    }

    final class CipherState {
        private let lock = NSLock()
        private var key: Data?
        private var nonce: UInt64 = 0
        private var poisoned = false

        func initializeKey(_ rawKey: Data) throws {
            lock.lock()
            defer { lock.unlock() }
            if poisoned { throw NoiseError.protocolFailure("CipherState poisoned") }
            guard rawKey.count == 32 else { throw NoiseError.protocolFailure("AES-GCM key must be 32 bytes") }
            key = Data(rawKey)
            nonce = 0
        }

        func encryptWithAd(_ ad: Data, plaintext: Data) throws -> Data {
            lock.lock()
            defer { lock.unlock() }
            if poisoned { throw NoiseError.protocolFailure("CipherState poisoned") }
            guard let k = key else { return Data(plaintext) }
            guard nonce < maxSafeNonce else {
                poisoned = true
                throw NoiseError.protocolFailure("CipherState nonce exhausted")
            }
            let n = nonce
            nonce += 1
            do {
                let sealed = try PairingCrypto.aesGcmEncrypt(key: k, nonce12: NoiseXX.nonceIv(n), plaintext: plaintext, aad: ad)
                var out = Data(capacity: sealed.ciphertext.count + 16)
                out.append(sealed.ciphertext)
                out.append(sealed.tag)
                return out
            } catch {
                poisoned = true
                throw NoiseError.protocolFailure("CipherState encrypt failed")
            }
        }

        func decryptWithAd(_ ad: Data, ciphertext: Data) throws -> Data {
            lock.lock()
            defer { lock.unlock() }
            if poisoned { throw NoiseError.protocolFailure("CipherState poisoned") }
            guard let k = key else { return Data(ciphertext) }
            guard nonce < maxSafeNonce else {
                poisoned = true
                throw NoiseError.protocolFailure("CipherState nonce exhausted")
            }
            guard ciphertext.count >= aeadTagLen else {
                poisoned = true
                throw NoiseError.protocolFailure("Ciphertext shorter than tag")
            }
            let n = nonce
            nonce += 1
            let splitIdx = ciphertext.endIndex - aeadTagLen
            let ct = ciphertext.subdata(in: ciphertext.startIndex..<splitIdx)
            let tag = ciphertext.subdata(in: splitIdx..<ciphertext.endIndex)
            do {
                return try PairingCrypto.aesGcmDecrypt(key: k, nonce12: NoiseXX.nonceIv(n), ciphertext: ct, tag: tag, aad: ad)
            } catch {
                poisoned = true
                throw NoiseError.protocolFailure("CipherState decrypt failed")
            }
        }
    }

    private final class SymmetricState {
        private var ck = Data(count: 32)
        private var h = Data(count: 32)
        private var cipher = CipherState()

        func initialize() {
            var padded = Data(count: 32)
            padded.replaceSubrange(0..<NoiseXX.protocolName.count, with: NoiseXX.protocolName)
            h = padded
            ck = Data(padded)
            mixHash(Data())
        }

        func mixHash(_ data: Data) {
            var buf = Data(capacity: h.count + data.count)
            buf.append(h)
            buf.append(data)
            h = PairingCrypto.sha256(buf)
        }

        func mixKey(_ ikm: Data) throws {
            let (newCk, tempK) = NoiseXX.hkdf2(chainingKey: ck, ikm: ikm)
            ck = newCk
            let nextCipher = CipherState()
            try nextCipher.initializeKey(tempK)
            cipher = nextCipher
        }

        func encryptAndHash(_ plaintext: Data) throws -> Data {
            let ct = try cipher.encryptWithAd(h, plaintext: plaintext)
            mixHash(ct)
            return ct
        }

        func decryptAndHash(_ ciphertext: Data) throws -> Data {
            let pt = try cipher.decryptWithAd(h, ciphertext: ciphertext)
            mixHash(ciphertext)
            return pt
        }

        func split() throws -> (CipherState, CipherState) {
            let (k1, k2) = NoiseXX.hkdf2(chainingKey: ck, ikm: Data())
            ck.resetBytes(in: 0..<ck.count)
            h.resetBytes(in: 0..<h.count)
            let c1 = CipherState()
            let c2 = CipherState()
            try c1.initializeKey(k1)
            try c2.initializeKey(k2)
            return (c1, c2)
        }
    }

    final class Initiator {
        private let ss = SymmetricState()
        private var e: KeyPair25519?
        private var s: KeyPair25519?
        private var re: Data?
        private var phase = 0

        func initialize() {
            precondition(phase == 0)
            ss.initialize()
            phase = 1
        }

        func writeMessage1() throws -> Data {
            precondition(phase == 1)
            let ekp = NoiseXX.generateKeyPair()
            e = ekp
            ss.mixHash(ekp.publicKey)
            _ = try ss.encryptAndHash(Data())
            phase = 2
            return ekp.publicKey
        }

        func readMessage2(_ msg: Data) throws -> Data {
            precondition(phase == 2)
            guard msg.count >= NoiseXX.minMsg2Len, let ekp = e else {
                phase = 6
                throw NoiseError.protocolFailure("NoiseXX msg2 too short")
            }
            do {
                let s0 = msg.startIndex
                let peerE = msg.subdata(in: s0..<(s0 + dhKeyLen))
                re = peerE
                ss.mixHash(peerE)
                let ee = try NoiseXX.x25519Dh(privateKey: ekp.privateKey, peerPublicKey: peerE)
                try ss.mixKey(ee)

                let s1 = s0 + dhKeyLen
                let s2 = s1 + dhKeyLen + aeadTagLen
                let peerS = try ss.decryptAndHash(msg.subdata(in: s1..<s2))
                let es = try NoiseXX.x25519Dh(privateKey: ekp.privateKey, peerPublicKey: peerS)
                try ss.mixKey(es)

                let payload = try ss.decryptAndHash(msg.subdata(in: s2..<msg.endIndex))
                phase = 3
                return payload
            } catch {
                phase = 6
                throw error
            }
        }

        func writeMessage3() throws -> Data {
            precondition(phase == 3)
            guard let peerE = re else {
                phase = 6
                throw NoiseError.protocolFailure("Missing peer ephemeral")
            }
            do {
                let skp = NoiseXX.generateKeyPair()
                s = skp
                let encS = try ss.encryptAndHash(skp.publicKey)
                let se = try NoiseXX.x25519Dh(privateKey: skp.privateKey, peerPublicKey: peerE)
                try ss.mixKey(se)
                let encPayload = try ss.encryptAndHash(Data())
                phase = 4
                return encS + encPayload
            } catch {
                phase = 6
                throw error
            }
        }

        func split() throws -> (send: CipherState, recv: CipherState) {
            precondition(phase == 4)
            phase = 5
            let res = try ss.split()
            e = nil; s = nil; re = nil
            return res
        }
    }

    final class Responder {
        private let ss = SymmetricState()
        private let payload: Data
        private var e: KeyPair25519?
        private var phase = 0

        init(payload: Data = Data()) {
            self.payload = payload
        }

        func initialize() {
            precondition(phase == 0)
            ss.initialize()
            phase = 1
        }

        func readMessage1AndWriteMessage2(_ msg1: Data) throws -> Data {
            precondition(phase == 1)
            guard msg1.count >= dhKeyLen else { throw NoiseError.protocolFailure("msg1 too short") }
            let peerE = msg1.subdata(in: msg1.startIndex..<(msg1.startIndex + dhKeyLen))
            ss.mixHash(peerE)
            _ = try ss.decryptAndHash(msg1.subdata(in: (msg1.startIndex + dhKeyLen)..<msg1.endIndex))

            let ekp = NoiseXX.generateKeyPair()
            e = ekp
            ss.mixHash(ekp.publicKey)
            try ss.mixKey(NoiseXX.x25519Dh(privateKey: ekp.privateKey, peerPublicKey: peerE))

            let skp = NoiseXX.generateKeyPair()
            let encS = try ss.encryptAndHash(skp.publicKey)
            try ss.mixKey(NoiseXX.x25519Dh(privateKey: skp.privateKey, peerPublicKey: peerE))
            let encPayload = try ss.encryptAndHash(payload)
            phase = 3
            return ekp.publicKey + encS + encPayload
        }

        func readMessage3(_ msg3: Data) throws {
            precondition(phase == 3)
            guard msg3.count >= minMsg3Len, let ekp = e else {
                throw NoiseError.protocolFailure("msg3 too short")
            }
            let split = msg3.startIndex + dhKeyLen + aeadTagLen
            let rs = try ss.decryptAndHash(msg3.subdata(in: msg3.startIndex..<split))
            try ss.mixKey(NoiseXX.x25519Dh(privateKey: ekp.privateKey, peerPublicKey: rs))
            _ = try ss.decryptAndHash(msg3.subdata(in: split..<msg3.endIndex))
            phase = 4
        }

        func split() throws -> (send: CipherState, recv: CipherState) {
            precondition(phase == 4)
            phase = 5
            let (c1, c2) = try ss.split()
            return (c2, c1)
        }
    }
}

final class NoiseTransport {
    private let lock = NSLock()
    private let sendCipher: NoiseXX.CipherState
    private let recvCipher: NoiseXX.CipherState
    private let decoder = NoiseFraming.Decoder()
    private var nextStreamId: Int64 = 1
    private var dead = false
    private let emptyAd = Data()

    init(sendCipher: NoiseXX.CipherState, recvCipher: NoiseXX.CipherState) {
        self.sendCipher = sendCipher
        self.recvCipher = recvCipher
    }

    func encryptHttpRequest(
        method: String,
        path: String,
        body: Data = Data(),
        service: NoiseServiceType = .daemon,
        headers: [NoiseHeader] = []
    ) throws -> (streamId: Int64, frames: [Data]) {
        return try sendApplicationRequest(method: method, path: path, body: body, service: service, headers: headers, endBody: true)
    }

    func startStreamRequest(
        method: String,
        path: String,
        service: NoiseServiceType = .daemon,
        headers: [NoiseHeader] = []
    ) throws -> (streamId: Int64, frames: [Data]) {
        return try sendApplicationRequest(method: method, path: path, body: Data(), service: service, headers: headers, endBody: false)
    }

    private func sendApplicationRequest(
        method: String,
        path: String,
        body: Data,
        service: NoiseServiceType,
        headers: [NoiseHeader],
        endBody: Bool
    ) throws -> (streamId: Int64, frames: [Data]) {
        lock.lock()
        defer { lock.unlock() }
        guard !dead else { throw NoiseError.protocolFailure("NoiseTransport is dead") }
        do {
            let sid = nextStreamId
            nextStreamId += 1
            let frame = ServiceFrame(streamId: sid, value: .request(verb: method, path: path, headers: headers, body: body, endBody: endBody))
            return (sid, try encryptFrameLocked(service: service, frame: frame))
        } catch {
            dead = true
            throw error
        }
    }

    func encryptBodyChunk(streamId: Int64, data: Data, service: NoiseServiceType = .daemon, endBody: Bool = false) throws -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        guard !dead else { throw NoiseError.protocolFailure("NoiseTransport is dead") }
        do {
            let frame = ServiceFrame(streamId: streamId, value: .bodyChunk(data: data, endBody: endBody))
            return try encryptFrameLocked(service: service, frame: frame)
        } catch {
            dead = true
            throw error
        }
    }

    func encryptReset(streamId: Int64, service: NoiseServiceType = .daemon, reason: String = "", code: NoiseResetCode = .cancelled) throws -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        guard !dead else { throw NoiseError.protocolFailure("NoiseTransport is dead") }
        do {
            let frame = ServiceFrame(streamId: streamId, value: .reset(code: code, reason: reason))
            return try encryptFrameLocked(service: service, frame: frame)
        } catch {
            dead = true
            throw error
        }
    }

    func decryptFrame(_ ciphertext: Data) throws -> ServiceFrame? {
        lock.lock()
        defer { lock.unlock() }
        guard !dead else { throw NoiseError.protocolFailure("NoiseTransport is dead") }
        do {
            let plain = try recvCipher.decryptWithAd(emptyAd, ciphertext: ciphertext)
            guard let reassembled = try decoder.decode(plain) else { return nil }
            let payload = try NoiseEnvelope.decodeServiceResponse(reassembled)
            guard !payload.isEmpty else { throw NoiseError.protocolFailure("Empty ServiceResponse payload") }
            return try NoiseEnvelope.decodeServiceFrame(payload)
        } catch {
            dead = true
            throw error
        }
    }

    private func encryptFrameLocked(service: NoiseServiceType, frame: ServiceFrame) throws -> [Data] {
        let frameBytes = try NoiseEnvelope.encodeServiceFrame(frame)
        let reqBytes = try NoiseEnvelope.encodeServiceRequest(service: service, payload: frameBytes)
        let protoFrames = try NoiseFraming.encodeNoiseFrames(reqBytes)
        return try protoFrames.map { try sendCipher.encryptWithAd(emptyAd, plaintext: $0) }
    }
}
