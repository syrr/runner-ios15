import Foundation

/// Client side of the Runner channel handshake (spec Phase 3, "The
/// channel"). Frames start with a kind byte; on the relay client route
/// each WebSocket binary frame is exactly one channel frame.
public enum ChannelFrame {
    public static let connect: UInt8 = 0x01
    public static let accept: UInt8 = 0x02
    public static let pair: UInt8 = 0x03
    public static let pairReply: UInt8 = 0x04
    public static let pairFinish: UInt8 = 0x05
    public static let data: UInt8 = 0x06
    public static let reject: UInt8 = 0x07

    public static let maxFrame = 65_536
    public static let pairPrologue = Data("runner-pair-v1".utf8)
    public static let connectPrologue = Data("runner-connect-v1".utf8)

    public static func make(_ kind: UInt8, _ body: Data) -> Data {
        var out = Data([kind])
        out.append(body)
        return out
    }

    /// Returns the body when `frame` has the expected kind, throws
    /// `ChannelError.reject` for a reject frame, else badHandshake.
    public static func body(of frame: Data, expecting kind: UInt8) throws -> Data {
        guard frame.count <= maxFrame, let first = frame.first else {
            throw ChannelError.badHandshake
        }
        if first == reject {
            throw ChannelError.reject(
                String(decoding: frame.dropFirst(), as: UTF8.self))
        }
        guard first == kind else { throw ChannelError.badHandshake }
        return Data(frame.dropFirst())
    }
}

/// PIN pairing, client (initiator) side.
public struct PairingClient {
    private var noise: NoiseHandshake
    private let cpace: Cpace
    private let sid: Data

    /// Builds the `pair` frame: sid (16) + CPace Ya (32) + XXpsk3 msg1.
    /// `scalarSource`/`fixedEphemeral` are injectable for golden vectors.
    public static func start(staticPrivateKey: Data,
                             pin: String,
                             sid: Data,
                             scalarSource: Data,
                             fixedEphemeral: Data? = nil)
        throws -> (client: PairingClient, frame: Data) {
        precondition(sid.count == 16)
        var noise = try NoiseHandshake(
            protocolName: "Noise_XXpsk3_25519_ChaChaPoly_SHA256",
            prologue: ChannelFrame.pairPrologue,
            initiator: true,
            staticPrivateKey: staticPrivateKey,
            remoteStatic: nil,
            fixedEphemeral: fixedEphemeral)
        let cpace = try Cpace(
            prs: Data(pin.utf8), ci: ChannelFrame.pairPrologue,
            sid: sid, scalarSource: scalarSource)
        let first = try noise.writeMessage(payload: Data())
        let frame = ChannelFrame.make(
            ChannelFrame.pair, sid + cpace.share + first)
        return (PairingClient(noise: noise, cpace: cpace, sid: sid), frame)
    }

    /// Consumes `pairReply` (Yb 32 + XXpsk3 msg2), produces the
    /// `pairFinish` frame carrying {"name": ...}, the transport state,
    /// and the host identity key learned inside the exchange. The host
    /// key is only trustworthy once the first data frame decrypts.
    public mutating func finish(replyFrame: Data, deviceName: String)
        throws -> (transport: NoiseTransport, frame: Data, hostPublicKey: Data) {
        let body = try ChannelFrame.body(of: replyFrame, expecting: ChannelFrame.pairReply)
        guard body.count == 128 else { throw ChannelError.badHandshake }
        let isk = try cpace.isk(
            peerShare: body.prefix(32), sid: sid, initiator: true)
        _ = try noise.readMessage(body.dropFirst(32))
        noise.psk = isk.prefix(32)
        let payload = try JSONSerialization.data(
            withJSONObject: ["name": deviceName])
        let finish = try noise.writeMessage(payload: payload)
        guard let hostKey = noise.remoteStatic, hostKey.count == 32 else {
            throw ChannelError.badHandshake
        }
        return (noise.split(),
                ChannelFrame.make(ChannelFrame.pairFinish, finish),
                hostKey)
    }
}

/// Reconnect with a paired key, client (initiator) side: Noise IK.
public struct ConnectClient {
    private var noise: NoiseHandshake

    public static func start(staticPrivateKey: Data,
                             hostPublicKey: Data,
                             fixedEphemeral: Data? = nil)
        throws -> (client: ConnectClient, frame: Data) {
        var noise = try NoiseHandshake(
            protocolName: "Noise_IK_25519_ChaChaPoly_SHA256",
            prologue: ChannelFrame.connectPrologue,
            initiator: true,
            staticPrivateKey: staticPrivateKey,
            remoteStatic: hostPublicKey,
            fixedEphemeral: fixedEphemeral)
        let first = try noise.writeMessage(payload: Data())
        return (ConnectClient(noise: noise),
                ChannelFrame.make(ChannelFrame.connect, first))
    }

    public mutating func accept(frame: Data) throws -> NoiseTransport {
        let body = try ChannelFrame.body(of: frame, expecting: ChannelFrame.accept)
        guard body.count == 48 else { throw ChannelError.badHandshake }
        _ = try noise.readMessage(body)
        return noise.split()
    }
}
