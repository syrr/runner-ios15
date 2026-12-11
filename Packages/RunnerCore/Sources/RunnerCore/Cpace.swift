import Clibsodium
import CryptoKit
import Foundation

/// CPace (draft-irtf-cfrg-cpace-21), suite CPACE-RISTR255-SHA512,
/// initiator-responder mode, as specified for Runner pairing:
/// PRS = the six-digit PIN, CI = "runner-pair-v1", ADa = ADb = empty.
/// Mirrors `crates/runner-core/src/companion/channel/cpace.rs` in
/// yicheng47/runner; ristretto255 arithmetic comes from libsodium.
public struct Cpace {
    /// This side's share (Ya for the initiator, Yb for the responder).
    public let share: Data
    private let scalar: Data // reduced, 32 bytes

    private static let sodiumReady: Bool = sodium_init() >= 0

    private static func lv(_ fields: [Data]) -> Data {
        var out = Data()
        for field in fields {
            var len = field.count
            while true {
                out.append(UInt8(len & 127) | (len >= 128 ? 128 : 0))
                len >>= 7
                if len == 0 { break }
            }
            out.append(field)
        }
        return out
    }

    private static func generator(prs: Data, ci: Data, sid: Data) throws -> Data {
        let dsi = Data("CPaceRistretto255".utf8)
        let prefixLen = lv([dsi, prs]).count
        let padding = Data(count: max(0, 127 - prefixLen))
        let hash = Data(SHA512.hash(data: lv([dsi, prs, padding, ci, sid])))
        var point = Data(count: 32)
        let ok = point.withUnsafeMutableBytes { out in
            hash.withUnsafeBytes { input in
                crypto_core_ristretto255_from_hash(
                    out.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    input.baseAddress!.assumingMemoryBound(to: UInt8.self))
            }
        }
        guard ok == 0 else { throw ChannelError.badHandshake }
        return point
    }

    /// `scalarSource` is 32 random bytes; the top four bits of the last
    /// byte are cleared before reduction, per draft-21 section 8.3.
    public init(prs: Data, ci: Data, sid: Data, scalarSource: Data) throws {
        precondition(scalarSource.count == 32)
        _ = Self.sodiumReady
        var source = Data(scalarSource)
        source[31] &= 15
        // Scalar::from_bytes_mod_order equivalent: reduce the 32-byte
        // little-endian value modulo L via the 64-byte reduce entry point.
        var wide = source + Data(count: 32)
        var reduced = Data(count: 32)
        crypto_core_ristretto255_scalar_reduce(
            reduced.withUnsafeMutableBytes { $0.baseAddress!.assumingMemoryBound(to: UInt8.self) },
            wide.withUnsafeBytes { $0.baseAddress!.assumingMemoryBound(to: UInt8.self) })
        wide.resetBytes(in: 0..<wide.count)
        guard reduced.contains(where: { $0 != 0 }) else {
            throw ChannelError.badHandshake
        }
        let gen = try Self.generator(prs: prs, ci: ci, sid: sid)
        var share = Data(count: 32)
        let ok = share.withUnsafeMutableBytes { out in
            reduced.withUnsafeBytes { scalarPtr in
                gen.withUnsafeBytes { genPtr in
                    crypto_scalarmult_ristretto255(
                        out.baseAddress!.assumingMemoryBound(to: UInt8.self),
                        scalarPtr.baseAddress!.assumingMemoryBound(to: UInt8.self),
                        genPtr.baseAddress!.assumingMemoryBound(to: UInt8.self))
                }
            }
        }
        guard ok == 0 else { throw ChannelError.badHandshake }
        self.scalar = reduced
        self.share = share
    }

    /// The 64-byte intermediate session key. `initiator` says whether this
    /// side sent the first share.
    public func isk(peerShare: Data, sid: Data, initiator: Bool,
                    ada: Data = Data(), adb: Data = Data()) throws -> Data {
        precondition(peerShare.count == 32)
        let valid = peerShare.withUnsafeBytes {
            crypto_core_ristretto255_is_valid_point(
                $0.baseAddress!.assumingMemoryBound(to: UInt8.self))
        }
        guard valid == 1 else { throw ChannelError.badHandshake }
        var k = Data(count: 32)
        let ok = k.withUnsafeMutableBytes { out in
            scalar.withUnsafeBytes { scalarPtr in
                peerShare.withUnsafeBytes { peerPtr in
                    crypto_scalarmult_ristretto255(
                        out.baseAddress!.assumingMemoryBound(to: UInt8.self),
                        scalarPtr.baseAddress!.assumingMemoryBound(to: UInt8.self),
                        peerPtr.baseAddress!.assumingMemoryBound(to: UInt8.self))
                }
            }
        }
        // libsodium fails when the result is the identity element.
        guard ok == 0 else { throw ChannelError.badHandshake }
        let (a, b) = initiator ? (share, peerShare) : (peerShare, share)
        var input = Self.lv([Data("CPaceRistretto255_ISK".utf8), sid, k])
        input.append(Self.lv([a, ada, b, adb]))
        return Data(SHA512.hash(data: input))
    }
}
