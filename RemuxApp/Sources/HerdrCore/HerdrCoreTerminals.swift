import Foundation

/// A terminal as core describes it (`Terminal` in core's schema, `terminals.rs` `Public`), with the fields Remux
/// reads. Only the address is required. A machine core added passes its records on as its own core wrote them
/// (core `remote.rs`, `events.rs` `matching`), so a field another version leaves out, or writes as another type, takes
/// its default, as the desktop keeps whatever record it gets (app `hc.rs` `apply`).
struct HerdrCoreTerminal: Decodable, Equatable, Sendable {
    /// What the terminal's program reported of itself through OSC 7501, as core stores it (`status.rs` `Status`).
    struct Status: Decodable, Equatable, Sendable {
        /// `idle`, `working`, `done`, `blocked`, `error`, or any other word a program sends.
        let state: String
        /// Why it is blocked, when the program said: `permission`, `question` or `auth`.
        let kind: String?
        /// Empty when the program didn't say: core leaves empty text out.
        let app: String
        let msg: String

        init(state: String, kind: String? = nil, app: String = "", msg: String = "") {
            self.state = state
            self.kind = kind
            self.app = app
            self.msg = msg
        }

        private enum CodingKeys: String, CodingKey {
            case state, kind, app, msg
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            state = container.loose(.state) ?? ""
            kind = container.loose(.kind)
            app = container.loose(.app) ?? ""
            msg = container.loose(.msg) ?? ""
        }
    }

    /// What runs in the terminal now: its foreground process group's leader (`foreground.rs` `Foreground`).
    struct Foreground: Decodable, Equatable, Sendable {
        /// As the OS names it: `node`, `vim`, `sh`.
        let name: String
        /// Its working directory now.
        let cwd: String

        init(name: String, cwd: String) {
            self.name = name
            self.cwd = cwd
        }

        private enum CodingKeys: String, CodingKey {
            case name, cwd
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = container.loose(.name) ?? ""
            cwd = container.loose(.cwd) ?? ""
        }
    }

    /// `t7`, or `rohan/t7` on a machine this core added: the same terminal for as long as core has it.
    let address: String
    var name: String?
    var labels: [String: String]
    /// The folder it started in.
    var cwd: String
    /// `live` or `finished`. A kept terminal whose program was lost stays live while it waits for a new shell.
    var state: String
    /// Its program's process; nil while a kept terminal waits for a new one. A kept terminal's new shell is a new
    /// process, which is how the desktop tells it has one to attach to (app `window.rs` `tend_terminals`).
    var pid: UInt32?
    var columns: UInt16
    var rows: UInt16
    /// Why its program ended, or why a live one has none: `exited`, `killed`, `signaled`, `spawn_pending` and so on.
    var reason: String?
    var exitCode: Int32?
    var signal: Int32?
    /// When core made it, and when its program last ended, by the clock of the computer core runs on (`created_ms`,
    /// `finished_ms`); nil when the record doesn't say.
    let created: Date?
    var finished: Date?
    var status: Status?
    /// When the status's word last changed, by the clock of the computer core runs on (`status_ms`); nil if the
    /// program never said one, or the record doesn't say.
    var statusChanged: Date?
    /// Goes up each time the status leaves `working`.
    var turn: UInt64
    var title: String
    var foreground: Foreground?
    /// The terminal that started it, set once at start (core `api/run.rs`): `t3`, or one elsewhere with its machine
    /// before a slash. A terminal with one is a sub-agent.
    let parent: String?
    /// Core ends it when its parent ends: from core 0.1.13 a sub-agent started without `--outlive-parent`, before
    /// that one started with `--die-with-parent` (core `api/run.rs`, `notes.rs` `Orphaned`, CHANGELOG 0.1.13).
    let dieWithParent: Bool

    var isLive: Bool { state == "live" }

    private enum CodingKeys: String, CodingKey {
        case address, name, labels, cwd, state, pid, rows, reason, signal, status, turn, title, foreground, parent
        case columns = "cols"
        case exitCode = "exit_code"
        case statusChanged = "status_ms"
        case created = "created_ms"
        case finished = "finished_ms"
        case dieWithParent = "die_with_parent"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        address = try container.decode(String.self, forKey: .address)
        parent = container.loose(.parent)
        dieWithParent = container.loose(.dieWithParent) ?? false
        name = container.loose(.name)
        labels = container.loose(.labels) ?? [:]
        cwd = container.loose(.cwd) ?? ""
        state = container.loose(.state) ?? ""
        pid = container.loose(.pid)
        columns = container.loose(.columns) ?? 0
        rows = container.loose(.rows) ?? 0
        reason = container.loose(.reason)
        exitCode = container.loose(.exitCode)
        signal = container.loose(.signal)
        created = container.time(.created)
        finished = container.time(.finished)
        status = container.loose(.status)
        statusChanged = container.time(.statusChanged)
        turn = container.loose(.turn) ?? 0
        title = container.loose(.title) ?? ""
        foreground = container.loose(.foreground)
    }
}

/// The terminals `events.subscribe` answers with, and a `missed` replaces them with: every terminal core has a record
/// of, finished ones included, here and on the machines it added, current at `seq`.
struct HerdrCoreTerminalSnapshot: HerdrCoreSequenced, Equatable {
    let seq: UInt64
    let terminals: [HerdrCoreTerminal]

    private enum CodingKeys: String, CodingKey {
        case seq, terminals
    }

    /// A record without an address is left out, and the rest kept.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        seq = try container.decode(UInt64.self, forKey: .seq)
        terminals = try container.decode([Record].self, forKey: .terminals).compactMap(\.terminal)
    }

    /// Every terminal's grid now, as a `missed` gives it after events that may have resized any of them.
    var sizes: [HerdrCoreTerminalSize] {
        terminals.map { HerdrCoreTerminalSize(terminal: $0.address, columns: $0.columns, rows: $0.rows) }
    }

    private struct Record: Decodable {
        let terminal: HerdrCoreTerminal?

        init(from decoder: Decoder) {
            terminal = try? HerdrCoreTerminal(from: decoder)
        }
    }
}

/// One change a subscription hears (core's `schema/README.md`, Events; `events.rs` `deliver`).
struct HerdrCoreEvent: HerdrCoreSequenced, Equatable {
    enum Change: Equatable, Sendable {
        /// A whole record: a new terminal's (`created`), or a kept terminal's once its new shell started
        /// (`restarted`). Herdr's desktop treats the two alike (app `hc.rs` `apply`).
        case record(HerdrCoreTerminal)
        case removed
        /// Its program ended for good.
        case finished(End)
        /// A kept terminal's program was lost; the terminal stays live until it is `restarted`.
        case lost(End)
        /// Nil when the status was cleared. `changed`, when its word last changed, is nil when the event doesn't say,
        /// as an older core's on a machine core added doesn't.
        case status(HerdrCoreTerminal.Status?, changed: Date?)
        case turn(UInt64)
        case title(String)
        /// Every label it has now. Core adds the whole record only for a filter it newly matches (`events.rs`
        /// `deliver_event`), and this subscription has none.
        case labels([String: String])
        case size(columns: UInt16, rows: UInt16)
        /// Nil once nothing runs in it.
        case foreground(HerdrCoreTerminal.Foreground?)
        /// A document changed: its name, and the machine core added that holds it, nil for this core's own. The event
        /// carries no value.
        case document(name: String, machine: String?)
        /// `keep`, whose field Remux doesn't hold, whatever a newer core adds, and a change whose data doesn't fit.
        case other
    }

    /// How a terminal's program ended, or why a kept one has none.
    struct End: Decodable, Equatable, Sendable {
        let reason: String?
        let exitCode: Int32?
        let signal: Int32?
        let finished: Date?

        init(reason: String?, exitCode: Int32? = nil, signal: Int32? = nil, finished: Date? = nil) {
            self.reason = reason
            self.exitCode = exitCode
            self.signal = signal
            self.finished = finished
        }

        private enum CodingKeys: String, CodingKey {
            case reason, signal
            case exitCode = "exit_code"
            case finished = "finished_ms"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            reason = container.loose(.reason)
            exitCode = container.loose(.exitCode)
            signal = container.loose(.signal)
            finished = container.time(.finished)
        }
    }

    let seq: UInt64
    /// The terminal's address; nil on a document's event.
    let terminal: String?
    let change: Change

    var sizes: [HerdrCoreTerminalSize] {
        guard let terminal, case .size(let columns, let rows) = change else { return [] }
        return [HerdrCoreTerminalSize(terminal: terminal, columns: columns, rows: rows)]
    }

    private enum CodingKeys: String, CodingKey {
        case seq, type, terminal, data, machine
    }

    private enum DataKeys: String, CodingKey {
        case status, turn, title, labels, cols, rows, name
        case statusChanged = "status_ms"
    }

    /// Only what a type's change reads is decoded, and data that doesn't fit its type, as another core version may
    /// write it for a machine core added, makes the change `.other`, so the line, and the connection with it, go on.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        seq = try container.decode(UInt64.self, forKey: .seq)
        terminal = try container.decodeIfPresent(String.self, forKey: .terminal)
        let type = try container.decodeIfPresent(String.self, forKey: .type)
        change = (try? Self.change(type, in: container)) ?? .other
    }

    private static func change(_ type: String?, in container: KeyedDecodingContainer<CodingKeys>) throws -> Change {
        func data() throws -> KeyedDecodingContainer<DataKeys> {
            try container.nestedContainer(keyedBy: DataKeys.self, forKey: .data)
        }
        switch type {
        case "created", "restarted": return .record(try container.decode(HerdrCoreTerminal.self, forKey: .data))
        case "removed": return .removed
        // The state changes whatever the data holds, as the desktop sets it (app `hc.rs` `apply`).
        case "finished": return .finished(container.loose(.data) ?? End(reason: nil))
        case "lost": return .lost(container.loose(.data) ?? End(reason: nil))
        case "status":
            let data = try data()
            return .status(try data.decodeIfPresent(HerdrCoreTerminal.Status.self, forKey: .status), changed: data.time(.statusChanged))
        case "turn": return .turn(try data().decode(UInt64.self, forKey: .turn))
        case "title": return .title(try data().decode(String.self, forKey: .title))
        case "labels": return .labels(try data().decode([String: String].self, forKey: .labels))
        case "size":
            let data = try data()
            return .size(columns: try data.decode(UInt16.self, forKey: .cols), rows: try data.decode(UInt16.self, forKey: .rows))
        case "foreground": return .foreground(try container.decodeIfPresent(HerdrCoreTerminal.Foreground.self, forKey: .data))
        // Every document's event is a change, whatever its data holds (core `events.rs` `doc_event`).
        case "doc": return .document(name: (try? data().decode(String.self, forKey: .name)) ?? "", machine: container.loose(.machine))
        default: return .other
        }
    }
}

typealias HerdrCoreTerminalNotification = HerdrCoreNotification<HerdrCoreTerminalSnapshot, HerdrCoreEvent>

/// A subscription's terminals: its snapshot, kept current by each notification as Herdr's desktop keeps its own
/// (app `hc.rs` `EventLines::push`, `apply`). Stale events never reach it: `HerdrCoreEventReader` drops them.
struct HerdrCoreTerminals: Equatable, Sendable {
    /// Every terminal the subscription describes, finished ones included, in core's order.
    private(set) var all: [HerdrCoreTerminal]

    init(_ snapshot: HerdrCoreTerminalSnapshot) {
        all = snapshot.terminals
    }

    /// The terminals whose state is `live`, as the desktop lists them (`EventLines::live`).
    var live: [HerdrCoreTerminal] { all.filter(\.isLive) }

    subscript(address: String) -> HerdrCoreTerminal? {
        all.first { $0.address == address }
    }

    /// Applies a notification; whether the terminals changed. An event that leaves a record as it was, such as a
    /// status whose only news is a progress Remux doesn't hold, changes nothing.
    mutating func apply(_ notification: HerdrCoreTerminalNotification) -> Bool {
        switch notification {
        case .missed(let snapshot):
            all = snapshot.terminals
            return true
        case .event(let event):
            return apply(event)
        }
    }

    private mutating func apply(_ event: HerdrCoreEvent) -> Bool {
        let index = event.terminal.flatMap { address in all.firstIndex { $0.address == address } }
        // A whole record takes the place of the one held at the event's address, or joins the end.
        guard let index else {
            guard case .record(let record) = event.change else { return false }
            all.append(record)
            return true
        }
        // Changed on a copy, so a list a state still shares isn't copied for an event that changes nothing.
        var terminal = all[index]
        switch event.change {
        case .record(let record):
            terminal = record
        case .removed:
            all.remove(at: index)
            return true
        case .finished(let end):
            terminal.end(end, state: "finished")
        case .lost(let end):
            terminal.end(end, state: "live")
            // As the desktop marks it: no program until it is restarted (app `hc.rs` `apply`).
            terminal.pid = nil
        case .status(let status, let changed):
            terminal.status = status
            // An event that doesn't say keeps the last time known (core `schema/README.md`, Events).
            if let changed { terminal.statusChanged = changed }
        case .turn(let turn):
            terminal.turn = turn
        case .title(let title):
            terminal.title = title
        case .labels(let labels):
            terminal.labels = labels
        case .size(let columns, let rows):
            terminal.columns = columns
            terminal.rows = rows
        case .foreground(let foreground):
            terminal.foreground = foreground
        case .document, .other:
            return false
        }
        guard terminal != all[index] else { return false }
        all[index] = terminal
        return true
    }
}

private extension HerdrCoreTerminal {
    mutating func end(_ end: HerdrCoreEvent.End, state: String) {
        reason = end.reason
        exitCode = end.exitCode
        signal = end.signal
        finished = end.finished
        self.state = state
        foreground = nil
    }
}

private extension KeyedDecodingContainer {
    /// What `key` holds; nil when it is absent, null, or of another type.
    func loose<T: Decodable>(_ key: Key) -> T? {
        try? decodeIfPresent(T.self, forKey: key)
    }

    /// The time `key` holds as core writes one, milliseconds since the epoch; nil when it is absent, null, or of
    /// another type.
    func time(_ key: Key) -> Date? {
        let milliseconds: UInt64? = loose(key)
        return milliseconds.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) }
    }
}
