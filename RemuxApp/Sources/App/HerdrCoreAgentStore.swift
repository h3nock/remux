import Foundation
import Observation

/// The agents of each computer whose Herdr core link a screen holds, as the app shows them, and the terminals a
/// person is looking at on each. The links own the agents' state (`HerdrCoreLink.agents`); this keeps what the lists,
/// dots and banners read of it, told only when that changes, so a title changing on a screen that doesn't show it
/// redraws nothing.
@MainActor
@Observable
final class HerdrCoreAgentStore {
    struct Computer: Equatable {
        let serverName: String
        /// The link's, as an open session of it says it: its agents' states are the last known while it isn't
        /// connected.
        var runtimeState: TerminalRuntimeState
        var agents: HerdrCoreComputerAgents

        var isStale: Bool {
            runtimeState != .connected
        }

        /// The dot of a session's space here: its most urgent agent, and whether that is the last known; nil for a
        /// terminal's session, which no agent list holds, and for a space without one.
        func dot(of session: HerdrCoreSessionID?) -> Dot? {
            guard let session, case .space = session.place, let status = agents.status(ofSpace: session) else { return nil }
            return Dot(status: status, isStale: isStale)
        }
    }

    /// A space's dot: its most urgent agent's state, and whether that is the last known.
    struct Dot: Equatable {
        let status: TerminalAgentStatus
        let isStale: Bool
    }

    private(set) var computers: [SavedServer.ID: Computer] = [:]
    /// What each screen showing a core session looks at, by screen.
    private var looks: [UUID: (server: SavedServer.ID, terminal: String)] = [:]
    /// The computers whose agents are the last this phone knew from before it was away: their link wasn't listing,
    /// or the app was in the background, since they last listed.
    @ObservationIgnored private var away: Set<SavedServer.ID> = []

    /// Takes a computer's link as it is now: its agents as `listed`, else those it listed last, which stay while it
    /// comes back. A computer is shown once it has listed. Returns what should alert for what changed while this phone
    /// was away from it, once it lists again, against the agents it knew then (`HerdrCoreComputerAgents.alerts`): the
    /// link alerts only for what changes while it lists.
    @discardableResult
    func follow(
        _ serverID: SavedServer.ID,
        serverName: String,
        runtimeState: TerminalRuntimeState,
        listed: (listing: HerdrCoreListing, live: HerdrCoreLive.State, agents: HerdrCoreAgents)?,
        now: ContinuousClock.Instant = .now
    ) -> [HerdrCoreAgentAlert] {
        let previous = computers[serverID]
        let agents = listed.map {
            HerdrCoreComputerAgents(listing: $0.listing, live: $0.live, agents: $0.agents, after: previous?.agents, now: now)
        } ?? previous?.agents
        guard let agents else { return [] }
        let computer = Computer(serverName: serverName, runtimeState: runtimeState, agents: agents)
        if computer != previous { computers[serverID] = computer }
        guard listed != nil else {
            away.insert(serverID)
            return []
        }
        guard away.remove(serverID) != nil, let previous else { return [] }
        return agents.alerts(after: previous.agents)
    }

    /// The app went to the background: every computer's agents are the last known until it lists again, whatever
    /// its link does meanwhile.
    func appWentToBackground() {
        away.formUnion(computers.keys)
    }

    /// The computer's link isn't held any more, or the computer is gone.
    func drop(_ serverID: SavedServer.ID) {
        away.remove(serverID)
        if computers[serverID] != nil { computers[serverID] = nil }
    }

    /// The screen `screen` looks at `terminal` on the server's computer now, or at nothing; returns every terminal
    /// looked at there, which its link shares as seen.
    @discardableResult
    func look(_ screen: UUID, at terminal: String?, on serverID: SavedServer.ID) -> Set<String> {
        looks[screen] = terminal.map { (serverID, $0) }
        return looking(on: serverID)
    }

    /// The terminals a person is looking at on the server's computer.
    func looking(on serverID: SavedServer.ID) -> Set<String> {
        Set(looks.values.lazy.filter { $0.server == serverID }.map(\.terminal))
    }

    /// The dot of a session's space on its computer, as the computer's page shows it, which holds its link for it
    /// (`Computer.dot(of:)`).
    func dot(of session: HerdrCoreSessionID?, on serverID: SavedServer.ID) -> Dot? {
        computers[serverID]?.dot(of: session)
    }

    /// A computer as the app shows its agents anywhere but its own page, and announces them: all of them while a
    /// Herdr core session of it is open in `sessions`, as Home lists them under Active Sessions, else none. Its page and
    /// the New Session sheet hold its link while they show, so Home, the Sessions sheet, the terminal's Home button and
    /// the banners would otherwise show its agents as they come and drop them as they go.
    func computer(_ serverID: SavedServer.ID, openIn sessions: [ActiveTerminalSession]) -> Computer? {
        guard sessions.contains(where: { $0.target.server.id == serverID && $0.target.workspace.backend == .herdrCore })
        else { return nil }
        return computers[serverID]
    }

    /// Every computer as `computer(_:openIn:)` shows it.
    func computers(openIn sessions: [ActiveTerminalSession]) -> [SavedServer.ID: Computer] {
        computers.filter { serverID, _ in computer(serverID, openIn: sessions) != nil }
    }

    /// What the terminal's Home button says of the core agents shown (`computers(openIn:)`): blocked while one nobody
    /// is looking at needs the person, else done while one has finished, else nothing, by each agent's own state, as
    /// alerts go.
    func waitingStatus(openIn sessions: [ActiveTerminalSession]) -> TerminalAgentStatus? {
        computers(openIn: sessions).lazy.flatMap { serverID, computer in
            let looked = self.looking(on: serverID)
            return computer.agents.agents.lazy
                .filter { !looked.contains($0.address) }
                .map(\.state.status)
                .filter { $0 == .blocked || $0 == .done }
        }.max()
    }
}
