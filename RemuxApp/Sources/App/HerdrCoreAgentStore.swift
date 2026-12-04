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
    }

    /// A space's dot: its most urgent agent's state, and whether that is the last known.
    struct Dot: Equatable {
        let status: TerminalAgentStatus
        let isStale: Bool
    }

    private(set) var computers: [SavedServer.ID: Computer] = [:]
    /// What each screen showing a core session looks at, by screen.
    private var looks: [UUID: (server: SavedServer.ID, terminal: String)] = [:]

    /// Takes a computer's link as it is now: its agents as `listed`, else those it listed last, which stay while it
    /// comes back. A computer is shown once it has listed.
    func follow(
        _ serverID: SavedServer.ID,
        serverName: String,
        runtimeState: TerminalRuntimeState,
        listed: (listing: HerdrCoreListing, live: HerdrCoreLive.State, agents: HerdrCoreAgents)?,
        now: ContinuousClock.Instant = .now
    ) {
        let previous = computers[serverID]
        let agents = listed.map {
            HerdrCoreComputerAgents(listing: $0.listing, live: $0.live, agents: $0.agents, after: previous?.agents, now: now)
        } ?? previous?.agents
        guard let agents else { return }
        let computer = Computer(serverName: serverName, runtimeState: runtimeState, agents: agents)
        if computer != previous { computers[serverID] = computer }
    }

    /// The computer's link isn't held any more, or the computer is gone.
    func drop(_ serverID: SavedServer.ID) {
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

    /// The most urgent agent of a session's space on its computer, as its row's dot shows it, and whether its state
    /// is the last known; nil for a terminal's session, which no agent list holds, and for a space without one.
    func dot(of session: HerdrCoreSessionID?, on serverID: SavedServer.ID) -> Dot? {
        guard let session, case .space = session.place, let computer = computers[serverID],
              let status = computer.agents.status(ofSpace: session)
        else { return nil }
        return Dot(status: status, isStale: computer.isStale)
    }

    /// What the terminal's Home button says of the core agents: blocked while one nobody is looking at needs the
    /// person, else done while one has finished, else nothing, by each agent's own state, as alerts go.
    var waitingStatus: TerminalAgentStatus? {
        computers.lazy.flatMap { serverID, computer in
            let looked = self.looking(on: serverID)
            return computer.agents.agents.lazy
                .filter { !looked.contains($0.address) }
                .map(\.state.status)
                .filter { $0 == .blocked || $0 == .done }
        }.max()
    }
}
