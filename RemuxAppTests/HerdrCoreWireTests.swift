import Foundation
import XCTest
@testable import Remux

/// Herdr core's framing and messages, against a conversation recorded from core 0.1.22
/// (`Fixtures/HerdrCore/core-0.1.22-probe`) and made-up messages for what it doesn't hold.
final class HerdrCoreWireTests: XCTestCase {
    private let decoder = JSONDecoder()

    // MARK: - The recorded conversation

    func testSplitsTheRecordedConversationTheSameWhateverTheReadSizes() throws {
        let recording = try CoreRecording.load()
        let directions = [(recording.server, recording.expected.server), (recording.client, recording.expected.client)]
        XCTAssertEqual(directions.map(\.1.lines.count).reduce(0, +), 2)
        XCTAssertEqual(directions.map(\.1.frames.count).reduce(0, +), 23)
        for (stream, expected) in directions {
            let whole = try CoreRecording.split(stream, inChunksOf: stream.count)
            XCTAssertEqual(whole.lines.map { $0.count + 1 }, expected.lines.map(\.length))
            XCTAssertEqual(whole.frames.count, expected.frames.count)
            var offset = expected.lines.map(\.length).reduce(0, +)
            for (frame, recorded) in zip(whole.frames, expected.frames) {
                XCTAssertEqual(offset, recorded.offset)
                XCTAssertEqual(frame.channel, recorded.channel, "@\(recorded.offset)")
                XCTAssertEqual(frame.kind.rawValue, recorded.kind, "@\(recorded.offset)")
                XCTAssertEqual(frame.payload, recorded.bytes, "@\(recorded.offset)")
                XCTAssertEqual(frame.payload.count, recorded.length, "@\(recorded.offset)")
                offset += HerdrCoreWire.headerLength + frame.payload.count
            }
            XCTAssertEqual(offset, stream.count)
            for size in [1, 2, 9, 10, 97] {
                XCTAssertEqual(try CoreRecording.split(stream, inChunksOf: size), whole, "read \(size) bytes at a time")
            }
        }
    }

    func testDecodesTheRecordedHelloAndReplies() throws {
        let recording = try CoreRecording.load()
        let server = try CoreRecording.split(recording.server, inChunksOf: recording.server.count)
        let recorded = recording.expected.hello

        let helloReply = try decode(server.lines[0], [recorded.id: { try $0.decode(HerdrCoreHello.self, forKey: .result) }])
        XCTAssertEqual(helloReply.id, recorded.id)
        let hello = try XCTUnwrap(try Self.result(helloReply) as? HerdrCoreHello)
        XCTAssertEqual(hello.version, recorded.version)
        XCTAssertEqual(hello.core, HerdrCoreHello.Core(id: recorded.core_id, name: recorded.core_name))
        XCTAssertEqual(hello.methods, Set(recorded.methods))
        XCTAssertEqual(hello.keepsRunningAfterLogout, recorded.keeps_running_after_logout)
        XCTAssertNil(hello.logoutLingerUser)
        XCTAssertNil(hello.incompatibility)

        let decoders: [UInt64: HerdrCoreRPC.ResultDecoder] = [
            2: { try $0.decode(CoreTestAttachReply.self, forKey: .result) },
            3: { try $0.decode(CoreTestAttachReply.self, forKey: .result) },
            4: { try $0.decode(HerdrCoreSubscribed<CoreTestSnapshot>.self, forKey: .result) },
        ]
        let replies = try server.frames.filter { $0.channel == 0 }.map { try decode($0.payload, decoders) }
        XCTAssertEqual(replies.map(\.id), [2, 3, 4])
        let attaches = try replies[0...1].map { try XCTUnwrap(try Self.result($0) as? CoreTestAttachReply) }
        XCTAssertEqual(attaches, [1, 2].map {
            CoreTestAttachReply(channel: $0, terminal: .init(address: "t1", cols: 60, rows: 12), automaticInput: true, resizeNotifications: false)
        })
        let subscribed = try XCTUnwrap(try Self.result(replies[2]) as? HerdrCoreSubscribed<CoreTestSnapshot>)
        XCTAssertEqual(subscribed.channel, 3)
        XCTAssertEqual(subscribed.snapshot, CoreTestSnapshot(seq: 5, terminals: [.init(address: "t1")]))
    }

    func testReadsTheRecordedEventsTheSameWhateverTheFrameBoundaries() throws {
        let recording = try CoreRecording.load()
        let server = try CoreRecording.split(recording.server, inChunksOf: recording.server.count)
        let payloads = server.frames.filter { $0.channel == 3 }.map(\.payload)
        XCTAssertEqual(payloads.count, 2)
        let snapshot = CoreTestSnapshot(seq: 5, terminals: [.init(address: "t1")])

        var framed = HerdrCoreEventReader<CoreTestSnapshot, CoreTestEvent>(after: snapshot)
        let asFramed = try payloads.flatMap { try framed.notifications(in: $0, using: decoder) }
        XCTAssertEqual(asFramed, [
            .event(CoreTestEvent(seq: 6, type: "size", terminal: "t1")),
            .event(CoreTestEvent(seq: 7, type: "size", terminal: "t1")),
        ])
        var bytewise = HerdrCoreEventReader<CoreTestSnapshot, CoreTestEvent>(after: snapshot)
        XCTAssertEqual(try payloads.joined().flatMap { try bytewise.notifications(in: [$0], using: decoder) }, asFramed)
        XCTAssertEqual(bytewise.seq, 7)
    }

    /// Remux's frames are the bytes the recording's client sent, which core took.
    func testMakesTheFramesTheRecordedClientSent() throws {
        let recording = try CoreRecording.load()
        let client = try CoreRecording.split(recording.client, inChunksOf: recording.client.count)
        for (frame, recorded) in zip(client.frames, recording.expected.client.frames) {
            let wire = Array(recording.client[recorded.offset..<(recorded.offset + HerdrCoreWire.headerLength + recorded.length)])
            XCTAssertEqual(frame.bytes, wire, "@\(recorded.offset)")
        }
        let made: [HerdrCoreFrame] = [
            .close(1),
            .data(2, Array("x".utf8)),
            .data(2, [0x7F]),
            .credit(2, count: 637),
            .focus(2, focused: true),
            .resize(2, columns: 50, rows: 10),
            .close(2),
        ]
        XCTAssertEqual(made, client.frames.filter { $0.channel != 0 })

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let requests = client.frames.filter { $0.channel == 0 }.map(\.payload)
        let ours = try [
            encoder.encode(HerdrCoreRPC.Request(id: 2, method: "terminal.attach", params: CoreTestAttachParams(terminal: "t1", cols: 60, rows: 12))),
            encoder.encode(HerdrCoreRPC.Request(id: 3, method: "terminal.attach", params: CoreTestAttachParams(terminal: "t1", cols: 60, rows: 12, history: 50))),
        ]
        XCTAssertEqual(try ours.map { try Self.json(Array($0)) }, try requests[0...1].map(Self.json))

        let hello = try XCTUnwrap(try Self.json(client.lines[0])?.mutableCopy() as? NSMutableDictionary)
        hello["id"] = 0
        XCTAssertEqual(try Self.json(Array(HerdrCoreWire.hello.dropLast())), hello)
        XCTAssertEqual(HerdrCoreWire.hello.last, 0x0A)
    }

    // MARK: - Framing

    func testRefusesAFrameOverCoresMaximumOnceItsHeaderIsIn() throws {
        for length in [HerdrCoreWire.maximumPayload + 1, Int(UInt32.max)] {
            var splitter = HerdrCoreFrameSplitter()
            splitter.append(Self.header(channel: 1, length: length))
            XCTAssertThrowsError(try splitter.nextFrame()) {
                XCTAssertEqual($0 as? HerdrCoreWireError, .frameTooLarge(length))
            }
        }
        var atMaximum = HerdrCoreFrameSplitter()
        atMaximum.append(Self.header(channel: 1, length: HerdrCoreWire.maximumPayload))
        XCTAssertNil(try atMaximum.nextFrame(), "waits for the payload")
    }

    /// A first line too long is refused while it waits for its newline, and when the newline comes in the same read.
    func testRefusesALineLongerThanCoreWrites() throws {
        let tooLong = HerdrCoreWire.maximumLine + 1
        var waiting = HerdrCoreFrameSplitter()
        waiting.append([UInt8](repeating: 0x20, count: HerdrCoreWire.maximumLine))
        XCTAssertNil(try waiting.nextLine())
        waiting.append([0x20])
        XCTAssertThrowsError(try waiting.nextLine()) { XCTAssertEqual($0 as? HerdrCoreWireError, .lineTooLong(tooLong)) }

        var ended = HerdrCoreFrameSplitter()
        ended.append([UInt8](repeating: 0x20, count: tooLong) + [0x0A])
        XCTAssertThrowsError(try ended.nextLine()) { XCTAssertEqual($0 as? HerdrCoreWireError, .lineTooLong(tooLong)) }
    }

    // MARK: - Replies

    func testAReplyCarriesItsCallsResultOrCoresError() throws {
        let decoders: [UInt64: HerdrCoreRPC.ResultDecoder] = [7: { try $0.decode(CoreTestAttachReply.self, forKey: .result) }]

        let refused = try decode(Array(#"{"jsonrpc":"2.0","id":7,"error":{"code":-32000,"message":"no terminal t9","data":{"kind":"not_found","hint":"see `hc ls --all`"}}}"#.utf8), decoders)
        guard case .error(let error) = refused.outcome else { return XCTFail("\(String(describing: refused.outcome))") }
        XCTAssertEqual(error, HerdrCoreCallError(code: -32000, kind: "not_found", message: "no terminal t9", hint: "see `hc ls --all`"))

        // Core's own reader gives a missing kind and hint these values (`RpcError::from_json`).
        let bare = try decode(Array(#"{"id":7,"error":{"code":-32601,"message":"unknown method"}}"#.utf8), decoders)
        guard case .error(let bareError) = bare.outcome else { return XCTFail("\(String(describing: bare.outcome))") }
        XCTAssertEqual(bareError, HerdrCoreCallError(code: -32601, kind: "internal", message: "unknown method", hint: ""))

        let unparsed = try decode(Array(#"{"id":null,"error":{"code":-32700,"message":"bad","data":{"kind":"parse_error","hint":""}}}"#.utf8), decoders)
        XCTAssertNil(unparsed.id)

        let misshapen = try decode(Array(#"{"id":7,"result":{"channel":"three"}}"#.utf8), decoders)
        guard case .result(.failure) = misshapen.outcome else {
            return XCTFail("a result that isn't its call's type fails that call: \(String(describing: misshapen.outcome))")
        }

        XCTAssertNil(try decode(Array(#"{"id":8,"result":{}}"#.utf8), decoders).outcome, "no call waits for it")
        XCTAssertNil(try decode(Array(#"{"id":7,"method":"event","params":{}}"#.utf8), decoders).outcome, "not a reply")
        XCTAssertThrowsError(try decode(Array(#"{"id":7}"#.utf8), decoders), "neither a result nor an error")
    }

    func testTheHelloMustBeRecentEnoughAndOfferWhatRemuxUses() throws {
        let recording = try CoreRecording.load()
        let server = try CoreRecording.split(recording.server, inChunksOf: recording.server.count)
        let line = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(server.lines[0])) as? [String: Any])
        let recorded = try XCTUnwrap(line["result"] as? [String: Any])
        func incompatibility(_ edit: (inout [String: Any]) -> Void) throws -> String? {
            var result = recorded
            edit(&result)
            return try decoder.decode(HerdrCoreHello.self, from: JSONSerialization.data(withJSONObject: result)).incompatibility
        }

        XCTAssertNil(try incompatibility { _ in })
        XCTAssertNil(try incompatibility { $0["version"] = "0.1.11" })
        XCTAssertEqual(try incompatibility { $0["version"] = "0.1.10" }, "it's version 0.1.10, older than 0.1.11")
        XCTAssertEqual(try incompatibility {
            $0["methods"] = (recorded["methods"] as? [String] ?? []).filter { $0 != "doc.get" }
        }, "it lacks doc.get")
    }

    /// Core takes AUTOMATIC_INPUT where its hello lists the feature, as the desktop reads it (app `hc.rs` `attach`):
    /// 0.1.22's does, 0.1.11's lists features without it.
    func testTheHelloOffersAutomaticInputWhereItListsTheFeature() throws {
        let recording = try CoreRecording.load()
        let server = try CoreRecording.split(recording.server, inChunksOf: recording.server.count)
        let line = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(server.lines[0])) as? [String: Any])
        let recorded = try XCTUnwrap(line["result"] as? [String: Any])
        func offers(_ edit: (inout [String: Any]) -> Void) throws -> Bool {
            var result = recorded
            edit(&result)
            return try decoder.decode(HerdrCoreHello.self, from: JSONSerialization.data(withJSONObject: result)).offersAutomaticInput
        }

        XCTAssertTrue(try offers { _ in })
        XCTAssertFalse(try offers { $0["features"] = ["attach", "events", "framed", "shell", "status"] })
        XCTAssertFalse(try offers { $0["features"] = nil })
    }

    // MARK: - Events

    /// As Herdr's desktop reads them (`hc.rs` `EventLines::push`): older events are dropped, any newer one applies,
    /// `missed` replaces the snapshot, and heartbeats and unknown methods change nothing. A `missed` can repeat the
    /// newest number: core sends one without a new number when a linked machine's documents are lost (`events.rs`
    /// `documents_missed`).
    func testEventsAfterTheSnapshotArriveOnceAndInOrder() throws {
        var reader = HerdrCoreEventReader<CoreTestSnapshot, CoreTestEvent>(after: CoreTestSnapshot(seq: 5, terminals: []))
        let lines = [
            CoreTest.event(5), CoreTest.event(4), CoreTest.event(6), CoreTest.heartbeat(6),
            CoreTest.missed(9, terminals: ["t2"]), CoreTest.event(8), CoreTest.event(9), CoreTest.event(10),
            #"{"jsonrpc":"2.0","method":"news","params":{}}"# + "\n",
            CoreTest.heartbeat(14), CoreTest.event(12), CoreTest.event(11), CoreTest.event(13),
            CoreTest.missed(13, terminals: ["t3"]),
        ]
        XCTAssertEqual(try reader.notifications(in: Array(lines.joined().utf8), using: decoder), [
            .event(CoreTestEvent(seq: 6, type: "status", terminal: "t1")),
            .missed(CoreTestSnapshot(seq: 9, terminals: [.init(address: "t2")])),
            .event(CoreTestEvent(seq: 10, type: "status", terminal: "t1")),
            .event(CoreTestEvent(seq: 12, type: "status", terminal: "t1")),
            .event(CoreTestEvent(seq: 13, type: "status", terminal: "t1")),
            .missed(CoreTestSnapshot(seq: 13, terminals: [.init(address: "t3")])),
        ])
        XCTAssertEqual(reader.seq, 13)
    }

    func testAnEventLineSurvivesAnySplit() throws {
        let stream = Array((CoreTest.event(1) + CoreTest.missed(4, terminals: ["t1", "t2"]) + CoreTest.event(5)).utf8)
        let start = CoreTestSnapshot(seq: 0, terminals: [])
        var whole = HerdrCoreEventReader<CoreTestSnapshot, CoreTestEvent>(after: start)
        let expected = try whole.notifications(in: stream, using: decoder)
        XCTAssertEqual(expected.count, 3)
        for cut in 0...stream.count {
            var reader = HerdrCoreEventReader<CoreTestSnapshot, CoreTestEvent>(after: start)
            let got = try reader.notifications(in: Array(stream[..<cut]), using: decoder)
                + reader.notifications(in: Array(stream[cut...]), using: decoder)
            XCTAssertEqual(got, expected, "cut at \(cut)")
        }
    }

    // MARK: - Helpers

    private func decode(_ bytes: [UInt8], _ decoders: [UInt64: HerdrCoreRPC.ResultDecoder]) throws -> HerdrCoreRPC.Reply {
        decoder.userInfo[HerdrCoreRPC.resultDecoders] = decoders
        return try decoder.decode(HerdrCoreRPC.Reply.self, from: Data(bytes))
    }

    private struct NoResult: Error {}

    private static func result(_ reply: HerdrCoreRPC.Reply) throws -> any Sendable {
        guard case .result(let result) = reply.outcome else { throw NoResult() }
        return try result.get()
    }

    private static func json(_ bytes: [UInt8]) throws -> NSDictionary? {
        try JSONSerialization.jsonObject(with: Data(bytes)) as? NSDictionary
    }

    private static func header(channel: UInt32, length: Int) -> [UInt8] {
        let length = UInt32(length)
        return withUnsafeBytes(of: channel.littleEndian, Array.init) + [0] + withUnsafeBytes(of: length.littleEndian, Array.init)
    }
}

// MARK: - Shared with the other Herdr core tests

extension HerdrCoreEventReader {
    mutating func notifications(in payload: [UInt8], using decoder: JSONDecoder) throws -> [HerdrCoreNotification<Snapshot, Event>] {
        var notifications: [HerdrCoreNotification<Snapshot, Event>] = []
        try take(payload, using: decoder) { notifications.append($0) }
        return notifications
    }
}

/// The recorded conversation: every byte each side sent, and each line's and frame's place and contents as an
/// independent reader decoded them (`.expected.json`).
struct CoreRecording {
    struct Expected: Decodable {
        struct Hello: Decodable {
            let id: UInt64
            let version: String
            let core_id: String
            let core_name: String
            let methods: [String]
            let keeps_running_after_logout: Bool?
        }

        struct Line: Decodable {
            let offset: Int
            let length: Int
        }

        struct Frame: Decodable {
            let offset: Int
            let channel: UInt32
            let kind: UInt8
            let length: Int
            let payload: String

            var bytes: [UInt8] {
                stride(from: 0, to: payload.count, by: 2).map { at in
                    let start = payload.index(payload.startIndex, offsetBy: at)
                    return UInt8(payload[start..<payload.index(start, offsetBy: 2)], radix: 16) ?? 0
                }
            }
        }

        struct Direction: Decodable {
            let lines: [Line]
            let frames: [Frame]
        }

        let hello: Hello
        let server: Direction
        let client: Direction
    }

    struct Split: Equatable {
        var lines: [[UInt8]] = []
        var frames: [HerdrCoreFrame] = []
    }

    static let name = "core-0.1.22-probe"

    let server: [UInt8]
    let client: [UInt8]
    let expected: Expected

    static func load() throws -> CoreRecording {
        let bundle = Bundle(for: HerdrCoreWireTests.self)
        func bytes(_ suffix: String) throws -> Data {
            try Data(contentsOf: XCTUnwrap(bundle.url(forResource: name, withExtension: suffix), "\(name).\(suffix)"))
        }
        return CoreRecording(
            server: Array(try bytes("s2c.bin")),
            client: Array(try bytes("c2s.bin")),
            expected: try JSONDecoder().decode(Expected.self, from: bytes("expected.json"))
        )
    }

    /// A direction's stream as a connection reads it: the plain-mode line, then frames.
    static func split(_ stream: [UInt8], inChunksOf size: Int) throws -> Split {
        var splitter = HerdrCoreFrameSplitter()
        var split = Split()
        for start in stride(from: 0, to: stream.count, by: size) {
            splitter.append(Array(stream[start..<min(start + size, stream.count)]))
            if split.lines.isEmpty {
                guard let line = try splitter.nextLine() else { continue }
                split.lines.append(line)
            }
            while let frame = try splitter.nextFrame() {
                split.frames.append(frame)
            }
        }
        XCTAssertTrue(splitter.isEmpty)
        return split
    }
}

struct CoreTestSnapshot: HerdrCoreSequenced, Equatable {
    struct Terminal: Decodable, Equatable, Sendable {
        let address: String
    }

    let seq: UInt64
    let terminals: [Terminal]
}

struct CoreTestEvent: HerdrCoreSequenced, Equatable {
    let seq: UInt64
    let type: String
    let terminal: String?
}

struct CoreTestAttachReply: HerdrCoreAttachReply, Equatable {
    struct Terminal: Decodable, Equatable, Sendable {
        let address: String
        let cols: Int
        let rows: Int
    }

    let channel: UInt32
    let terminal: Terminal
    let automaticInput: Bool
    let resizeNotifications: Bool

    private enum CodingKeys: String, CodingKey {
        case channel, terminal
        case automaticInput = "automatic_input"
        case resizeNotifications = "resize_notifications"
    }

    var address: String { terminal.address }
}

struct CoreTestAttachParams: Encodable, Sendable {
    let terminal: String
    let cols: Int
    let rows: Int
    var history: Int?
}

/// What core sends, as core writes it, and what Remux wrote to a fake bridge.
enum CoreTest {
    /// The recorded hello reply, answering `id`, with its result edited.
    static func hello(id: UInt64 = 0, editing edit: (inout [String: Any]) -> Void = { _ in }) throws -> [UInt8] {
        let recording = try CoreRecording.load()
        let line = Data(recording.server[..<(recording.expected.server.lines[0].length - 1)])
        var reply = try XCTUnwrap(try JSONSerialization.jsonObject(with: line) as? [String: Any])
        var result = try XCTUnwrap(reply["result"] as? [String: Any])
        edit(&result)
        reply["result"] = result
        reply["id"] = id
        return Array(try JSONSerialization.data(withJSONObject: reply)) + [0x0A]
    }

    static func reply(_ id: UInt64, _ result: String) -> [UInt8] {
        frame(0, #"{"id":\#(id),"jsonrpc":"2.0","result":\#(result)}"#)
    }

    static func frame(_ channel: UInt32, _ text: String) -> [UInt8] {
        frame(channel, Array(text.utf8))
    }

    /// An attach's first picture as core ends it: the screen, then the program's win32-input mode (`viewers.rs`
    /// `paint_state`).
    static func painted(_ screen: String) -> String {
        screen + "\u{1b}[?9001l"
    }

    static func paint(_ channel: UInt32, _ screen: String) -> [UInt8] {
        frame(channel, painted(screen))
    }

    static func frame(_ channel: UInt32, _ payload: [UInt8]) -> [UInt8] {
        HerdrCoreFrame.data(channel, payload).bytes
    }

    /// Every frame written after the hello line.
    static func writtenFrames(_ transport: FakeBridgeTransport) async throws -> [HerdrCoreFrame] {
        var bytes: [UInt8] = []
        for index in 0..<(await transport.writtenCount) {
            bytes += try await transport.written(index)
        }
        guard !bytes.isEmpty else { return [] }
        return try CoreRecording.split(bytes, inChunksOf: bytes.count).frames
    }

    /// The frames written, once they satisfy `done`, waiting up to two seconds.
    @discardableResult
    static func waitForWritten(
        _ transport: FakeBridgeTransport,
        until done: @Sendable ([HerdrCoreFrame]) -> Bool
    ) async throws -> [HerdrCoreFrame] {
        for _ in 0..<200 {
            let frames = try await writtenFrames(transport)
            if done(frames) { return frames }
            try await Task.sleep(for: .milliseconds(10))
        }
        let frames = try await writtenFrames(transport)
        XCTFail("not written: \(frames.map { "\($0.channel)/\($0.kind.rawValue)" })")
        return frames
    }

    // Lines of an events channel (`events.rs` `notification`).

    static func event(_ seq: UInt64, type: String = "status", terminal: String = "t1", data: String = "{}") -> String {
        #"{"jsonrpc":"2.0","method":"event","params":{"data":\#(data),"seq":\#(seq),"terminal":"\#(terminal)","type":"\#(type)"}}"# + "\n"
    }

    static func heartbeat(_ seq: UInt64) -> String {
        #"{"jsonrpc":"2.0","method":"heartbeat","params":{"seq":\#(seq)}}"# + "\n"
    }

    static func missed(_ seq: UInt64, terminals: [String]) -> String {
        let records = terminals.map { #"{"address":"\#($0)"}"# }.joined(separator: ",")
        return #"{"jsonrpc":"2.0","method":"missed","params":{"seq":\#(seq),"terminals":[\#(records)]}}"# + "\n"
    }
}
