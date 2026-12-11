import Foundation

/// Records layer over the Noise transport (spec Phase 3, "Records").
/// Plaintext record: 0x00 part / 0x01 end / 0x02 credit (u32 BE).
/// Messages are at most 1 MiB; each direction starts with 512 KiB of
/// credit, returned as messages are handled.
public struct Records {
    public static let initialCredit = 512 * 1024
    public static let creditThreshold = 64 * 1024
    public static let maxMessageSize = 1024 * 1024
    public static let maxRecordBody = 65_518

    private var transport: NoiseTransport
    private var sendCredit = initialCredit
    private var receiveCredit = initialCredit
    private var owedCredit = 0
    private var incoming = Data()
    private var outgoing: [Data] = []
    private var outgoingOffset = 0

    public init(transport: NoiseTransport) {
        self.transport = transport
    }

    public mutating func queue(message: Data) throws {
        guard message.count <= Self.maxMessageSize else {
            throw ChannelError.badHandshake
        }
        outgoing.append(Data(message))
    }

    /// Produces the next channel frame to send, if credit allows.
    /// Credit records go first once enough is owed.
    public mutating func nextFrame() throws -> Data? {
        if owedCredit >= Self.creditThreshold {
            return try creditFrame()
        }
        guard let message = outgoing.first else { return nil }
        let left = message.count - outgoingOffset
        if left > 0 && sendCredit == 0 { return nil }
        let n = min(left, Self.maxRecordBody, sendCredit)
        let end = n == left
        var record = Data([end ? 1 : 0])
        record.append(message.subdata(
            in: outgoingOffset..<(outgoingOffset + n)))
        outgoingOffset += n
        sendCredit -= n
        if end {
            outgoing.removeFirst()
            outgoingOffset = 0
        }
        return ChannelFrame.make(ChannelFrame.data, try transport.encrypt(record))
    }

    /// Credit owed back to the sender but not yet granted.
    public var pendingCredit: Int { owedCredit }

    /// A credit frame for everything handled so far. Without
    /// `force`, only grants once 64 KiB is owed, so a stream of
    /// small output frames doesn't produce one credit frame each;
    /// the caller force-flushes on a short coalescing timer so the
    /// sender (512 KiB initial credit) is never starved.
    public mutating func flushCreditFrame(force: Bool = false) throws -> Data? {
        guard owedCredit > 0,
              force || owedCredit >= Self.creditThreshold else { return nil }
        return try creditFrame()
    }

    private mutating func creditFrame() throws -> Data {
        let n = owedCredit
        owedCredit = 0
        receiveCredit += n
        var record = Data([2])
        withUnsafeBytes(of: UInt32(n).bigEndian) { record.append(contentsOf: $0) }
        return ChannelFrame.make(ChannelFrame.data, try transport.encrypt(record))
    }

    /// Feeds one channel frame; returns a complete companion message
    /// when an `end` record finishes one.
    public mutating func receive(frame: Data) throws -> Data? {
        let body = try ChannelFrame.body(of: frame, expecting: ChannelFrame.data)
        let record = try transport.decrypt(body)
        guard let kind = record.first else { throw ChannelError.badHandshake }
        let bytes = record.dropFirst()
        switch kind {
        case 0, 1:
            guard bytes.count <= receiveCredit,
                  incoming.count + bytes.count <= Self.maxMessageSize else {
                throw ChannelError.badHandshake
            }
            receiveCredit -= bytes.count
            incoming.append(bytes)
            owedCredit += bytes.count
            if kind == 0 { return nil }
            defer { incoming = Data() }
            return incoming
        case 2:
            guard bytes.count == 4 else { throw ChannelError.badHandshake }
            let n = bytes.reduce(0) { ($0 << 8) | Int($1) }
            guard n > 0, n <= Self.initialCredit - sendCredit else {
                throw ChannelError.badHandshake
            }
            sendCredit += n
            return nil
        default:
            throw ChannelError.badHandshake
        }
    }
}
