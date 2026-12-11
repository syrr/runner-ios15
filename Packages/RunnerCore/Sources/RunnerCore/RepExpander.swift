import Foundation

/// Expands REP (CSI Ps b, "repeat preceding graphic character") in a
/// terminal byte stream before it reaches the emulator.
///
/// The host's snapshot carries `precedingChar`/`unfinishedLen` so the
/// client can restore REP state exactly (spec, Terminals). SwiftTerm's
/// REP repeats the cell left of the cursor and resets across controls,
/// which does not match the host, so REP is expanded here instead:
/// the last graphic character printed in the stream is tracked across
/// cursor movements and controls, and CSI Ps b is replaced by that
/// character repeated Ps times. Incomplete escape sequences and
/// UTF-8 scalars at a chunk boundary are held for the next chunk.
public struct RepExpander {
    /// Last graphic character seen, as UTF-8 bytes.
    public private(set) var precedingChar: Data?
    private var pending = Data()

    public init() {}

    /// Restores the host's preceding character (snapshot replay:
    /// feed the body, restore this, then feed the unfinished suffix).
    public mutating func restore(precedingChar: String?) {
        self.precedingChar = precedingChar.map { Data($0.utf8) }
    }

    public mutating func reset() {
        precedingChar = nil
        pending = Data()
    }

    public mutating func feed(_ chunk: Data) -> Data {
        var input = pending + chunk
        pending = Data()
        var out = Data()
        var i = 0
        let bytes = [UInt8](input)
        input = Data()

        while i < bytes.count {
            let byte = bytes[i]
            if byte == 0x1B {
                // Escape sequence: figure out its extent.
                guard i + 1 < bytes.count else {
                    pending = Data(bytes[i...])
                    break
                }
                let next = bytes[i + 1]
                switch next {
                case 0x5B: // CSI ... final 0x40-0x7E
                    var j = i + 2
                    while j < bytes.count && (0x20...0x3F).contains(bytes[j]) { j += 1 }
                    guard j < bytes.count else {
                        pending = Data(bytes[i...])
                        i = bytes.count
                        continue
                    }
                    let final = bytes[j]
                    let params = bytes[(i + 2)..<j]
                    if final == 0x62, // 'b' = REP, plain numeric params only
                       params.allSatisfy({ (0x30...0x39).contains($0) || $0 == 0x3B }) {
                        let count = Self.repCount(params)
                        if let precedingChar, count > 0 {
                            for _ in 0..<count { out.append(precedingChar) }
                        }
                        // No preceding character: REP prints nothing.
                    } else {
                        out.append(contentsOf: bytes[i...j])
                    }
                    i = j + 1
                case 0x5D, 0x50, 0x58, 0x5E, 0x5F: // OSC/DCS/SOS/PM/APC string
                    // Terminated by BEL (OSC only) or ST (ESC \).
                    var j = i + 2
                    var terminated = false
                    while j < bytes.count {
                        if next == 0x5D && bytes[j] == 0x07 {
                            j += 1
                            terminated = true
                            break
                        }
                        if bytes[j] == 0x1B && j + 1 < bytes.count && bytes[j + 1] == 0x5C {
                            j += 2
                            terminated = true
                            break
                        }
                        j += 1
                    }
                    if !terminated {
                        // Hold the whole string; cap to avoid unbounded growth.
                        if bytes.count - i > 1_048_576 {
                            out.append(contentsOf: bytes[i...])
                        } else {
                            pending = Data(bytes[i...])
                        }
                        i = bytes.count
                        continue
                    }
                    out.append(contentsOf: bytes[i..<j])
                    i = j
                case 0x28, 0x29, 0x2A, 0x2B, 0x23, 0x25: // charset/designate: ESC x <byte>
                    guard i + 2 < bytes.count else {
                        pending = Data(bytes[i...])
                        i = bytes.count
                        continue
                    }
                    out.append(contentsOf: bytes[i...(i + 2)])
                    i += 3
                default: // two-byte escape
                    out.append(contentsOf: bytes[i...(i + 1)])
                    i += 2
                }
            } else if byte < 0x20 || byte == 0x7F {
                // C0 control / DEL: passed through, REP state kept.
                out.append(byte)
                i += 1
            } else {
                // Graphic character: one UTF-8 scalar.
                let length = Self.utf8Length(lead: byte)
                guard length > 0 else {
                    out.append(byte)
                    i += 1
                    continue
                }
                guard i + length <= bytes.count else {
                    pending = Data(bytes[i...])
                    break
                }
                let scalar = Data(bytes[i..<(i + length)])
                out.append(scalar)
                precedingChar = scalar
                i += length
            }
        }
        return out
    }

    private static func repCount(_ params: ArraySlice<UInt8>) -> Int {
        // CSI Ps b: first parameter, default 1. Cap like emulators do.
        let text = String(decoding: params, as: UTF8.self)
        let first = text.split(separator: ";", omittingEmptySubsequences: false)
            .first.map(String.init) ?? ""
        let value = Int(first) ?? 1
        return min(max(value, 1), 100_000)
    }

    private static func utf8Length(lead: UInt8) -> Int {
        switch lead {
        case 0x00...0x7F: return 1
        case 0xC2...0xDF: return 2
        case 0xE0...0xEF: return 3
        case 0xF0...0xF4: return 4
        default: return 0
        }
    }
}
