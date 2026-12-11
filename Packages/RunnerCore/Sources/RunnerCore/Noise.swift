import CryptoKit
import Foundation

/// Errors from the channel layer. `reject` carries the host's ASCII
/// reason (noPin / pinLocked / wrongPin / unknownDevice / busy /
/// badHandshake); it is unauthenticated diagnostics, per spec.
public enum ChannelError: Error, Equatable {
    case badHandshake
    case reject(String)
}

/// Noise transport cipher states after a completed handshake.
/// ChaChaPoly with counter nonces (4 zero bytes + little-endian u64).
public struct NoiseTransport {
    private var sendKey: Data
    private var receiveKey: Data
    private var sendNonce: UInt64 = 0
    private var receiveNonce: UInt64 = 0

    init(sendKey: Data, receiveKey: Data) {
        self.sendKey = sendKey
        self.receiveKey = receiveKey
    }

    private static func nonce(_ counter: UInt64) throws -> ChaChaPoly.Nonce {
        var bytes = Data(count: 4)
        withUnsafeBytes(of: counter.littleEndian) { bytes.append(contentsOf: $0) }
        return try ChaChaPoly.Nonce(data: bytes)
    }

    public mutating func encrypt(_ plaintext: Data) throws -> Data {
        let sealed = try ChaChaPoly.seal(
            plaintext,
            using: SymmetricKey(data: sendKey),
            nonce: Self.nonce(sendNonce))
        sendNonce += 1
        return sealed.ciphertext + sealed.tag
    }

    public mutating func decrypt(_ ciphertext: Data) throws -> Data {
        guard ciphertext.count >= 16 else { throw ChannelError.badHandshake }
        let box = try ChaChaPoly.SealedBox(
            nonce: Self.nonce(receiveNonce),
            ciphertext: ciphertext.dropLast(16),
            tag: ciphertext.suffix(16))
        let plaintext: Data
        do {
            plaintext = try ChaChaPoly.open(box, using: SymmetricKey(data: receiveKey))
        } catch {
            throw ChannelError.badHandshake
        }
        receiveNonce += 1
        return plaintext
    }
}

enum NoiseToken {
    case e, s, ee, es, se, ss, psk
}

/// Minimal Noise handshake state machine for the two patterns Runner
/// uses: XXpsk3 (pairing) and IK (reconnect), both
/// 25519_ChaChaPoly_SHA256. Implements the Noise spec's symmetric
/// state directly; verified against the channel golden vectors.
struct NoiseHandshake {
    let initiator: Bool
    private let hasPSK: Bool
    private let messagePatterns: [[NoiseToken]]
    private var messageIndex = 0

    private let staticPrivate: Curve25519.KeyAgreement.PrivateKey
    private var ephemeralPrivate: Curve25519.KeyAgreement.PrivateKey?
    private let fixedEphemeral: Data?
    private(set) var remoteStatic: Data?
    private var remoteEphemeral: Data?

    private var h: Data
    private var ck: Data
    private var k: Data?
    private var n: UInt64 = 0
    var psk: Data?

    init(protocolName: String,
         prologue: Data,
         initiator: Bool,
         staticPrivateKey: Data,
         remoteStatic: Data?,
         fixedEphemeral: Data? = nil) throws {
        self.initiator = initiator
        self.fixedEphemeral = fixedEphemeral
        self.remoteStatic = remoteStatic
        do {
            staticPrivate = try Curve25519.KeyAgreement.PrivateKey(
                rawRepresentation: staticPrivateKey)
        } catch {
            throw ChannelError.badHandshake
        }
        switch protocolName {
        case "Noise_XXpsk3_25519_ChaChaPoly_SHA256":
            messagePatterns = [[.e], [.e, .ee, .s, .es], [.s, .se, .psk]]
            hasPSK = true
        case "Noise_IK_25519_ChaChaPoly_SHA256":
            messagePatterns = [[.e, .es, .s, .ss], [.e, .ee, .se]]
            hasPSK = false
        default:
            throw ChannelError.badHandshake
        }
        let name = Data(protocolName.utf8)
        if name.count <= 32 {
            h = name + Data(count: 32 - name.count)
        } else {
            h = Data(SHA256.hash(data: name))
        }
        ck = h
        mixHash(prologue)
        // IK pre-message: responder's static key.
        if protocolName.hasPrefix("Noise_IK") {
            if initiator {
                guard let remoteStatic else { throw ChannelError.badHandshake }
                mixHash(remoteStatic)
            } else {
                mixHash(staticPrivate.publicKey.rawRepresentation)
            }
        }
    }

    // MARK: Symmetric state

    private mutating func mixHash(_ data: Data) {
        h = Data(SHA256.hash(data: h + data))
    }

    private static func hkdf(salt: Data, ikm: Data, outputs: Int) -> [Data] {
        let tempKey = Data(HMAC<SHA256>.authenticationCode(
            for: ikm, using: SymmetricKey(data: salt)))
        var result: [Data] = []
        var previous = Data()
        for i in 1...outputs {
            previous = Data(HMAC<SHA256>.authenticationCode(
                for: previous + Data([UInt8(i)]),
                using: SymmetricKey(data: tempKey)))
            result.append(previous)
        }
        return result
    }

    private mutating func mixKey(_ ikm: Data) {
        let out = Self.hkdf(salt: ck, ikm: ikm, outputs: 2)
        ck = out[0]
        k = out[1]
        n = 0
    }

    private mutating func mixKeyAndHash(_ ikm: Data) {
        let out = Self.hkdf(salt: ck, ikm: ikm, outputs: 3)
        ck = out[0]
        mixHash(out[1])
        k = out[2]
        n = 0
    }

    private func dh(_ privateKey: Curve25519.KeyAgreement.PrivateKey,
                    _ publicKey: Data) throws -> Data {
        do {
            let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicKey)
            let secret = try privateKey.sharedSecretFromKeyAgreement(with: peer)
            let bytes = secret.withUnsafeBytes { Data($0) }
            guard bytes.contains(where: { $0 != 0 }) else {
                throw ChannelError.badHandshake
            }
            return bytes
        } catch let error as ChannelError {
            throw error
        } catch {
            throw ChannelError.badHandshake
        }
    }

    private mutating func encryptAndHash(_ plaintext: Data) throws -> Data {
        guard let k else {
            mixHash(plaintext)
            return plaintext
        }
        var nonceBytes = Data(count: 4)
        withUnsafeBytes(of: n.littleEndian) { nonceBytes.append(contentsOf: $0) }
        let sealed = try ChaChaPoly.seal(
            plaintext,
            using: SymmetricKey(data: k),
            nonce: ChaChaPoly.Nonce(data: nonceBytes),
            authenticating: h)
        n += 1
        let ciphertext = sealed.ciphertext + sealed.tag
        mixHash(ciphertext)
        return ciphertext
    }

    private mutating func decryptAndHash(_ ciphertext: Data) throws -> Data {
        guard let k else {
            mixHash(ciphertext)
            return ciphertext
        }
        guard ciphertext.count >= 16 else { throw ChannelError.badHandshake }
        var nonceBytes = Data(count: 4)
        withUnsafeBytes(of: n.littleEndian) { nonceBytes.append(contentsOf: $0) }
        let plaintext: Data
        do {
            let box = try ChaChaPoly.SealedBox(
                nonce: ChaChaPoly.Nonce(data: nonceBytes),
                ciphertext: ciphertext.dropLast(16),
                tag: ciphertext.suffix(16))
            plaintext = try ChaChaPoly.open(
                box, using: SymmetricKey(data: k), authenticating: h)
        } catch {
            throw ChannelError.badHandshake
        }
        n += 1
        mixHash(ciphertext)
        return plaintext
    }

    // MARK: Messages

    mutating func writeMessage(payload: Data) throws -> Data {
        guard messageIndex < messagePatterns.count else {
            throw ChannelError.badHandshake
        }
        var out = Data()
        for token in messagePatterns[messageIndex] {
            switch token {
            case .e:
                let ephemeral: Curve25519.KeyAgreement.PrivateKey
                if let fixedEphemeral {
                    ephemeral = try Curve25519.KeyAgreement.PrivateKey(
                        rawRepresentation: fixedEphemeral)
                } else {
                    ephemeral = Curve25519.KeyAgreement.PrivateKey()
                }
                ephemeralPrivate = ephemeral
                let pub = ephemeral.publicKey.rawRepresentation
                out.append(pub)
                mixHash(pub)
                if hasPSK { mixKey(pub) }
            case .s:
                out.append(try encryptAndHash(staticPrivate.publicKey.rawRepresentation))
            case .ee:
                guard let e = ephemeralPrivate, let re = remoteEphemeral else {
                    throw ChannelError.badHandshake
                }
                mixKey(try dh(e, re))
            case .es:
                if initiator {
                    guard let e = ephemeralPrivate, let rs = remoteStatic else {
                        throw ChannelError.badHandshake
                    }
                    mixKey(try dh(e, rs))
                } else {
                    guard let re = remoteEphemeral else { throw ChannelError.badHandshake }
                    mixKey(try dh(staticPrivate, re))
                }
            case .se:
                if initiator {
                    guard let re = remoteEphemeral else { throw ChannelError.badHandshake }
                    mixKey(try dh(staticPrivate, re))
                } else {
                    guard let e = ephemeralPrivate, let rs = remoteStatic else {
                        throw ChannelError.badHandshake
                    }
                    mixKey(try dh(e, rs))
                }
            case .ss:
                guard let rs = remoteStatic else { throw ChannelError.badHandshake }
                mixKey(try dh(staticPrivate, rs))
            case .psk:
                guard let psk else { throw ChannelError.badHandshake }
                mixKeyAndHash(psk)
            }
        }
        out.append(try encryptAndHash(payload))
        messageIndex += 1
        return out
    }

    mutating func readMessage(_ rawMessage: Data) throws -> Data {
        let message = Data(rawMessage)
        guard messageIndex < messagePatterns.count else {
            throw ChannelError.badHandshake
        }
        var offset = 0
        func take(_ count: Int) throws -> Data {
            guard message.count - offset >= count else {
                throw ChannelError.badHandshake
            }
            defer { offset += count }
            return message.subdata(in: offset..<(offset + count))
        }
        for token in messagePatterns[messageIndex] {
            switch token {
            case .e:
                let pub = try take(32)
                remoteEphemeral = pub
                mixHash(pub)
                if hasPSK { mixKey(pub) }
            case .s:
                let length = k == nil ? 32 : 48
                remoteStatic = try decryptAndHash(take(length))
            case .ee:
                guard let e = ephemeralPrivate, let re = remoteEphemeral else {
                    throw ChannelError.badHandshake
                }
                mixKey(try dh(e, re))
            case .es:
                if initiator {
                    guard let e = ephemeralPrivate, let rs = remoteStatic else {
                        throw ChannelError.badHandshake
                    }
                    mixKey(try dh(e, rs))
                } else {
                    guard let re = remoteEphemeral else { throw ChannelError.badHandshake }
                    mixKey(try dh(staticPrivate, re))
                }
            case .se:
                if initiator {
                    guard let re = remoteEphemeral else { throw ChannelError.badHandshake }
                    mixKey(try dh(staticPrivate, re))
                } else {
                    guard let e = ephemeralPrivate, let rs = remoteStatic else {
                        throw ChannelError.badHandshake
                    }
                    mixKey(try dh(e, rs))
                }
            case .ss:
                guard let rs = remoteStatic else { throw ChannelError.badHandshake }
                mixKey(try dh(staticPrivate, rs))
            case .psk:
                guard let psk else { throw ChannelError.badHandshake }
                mixKeyAndHash(psk)
            }
        }
        let payload = try decryptAndHash(message.subdata(in: offset..<message.count))
        messageIndex += 1
        return payload
    }

    func split() -> NoiseTransport {
        let out = Self.hkdf(salt: ck, ikm: Data(), outputs: 2)
        return initiator
            ? NoiseTransport(sendKey: out[0], receiveKey: out[1])
            : NoiseTransport(sendKey: out[1], receiveKey: out[0])
    }
}
