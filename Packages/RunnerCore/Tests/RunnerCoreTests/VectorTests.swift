import XCTest
@testable import RunnerCore

final class VectorTests: XCTestCase {
    private func loadJSON(_ name: String) throws -> [String: Any] {
        let url = try XCTUnwrap(Bundle.module.url(
            forResource: name, withExtension: "json"))
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func hex(_ string: String) -> Data {
        var data = Data()
        var index = string.startIndex
        while index < string.endIndex {
            let next = string.index(index, offsetBy: 2)
            data.append(UInt8(string[index..<next], radix: 16)!)
            index = next
        }
        return data
    }

    private func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: CPace appendix B.3

    func testCpaceAppendixB3() throws {
        let v = try loadJSON("cpace-b3")
        let prs = hex(v["prs"] as! String)
        let ci = hex(v["ci"] as! String)
        let sid = hex(v["sid"] as! String)
        let a = try Cpace(prs: prs, ci: ci, sid: sid,
                          scalarSource: hex(v["ya"] as! String))
        let b = try Cpace(prs: prs, ci: ci, sid: sid,
                          scalarSource: hex(v["yb"] as! String))
        XCTAssertEqual(hexString(a.share), v["Ya"] as! String)
        XCTAssertEqual(hexString(b.share), v["Yb"] as! String)
        let iskA = try a.isk(peerShare: b.share, sid: sid, initiator: true,
                             ada: Data("ADa".utf8), adb: Data("ADb".utf8))
        let iskB = try b.isk(peerShare: a.share, sid: sid, initiator: false,
                             ada: Data("ADa".utf8), adb: Data("ADb".utf8))
        XCTAssertEqual(hexString(iskA), v["isk"] as! String)
        XCTAssertEqual(iskA, iskB)
        for point in v["invalidPoints"] as! [String] {
            XCTAssertThrowsError(try a.isk(
                peerShare: hex(point), sid: sid, initiator: true))
        }
        XCTAssertThrowsError(try Cpace(
            prs: Data("123456".utf8), ci: Data(), sid: Data(),
            scalarSource: Data(count: 32)))
    }

    // MARK: Channel golden vectors

    private func channelVector() throws -> [String: Any] {
        try loadJSON("channel")
    }

    private func pairClient(_ v: [String: Any], pin: String)
        throws -> (client: PairingClient, frame: Data) {
        let inputs = v["inputs"] as! [String: Any]
        return try PairingClient.start(
            staticPrivateKey: hex(inputs["browserStatic"] as! String),
            pin: pin,
            sid: hex(inputs["sid"] as! String),
            scalarSource: hex(inputs["browserScalar"] as! String),
            fixedEphemeral: hex(inputs["browserEphemeral"] as! String))
    }

    func testPairingFrames() throws {
        let v = try channelVector()
        let inputs = v["inputs"] as! [String: Any]
        let pair = v["pair"] as! [String]
        var (client, frame) = try pairClient(v, pin: inputs["pin"] as! String)
        XCTAssertEqual(hexString(frame), pair[0])
        let (transport, finish, hostKey) = try client.finish(
            replyFrame: hex(pair[1]), deviceName: inputs["name"] as! String)
        XCTAssertEqual(hexString(finish), pair[2])
        XCTAssertEqual(hexString(hostKey), v["hostPublic"] as! String)
        _ = transport
    }

    func testWrongPinFrames() throws {
        let v = try channelVector()
        let inputs = v["inputs"] as! [String: Any]
        let wrong = v["wrongPin"] as! [String]
        var (client, frame) = try pairClient(v, pin: inputs["wrongPin"] as! String)
        XCTAssertEqual(hexString(frame), wrong[0])
        let (_, finish, _) = try client.finish(
            replyFrame: hex(wrong[1]), deviceName: inputs["name"] as! String)
        XCTAssertEqual(hexString(finish), wrong[2])
        XCTAssertEqual(hexString(ChannelFrame.make(
            ChannelFrame.reject, Data("wrongPin".utf8))), wrong[3])
    }

    func testConnectFrames() throws {
        let v = try channelVector()
        let inputs = v["inputs"] as! [String: Any]
        let connect = v["connect"] as! [String]
        var (client, frame) = try ConnectClient.start(
            staticPrivateKey: hex(inputs["browserStatic"] as! String),
            hostPublicKey: hex(v["hostPublic"] as! String),
            fixedEphemeral: hex(inputs["browserEphemeral"] as! String))
        XCTAssertEqual(hexString(frame), connect[0])
        _ = try client.accept(frame: hex(connect[1]))

        let unknown = v["unknownDevice"] as! [String]
        XCTAssertEqual(connect[0], unknown[0])
        XCTAssertThrowsError(try client.accept(frame: hex(unknown[1]))) { error in
            XCTAssertEqual(error as? ChannelError, .reject("unknownDevice"))
        }
    }

    func testRecordsAfterPairing() throws {
        let v = try channelVector()
        let inputs = v["inputs"] as! [String: Any]
        let pair = v["pair"] as! [String]
        var (client, _) = try pairClient(v, pin: inputs["pin"] as! String)
        let (transport, _, _) = try client.finish(
            replyFrame: hex(pair[1]), deviceName: inputs["name"] as! String)
        var records = Records(transport: transport)
        let vectorRecords = v["records"] as! [[String: Any]]

        // Byte-exact send direction: encrypting the vector's browser
        // record plaintexts with our transport reproduces its frames.
        var sender = transport
        for record in vectorRecords where record["from"] as! String == "browser" {
            let frame = ChannelFrame.make(
                ChannelFrame.data,
                try sender.encrypt(hex(record["plaintext"] as! String)))
            XCTAssertEqual(hexString(frame), record["frame"] as! String)
        }

        // Records layer queues and frames a whole message as one
        // end record when it fits.
        let message = vectorRecords
            .filter { $0["from"] as! String == "browser" }
            .map { hex($0["plaintext"] as! String) }
            .reduce(Data()) { $0 + $1.dropFirst() }
        try records.queue(message: message)
        let first = try XCTUnwrap(records.nextFrame())
        XCTAssertEqual(first.first, ChannelFrame.data)
        XCTAssertEqual(first.count, 1 + 16 + 1 + message.count)

        // Host record decrypts to its plaintext body.
        let hostRecord = try XCTUnwrap(
            vectorRecords.first { $0["from"] as! String == "host" })
        let received = try records.receive(frame: hex(hostRecord["frame"] as! String))
        let expected = hex(hostRecord["plaintext"] as! String).dropFirst()
        XCTAssertEqual(received, Data(expected))
    }

    func testRecordsRoundTripAndCredit() throws {
        // Two transports from one pairing cannot talk to each other;
        // use the vector host record path above for interop and a
        // synthetic split check here via queue/nextFrame sizes.
        let v = try channelVector()
        let inputs = v["inputs"] as! [String: Any]
        let pair = v["pair"] as! [String]
        var (client, _) = try pairClient(v, pin: inputs["pin"] as! String)
        let (transport, _, _) = try client.finish(
            replyFrame: hex(pair[1]), deviceName: inputs["name"] as! String)
        var records = Records(transport: transport)
        let big = Data(count: 200_000)
        try records.queue(message: big)
        var frames = 0
        var totalBody = 0
        while let frame = try records.nextFrame() {
            frames += 1
            totalBody += frame.count - 1 - 16 - 1
            if frames > 10 { break }
        }
        XCTAssertEqual(totalBody, big.count)
        XCTAssertEqual(frames, 4) // ceil(200000 / 65518)
    }

    // MARK: Companion fixtures

    func testOverviewFixture() throws {
        let url = try XCTUnwrap(Bundle.module.url(
            forResource: "overview_push", withExtension: "json"))
        let data = try Data(contentsOf: url)
        guard case .push(.overview(let overview)) = CompanionMessage.decode(data)
        else {
            XCTFail("overview push did not decode")
            return
        }
        XCTAssertEqual(overview.projects.first?.name, "runner")
        XCTAssertEqual(overview.tabs.first?.paneSessions.count, 2)
        XCTAssertEqual(overview.missions.first?.members.count, 2)
        XCTAssertEqual(overview.missions.first?.asks.count, 2)
        XCTAssertFalse(overview.sessions.isEmpty)
    }

    func testRepExpander() {
        var expander = RepExpander()
        // "ab" + CSI 3 b -> abbbb ; preceding char survives cursor move.
        var out = expander.feed(Data("ab\u{1B}[3b".utf8))
        XCTAssertEqual(String(decoding: out, as: UTF8.self), "abbbb")
        out = expander.feed(Data("\u{1B}[2D\u{1B}[2b".utf8))
        XCTAssertEqual(String(decoding: out, as: UTF8.self), "\u{1B}[2Dbb")
        // Split sequence across chunks.
        out = expander.feed(Data("\u{1B}[".utf8))
        XCTAssertEqual(out.count, 0)
        out = expander.feed(Data("4b".utf8))
        XCTAssertEqual(String(decoding: out, as: UTF8.self), "bbbb")
        // Restore from snapshot precedingChar.
        expander.restore(precedingChar: "c")
        out = expander.feed(Data("\u{1B}[2b".utf8))
        XCTAssertEqual(String(decoding: out, as: UTF8.self), "cc")
        // UTF-8 graphic character.
        out = expander.feed(Data("é\u{1B}[2b".utf8))
        XCTAssertEqual(String(decoding: out, as: UTF8.self), "ééé")
    }
}
