import Foundation

/// Herdr core's protocol, generation 1 (core's `schema/README.md`).
///
/// A connection starts in plain mode, one JSON-RPC message per line. `hello` with `framed: true` switches it to
/// framed mode after its reply line, and core keeps reading what follows the hello as frames (`server.rs`
/// `connection`). Every frame is `[channel u32 LE][kind u8][payload length u32 LE][payload]`. Channel 0 carries
/// JSON-RPC; another channel carries what a call opened on it, an event stream or a terminal's attach stream.
enum HerdrCoreWire {
    static let headerLength = 9
    /// Core ends a connection that sends it a longer frame (`wire.rs` `MAX_PAYLOAD`).
    static let maximumPayload = 16 << 20
    /// Core's hello reply is far shorter, so a longer first line isn't core's.
    static let maximumLine = 4 << 20
    /// What core sends on a channel before the reader credits any of it (`wire.rs` `WINDOW`, the same since 0.1.11).
    static let window = 256 * 1024
    /// A channel is credited once this much of it is consumed: core keeps at least three quarters of its `window`,
    /// and a quiet subscription's heartbeats don't each cost an upload.
    static let creditBatch = 64 * 1024
    /// Credit an events channel gets as it opens, on top of core's window, as Herdr's desktop gives its
    /// subscription (`hc.rs` `subscribe`).
    static let eventsHeadStart = 1 << 20
    /// The hello's id; calls count up from 1.
    static let helloID: UInt64 = 0
    /// The one plain-mode line Remux writes.
    static let hello = Array(#"{"jsonrpc":"2.0","id":0,"method":"hello","params":{"generation":1,"framed":true}}"#.utf8) + [0x0A]
}

enum HerdrCoreWireError: Error, Equatable, LocalizedError {
    case frameTooLarge(Int)
    case lineTooLong(Int)
    /// The stream ended inside a line or a frame.
    case truncated
    case invalidMessage(String)

    var errorDescription: String? {
        switch self {
        case .frameTooLarge(let length):
            "Herdr core's data was corrupted: a frame claimed \(length) bytes, more than core ever sends."
        case .lineTooLong(let length):
            "Herdr core's data was corrupted: a line ran past \(length) bytes, longer than core ever writes."
        case .truncated:
            "The connection to Herdr core ended in the middle of a message."
        case .invalidMessage(let what):
            "Herdr core sent a message Remux couldn't read (\(what))."
        }
    }
}

struct HerdrCoreFrame: Equatable, Sendable {
    /// Kept raw, since a newer core may send a kind this client doesn't know, which it skips as core skips the
    /// kinds it doesn't know (`server.rs` `read_frames`).
    struct Kind: RawRepresentable, Hashable, Sendable {
        let rawValue: UInt8

        static let data = Kind(rawValue: 0)
        static let credit = Kind(rawValue: 1)
        static let close = Kind(rawValue: 2)
        static let resize = Kind(rawValue: 3)
        static let focus = Kind(rawValue: 4)
        static let facts = Kind(rawValue: 5)
        static let automaticInput = Kind(rawValue: 6)
    }

    let channel: UInt32
    let kind: Kind
    let payload: [UInt8]

    var bytes: [UInt8] {
        var bytes: [UInt8] = []
        append(to: &bytes)
        return bytes
    }

    func append(to bytes: inout [UInt8]) {
        Self.append(channel, to: &bytes)
        bytes.append(kind.rawValue)
        Self.append(UInt32(payload.count), to: &bytes)
        bytes.append(contentsOf: payload)
    }

    /// Keys for an attach stream's program, or a call on channel 0.
    static func data(_ channel: UInt32, _ payload: [UInt8]) -> HerdrCoreFrame {
        HerdrCoreFrame(channel: channel, kind: .data, payload: payload)
    }

    /// Replies the pane terminal makes to the program's queries. Only for an attach whose reply, and the
    /// hello's features, both offer `automatic_input`; core ignores kinds it doesn't know, so on an older path
    /// these bytes would be lost (`schema/README.md`, Attach streams).
    static func automaticInput(_ channel: UInt32, _ payload: [UInt8]) -> HerdrCoreFrame {
        HerdrCoreFrame(channel: channel, kind: .automaticInput, payload: payload)
    }

    /// `count` bytes of the channel were consumed, so core may send as many more.
    static func credit(_ channel: UInt32, count: UInt32) -> HerdrCoreFrame {
        var payload: [UInt8] = []
        append(count, to: &payload)
        return HerdrCoreFrame(channel: channel, kind: .credit, payload: payload)
    }

    static func close(_ channel: UInt32) -> HerdrCoreFrame {
        HerdrCoreFrame(channel: channel, kind: .close, payload: [])
    }

    static func resize(_ channel: UInt32, columns: UInt16, rows: UInt16) -> HerdrCoreFrame {
        HerdrCoreFrame(channel: channel, kind: .resize, payload: [
            UInt8(columns & 0xFF), UInt8(columns >> 8), UInt8(rows & 0xFF), UInt8(rows >> 8),
        ])
    }

    static func focus(_ channel: UInt32, focused: Bool) -> HerdrCoreFrame {
        HerdrCoreFrame(channel: channel, kind: .focus, payload: [focused ? 1 : 0])
    }

    /// The viewer's display facts as JSON (`viewers.rs` `Display`).
    static func facts(_ channel: UInt32, _ json: [UInt8]) -> HerdrCoreFrame {
        HerdrCoreFrame(channel: channel, kind: .facts, payload: json)
    }

    private static func append(_ value: UInt32, to bytes: inout [UInt8]) {
        withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
    }
}

/// Splits a connection's bytes as they arrive, whatever the read sizes: the plain-mode hello reply line, then
/// frames.
struct HerdrCoreFrameSplitter {
    private var buffer: [UInt8] = []
    private var start = 0

    /// Nothing is waiting for the rest of a line or a frame.
    var isEmpty: Bool { start == buffer.count }

    mutating func append(_ bytes: [UInt8]) {
        buffer.append(contentsOf: bytes)
    }

    /// The next line without its newline, or nil until all of it has arrived.
    mutating func nextLine() throws(HerdrCoreWireError) -> [UInt8]? {
        let end = buffer[start...].firstIndex(of: 0x0A)
        let length = (end ?? buffer.count) - start
        guard length <= HerdrCoreWire.maximumLine else { throw .lineTooLong(length) }
        guard let end else { return nil }
        let line = Array(buffer[start..<end])
        consume(end + 1 - start)
        return line
    }

    /// The next frame, or nil until all of it has arrived. A length over core's maximum fails as soon as the
    /// header is in, before any of its payload is waited for or kept.
    mutating func nextFrame() throws(HerdrCoreWireError) -> HerdrCoreFrame? {
        guard buffer.count - start >= HerdrCoreWire.headerLength else { return nil }
        let length = Int(word(at: start + 5))
        guard length <= HerdrCoreWire.maximumPayload else { throw .frameTooLarge(length) }
        let payloadStart = start + HerdrCoreWire.headerLength
        guard buffer.count - payloadStart >= length else { return nil }
        let frame = HerdrCoreFrame(
            channel: word(at: start),
            kind: HerdrCoreFrame.Kind(rawValue: buffer[start + 4]),
            payload: Array(buffer[payloadStart..<(payloadStart + length)])
        )
        consume(HerdrCoreWire.headerLength + length)
        return frame
    }

    private func word(at index: Int) -> UInt32 {
        UInt32(buffer[index])
            | UInt32(buffer[index + 1]) << 8
            | UInt32(buffer[index + 2]) << 16
            | UInt32(buffer[index + 3]) << 24
    }

    /// A buffer that grew for one large frame isn't kept for the connection's life.
    private mutating func consume(_ count: Int) {
        start += count
        if start == buffer.count {
            buffer.removeAll(keepingCapacity: buffer.capacity <= 64 * 1024)
            start = 0
        } else if start >= 64 * 1024 {
            if buffer.capacity > 64 * 1024, buffer.count - start <= 64 * 1024 {
                buffer = Array(buffer[start...])
            } else {
                buffer.removeFirst(start)
            }
            start = 0
        }
    }
}

// MARK: - Channel 0

/// Params for a call that takes none.
struct HerdrCoreNoParams: Encodable, Sendable {}

/// JSON-RPC 2.0 on channel 0 (`rpc.rs`).
enum HerdrCoreRPC {
    struct Request<Params: Encodable>: Encodable {
        let jsonrpc = "2.0"
        let id: UInt64
        let method: String
        let params: Params
    }

    enum Key: String, CodingKey {
        case id, method, result, error
    }

    /// Decodes a reply's `result` as the type its call expects.
    typealias ResultDecoder = @Sendable (KeyedDecodingContainer<Key>) throws -> any Sendable

    /// The `ResultDecoder` of each call waiting for its reply, by id, in a `JSONDecoder`'s `userInfo`.
    static let resultDecoders = CodingUserInfoKey(rawValue: "HerdrCoreRPC.resultDecoders")!

    /// The reply being decoded, as core wrote it (`[UInt8]`), in a `JSONDecoder`'s `userInfo`: for a result kept as
    /// written (`HerdrCoreJSON`), which `Decodable` can't give.
    static let reply = CodingUserInfoKey(rawValue: "HerdrCoreRPC.reply")!

    /// A reply, decoded in one pass with its call's result type, so a large result is read once.
    struct Reply: Decodable {
        enum Outcome {
            /// The result as its call's type, or why it isn't one, which fails that call alone.
            case result(Result<any Sendable, Error>)
            case error(HerdrCoreCallError)
        }

        /// Absent from core's answer to a request it couldn't parse (`server.rs` `handle`).
        let id: UInt64?
        /// Nil when no call waits for this id, or the message isn't a reply.
        let outcome: Outcome?

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: Key.self)
            id = try container.decodeIfPresent(UInt64.self, forKey: .id)
            if container.contains(.method) {
                outcome = nil
            } else if container.contains(.error) {
                outcome = .error(try container.decode(HerdrCoreCallError.self, forKey: .error))
            } else if container.contains(.result) {
                let decoders = decoder.userInfo[HerdrCoreRPC.resultDecoders] as? [UInt64: ResultDecoder]
                if let id, let decode = decoders?[id] {
                    outcome = .result(Result { try decode(container) })
                } else {
                    outcome = nil
                }
            } else {
                throw DecodingError.dataCorruptedError(
                    forKey: .result, in: container, debugDescription: "A reply with neither a result nor an error."
                )
            }
        }
    }
}

/// Core's refusal of one call: a stable kind and a hint for the person (`rpc.rs` `RpcError`).
struct HerdrCoreCallError: Error, Equatable, Sendable, LocalizedError, Decodable {
    let code: Int
    /// `not_found`, `finished`, `unavailable` and so on.
    let kind: String
    let message: String
    let hint: String

    var errorDescription: String? { message }
    var recoverySuggestion: String? { hint.isEmpty ? nil : hint }
}

extension HerdrCoreCallError {
    private enum CodingKeys: String, CodingKey {
        case code, message, data
    }

    private struct Detail: Decodable {
        let kind: String?
        let hint: String?
    }

    /// A missing field takes the value core's own reader gives it (`RpcError::from_json`).
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let detail = try container.decodeIfPresent(Detail.self, forKey: .data)
        code = try container.decodeIfPresent(Int.self, forKey: .code) ?? -32603
        kind = detail?.kind ?? "internal"
        message = try container.decodeIfPresent(String.self, forKey: .message) ?? ""
        hint = detail?.hint ?? ""
    }
}

/// Core's answer to the hello (`api.rs` `hello`, `HelloResult`). Core refuses a hello of another generation itself,
/// and switches to framed mode as asked.
struct HerdrCoreHello: Decodable, Equatable, Sendable {
    struct Core: Decodable, Equatable, Sendable {
        /// Permanent until the core's state is wiped or its disk turns up on another machine (`server.rs`
        /// `load_identity`): another id is another core, whose terminals share no addresses with this one's.
        let id: String
        let name: String
    }

    let version: String
    let core: Core
    let methods: Set<String>
    /// What this core's protocol offers beyond generation 1's base, as `automatic_input`; nil where it lists none.
    let features: Set<String>?
    /// False when the core's programs stop at the account's last logout, true when systemd keeps them; nil where
    /// that doesn't apply or core can't tell.
    let keepsRunningAfterLogout: Bool?
    /// The account an administrator's `loginctl enable-linger` would name.
    let logoutLingerUser: String?

    /// The oldest core Herdr's desktop works with (app `distribution/core-version`).
    static let oldestVersion = "0.1.11"
    /// The methods Remux calls.
    static let requiredMethods: Set<String> = ["terminal.list", "terminal.attach", "events.subscribe", "doc.get"]

    private enum CodingKeys: String, CodingKey {
        case version, core, methods, features
        case keepsRunningAfterLogout = "keeps_running_after_logout"
        case logoutLingerUser = "logout_linger_user"
    }

    /// The oldest core Remux closes on: from it, a sub-agent ends with its parent unless it was started to outlive it
    /// (core CHANGELOG 0.1.13), as the desktop counts on (app `hc.rs` `legacy_child_lifetime`).
    static let closingVersion = "0.1.13"

    /// Core takes AUTOMATIC_INPUT frames, on an attach whose answer offers them too (`HerdrCoreFrame.automaticInput`).
    var offersAutomaticInput: Bool { features?.contains("automatic_input") == true }

    /// Core ends a sub-agent with its parent, so a close ends what the desktop's would by ending the terminals it
    /// shows (`closingVersion`).
    var endsSubAgentsWithParent: Bool {
        !Self.numbers(version).lexicographicallyPrecedes(Self.numbers(Self.closingVersion))
    }

    /// Why this core can't serve Remux, or nil when it can.
    var incompatibility: String? {
        if Self.numbers(version).lexicographicallyPrecedes(Self.numbers(Self.oldestVersion)) {
            return "it's version \(version), older than \(Self.oldestVersion)"
        }
        let missing = Self.requiredMethods.subtracting(methods)
        return missing.isEmpty ? nil : "it lacks \(missing.sorted().joined(separator: ", "))"
    }

    /// `0.1.11` as `[0, 1, 11]`, compared as numbers, as the desktop compares versions (app `hc.rs` `semver`).
    private static func numbers(_ version: String) -> [Int] {
        version.split(whereSeparator: { $0 == "." || $0 == "-" }).prefix(3).map { Int($0) ?? 0 }
    }
}

/// The result of a call that opens a channel, as `terminal.attach`'s.
protocol HerdrCoreChannelReply: Decodable, Sendable {
    var channel: UInt32 { get }
}

/// `terminal.attach`'s result: its channel, and the address of the terminal it streams, as core's events name it.
protocol HerdrCoreAttachReply: HerdrCoreChannelReply {
    var address: String { get }
}

/// `events.subscribe`'s result in framed mode: the channel, and the snapshot the events follow.
struct HerdrCoreSubscribed<Snapshot: HerdrCoreSequenced>: HerdrCoreChannelReply {
    let channel: UInt32
    let snapshot: Snapshot

    private enum CodingKeys: String, CodingKey {
        case channel
    }

    init(from decoder: Decoder) throws {
        channel = try decoder.container(keyedBy: CodingKeys.self).decode(UInt32.self, forKey: .channel)
        snapshot = try Snapshot(from: decoder)
    }
}

// MARK: - Events

/// A subscription's numbered messages: an event's params, and the snapshot that `events.subscribe` answers with and
/// `missed` replaces (`events.rs`).
protocol HerdrCoreSequenced: Decodable, Sendable {
    var seq: UInt64 { get }
    /// The grids it gives terminals, which the connection passes to their attach streams (`HerdrCoreStreamEvent`).
    var sizes: [HerdrCoreTerminalSize] { get }
}

extension HerdrCoreSequenced {
    var sizes: [HerdrCoreTerminalSize] { [] }
}

/// A terminal's grid as core holds it: the grid its most recently active typing viewer gave it (`viewers.rs`
/// `apply_size`).
struct HerdrCoreTerminalSize: Equatable, Sendable {
    let terminal: String
    let columns: UInt16
    let rows: UInt16
}

/// What a subscriber hears, in order.
enum HerdrCoreNotification<Snapshot: HerdrCoreSequenced, Event: HerdrCoreSequenced>: Sendable {
    case event(Event)
    /// The subscription fell behind and core dropped its events: this replaces the snapshot, and the events
    /// after it follow on from its `seq`.
    case missed(Snapshot)

    var sizes: [HerdrCoreTerminalSize] {
        switch self {
        case .event(let event): event.sizes
        case .missed(let snapshot): snapshot.sizes
        }
    }
}

extension HerdrCoreNotification: Equatable where Snapshot: Equatable, Event: Equatable {}

/// A subscription's events channel: lines out of DATA frames that core cuts by size and credit, wherever a line
/// falls (`wire.rs` `Outbox::next_frame`), each event once and in order.
///
/// As Herdr's desktop reads it (`hc.rs` `EventLines::push`): an event numbered at or below the newest one held is
/// already in the snapshot, any newer one applies, and `missed` replaces the snapshot. Core reports events it
/// dropped with `missed` (`events.rs` `deliver_event`), and nothing else here needs the numbers.
struct HerdrCoreEventReader<Snapshot: HerdrCoreSequenced, Event: HerdrCoreSequenced> {
    /// The newest event the subscriber has, counting the snapshot's.
    private(set) var seq: UInt64
    private var partial: [UInt8] = []

    init(after snapshot: Snapshot) {
        seq = snapshot.seq
    }

    /// Hands `deliver` each notification that `payload` completes, in order, up to a line that ends the stream.
    mutating func take(
        _ payload: [UInt8],
        using decoder: JSONDecoder,
        _ deliver: (HerdrCoreNotification<Snapshot, Event>) -> Void
    ) throws {
        guard let last = payload.lastIndex(of: 0x0A) else {
            partial.append(contentsOf: payload)
            return
        }
        var whole: [UInt8] = []
        swap(&whole, &partial)
        whole.append(contentsOf: payload[...last])
        partial = Array(payload[(last + 1)...])
        for line in whole.split(separator: 0x0A) {
            let decoded: Line
            do {
                decoded = try decoder.decode(Line.self, from: Data(line))
            } catch {
                throw HerdrCoreWireError.invalidMessage("an event")
            }
            switch decoded {
            case .event(let event):
                guard event.seq > seq else { continue }
                seq = event.seq
                deliver(.event(event))
            case .missed(let snapshot):
                seq = snapshot.seq
                deliver(.missed(snapshot))
            case .other:
                break
            }
        }
    }

    /// One line (`events.rs` `notification`).
    private enum Line: Decodable {
        case event(Event)
        case missed(Snapshot)
        /// A heartbeat, which matters to the connection only as bytes heard, or a method this client doesn't
        /// know, as a newer core may send.
        case other

        private enum CodingKeys: String, CodingKey {
            case method, params
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            switch try container.decode(String.self, forKey: .method) {
            case "event": self = .event(try container.decode(Event.self, forKey: .params))
            case "missed": self = .missed(try container.decode(Snapshot.self, forKey: .params))
            default: self = .other
            }
        }
    }
}
