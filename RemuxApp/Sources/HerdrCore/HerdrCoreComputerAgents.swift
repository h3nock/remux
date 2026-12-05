import Foundation

/// One computer's agents where a person finds them, as Herdr's desktop lists them (app `window.rs`, `agents()`): each
/// terminal in a pane of a space's tab whose program reports its status, in the spaces' and tabs' order, each in its
/// own state. A terminal in no space isn't one, nor one in a floating block until it is a pane. Nor is a sub-agent with
/// no pane of its own, nor does it count in its parent's place: it works for its parent, which answers it, and nothing
/// on the phone could answer it.
struct HerdrCoreComputerAgents: Equatable, Sendable {
    struct Agent: Equatable, Sendable {
        let address: String
        /// The space it is in, as a session opens it.
        let space: HerdrCoreSessionID
        let spaceName: String
        /// Its tab's name, else its number when the space has more than one tab, as an agent's place is named in the
        /// lists of a Herdr TUI session's agents; nil for the only tab of its space, which has no name.
        let tabName: String?
        /// Its own state, as the desktop's dots show it (`model.rs` `status`).
        let state: TerminalAgentState
        /// Core's turn: it goes up each time the agent stops working.
        let turn: UInt64
        /// It reports to the agent that started it (its record names a parent), which alerts for it.
        let isSubAgent: Bool
        let isPinned: Bool
        let program: TerminalProgram
        /// The name a person gave its terminal (`terminal.rename`), when one did.
        let givenName: String?
        /// The title its program sets, without the spinner it animates in front of it.
        let title: String?
        /// When this phone saw it take its place in the list's order: its state, done and idle counting as one,
        /// as the desktop stamps its rows (`track`): looking at a finished agent isn't the agent doing anything.
        let since: ContinuousClock.Instant

        /// As the desktop calls it in an alert (app `window.rs` `alert`): the name a person gave it, else what its
        /// program is called.
        var name: String {
            givenName ?? {
                if case .agent(let kind) = program { return HerdrAgentKind.name(of: kind) }
                return "An agent"
            }()
        }
    }

    /// In the listing's order: space by space, tab by tab.
    let agents: [Agent]

    init(agents: [Agent] = []) {
        self.agents = agents
    }

    /// `agents` as core's link holds them for `live`, laid out by `listing`; `previous` keeps each agent's `since`
    /// while it keeps its place in the order, and `now` stamps the others.
    init(
        listing: HerdrCoreListing,
        live: HerdrCoreLive.State,
        agents: HerdrCoreAgents,
        after previous: HerdrCoreComputerAgents?,
        now: ContinuousClock.Instant
    ) {
        let before = Dictionary((previous?.agents ?? []).map { ($0.address, $0) }, uniquingKeysWith: { first, _ in first })

        var placed: [Agent] = []
        for space in listing.spaces {
            for (index, tab) in space.tabs.enumerated() {
                let tabName: String? = !tab.name.isEmpty ? tab.name : space.tabs.count > 1 ? String(index + 1) : nil
                for address in tab.panes {
                    guard let agent = agents[address], let terminal = live.terminals[address] else { continue }
                    let kept = before[address].flatMap { Self.order($0.state.status) == Self.order(agent.status) ? $0.since : nil }
                    let title = HerdrCoreListing.shownTitle(terminal.title).trimmingCharacters(in: .whitespacesAndNewlines)
                    placed.append(Agent(
                        address: address,
                        space: HerdrCoreSessionID(core: listing.core, place: .space(space.id)),
                        spaceName: space.name,
                        tabName: tabName,
                        state: TerminalAgentState(agent.status),
                        turn: agent.turn,
                        isSubAgent: !(terminal.parent ?? "").isEmpty,
                        isPinned: agent.isPinned,
                        program: terminal.agentProgram,
                        givenName: terminal.name.flatMap { $0.isEmpty ? nil : $0 },
                        title: title.isEmpty ? nil : title,
                        since: kept ?? now
                    ))
                }
            }
        }
        self.agents = placed
    }

    subscript(address: String) -> Agent? {
        agents.first { $0.address == address }
    }

    /// What should alert for what changed between `earlier`, the agents this phone last knew, and these, when it lists
    /// again after it was away, as the desktop alerts for what changed while it was away from core once it lists again
    /// (app `window.rs` `tend_terminals`, which keeps each agent's last word across a reconnect): an agent that needs
    /// the person, unless it did already at the same turn, and a turn it finished since that nobody looked at. A new
    /// agent alerts only if it is blocked, and a sub-agent reports to its parent, as the link's own alerts go
    /// (`HerdrCoreAgents`). The blocked come first, as the lists put them, so a banner that needs the person doesn't
    /// wait behind the finishes; each kind in the listing's order.
    func alerts(after earlier: HerdrCoreComputerAgents) -> [HerdrCoreAgentAlert] {
        let before = Dictionary(earlier.agents.map { ($0.address, $0) }, uniquingKeysWith: { first, _ in first })
        let alerts: [HerdrCoreAgentAlert] = agents.compactMap { agent in
            guard !agent.isSubAgent else { return nil }
            let previous = before[agent.address]
            switch agent.state.status {
            case .blocked where previous.map { $0.state.status != .blocked || agent.turn > $0.turn } ?? true:
                return HerdrCoreAgentAlert(terminal: agent.address, status: .blocked)
            case .done where previous.map { agent.turn > $0.turn } ?? false:
                return HerdrCoreAgentAlert(terminal: agent.address, status: .done)
            default:
                return nil
            }
        }
        return alerts.filter { $0.status == .blocked } + alerts.filter { $0.status != .blocked }
    }

    /// The most urgent of a space's agents, as the desktop's dot for a space shows it: the terminals in its tabs, by
    /// their own states (`model.rs` `space_json`); nil for a space without one.
    func status(ofSpace space: HerdrCoreSessionID) -> TerminalAgentStatus? {
        agents.lazy.filter { $0.space == space }.map(\.state.status).max()
    }

    private static func order(_ status: TerminalAgentStatus) -> TerminalAgentStatus {
        status == .done ? .idle : status
    }
}

extension HerdrCoreTerminal {
    /// What its agent is, for its mark: Herdr's kind for what it reports itself as, else for what runs in it.
    var agentProgram: TerminalProgram {
        let reported = [status?.app, foreground?.name].lazy.compactMap { $0 }.first { !$0.isEmpty }
        return .agent(reported.flatMap(HerdrAgentKind.kind(of:)) ?? "agent")
    }
}
