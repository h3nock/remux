import Foundation
import XCTest
@testable import Remux

private typealias Record = HerdrCoreComputerAgentsTests

/// A computer's core agents as the app follows them: listed, kept as the last known while the link comes back, and
/// what a person looks at, across every screen of the computer.
@MainActor
final class HerdrCoreAgentStoreTests: XCTestCase {
    private let mac = SavedServer.ID()
    private let box = SavedServer.ID()
    private let api = HerdrCoreSessionID(core: "c0re", place: .space("s1"))

    static func listed(_ records: [String]) throws -> (listing: HerdrCoreListing, live: HerdrCoreLive.State, agents: HerdrCoreAgents) {
        let state = try Record.state(records)
        var agents = HerdrCoreAgents()
        _ = agents.take(state, core: Record.core, subscription: 1)
        return (HerdrCoreListing(core: Record.core.id, live: state, home: nil), state, agents)
    }

    /// A computer's agents show once its link lists them, stay as the last known while it comes back, and go when no
    /// screen holds the link. A space's dot is its most urgent agent, dimmed while the state is the last known.
    func testAComputersAgentsShowFromItsFirstListingUntilItIsLetGo() throws {
        let store = HerdrCoreAgentStore()
        store.follow(mac, serverName: "mac", runtimeState: .connecting, listed: nil)
        XCTAssertNil(store.computers[mac], "nothing listed yet")

        store.follow(mac, serverName: "mac", runtimeState: .connected, listed: try Self.listed([
            Record.record("t1", word: "blocked", space: "s1"),
            Record.record("t2", word: "working", space: "s1"),
        ]))
        XCTAssertEqual(store.computers[mac]?.agents.agents.map(\.address), ["t1", "t2"])
        XCTAssertEqual(store.dot(of: api, on: mac), HerdrCoreAgentStore.Dot(status: .blocked, isStale: false))

        store.follow(mac, serverName: "mac", runtimeState: .reconnecting(.transportLoss), listed: nil)
        XCTAssertEqual(store.computers[mac]?.agents.agents.map(\.address), ["t1", "t2"])
        XCTAssertEqual(store.dot(of: api, on: mac), HerdrCoreAgentStore.Dot(status: .blocked, isStale: true))
        XCTAssertNil(store.dot(of: HerdrCoreSessionID(core: "c0re", place: .terminal("t1")), on: mac))
        XCTAssertNil(store.dot(of: api, on: box))

        store.drop(mac)
        XCTAssertNil(store.computers[mac])
    }

    /// What changed while this phone was away from a computer alerts once it lists again, against the agents it knew
    /// then: away is a stretch its link didn't list, however the link went, or the app in the background, whatever the
    /// link did meanwhile. A first listing, and a listing that follows one, alert for nothing here: the link alerts for
    /// what changes while it lists.
    func testWhatChangedWhileAwayAlertsOnceTheComputerListsAgain() throws {
        let store = HerdrCoreAgentStore()
        let working = try Self.listed([Record.record("t1", word: "working", turn: 1, seen: "1", space: "s1")])
        let blocked = try Self.listed([Record.record("t1", word: "blocked", turn: 2, seen: "1", space: "s1")])
        let done = try Self.listed([Record.record("t1", word: "idle", turn: 3, seen: "1", space: "s1")])
        XCTAssertEqual(store.follow(mac, serverName: "mac", runtimeState: .connected, listed: working), [], "first listing")
        XCTAssertEqual(store.follow(mac, serverName: "mac", runtimeState: .connected, listed: blocked), [], "the link's")

        XCTAssertEqual(store.follow(mac, serverName: "mac", runtimeState: .reconnecting(.transportLoss), listed: nil), [])
        XCTAssertEqual(store.follow(mac, serverName: "mac", runtimeState: .connecting, listed: nil), [])
        XCTAssertEqual(store.follow(mac, serverName: "mac", runtimeState: .connected, listed: done), [
            HerdrCoreAgentAlert(terminal: "t1", status: .done),
        ])
        XCTAssertEqual(store.follow(mac, serverName: "mac", runtimeState: .connected, listed: done), [], "once")

        store.appWentToBackground()
        let asking = try Self.listed([Record.record("t1", word: "blocked", turn: 4, seen: "1", space: "s1")])
        XCTAssertEqual(store.follow(mac, serverName: "mac", runtimeState: .connected, listed: asking), [
            HerdrCoreAgentAlert(terminal: "t1", status: .blocked),
        ], "back from the background with no stretch unlisted")

        store.follow(mac, serverName: "mac", runtimeState: .reconnecting(.transportLoss), listed: nil)
        store.drop(mac)
        XCTAssertEqual(store.follow(mac, serverName: "mac", runtimeState: .connected, listed: working), [], "let go")
    }

    /// What a person looks at on a computer is every screen's: a screen that looks away, or ends, takes only its own,
    /// so the link that shares it as seen hears every screen's at once, whatever order they change in.
    func testWhatIsLookedAtIsEveryScreensOnItsComputer() {
        let store = HerdrCoreAgentStore()
        let first = UUID(), second = UUID()
        XCTAssertEqual(store.look(first, at: "t1", on: mac), ["t1"])
        XCTAssertEqual(store.look(second, at: "t2", on: mac), ["t1", "t2"])
        XCTAssertEqual(store.look(first, at: nil, on: mac), ["t2"])
        store.look(UUID(), at: "t9", on: box)
        XCTAssertEqual(store.looking(on: mac), ["t2"])
        XCTAssertEqual(store.looking(on: box), ["t9"])
    }

    /// The Home button's dot: blocked while an agent nobody looks at needs the person, else done while one has
    /// finished, by each agent's own state; nothing for a computer with no core session open.
    func testTheHomeButtonSaysWhatNobodyIsLookingAt() throws {
        let store = HerdrCoreAgentStore()
        store.follow(mac, serverName: "mac", runtimeState: .connected, listed: try Self.listed([
            Record.record("t1", word: "blocked", space: "s1"),
            Record.record("t2", word: "idle", turn: 1, seen: "0", space: "s1"),
            Record.record("t3", word: "working", space: "s1"),
            Record.record("t4", word: "blocked", parent: "t3"),
        ]))
        XCTAssertNil(store.waitingStatus(openIn: []), "only a page holds the link")
        let open = [session(on: mac, SavedWorkspace(serverID: mac, backend: .herdrCore, sessionName: "api", core: api))]
        XCTAssertEqual(store.waitingStatus(openIn: open), .blocked)
        let screen = UUID()
        store.look(screen, at: "t1", on: mac)
        XCTAssertEqual(store.waitingStatus(openIn: open), .done)
        store.look(screen, at: "t2", on: mac)
        XCTAssertEqual(store.waitingStatus(openIn: open), .blocked)
        store.drop(mac)
        XCTAssertNil(store.waitingStatus(openIn: open))
    }

    /// The app shows a computer's agents anywhere but its page, every space's, only while a core session of it is
    /// open, a terminal's included: not for a link a page or the New Session sheet holds alone, nor beside a tmux
    /// session on it, nor for another computer. The page keeps its own dots from the store.
    func testHomeShowsAComputersAgentsOnlyWhileOneOfItsCoreSessionsIsOpen() throws {
        let store = HerdrCoreAgentStore()
        let listed = try Self.listed([
            Record.record("t1", word: "blocked", space: "s1"),
            Record.record("t2", word: "working", space: "s2"),
        ])
        store.follow(mac, serverName: "mac", runtimeState: .connected, listed: listed)
        store.follow(box, serverName: "box", runtimeState: .connected, listed: listed)
        let web = HerdrCoreSessionID(core: "c0re", place: .space("s2"))
        XCTAssertEqual(store.computers(openIn: []), [:], "only a page holds the links")
        XCTAssertEqual(store.dot(of: api, on: mac), HerdrCoreAgentStore.Dot(status: .blocked, isStale: false))

        let tmux = session(on: mac, SavedWorkspace(serverID: mac, sessionName: "base"))
        XCTAssertEqual(store.computers(openIn: [tmux]), [:])
        XCTAssertNil(store.computer(mac, openIn: [tmux]))

        let open = session(on: mac, SavedWorkspace(serverID: mac, backend: .herdrCore, sessionName: "api", core: api))
        let shown = store.computers(openIn: [tmux, open])
        XCTAssertEqual(Array(shown.keys), [mac])
        XCTAssertEqual(shown[mac]?.agents.agents.map(\.address), ["t1", "t2"])
        XCTAssertEqual(shown[mac]?.dot(of: web), HerdrCoreAgentStore.Dot(status: .working, isStale: false), "a space not open")
        XCTAssertEqual(store.computer(mac, openIn: [tmux, open]), shown[mac])
        XCTAssertNil(store.computer(box, openIn: [tmux, open]))

        let terminal = HerdrCoreSessionID(core: "c0re", place: .terminal("t9"))
        let alone = session(on: box, SavedWorkspace(serverID: box, backend: .herdrCore, sessionName: "t9", core: terminal))
        XCTAssertEqual(Set(store.computers(openIn: [alone]).keys), [box])
    }

    private func session(on serverID: SavedServer.ID, _ workspace: SavedWorkspace) -> ActiveTerminalSession {
        let server = SavedServer(id: serverID, displayName: "mac", host: "mac.example.test", username: "me", identityID: UUID())
        let auth = ResolvedSSHAuth.password(username: "me", password: "secret", identityID: server.identityID, displayLabel: "mac")
        return ActiveTerminalSession(target: SessionTarget(server: server, workspace: workspace, sshAuth: auth))
    }
}

/// A computer's core agents in the Agents list beside the open Herdr sessions' agents, in Herdr's desktop's order:
/// pinned first, then by state, the newest change first.
@MainActor
final class SessionAgentsCoreProjectionTests: XCTestCase {
    private let mac = SavedServer.ID()

    private func computer(
        _ records: [String],
        runtimeState: TerminalRuntimeState = .connected,
        now: ContinuousClock.Instant
    ) throws -> HerdrCoreAgentStore.Computer {
        let listed = try HerdrCoreAgentStoreTests.listed(records)
        return HerdrCoreAgentStore.Computer(
            serverName: "mac",
            runtimeState: runtimeState,
            agents: HerdrCoreComputerAgents(listing: listed.listing, live: listed.live, agents: listed.agents, after: nil, now: now)
        )
    }

    /// Pinned agents come first, in a group of their own in priority order, each row saying its state; the rest are
    /// in the group of their own state, a working parent whose helper with no pane is blocked among the working;
    /// within a group the newest change comes first, whichever kind of session the agent is in.
    func testCoreAgentsArePinnedFirstThenByStateAmongTheSessionsAgents() throws {
        let start = ContinuousClock.now
        let devbox = ActiveSessionSwitcherItem(
            id: UUID(), backend: .herdr, sessionName: "default", serverName: "devbox", runtimeState: .connected, isSelected: false
        )
        let tui = try HerdrSnapshotJSON.presentation([("w1:p1", .working)], seen: start)
        let mac = try computer([
            Record.record("t1", word: "idle", space: "s1", tab: "a", pinned: true, cwd: "/src/api"),
            Record.record("t2", word: "blocked", space: "s1", tab: "a", cwd: "/src/api"),
            Record.record("t3", word: "working", space: "s2", cwd: "/src/web"),
            Record.record("t4", word: "blocked", parent: "t3"),
            Record.record("t5", word: "idle", turn: 1, seen: "0", space: "s1", tab: "a", pinned: true, cwd: "/src/api"),
            Record.record("t6", word: "working", space: "s2", cwd: "/src/web"),
        ], now: start + .seconds(1))
        let projection = SessionAgentsProjection(activeSessions: [devbox], agents: { _ in tui }, computers: [self.mac: mac])

        XCTAssertEqual(projection.sections.map(\.group), [.pinned, .blocked, .working])
        XCTAssertEqual(projection.sections.map(\.group.title), ["Pinned", "Blocked", "Working"])
        XCTAssertEqual(projection.sections.map { $0.entries.map(\.agent.paneID) }, [["t5", "t1"], ["t2"], ["t3", "t6", "w1:p1"]])
        XCTAssertEqual(projection.entries.map(\.agent.state.status), [.done, .idle, .blocked, .working, .working, .working])
        XCTAssertEqual(projection.entries.map(\.isPinned), [true, true, false, false, false, false])
        XCTAssertEqual(projection.entries.first?.session.id, .computer(self.mac))
        XCTAssertEqual(projection.summaries.first, "1 blocked · 1 done · 3 working · 1 idle")
        XCTAssertTrue(projection.namesSessions)
        XCTAssertEqual(projection.entries[2].placeLines(namesSession: true).first, "mac · api")
        XCTAssertEqual(projection.entries[3].placeLines(namesSession: true).first, "mac · web › 1")
        XCTAssertEqual(projection.entries[3].heading, "Claude Code")
    }

    /// A working parent whose sub-agent in its own pane is blocked: one blocked agent, the sub-agent, and the parent
    /// working, as its own pane says it.
    func testOneBlockedSubAgentIsOneBlockedAgent() throws {
        let mac = try computer([
            Record.record("t1", word: "working", space: "s1"),
            Record.record("t2", word: "blocked", parent: "t1", space: "s2"),
        ], now: .now)
        let projection = SessionAgentsProjection(activeSessions: [], agents: { _ in nil }, computers: [self.mac: mac])
        XCTAssertEqual(projection.sections.map(\.group), [.blocked, .working])
        XCTAssertEqual(projection.sections.map { $0.entries.map(\.agent.paneID) }, [["t2"], ["t1"]])
        XCTAssertEqual(projection.summaries.first, "1 blocked · 1 working")
    }

    /// A helper with no pane of its own is nowhere in the list: blocked, it leaves its parent's row, pinned or not, in
    /// the parent's own state, and the counts without a blocked agent.
    func testAHelperWithNoPaneLeavesItsParentsRowAsItIs() throws {
        for pinned in [false, true] {
            let mac = try computer([
                Record.record("t1", word: "working", space: "s1", pinned: pinned),
                Record.record("t2", word: "blocked", parent: "t1"),
            ], now: .now)
            let projection = SessionAgentsProjection(activeSessions: [], agents: { _ in nil }, computers: [self.mac: mac])
            XCTAssertEqual(projection.entries.map(\.agent.paneID), ["t1"])
            XCTAssertEqual(projection.entries.map(\.agent.state.status), [.working])
            XCTAssertEqual(projection.sections.map(\.group), [pinned ? .pinned : .working])
            XCTAssertEqual(projection.summaries.first, "1 working")
        }
    }

    /// A row of a computer's agents is the agent in its group: pinning it moves it to a new row in the pinned group.
    func testPinningMakesANewRow() throws {
        let start = ContinuousClock.now
        let before = try computer([Record.record("t1", word: "idle", space: "s1")], now: start)
        let after = try computer([Record.record("t1", word: "idle", space: "s1", pinned: true)], now: start)
        let unpinned = try XCTUnwrap(SessionAgentsProjection(activeSessions: [], agents: { _ in nil }, computers: [mac: before]).entries.first)
        let pinned = try XCTUnwrap(SessionAgentsProjection(activeSessions: [], agents: { _ in nil }, computers: [mac: after]).entries.first)
        XCTAssertEqual(unpinned.group, .idle)
        XCTAssertEqual(pinned.group, .pinned)
        XCTAssertNotEqual(unpinned.id, pinned.id)
    }

    /// Pin and Unpin are offered on a core agent's row while its computer is connected to take the write: never on a
    /// Herdr TUI session's agent's row, nor on the dimmed row of a computer that isn't connected.
    func testOnlyAConnectedComputersAgentsOfferPin() throws {
        let devbox = ActiveSessionSwitcherItem(
            id: UUID(), backend: .herdr, sessionName: "default", serverName: "devbox", runtimeState: .connected, isSelected: false
        )
        let tui = try HerdrSnapshotJSON.presentation([("w1:p1", .working)], seen: .now)
        let records = [Record.record("t1", word: "idle", space: "s1")]
        let connected = SessionAgentsProjection(
            activeSessions: [devbox], agents: { _ in tui }, computers: [mac: try computer(records, now: .now)]
        )
        XCTAssertEqual(connected.entries.map(\.agent.paneID), ["w1:p1", "t1"])
        XCTAssertEqual(connected.entries.map(\.canPin), [false, true])

        let away = SessionAgentsProjection(
            activeSessions: [],
            agents: { _ in nil },
            computers: [mac: try computer(records, runtimeState: .reconnecting(.transportLoss), now: .now)]
        )
        XCTAssertEqual(away.entries.map(\.session.isStale), [true])
        XCTAssertEqual(away.entries.map(\.canPin), [false])
    }
}

/// A core agent's alert as a banner: worded as the desktop words it, shown the moment it comes, as the desktop's toast
/// (app `window.rs` `tend_terminals`, `alert`), only while the agent is still in that state and nobody is looking at
/// it, when it comes or when its turn comes behind another banner.
final class HerdrCoreAlertBannerTests: XCTestCase {
    private let mac = SavedServer.ID()
    private let start = ContinuousClock.now
    private var policy = HerdrNotificationPolicy()
    private var state = HerdrNotificationSessionState(isShown: false, agentStatuses: [:])

    private var origin: HerdrNotificationPolicy.Origin {
        HerdrNotificationPolicy.Origin(
            source: .computer(mac),
            sessionName: nil,
            serverName: "mac",
            bootID: nil,
            place: HerdrNotificationPlace(workspace: "api", tab: "2")
        )
    }

    private func alert(_ kind: HerdrSemanticNotification.Kind, _ title: String, terminal: String = "t1", at seconds: Double = 0) {
        let state = state
        policy.receive(
            HerdrSemanticNotification(agentAlert: kind, title: title, terminal: terminal),
            from: origin,
            at: start + .milliseconds(Int(seconds * 1000))
        ) { _ in state }
    }

    private func advance(to seconds: Double) {
        let state = state
        policy.advance(to: start + .milliseconds(Int(seconds * 1000))) { _ in state }
    }

    /// Shown the moment it comes, where a Herdr TUI agent's waits Herdr's toast delay.
    func testABlockedAgentNobodyLooksAtShowsAtOnce() {
        state.agentStatuses = ["t1": .blocked]
        alert(.needsAttention, "Claude Code needs you")
        XCTAssertEqual(policy.visible?.banner.notification.title, "Claude Code needs you")
        XCTAssertEqual(policy.visible?.banner.notification.paneID, "t1")
        XCTAssertEqual(policy.visible?.until, start + HerdrNotificationPolicy.displayTime(of: .needsAttention))

        state.agentStatuses["t2"] = .done
        alert(.finished, "Codex finished", terminal: "t2", at: 8)
        XCTAssertEqual(policy.visible?.banner.notification.title, "Codex finished")
    }

    /// An agent a person is looking at when its alert comes shows nothing, as the desktop shows no toast for it.
    func testAnAgentLookedAtShowsNothing() {
        state = HerdrNotificationSessionState(isShown: true, agentStatuses: ["t1": .blocked], lookedAt: ["t1"])
        alert(.needsAttention, "Claude Code needs you")
        XCTAssertNil(policy.visible)
        XCTAssertNil(policy.nextDeadline, "dropped")
    }

    /// A finish that no longer holds when its alert comes shows nothing: seen by then, or working again, which gets
    /// the moment a Herdr TUI finish gets for the state that says otherwise, and no more.
    func testAFinishNoLongerSoShowsNothing() {
        state.agentStatuses = ["t1": .idle]
        alert(.finished, "Claude Code finished")
        XCTAssertNil(policy.visible)

        state.agentStatuses = ["t1": .working]
        alert(.finished, "Claude Code finished", at: 2)
        advance(to: 3)
        XCTAssertNil(policy.visible)
        XCTAssertNil(policy.nextDeadline, "dropped")
    }

    /// One that waits behind another banner is checked again when its turn comes: one whose agent a person now looks
    /// at, or whose terminal is gone, shows nothing.
    func testOneWaitingIsCheckedWhenItsTurnComes() {
        state.agentStatuses = ["t1": .blocked, "t2": .blocked, "t3": .blocked]
        alert(.needsAttention, "Claude Code needs you")
        alert(.needsAttention, "Codex needs you", terminal: "t2")
        alert(.needsAttention, "OpenCode needs you", terminal: "t3")
        XCTAssertEqual(policy.visible?.banner.notification.title, "Claude Code needs you")

        state.isShown = true
        state.lookedAt = ["t2"]
        state.agentStatuses["t3"] = nil
        advance(to: 8)
        XCTAssertNil(policy.visible)

        state = HerdrNotificationSessionState(isShown: false, agentStatuses: ["t1": .blocked, "t2": .blocked])
        alert(.needsAttention, "Claude Code needs you", at: 9)
        alert(.needsAttention, "Codex needs you", terminal: "t2", at: 9)
        advance(to: 17)
        XCTAssertEqual(policy.visible?.banner.notification.title, "Codex needs you", "behind, and still so")
    }

    /// A computer whose agents aren't followed any more takes its banners with it.
    func testAComputerLetGoTakesItsBanners() {
        state.agentStatuses = ["t1": .blocked]
        alert(.needsAttention, "Claude Code needs you")
        advance(to: 1)
        XCTAssertNotNil(policy.visible)
        let state = state
        policy.retire(.computer(mac), at: start + .seconds(2)) { _ in state }
        XCTAssertNil(policy.visible)
    }

    /// The banner says the desktop's words, then the space and tab, after the computer when the session on screen is
    /// on another.
    func testTheBannerSaysTheDesktopsWords() {
        for (kind, title) in [(HerdrSemanticNotification.Kind.needsAttention, "Claude Code needs you"), (.finished, "Codex finished")] {
            let banner = HerdrNotificationPolicy.Banner(
                id: 1,
                origin: origin,
                notification: HerdrSemanticNotification(agentAlert: kind, title: title, terminal: "t1"),
                arrived: start
            )
            XCTAssertEqual(HerdrNotificationBannerContent(banner, fromShownSession: true).title, title)
            XCTAssertEqual(HerdrNotificationBannerContent(banner, fromShownSession: true).place, "api › 2")
            XCTAssertEqual(HerdrNotificationBannerContent(banner, fromShownSession: false).place, "mac · api › 2")
        }
    }
}
