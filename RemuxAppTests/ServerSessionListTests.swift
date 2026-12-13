import Foundation
import XCTest
@testable import Remux

final class ServerSessionListTests: XCTestCase {
    private let server = SavedServer(displayName: "Mini", host: "mini.example.test", username: "tester", identityID: UUID())
    private let now = Date()

    /// The page's order through the same sources the page reads: the sessions this phone opened first, newest first,
    /// a connected one among them by when it was opened; then the rest by name, whatever their kind.
    func testOpenedSessionsComeFirstNewestFirstThenTheRestByName() {
        let zeta = saved("zeta", openedAgo: 7_200)
        let notes = saved("notes", .herdr, openedAgo: 60)
        let api = saved("api", openedAgo: 3_600)
        let snapshot = ConnectionLibrarySnapshot(servers: [server], workspaces: [zeta, notes, api])
        let projection = SessionSwitcherProjection(
            snapshot: snapshot,
            activeSessions: [connected(api)],
            discoveries: [server.id: discovery(tmux: ["zeta", "deploy", "api", "build"], herdr: ["notes", "default"])],
            selectedSessionID: nil
        )

        let list = ServerSessionList(
            saved: snapshot.workspaces(for: server.id),
            found: projection.availableSessions(on: server.id),
            kind: nil,
            query: ""
        )

        XCTAssertEqual(list.rows.map(\.name), ["notes", "api", "zeta", "build", "default", "deploy"])
        XCTAssertEqual(list.rows.map(\.id), [
            .saved(notes.id), .saved(api.id), .saved(zeta.id),
            .found(found("build").id), .found(found("default", .herdr).id), .found(found("deploy").id),
        ])
    }

    func testHomeCountsTheWholeComputerOnceAcrossKinds() {
        let api = saved("api", openedAgo: 60)
        let notes = saved("notes", .herdr, openedAgo: 120)
        let saved = [api, notes]
        var listed = discovery(tmux: ["api", "build"], herdr: ["notes", "api"])
        let core = HerdrCoreSessionID(core: "c0re", place: .space("1"))
        listed.herdrCore = .idle.finishingRefresh(with: SessionListing(
            executablePath: "herdr-core",
            sessions: [DiscoveredSession(name: "api", isRunning: true, core: core)]
        ))
        let projection = SessionSwitcherProjection(
            snapshot: ConnectionLibrarySnapshot(servers: [server], workspaces: saved),
            activeSessions: [connected(api)],
            discoveries: [server.id: listed],
            selectedSessionID: nil
        )
        let found = projection.availableSessions(on: server.id)
        let page = ServerSessionList(saved: saved, found: found, kind: nil, query: "")
        XCTAssertEqual(page.rows.count, 5)
        XCTAssertEqual(
            ServerSessionList.homeSummary(saved: saved, found: found, connected: 1, discovery: listed),
            "5 sessions · 1 connected"
        )
    }

    func testHomeAndPageStayInStepWhenCreatingAndDeletingASession() {
        var listed = discovery(tmux: ["logs"], herdr: [])
        let fresh = saved("fresh", openedAgo: 0)

        func check(_ saved: [SavedWorkspace], names: [String], summary: String) {
            let projection = SessionSwitcherProjection(
                snapshot: ConnectionLibrarySnapshot(servers: [server], workspaces: saved),
                activeSessions: saved.map(connected),
                discoveries: [server.id: listed],
                selectedSessionID: nil
            )
            let found = projection.availableSessions(on: server.id)
            let page = ServerSessionList(saved: saved, found: found, kind: nil, query: "")
            XCTAssertEqual(page.rows.map(\.name), names)
            XCTAssertEqual(
                ServerSessionList.homeSummary(saved: saved, found: found, connected: projection.activeSessions.count, discovery: listed),
                summary
            )
        }

        check([], names: ["logs"], summary: "1 session")
        listed.tmux = listed.tmux.confirmingExistingSession(named: fresh.sessionName)
        check([fresh], names: ["fresh", "logs"], summary: "2 sessions · 1 connected")
        listed.tmux = listed.tmux.removingSession(fresh.locator, on: .tmux)
        check([], names: ["logs"], summary: "1 session")
    }

    func testHomeOmitsZeroConnectionsAndWaitsForAnEmptyListing() {
        func summary(_ discovery: ServerSessionDiscovery, found: [AvailableSessionSwitcherItem] = []) -> String {
            ServerSessionList.homeSummary(saved: [], found: found, connected: 0, discovery: discovery)
        }

        let listed = discovery(tmux: ["api"], herdr: [])
        XCTAssertEqual(summary(listed, found: [found("api")]), "1 session")
        XCTAssertEqual(summary(listed.mappingRefreshed { $0.startingRefresh() }, found: [found("api")]), "1 session")
        XCTAssertEqual(summary(.idle), "")
        XCTAssertEqual(summary(discovery(tmux: [], herdr: [])), "No sessions")
        var incomplete = discovery(tmux: [], herdr: [])
        incomplete.herdrCore = .idle.failingRefresh(problem: .failed("broken"))
        XCTAssertEqual(summary(incomplete), "")
        incomplete.herdrCore = .idle.failingRefresh(problem: .notFound)
        XCTAssertEqual(summary(incomplete), "No sessions")
        let failed = ServerSessionDiscovery.idle.mappingRefreshed { $0.failingRefresh() }
        XCTAssertEqual(summary(failed), "")
        XCTAssertEqual(failed.notices.homeStatus, "Connection Failed")
    }

    func testOfflineLibraryHidesConnectedStateAndCountWithoutChangingTheSession() {
        let workspace = saved("api", openedAgo: 60)
        let session = connected(workspace)
        XCTAssertNil(session.libraryState(isOffline: true))
        XCTAssertEqual(session.libraryState(isOffline: false), .connected)
        XCTAssertEqual(ServerSessionList.homeSummary(
            saved: [workspace], found: [], connected: 1, discovery: .idle, isOffline: true
        ), "1 session")
    }

    func testRetryKeepsTheLastListAndStatusUntilAComputerAnswers() {
        let listed = discovery(tmux: ["api"], herdr: [])
        let failed = listed.mappingRefreshed { $0.failingRefresh(checkFailure: .unreachable) }
        let checking = failed.mappingRefreshed { $0.startingRefresh() }
        XCTAssertTrue(failed.shouldRetryOnReturn)
        XCTAssertEqual(checking.notices.homeStatus, "Unreachable")
        XCTAssertEqual(checking.tmux.sessionNames, ["api"])
        XCTAssertEqual(checking.mappingRefreshed { $0.cancellingRefresh() }, failed)
        XCTAssertEqual(ServerSessionList.homeSummary(
            saved: [], found: [found("api")], connected: 0, discovery: checking
        ), "1 session")

        var recovered = checking
        recovered.herdrCore = listed.herdr
        XCTAssertNil(recovered.notices.homeStatus)
        recovered.herdrCore = .idle.failingRefresh(problem: .notFound)
        XCTAssertNil(recovered.notices.homeStatus)
        XCTAssertEqual(recovered.notices.backendProblems, [.herdrCore: .notFound])
    }

    func testReturnRetriesRefusedListsEvenIfCoreAnsweredFirst() {
        var failed = ServerSessionDiscovery.idle.mappingRefreshed { $0.failingRefresh(checkFailure: .failed) }
        failed.herdrCore = .idle.failingRefresh(checkFailure: .failed)
        XCTAssertEqual(failed.notices.homeStatus, "Connection Failed")
        XCTAssertTrue(failed.shouldRetryOnReturn)

        let listed = discovery(tmux: ["fresh-tmux"], herdr: ["fresh-tui"])
        for core in [listed.herdr, .idle.failingRefresh(problem: .failed("the core is stopping"))] {
            failed.herdrCore = core
            XCTAssertNil(failed.notices.failure)
            XCTAssertTrue(failed.shouldRetryOnReturn)
            var recovered = listed
            recovered.herdrCore = core
            XCTAssertFalse(recovered.shouldRetryOnReturn)
        }
    }

    func testSignInAndSettingsNeedAnEditInsteadOfAnAutomaticRetry() {
        for reason in [ServerCheckFailure.signIn, .settings] {
            let failed = ServerSessionDiscovery.idle.mappingRefreshed { $0.failingRefresh(checkFailure: reason) }
            XCTAssertFalse(failed.shouldRetryOnReturn)
            XCTAssertEqual(failed.notices.failure?.requiresEdit, true)
            XCTAssertEqual(failed.notices.homeStatus, reason == .signIn ? "Sign-In Required" : "Check Settings")
        }
    }

    func testEachBackendHasOneRetryWithoutItsDiagnostics() {
        let loaded = discovery(tmux: ["api"], herdr: ["deploy"])
        let names: [(SessionBackend, String)] = [(.tmux, "tmux"), (.herdr, "Herdr TUI"), (.herdrCore, "Herdr Core")]
        for (backend, name) in names {
            var partial = loaded
            partial.herdrCore = loaded.herdr
            partial[backend] = partial[backend].failingRefresh(problem: .failed("raw stderr"))
            XCTAssertEqual(partial.listNotice(serverName: "Mini", saved: [], hasRows: true),
                           SessionListNotice("Couldn’t load \(name) sessions."))
            XCTAssertEqual(partial.tmux.sessionNames, ["api"])
            XCTAssertEqual(partial.herdr.sessionNames, ["deploy"])
        }
    }

    func testCombinedFailureAndRecoveryUseOneSessionsHeader() {
        let listed = discovery(tmux: ["api"], herdr: [])
        let failure = SessionDiscoveryState.idle.failingRefresh(problem: .failed("broken"))
        var mixed = ServerSessionDiscovery(tmux: listed.tmux, herdr: failure, herdrCore: failure)
        XCTAssertEqual(mixed.listNotice(serverName: "Mini", saved: [], hasRows: true),
                       SessionListNotice("Some sessions couldn’t be loaded."))
        mixed.tmux = mixed.tmux.startingRefresh()
        XCTAssertNil(mixed.listNotice(serverName: "Mini", saved: [], hasRows: true))
        mixed.tmux = failure
        XCTAssertEqual(mixed.listNotice(serverName: "Mini", saved: [], hasRows: false),
                       SessionListNotice("Couldn’t load sessions."))
        mixed = listed
        XCTAssertNil(mixed.listNotice(serverName: "Mini", saved: [], hasRows: true))
    }

    func testOptionalProgramsAreQuietAndPathProblemsOfferSettings() {
        var listed = discovery(tmux: ["api"], herdr: [])
        let missing = SessionDiscoveryState.idle.failingRefresh(problem: .notFound)
        listed.herdrCore = missing
        listed.herdr = missing
        XCTAssertNil(listed.listNotice(serverName: "Mini", saved: [], hasRows: true))
        let savedTUI = saved("deploy", .herdr, openedAgo: 60)
        XCTAssertEqual(listed.listNotice(serverName: "Mini", saved: [savedTUI], hasRows: true)?.action, .setPaths)
        listed.herdr = .idle.failingRefresh(problem: .notAtPath("/opt/herdr"))
        XCTAssertEqual(listed.listNotice(serverName: "Mini", saved: [], hasRows: true)?.action, .setPaths)
        listed.tmux = missing
        XCTAssertEqual(listed.listNotice(serverName: "Mini", saved: [], hasRows: false)?.action, .setPaths)
    }

    func testConnectionAndSignInTakePrecedenceOverBackendMessages() {
        var failed = ServerSessionDiscovery.idle.mappingRefreshed { $0.failingRefresh() }
        XCTAssertEqual(failed.listNotice(serverName: "Mini", saved: [], hasRows: false),
                       SessionListNotice("Couldn’t connect to Mini."))
        failed.herdrCore = .idle.failingRefresh(checkFailure: .signIn)
        XCTAssertNil(failed.listNotice(serverName: "Mini", saved: [], hasRows: true))
    }

    /// A chosen kind keeps its own sessions alone, in their order.
    func testAKindKeepsItsSessionsAlone() {
        let list = ServerSessionList(
            saved: [saved("notes", .herdr, openedAgo: 60), saved("api", openedAgo: 120)],
            found: [found("build"), found("default", .herdr), found("deploy")],
            kind: .herdr,
            query: ""
        )

        XCTAssertEqual(list.kinds, [.tmux, .herdr])
        XCTAssertEqual(list.kind, .herdr)
        XCTAssertEqual(list.rows.map(\.name), ["notes", "default"])
        XCTAssertFalse(list.findsNothing)
    }

    /// The filter offers the kinds the computer has, in discovery's order, and none while they're all of one kind: a
    /// kind chosen then, or one the computer no longer has, narrows nothing.
    func testTheFilterOffersOnlyTheComputersKindsAndNoneForOneKind() {
        let three = ServerSessionList(
            saved: [saved("space", .herdrCore, openedAgo: 60)],
            found: [found("default", .herdr), found("build")],
            kind: nil,
            query: ""
        )
        XCTAssertEqual(three.kinds, [.tmux, .herdr, .herdrCore])

        let oneKind = ServerSessionList(
            saved: [saved("api", openedAgo: 60)],
            found: [found("build"), found("deploy")],
            kind: .tmux,
            query: ""
        )
        XCTAssertEqual(oneKind.kinds, [])
        XCTAssertNil(oneKind.kind)
        XCTAssertEqual(oneKind.rows.map(\.name), ["api", "build", "deploy"])

        let kindGone = ServerSessionList(
            saved: [saved("api", openedAgo: 60)],
            found: [found("default", .herdr)],
            kind: .herdrCore,
            query: ""
        )
        XCTAssertNil(kindGone.kind)
        XCTAssertEqual(kindGone.rows.map(\.name), ["api", "default"])
    }

    /// Search matches names alone, in any case, without the spaces around what is typed: "t" doesn't bring in every
    /// tmux and TUI session by its kind's word.
    func testSearchMatchesNamesOnly() {
        let list = ServerSessionList(
            saved: [saved("api", openedAgo: 60)],
            found: [found("Notes", .herdr), found("build")],
            kind: nil,
            query: " t "
        )

        XCTAssertEqual(list.query, "t")
        XCTAssertEqual(list.rows.map(\.name), ["Notes"])
    }

    /// Every word typed has to be in the name, in any order, as the system's searches match: "core integ" and
    /// "integ core" both find herdr-core-integ, a word the name lacks finds nothing, and case and accents don't count.
    func testSearchNeedsEveryWordInAnyOrderIgnoringCaseAndAccents() {
        let sessions = (
            saved: [saved("herdr-core-integ", .herdrCore, openedAgo: 60)],
            found: [found("core-api"), found("Café-notes", .herdr), found("integration")]
        )
        func names(_ query: String) -> [String] {
            ServerSessionList(saved: sessions.saved, found: sessions.found, kind: nil, query: query).rows.map(\.name)
        }

        XCTAssertEqual(names("core integ"), ["herdr-core-integ"])
        XCTAssertEqual(names("integ core"), ["herdr-core-integ"])
        XCTAssertEqual(names("  integ   core "), ["herdr-core-integ"])
        XCTAssertEqual(names("CORE"), ["herdr-core-integ", "core-api"])
        XCTAssertEqual(names("cafe NOTES"), ["Café-notes"])
        XCTAssertEqual(names("core integ zzz"), [])
        XCTAssertEqual(names("integ"), ["herdr-core-integ", "integration"])
    }

    /// Under a kind, the search is of that kind's sessions alone: a name only another kind has finds nothing.
    func testASearchUnderAKindIsOfThatKindAlone() {
        let sessions = (
            saved: [saved("deploy", openedAgo: 60)],
            found: [found("api-server"), found("default", .herdr), found("docs", .herdrCore)]
        )

        let typed = ServerSessionList(saved: sessions.saved, found: sessions.found, kind: .tmux, query: "de")
        XCTAssertEqual(typed.rows.map(\.name), ["deploy"])
        XCTAssertFalse(typed.findsNothing)

        let onlyElsewhere = ServerSessionList(saved: sessions.saved, found: sessions.found, kind: .herdrCore, query: "api")
        XCTAssertEqual(onlyElsewhere.rows, [])
        XCTAssertTrue(onlyElsewhere.findsNothing, "api-server is a tmux session")

        let nowhere = ServerSessionList(saved: sessions.saved, found: sessions.found, kind: .herdrCore, query: "zzz")
        XCTAssertEqual(nowhere.rows, [])
        XCTAssertTrue(nowhere.findsNothing)

        let nothingTyped = ServerSessionList(saved: [], found: [], kind: nil, query: "")
        XCTAssertFalse(nothingTyped.findsNothing, "an empty computer isn't a search that found nothing")
    }

    private func saved(_ name: String, _ backend: SessionBackend = .tmux, openedAgo seconds: TimeInterval) -> SavedWorkspace {
        SavedWorkspace(
            serverID: server.id,
            backend: backend,
            sessionName: name,
            core: backend == .herdrCore ? HerdrCoreSessionID(core: "c0re", place: .space(name)) : nil,
            lastOpenedAt: now.addingTimeInterval(-seconds)
        )
    }

    private func found(_ name: String, _ backend: SessionBackend = .tmux) -> AvailableSessionSwitcherItem {
        let locator = backend == .herdrCore
            ? SessionLocator(core: HerdrCoreSessionID(core: "c0re", place: .space(name)))
            : SessionLocator(backend: backend, name: name)
        return AvailableSessionSwitcherItem(
            id: RemoteSessionIdentity(serverID: server.id, locator: locator),
            name: name,
            serverName: server.displayName,
            isRunning: true
        )
    }

    private func discovery(tmux: [String], herdr: [String]) -> ServerSessionDiscovery {
        func listed(_ names: [String], at path: String) -> SessionDiscoveryState {
            SessionDiscoveryState.idle.finishingRefresh(with: SessionListing(
                executablePath: path,
                sessions: names.map { DiscoveredSession(name: $0, isRunning: true) }
            ))
        }
        return ServerSessionDiscovery(tmux: listed(tmux, at: "/usr/bin/tmux"), herdr: listed(herdr, at: "/usr/local/bin/herdr"))
    }

    private func connected(_ workspace: SavedWorkspace) -> ActiveTerminalSession {
        ActiveTerminalSession(
            target: SessionTarget(
                server: server,
                workspace: workspace,
                sshAuth: .password(
                    username: server.username,
                    password: "test-password",
                    identityID: server.identityID,
                    displayLabel: server.displayName
                )
            ),
            runtimeState: .connected
        )
    }
}
