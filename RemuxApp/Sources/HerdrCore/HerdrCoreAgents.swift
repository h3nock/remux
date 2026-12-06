import Foundation

/// What Remux knows of one terminal's agent, as Herdr's desktop knows it (app `model.rs` `Agent`, `status`).
struct HerdrCoreAgent: Equatable, Sendable {
    /// As the desktop shows it: working; blocked, for core's `blocked` or `error`; done, for a turn finished that
    /// nobody looked at; else idle.
    let status: TerminalAgentStatus
    /// When its word last changed, by the computer's clock, as the desktop gives its mods (app `window.rs` `since`);
    /// nil when core doesn't say. Seen and unseen don't move it: a done agent's is when it stopped working.
    let since: Date?
    /// Core's turn counter: it goes up each time the agent stops working.
    let turn: UInt64
    /// The last turn a person looked at on any client (`herdr.seen`), this phone's write counted from the moment it
    /// goes; nil while no client shares one, when what this phone saw decides.
    let seenTurn: UInt64?
    /// `herdr.pinned`, shared by every client.
    let isPinned: Bool
    /// The live terminal on this computer that started it, which it sits under; nil for an agent nothing here started.
    let parent: String?
}

/// An agent that became blocked, or finished a turn nobody looked at, as the desktop alerts for one (app `model.rs`
/// `alert`), with what it became: `.blocked` or `.done`.
struct HerdrCoreAgentAlert: Equatable, Sendable {
    let terminal: String
    let status: TerminalAgentStatus
}

/// The agents in one core's terminals as the desktop knows them, kept from one state of the core's link to the next:
/// each live terminal on this computer whose program reports its status through OSC 7501 (core `status.rs`), and what
/// should alert.
///
/// A state arrives whole, and only the newest, so alerts come from what core counts rather than from each change: the
/// turn, which goes up each time an agent stops working, against the last turn anyone looked at; and, for blocking,
/// which raises no turn from idle, the word against the last state's. The first state of a subscription, a connection's
/// first or one made again after the app was away, and the one after a `missed`, alert for nothing: what changed before
/// them is lost.
struct HerdrCoreAgents: Equatable, Sendable {
    /// By terminal.
    private(set) var all: [String: HerdrCoreAgent] = [:]

    /// The subscription, and its `missed`, the last state taken came from.
    private var origin: Origin?
    /// Each live terminal's status word and turn in the last state taken.
    private var last: [String: Mark] = [:]
    /// The turn each live terminal was at when this phone first knew of it. For an agent with no `herdr.seen`, which
    /// isn't 0, a turn above it is done: finished since, and seen nowhere, as the desktop's own `seen` keeps it, which
    /// counts what it first lists as seen.
    private var met: [String: UInt64] = [:]

    subscript(address: String) -> HerdrCoreAgent? {
        all[address]
    }

    /// Takes `state`, from the subscription numbered `subscription` to `core`, and returns the alerts it brings, in
    /// core's order of the terminals.
    mutating func take(_ state: HerdrCoreLive.State, core: HerdrCoreHello.Core, subscription: UInt64) -> [HerdrCoreAgentAlert] {
        // Only this computer's: a machine core added is another computer (`HerdrCoreListing`).
        let terminals = state.terminals.live.filter { !$0.address.contains("/") }
        let addresses = Set(terminals.map(\.address))
        met = met.filter { addresses.contains($0.key) }
        all = [:]
        for terminal in terminals {
            let met = self.met[terminal.address] ?? terminal.turn
            self.met[terminal.address] = met
            guard let word = terminal.agentWord else { continue }
            let seen = state.seenTurn(of: terminal)
            all[terminal.address] = HerdrCoreAgent(
                status: Self.status(word, turn: terminal.turn, seen: seen ?? met),
                since: terminal.statusChanged,
                turn: terminal.turn,
                seenTurn: seen,
                isPinned: !(terminal.labels[HerdrCoreLabel.pinned] ?? "").isEmpty,
                parent: Self.parent(of: terminal, core: core).flatMap { addresses.contains($0) ? $0 : nil }
            )
        }

        let before = last
        last = Dictionary(terminals.map { ($0.address, Mark($0, after: before[$0.address])) }) { first, _ in first }
        let origin = Origin(subscription: subscription, misses: state.misses)
        defer { self.origin = origin }
        guard self.origin == origin else { return [] }

        var placed: Set<String>?
        var alerts: [HerdrCoreAgentAlert] = []
        for terminal in terminals {
            // A sub-agent reports to its parent, wherever that is (app `window.rs` `tend_terminals`, `child`).
            guard let agent = all[terminal.address], terminal.parent?.isEmpty ?? true else { continue }
            let previous = before[terminal.address]
            let status: TerminalAgentStatus
            if agent.status == .blocked {
                // It needs the person and didn't before, or stopped working again to ask: a turn beyond the one its
                // last blocking raised. One new since the last state counts, as the desktop rings for one blocked
                // when it first lists it.
                guard previous.map({ !Self.isBlocked($0.word) || terminal.turn > $0.settled }) ?? true else { continue }
                status = .blocked
            } else {
                // A turn ended since the last state, which no client has looked at: even one that works again by now.
                guard let previous, terminal.turn > previous.turn,
                      terminal.turn > (agent.seenTurn ?? met[terminal.address] ?? terminal.turn)
                else { continue }
                status = .done
            }
            // Only an agent in a pane of one of the spaces is the person's business, as only one in a pane is the
            // desktop's (`model.rs` `alert_for`): not one only in a floating block.
            if placed == nil {
                placed = Set(HerdrCoreListing(core: core.id, live: state, home: nil).spaces.lazy.flatMap(\.tabs).flatMap(\.panes))
            }
            guard placed?.contains(terminal.address) == true else { continue }
            alerts.append(HerdrCoreAgentAlert(terminal: terminal.address, status: status))
        }
        return alerts
    }

    private struct Origin: Equatable, Sendable {
        let subscription: UInt64
        let misses: UInt64
    }

    /// A terminal's status word and turn in one state.
    private struct Mark: Equatable, Sendable {
        let word: String?
        let turn: UInt64
        /// `turn`, or one more while core still owes the turn that the end of work this word shows raises: core sends
        /// the status that ends work before the turn (core `viewers.rs`), and a state can fall between the two.
        let settled: UInt64

        init(_ terminal: HerdrCoreTerminal, after previous: Mark?) {
            let (word, turn) = (terminal.agentWord, terminal.turn)
            let owed = word != "working"
                && previous.map { $0.turn == turn && ($0.word == "working" || $0.settled > $0.turn) } == true
            (self.word, self.turn, settled) = (word, turn, owed ? turn + 1 : turn)
        }
    }

    /// The desktop's status for a word (`model.rs` `status`).
    private static func status(_ word: String, turn: UInt64, seen: UInt64) -> TerminalAgentStatus {
        switch word {
        case "working": .working
        case "blocked", "error": .blocked
        default: turn > seen ? .done : .idle
        }
    }

    private static func isBlocked(_ word: String?) -> Bool {
        word == "blocked" || word == "error"
    }

    /// The terminal on this computer `terminal`'s record names as its parent: bare, or under this core's own id or
    /// name, as the desktop reads it (app `hc.rs` `live_for`); nil for none, and for one elsewhere.
    private static func parent(of terminal: HerdrCoreTerminal, core: HerdrCoreHello.Core) -> String? {
        guard let parent = terminal.parent, !parent.isEmpty else { return nil }
        guard let slash = parent.firstIndex(of: "/") else { return parent }
        let machine = parent[..<slash]
        guard machine == core.id || machine == core.name else { return nil }
        return String(parent[parent.index(after: slash)...])
    }
}

/// The labels Herdr's clients share state through (app `docs/labels.md`): small values, changed at human speed, that
/// live and end with their terminal.
enum HerdrCoreLabel {
    /// The space a terminal belongs in, by the layout's id: where a desktop with no pane for it places it.
    static let space = "herdr.space"
    /// The tab of that space it belongs in, by the layout's id.
    static let tab = "herdr.tab"
    /// The last turn a person looked at, on any client.
    static let seen = "herdr.seen"
    /// Present and not empty: pinned.
    static let pinned = "herdr.pinned"

    /// Sets `labels` on `terminal`, behind everything queued before it; an empty value removes one. Throws core's
    /// refusal, `HerdrCoreNoReply`, or what ended the connection.
    static func write(_ labels: [String: String], on terminal: String, over connection: HerdrCoreConnection) async throws {
        _ = try await connection.call("terminal.label", Params(terminal: terminal, labels: labels), returning: Answer.self).value
    }

    private struct Params: Encodable, Sendable {
        let terminal: String
        let labels: [String: String]
    }

    /// The terminal's record, which nothing reads: the labels come back as an event.
    private struct Answer: Decodable, Sendable {
        init(from decoder: Decoder) {}
    }
}

extension HerdrCoreTerminal {
    /// The word its program last reported through OSC 7501; nil for one that reports none, which is no agent.
    var agentWord: String? {
        status.flatMap { $0.state.isEmpty ? nil : $0.state }
    }
}

extension HerdrCoreLive.State {
    /// The last turn a person looked at `terminal` on any client: its `herdr.seen`, or this connection's write while
    /// core hasn't sent it back, whichever is higher (app `window.rs` `tend_terminals`); nil while it has neither,
    /// which isn't 0. A label lower than one core sent back is another client's "mark unread", and counts.
    func seenTurn(of terminal: HerdrCoreTerminal) -> UInt64? {
        let label = terminal.labels[HerdrCoreLabel.seen].flatMap { UInt64($0) }
        guard let written = seenWrites[terminal.address] else { return label }
        return max(label ?? 0, written)
    }
}

extension HerdrCoreEvent {
    /// Whether it settles a `herdr.seen` write of `turn` on its terminal: core sent back a label at or above it, or
    /// the terminal is gone (app `hc.rs` `note_seen`).
    func settles(seenWrite turn: UInt64) -> Bool {
        let labels: [String: String]
        switch change {
        case .labels(let all): labels = all
        case .record(let record): labels = record.labels
        case .removed: return true
        default: return false
        }
        return labels[HerdrCoreLabel.seen].flatMap { UInt64($0) }.map { $0 >= turn } ?? false
    }
}
