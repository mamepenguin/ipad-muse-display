import CommonCrypto
import Foundation
import Security

enum PairingCryptoError: Error {
    case invalidBase64Url
    case invalidCounter
    case invalidKeyMaterial
    case cryptoFailure(String)
}

struct P256KeyPair {
    let privateKey: SecKey
    let publicKeyBytes: Data // 65-byte uncompressed point (0x04 || X || Y)
}

struct DerivedPairingKeys {
    let sessionSecret: Data
    let mobileTxKey: Data
    let mobileRxKey: Data
    let sessionId: Data
}

enum PairingCrypto {
    static let pairingVersion = 5
    static let pairingModel = "hatch_link"
    static let pairingSuite = "p256-hkdf-sha256-aes-gcm-v1"
    static let policyButton = "confirm_press"
    static let policyApp = "confirm_app"
    static let authOfficial = "fleet_ecdsa_p256_v1"
    static let authCommunity = "none"
    static let buttonConfirmTimeoutS = 60

    static let recordLabel = "hatch-link ble setup v1"
    static let sessionIdLabel = Data("hatch-link session id v1".utf8)
    static let directionToDevice = 0
    static let directionFromDevice = 1

    static let errorInvalidHello = "error_pairing_invalid_hello"
    static let errorDecrypt = "error_pairing_decrypt"

    private static let p256PointBytes = 65
    private static let tagBytes = 16
    private static let sessionIdBytes = 16
    private static let maxB64Chars = 4096

    static func sha256(_ data: Data) -> Data {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes { buf in
            _ = CC_SHA256(buf.baseAddress, CC_LONG(data.count), &digest)
        }
        return Data(digest)
    }

    static func hmacSha256(key: Data, message: Data) -> Data {
        var mac = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        key.withUnsafeBytes { keyBuf in
            message.withUnsafeBytes { msgBuf in
                CCHmac(
                    CCHmacAlgorithm(kCCHmacAlgSHA256),
                    keyBuf.baseAddress,
                    key.count,
                    msgBuf.baseAddress,
                    message.count,
                    &mac
                )
            }
        }
        return Data(mac)
    }

    static func hkdfSha256(ikm: Data, salt: Data, info: Data, length: Int) -> Data {
        let actualSalt = salt.isEmpty ? Data(count: Int(CC_SHA256_DIGEST_LENGTH)) : salt
        let prk = hmacSha256(key: actualSalt, message: ikm)
        return hkdfExpand(prk: prk, info: info, length: length)
    }

    static func hkdfExpand(prk: Data, info: Data, length: Int) -> Data {
        var okm = Data()
        var previous = Data()
        var counter: UInt8 = 1
        while okm.count < length {
            var input = Data()
            input.append(previous)
            input.append(info)
            input.append(counter)
            previous = hmacSha256(key: prk, message: input)
            okm.append(previous)
            counter &+= 1
        }
        return okm.prefix(length)
    }

    static func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed: \(status)")
        return Data(bytes)
    }

    static func b64UrlEncode(_ data: Data) -> String {
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func b64UrlDecode(_ text: String?, maxChars: Int = maxB64Chars) throws -> Data {
        guard let text = text, !text.isEmpty, text.count <= maxChars, text.count % 4 != 1 else {
            throw PairingCryptoError.invalidBase64Url
        }
        for scalar in text.unicodeScalars {
            let v = scalar.value
            let ok = (v >= 0x41 && v <= 0x5A) ||
                (v >= 0x61 && v <= 0x7A) ||
                (v >= 0x30 && v <= 0x39) ||
                v == 0x2D || v == 0x5F
            if !ok {
                throw PairingCryptoError.invalidBase64Url
            }
        }
        var padded = text
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = padded.count % 4
        if rem > 0 {
            padded += String(repeating: "=", count: 4 - rem)
        }
        guard let data = Data(base64Encoded: padded) else {
            throw PairingCryptoError.invalidBase64Url
        }
        return data
    }

    static func parseCounter(_ text: String?) throws -> UInt64 {
        guard let text = text, !text.isEmpty else {
            throw PairingCryptoError.invalidCounter
        }
        for scalar in text.unicodeScalars {
            if scalar.value < 0x30 || scalar.value > 0x39 {
                throw PairingCryptoError.invalidCounter
            }
        }
        guard let value = UInt64(text) else {
            throw PairingCryptoError.invalidCounter
        }
        return value
    }

    static func generateP256KeyPair() throws -> P256KeyPair {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: false,
            ],
        ]
        var error: Unmanaged<CFError>?
        guard let priv = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw PairingCryptoError.cryptoFailure("SecKeyCreateRandomKey: \(error?.takeRetainedValue().localizedDescription ?? "unknown")")
        }
        guard let pub = SecKeyCopyPublicKey(priv),
              let rawPub = SecKeyCopyExternalRepresentation(pub, &error) as Data?,
              rawPub.count == p256PointBytes,
              rawPub.first == 0x04 else {
            throw PairingCryptoError.cryptoFailure("Failed to export P-256 public key")
        }
        return P256KeyPair(privateKey: priv, publicKeyBytes: rawPub)
    }

    static func importP256PublicKey(_ uncompressed65: Data) throws -> SecKey {
        guard uncompressed65.count == p256PointBytes, uncompressed65.first == 0x04 else {
            throw PairingCryptoError.invalidKeyMaterial
        }
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits as String: 256,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(uncompressed65 as CFData, attributes as CFDictionary, &error) else {
            throw PairingCryptoError.invalidKeyMaterial
        }
        return key
    }

    // SecKeyCreateWithData accepts 0x04 || X || Y || d (97 bytes) for a P-256 private key.
    static func importP256PrivateKey(uncompressedPub65: Data, scalar32: Data) throws -> SecKey {
        guard uncompressedPub65.count == p256PointBytes,
              uncompressedPub65.first == 0x04,
              scalar32.count == 32 else {
            throw PairingCryptoError.invalidKeyMaterial
        }
        var combined = Data(capacity: 97)
        combined.append(uncompressedPub65)
        combined.append(scalar32)
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits as String: 256,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(combined as CFData, attributes as CFDictionary, &error) else {
            throw PairingCryptoError.invalidKeyMaterial
        }
        return key
    }

    static func computeP256Ecdh(privateKey: SecKey, peerUncompressed65: Data) throws -> Data {
        let peerPub = try importP256PublicKey(peerUncompressed65)
        var error: Unmanaged<CFError>?
        guard let rawSecret = SecKeyCopyKeyExchangeResult(
            privateKey,
            .ecdhKeyExchangeStandard,
            peerPub,
            [:] as CFDictionary,
            &error
        ) as Data? else {
            throw PairingCryptoError.cryptoFailure("ECDH failed: \(error?.takeRetainedValue().localizedDescription ?? "unknown")")
        }
        if rawSecret.count == 32 {
            return rawSecret
        }
        if rawSecret.count > 32 {
            return rawSecret.suffix(32)
        }
        return Data(count: 32 - rawSecret.count) + rawSecret
    }

    static func buildTranscript(
        community: Bool,
        authEpoch: Int,
        policy: String,
        deviceId: String,
        nodeId: String,
        mac: String,
        firmwareVersion: String,
        mobilePub: String,
        devicePub: String,
        mobileNonce: String,
        deviceNonce: String
    ) throws -> String {
        let button = (policy == policyButton)
        guard button || (community && policy == policyApp) else {
            throw PairingCryptoError.invalidKeyMaterial
        }
        guard (community ? authEpoch == 0 : authEpoch > 0) else {
            throw PairingCryptoError.invalidKeyMaterial
        }
        let fields = [deviceId, nodeId, mac, firmwareVersion, mobilePub, devicePub, mobileNonce, deviceNonce]
        guard fields.allSatisfy({ !$0.isEmpty }) else {
            throw PairingCryptoError.invalidKeyMaterial
        }
        return [
            "hatch-link-pairing-v\(pairingVersion)",
            "version=\(pairingVersion)",
            "initiator_role=mobile",
            "responder_role=link",
            "device_id=\(deviceId)",
            "node_id=\(nodeId)",
            "mac=\(mac)",
            "model=\(pairingModel)",
            "firmware_version=\(firmwareVersion)",
            "selected_cipher_suite=\(pairingSuite)",
            "pairing_auth=\(community ? authCommunity : authOfficial)",
            "pairing_auth_epoch=\(authEpoch)",
            "pairing_policy=\(policy)",
            "confirm_timeout_seconds=\(button ? buttonConfirmTimeoutS : 0)",
            "mobile_pub=\(mobilePub)",
            "device_pub=\(devicePub)",
            "mobile_nonce=\(mobileNonce)",
            "device_nonce=\(deviceNonce)",
        ].joined(separator: "\n")
    }

    static func deriveSessionKeys(
        ecdhSecret: Data,
        mobileNonce: Data,
        deviceNonce: Data,
        transcriptHash: Data
    ) -> DerivedPairingKeys {
        var saltInput = Data()
        saltInput.append(mobileNonce)
        saltInput.append(deviceNonce)
        saltInput.append(transcriptHash)
        let salt = sha256(saltInput)

        let sessionSecret = hkdfSha256(
            ikm: ecdhSecret,
            salt: salt,
            info: Data(recordLabel.utf8),
            length: 32
        )
        let mobileTx = hkdfExpand(prk: sessionSecret, info: Data("mobile->device".utf8), length: 32)
        let mobileRx = hkdfExpand(prk: sessionSecret, info: Data("device->mobile".utf8), length: 32)

        var sidInput = Data()
        sidInput.append(sessionIdLabel)
        sidInput.append(transcriptHash)
        sidInput.append(ecdhSecret)
        let sessionId = sha256(sidInput).prefix(sessionIdBytes)

        return DerivedPairingKeys(
            sessionSecret: sessionSecret,
            mobileTxKey: mobileTx,
            mobileRxKey: mobileRx,
            sessionId: Data(sessionId)
        )
    }

    static func recordNonce(direction: Int, counter: UInt64) -> Data {
        var nonce = Data(count: 12)
        nonce[0] = UInt8(direction & 0xFF)
        var be = counter.bigEndian
        withUnsafeBytes(of: &be) { bytes in
            nonce.replaceSubrange(4..<12, with: bytes)
        }
        return nonce
    }

    static func recordAad(sessionIdB64: String, direction: Int, counter: UInt64) -> Data {
        let arrow = (direction == directionToDevice) ? "m2d" : "d2m"
        return Data("\(recordLabel)|\(sessionIdB64)|\(arrow)|\(counter)".utf8)
    }

    static func aesGcmEncrypt(
        key: Data,
        nonce12: Data,
        plaintext: Data,
        aad: Data
    ) throws -> (ciphertext: Data, tag: Data) {
        guard key.count == 32, nonce12.count == 12 else {
            throw PairingCryptoError.invalidKeyMaterial
        }
        var ciphertext = Data(count: plaintext.count)
        var tag = Data(count: tagBytes)

        let rc: Int32 = key.withUnsafeBytes { keyPtr in
            nonce12.withUnsafeBytes { ivPtr in
                aad.withUnsafeBytes { aadPtr in
                    plaintext.withUnsafeBytes { ptPtr in
                        ciphertext.withUnsafeMutableBytes { ctPtr in
                            tag.withUnsafeMutableBytes { tagPtr in
                                muse_aes256_gcm_encrypt(
                                    keyPtr.bindMemory(to: UInt8.self).baseAddress,
                                    ivPtr.bindMemory(to: UInt8.self).baseAddress,
                                    aad.isEmpty ? nil : aadPtr.bindMemory(to: UInt8.self).baseAddress,
                                    aad.count,
                                    plaintext.isEmpty ? nil : ptPtr.bindMemory(to: UInt8.self).baseAddress,
                                    plaintext.count,
                                    plaintext.isEmpty ? nil : ctPtr.bindMemory(to: UInt8.self).baseAddress,
                                    tagPtr.bindMemory(to: UInt8.self).baseAddress
                                )
                            }
                        }
                    }
                }
            }
        }
        guard rc == 0 else {
            throw PairingCryptoError.cryptoFailure("AES-256-GCM encrypt failed (\(rc))")
        }
        return (ciphertext, tag)
    }

    static func aesGcmDecrypt(
        key: Data,
        nonce12: Data,
        ciphertext: Data,
        tag: Data,
        aad: Data
    ) throws -> Data {
        guard key.count == 32, nonce12.count == 12, tag.count == tagBytes else {
            throw PairingCryptoError.invalidKeyMaterial
        }
        var plaintext = Data(count: ciphertext.count)

        let rc: Int32 = key.withUnsafeBytes { keyPtr in
            nonce12.withUnsafeBytes { ivPtr in
                aad.withUnsafeBytes { aadPtr in
                    ciphertext.withUnsafeBytes { ctPtr in
                        tag.withUnsafeBytes { tagPtr in
                            plaintext.withUnsafeMutableBytes { ptPtr in
                                muse_aes256_gcm_decrypt(
                                    keyPtr.bindMemory(to: UInt8.self).baseAddress,
                                    ivPtr.bindMemory(to: UInt8.self).baseAddress,
                                    aad.isEmpty ? nil : aadPtr.bindMemory(to: UInt8.self).baseAddress,
                                    aad.count,
                                    ciphertext.isEmpty ? nil : ctPtr.bindMemory(to: UInt8.self).baseAddress,
                                    ciphertext.count,
                                    tagPtr.bindMemory(to: UInt8.self).baseAddress,
                                    ciphertext.isEmpty ? nil : ptPtr.bindMemory(to: UInt8.self).baseAddress
                                )
                            }
                        }
                    }
                }
            }
        }
        guard rc == 0 else {
            throw PairingCryptoError.cryptoFailure("AES-256-GCM decrypt failed (\(rc))")
        }
        return plaintext
    }
}
