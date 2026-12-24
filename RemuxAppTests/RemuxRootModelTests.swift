import Citadel
import CryptoKit
import GhosttyKit
import Combine
import NIOConcurrencyHelpers
import NIOCore
import SwiftUI
import UIKit
import XCTest
@testable import Remux

extension SavedServer {
    init(
        id: UUID = UUID(),
        identityID: SSHIdentity.ID = UUID(),
        displayName: String,
        host: String,
        port: Int = 22,
        username: String
    ) {
        self.init(
            id: id,
            displayName: displayName,
            host: host,
            port: port,
            username: username,
            identityID: identityID
        )
    }
}

@MainActor
final class RemuxRootModelTests: XCTestCase {
    func testRapidServerMovesAndLibraryReloadKeepLatestOrder() async throws {
        let servers = ["Alpha", "Beta", "Gamma"].map {
            SavedServer(displayName: $0, host: "server.example.test", username: "demo")
        }
        let harness = makeHarness(servers: servers)
        await harness.model.load()
        let firstOrder = [servers[1].id, servers[0].id, servers[2].id]
        let lastOrder = [servers[2].id, servers[1].id, servers[0].id]
        let started = expectation(description: "first save started")
        let saved = expectation(description: "latest order saved")
        let gate = AsyncStream<Void>.makeStream()
        await harness.profileRepository.observeServerOrderSaves(before: { ids in
            if ids == firstOrder {
                started.fulfill()
                for await _ in gate.stream { break }
            }
        }, after: { ids in
            if ids == lastOrder { saved.fulfill() }
        })
        harness.model.moveServers(from: IndexSet(integer: 1), to: 0)
        await fulfillment(of: [started], timeout: 5)
        harness.model.moveServers(from: IndexSet(integer: 2), to: 0)
        await harness.model.showLibrary()
        XCTAssertEqual(harness.model.library.servers.map(\.id), lastOrder)
        gate.continuation.yield(())
        gate.continuation.finish()
        await fulfillment(of: [saved], timeout: 5)
        let snapshot = try await harness.profileRepository.loadSnapshot()
        XCTAssertEqual(snapshot.servers.map(\.id), lastOrder)
        XCTAssertEqual(harness.model.library.servers.map(\.id), lastOrder)
    }

    func testFailedServerOrderSaveKeepsArrangementAndCanRetry() async throws {
        let servers = ["Alpha", "Beta"].map {
            SavedServer(displayName: $0, host: "server.example.test", username: "demo")
        }
        let harness = makeHarness(servers: servers)
        await harness.model.load()
        let failed = expectation(description: "save failure presented")
        let observation = harness.model.$serverOrderSaveFailed.filter { $0 }.sink { _ in failed.fulfill() }
        defer { observation.cancel() }
        await harness.profileRepository.observeServerOrderSaves(before: { _ in
            throw CocoaError(.fileWriteNoPermission)
        }, after: { _ in })
        harness.model.moveServers(from: IndexSet(integer: 1), to: 0)
        await fulfillment(of: [failed], timeout: 5)
        await harness.model.showLibrary()
        XCTAssertEqual(harness.model.library.servers, servers.reversed())
        let unchanged = try await harness.profileRepository.loadSnapshot()
        XCTAssertEqual(unchanged.servers, servers)
        let saved = expectation(description: "retry saved")
        await harness.profileRepository.observeServerOrderSaves(before: { _ in }, after: { _ in saved.fulfill() })
        harness.model.retryServerOrderSave()
        await fulfillment(of: [saved], timeout: 5)
        let restored = try await harness.profileRepository.loadSnapshot()
        XCTAssertEqual(restored.servers, servers.reversed())
        XCTAssertFalse(harness.model.serverOrderSaveFailed)
    }

    func testAppLifecycleProjectionMapsScenePhases() {
        XCTAssertEqual(RemuxAppLifecycleProjection(scenePhase: .active).appLifecyclePhase, .active)
        XCTAssertEqual(RemuxAppLifecycleProjection(scenePhase: .inactive).appLifecyclePhase, .inactive)
        XCTAssertEqual(RemuxAppLifecycleProjection(scenePhase: .background).appLifecyclePhase, .background)
    }

    func testLaunchDiscoveryDoesNotPersistAvailableSessionsAndConnectsDiscoveredSession() async throws {
        let pair = makePasswordBackedServer()
        let existing = SavedWorkspace(
            serverID: pair.server.id,
            sessionName: "main",
            lastOpenedAt: Date(timeIntervalSince1970: 100)
        )
        let stale = SavedWorkspace(serverID: pair.server.id, sessionName: "stale")
        let discoverer = RecordingTmuxSessionDiscoverer(results: [.success(["main", "ops", "ops"])])
        let harness = makeHarness(
            servers: [pair.server],
            workspaces: [existing, stale],
            identities: [pair.identity],
            tmuxSessionDiscoverer: { target, _, _ in
                try await discoverer.discover(target)
            }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()

        let didLoadSessions = await waitUntil {
            harness.model.sessionDiscovery(for: pair.server.id).tmux
                == SessionDiscoveryState.idle.finishingRefresh(with: tmuxListing(["main", "ops"]))
        }
        XCTAssertTrue(didLoadSessions)

        XCTAssertEqual(harness.model.library.workspace(id: existing.id), existing)
        XCTAssertEqual(harness.model.library.workspace(id: stale.id), stale)
        XCTAssertNil(harness.model.library.workspaces.first { $0.sessionName == "ops" })
        XCTAssertFalse(
            SessionReconciliation.includesSavedWorkspace(
                stale,
                discoveries: harness.model.sessionDiscoveries
            )
        )
        let discoveredServerIDs = await discoverer.targets().map(\.server.id)
        XCTAssertEqual(discoveredServerIDs, [pair.server.id])

        await harness.model.connectToDiscoveredSession(SessionLocator(backend: .tmux, name: "ops"), on: pair.server.id)
        let opened = try XCTUnwrap(harness.model.activeSessions.first)
        XCTAssertEqual(opened.target.workspace.sessionName, "ops")
        XCTAssertNotNil(harness.model.library.workspace(id: opened.id))
    }

    func testDiscoveredTmuxSessionDoesNotOpenSameNamedHerdrWorkspace() async throws {
        let pair = makePasswordBackedServer()
        let herdrOps = SavedWorkspace(serverID: pair.server.id, backend: .herdr, sessionName: "ops")
        let discoverer = RecordingTmuxSessionDiscoverer(
            results: [.success(["ops"]), .success(["ops"]), .success(["ops"])]
        )
        let harness = makeHarness(
            servers: [pair.server],
            workspaces: [herdrOps],
            identities: [pair.identity],
            tmuxSessionDiscoverer: { target, _, _ in
                try await discoverer.discover(target)
            }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()
        let didLoadSessions = await waitUntil {
            harness.model.sessionDiscovery(for: pair.server.id).tmux.phase == .loaded
        }
        XCTAssertTrue(didLoadSessions)

        await harness.model.connectToDiscoveredSession(SessionLocator(backend: .tmux, name: "ops"), on: pair.server.id)

        let opened = try XCTUnwrap(harness.model.activeSessions.first)
        XCTAssertNotEqual(opened.id, herdrOps.id)
        XCTAssertEqual(opened.target.locator, SessionLocator(backend: .tmux, name: "ops"))
        XCTAssertEqual(harness.model.library.workspace(id: herdrOps.id), herdrOps)
    }

    func testLaunchDiscoveryStartsForEverySavedServer() async throws {
        let first = makePasswordBackedServer()
        let second = makePasswordBackedServer()
        let discoverer = RecordingTmuxSessionDiscoverer(
            results: [
                .success(["first"]),
                .success(["second"]),
            ]
        )
        let harness = makeHarness(
            servers: [first.server, second.server],
            identities: [first.identity, second.identity],
            tmuxSessionDiscoverer: { target, _, _ in
                try await discoverer.discover(target)
            }
        )
        try await harness.credentialHelper.savePassword("first-secret", for: first.server.id)
        try await harness.credentialHelper.savePassword("second-secret", for: second.server.id)

        await harness.model.load()

        let didDiscoverBoth = await waitUntil {
            harness.model.sessionDiscovery(for: first.server.id).tmux.phase == .loaded
                && harness.model.sessionDiscovery(for: second.server.id).tmux.phase == .loaded
        }
        XCTAssertTrue(didDiscoverBoth)
        let discoveredServerIDs = Set(await discoverer.targets().map(\.server.id))
        XCTAssertEqual(discoveredServerIDs, [first.server.id, second.server.id])
    }

    func testDiscoveryHostKeyChallengeCanBeTrustedAndRetried() async throws {
        let pair = makePasswordBackedServer()
        let challenge = makeHostKeyChallenge(
            serverID: pair.server.id,
            host: pair.server.host
        )
        let discoverer = RecordingTmuxSessionDiscoverer(
            results: [
                .failure(TrustedHostStoreError.hostKeyTrustRequired(challenge)),
                .success(["main", "ops"]),
            ]
        )
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity],
            tmuxSessionDiscoverer: { target, _, _ in
                try await discoverer.discover(target)
            }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)

        await harness.model.load()

        let didRequireTrust = await waitUntil {
            harness.model.sessionDiscovery(for: pair.server.id).tmux.hostKeyChallenge
                == challenge
        }
        XCTAssertTrue(didRequireTrust)

        harness.model.trustSessionDiscoveryHostKey(challenge)

        let didRetry = await waitUntil {
            harness.model.sessionDiscovery(for: pair.server.id).tmux
                == SessionDiscoveryState.idle.finishingRefresh(with: tmuxListing(["main", "ops"]))
        }
        XCTAssertTrue(didRetry)
        let discoveryCount = await discoverer.targets().count
        XCTAssertEqual(discoveryCount, 2)
    }

    /// A saved credential read while the device is locked waits for it to be unlocked: the list keeps the sessions
    /// it last found instead of saying the check failed.
    func testACredentialReadWhileLockedKeepsTheLastListing() async throws {
        let pair = makePasswordBackedServer()
        let discoverer = RecordingTmuxSessionDiscoverer(results: [.success(["main"])])
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity],
            tmuxSessionDiscoverer: { target, _, _ in
                try await discoverer.discover(target)
            }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()
        let didLoad = await waitUntil {
            harness.model.sessionDiscovery(for: pair.server.id).tmux.sessionNames == ["main"]
        }
        XCTAssertTrue(didLoad)

        await harness.credentialStore.failLoads(with: SecureEnclaveSSHError.unavailableWhileLocked)
        await harness.model.refreshSessionsAndWait(for: pair.server.id)

        let tmux = harness.model.sessionDiscovery(for: pair.server.id).tmux
        XCTAssertEqual(tmux.sessionNames, ["main"])
        XCTAssertNotEqual(tmux.phase, .failed)
    }

    func testDiscoveryRefreshRetainsLastSuccessfulSnapshotOnFailure() {
        let loaded = SessionDiscoveryState.idle.finishingRefresh(with: tmuxListing(["main"]))

        let loading = loaded.startingRefresh()
        var failed = loading.failingRefresh()

        XCTAssertEqual(loading.sessionNames, ["main"])
        XCTAssertEqual(failed.sessionNames, ["main"])
        XCTAssertEqual(failed.phase, .failed)
        failed.confirmExistingSession(named: "new")
        XCTAssertEqual(failed.sessionNames, ["main", "new"])
    }

    func testHerdrSessionsAreDiscoveredAlongsideTmux() async throws {
        let pair = makePasswordBackedServer()
        let herdrSessions = [
            DiscoveredSession(name: "default", isRunning: true),
            DiscoveredSession(name: "agents", isRunning: false),
        ]
        let harness = makeHarness(
            servers: [pair.server],
            workspaces: [],
            identities: [pair.identity],
            tmuxSessionDiscoverer: { _, _, _ in ["main"] },
            herdrSessionDiscoverer: { _, _, _ in herdrSessions }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()

        let didLoad = await waitUntil {
            let discovery = harness.model.sessionDiscovery(for: pair.server.id)
            return discovery.tmux.phase == .loaded && discovery.herdr.phase == .loaded
        }
        XCTAssertTrue(didLoad)
        let discovery = harness.model.sessionDiscovery(for: pair.server.id)
        XCTAssertEqual(discovery.tmux.sessions, running(["main"]))
        XCTAssertEqual(discovery.herdr.sessions, herdrSessions)
        XCTAssertEqual(harness.model.discoveryNotices(for: pair.server.id), .none)
    }

    /// A refresh lists the core's spaces through its link, each by core's id and the space's, names repeating, and
    /// lets the link go once listed; the list stays, so the server isn't refreshed again for an unlisted backend.
    func testARefreshListsHerdrCoreSpacesAndLetsTheLinkGo() async throws {
        let pair = makePasswordBackedServer()
        let transports = HerdrCoreTransports()
        let layout = #"{"spaces":[{"id":"s1","name":"work","tabs":[]},{"id":"s2","name":"work","tabs":[]}]}"#
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity],
            herdrCoreBridgeOpener: { _, _, _ in
                let transport = try await Self.herdrCore(layout: layout)
                await transports.append(transport)
                return transport
            }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()
        await harness.model.refreshSessionsAndWait(for: pair.server.id)

        let discovery = harness.model.sessionDiscovery(for: pair.server.id)
        XCTAssertEqual(discovery.herdrCore.phase, .loaded)
        XCTAssertEqual(discovery.herdrCore.sessions.map(\.name), ["work", "work"])
        XCTAssertEqual(discovery.herdrCore.sessions.compactMap(\.core?.place), [.space("s1"), .space("s2")])
        XCTAssertFalse(discovery.hasIdleBackend)
        var closed = false
        for _ in 0..<200 where !closed {
            closed = await transports.allClosed()
            if !closed { try await Task.sleep(for: .milliseconds(10)) }
        }
        XCTAssertTrue(closed, "no link is left open")

        let projection = SessionSwitcherProjection(
            snapshot: harness.model.library,
            activeSessions: [],
            discoveries: harness.model.sessionDiscoveries,
            selectedSessionID: nil
        )
        let spaces = projection.availableSessions(on: pair.server.id)
        XCTAssertEqual(spaces.map(\.name), ["work", "work"])
        XCTAssertEqual(spaces.map(\.unavailableReason), [nil, nil])
    }

    /// Opening a Herdr core space puts its session on screen, on a Herdr core runtime that uses the server's link.
    func testAHerdrCoreSpaceOpensOnTheServersLink() async throws {
        let pair = makePasswordBackedServer()
        let transports = HerdrCoreTransports()
        let layout = #"{"spaces":[{"id":"s1","name":"work","tabs":[]}]}"#
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity],
            herdrCoreBridgeOpener: { _, _, _ in
                let transport = try await Self.herdrCore(layout: layout)
                await transports.append(transport)
                return transport
            }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()
        await harness.model.refreshSessionsAndWait(for: pair.server.id)
        let locator = try XCTUnwrap(harness.model.sessionDiscovery(for: pair.server.id).herdrCore.sessions.first)
            .locator(on: .herdrCore)
        await harness.model.connectToDiscoveredSession(locator, on: pair.server.id)

        let session = try XCTUnwrap(harness.model.activeSessions.first)
        XCTAssertEqual(harness.model.state, .terminal(session.id))
        XCTAssertEqual(session.target.workspace.core, locator.core)
        XCTAssertEqual(session.target.workspace.sessionName, "work", "the space's name as listed")
        XCTAssertEqual(harness.model.library.workspace(id: session.id)?.sessionName, "work")
        guard case .herdrCore = harness.model.terminalRuntime(for: session) else {
            return XCTFail("a Herdr core session runs on a Herdr core runtime")
        }
        var opened = false
        for _ in 0..<200 where !opened {
            opened = await transports.count == 2
            if !opened { try await Task.sleep(for: .milliseconds(10)) }
        }
        XCTAssertTrue(opened, "the session opens the server's link again, once the refresh let it go")
    }

    /// Taken to a core agent of a space open behind Home, by its banner or its row, the space comes on screen in front
    /// of whatever it showed over its terminal: each time is a new reveal of that session.
    func testOpeningACoreAgentPutsItsSessionInFrontOfWhatCoveredIt() async throws {
        let pair = makePasswordBackedServer()
        let layout = #"{"spaces":[{"id":"s1","name":"work","tabs":[]}]}"#
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity],
            herdrCoreBridgeOpener: { _, _, _ in
                try await Self.herdrCore(layout: layout, terminals: [
                    HerdrCoreComputerAgentsTests.record("t1", word: "blocked", space: "s1"),
                ])
            }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()
        await harness.model.refreshSessionsAndWait(for: pair.server.id)
        let locator = try XCTUnwrap(harness.model.sessionDiscovery(for: pair.server.id).herdrCore.sessions.first)
            .locator(on: .herdrCore)
        await harness.model.connectToDiscoveredSession(locator, on: pair.server.id)
        let session = try XCTUnwrap(harness.model.activeSessions.first)
        let listed = await waitUntil { harness.model.herdrCoreAgents.computers[pair.server.id]?.agents["t1"] != nil }
        XCTAssertTrue(listed, "the agent wasn't listed")
        XCTAssertNil(harness.model.terminalReveal)
        await harness.model.showLibrary()

        harness.model.openHerdrCoreAgent("t1", on: pair.server.id)
        XCTAssertEqual(harness.model.state, .terminal(session.id))
        let first = try XCTUnwrap(harness.model.terminalReveal)
        XCTAssertEqual(first.session, session.id)
        harness.model.openHerdrCoreAgent("t1", on: pair.server.id)
        XCTAssertEqual(harness.model.terminalReveal?.session, session.id)
        XCTAssertNotEqual(harness.model.terminalReveal, first, "a new one")
    }

    /// The computer's page holds its core link and puts dots on its rows, and Home, the Sessions sheet's dots and the
    /// terminal's Home button show none of its agents; a core session of it open, they show them all, a space not
    /// open too; disconnected, they go while the page keeps its dots.
    func testHomeShowsACoreComputersAgentsOnlyWhileOneOfItsSessionsIsOpen() async throws {
        let pair = makePasswordBackedServer()
        let layout = #"{"spaces":[{"id":"s1","name":"work","tabs":[]},{"id":"s2","name":"web","tabs":[]}]}"#
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity],
            herdrCoreBridgeOpener: { _, _, _ in
                try await Self.herdrCore(layout: layout, terminals: [
                    HerdrCoreComputerAgentsTests.record("t1", word: "blocked", space: "s1"),
                    HerdrCoreComputerAgentsTests.record("t2", word: "working", space: "s2"),
                ])
            }
        )
        let model = harness.model
        let serverID = pair.server.id
        try await harness.credentialHelper.savePassword("secret", for: serverID)
        await model.load()
        await model.refreshSessionsAndWait(for: serverID)
        let page = Task { await model.holdHerdrCore(on: serverID) }
        addTeardownBlock { page.cancel() }
        let listed = await waitUntil { model.herdrCoreAgents.computers[serverID]?.agents["t2"] != nil }
        XCTAssertTrue(listed, "the page's link didn't list the agents")
        let spaces = model.sessionDiscovery(for: serverID).herdrCore.sessions
        let work = try XCTUnwrap(spaces.first { $0.name == "work" }).locator(on: .herdrCore)
        let web = try XCTUnwrap(spaces.first { $0.name == "web" }).locator(on: .herdrCore)
        let pageDot = { model.herdrCoreAgents.dot(of: work.core, on: serverID)?.status }
        let sheetDot = { model.herdrCoreAgentDot(of: RemoteSessionIdentity(serverID: serverID, locator: web))?.status }
        XCTAssertEqual(pageDot(), .blocked)
        XCTAssertEqual(model.herdrCoreAgents.computers(openIn: model.activeSessions), [:], "Home")
        XCTAssertNil(sheetDot(), "the Sessions sheet")
        XCTAssertNil(model.waitingAgentStatus, "the Home button")

        await model.connectToDiscoveredSession(work, on: serverID)
        let session = try XCTUnwrap(model.activeSessions.first)
        let shown = model.herdrCoreAgents.computers(openIn: model.activeSessions)
        XCTAssertEqual(shown[serverID]?.agents.agents.map(\.address), ["t1", "t2"])
        XCTAssertEqual(sheetDot(), .working, "a space not open")
        XCTAssertEqual(model.herdrCoreAgentDot(ofSession: session.id)?.status, .blocked, "the sheet's row of the session")

        model.disconnectActiveSession(session.id)
        XCTAssertEqual(model.herdrCoreAgents.computers(openIn: model.activeSessions), [:], "Home")
        XCTAssertNil(sheetDot(), "the Sessions sheet")
        XCTAssertNotNil(model.library.workspace(id: session.id), "a recent session")
        XCTAssertNil(model.herdrCoreAgentDot(ofSession: session.id), "the sheet's recent row")
        XCTAssertNil(model.waitingAgentStatus, "the Home button")
        XCTAssertEqual(pageDot(), .blocked, "the page's dot stays")
    }

    /// A core computer's agents are announced only while a core session of it is open, as they show: an agent blocked
    /// while only its page holds the link gets no banner or vibration, nor a late one once a session opens, and shows
    /// blocked in the lists; with a session open the next one is announced; and a banner waiting its turn when the
    /// session closes, the page still showing, goes unshown.
    func testACoreComputersAlertsShowOnlyWhileOneOfItsSessionsIsOpen() async throws {
        let pair = makePasswordBackedServer()
        let layout = #"{"spaces":[{"id":"s1","name":"work","tabs":[]},{"id":"s2","name":"web","tabs":[]}]}"#
        let transports = HerdrCoreTransports()
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity],
            herdrCoreBridgeOpener: { _, _, _ in
                let core = try await Self.herdrCore(layout: layout, terminals: [
                    HerdrCoreComputerAgentsTests.record("t1", word: "working", space: "s1"),
                    HerdrCoreComputerAgentsTests.record("t2", word: "working", space: "s2"),
                    HerdrCoreComputerAgentsTests.record("t3", word: "working", space: "s2"),
                    HerdrCoreComputerAgentsTests.record("t4", word: "working", space: "s2"),
                ])
                await transports.append(core)
                return core
            }
        )
        let model = harness.model
        let serverID = pair.server.id
        let recorder = VibrationRecorder()
        model.herdrNotifications.vibrate = { recorder.alerts.append($0) }
        try await harness.credentialHelper.savePassword("secret", for: serverID)
        await model.load()
        await model.refreshSessionsAndWait(for: serverID)
        let page = Task { await model.holdHerdrCore(on: serverID) }
        addTeardownBlock { page.cancel() }
        let listed = await waitUntil { model.herdrCoreAgents.computers[serverID]?.agents["t4"] != nil }
        XCTAssertTrue(listed, "the page's link didn't list the agents")
        let last = await transports.last
        let core = try XCTUnwrap(last)
        func blocked(_ terminal: String, seq: UInt64) async -> Bool {
            let event = CoreTest.event(seq, terminal: terminal, data: #"{"status":{"app":"claude-code","state":"blocked"}}"#)
            await core.serve(CoreTest.frame(3, event))
            return await waitUntil(timeout: 3) {
                model.herdrCoreAgents.computers[serverID]?.agents[terminal]?.state.status == .blocked
            }
        }

        let pageOnly = await blocked("t2", seq: 6)
        XCTAssertTrue(pageOnly, "the page's link didn't hear t2")
        XCTAssertNil(model.herdrNotifications.banner, "announced with only the page holding the link")
        let work = try XCTUnwrap(model.sessionDiscovery(for: serverID).herdrCore.sessions.first { $0.name == "work" })
            .locator(on: .herdrCore)
        await model.connectToDiscoveredSession(work, on: serverID)
        let session = try XCTUnwrap(model.activeSessions.first)
        let late = await waitUntil(timeout: 1.5) { model.herdrNotifications.banner != nil }
        XCTAssertFalse(late, "a late banner once the session opened")
        XCTAssertEqual(recorder.alerts, [])
        XCTAssertEqual(model.herdrCoreAgents.computer(serverID, openIn: model.activeSessions)?.agents["t2"]?.state.status, .blocked)

        let open = await blocked("t3", seq: 7)
        XCTAssertTrue(open)
        let shown = await waitUntil(timeout: 3) { model.herdrNotifications.banner?.notification.paneID == "t3" }
        XCTAssertTrue(shown, "no banner with a session open")
        let banner = try XCTUnwrap(model.herdrNotifications.banner)
        XCTAssertEqual(recorder.alerts, [try XCTUnwrap(banner.alert)])

        let behind = await blocked("t4", seq: 8)
        XCTAssertTrue(behind)
        model.disconnectActiveSession(session.id)
        model.herdrNotifications.dismiss(banner.id)
        XCTAssertNil(model.herdrNotifications.banner, "t4's banner showed with no session open")
        XCTAssertEqual(recorder.alerts.count, 1)
    }

    /// A Herdr core session whose connection dropped, on a server that can't be reached yet, waits longer between
    /// tries; the network becoming usable again tries at once.
    func testANetworkThatComesBackTriesAWaitingHerdrCoreLinkAtOnce() async throws {
        let pair = makePasswordBackedServer()
        let transports = HerdrCoreTransports()
        let openings = NIOLockedValueBox(0)
        let layout = #"{"spaces":[{"id":"s1","name":"work","tabs":[]}]}"#
        let networkPath = TestNetworkPath()
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity],
            networkPath: networkPath,
            herdrCoreBridgeOpener: { _, _, _ in
                let opening = openings.withLockedValue { $0 += 1; return $0 }
                // The refresh's link and the session's; after them the server can't be reached.
                guard opening <= 2 else { throw RemuxSSHConnectError.unreachable(underlying: POSIXError(.EHOSTUNREACH)) }
                let transport = try await Self.herdrCore(layout: layout)
                await transports.append(transport)
                return transport
            }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()
        await harness.model.refreshSessionsAndWait(for: pair.server.id)
        let locator = try XCTUnwrap(harness.model.sessionDiscovery(for: pair.server.id).herdrCore.sessions.first)
            .locator(on: .herdrCore)
        await harness.model.connectToDiscoveredSession(locator, on: pair.server.id)
        var opened = false
        for _ in 0..<200 where !opened {
            opened = await transports.count == 2
            if !opened { try await Task.sleep(for: .milliseconds(10)) }
        }
        XCTAssertTrue(opened)

        await transports.last?.finishServing()
        // Tries 250 ms, 500 ms and 1 s apart fail; the next waits 2 s.
        let waiting = await waitUntil(timeout: 5) { openings.withLockedValue { $0 } == 5 }
        XCTAssertTrue(waiting, "openings: \(openings.withLockedValue { $0 })")
        try await Task.sleep(for: .milliseconds(100))
        let start = ContinuousClock.now
        networkPath.becomeUsable()
        let tried = await waitUntil(timeout: 5) { openings.withLockedValue { $0 } == 6 }
        XCTAssertTrue(tried)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1), "the try waited out its time")
    }

    /// A space the person closed leaves as Disconnect takes it and leaves the library, so whatever core lists under its
    /// id afterwards isn't the session closed; a terminal in no space leaves the screen but keeps its entry, since its
    /// close lands before core has answered its kill.
    func testAClosedSpaceLeavesTheLibraryAndAClosedTerminalKeepsItsEntry() async throws {
        let pair = makePasswordBackedServer()
        let layout = #"{"spaces":[{"id":"s1","name":"work","tabs":[]}]}"#
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity],
            herdrCoreBridgeOpener: { _, _, _ in
                try await Self.herdrCore(layout: layout, terminals: [HerdrCoreTerminalsTests.record("t1", title: "vim")])
            }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()
        await harness.model.refreshSessionsAndWait(for: pair.server.id)
        let listed = harness.model.sessionDiscovery(for: pair.server.id).herdrCore.sessions
        for place in [HerdrCoreSessionID.Place.terminal("t1"), .space("s1")] {
            let locator = try XCTUnwrap(listed.first { $0.core?.place == place }).locator(on: .herdrCore)
            await harness.model.connectToDiscoveredSession(locator, on: pair.server.id)
        }
        let opened = harness.model.activeSessions
        let space = try XCTUnwrap(opened.first { $0.target.workspace.core?.place == .space("s1") }).id
        let terminal = try XCTUnwrap(opened.first { $0.target.workspace.core?.place == .terminal("t1") }).id
        XCTAssertEqual(harness.model.state, .terminal(space))

        harness.model.leaveClosedSession(terminal)
        XCTAssertEqual(harness.model.state, .terminal(space))
        harness.model.leaveClosedSession(space)
        XCTAssertEqual(harness.model.state, .library)
        XCTAssertTrue(harness.model.activeSessions.isEmpty)
        let forgotten = await waitUntil { harness.model.library.workspace(id: space) == nil }
        XCTAssertTrue(forgotten, "the closed space is still saved")
        XCTAssertNotNil(harness.model.library.workspace(id: terminal))
        let saved = try await harness.profileRepository.loadSnapshot()
        XCTAssertNil(saved.workspace(id: space))
        XCTAssertNotNil(saved.workspace(id: terminal))
    }

    /// A saved space takes the name core lists it by now, so Recent and Home show the one it has; a saved session that
    /// is one terminal keeps the name it was saved with, as the list names it by the terminal's title.
    func testSavedHerdrCoreSpacesTakeTheirListedNames() async throws {
        let pair = makePasswordBackedServer()
        let layout = #"{"spaces":[{"id":"s1","name":"home","tabs":[]}]}"#
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity],
            herdrCoreBridgeOpener: { _, _, _ in
                try await Self.herdrCore(layout: layout, terminals: [HerdrCoreTerminalsTests.record("t1", title: "vim")])
            }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()
        await harness.model.refreshSessionsAndWait(for: pair.server.id)
        let core = try XCTUnwrap(harness.model.sessionDiscovery(for: pair.server.id).herdrCore.sessions.first?.core?.core)
        let space = SavedWorkspace(
            serverID: pair.server.id, backend: .herdrCore, sessionName: "work",
            core: HerdrCoreSessionID(core: core, place: .space("s1"))
        )
        let terminal = SavedWorkspace(
            serverID: pair.server.id, backend: .herdrCore, sessionName: "shell",
            core: HerdrCoreSessionID(core: core, place: .terminal("t1"))
        )
        try await harness.profileRepository.saveWorkspace(space)
        try await harness.profileRepository.saveWorkspace(terminal)
        await harness.model.load()
        XCTAssertEqual(harness.model.library.workspace(id: space.id)?.sessionName, "work")

        await harness.model.refreshSessionsAndWait(for: pair.server.id)
        let followed = await waitUntil { harness.model.library.workspace(id: space.id)?.sessionName == "home" }
        XCTAssertTrue(followed)
        let saved = try await harness.profileRepository.loadSnapshot()
        XCTAssertEqual(saved.workspace(id: space.id)?.sessionName, "home")
        XCTAssertEqual(saved.workspace(id: terminal.id)?.sessionName, "shell")
        XCTAssertEqual(
            harness.model.sessionDiscovery(for: pair.server.id).herdrCore.sessions.first { $0.core?.place == .terminal("t1") }?.name,
            "vim",
            "listed by its title"
        )
    }

    /// A saved space core no longer lists opens to say it has ended, with nothing attached: its row can be tapped
    /// before the server's list is in, and a space's id never comes back.
    func testASavedSpaceThatIsGoneSaysItHasEnded() async throws {
        let pair = makePasswordBackedServer()
        let layout = #"{"spaces":[{"id":"s1","name":"work","tabs":[]}]}"#
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity],
            herdrCoreBridgeOpener: { _, _, _ in try await Self.herdrCore(layout: layout) }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()
        await harness.model.refreshSessionsAndWait(for: pair.server.id)
        let core = try XCTUnwrap(harness.model.sessionDiscovery(for: pair.server.id).herdrCore.sessions.first?.core?.core)
        await harness.model.connectToDiscoveredSession(
            SessionLocator(core: HerdrCoreSessionID(core: core, place: .space("gone"))),
            on: pair.server.id
        )

        let session = try XCTUnwrap(harness.model.activeSessions.first)
        guard case .herdrCore(let screen) = harness.model.terminalRuntime(for: session) else {
            return XCTFail("a Herdr core session runs on a Herdr core runtime")
        }
        for _ in 0..<200 where screen.failure == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(screen.failure?.kind, .sessionEnded)
        guard case .failed = screen.runtimePhase else { return XCTFail("phase \(screen.runtimePhase)") }
        XCTAssertFalse(screen.isAttached)
    }

    /// A server without herdr-core reads as not installed, as tmux and the Herdr TUI do: nothing of core's own on
    /// the server page, and one line once nothing is installed.
    func testAMissingHerdrCoreReadsAsNotInstalled() async throws {
        let pair = makePasswordBackedServer()
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity],
            tmuxSessionDiscoverer: { _, _, _ in throw RemoteProgramFailure.notFound },
            herdrSessionDiscoverer: { _, _, _ in throw RemoteProgramFailure.notFound },
            herdrCoreBridgeOpener: { _, _, _ in await Self.failingHerdrCore(.program(.notFound)) }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()
        await harness.model.refreshSessionsAndWait(for: pair.server.id)

        let notices = harness.model.discoveryNotices(for: pair.server.id)
        XCTAssertEqual(notices.backendProblems[.herdrCore], .notFound)
        XCTAssertTrue(notices.isNoBackendInstalled)
    }

    /// Discovery keeps the underlying diagnostics even when the list only shows a short explanation.
    func testAFailedHerdrCoreLinkSaysWhy() async throws {
        let pair = makePasswordBackedServer()
        let printed = #"{"error":{"hint":"stop it first","kind":"unavailable","message":"the core is stopping"}}"#
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity],
            tmuxSessionDiscoverer: { _, _, _ in ["main"] },
            herdrCoreBridgeOpener: { _, _, _ in await Self.failingHerdrCore(.program(.failed(printed))) }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()
        await harness.model.refreshSessionsAndWait(for: pair.server.id)

        let notices = harness.model.discoveryNotices(for: pair.server.id)
        XCTAssertEqual(notices.backendProblems[.herdrCore], .failed("the core is stopping\n\nstop it first"))
        XCTAssertFalse(notices.isNoBackendInstalled)
    }

    /// A missing Herdr is Herdr's own problem: the server is still checked, and its saved Herdr sessions stay.
    func testAMissingHerdrIsHerdrsProblemAlone() async throws {
        let pair = makePasswordBackedServer()
        let saved = SavedWorkspace(serverID: pair.server.id, backend: .herdr, sessionName: "default")
        let harness = makeHarness(
            servers: [pair.server],
            workspaces: [saved],
            identities: [pair.identity],
            tmuxSessionDiscoverer: { _, _, _ in ["main"] },
            herdrSessionDiscoverer: { _, _, _ in
                throw RemoteProgramFailure.notFound
            }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()

        let didFinish = await waitUntil {
            let discovery = harness.model.sessionDiscovery(for: pair.server.id)
            return discovery.tmux.phase == .loaded && discovery.herdr.phase == .failed
        }
        XCTAssertTrue(didFinish)
        XCTAssertEqual(
            harness.model.discoveryNotices(for: pair.server.id),
            ServerDiscoveryNotices(hostKey: nil, failure: nil, backendProblems: [.herdr: .notFound])
        )
        let discovery = harness.model.sessionDiscovery(for: pair.server.id)
        XCTAssertEqual(discovery.tmux.executablePath, Self.tmuxPath)
        XCTAssertNil(discovery.herdr.executablePath)
        // A failed Herdr discovery hides none of its saved sessions.
        XCTAssertTrue(
            SessionReconciliation.includesSavedWorkspace(saved, discoveries: harness.model.sessionDiscoveries)
        )
    }

    /// With a path set in Edit Server, nothing that can run there is that path's problem, not a missing tmux.
    func testNothingAtThePathSetIsThatPathsProblem() async throws {
        let pair = makePasswordBackedServer()
        var server = pair.server
        server.tmuxExecutablePath = "/opt/tools/tmux"
        let harness = makeHarness(
            servers: [server],
            identities: [pair.identity],
            tmuxSessionDiscoverer: { _, _, _ in throw RemoteProgramFailure.notFound }
        )
        try await harness.credentialHelper.savePassword("secret", for: server.id)
        await harness.model.load()

        let didFinish = await waitUntil {
            harness.model.sessionDiscovery(for: server.id).tmux.phase == .failed
        }
        XCTAssertTrue(didFinish)
        XCTAssertEqual(
            harness.model.discoveryNotices(for: server.id).backendProblems[.tmux],
            .notAtPath("/opt/tools/tmux")
        )
    }

    func testDiscoveryDistinguishesUnreachableFromSSHAndSignInFailures() {
        XCTAssertEqual(ServerCheckFailure(RemuxSSHConnectError.unreachable(
            underlying: IOError(errnoCode: EHOSTUNREACH, reason: "connect")
        )), .unreachable)
        XCTAssertEqual(ServerCheckFailure(RemuxSSHConnectError.unreachable(
            underlying: IOError(errnoCode: ECONNREFUSED, reason: "connect")
        )), .failed)
        XCTAssertEqual(ServerCheckFailure(RemuxSSHConnectError.noSSHResponse), .failed)
        XCTAssertEqual(ServerCheckFailure(SSHClientError.allAuthenticationOptionsFailed), .signIn)
    }

    func testOfflineLaunchWaitsForNetworkAndForegroundRetriesOnlyTheUnreachableServer() async throws {
        let pair = makePasswordBackedServer()
        let workspace = SavedWorkspace(serverID: pair.server.id, sessionName: "main")
        let path = TestNetworkPath(isUsable: false)
        let attempts = NIOLockedValueBox(0)
        let unreachable = RemuxSSHConnectError.unreachable(underlying: POSIXError(.EHOSTUNREACH))
        let harness = makeHarness(
            servers: [pair.server],
            workspaces: [workspace],
            identities: [pair.identity],
            networkPath: path,
            tmuxSessionDiscoverer: { _, _, _ in
                let count = attempts.withLockedValue { $0 += 1; return $0 }
                guard count > 1 else { throw unreachable }
                return ["main"]
            },
            herdrSessionDiscoverer: { _, _, _ in throw unreachable },
            herdrCoreBridgeOpener: { _, _, _ in throw unreachable }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        let model = harness.model
        await model.load()
        XCTAssertTrue(model.isOffline)
        await model.connect(to: workspace.id)
        XCTAssertTrue(model.activeSessions.isEmpty)
        XCTAssertTrue(model.sessionDiscovery(for: pair.server.id).isIdle)
        XCTAssertEqual(attempts.withLockedValue { $0 }, 0)

        path.becomeUsable()
        let failed = await waitUntil {
            let discovery = model.sessionDiscovery(for: pair.server.id)
            return !discovery.isLoading && discovery.notices.failure == .unreachable
        }
        XCTAssertTrue(failed)
        XCTAssertFalse(model.isOffline)
        model.handleAppLifecyclePhase(.background)
        model.handleAppLifecyclePhase(.active)
        let recovered = await waitUntil {
            let discovery = model.sessionDiscovery(for: pair.server.id)
            return !discovery.isLoading && discovery.tmux.sessionNames == ["main"]
        }
        XCTAssertTrue(recovered)
        XCTAssertNil(model.discoveryNotices(for: pair.server.id).failure)
        model.retryUnavailableServers()
        XCTAssertFalse(model.sessionDiscovery(for: pair.server.id).isLoading)
        XCTAssertEqual(attempts.withLockedValue { $0 }, 2)

        path.setUsable(false)
        let offline = await waitUntil { model.isOffline }
        XCTAssertTrue(offline)
        model.refreshHome()
        XCTAssertEqual(model.sessionDiscovery(for: pair.server.id).tmux.sessionNames, ["main"])
        XCTAssertEqual(attempts.withLockedValue { $0 }, 2)
    }

    func testTapOnUnreachableComputerRetriesBeforeRecordingAnOpen() async throws {
        let pair = makePasswordBackedServer()
        let workspace = SavedWorkspace(serverID: pair.server.id, sessionName: "main")
        let offline = NIOLockedValueBox(true)
        let discoverer = SuspendingTmuxSessionDiscoverer()
        let unreachable = RemuxSSHConnectError.unreachable(underlying: POSIXError(.EHOSTUNREACH))
        let harness = makeHarness(
            servers: [pair.server],
            workspaces: [workspace],
            identities: [pair.identity],
            tmuxSessionDiscoverer: { target, _, _ in
                if offline.withLockedValue({ $0 }) { throw unreachable }
                return await discoverer.discover(target)
            },
            herdrSessionDiscoverer: { _, _, _ in throw unreachable },
            herdrCoreBridgeOpener: { _, _, _ in throw unreachable }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        let model = harness.model
        await model.load()
        await model.refreshSessionsAndWait(for: pair.server.id)
        XCTAssertEqual(model.discoveryNotices(for: pair.server.id).failure, .unreachable)
        await model.connect(to: workspace.id)
        XCTAssertEqual(model.state, .library)
        XCTAssertTrue(model.activeSessions.isEmpty)
        XCTAssertEqual(model.library.workspace(id: workspace.id), workspace)

        let session = RemoteSessionIdentity(serverID: pair.server.id, locator: workspace.locator)
        XCTAssertEqual(model.pendingSessionRetry?.session, session)
        XCTAssertEqual(model.pendingSessionRetry?.message, "Couldn’t reach Build Host")
        let cleared = await waitUntil(timeout: 5) { model.pendingSessionRetry == nil }
        XCTAssertTrue(cleared)
        XCTAssertEqual(model.discoveryNotices(for: pair.server.id).failure, .unreachable)

        offline.withLockedValue { $0 = false }
        let abandoned = Task { await model.connect(to: workspace.id) }
        await discoverer.waitForCall()
        XCTAssertEqual(model.pendingSessionRetry?.session, session)
        XCTAssertNil(model.pendingSessionRetry?.message)
        model.cancelPendingSessionRetry()
        await discoverer.resumeAll(with: ["main"])
        await abandoned.value
        XCTAssertNil(model.pendingSessionRetry)
        XCTAssertEqual(model.state, .library)
        XCTAssertTrue(model.activeSessions.isEmpty)
        XCTAssertEqual(model.sessionDiscovery(for: pair.server.id).tmux.sessionNames, ["main"])

        offline.withLockedValue { $0 = true }
        model.refreshHome()
        XCTAssertTrue(model.sessionDiscovery(for: pair.server.id).isLoading)
        await model.refreshSessionsAndWait(for: pair.server.id)
        XCTAssertEqual(model.discoveryNotices(for: pair.server.id).failure, .unreachable)
        offline.withLockedValue { $0 = false }
        let retry = Task { await model.connect(to: workspace.id) }
        await discoverer.waitForCall()
        await discoverer.resumeAll(with: ["main"])
        await retry.value
        XCTAssertNil(model.pendingSessionRetry)
        XCTAssertEqual(model.state, .terminal(workspace.id))
        XCTAssertNil(model.discoveryNotices(for: pair.server.id).failure)
    }

    /// A failure that isn't either backend's, such as the server being unreachable, is the server's.
    func testAServerNoBackendCouldCheckIsAFailedCheck() async throws {
        struct Unreachable: Error {}
        let pair = makePasswordBackedServer()
        let harness = makeHarness(
            servers: [pair.server],
            workspaces: [],
            identities: [pair.identity],
            tmuxSessionDiscoverer: { _, _, _ in throw Unreachable() },
            herdrSessionDiscoverer: { _, _, _ in throw Unreachable() },
            herdrCoreBridgeOpener: { _, _, _ in throw Unreachable() }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()

        let didFail = await waitUntil {
            let discovery = harness.model.sessionDiscovery(for: pair.server.id)
            return discovery.tmux.phase == .failed && discovery.herdr.phase == .failed
        }
        XCTAssertTrue(didFail)
        XCTAssertEqual(
            harness.model.discoveryNotices(for: pair.server.id),
            ServerDiscoveryNotices(hostKey: nil, failure: .failed, backendProblems: [:])
        )
    }

    /// A host key to review stops both backends' checks, so it's the only notice, whatever else failed.
    func testAHostKeyToReviewIsTheOnlyNotice() {
        let challenge = makeHostKeyChallenge(serverID: UUID(), host: "server.example.com")
        let discovery = ServerSessionDiscovery(
            tmux: SessionDiscoveryState.idle.failingRefresh(hostKeyChallenge: challenge),
            herdr: SessionDiscoveryState.idle.failingRefresh(problem: .notFound)
        )
        XCTAssertEqual(
            discovery.notices,
            ServerDiscoveryNotices(hostKey: challenge, failure: nil, backendProblems: [:])
        )
        XCTAssertTrue(discovery.notices.isServerUnchecked)
        XCTAssertFalse(discovery.shouldRetryOnReturn)
        XCTAssertEqual(discovery.notices.homeStatus, "Verify Server")
    }

    func testOneFailedRequestLeavesTheComputerReachable() {
        let discovery = ServerSessionDiscovery(
            tmux: SessionDiscoveryState.idle.finishingRefresh(with: tmuxListing(["main"])),
            herdr: SessionDiscoveryState.idle.failingRefresh()
        )
        XCTAssertEqual(discovery.notices, .none)
        XCTAssertEqual(discovery.listNotice(serverName: "Mini", saved: [], hasRows: true),
                       SessionListNotice("Couldn’t load Herdr TUI sessions."))
    }

    /// Edit Server opens Advanced only for a problem the server page shows.
    func testABackendsProblemShowsWhereItsSessionsAreSaved() {
        let herdrMissing = ServerSessionDiscovery(
            tmux: SessionDiscoveryState.idle.finishingRefresh(with: tmuxListing(["main"])),
            herdr: SessionDiscoveryState.idle.failingRefresh(problem: .notFound)
        ).notices
        XCTAssertFalse(herdrMissing.showsBackendProblem(savedBackends: []))
        XCTAssertFalse(herdrMissing.showsBackendProblem(savedBackends: [.tmux]))
        XCTAssertTrue(herdrMissing.showsBackendProblem(savedBackends: [.tmux, .herdr]))

        let none = ServerSessionDiscovery(
            tmux: SessionDiscoveryState.idle.failingRefresh(problem: .notFound),
            herdr: SessionDiscoveryState.idle.failingRefresh(problem: .notFound),
            herdrCore: SessionDiscoveryState.idle.failingRefresh(problem: .notFound)
        ).notices
        XCTAssertTrue(none.showsBackendProblem(savedBackends: []))
    }

    func testNoBackendInstalledIsEveryOneNotFound() {
        let none = ServerSessionDiscovery(
            tmux: SessionDiscoveryState.idle.failingRefresh(problem: .notFound),
            herdr: SessionDiscoveryState.idle.failingRefresh(problem: .notFound),
            herdrCore: SessionDiscoveryState.idle.failingRefresh(problem: .notFound)
        )
        XCTAssertTrue(none.notices.isNoBackendInstalled)
        XCTAssertFalse(none.notices.isServerUnchecked)

        // Herdr core alone is a computer the server page lists.
        var coreOnly = none
        coreOnly.herdrCore = SessionDiscoveryState.idle.finishingRefresh(with: SessionListing(executablePath: "herdr-core", sessions: []))
        XCTAssertFalse(coreOnly.notices.isNoBackendInstalled)

        let broken = BackendProblem.couldNotStart(path: nil, message: "sh: 1: exec: /usr/bin/tmux: Exec format error")
        let tmuxBroken = ServerSessionDiscovery(
            tmux: SessionDiscoveryState.idle.failingRefresh(problem: broken),
            herdr: SessionDiscoveryState.idle.failingRefresh(problem: .notFound),
            herdrCore: SessionDiscoveryState.idle.failingRefresh(problem: .notFound)
        )
        XCTAssertFalse(tmuxBroken.notices.isNoBackendInstalled)
        XCTAssertEqual(tmuxBroken.notices.backendProblems, [.tmux: broken, .herdr: .notFound, .herdrCore: .notFound])

        // Nothing at the path set counts as not found: the server page still says none was found.
        let pathSet = ServerSessionDiscovery(
            tmux: SessionDiscoveryState.idle.failingRefresh(problem: .notAtPath("/opt/tmux")),
            herdr: SessionDiscoveryState.idle.failingRefresh(problem: .notFound),
            herdrCore: SessionDiscoveryState.idle.failingRefresh(problem: .notFound)
        )
        XCTAssertTrue(pathSet.notices.isNoBackendInstalled)
    }

    /// Herdr core's own failure is said on the server page only while the server could be checked, and not for a
    /// missing herdr-core, which reads as for every backend.
    func testHerdrCoresFailureIsSaidOnlyWhereTheServerWasChecked() {
        let stopping = BackendProblem.failed("the core is stopping")
        var discovery = ServerSessionDiscovery(
            tmux: SessionDiscoveryState.idle.finishingRefresh(with: tmuxListing(["main"])),
            herdr: SessionDiscoveryState.idle.failingRefresh(problem: .notFound),
            herdrCore: SessionDiscoveryState.idle.failingRefresh(problem: stopping)
        )
        XCTAssertEqual(discovery.listNotice(serverName: "Mini", saved: [], hasRows: true),
                       SessionListNotice("Couldn’t load Herdr Core sessions."))

        discovery.herdrCore = SessionDiscoveryState.idle.failingRefresh(problem: .notFound)
        XCTAssertNil(discovery.listNotice(serverName: "Mini", saved: [], hasRows: true))

        let unreachable = ServerSessionDiscovery(
            tmux: SessionDiscoveryState.idle.failingRefresh(checkFailure: .unreachable),
            herdr: SessionDiscoveryState.idle.failingRefresh(checkFailure: .unreachable),
            herdrCore: SessionDiscoveryState.idle.failingRefresh(checkFailure: .unreachable)
        )
        XCTAssertEqual(unreachable.notices.failure, .unreachable)
        XCTAssertEqual(unreachable.listNotice(serverName: "Mini", saved: [], hasRows: false),
                       SessionListNotice("Can’t reach Mini."))
    }

    /// Herdr's discovery hides a saved Herdr session it no longer lists, as tmux's does for tmux; neither
    /// hides the other backend's sessions.
    func testEachBackendsDiscoveryHidesOnlyItsOwnSavedSessions() async throws {
        let pair = makePasswordBackedServer()
        let gone = SavedWorkspace(serverID: pair.server.id, backend: .herdr, sessionName: "gone")
        let listed = SavedWorkspace(serverID: pair.server.id, backend: .herdr, sessionName: "default")
        let tmuxNamedLikeHerdr = SavedWorkspace(serverID: pair.server.id, backend: .tmux, sessionName: "default")
        let harness = makeHarness(
            servers: [pair.server],
            workspaces: [gone, listed, tmuxNamedLikeHerdr],
            identities: [pair.identity],
            tmuxSessionDiscoverer: { _, _, _ in ["default"] },
            herdrSessionDiscoverer: { _, _, _ in [DiscoveredSession(name: "default", isRunning: false)] }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()

        let didLoad = await waitUntil {
            let discovery = harness.model.sessionDiscovery(for: pair.server.id)
            return discovery.tmux.phase == .loaded && discovery.herdr.phase == .loaded
        }
        XCTAssertTrue(didLoad)
        let discoveries = harness.model.sessionDiscoveries
        XCTAssertFalse(SessionReconciliation.includesSavedWorkspace(gone, discoveries: discoveries))
        XCTAssertTrue(SessionReconciliation.includesSavedWorkspace(listed, discoveries: discoveries))
        XCTAssertTrue(SessionReconciliation.includesSavedWorkspace(tmuxNamedLikeHerdr, discoveries: discoveries))
    }

    func testADiscoveredHerdrSessionOpensAsHerdr() async throws {
        let pair = makePasswordBackedServer()
        let harness = makeHarness(
            servers: [pair.server],
            workspaces: [],
            identities: [pair.identity],
            herdrSessionDiscoverer: { _, _, _ in [DiscoveredSession(name: "agents", isRunning: false)] }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()

        await harness.model.connectToDiscoveredSession(
            SessionLocator(backend: .herdr, name: "agents"),
            on: pair.server.id
        )

        XCTAssertEqual(
            harness.model.activeSessions.map(\.target.locator),
            [SessionLocator(backend: .herdr, name: "agents")]
        )
        XCTAssertEqual(
            harness.model.library.workspaces(for: pair.server.id).map(\.locator),
            [SessionLocator(backend: .herdr, name: "agents")]
        )
    }

    func testInteractiveConnectionCancelsDiscoveryForItsServer() async throws {
        let pair = makePasswordBackedServer()
        let workspace = SavedWorkspace(serverID: pair.server.id, sessionName: "main")
        let discoverer = SuspendingTmuxSessionDiscoverer()
        let harness = makeHarness(
            servers: [pair.server],
            workspaces: [workspace],
            identities: [pair.identity],
            tmuxSessionDiscoverer: { target, _, _ in
                await discoverer.discover(target)
            }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()
        await discoverer.waitForCall()

        await harness.model.connect(to: workspace.id)

        XCTAssertEqual(harness.model.activeSessions.map(\.id), [workspace.id])
        XCTAssertEqual(harness.model.sessionDiscovery(for: pair.server.id).tmux, .idle)
        await discoverer.resumeAll(with: ["late"])
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(harness.model.sessionDiscovery(for: pair.server.id).tmux, .idle)
    }

    func testRefreshTmuxSessionsKeepsFailureLocalAndCoalescesDuplicateRequests() async throws {
        enum DiscoveryFailure: LocalizedError {
            case unavailable

            var errorDescription: String? { "tmux is unavailable" }
        }

        let pair = makePasswordBackedServer()
        let discoverer = RecordingTmuxSessionDiscoverer(
            results: [
                .failure(DiscoveryFailure.unavailable),
                .success(["main"]),
            ]
        )
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity],
            tmuxSessionDiscoverer: { target, _, _ in
                try await discoverer.discover(target)
            }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()

        let didFailLocally = await waitUntil {
            if case .failed = harness.model
                .sessionDiscovery(for: pair.server.id).tmux.phase {
                return true
            }
            return false
        }
        XCTAssertTrue(didFailLocally)

        let discoveryCount = await discoverer.targets().count
        XCTAssertEqual(discoveryCount, 1)
        XCTAssertEqual(harness.model.state, .library)
        XCTAssertTrue(harness.model.activeSessions.isEmpty)

        // Herdr's discovery runs in the same refresh, and a request made before it ends joins that refresh rather
        // than starting another; each round here either waits out that refresh or is the retry.
        for _ in 0..<2 {
            guard await discoverer.targets().count < 2 else { break }
            harness.model.refreshSessions(for: pair.server.id)
            harness.model.refreshSessions(for: pair.server.id)
            await harness.model.refreshSessionsAndWait(for: pair.server.id)
        }
        let didRetry = await waitUntil {
            harness.model.sessionDiscovery(for: pair.server.id).tmux.sessionNames == ["main"]
        }
        XCTAssertTrue(didRetry)
        let retryCount = await discoverer.targets().count
        XCTAssertEqual(retryCount, 2)
    }

    func testConnectedRuntimeRetriesFailedDiscoveryForItsServer() async throws {
        enum DiscoveryFailure: Error {
            case unavailable
        }

        let pair = makePasswordBackedServer()
        let workspace = SavedWorkspace(serverID: pair.server.id, sessionName: "main")
        let discoverer = RecordingTmuxSessionDiscoverer(
            results: [
                .failure(DiscoveryFailure.unavailable),
                .success(["main", "ops"]),
            ]
        )
        let harness = makeHarness(
            servers: [pair.server],
            workspaces: [workspace],
            identities: [pair.identity],
            tmuxSessionDiscoverer: { target, _, _ in
                try await discoverer.discover(target)
            }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()

        let didFail = await waitUntil {
            harness.model.sessionDiscovery(for: pair.server.id).tmux.phase == .failed
        }
        XCTAssertTrue(didFail)

        await harness.model.connect(to: workspace.id)
        let instanceID = try XCTUnwrap(harness.model.activeSessions.first?.instanceID)
        _ = harness.model.handleTerminalRuntimeStateUpdate(
            TerminalRuntimeStateUpdate(
                workspaceID: workspace.id,
                instanceID: instanceID,
                state: .connected,
                source: .readiness
            )
        )

        let didRetry = await waitUntil {
            harness.model.sessionDiscovery(for: pair.server.id).tmux.sessionNames
                == ["main", "ops"]
        }
        XCTAssertTrue(didRetry)
        let discoveryCount = await discoverer.targets().count
        XCTAssertEqual(discoveryCount, 2)
    }

    /// Each backend's answer shows as it arrives, so a key can be trusted while the other backend is still being
    /// listed. That check began before the key was trusted, so a new one replaces it and the sessions load
    /// without waiting for the slow listing.
    func testTrustingAHostKeyWhileTheOtherBackendIsStillListedChecksAgain() async throws {
        let pair = makePasswordBackedServer()
        let challenge = makeHostKeyChallenge(
            serverID: pair.server.id,
            host: pair.server.host
        )
        let tmuxDiscoverer = RecordingTmuxSessionDiscoverer(
            results: [
                .failure(TrustedHostStoreError.hostKeyTrustRequired(challenge)),
                .success(["main", "ops"]),
            ]
        )
        let herdrDiscoverer = FirstSuspendingTmuxSessionDiscoverer(laterNames: ["agents"])
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity],
            tmuxSessionDiscoverer: { target, _, _ in
                try await tmuxDiscoverer.discover(target)
            },
            herdrSessionDiscoverer: { target, _, _ in
                await herdrDiscoverer.discover(target).map { DiscoveredSession(name: $0, isRunning: true) }
            }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()
        await herdrDiscoverer.waitForFirstCall()
        let didRequireTrust = await waitUntil {
            harness.model.sessionDiscovery(for: pair.server.id).tmux.hostKeyChallenge
                == challenge
        }
        XCTAssertTrue(didRequireTrust)

        harness.model.trustSessionDiscoveryHostKey(challenge)

        let didCheckAgain = await waitUntil {
            let discovery = harness.model.sessionDiscovery(for: pair.server.id)
            return discovery.tmux
                == SessionDiscoveryState.idle.finishingRefresh(with: tmuxListing(["main", "ops"]))
                && discovery.herdr.sessionNames == ["agents"]
        }
        XCTAssertTrue(didCheckAgain)
        let discoveryCount = await tmuxDiscoverer.targets().count
        XCTAssertEqual(discoveryCount, 2)
        await herdrDiscoverer.resumeFirst(with: [])
    }

    /// Opening a tmux session cancels its server's refresh, which may have listed tmux's sessions but not yet
    /// Herdr's. Once the session connects the server is checked again, so Herdr's sessions show without a
    /// manual refresh.
    func testConnectedSessionChecksTheBackendACancelledRefreshLeftUnlisted() async throws {
        let pair = makePasswordBackedServer()
        let workspace = SavedWorkspace(serverID: pair.server.id, sessionName: "main")
        let herdrDiscoverer = FirstSuspendingTmuxSessionDiscoverer(laterNames: ["agents"])
        let harness = makeHarness(
            servers: [pair.server],
            workspaces: [workspace],
            identities: [pair.identity],
            tmuxSessionDiscoverer: { _, _, _ in ["main"] },
            herdrSessionDiscoverer: { target, _, _ in
                await herdrDiscoverer.discover(target).map { DiscoveredSession(name: $0, isRunning: true) }
            }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()
        await herdrDiscoverer.waitForFirstCall()
        let tmuxListed = await waitUntil {
            harness.model.sessionDiscovery(for: pair.server.id).tmux.phase == .loaded
        }
        XCTAssertTrue(tmuxListed)

        await harness.model.connect(to: workspace.id)
        let cancelled = harness.model.sessionDiscovery(for: pair.server.id)
        XCTAssertEqual(cancelled.tmux.phase, .loaded)
        XCTAssertEqual(cancelled.herdr, .idle)
        XCTAssertFalse(cancelled.isIdle)
        XCTAssertTrue(cancelled.hasIdleBackend)

        let instanceID = try XCTUnwrap(harness.model.activeSessions.first?.instanceID)
        _ = harness.model.handleTerminalRuntimeStateUpdate(
            TerminalRuntimeStateUpdate(
                workspaceID: workspace.id,
                instanceID: instanceID,
                state: .connected,
                source: .readiness
            )
        )

        let herdrListed = await waitUntil {
            harness.model.sessionDiscovery(for: pair.server.id).herdr.sessionNames == ["agents"]
        }
        XCTAssertTrue(herdrListed)
        await herdrDiscoverer.resumeFirst(with: [])
    }

    /// Going to the background cancels a server's first check; returning to the app checks the server again, so the
    /// server page doesn't wait on a check nothing runs.
    func testReturningToTheAppResumesACheckTheBackgroundCutShort() async throws {
        let pair = makePasswordBackedServer()
        let tmuxDiscoverer = FirstSuspendingTmuxSessionDiscoverer(laterNames: ["main"])
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity],
            tmuxSessionDiscoverer: { target, _, _ in
                await tmuxDiscoverer.discover(target)
            }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()
        await tmuxDiscoverer.waitForFirstCall()

        harness.model.handleAppLifecyclePhase(.background)
        XCTAssertEqual(harness.model.sessionDiscovery(for: pair.server.id).tmux, .idle)

        harness.model.handleAppLifecyclePhase(.active)
        let resumed = await waitUntil {
            harness.model.sessionDiscovery(for: pair.server.id).tmux.sessionNames == ["main"]
        }
        XCTAssertTrue(resumed)
        await tmuxDiscoverer.resumeFirst(with: [])
    }

    /// A connection can die without a word while the app is suspended; returning to the app checks every connection
    /// once, and an activation without a trip to the background (a notification pulled down) doesn't.
    func testReturningFromTheBackgroundChecksConnectionsOnce() async throws {
        let reasons = NIOLockedValueBox<[String]>([])
        let harness = makeHarness(sshConnectionChecker: { reason, _ in
            reasons.withLockedValue { $0.append(reason) }
        })
        await harness.model.load()

        harness.model.handleAppLifecyclePhase(.inactive)
        harness.model.handleAppLifecyclePhase(.active)
        harness.model.handleAppLifecyclePhase(.background)
        harness.model.handleAppLifecyclePhase(.inactive)
        harness.model.handleAppLifecyclePhase(.active)
        harness.model.handleAppLifecyclePhase(.active)

        let checked = await waitUntil { reasons.withLockedValue { $0 } == ["foreground"] }
        XCTAssertTrue(checked, "checks: \(reasons.withLockedValue { $0 })")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(reasons.withLockedValue { $0 }, ["foreground"])
    }

    /// Offline, a check would end connections that might survive the outage, so returning to the app waits for the
    /// network; the network coming back (a usable path change) runs the check.
    func testReturningOfflineChecksConnectionsWhenTheNetworkComesBack() async throws {
        let reasons = NIOLockedValueBox<[String]>([])
        let networkPath = TestNetworkPath(isUsable: false)
        let harness = makeHarness(
            sshConnectionChecker: { reason, _ in reasons.withLockedValue { $0.append(reason) } },
            networkPath: networkPath
        )
        await harness.model.load()

        harness.model.handleAppLifecyclePhase(.background)
        harness.model.handleAppLifecyclePhase(.active)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(reasons.withLockedValue { $0 }, [])

        networkPath.becomeUsable()
        let checked = await waitUntil { reasons.withLockedValue { $0 } == ["network"] }
        XCTAssertTrue(checked, "checks: \(reasons.withLockedValue { $0 })")
    }

    func testCancelledCurrentTmuxRefreshReturnsToIdleAndCanRetry() async throws {
        let pair = makePasswordBackedServer()
        let discoverer = RecordingTmuxSessionDiscoverer(
            results: [
                .failure(CancellationError()),
                .success(["main"]),
            ]
        )
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity],
            tmuxSessionDiscoverer: { target, _, _ in
                try await discoverer.discover(target)
            }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()

        while await discoverer.targets().isEmpty {
            await Task.yield()
        }
        let didReturnToIdle = await waitUntil {
            harness.model.sessionDiscovery(for: pair.server.id).tmux == .idle
        }
        XCTAssertTrue(didReturnToIdle)

        // Herdr's discovery runs in the same refresh, and a request made before it ends joins that refresh rather
        // than starting another; each call here either waits out that refresh or is the retry.
        for _ in 0..<2 {
            guard await discoverer.targets().count < 2 else { break }
            await harness.model.refreshSessionsAndWait(for: pair.server.id)
        }
        let didRetry = await waitUntil {
            harness.model.sessionDiscovery(for: pair.server.id).tmux
                == SessionDiscoveryState.idle.finishingRefresh(with: tmuxListing(["main"]))
        }
        XCTAssertTrue(didRetry)
        let discoveryCount = await discoverer.targets().count
        XCTAssertEqual(discoveryCount, 2)
    }

    func testDeletedServerRejectsStaleTmuxRefreshResult() async throws {
        let pair = makePasswordBackedServer()
        let discoverer = SuspendingTmuxSessionDiscoverer()
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity],
            tmuxSessionDiscoverer: { target, _, _ in
                await discoverer.discover(target)
            }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()

        await discoverer.waitForCall()
        await harness.model.deleteServer(pair.server.id)
        await discoverer.resumeAll(with: ["late"])
        try? await Task.sleep(for: .milliseconds(50))

        XCTAssertNil(harness.model.library.server(id: pair.server.id))
        XCTAssertNil(harness.model.library.workspaces.first { $0.sessionName == "late" })
        XCTAssertEqual(harness.model.sessionDiscovery(for: pair.server.id).tmux, .idle)
    }

    func testConnectionSetupFormDisablesTextInputDuringAction() async {
        let view = connectionSetupForm(
            draft: TmuxConnectionDraft(),
            isActionInProgress: true,
            isClosing: false
        )
        let hostingController = UIHostingController(rootView: view)
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = hostingController
        window.makeKeyAndVisible()
        hostingController.view.frame = window.bounds
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        hostingController.view.setNeedsLayout()
        hostingController.view.layoutIfNeeded()

        let didLoadTextFields = await waitUntil {
            !descendants(
                of: hostingController.view,
                matching: UITextField.self
            ).isEmpty
        }
        XCTAssertTrue(didLoadTextFields)
        let textFields = descendants(
            of: hostingController.view,
            matching: UITextField.self
        )
        XCTAssertTrue(textFields.allSatisfy { !$0.isEnabled })
    }

    func testClosingConnectionSetupFormEmptiesSecureFields() async {
        var passwordDraft = TmuxConnectionDraft()
        passwordDraft.password = "secret"
        var passphraseDraft = TmuxConnectionDraft()
        passphraseDraft.authenticationKind = .privateKey
        passphraseDraft.privateKeyPassphrase = "secret"

        for draft in [passwordDraft, passphraseDraft] {
            await assertClosingFormEmptiesSecureField(draft: draft)
        }
    }

    private func assertClosingFormEmptiesSecureField(
        draft: TmuxConnectionDraft,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let hostingController = UIHostingController(
            rootView: connectionSetupForm(
                draft: draft,
                isActionInProgress: false,
                isClosing: false
            )
        )
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = hostingController
        window.makeKeyAndVisible()
        hostingController.view.frame = window.bounds
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let secureField = {
            self.descendants(of: hostingController.view, matching: UITextField.self)
                .first { $0.isSecureTextEntry }
        }

        hostingController.view.layoutIfNeeded()
        let showsSecret = await waitUntil { secureField()?.text == "secret" }
        XCTAssertTrue(showsSecret, file: file, line: line)

        hostingController.rootView = connectionSetupForm(
            draft: draft,
            isActionInProgress: false,
            isClosing: true
        )
        hostingController.view.layoutIfNeeded()
        let emptied = await waitUntil { secureField()?.text?.isEmpty == true }
        XCTAssertTrue(emptied, file: file, line: line)
        XCTAssertEqual(secureField()?.placeholder ?? "", "", file: file, line: line)
    }

    private func connectionSetupForm(
        draft: TmuxConnectionDraft,
        isActionInProgress: Bool,
        isClosing: Bool
    ) -> some View {
        NavigationStack {
            ConnectionSetupView(
                draft: draft,
                validation: .empty,
                mode: .newServer,
                setupSessionID: UUID(),
                isActionInProgress: isActionInProgress,
                showsServerSummaryForNewSession: false,
                backendProblems: [:],
                foundExecutables: [:],
                opensAdvanced: false,
                isClosing: isClosing,
                onChange: { _ in },
                onConnect: {},
                publicKeyInstallTarget: { _ in throw CancellationError() },
                preflightPublicKeyInstallation: { _ in .passwordRequired },
                appendPublicKey: { _, _ in },
                verifyPublicKeyInstallation: { _ in },
                trustSetupHostKey: { _ in }
            )
        }
    }

    func testInstallTargetUsesDraftStableIDAndNormalizedEndpoint() throws {
        let harness = makeHarness()
        var draft = makePublicKeyInstallDraft()
        draft.host = " \nserver.example.test\t "
        draft.port = "2222"
        draft.username = "\t remux \n"
        draft.privateKeyPassphrase = "key passphrase"
        let inspection = try SSHPrivateKeyInspector.inspect(draft.privateKeyPEM)

        let target = try harness.model.publicKeyInstallTarget(for: draft)

        XCTAssertEqual(
            target,
            SSHPublicKeyInstallTarget(
                serverID: draft.serverID,
                host: "server.example.test",
                port: 2222,
                username: "remux",
                privateKey: SSHPrivateKeyCredential(
                    privateKeyPEM: inspection.normalizedPEM,
                    passphrase: "key passphrase"
                ),
                publicKeyLine: inspection.publicKeyLine
            )
        )
    }

    func testInstallTargetIgnoresDisplayNameSessionAndTmuxValidation() throws {
        let harness = makeHarness()
        var draft = makePublicKeyInstallDraft()
        draft.displayName = ""
        draft.tmuxExecutablePath = "relative/tmux"
        draft.authenticationKind = .password
        draft.password = ""
        draft.sessionName = ""

        let target = try harness.model.publicKeyInstallTarget(for: draft)

        XCTAssertEqual(target.serverID, draft.serverID)
        XCTAssertEqual(target.host, draft.host)
        XCTAssertEqual(target.port, 22)
        XCTAssertEqual(target.username, draft.username)
    }

    func testInstallTargetRejectsMissingEndpointOrInvalidKey() {
        let harness = makeHarness()

        assertPublicKeyInstallTargetError(.invalidHost, model: harness.model) {
            $0.host = " \n "
        }
        assertPublicKeyInstallTargetError(.invalidPort, model: harness.model) {
            $0.port = "0"
        }
        assertPublicKeyInstallTargetError(.invalidPort, model: harness.model) {
            $0.port = "65536"
        }
        assertPublicKeyInstallTargetError(.invalidPort, model: harness.model) {
            $0.port = "ssh"
        }
        assertPublicKeyInstallTargetError(.invalidUsername, model: harness.model) {
            $0.username = "\t"
        }
        assertPublicKeyInstallTargetError(.invalidPrivateKey, model: harness.model) {
            $0.privateKeyPEM = "not an OpenSSH private key"
        }
    }

    func testPreflightPassesTargetToInstaller() async throws {
        let recorder = RootModelPublicKeyInstallerRecorder(
            results: [.success(RemuxSSHExecResult(exitStatus: 0, stdout: Data(), stderr: Data()))]
        )
        let harness = makeHarness(publicKeyInstaller: makePublicKeyInstaller(recorder: recorder))
        let draft = makePublicKeyInstallDraft()
        let expectedTarget = try harness.model.publicKeyInstallTarget(for: draft)
        harness.model.beginNewServer()
        let stateBefore = harness.model.state

        let outcome = try await harness.model.preflightPublicKeyInstallation(
            draft,
            setupSessionID: harness.model.setupSessionID
        )

        let recordedTargets = await recorder.recordedTargets()
        XCTAssertEqual(outcome, .alreadyInstalled)
        XCTAssertEqual(recordedTargets, [expectedTarget])
        XCTAssertEqual(harness.model.state, stateBefore)
    }

    func testAppendDoesNotWritePasswordToDraftOrCredentialStore() async throws {
        let recorder = RootModelPublicKeyInstallerRecorder(
            results: [.success(RemuxSSHExecResult(exitStatus: 0, stdout: Data(), stderr: Data()))]
        )
        let harness = makeHarness(publicKeyInstaller: makePublicKeyInstaller(recorder: recorder))
        var draft = makePublicKeyInstallDraft()
        draft.password = "normal connection password"
        harness.model.beginNewServer()
        harness.model.updateDraft { setupDraft in
            setupDraft = draft
        }
        let stateBefore = harness.model.state

        try await harness.model.appendPublicKey(
            draft,
            password: "one-use setup password",
            setupSessionID: harness.model.setupSessionID
        )

        let storedCredentials = await harness.credentialStore.credentialsSnapshot()
        let installerCredentials = await recorder.recordedCredentials()
        XCTAssertEqual(harness.model.state, stateBefore)
        XCTAssertTrue(storedCredentials.isEmpty)
        XCTAssertEqual(installerCredentials, [.password("one-use setup password")])
    }

    func testVerifyPassesExactTargetToInstaller() async throws {
        let recorder = RootModelPublicKeyInstallerRecorder(
            results: [.success(RemuxSSHExecResult(exitStatus: 0, stdout: Data(), stderr: Data()))]
        )
        let harness = makeHarness(publicKeyInstaller: makePublicKeyInstaller(recorder: recorder))
        let draft = makePublicKeyInstallDraft()
        let expectedTarget = try harness.model.publicKeyInstallTarget(for: draft)
        harness.model.beginNewServer()
        let stateBefore = harness.model.state

        try await harness.model.verifyPublicKeyInstallation(
            draft,
            setupSessionID: harness.model.setupSessionID
        )

        let recordedTargets = await recorder.recordedTargets()
        let recordedCredentials = await recorder.recordedCredentials()
        XCTAssertEqual(recordedTargets, [expectedTarget])
        XCTAssertEqual(recordedCredentials, [.privateKey(expectedTarget.privateKey)])
        XCTAssertEqual(harness.model.state, stateBefore)
    }

    func testSetupHasChangesOnlyWhileTheDraftDiffersFromItsStart() {
        let harness = makeHarness()
        harness.model.beginNewServer()
        XCTAssertEqual(harness.model.connectionSetup?.hasChanges, false)

        harness.model.updateDraft { $0.displayName = "studio" }
        XCTAssertEqual(harness.model.connectionSetup?.hasChanges, true)

        harness.model.updateDraft { $0.displayName = "" }
        XCTAssertEqual(harness.model.connectionSetup?.hasChanges, false)
    }

    func testTrustSetupHostKeyStoresChallengeForDraftServerID() throws {
        let harness = makeHarness()
        harness.model.beginNewServer()
        let draft = try setupDraft(from: harness.model)
        let challenge = makeHostKeyChallenge(serverID: draft.serverID, host: "setup.example.test")

        try harness.model.trustSetupHostKey(
            challenge,
            setupSessionID: harness.model.setupSessionID
        )

        let identities = try loadTrustedHostIdentities(root: harness.trustedHostRoot)
        XCTAssertEqual(identities.count, 1)
        XCTAssertEqual(identities[0].serverID, draft.serverID)
        XCTAssertEqual(identities[0].host, challenge.host)
        XCTAssertEqual(identities[0].keyType, challenge.receivedKeyType)
        XCTAssertEqual(identities[0].openSSHPublicKey, challenge.receivedOpenSSHPublicKey)
    }

    func testCancelNewServerRemovesProvisionalTrust() async throws {
        let harness = makeHarness()
        await harness.model.load()
        harness.model.beginNewServer()
        let draft = try setupDraft(from: harness.model)
        try harness.model.trustSetupHostKey(
            makeHostKeyChallenge(serverID: draft.serverID, host: "setup.example.test"),
            setupSessionID: harness.model.setupSessionID
        )

        harness.model.cancelSetup()

        XCTAssertEqual(harness.model.state, .library)
        XCTAssertEqual(try loadTrustedHostIdentities(root: harness.trustedHostRoot), [])
    }

    func testNewServerRejectsCallbacksFromCancelledSetupSession() async throws {
        let recorder = RootModelPublicKeyInstallerRecorder(
            results: [.success(RemuxSSHExecResult(exitStatus: 0, stdout: Data(), stderr: Data()))]
        )
        let harness = makeHarness(
            publicKeyInstaller: makePublicKeyInstaller(recorder: recorder)
        )
        await harness.model.load()
        harness.model.beginNewServer()
        let serverID = try setupDraft(from: harness.model).serverID
        let generatedKey = SSHPrivateKeyInspector.generateEd25519()
        var draft = TmuxConnectionDraft(serverID: serverID)
        draft.host = "server.example.test"
        draft.port = "22"
        draft.username = "remux"
        draft.privateKeyPEM = generatedKey.privateKeyPEM
        harness.model.updateDraft { setupDraft in
            setupDraft = draft
        }
        let cancelledSetupSessionID = harness.model.setupSessionID
        try harness.model.trustSetupHostKey(
            makeHostKeyChallenge(
                serverID: draft.serverID,
                host: draft.host
            ),
            setupSessionID: cancelledSetupSessionID
        )

        harness.model.cancelSetup()
        harness.model.beginNewServer()

        do {
            _ = try await harness.model.preflightPublicKeyInstallation(
                draft,
                setupSessionID: cancelledSetupSessionID
            )
            XCTFail("expected stale setup to reject install preflight")
        } catch is CancellationError {
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
        do {
            try harness.model.trustSetupHostKey(
                makeHostKeyChallenge(
                    serverID: draft.serverID,
                    host: "stale.example.test"
                ),
                setupSessionID: cancelledSetupSessionID
            )
            XCTFail("expected stale setup to reject host trust")
        } catch is CancellationError {
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }

        let recordedTargets = await recorder.recordedTargets()
        XCTAssertEqual(recordedTargets, [])
        XCTAssertEqual(try loadTrustedHostIdentities(root: harness.trustedHostRoot), [])
    }

    func testCancelEditServerRestoresExactPriorTrustIdentity() async throws {
        let pair = makePasswordBackedServer()
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity]
        )
        try await harness.credentialStore.saveCredential(
            .password("normal connection password"),
            identityID: pair.identity.id
        )
        let originalIdentity = TrustedHostIdentity(
            serverID: pair.server.id,
            host: pair.server.host,
            keyType: "ssh-ed25519",
            openSSHPublicKey: "ssh-ed25519 original-host-key",
            trustedAt: Date(timeIntervalSince1970: 123)
        )
        try saveTrustedHostIdentity(originalIdentity, root: harness.trustedHostRoot)
        await harness.model.load()
        let updatedChallenge = makeChangedHostKeyChallenge(
            serverID: pair.server.id,
            host: "replacement.example.test",
            trustedIdentity: originalIdentity,
            receivedOpenSSHPublicKey: "ssh-ed25519 cmVwbGFjZW1lbnQtaG9zdC1rZXk="
        )

        await harness.model.beginEditServer(serverID: pair.server.id)
        let setupSessionID = harness.model.setupSessionID
        try harness.model.trustSetupHostKey(
            updatedChallenge,
            setupSessionID: setupSessionID
        )
        await harness.model.showLibrary()

        XCTAssertEqual(harness.model.setupSessionID, setupSessionID)
        XCTAssertNotNil(harness.model.connectionSetup)

        harness.model.cancelSetup()

        XCTAssertEqual(harness.model.state, .library)
        XCTAssertEqual(
            try loadTrustedHostIdentities(root: harness.trustedHostRoot),
            [originalIdentity]
        )
    }

    func testCancelEditServerRestoresOriginalTrustAbsence() async throws {
        let pair = makePasswordBackedServer()
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity]
        )
        try await harness.credentialStore.saveCredential(
            .password("normal connection password"),
            identityID: pair.identity.id
        )
        await harness.model.load()

        await harness.model.beginEditServer(serverID: pair.server.id)
        try harness.model.trustSetupHostKey(
            makeHostKeyChallenge(
                serverID: pair.server.id,
                host: "replacement.example.test"
            ),
            setupSessionID: harness.model.setupSessionID
        )
        harness.model.cancelSetup()

        XCTAssertEqual(harness.model.state, .library)
        XCTAssertEqual(try loadTrustedHostIdentities(root: harness.trustedHostRoot), [])
    }

    func testCancelEditServerRejectsStaleInstallAndTrustCallbacks() async throws {
        let pair = makePasswordBackedServer()
        let recorder = RootModelPublicKeyInstallerRecorder(
            results: [.success(RemuxSSHExecResult(exitStatus: 0, stdout: Data(), stderr: Data()))]
        )
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity],
            publicKeyInstaller: makePublicKeyInstaller(recorder: recorder)
        )
        try await harness.credentialStore.saveCredential(
            .password("normal connection password"),
            identityID: pair.identity.id
        )
        let originalIdentity = TrustedHostIdentity(
            serverID: pair.server.id,
            host: pair.server.host,
            keyType: "ssh-ed25519",
            openSSHPublicKey: "ssh-ed25519 original-host-key",
            trustedAt: Date(timeIntervalSince1970: 123)
        )
        try saveTrustedHostIdentity(originalIdentity, root: harness.trustedHostRoot)
        await harness.model.load()
        await harness.model.beginEditServer(serverID: pair.server.id)
        let generatedKey = SSHPrivateKeyInspector.generateEd25519()
        harness.model.updateDraft { draft in
            draft.authenticationKind = .privateKey
            draft.privateKeyPEM = generatedKey.privateKeyPEM
        }
        let draft = try setupDraft(from: harness.model)
        let setupSessionID = harness.model.setupSessionID
        try harness.model.trustSetupHostKey(
            makeChangedHostKeyChallenge(
                serverID: pair.server.id,
                host: "replacement.example.test",
                trustedIdentity: originalIdentity,
                receivedOpenSSHPublicKey: "ssh-ed25519 cmVwbGFjZW1lbnQtaG9zdC1rZXk="
            ),
            setupSessionID: setupSessionID
        )
        harness.model.cancelSetup()

        do {
            _ = try await harness.model.preflightPublicKeyInstallation(
                draft,
                setupSessionID: setupSessionID
            )
            XCTFail("expected cancellation to reject install preflight")
        } catch is CancellationError {
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
        do {
            try harness.model.trustSetupHostKey(
                makeChangedHostKeyChallenge(
                    serverID: pair.server.id,
                    host: "stale.example.test",
                    trustedIdentity: originalIdentity,
                    receivedOpenSSHPublicKey: "ssh-ed25519 c3RhbGUtaG9zdC1rZXk="
                ),
                setupSessionID: setupSessionID
            )
            XCTFail("expected cancellation to reject stale host trust")
        } catch is CancellationError {
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }

        let recordedTargets = await recorder.recordedTargets()
        XCTAssertEqual(recordedTargets, [])
        XCTAssertEqual(
            try loadTrustedHostIdentities(root: harness.trustedHostRoot),
            [originalIdentity]
        )
        XCTAssertNil(harness.model.connectionSetup)
        XCTAssertEqual(harness.model.state, .library)
    }

    func testEditServerSaveFailureRestoresExactPriorTrustAndPreservesUnrelatedTrust() async throws {
        let pair = makePasswordBackedServer()
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity]
        )
        try await harness.credentialStore.saveCredential(
            .password("normal connection password"),
            identityID: pair.identity.id
        )
        let originalIdentity = TrustedHostIdentity(
            serverID: pair.server.id,
            host: pair.server.host,
            keyType: "ssh-ed25519",
            openSSHPublicKey: "ssh-ed25519 original-host-key",
            trustedAt: Date(timeIntervalSince1970: 123)
        )
        let unrelatedIdentity = TrustedHostIdentity(
            serverID: UUID(),
            host: "unrelated.example.test",
            keyType: "ssh-ed25519",
            openSSHPublicKey: "ssh-ed25519 unrelated-host-key",
            trustedAt: Date(timeIntervalSince1970: 456)
        )
        try saveTrustedHostIdentities(
            [originalIdentity, unrelatedIdentity],
            root: harness.trustedHostRoot
        )
        await harness.model.load()

        await harness.model.beginEditServer(serverID: pair.server.id)
        try harness.model.trustSetupHostKey(
            makeChangedHostKeyChallenge(
                serverID: pair.server.id,
                host: "replacement.example.test",
                trustedIdentity: originalIdentity,
                receivedOpenSSHPublicKey: "ssh-ed25519 cmVwbGFjZW1lbnQtaG9zdC1rZXk="
            ),
            setupSessionID: harness.model.setupSessionID
        )
        await harness.profileRepository.failNextSaveServer(
            with: ConnectionProfileRepositoryError.missingServer(pair.server.id)
        )

        await harness.model.saveAndConnect()

        guard case .failed = harness.model.state else {
            return XCTFail("expected terminal save failure")
        }
        XCTAssertEqual(
            try loadTrustedHostIdentities(root: harness.trustedHostRoot),
            [originalIdentity, unrelatedIdentity]
        )
    }

    func testEditServerSaveFailureRestoresTrustAbsenceAndPreservesUnrelatedTrust() async throws {
        let pair = makePasswordBackedServer()
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity]
        )
        try await harness.credentialStore.saveCredential(
            .password("normal connection password"),
            identityID: pair.identity.id
        )
        let unrelatedIdentity = TrustedHostIdentity(
            serverID: UUID(),
            host: "unrelated.example.test",
            keyType: "ssh-ed25519",
            openSSHPublicKey: "ssh-ed25519 unrelated-host-key",
            trustedAt: Date(timeIntervalSince1970: 456)
        )
        try saveTrustedHostIdentities([unrelatedIdentity], root: harness.trustedHostRoot)
        await harness.model.load()

        await harness.model.beginEditServer(serverID: pair.server.id)
        try harness.model.trustSetupHostKey(
            makeHostKeyChallenge(
                serverID: pair.server.id,
                host: "replacement.example.test"
            ),
            setupSessionID: harness.model.setupSessionID
        )
        await harness.profileRepository.failNextSaveServer(
            with: ConnectionProfileRepositoryError.missingServer(pair.server.id)
        )

        await harness.model.saveAndConnect()

        guard case .failed = harness.model.state else {
            return XCTFail("expected terminal save failure")
        }
        XCTAssertEqual(
            try loadTrustedHostIdentities(root: harness.trustedHostRoot),
            [unrelatedIdentity]
        )
    }

    func testEditServerTrustRollbackFailurePreservesPrimarySaveError() async throws {
        let pair = makePasswordBackedServer()
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity]
        )
        try await harness.credentialStore.saveCredential(
            .password("normal connection password"),
            identityID: pair.identity.id
        )
        let originalIdentity = TrustedHostIdentity(
            serverID: pair.server.id,
            host: pair.server.host,
            keyType: "ssh-ed25519",
            openSSHPublicKey: "ssh-ed25519 original-host-key",
            trustedAt: Date(timeIntervalSince1970: 123)
        )
        try saveTrustedHostIdentity(originalIdentity, root: harness.trustedHostRoot)
        await harness.model.load()

        await harness.model.beginEditServer(serverID: pair.server.id)
        try harness.model.trustSetupHostKey(
            makeChangedHostKeyChallenge(
                serverID: pair.server.id,
                host: "replacement.example.test",
                trustedIdentity: originalIdentity,
                receivedOpenSSHPublicKey: "ssh-ed25519 cmVwbGFjZW1lbnQtaG9zdC1rZXk="
            ),
            setupSessionID: harness.model.setupSessionID
        )
        let trustedHostsFile = harness.trustedHostRoot
            .appendingPathComponent("trusted-hosts.json")
        try FileManager.default.removeItem(at: trustedHostsFile)
        try FileManager.default.createDirectory(
            at: trustedHostsFile,
            withIntermediateDirectories: false
        )
        let saveError = ConnectionProfileRepositoryError.missingServer(pair.server.id)
        await harness.profileRepository.failNextSaveServer(with: saveError)

        await harness.model.saveAndConnect()

        XCTAssertEqual(
            harness.model.state,
            .failed(String(describing: saveError))
        )
    }

    func testBeginEditServerSnapshotsTrustAfterCredentialLoad() async throws {
        let pair = makePasswordBackedServer()
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity]
        )
        try await harness.credentialStore.saveCredential(
            .password("normal connection password"),
            identityID: pair.identity.id
        )
        let originalIdentity = TrustedHostIdentity(
            serverID: pair.server.id,
            host: pair.server.host,
            keyType: "ssh-ed25519",
            openSSHPublicKey: "ssh-ed25519 original-host-key",
            trustedAt: Date(timeIntervalSince1970: 123)
        )
        try saveTrustedHostIdentity(originalIdentity, root: harness.trustedHostRoot)
        await harness.model.load()
        // Launch discovery also reads this server's credential. Let it finish so
        // the load suspended below is the edit's.
        let launchDiscoveryFinished = await waitUntil {
            harness.model.sessionDiscovery(for: pair.server.id).tmux.phase == .loaded
        }
        XCTAssertTrue(launchDiscoveryFinished)
        await harness.credentialStore.suspendNextLoad()

        let beginEditTask = Task {
            await harness.model.beginEditServer(serverID: pair.server.id)
        }
        await harness.credentialStore.waitForSuspendedLoad()
        let replacementIdentity = TrustedHostIdentity(
            serverID: pair.server.id,
            host: "replacement.example.test",
            keyType: "ssh-ed25519",
            openSSHPublicKey: "ssh-ed25519 replacement-host-key",
            trustedAt: Date(timeIntervalSince1970: 456)
        )
        try saveTrustedHostIdentity(replacementIdentity, root: harness.trustedHostRoot)
        await harness.credentialStore.resumeSuspendedLoad()
        await beginEditTask.value

        harness.model.cancelSetup()

        let retainedIdentity = try XCTUnwrap(
            loadTrustedHostIdentities(root: harness.trustedHostRoot).first
        )
        XCTAssertEqual(retainedIdentity, replacementIdentity)
    }

    func testSuccessfulEditServerRetainsAcceptedUpdatedTrust() async throws {
        let pair = makePasswordBackedServer()
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity]
        )
        try await harness.credentialStore.saveCredential(
            .password("normal connection password"),
            identityID: pair.identity.id
        )
        let originalIdentity = TrustedHostIdentity(
            serverID: pair.server.id,
            host: pair.server.host,
            keyType: "ssh-ed25519",
            openSSHPublicKey: "ssh-ed25519 original-host-key",
            trustedAt: Date(timeIntervalSince1970: 123)
        )
        try saveTrustedHostIdentity(originalIdentity, root: harness.trustedHostRoot)
        await harness.model.load()
        let updatedChallenge = makeChangedHostKeyChallenge(
            serverID: pair.server.id,
            host: "replacement.example.test",
            trustedIdentity: originalIdentity,
            receivedOpenSSHPublicKey: "ssh-ed25519 cmVwbGFjZW1lbnQtaG9zdC1rZXk="
        )

        await harness.model.beginEditServer(serverID: pair.server.id)
        try harness.model.trustSetupHostKey(
            updatedChallenge,
            setupSessionID: harness.model.setupSessionID
        )
        await harness.model.saveAndConnect()

        XCTAssertEqual(harness.model.state, .library)
        let retainedIdentity = try XCTUnwrap(
            loadTrustedHostIdentities(root: harness.trustedHostRoot).first
        )
        XCTAssertEqual(retainedIdentity.serverID, pair.server.id)
        XCTAssertEqual(retainedIdentity.host, updatedChallenge.host)
        XCTAssertEqual(
            retainedIdentity.openSSHPublicKey,
            updatedChallenge.receivedOpenSSHPublicKey
        )
    }

    func testEditServerSaveSerializesConcurrentCancellation() async throws {
        let pair = makePasswordBackedServer()
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity]
        )
        try await harness.credentialStore.saveCredential(
            .password("normal connection password"),
            identityID: pair.identity.id
        )
        let originalIdentity = TrustedHostIdentity(
            serverID: pair.server.id,
            host: pair.server.host,
            keyType: "ssh-ed25519",
            openSSHPublicKey: "ssh-ed25519 original-host-key",
            trustedAt: Date(timeIntervalSince1970: 123)
        )
        try saveTrustedHostIdentity(originalIdentity, root: harness.trustedHostRoot)
        await harness.model.load()
        await harness.model.beginEditServer(serverID: pair.server.id)
        let replacementChallenge = makeChangedHostKeyChallenge(
            serverID: pair.server.id,
            host: "replacement.example.test",
            trustedIdentity: originalIdentity,
            receivedOpenSSHPublicKey: "ssh-ed25519 cmVwbGFjZW1lbnQtaG9zdC1rZXk="
        )
        try harness.model.trustSetupHostKey(
            replacementChallenge,
            setupSessionID: harness.model.setupSessionID
        )
        harness.model.updateDraft { draft in
            draft.host = replacementChallenge.host
        }
        await harness.credentialStore.suspendNextLoad()

        let saveTask = Task {
            await harness.model.saveAndConnect()
        }
        await harness.credentialStore.waitForSuspendedLoad()
        XCTAssertTrue(harness.model.isSetupActionInProgress)

        harness.model.cancelSetup()

        guard harness.model.connectionSetup != nil else {
            await harness.credentialStore.resumeSuspendedLoad()
            _ = await saveTask.value
            return XCTFail("expected save to retain ownership of setup")
        }
        XCTAssertEqual(
            try loadTrustedHostIdentities(root: harness.trustedHostRoot)
                .map(\.openSSHPublicKey),
            [replacementChallenge.receivedOpenSSHPublicKey]
        )

        await harness.credentialStore.resumeSuspendedLoad()
        _ = await saveTask.value

        XCTAssertFalse(harness.model.isSetupActionInProgress)
        let snapshot = try await harness.profileRepository.loadSnapshot()
        XCTAssertEqual(snapshot.server(id: pair.server.id)?.host, replacementChallenge.host)
        XCTAssertEqual(
            try loadTrustedHostIdentities(root: harness.trustedHostRoot)
                .map(\.openSSHPublicKey),
            [replacementChallenge.receivedOpenSSHPublicKey]
        )
    }

    func testPostCommitEditServerFailureCannotResumeAcrossConcurrentCancellation() async throws {
        let pair = makePasswordBackedServer()
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity]
        )
        try await harness.credentialStore.saveCredential(
            .password("normal connection password"),
            identityID: pair.identity.id
        )
        let originalIdentity = TrustedHostIdentity(
            serverID: pair.server.id,
            host: pair.server.host,
            keyType: "ssh-ed25519",
            openSSHPublicKey: "ssh-ed25519 original-host-key",
            trustedAt: Date(timeIntervalSince1970: 123)
        )
        try saveTrustedHostIdentity(originalIdentity, root: harness.trustedHostRoot)
        await harness.model.load()
        await harness.model.beginEditServer(serverID: pair.server.id)
        let replacementChallenge = makeChangedHostKeyChallenge(
            serverID: pair.server.id,
            host: "replacement.example.test",
            trustedIdentity: originalIdentity,
            receivedOpenSSHPublicKey: "ssh-ed25519 cmVwbGFjZW1lbnQtaG9zdC1rZXk="
        )
        try harness.model.trustSetupHostKey(
            replacementChallenge,
            setupSessionID: harness.model.setupSessionID
        )
        harness.model.updateDraft { draft in
            draft.host = replacementChallenge.host
        }
        await harness.profileRepository.suspendNextLoad(
            thenThrow: ConnectionProfileRepositoryError.missingServer(pair.server.id)
        )

        let saveTask = Task {
            await harness.model.saveAndConnect()
        }
        await harness.profileRepository.waitForSuspendedLoad()
        XCTAssertTrue(harness.model.isSetupActionInProgress)

        harness.model.cancelSetup()
        guard harness.model.connectionSetup != nil else {
            await harness.profileRepository.resumeSuspendedLoad()
            _ = await saveTask.value
            return XCTFail("expected save to retain ownership of setup")
        }

        await harness.profileRepository.resumeSuspendedLoad()
        _ = await saveTask.value

        XCTAssertFalse(harness.model.isSetupActionInProgress)
        guard case .failed = harness.model.state else {
            return XCTFail("expected the post-commit refresh failure")
        }
        let snapshot = try await harness.profileRepository.loadSnapshot()
        XCTAssertEqual(snapshot.server(id: pair.server.id)?.host, replacementChallenge.host)
        XCTAssertEqual(
            try loadTrustedHostIdentities(root: harness.trustedHostRoot)
                .map(\.openSSHPublicKey),
            [replacementChallenge.receivedOpenSSHPublicKey],
            "an older save failure must not consume a newer same-server trust snapshot"
        )
    }

    func testWorkspaceSetupCancellationPreservesAcceptedTrust() async throws {
        let pair = makePasswordBackedServer()
        let workspace = SavedWorkspace(serverID: pair.server.id, sessionName: "base")
        let harness = makeHarness(
            servers: [pair.server],
            workspaces: [workspace],
            identities: [pair.identity]
        )
        try await harness.credentialStore.saveCredential(
            .password("normal connection password"),
            identityID: pair.identity.id
        )
        let originalIdentity = TrustedHostIdentity(
            serverID: pair.server.id,
            host: pair.server.host,
            keyType: "ssh-ed25519",
            openSSHPublicKey: "ssh-ed25519 original-host-key",
            trustedAt: Date(timeIntervalSince1970: 123)
        )
        try saveTrustedHostIdentity(originalIdentity, root: harness.trustedHostRoot)
        await harness.model.load()

        harness.model.beginNewWorkspace(for: pair.server.id)
        let newWorkspaceChallenge = makeChangedHostKeyChallenge(
            serverID: pair.server.id,
            host: "new-workspace.example.test",
            trustedIdentity: originalIdentity,
            receivedOpenSSHPublicKey: "ssh-ed25519 bmV3LXdvcmtzcGFjZS1ob3N0LWtleQ=="
        )
        try harness.model.trustSetupHostKey(
            newWorkspaceChallenge,
            setupSessionID: harness.model.setupSessionID
        )
        harness.model.cancelSetup()

        let newWorkspaceIdentity = try XCTUnwrap(
            loadTrustedHostIdentities(root: harness.trustedHostRoot).first
        )
        await harness.model.beginEditWorkspace(
            serverID: pair.server.id,
            workspaceID: workspace.id
        )
        let editWorkspaceChallenge = makeChangedHostKeyChallenge(
            serverID: pair.server.id,
            host: "edit-workspace.example.test",
            trustedIdentity: newWorkspaceIdentity,
            receivedOpenSSHPublicKey: "ssh-ed25519 ZWRpdC13b3Jrc3BhY2UtaG9zdC1rZXk="
        )
        try harness.model.trustSetupHostKey(
            editWorkspaceChallenge,
            setupSessionID: harness.model.setupSessionID
        )
        harness.model.cancelSetup()

        XCTAssertEqual(harness.model.state, .library)
        let identities = try loadTrustedHostIdentities(root: harness.trustedHostRoot)
        XCTAssertEqual(identities.map(\.serverID), [pair.server.id])
        XCTAssertEqual(
            identities.map(\.openSSHPublicKey),
            [editWorkspaceChallenge.receivedOpenSSHPublicKey]
        )
    }

    func testSaveNewServerPersistsNoWorkspaceAndReturnsToLibrary() async throws {
        let verifier = RecordingSSHAccessVerifier(results: [.success(())])
        let discoverer = RecordingTmuxSessionDiscoverer(results: [.success(["base", "ops"])])
        let harness = makeHarness(
            tmuxSessionDiscoverer: { target, _, _ in
                try await discoverer.discover(target)
            },
            sshAccessVerifier: { target, _, _ in
                try await verifier.verify(target)
            }
        )
        await harness.model.load()
        harness.model.beginNewServer()
        harness.model.updateDraft { draft in
            draft.displayName = "Example Server"
            draft.host = "server.example.com"
            draft.port = "22"
            draft.username = "demo"
            draft.password = "demo-password"
        }

        let savedServerID = await harness.model.saveAndConnect()
        let serverID = try XCTUnwrap(savedServerID)

        let snapshot = try await harness.profileRepository.loadSnapshot()
        let server = try XCTUnwrap(snapshot.server(id: serverID))
        let identity = try XCTUnwrap(snapshot.identities.first)
        let savedCredential = try await harness.credentialStore.loadCredential(identityID: identity.id)
        XCTAssertEqual(harness.model.state, .library)
        XCTAssertTrue(harness.model.activeSessions.isEmpty)
        XCTAssertEqual(server.displayName, "Example Server")
        XCTAssertEqual(snapshot.servers, [server])
        XCTAssertTrue(snapshot.workspaces.isEmpty)
        XCTAssertEqual(snapshot.identities, [identity])
        XCTAssertEqual(server.identityID, identity.id)
        XCTAssertEqual(identity.name, "Example Server")
        XCTAssertEqual(identity.authenticationKind, .password)
        XCTAssertEqual(savedCredential, .password("demo-password"))
        // Discovery runs after the server is saved, not as its verification.
        let didDiscover = await waitUntil {
            harness.model.sessionDiscovery(for: serverID).tmux.sessionNames == ["base", "ops"]
        }
        XCTAssertTrue(didDiscover)
        let verifiedTargets = await verifier.targets()
        let verifiedTarget = try XCTUnwrap(verifiedTargets.first)
        XCTAssertEqual(verifiedTarget.server, server)
        XCTAssertEqual(verifiedTarget.sshAuth.username, "demo")
        XCTAssertEqual(verifiedTarget.sshAuth.credential, .password("demo-password"))
    }

    func testNewServerWithoutTmuxIsSaved() async throws {
        let discoverer = RecordingTmuxSessionDiscoverer(
            results: [
                .failure(
                    RemoteProgramFailure.notFound
                ),
            ]
        )
        let harness = makeHarness(
            tmuxSessionDiscoverer: { target, _, _ in
                try await discoverer.discover(target)
            }
        )
        await harness.model.load()
        harness.model.beginNewServer()
        harness.model.updateDraft { draft in
            draft.displayName = "Herdr Only"
            draft.host = "server.example.com"
            draft.port = "22"
            draft.username = "demo"
            draft.password = "demo-password"
        }

        let savedServerID = await harness.model.saveAndConnect()

        let serverID = try XCTUnwrap(savedServerID)
        XCTAssertEqual(harness.model.state, .library)
        let snapshot = try await harness.profileRepository.loadSnapshot()
        XCTAssertNotNil(snapshot.server(id: serverID))
        let discoveryFailed = await waitUntil {
            harness.model.sessionDiscovery(for: serverID).tmux.phase == .failed
        }
        XCTAssertTrue(discoveryFailed)
        XCTAssertEqual(
            harness.model.sessionDiscovery(for: serverID).tmux.problem,
            .notFound
        )
    }

    func testDiscoveryFailureOtherThanTmuxStaysGeneric() async throws {
        let pair = makePasswordBackedServer()
        let discoverer = RecordingTmuxSessionDiscoverer(
            results: [.failure(SSHAccessVerificationError.commandFailed(status: 1))]
        )
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity],
            tmuxSessionDiscoverer: { target, _, _ in
                try await discoverer.discover(target)
            }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()

        let discoveryFailed = await waitUntil {
            harness.model.sessionDiscovery(for: pair.server.id).tmux.phase == .failed
        }
        XCTAssertTrue(discoveryFailed)
        XCTAssertNil(harness.model.sessionDiscovery(for: pair.server.id).tmux.problem)
    }

    func testNewServerVerificationFailureKeepsDraftWithoutPersistingProfile() async throws {
        let harness = makeHarness(
            sshAccessVerifier: { _, _, _ in
                throw SSHAccessVerificationError.commandFailed(status: 1)
            }
        )
        await harness.model.load()
        harness.model.beginNewServer()
        harness.model.updateDraft { draft in
            draft.displayName = "Example Server"
            draft.host = "server.example.com"
            draft.port = "22"
            draft.username = "demo"
            draft.password = "demo-password"
        }

        let savedServerID = await harness.model.saveAndConnect()
        XCTAssertNil(savedServerID)

        let setup = try XCTUnwrap(harness.model.connectionSetup)
        XCTAssertEqual(setup.draft.displayName, "Example Server")
        XCTAssertEqual(
            setup.submissionIssue,
            .verificationFailed(
                "The server accepted the login but couldn't run a command (exit status 1)."
            )
        )
        let snapshot = try await harness.profileRepository.loadSnapshot()
        let credentials = await harness.credentialStore.credentialsSnapshot()
        XCTAssertEqual(snapshot, .empty)
        XCTAssertEqual(credentials, [:])
    }

    /// A key made on this device that can't sign fails before the server sees it, so Add Server says what's wrong
    /// with the key, not that the server rejected it.
    func testNewServerWithADeviceKeyThatCantSignSaysWhyNotThatTheServerRejectedIt() async throws {
        let key = SecureEnclaveSSHKey(representation: Data([1]), publicKey: P256.Signing.PrivateKey().publicKey.x963Representation)
        let harness = makeHarness(
            sshAccessVerifier: { _, _, _ in
                throw SecureEnclaveSSHError.keyUnusable
            }
        )
        await harness.model.load()
        harness.model.beginNewServer()
        harness.model.updateDraft { draft in
            draft.displayName = "Example Server"
            draft.host = "server.example.com"
            draft.port = "22"
            draft.username = "demo"
            draft.authenticationKind = .privateKey
            draft.secureEnclaveKey = key
        }

        let savedServerID = await harness.model.saveAndConnect()

        XCTAssertNil(savedServerID)
        XCTAssertEqual(
            harness.model.connectionSetup?.submissionIssue,
            .verificationFailed(SecureEnclaveSSHError.keyUnusable.localizedDescription)
        )
    }

    /// An imported key that can't be read fails before the server sees it, so Add Server says so, not that the
    /// server rejected it.
    func testNewServerWithAKeyThatCantBeReadSaysWhyNotThatTheServerRejectedIt() async throws {
        let unreadable = SSHPrivateKeyUnreadableError(underlying: CocoaError(.coderReadCorrupt), isEncrypted: true)
        let harness = makeHarness(sshAccessVerifier: { _, _, _ in throw unreadable })
        await harness.model.load()
        harness.model.beginNewServer()
        harness.model.updateDraft { draft in
            draft.displayName = "Example Server"
            draft.host = "server.example.com"
            draft.port = "22"
            draft.username = "demo"
            draft.authenticationKind = .privateKey
            draft.privateKeyPEM = makePublicKeyInstallDraft().privateKeyPEM
        }

        let savedServerID = await harness.model.saveAndConnect()

        XCTAssertNil(savedServerID)
        XCTAssertEqual(
            harness.model.connectionSetup?.submissionIssue,
            .verificationFailed(unreadable.localizedDescription)
        )
    }

    /// Add Server says what the session's panel says about a failure whose cause Remux knows, with the server's name
    /// from the form.
    func testNewServerThatCantBeReachedSaysWhyAsThePanelDoes() async throws {
        let errors: [any Error] = [
            RemuxSSHConnectError.unreachable(underlying: IOError(errnoCode: ECONNREFUSED, reason: "connect")),
            RemuxSSHConnectError.unreachable(underlying: IOError(errnoCode: ETIMEDOUT, reason: "connect")),
            RemuxSSHConnectError.noSSHResponse,
            SecureEnclaveSSHError.keyUnusable,
        ]
        for error in errors {
            let harness = makeHarness(sshAccessVerifier: { _, _, _ in throw error })
            await harness.model.load()
            harness.model.beginNewServer()
            harness.model.updateDraft { draft in
                draft.displayName = "Example Server"
                draft.host = "server.example.com"
                draft.port = "22"
                draft.username = "demo"
                draft.authenticationKind = .password
                draft.password = "secret"
            }

            let savedServerID = await harness.model.saveAndConnect()

            let panel = GhosttyRepairPanelContent(
                reason: GhosttyTerminalDisconnectReasonClassifier.transportStartFailure(error),
                sessionName: "",
                serverName: "Example Server"
            )
            XCTAssertNil(savedServerID, "\(error)")
            XCTAssertEqual(
                harness.model.connectionSetup?.submissionIssue,
                .verificationFailed(panel.message),
                "\(error)"
            )
        }
    }

    func testNewServerHostKeyTrustRetriesVerificationBeforePersistence() async throws {
        let verifier = RecordingSSHAccessVerifier(results: [])
        let discoverer = RecordingTmuxSessionDiscoverer(results: [.success(["base"])])
        let harness = makeHarness(
            tmuxSessionDiscoverer: { target, _, _ in
                try await discoverer.discover(target)
            },
            sshAccessVerifier: { target, _, _ in
                try await verifier.verify(target)
            }
        )
        await harness.model.load()
        harness.model.beginNewServer()
        let serverID = try setupDraft(from: harness.model).serverID
        let challenge = makeHostKeyChallenge(
            serverID: serverID,
            host: "server.example.com"
        )
        await verifier.appendResults([
            .failure(TrustedHostStoreError.hostKeyTrustRequired(challenge)),
            .success(()),
        ])
        harness.model.updateDraft { draft in
            draft.displayName = "Example Server"
            draft.host = challenge.host
            draft.port = "22"
            draft.username = "demo"
            draft.password = "demo-password"
        }

        let firstSaveResult = await harness.model.saveAndConnect()
        XCTAssertNil(firstSaveResult)
        XCTAssertEqual(
            harness.model.connectionSetup?.submissionIssue,
            .hostKeyTrustRequired(challenge)
        )
        let snapshotBeforeTrust = try await harness.profileRepository.loadSnapshot()
        XCTAssertEqual(snapshotBeforeTrust, .empty)

        XCTAssertTrue(
            harness.model.trustNewServerHostKey(
                challenge,
                setupSessionID: harness.model.setupSessionID
            )
        )
        let savedServerID = await harness.model.saveAndConnect()

        XCTAssertEqual(savedServerID, serverID)
        let verifiedTargets = await verifier.targets()
        XCTAssertEqual(verifiedTargets.count, 2)
        let didDiscover = await waitUntil {
            harness.model.sessionDiscovery(for: serverID).tmux.sessionNames == ["base"]
        }
        XCTAssertTrue(didDiscover)
    }

    func testNewServerPersistenceFailureKeepsDraftAndTrustUntilCancel() async throws {
        let verifier = RecordingSSHAccessVerifier(results: [])
        let harness = makeHarness(
            sshAccessVerifier: { target, _, _ in
                try await verifier.verify(target)
            }
        )
        await harness.model.load()
        harness.model.beginNewServer()
        let serverID = try setupDraft(from: harness.model).serverID
        let challenge = makeHostKeyChallenge(
            serverID: serverID,
            host: "server.example.com"
        )
        await verifier.appendResults([
            .failure(TrustedHostStoreError.hostKeyTrustRequired(challenge)),
            .success(()),
        ])
        harness.model.updateDraft { draft in
            draft.displayName = "Example Server"
            draft.host = challenge.host
            draft.port = "22"
            draft.username = "demo"
            draft.password = "demo-password"
        }
        let submittedDraft = try setupDraft(from: harness.model)

        _ = await harness.model.saveAndConnect()
        XCTAssertTrue(
            harness.model.trustNewServerHostKey(
                challenge,
                setupSessionID: harness.model.setupSessionID
            )
        )
        await harness.profileRepository.failNextSaveServer(
            with: ConnectionProfileRepositoryError.missingServer(serverID)
        )

        let saveResult = await harness.model.saveAndConnect()

        XCTAssertNil(saveResult)
        XCTAssertEqual(harness.model.state, .library)
        XCTAssertEqual(harness.model.connectionSetup?.draft, submittedDraft)
        XCTAssertEqual(harness.model.connectionSetup?.submissionIssue, .saveFailed)
        let snapshot = try await harness.profileRepository.loadSnapshot()
        let credentials = await harness.credentialStore.credentialsSnapshot()
        XCTAssertEqual(snapshot, .empty)
        XCTAssertEqual(credentials, [:])
        XCTAssertEqual(
            try loadTrustedHostIdentities(root: harness.trustedHostRoot).map(\.serverID),
            [serverID]
        )

        harness.model.cancelSetup()

        XCTAssertNil(harness.model.connectionSetup)
        XCTAssertEqual(try loadTrustedHostIdentities(root: harness.trustedHostRoot), [])
    }

    func testSaveNewServerPersistsNoneAuthenticationWithoutCredential() async throws {
        let verifier = RecordingSSHAccessVerifier(results: [.success(())])
        let harness = makeHarness(
            sshAccessVerifier: { target, _, _ in
                try await verifier.verify(target)
            }
        )
        await harness.model.load()
        harness.model.beginNewServer()
        harness.model.updateDraft { draft in
            draft.displayName = "Tailscale Server"
            draft.host = "100.64.0.1"
            draft.port = "22"
            draft.username = "demo"
            draft.authenticationKind = .none
            draft.password = ""
            draft.sessionName = "base"
        }

        let savedServerID = await harness.model.saveAndConnect()
        let serverID = try XCTUnwrap(savedServerID)

        let snapshot = try await harness.profileRepository.loadSnapshot()
        let identity = try XCTUnwrap(snapshot.identities.first)
        let savedCredential = try await harness.credentialStore.loadCredential(identityID: identity.id)
        let verifiedTargets = await verifier.targets()
        let verifiedTarget = try XCTUnwrap(verifiedTargets.first)
        XCTAssertEqual(harness.model.state, .library)
        XCTAssertTrue(harness.model.activeSessions.isEmpty)
        XCTAssertEqual(snapshot.server(id: serverID)?.identityID, identity.id)
        XCTAssertTrue(snapshot.workspaces.isEmpty)
        XCTAssertEqual(identity.authenticationKind, .none)
        XCTAssertNil(savedCredential)
        XCTAssertEqual(verifiedTarget.sshAuth.credential, .none)
    }

    func testSaveNewServerPersistsEnclaveReferenceAndPublicKeyMetadata() async throws {
        let key = SecureEnclaveSSHKey(representation: Data([1]), publicKey: P256.Signing.PrivateKey().publicKey.x963Representation)
        let credential = SSHPrivateKeyCredential(privateKeyPEM: "", secureEnclaveKey: key)
        let verifier = RecordingSSHAccessVerifier(results: [.success(())])
        let harness = makeHarness(
            sshAccessVerifier: { target, _, _ in
                try await verifier.verify(target)
            }
        )
        await harness.model.load()
        harness.model.beginNewServer()
        harness.model.updateDraft { draft in
            draft.displayName = "Tailscale Server"
            draft.host = "100.64.0.1"
            draft.port = "22"
            draft.username = "demo"
            draft.authenticationKind = .privateKey
            draft.secureEnclaveKey = key
            draft.password = ""
            draft.sessionName = "base"
        }

        let savedServerID = await harness.model.saveAndConnect()
        let serverID = try XCTUnwrap(savedServerID)

        let snapshot = try await harness.profileRepository.loadSnapshot()
        let identity = try XCTUnwrap(snapshot.identities.first)
        let savedCredential = try await harness.credentialStore.loadCredential(identityID: identity.id)
        let verifiedTargets = await verifier.targets()
        let verifiedTarget = try XCTUnwrap(verifiedTargets.first)
        XCTAssertEqual(harness.model.state, .library)
        XCTAssertTrue(harness.model.activeSessions.isEmpty)
        XCTAssertEqual(snapshot.server(id: serverID)?.identityID, identity.id)
        XCTAssertTrue(snapshot.workspaces.isEmpty)
        XCTAssertEqual(identity.authenticationKind, .privateKey)
        XCTAssertEqual(identity.publicFingerprint, try key.inspect().publicFingerprint)
        XCTAssertEqual(savedCredential, .privateKey(credential))
        XCTAssertEqual(verifiedTarget.sshAuth.credential, .privateKey(credential))
        let draft = TmuxConnectionDraft(server: verifiedTarget.server, workspace: verifiedTarget.workspace, identity: identity, credential: savedCredential)
        let installTarget = try harness.model.publicKeyInstallTarget(for: draft)
        XCTAssertEqual(installTarget.privateKey, credential)
        XCTAssertEqual(installTarget.publicKeyLine, try key.inspect().publicKeyLine)
    }

    /// A session whose saved key isn't on this device, as after moving to a new one, opens Edit Server to add a
    /// key instead of failing the app.
    func testOpeningASessionWhoseKeyIsMissingOpensEditServer() async throws {
        let identity = SSHIdentity(name: "Mac mini", authenticationKind: .privateKey)
        let server = SavedServer(displayName: "Mac mini", host: "mac-mini.local", username: "test", identityID: identity.id)
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let harness = makeHarness(servers: [server], workspaces: [workspace], identities: [identity])

        await harness.model.load()
        await harness.model.connect(to: workspace.id)

        XCTAssertEqual(harness.model.state, .library)
        guard case .editServer(let serverID, let reconnectWorkspaceID)? = harness.model.connectionSetup?.mode else {
            return XCTFail("expected Edit Server, got \(String(describing: harness.model.connectionSetup?.mode))")
        }
        XCTAssertEqual(serverID, server.id)
        XCTAssertEqual(reconnectWorkspaceID, workspace.id)
        XCTAssertEqual(harness.model.connectionSetup?.draft.authenticationKind, .privateKey)
        XCTAssertNil(harness.model.connectionSetup?.draft.secureEnclaveKey)
        XCTAssertEqual(harness.model.connectionSetup?.draft.privateKeyPEM, "")
    }

    func testLoadWithSavedProfileShowsLibraryInsteadOfAutoOpeningTerminal() async throws {
        let server = SavedServer(
            displayName: "Build Host",
            host: "build.example.test",
            username: "builder"
        )
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let harness = makeHarness(servers: [server], workspaces: [workspace])
        try await harness.credentialHelper.savePassword("demo-password", for: server.id)

        await harness.model.load()

        XCTAssertEqual(harness.model.state, .library)
        XCTAssertEqual(harness.model.activeSessions, [])
        XCTAssertEqual(harness.model.library.workspaces, [workspace])
    }

    func testLoadPrewarmsLatestSSHWorkspacePerRecentServer() async throws {
        let now = Date()
        let firstServer = SavedServer(
            displayName: "Build Host",
            host: "build.example.test",
            username: "builder"
        )
        let secondServer = SavedServer(
            displayName: "Logs Host",
            host: "logs.example.test",
            username: "logger"
        )
        let olderFirstWorkspace = SavedWorkspace(
            serverID: firstServer.id,
            sessionName: "older",
            lastOpenedAt: now.addingTimeInterval(-120)
        )
        let newestFirstWorkspace = SavedWorkspace(
            serverID: firstServer.id,
            sessionName: "newest",
            lastOpenedAt: now
        )
        let secondWorkspace = SavedWorkspace(
            serverID: secondServer.id,
            sessionName: "logs",
            lastOpenedAt: now.addingTimeInterval(-30)
        )
        let prewarmer = RecordingSSHConnectionPrewarmer()
        let transportFactory = RecordingRootTransportFactory()
        let harness = makeHarness(
            servers: [firstServer, secondServer],
            workspaces: [
                olderFirstWorkspace,
                newestFirstWorkspace,
                secondWorkspace,
            ],
            transportFactory: { target, trustedHostStore, sshConnectionPool in
                _ = sshConnectionPool
                return transportFactory.makeTransport(
                    target: target,
                    trustedHostStore: trustedHostStore
                )
            },
            sshConnectionPrewarmer: { target, _, _ in
                prewarmer.record(target)
            }
        )
        try await harness.credentialHelper.savePassword("first-secret", for: firstServer.id)
        try await harness.credentialHelper.savePassword("second-secret", for: secondServer.id)

        await harness.model.load()

        let didPrewarm = await waitUntil {
            prewarmer.targets.count == 2
        }
        XCTAssertTrue(didPrewarm)

        let targets = prewarmer.targets
        XCTAssertEqual(Set(targets.map(\.server.id)), Set([firstServer.id, secondServer.id]))
        XCTAssertTrue(targets.contains { $0.workspace.id == newestFirstWorkspace.id })
        XCTAssertFalse(targets.contains { $0.workspace.id == olderFirstWorkspace.id })

        let didPrepareTransports = await waitUntil {
            transportFactory.events.filter { event in
                if case .prepared = event { return true }
                return false
            }.count == 2
        }
        XCTAssertTrue(didPrepareTransports)
        XCTAssertEqual(
            Set(transportFactory.targets.map(\.workspace.id)),
            Set([newestFirstWorkspace.id, secondWorkspace.id])
        )
    }

    func testLibraryPrewarmSkipsServersWithActiveSessions() async throws {
        let now = Date()
        let activePasswordBackedServer = makePasswordBackedServer(
            displayName: "Active Host",
            host: "active.example.test",
            username: "active"
        )
        let secondPasswordBackedServer = makePasswordBackedServer(
            displayName: "Second Host",
            host: "second.example.test",
            username: "second"
        )
        let activeServer = activePasswordBackedServer.server
        let secondServer = secondPasswordBackedServer.server
        let activeWorkspace = SavedWorkspace(
            serverID: activeServer.id,
            sessionName: "active",
            lastOpenedAt: now
        )
        let secondWorkspace = SavedWorkspace(
            serverID: secondServer.id,
            sessionName: "second",
            lastOpenedAt: now.addingTimeInterval(-10)
        )
        let prewarmer = RecordingSSHConnectionPrewarmer()
        let transportFactory = RecordingRootTransportFactory()
        let harness = makeHarness(
            servers: [activeServer],
            workspaces: [activeWorkspace],
            identities: [activePasswordBackedServer.identity],
            transportFactory: { target, trustedHostStore, sshConnectionPool in
                _ = sshConnectionPool
                return transportFactory.makeTransport(
                    target: target,
                    trustedHostStore: trustedHostStore
                )
            },
            sshConnectionPrewarmer: { target, _, _ in
                prewarmer.record(target)
            }
        )
        try await harness.credentialStore.saveCredential(
            .password("active-secret"),
            identityID: activePasswordBackedServer.identity.id
        )

        await harness.model.load()
        let didInitialPrewarm = await waitUntil {
            prewarmer.targets.count == 1
                && transportFactory.events.filter { event in
                    if case .prepared = event { return true }
                    return false
                }.count == 1
        }
        XCTAssertTrue(didInitialPrewarm)

        await harness.model.connect(to: activeWorkspace.id)
        XCTAssertEqual(harness.model.activeSessions.first?.target.server.id, activeServer.id)
        prewarmer.reset()
        transportFactory.reset()
        try await harness.profileRepository.saveProfile(
            server: secondServer,
            workspace: secondWorkspace
        )
        try await harness.profileRepository.saveIdentity(secondPasswordBackedServer.identity)
        try await harness.credentialStore.saveCredential(
            .password("second-secret"),
            identityID: secondPasswordBackedServer.identity.id
        )

        await harness.model.showLibrary()

        let didPrewarmInactiveServers = await waitUntil {
            prewarmer.targets.count == 1
                && transportFactory.targets.map(\.server.id) == [secondServer.id]
        }
        XCTAssertTrue(didPrewarmInactiveServers)

        XCTAssertEqual(
            Set(prewarmer.targets.map(\.server.id)),
            Set([secondServer.id])
        )
        XCTAssertFalse(prewarmer.targets.contains { $0.server.id == activeServer.id })
        XCTAssertEqual(
            Set(transportFactory.targets.map(\.server.id)),
            Set([secondServer.id])
        )
        XCTAssertFalse(transportFactory.targets.contains { $0.server.id == activeServer.id })
    }

    func testInFlightLibraryPrewarmDoesNotPrepareAfterActivation() async throws {
        let server = SavedServer(
            displayName: "Build Host",
            host: "build.example.test",
            username: "builder"
        )
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let prewarmer = SuspendingSSHConnectionPrewarmer()
        let transportFactory = RecordingRootTransportFactory()
        let harness = makeHarness(
            servers: [server],
            workspaces: [workspace],
            transportFactory: { target, trustedHostStore, sshConnectionPool in
                _ = sshConnectionPool
                return transportFactory.makeTransport(
                    target: target,
                    trustedHostStore: trustedHostStore
                )
            },
            sshConnectionPrewarmer: { target, _, _ in
                await prewarmer.recordAndSuspend(target)
            }
        )
        try await harness.credentialHelper.savePassword("secret", for: server.id)

        await harness.model.load()
        let didStartLibraryPrewarm = await waitUntil {
            prewarmer.targets.map(\.workspace.id) == [workspace.id]
        }
        XCTAssertTrue(didStartLibraryPrewarm)

        await harness.model.connect(to: workspace.id)
        let didPrepareActivation = await waitUntil {
            transportFactory.preparedIDs.count == 1
        }
        XCTAssertTrue(didPrepareActivation)

        prewarmer.resumeAll()
        try? await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(transportFactory.targets.map(\.workspace.id), [workspace.id])
        XCTAssertEqual(transportFactory.preparedIDs.count, 1)
    }

    func testInFlightLibraryPrewarmDoesNotPrepareStaleTargetAfterServerEdit() async throws {
        let passwordBackedServer = makePasswordBackedServer()
        let server = passwordBackedServer.server
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let prewarmer = SuspendingSSHConnectionPrewarmer()
        let transportFactory = RecordingRootTransportFactory()
        let harness = makeHarness(
            servers: [server],
            workspaces: [workspace],
            identities: [passwordBackedServer.identity],
            transportFactory: { target, trustedHostStore, sshConnectionPool in
                _ = sshConnectionPool
                return transportFactory.makeTransport(
                    target: target,
                    trustedHostStore: trustedHostStore
                )
            },
            sshConnectionPrewarmer: { target, _, _ in
                await prewarmer.recordAndSuspend(target)
            }
        )
        try await harness.credentialStore.saveCredential(
            .password("secret"),
            identityID: passwordBackedServer.identity.id
        )
        try await harness.credentialHelper.savePassword("secret", for: server.id)

        await harness.model.load()
        let didStartLibraryPrewarm = await waitUntil {
            prewarmer.targets.map(\.workspace.id) == [workspace.id]
        }
        XCTAssertTrue(didStartLibraryPrewarm)

        await harness.model.beginEditServer(serverID: server.id)
        harness.model.updateDraft { draft in
            draft.host = "new-build.example.test"
            draft.password = "new-secret"
        }
        await harness.model.saveAndConnect()
        XCTAssertEqual(harness.model.state, .library)

        // Saving also starts a prewarm of the edited server, which may already be suspended; only the
        // one started before the edit is resumed here.
        prewarmer.resume { $0.server.host == server.host }
        try? await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(transportFactory.targets, [])

        let didStartEditedServerPrewarm = await waitUntil {
            prewarmer.targets.map(\.server.host) == [server.host, "new-build.example.test"]
        }
        XCTAssertTrue(didStartEditedServerPrewarm)
        prewarmer.resumeAll()
        let didPrepareEditedServer = await waitUntil { transportFactory.preparedIDs.count == 1 }
        XCTAssertTrue(didPrepareEditedServer)
        XCTAssertEqual(transportFactory.targets.map(\.server.host), ["new-build.example.test"])
    }

    func testInFlightLibraryPrewarmDoesNotPrepareAfterSettingsChange() async throws {
        let server = SavedServer(
            displayName: "Build Host",
            host: "build.example.test",
            username: "builder"
        )
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let prewarmer = SuspendingSSHConnectionPrewarmer()
        let transportFactory = RecordingRootTransportFactory()
        let harness = makeHarness(
            servers: [server],
            workspaces: [workspace],
            transportFactory: { target, trustedHostStore, sshConnectionPool in
                _ = sshConnectionPool
                return transportFactory.makeTransport(
                    target: target,
                    trustedHostStore: trustedHostStore
                )
            },
            sshConnectionPrewarmer: { target, _, _ in
                await prewarmer.recordAndSuspend(target)
            }
        )
        try await harness.credentialHelper.savePassword("secret", for: server.id)

        await harness.model.load()
        let didStartLibraryPrewarm = await waitUntil {
            prewarmer.targets.map(\.workspace.id) == [workspace.id]
        }
        XCTAssertTrue(didStartLibraryPrewarm)

        await harness.model.updateTerminalSettings { settings in
            settings.fontSize = TerminalSettings.defaultExplicitFontSize
        }
        XCTAssertEqual(harness.model.state, .library)

        prewarmer.resumeAll()
        try? await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(transportFactory.targets, [])
    }

    func testActivationClosesPassivePreparedTransportsForSameServer() async throws {
        let now = Date()
        let server = SavedServer(
            displayName: "Build Host",
            host: "build.example.test",
            username: "builder"
        )
        let warmedWorkspace = SavedWorkspace(
            serverID: server.id,
            sessionName: "warmed",
            lastOpenedAt: now
        )
        let activatedWorkspace = SavedWorkspace(
            serverID: server.id,
            sessionName: "activated",
            lastOpenedAt: now.addingTimeInterval(-60)
        )
        let prewarmer = RecordingSSHConnectionPrewarmer()
        let transportFactory = RecordingRootTransportFactory()
        let harness = makeHarness(
            servers: [server],
            workspaces: [warmedWorkspace, activatedWorkspace],
            transportFactory: { target, trustedHostStore, sshConnectionPool in
                _ = sshConnectionPool
                return transportFactory.makeTransport(
                    target: target,
                    trustedHostStore: trustedHostStore
                )
            },
            sshConnectionPrewarmer: { target, _, _ in
                prewarmer.record(target)
            }
        )
        try await harness.credentialHelper.savePassword("secret", for: server.id)

        await harness.model.load()
        let didPrepareWarmedWorkspace = await waitUntil {
            prewarmer.targets.map(\.workspace.id) == [warmedWorkspace.id]
                && transportFactory.events.filter { event in
                    if case .prepared = event { return true }
                    return false
                }.count == 1
        }
        XCTAssertTrue(didPrepareWarmedWorkspace)
        let warmedTransportID = try XCTUnwrap(transportFactory.createdIDs.first)

        await harness.model.connect(to: activatedWorkspace.id)

        let didCloseWarmedAndPrepareActivated = await waitUntil {
            transportFactory.events.contains(.closed(warmedTransportID))
                && transportFactory.targets.map(\.workspace.id).contains(activatedWorkspace.id)
                && transportFactory.preparedIDs.count == 2
        }
        XCTAssertTrue(didCloseWarmedAndPrepareActivated)

        // The activated transport was claimed by the model itself; a
        // later request creates a fresh one.
        let activeTarget = try XCTUnwrap(harness.model.activeSessions.first?.target)
        XCTAssertEqual(activeTarget.workspace.id, activatedWorkspace.id)
        let activatedTransportID = try XCTUnwrap(transportFactory.createdIDs.last)
        let fresh = harness.model.makeTransport(for: activeTarget)
        let freshTransport = try XCTUnwrap(fresh as? RecordingRootTmuxControlTransport)
        XCTAssertNotEqual(freshTransport.id, activatedTransportID)
    }

    func testBeginNewWorkspaceUsesExistingServerAndLeavesSessionNameForUserInput() async throws {
        let passwordBackedServer = makePasswordBackedServer()
        let server = passwordBackedServer.server
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let harness = makeHarness(
            servers: [server],
            workspaces: [workspace],
            identities: [passwordBackedServer.identity]
        )
        try await harness.credentialStore.saveCredential(
            .password("demo-password"),
            identityID: passwordBackedServer.identity.id
        )
        await harness.model.load()
        await harness.model.showLibrary()

        XCTAssertTrue(harness.model.beginNewWorkspace(for: server.id))

        guard let setup = harness.model.connectionSetup else {
            XCTFail("expected setup state")
            return
        }

        XCTAssertEqual(harness.model.state, .library)
        XCTAssertEqual(setup.draft.displayName, server.displayName)
        XCTAssertEqual(setup.draft.host, server.host)
        XCTAssertEqual(setup.draft.username, server.username)
        XCTAssertEqual(setup.draft.sessionName, "")
        XCTAssertEqual(setup.validation, .empty)
        XCTAssertEqual(setup.mode, .newWorkspace(server.id))
    }

    /// A new session starts on the kind last opened on its server, and a Herdr one on Herdr's default
    /// name.
    func testBeginNewWorkspaceStartsOnTheServersLastUsedKind() async throws {
        let passwordBackedServer = makePasswordBackedServer()
        let server = passwordBackedServer.server
        let other = SavedServer(displayName: "Other", host: "other.example.com", username: "demo", identityID: UUID())
        let harness = makeHarness(
            servers: [server, other],
            workspaces: [
                SavedWorkspace(serverID: server.id, sessionName: "build", lastOpenedAt: Date(timeIntervalSince1970: 100)),
                SavedWorkspace(
                    serverID: server.id,
                    backend: .herdr,
                    sessionName: "agents",
                    lastOpenedAt: Date(timeIntervalSince1970: 200)
                ),
                SavedWorkspace(serverID: other.id, sessionName: "main", lastOpenedAt: Date(timeIntervalSince1970: 300)),
            ],
            identities: [passwordBackedServer.identity]
        )
        await harness.model.load()
        await harness.model.showLibrary()

        XCTAssertTrue(harness.model.beginNewWorkspace(for: server.id))
        let herdr = try XCTUnwrap(harness.model.connectionSetup?.draft)
        XCTAssertEqual(herdr.backend, .herdr)
        XCTAssertEqual(herdr.sessionName, "default")
        harness.model.cancelSetup()

        XCTAssertTrue(harness.model.beginNewWorkspace(for: other.id))
        let tmux = try XCTUnwrap(harness.model.connectionSetup?.draft)
        XCTAssertEqual(tmux.backend, .tmux)
        XCTAssertEqual(tmux.sessionName, "")
    }

    /// On a computer whose core hasn't listed its sessions New Session makes no Herdr core session, so one opened last
    /// doesn't choose its kind: the kind it makes that was opened last does, else tmux. A saved space's form, which
    /// could never save, doesn't open.
    func testAHerdrCoreSpaceNeitherStartsNewSessionOnItsKindNorOpensAnEditForm() async throws {
        let passwordBackedServer = makePasswordBackedServer()
        let server = passwordBackedServer.server
        let other = SavedServer(displayName: "Other", host: "other.example.com", username: "demo", identityID: UUID())
        let core = HerdrCoreSessionID(core: "c1", place: .space("s1"))
        let space = SavedWorkspace(
            serverID: server.id,
            backend: .herdrCore,
            sessionName: "work",
            core: core,
            lastOpenedAt: Date(timeIntervalSince1970: 300)
        )
        let harness = makeHarness(
            servers: [server, other],
            workspaces: [
                SavedWorkspace(serverID: server.id, sessionName: "build", lastOpenedAt: Date(timeIntervalSince1970: 100)),
                SavedWorkspace(
                    serverID: server.id,
                    backend: .herdr,
                    sessionName: "agents",
                    lastOpenedAt: Date(timeIntervalSince1970: 200)
                ),
                space,
                SavedWorkspace(
                    serverID: other.id,
                    backend: .herdrCore,
                    sessionName: "work",
                    core: core,
                    lastOpenedAt: Date(timeIntervalSince1970: 400)
                ),
            ],
            identities: [passwordBackedServer.identity]
        )
        await harness.model.load()
        await harness.model.showLibrary()

        XCTAssertTrue(harness.model.beginNewWorkspace(for: server.id))
        XCTAssertEqual(harness.model.connectionSetup?.draft.backend, .herdr)
        harness.model.cancelSetup()
        XCTAssertTrue(harness.model.beginNewWorkspace(for: other.id))
        XCTAssertEqual(harness.model.connectionSetup?.draft.backend, .tmux)
        harness.model.cancelSetup()

        await harness.model.beginEditWorkspace(serverID: server.id, workspaceID: space.id)
        XCTAssertNil(harness.model.connectionSetup)
    }

    /// Once the computer's core has listed its sessions, New Session offers Herdr core, and a core session opened last
    /// chooses it. Start with no name, from no core session, makes a space in the home folder called `~`; once core
    /// lists its terminal running, the sheet closes and the space opens. From inside that session, the next starts
    /// where its terminal is now, called by that folder, as the sheet opens over it.
    func testNewSessionStartsAHerdrCoreSessionOnAComputerThatRunsCore() async throws {
        let pair = makePasswordBackedServer()
        let transports = HerdrCoreTransports()
        let space = SavedWorkspace(
            serverID: pair.server.id, backend: .herdrCore, sessionName: "work",
            core: HerdrCoreSessionID(core: "c1", place: .space("s1")), lastOpenedAt: Date(timeIntervalSince1970: 300)
        )
        let harness = makeHarness(
            servers: [pair.server],
            workspaces: [SavedWorkspace(serverID: pair.server.id, sessionName: "build", lastOpenedAt: Date(timeIntervalSince1970: 100)), space],
            identities: [pair.identity],
            herdrCoreBridgeOpener: { _, _, _ in
                let transport = try await Self.herdrCore(layout: #"{"spaces":[]}"#)
                await transports.append(transport)
                return transport
            }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()
        XCTAssertEqual(harness.model.newSessionKinds(on: pair.server.id), [.tmux, .herdr])
        await harness.model.refreshSessionsAndWait(for: pair.server.id)
        XCTAssertEqual(harness.model.newSessionKinds(on: pair.server.id), [.tmux, .herdr, .herdrCore])

        XCTAssertTrue(harness.model.beginNewWorkspace(for: pair.server.id))
        XCTAssertEqual(harness.model.connectionSetup?.draft.backend, .herdrCore)
        XCTAssertEqual(harness.model.connectionSetup?.draft.herdrCoreSessionName, "")
        XCTAssertEqual(harness.model.herdrCoreNewSessionStart(on: pair.server.id), HerdrCoreNewSessionStart(folder: nil, name: "~"))
        let transport = try await heldHerdrCore(harness, on: pair.server.id, transports: transports)

        async let saved = harness.model.saveAndConnect()
        let home = try await CoreTest.request(transport, "machine.exec")
        await transport.serve(HerdrCoreLinkTests.ranHome(home.id, "/home/lab"))
        let run = try await CoreTest.request(transport, "terminal.run")
        XCTAssertEqual(run.params["cwd"], .string("/home/lab"))
        guard case .string(let made)? = run.params["labels"]?["herdr.space"], case .string(let tab)? = run.params["labels"]?["herdr.tab"]
        else { return XCTFail("\(run.params)") }
        let created = HerdrCoreLinkTests.created("t5", space: made, tab: tab).replacingOccurrences(of: #""cwd":"/""#, with: #""cwd":"/home/lab""#)
        await transport.serve(CoreTest.frame(3, created) + CoreTest.reply(run.id, #"{"address":"t5"}"#))
        _ = await saved

        XCTAssertNil(harness.model.connectionSetup)
        let session = try XCTUnwrap(harness.model.activeSessions.first)
        XCTAssertEqual(harness.model.state, .terminal(session.id))
        XCTAssertEqual(session.target.workspace.core?.place, .space(made))
        XCTAssertEqual(session.target.workspace.sessionName, "~")
        guard case .herdrCore = harness.model.terminalRuntime(for: session) else {
            return XCTFail("a Herdr core session runs on a Herdr core runtime")
        }

        let moved = CoreTest.event(7, type: "foreground", terminal: "t5", data: #"{"name":"zsh","cwd":"/home/lab/src/api"}"#)
        await transport.serve(CoreTest.frame(3, moved))
        guard case .herdrCore(let core) = harness.model.terminalRuntime(for: session) else { return XCTFail() }
        let followed = await waitUntil { core.record("t5")?.folder == "/home/lab/src/api" }
        XCTAssertTrue(followed, "the terminal's new folder wasn't heard")
        XCTAssertTrue(harness.model.beginNewWorkspace(for: pair.server.id))
        XCTAssertEqual(harness.model.connectionSetup?.draft.backend, .herdrCore)
        let inside = HerdrCoreNewSessionStart(folder: "~/src/api", name: "api")
        XCTAssertEqual(harness.model.herdrCoreNewSessionStart(on: pair.server.id), inside)
        async let again = harness.model.saveAndConnect()
        let next = try await CoreTest.request(transport, "terminal.run", index: 1)
        XCTAssertEqual(next.params["cwd"], .string("/home/lab/src/api"))
        await transport.serve(CoreTest.frame(0, #"{"error":{"code":-32000,"data":{"hint":"","kind":"spawn_failed"},"message":"the holder did not answer"},"id":\#(next.id),"jsonrpc":"2.0"}"#))
        _ = await again
        // Core keeps a terminal its holder didn't answer for pending, so the sheet says what it says with no answer.
        XCTAssertEqual(
            harness.model.connectionSetup?.startFailure,
            "Herdr Core didn't answer. If the session started, it’s listed with the others."
        )
        let homeAsks = try await CoreTest.requests(transport, "machine.exec")
        XCTAssertEqual(homeAsks.count, 1, "the hello's ask is the only one, and a start where the terminal is needs none")
    }

    /// A start core refuses leaves the sheet up, saying so in core's words, with the name typed kept, and opens
    /// nothing.
    func testAHerdrCoreStartThatFailsStaysOnTheSheet() async throws {
        let (harness, transport) = try await prepareCoreStart(named: "notes")
        async let saved = harness.model.saveAndConnect()
        let home = try await CoreTest.request(transport, "machine.exec")
        await transport.serve(HerdrCoreLinkTests.ranHome(home.id, "/home/lab"))
        let run = try await CoreTest.request(transport, "terminal.run")
        await transport.serve(CoreTest.frame(0, #"{"error":{"code":-32000,"data":{"hint":"","kind":"spawn_failed"},"message":"no shell"},"id":\#(run.id),"jsonrpc":"2.0"}"#))
        _ = await saved

        let setup = try XCTUnwrap(harness.model.connectionSetup)
        XCTAssertEqual(setup.startFailure, "Herdr Core didn't start the terminal: no shell")
        XCTAssertEqual(setup.draft.herdrCoreSessionName, "notes")
        XCTAssertEqual(setup.draft.backend, .herdrCore)
        XCTAssertTrue(harness.model.activeSessions.isEmpty)
        XCTAssertEqual(harness.model.state, .library)
    }

    /// Start while the sheet's link is still opening says nothing and waits under its spinner, the sheet's own use of
    /// the link ending meanwhile; once the link lists, the start goes, in the home folder the hello asked for, and the
    /// session opens on that same connection: the tap opened nothing, and nothing closed between the action and the
    /// screen.
    func testAHerdrCoreStartWhileTheLinkOpensWaitsForItAndStarts() async throws {
        let pair = makePasswordBackedServer()
        let opener = FakeOpener()
        try await Self.serveListing(await opener.bridge())
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity],
            herdrCoreBridgeOpener: { _, _, _ in try await opener.open() }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()
        await harness.model.refreshSessionsAndWait(for: pair.server.id)
        XCTAssertTrue(harness.model.beginNewWorkspace(for: pair.server.id))
        harness.model.updateDraft { $0.backend = .herdrCore }
        let transport = await opener.bridge()
        await opener.hold()
        let sheet = Task { await harness.model.holdHerdrCore(on: pair.server.id) }
        try await opener.waitForOpenings(2)

        let saving = harness.model.submitSetup()
        sheet.cancel()
        await sheet.value
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(harness.model.isSetupActionInProgress)
        XCTAssertNil(harness.model.connectionSetup?.startFailure)
        var opened = await opener.opened
        XCTAssertEqual(opened, 2, "the tap opened the link again")

        await opener.release()
        try await Self.serveListing(transport)
        let home = try await CoreTest.request(transport, "machine.exec")
        await transport.serve(HerdrCoreLinkTests.ranHome(home.id, "/home/lab"))
        let run = try await CoreTest.request(transport, "terminal.run")
        XCTAssertEqual(run.params["cwd"], .string("/home/lab"))
        guard case .string(let space)? = run.params["labels"]?["herdr.space"], case .string(let tab)? = run.params["labels"]?["herdr.tab"]
        else { return XCTFail("\(run.params)") }
        await transport.serve(CoreTest.frame(3, HerdrCoreLinkTests.created("t5", space: space, tab: tab)) + CoreTest.reply(run.id, #"{"address":"t5"}"#))
        _ = await saving.value

        XCTAssertNil(harness.model.connectionSetup)
        let session = try XCTUnwrap(harness.model.activeSessions.first)
        XCTAssertEqual(session.target.workspace.core?.place, .space(space))
        opened = await opener.opened
        XCTAssertEqual(opened, 2)
        let closed = await transport.isClosed
        XCTAssertFalse(closed, "the link closed between the action and the session's screen")
        let asks = try await CoreTest.requests(transport, "machine.exec")
        XCTAssertEqual(asks.count, 1)
        let runs = try await CoreTest.requests(transport, "terminal.run")
        XCTAssertEqual(runs.count, 1)
    }

    /// Nothing is said on the sheet of a link that failed before Start. Start tries it once more and waits for that
    /// try; one that fails leaves the sheet up with what was typed, saying why that try failed; each further Start is
    /// one more try, and one that connects starts the session.
    func testAHerdrCoreStartOnAFailedLinkTriesItOnceMoreAndSaysWhyItFailed() async throws {
        let pair = makePasswordBackedServer()
        let opener = FakeOpener()
        try await Self.serveListing(await opener.bridge())
        let printed = #"{"error":{"kind":"unavailable","message":"the core is stopping","hint":"stop it first"}}"#
        await opener.bridge().finishServing(throwing: HerdrBridgeError.program(.failed(printed)))
        await opener.fail(RemuxSSHConnectError.noSSHResponse)
        let transport = await opener.bridge()
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity],
            herdrCoreBridgeOpener: { _, _, _ in try await opener.open() }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()
        await harness.model.refreshSessionsAndWait(for: pair.server.id)
        XCTAssertTrue(harness.model.beginNewWorkspace(for: pair.server.id))
        harness.model.updateDraft {
            $0.backend = .herdrCore
            $0.herdrCoreSessionName = "notes"
        }
        let sheet = Task { await harness.model.holdHerdrCore(on: pair.server.id) }
        addTeardownBlock { sheet.cancel() }
        let failed = await waitUntil(timeout: 5) { harness.model.sessionDiscovery(for: pair.server.id).herdrCore.phase == .failed }
        XCTAssertTrue(failed, "the sheet's link didn't fail")
        XCTAssertNil(harness.model.connectionSetup?.startFailure)

        _ = await harness.model.saveAndConnect()
        var opened = await opener.opened
        XCTAssertEqual(opened, 3)
        let setup = try XCTUnwrap(harness.model.connectionSetup)
        XCTAssertEqual(setup.startFailure, "Remux reached Build Host, but the SSH connection timed out.")
        XCTAssertEqual(setup.draft.herdrCoreSessionName, "notes")
        XCTAssertTrue(harness.model.activeSessions.isEmpty)

        async let saved = harness.model.saveAndConnect()
        try await Self.serveListing(transport)
        let home = try await CoreTest.request(transport, "machine.exec")
        await transport.serve(HerdrCoreLinkTests.ranHome(home.id, "/home/lab"))
        let run = try await CoreTest.request(transport, "terminal.run")
        guard case .string(let space)? = run.params["labels"]?["herdr.space"], case .string(let tab)? = run.params["labels"]?["herdr.tab"]
        else { return XCTFail("\(run.params)") }
        await transport.serve(CoreTest.frame(3, HerdrCoreLinkTests.created("t5", space: space, tab: tab)) + CoreTest.reply(run.id, #"{"address":"t5"}"#))
        _ = await saved
        opened = await opener.opened
        XCTAssertEqual(opened, 4)
        XCTAssertNil(harness.model.connectionSetup)
        XCTAssertEqual(harness.model.activeSessions.first?.target.workspace.sessionName, "notes")
    }

    /// A named session opens on core's answer, keeping its name while the layout write that names it is on its way,
    /// though core lists its space by folder until then. Its terminal then fails to start: its screen says why under
    /// Session Ended, its entry goes from the library, and closing it lands on the library; one start was asked.
    func testAHerdrCoreSessionWhoseTerminalFailsToStartSaysSoOnItsScreen() async throws {
        let (harness, transport) = try await prepareCoreStart(named: "notes")
        try await answerSecondLayoutRead(transport)

        async let saved = harness.model.saveAndConnect()
        let home = try await CoreTest.request(transport, "machine.exec")
        await transport.serve(HerdrCoreLinkTests.ranHome(home.id, "/home/lab"))
        let run = try await CoreTest.request(transport, "terminal.run")
        guard case .string(let made)? = run.params["labels"]?["herdr.space"], case .string(let tab)? = run.params["labels"]?["herdr.tab"]
        else { return XCTFail("\(run.params)") }
        let created = HerdrCoreLinkTests.created("t5", space: made, tab: tab).replacingOccurrences(of: #""cwd":"/""#, with: #""cwd":"/home/lab""#)
        await transport.serve(CoreTest.frame(3, created) + CoreTest.reply(run.id, #"{"address":"t5"}"#))
        _ = await saved

        XCTAssertNil(harness.model.connectionSetup)
        let session = try XCTUnwrap(harness.model.activeSessions.first)
        XCTAssertEqual(harness.model.state, .terminal(session.id))
        let moved = CoreTest.event(7, type: "foreground", terminal: "t5", data: #"{"name":"zsh","cwd":"/home/lab"}"#)
        await transport.serve(CoreTest.frame(3, moved))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(harness.model.activeSessions.first?.target.workspace.sessionName, "notes")
        XCTAssertEqual(harness.model.library.workspace(id: session.id)?.sessionName, "notes")

        let placement = try await CoreTest.request(transport, "doc.set")
        await transport.serve(CoreTest.reply(placement.id, #"{"version":2}"#))
        let finished = CoreTest.event(8, type: "finished", terminal: "t5", data: #"{"exit_code":127,"finished_ms":1500,"reason":"exited","signal":null}"#)
        await transport.serve(CoreTest.frame(3, finished))
        let read = try await CoreTest.request(transport, "terminal.read")
        guard case .herdrCore(let screen) = harness.model.terminalRuntime(for: session) else { return XCTFail() }
        let known = await waitUntil { screen.failure?.detail == "Terminal failed to start (exit code 127)" }
        XCTAssertTrue(known, "the screen didn't say what core listed before the read: \(String(describing: screen.failure))")
        await transport.serve(CoreTest.reply(read.id, #"{"complete":true,"how":"screen","text":"zsh: no such file\n"}"#))

        let said = await waitUntil { screen.failure?.detail == "Terminal failed to start (exit code 127): zsh: no such file" }
        XCTAssertTrue(said, "the screen didn't say why: \(String(describing: screen.failure))")
        XCTAssertEqual(screen.failure?.kind, .sessionEnded)
        XCTAssertNil(harness.model.connectionSetup)
        XCTAssertEqual(harness.model.state, .terminal(session.id))
        let forgotten = await waitUntil { harness.model.library.workspace(id: session.id) == nil }
        XCTAssertTrue(forgotten, "the session's entry stayed")
        let starts = try await CoreTest.requests(transport, "terminal.run")
        XCTAssertEqual(starts.count, 1)

        harness.model.disconnectActiveSession(session.id)
        XCTAssertEqual(harness.model.state, .library)
        XCTAssertTrue(harness.model.activeSessions.isEmpty)
    }

    /// A session whose terminal fails to start goes from the library once core lists it ended, whenever the person
    /// closes Session Ended: here before the shell's last line is read for the reason, as on a slow link, when Session
    /// Ended says already that the start failed, with its exit code.
    func testAFailedStartClosedBeforeItsReasonIsReadIsStillForgotten() async throws {
        let (harness, transport) = try await prepareCoreStart(named: "notes")
        try await answerSecondLayoutRead(transport)

        async let saved = harness.model.saveAndConnect()
        let home = try await CoreTest.request(transport, "machine.exec")
        await transport.serve(HerdrCoreLinkTests.ranHome(home.id, "/home/lab"))
        let run = try await CoreTest.request(transport, "terminal.run")
        guard case .string(let made)? = run.params["labels"]?["herdr.space"], case .string(let tab)? = run.params["labels"]?["herdr.tab"]
        else { return XCTFail("\(run.params)") }
        let created = HerdrCoreLinkTests.created("t5", space: made, tab: tab).replacingOccurrences(of: #""cwd":"/""#, with: #""cwd":"/home/lab""#)
        await transport.serve(CoreTest.frame(3, created) + CoreTest.reply(run.id, #"{"address":"t5"}"#))
        _ = await saved
        let session = try XCTUnwrap(harness.model.activeSessions.first)
        XCTAssertNotNil(harness.model.library.workspace(id: session.id))
        let placement = try await CoreTest.request(transport, "doc.set")
        await transport.serve(CoreTest.reply(placement.id, #"{"version":2}"#))

        let finished = CoreTest.event(7, type: "finished", terminal: "t5", data: #"{"exit_code":127,"finished_ms":1500,"reason":"exited","signal":null}"#)
        await transport.serve(CoreTest.frame(3, finished))
        let read = try await CoreTest.request(transport, "terminal.read")
        guard case .herdrCore(let screen) = harness.model.terminalRuntime(for: session) else { return XCTFail() }
        let ended = await waitUntil {
            screen.failure?.kind == .sessionEnded && screen.failure?.detail == "Terminal failed to start (exit code 127)"
        }
        XCTAssertTrue(ended, "Session Ended didn't say the start failed: \(String(describing: screen.failure))")
        harness.model.disconnectActiveSession(session.id)
        XCTAssertEqual(harness.model.state, .library)

        let forgotten = await waitUntil { harness.model.library.workspace(id: session.id) == nil }
        XCTAssertTrue(forgotten, "the session's entry stayed")
        await transport.serve(CoreTest.reply(read.id, #"{"complete":true,"how":"screen","text":"zsh: no such file\n"}"#))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(harness.model.library.workspace(id: session.id))
        XCTAssertTrue(harness.model.activeSessions.isEmpty)
    }

    /// New Session from inside a core session starts the next at that screen's size, which it has without measuring
    /// anything (here with settings no runtime was warmed for), and its screen opens measured already, so it attaches
    /// without waiting for its view. A terminal that then fails to start is said on the new session's screen, which
    /// closing leaves for the session the person came from.
    func testAHerdrCoreSessionMadeFromAnotherStartsAtItsSize() async throws {
        let (harness, transport) = try await prepareCoreStart(named: "")
        try await answerSecondLayoutRead(transport)
        async let saved = harness.model.saveAndConnect()
        let home = try await CoreTest.request(transport, "machine.exec")
        await transport.serve(HerdrCoreLinkTests.ranHome(home.id, "/home/lab"))
        let run = try await CoreTest.request(transport, "terminal.run")
        guard case .string(let space)? = run.params["labels"]?["herdr.space"], case .string(let tab)? = run.params["labels"]?["herdr.tab"]
        else { return XCTFail("\(run.params)") }
        await transport.serve(CoreTest.frame(3, HerdrCoreLinkTests.created("t5", space: space, tab: tab)) + CoreTest.reply(run.id, #"{"address":"t5"}"#))
        _ = await saved
        let first = try XCTUnwrap(harness.model.activeSessions.first)
        guard case .herdrCore(let firstScreen) = harness.model.terminalRuntime(for: first) else { return XCTFail() }
        let area = CGSize(width: 390, height: 640)
        harness.model.updateTerminalArea(size: area, scale: 3)
        firstScreen.prepareViewport(size: area, scale: 3)
        await harness.model.updateTerminalSettings { $0.fontSize = 15.5 }
        XCTAssertNil(GhosttyKitRuntime.measureWarmed(size: area, scale: 3, terminalSettings: harness.model.terminalSettings))
        let grid = try XCTUnwrap(firstScreen.measurement?.controlViewport)

        XCTAssertTrue(harness.model.beginNewWorkspace(for: first.target.server.id))
        harness.model.updateDraft { $0.herdrCoreSessionName = "notes" }
        async let again = harness.model.saveAndConnect()
        let next = try await CoreTest.request(transport, "terminal.run", index: 1)
        XCTAssertEqual(next.params["size"], try HerdrCoreJSON(parsing: Array(#"{"cols":\#(grid.columns),"rows":\#(grid.rows)}"#.utf8)))
        guard case .string(let made)? = next.params["labels"]?["herdr.space"], case .string(let madeTab)? = next.params["labels"]?["herdr.tab"]
        else { return XCTFail("\(next.params)") }
        let created = HerdrCoreLinkTests.created("t6", space: made, tab: madeTab).replacingOccurrences(of: #""seq":6"#, with: #""seq":7"#)
        await transport.serve(CoreTest.frame(3, created) + CoreTest.reply(next.id, #"{"address":"t6"}"#))
        _ = await again
        let second = try XCTUnwrap(harness.model.activeSessions.first { $0.id != first.id })
        XCTAssertEqual(harness.model.state, .terminal(second.id))
        guard case .herdrCore(let secondScreen) = harness.model.terminalRuntime(for: second) else { return XCTFail() }
        XCTAssertEqual(secondScreen.measurement?.controlViewport, grid, "its screen wasn't measured as it was made")

        let finished = CoreTest.event(8, type: "finished", terminal: "t6", data: #"{"exit_code":1,"finished_ms":1500,"reason":"exited","signal":null}"#)
        await transport.serve(CoreTest.frame(3, finished))
        let read = try await CoreTest.request(transport, "terminal.read")
        await transport.serve(CoreTest.reply(read.id, #"{"complete":true,"how":"screen","text":"no shell\n"}"#))
        let said = await waitUntil { secondScreen.failure?.detail == "Terminal failed to start (exit code 1): no shell" }
        XCTAssertTrue(said, "the screen didn't say why: \(String(describing: secondScreen.failure))")
        XCTAssertNil(harness.model.connectionSetup)
        XCTAssertEqual(harness.model.state, .terminal(second.id))
        let forgotten = await waitUntil { harness.model.library.workspace(id: second.id) == nil }
        XCTAssertTrue(forgotten, "the session's entry stayed")
        XCTAssertNotNil(harness.model.library.workspace(id: first.id))

        harness.model.disconnectActiveSession(second.id)
        XCTAssertEqual(harness.model.state, .terminal(first.id))
        XCTAssertEqual(harness.model.activeSessions.map(\.id), [first.id])
    }

    /// From a server's page before any terminal has been on screen, as after the app opens, a new Herdr core session
    /// starts at the area a terminal has there.
    func testAHerdrCoreSessionMadeFromThePageStartsAtTheTerminalArea() async throws {
        try await newHerdrCoreSession(showingTmuxAt: nil, closingIt: false, area: CGSize(width: 390, height: 640), warmed: true)
    }

    /// From a server's page turned since a terminal was last on screen, and from a terminal whose screen still holds its
    /// area from before a turn, as under a sheet, a new Herdr core session starts at the area a terminal has now.
    func testAHerdrCoreSessionMadeAfterATurnStartsAtTheTurnedArea() async throws {
        let portrait = CGSize(width: 390, height: 640), landscape = CGSize(width: 800, height: 330)
        try await newHerdrCoreSession(showingTmuxAt: portrait, closingIt: true, area: landscape, warmed: true)
        try await newHerdrCoreSession(showingTmuxAt: portrait, closingIt: false, area: landscape, warmed: true)
    }

    /// Without the renderer warmed for the current settings nothing is measured before the start goes: the terminal
    /// starts at core's own size, and its screen, opened with the area, attaches at that area's grid at once.
    func testWithoutAWarmedRendererANewCoreSessionStartsAtCoresSize() async throws {
        try await newHerdrCoreSession(showingTmuxAt: nil, closingIt: false, area: CGSize(width: 390, height: 640), warmed: false)
    }

    /// New Session's Herdr core session with a terminal's area `area` (as `RootView` reports it), from a tmux session
    /// shown at `shown`, closed first if `closingIt`, or from a page no terminal has been on, with the renderer warmed
    /// for the settings, as Home warms it, or not. The grid expected is measured here, by a runtime of the test's own.
    private func newHerdrCoreSession(showingTmuxAt shown: CGSize?, closingIt: Bool, area: CGSize, warmed: Bool) async throws {
        let pair = makePasswordBackedServer()
        let workspace = SavedWorkspace(serverID: pair.server.id, sessionName: "base")
        let transports = HerdrCoreTransports()
        let tmuxTransports = RecordingRootTransportFactory()
        let harness = makeHarness(
            servers: [pair.server],
            workspaces: [workspace],
            identities: [pair.identity],
            transportFactory: { target, trustedHostStore, _ in
                tmuxTransports.makeTransport(target: target, trustedHostStore: trustedHostStore)
            },
            herdrCoreBridgeOpener: { _, _, _ in
                let transport = try await Self.herdrCore(layout: #"{"spaces":[]}"#)
                await transports.append(transport)
                return transport
            }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()
        if warmed {
            GhosttyKitRuntime.prewarmTerminalRenderer(terminalSettings: harness.model.terminalSettings, scale: 3)
        } else {
            await harness.model.updateTerminalSettings { $0.fontSize = 15.5 }
            XCTAssertNil(GhosttyKitRuntime.measureWarmed(size: area, scale: 3, terminalSettings: harness.model.terminalSettings))
        }
        let measure = { (size: CGSize) in
            try XCTUnwrap(GhosttyKitRuntime(terminalSettings: harness.model.terminalSettings)
                .measureTmuxViewportLayout(size: size, scale: 3)?.controlViewport)
        }
        let expected = try measure(area)
        var tmux: ActiveTerminalSession?
        if let shown {
            await harness.model.connect(to: workspace.id)
            tmux = try XCTUnwrap(harness.model.activeSessions.first)
            harness.model.terminalRuntime(for: try XCTUnwrap(tmux)).tmuxModel.terminalScreenAdapter
                .prepareInitialViewport(size: shown, scale: 3, claimActiveViewport: false)
            if shown != area { XCTAssertNotEqual(try measure(shown), expected, "the turn doesn't change the grid") }
            if closingIt {
                harness.model.disconnectActiveSession(try XCTUnwrap(tmux).id)
                XCTAssertEqual(harness.model.state, .library)
                XCTAssertTrue(harness.model.activeSessions.isEmpty)
            }
        }
        harness.model.updateTerminalArea(size: area, scale: 3)

        await harness.model.refreshSessionsAndWait(for: pair.server.id)
        XCTAssertTrue(harness.model.beginNewWorkspace(for: pair.server.id))
        harness.model.updateDraft { $0.backend = .herdrCore }
        // A tmux session is no Herdr core terminal to follow: home, whatever its pane's folder.
        XCTAssertEqual(harness.model.herdrCoreNewSessionStart(on: pair.server.id), HerdrCoreNewSessionStart(folder: nil, name: "~"))
        let transport = try await heldHerdrCore(harness, on: pair.server.id, transports: transports)
        try await answerSecondLayoutRead(transport)
        async let saved = harness.model.saveAndConnect()
        let home = try await CoreTest.request(transport, "machine.exec")
        await transport.serve(HerdrCoreLinkTests.ranHome(home.id, "/home/lab"))
        let run = try await CoreTest.request(transport, "terminal.run")
        XCTAssertEqual(run.params["cwd"], .string("/home/lab"))
        guard case .string(let space)? = run.params["labels"]?["herdr.space"], case .string(let tab)? = run.params["labels"]?["herdr.tab"]
        else { return XCTFail("\(run.params)") }
        await transport.serve(CoreTest.frame(3, HerdrCoreLinkTests.created("t5", space: space, tab: tab)) + CoreTest.reply(run.id, #"{"address":"t5"}"#))
        _ = await saved
        let made = try XCTUnwrap(harness.model.activeSessions.first { $0.id != tmux?.id })
        XCTAssertEqual(harness.model.state, .terminal(made.id))
        guard case .herdrCore(let screen) = harness.model.terminalRuntime(for: made) else { return XCTFail() }
        XCTAssertEqual(screen.lastViewport?.size, area)
        XCTAssertEqual(screen.measurement?.controlViewport, expected, "its screen wasn't measured at the area as it was made")
        if warmed {
            XCTAssertEqual(run.params["size"], try HerdrCoreJSON(parsing: Array(#"{"cols":\#(expected.columns),"rows":\#(expected.rows)}"#.utf8)))
            XCTAssertNotNil(run.params["display"], "core answers the program's display queries with its own until the screen attaches")
        } else {
            XCTAssertNil(run.params["size"])
            XCTAssertNil(run.params["display"])
        }
    }

    private func prepareCoreStart(named name: String) async throws -> (RemuxRootModelHarness, FakeBridgeTransport) {
        let pair = makePasswordBackedServer()
        let transports = HerdrCoreTransports()
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity],
            herdrCoreBridgeOpener: { _, _, _ in
                let transport = try await Self.herdrCore(layout: #"{"spaces":[]}"#)
                await transports.append(transport)
                return transport
            }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()
        await harness.model.refreshSessionsAndWait(for: pair.server.id)
        XCTAssertTrue(harness.model.beginNewWorkspace(for: pair.server.id))
        harness.model.updateDraft {
            $0.backend = .herdrCore
            $0.herdrCoreSessionName = name
        }
        let transport = try await heldHerdrCore(harness, on: pair.server.id, transports: transports)
        return (harness, transport)
    }

    /// The server's core link held as New Session holds it while core is offered, once connected and listed; the
    /// transport it runs on.
    private func heldHerdrCore(
        _ harness: RemuxRootModelHarness,
        on serverID: SavedServer.ID,
        transports: HerdrCoreTransports
    ) async throws -> FakeBridgeTransport {
        try await refreshLetGo(transports)
        let before = await transports.count
        let hold = Task { await harness.model.holdHerdrCore(on: serverID) }
        addTeardownBlock { hold.cancel() }
        // Listed once the link reads the layout again after the subscription.
        for _ in 0..<200 {
            if await transports.count > before, let transport = await transports.last,
               try await CoreTest.requests(transport, "doc.get").count >= 2 {
                return transport
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("the link wasn't held")
        throw CancellationError()
    }

    /// Answers the link's second read of the layout, after it subscribes, with no spaces: a layout it can write in.
    private func answerSecondLayoutRead(_ transport: FakeBridgeTransport) async throws {
        let read = try await CoreTest.request(transport, "doc.get", index: 1)
        await transport.serve(CoreTest.reply(read.id, #"{"value":{"spaces":[]},"version":1}"#))
    }

    /// Waits for the refresh to let its core link go.
    private func refreshLetGo(_ transports: HerdrCoreTransports) async throws {
        for _ in 0..<200 where await !transports.allClosed() {
            try await Task.sleep(for: .milliseconds(10))
        }
        let closed = await transports.allClosed()
        XCTAssertTrue(closed, "the refresh's link is still open")
    }

    func testBeginNewWorkspaceReportsFailureWhileAnotherSetupOwnsTheModel() async throws {
        let passwordBackedServer = makePasswordBackedServer()
        let harness = makeHarness(
            servers: [passwordBackedServer.server],
            identities: [passwordBackedServer.identity]
        )
        await harness.model.load()
        harness.model.beginNewServer()

        XCTAssertFalse(
            harness.model.beginNewWorkspace(for: passwordBackedServer.server.id)
        )
        XCTAssertEqual(harness.model.connectionSetup?.mode, .newServer)
    }

    func testBeginNewWorkspaceDoesNotGenerateSessionNameFromExistingWorkspaces() async throws {
        let passwordBackedServer = makePasswordBackedServer()
        let server = passwordBackedServer.server
        let base = SavedWorkspace(serverID: server.id, sessionName: "base")
        let generated = SavedWorkspace(serverID: server.id, sessionName: "session-2")
        let harness = makeHarness(
            servers: [server],
            workspaces: [base, generated],
            identities: [passwordBackedServer.identity]
        )
        try await harness.credentialStore.saveCredential(
            .password("demo-password"),
            identityID: passwordBackedServer.identity.id
        )
        await harness.model.load()

        harness.model.beginNewWorkspace(for: server.id)

        guard let setup = harness.model.connectionSetup else {
            XCTFail("expected setup state")
            return
        }

        XCTAssertEqual(setup.draft.sessionName, "")
        XCTAssertEqual(setup.validation, .empty)
        XCTAssertEqual(setup.mode, .newWorkspace(server.id))
    }

    func testCancelNewWorkspaceFromTerminalReturnsToOriginatingSession() async throws {
        let passwordBackedServer = makePasswordBackedServer()
        let server = passwordBackedServer.server
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let harness = makeHarness(
            servers: [server],
            workspaces: [workspace],
            identities: [passwordBackedServer.identity]
        )
        try await harness.credentialStore.saveCredential(
            .password("demo-password"),
            identityID: passwordBackedServer.identity.id
        )
        await harness.model.load()
        await harness.model.connect(to: workspace.id)

        harness.model.beginNewWorkspace(for: server.id)
        XCTAssertEqual(harness.model.state, .terminal(workspace.id))
        XCTAssertNotNil(harness.model.connectionSetup)
        harness.model.cancelSetup()

        XCTAssertEqual(harness.model.state, .terminal(workspace.id))
        XCTAssertNil(harness.model.connectionSetup)
        XCTAssertEqual(harness.model.activeSessions.map(\.id), [workspace.id])
    }

    func testCancelNewWorkspaceFallsBackToLibraryWhenOriginatingSessionIsGone() async throws {
        let passwordBackedServer = makePasswordBackedServer()
        let server = passwordBackedServer.server
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let harness = makeHarness(
            servers: [server],
            workspaces: [workspace],
            identities: [passwordBackedServer.identity]
        )
        try await harness.credentialStore.saveCredential(
            .password("demo-password"),
            identityID: passwordBackedServer.identity.id
        )
        await harness.model.load()
        await harness.model.connect(to: workspace.id)

        harness.model.beginNewWorkspace(for: server.id)
        harness.model.disconnectActiveSession(workspace.id)
        harness.model.cancelSetup()

        XCTAssertEqual(harness.model.state, .library)
        XCTAssertTrue(harness.model.activeSessions.isEmpty)
    }

    func testCancelNewWorkspaceFromLibraryReturnsToLibrary() async throws {
        let passwordBackedServer = makePasswordBackedServer()
        let server = passwordBackedServer.server
        let harness = makeHarness(
            servers: [server],
            workspaces: [],
            identities: [passwordBackedServer.identity]
        )
        await harness.model.load()

        harness.model.beginNewWorkspace(for: server.id)
        XCTAssertEqual(harness.model.state, .library)
        XCTAssertNotNil(harness.model.connectionSetup)
        harness.model.cancelSetup()

        XCTAssertEqual(harness.model.state, .library)
        XCTAssertNil(harness.model.connectionSetup)
    }

    func testNewWorkspaceSavesTypedSessionNameAndConnectsExistingServer() async throws {
        let passwordBackedServer = makePasswordBackedServer()
        let server = passwordBackedServer.server
        let harness = makeHarness(
            servers: [server],
            workspaces: [],
            identities: [passwordBackedServer.identity]
        )
        try await harness.credentialStore.saveCredential(
            .password("demo-password"),
            identityID: passwordBackedServer.identity.id
        )
        await harness.model.load()
        harness.model.beginNewWorkspace(for: server.id)
        harness.model.updateDraft { draft in
            draft.sessionName = "claude"
        }

        await harness.model.saveAndConnect()

        guard
            case .terminal(let activeWorkspaceID) = harness.model.state,
            let activeSession = harness.model.activeSessions.first
        else {
            XCTFail("expected terminal state")
            return
        }

        XCTAssertEqual(activeWorkspaceID, activeSession.target.workspace.id)
        XCTAssertEqual(activeSession.target.server, server)
        XCTAssertEqual(activeSession.target.workspace.sessionName, "claude")
        XCTAssertEqual(activeSession.target.sshAuth.credential, .password("demo-password"))

        let snapshot = try await harness.profileRepository.loadSnapshot()
        XCTAssertEqual(snapshot.workspaces.map(\.sessionName), ["claude"])
    }

    func testNewWorkspaceValidationDoesNotRequireHiddenServerFields() async throws {
        let passwordBackedServer = makePasswordBackedServer()
        let server = passwordBackedServer.server
        let harness = makeHarness(
            servers: [server],
            workspaces: [],
            identities: [passwordBackedServer.identity]
        )
        try await harness.credentialStore.saveCredential(
            .password("demo-password"),
            identityID: passwordBackedServer.identity.id
        )
        await harness.model.load()
        harness.model.beginNewWorkspace(for: server.id)
        harness.model.updateDraft { draft in
            draft.sessionName = "scratch"
            draft.password = ""
        }

        await harness.model.saveAndConnect()

        let snapshot = try await harness.profileRepository.loadSnapshot()
        XCTAssertEqual(snapshot.workspaces.map(\.sessionName), ["scratch"])

        guard
            case .terminal(let activeWorkspaceID) = harness.model.state,
            let activeSession = harness.model.activeSessions.first
        else {
            XCTFail("expected terminal state")
            return
        }

        XCTAssertEqual(activeWorkspaceID, snapshot.workspaces.first?.id)
        XCTAssertEqual(activeSession.target.server, server)
        XCTAssertEqual(activeSession.target.workspace.sessionName, "scratch")
        XCTAssertEqual(activeSession.target.sshAuth.credential, .password("demo-password"))
    }

    func testBeginEditServerLoadsServerScopedDraftWithoutReconnectTarget() async throws {
        let passwordBackedServer = makePasswordBackedServer()
        let server = passwordBackedServer.server
        let base = SavedWorkspace(
            serverID: server.id,
            sessionName: "base",
            lastOpenedAt: Date(timeIntervalSince1970: 100)
        )
        let logs = SavedWorkspace(
            serverID: server.id,
            sessionName: "logs",
            lastOpenedAt: Date(timeIntervalSince1970: 200)
        )
        let harness = makeHarness(
            servers: [server],
            workspaces: [base, logs],
            identities: [passwordBackedServer.identity]
        )
        try await harness.credentialStore.saveCredential(
            .password("demo-password"),
            identityID: passwordBackedServer.identity.id
        )
        await harness.model.load()

        await harness.model.beginEditServer(serverID: server.id)

        guard let setup = harness.model.connectionSetup else {
            XCTFail("expected setup state")
            return
        }

        XCTAssertEqual(setup.draft.displayName, server.displayName)
        XCTAssertEqual(setup.draft.sessionName, "logs")
        XCTAssertEqual(setup.draft.password, "demo-password")
        XCTAssertEqual(setup.validation, .empty)
        XCTAssertEqual(setup.mode, .editServer(server.id, reconnectWorkspaceID: nil))
    }

    func testBeginEditServerWorksWithoutExistingWorkspaces() async throws {
        let passwordBackedServer = makePasswordBackedServer()
        let server = passwordBackedServer.server
        let harness = makeHarness(
            servers: [server],
            workspaces: [],
            identities: [passwordBackedServer.identity]
        )
        try await harness.credentialStore.saveCredential(
            .password("demo-password"),
            identityID: passwordBackedServer.identity.id
        )
        await harness.model.load()

        await harness.model.beginEditServer(serverID: server.id)

        guard let setup = harness.model.connectionSetup else {
            XCTFail("expected setup state")
            return
        }

        XCTAssertEqual(setup.draft.displayName, server.displayName)
        XCTAssertEqual(setup.draft.sessionName, "")
        XCTAssertEqual(setup.draft.password, "demo-password")
        XCTAssertEqual(setup.validation, .empty)
        XCTAssertEqual(setup.mode, .editServer(server.id, reconnectWorkspaceID: nil))
    }

    func testBeginEditServerLoadsNoneIdentityWithoutCredential() async throws {
        let identity = SSHIdentity(
            name: "Tailscale Node",
            authenticationKind: .none
        )
        let server = SavedServer(
            displayName: "Tailscale Node",
            host: "100.64.0.1",
            username: "demo",
            identityID: identity.id
        )
        let harness = makeHarness(
            servers: [server],
            workspaces: [],
            identities: [identity]
        )
        await harness.model.load()

        await harness.model.beginEditServer(serverID: server.id)

        guard let setup = harness.model.connectionSetup else {
            XCTFail("expected setup state")
            return
        }
        XCTAssertEqual(setup.draft.authenticationKind, .none)
        XCTAssertEqual(setup.draft.password, "")
        XCTAssertEqual(setup.validation, .empty)
        XCTAssertEqual(setup.mode, .editServer(server.id, reconnectWorkspaceID: nil))
    }

    func testBeginCredentialRepairCapturesReconnectWorkspace() async throws {
        let passwordBackedServer = makePasswordBackedServer()
        let server = passwordBackedServer.server
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let harness = makeHarness(
            servers: [server],
            workspaces: [workspace],
            identities: [passwordBackedServer.identity]
        )
        try await harness.credentialStore.saveCredential(
            .password("demo-password"),
            identityID: passwordBackedServer.identity.id
        )
        await harness.model.load()

        await harness.model.beginCredentialRepair(for: workspace.id)

        guard let setup = harness.model.connectionSetup else {
            XCTFail("expected setup state")
            return
        }

        XCTAssertEqual(setup.draft.displayName, server.displayName)
        XCTAssertEqual(setup.draft.sessionName, workspace.sessionName)
        XCTAssertEqual(setup.draft.password, "demo-password")
        XCTAssertEqual(setup.validation, .empty)
        XCTAssertEqual(setup.mode, .editServer(server.id, reconnectWorkspaceID: workspace.id))
    }

    func testCredentialRepairReconnectsOriginalWorkspaceWithoutDuplication() async throws {
        let passwordBackedServer = makePasswordBackedServer()
        let server = passwordBackedServer.server
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let harness = makeHarness(
            servers: [server],
            workspaces: [workspace],
            identities: [passwordBackedServer.identity]
        )
        try await harness.credentialStore.saveCredential(
            .password("old-password"),
            identityID: passwordBackedServer.identity.id
        )
        await harness.model.load()

        await harness.model.beginCredentialRepair(for: workspace.id)
        harness.model.updateDraft { draft in
            draft.password = "new-password"
        }

        await harness.model.saveAndConnect()

        guard
            case .terminal(let activeWorkspaceID) = harness.model.state,
            let activeSession = harness.model.activeSessions.first
        else {
            XCTFail("expected terminal state")
            return
        }

        XCTAssertEqual(activeWorkspaceID, workspace.id)
        XCTAssertEqual(activeSession.target.workspace.id, workspace.id)
        XCTAssertEqual(activeSession.target.workspace.sessionName, workspace.sessionName)
        XCTAssertEqual(activeSession.target.sshAuth.credential, .password("new-password"))

        let snapshot = try await harness.profileRepository.loadSnapshot()
        XCTAssertEqual(snapshot.workspaces.map(\.id), [workspace.id])
        let savedCredential = try await harness.credentialStore.loadCredential(
            identityID: passwordBackedServer.identity.id
        )
        XCTAssertEqual(savedCredential, .password("new-password"))
    }

    func testBeginServerRepairCapturesReconnectWorkspace() async throws {
        let passwordBackedServer = makePasswordBackedServer()
        let server = passwordBackedServer.server
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let harness = makeHarness(
            servers: [server],
            workspaces: [workspace],
            identities: [passwordBackedServer.identity]
        )
        try await harness.credentialStore.saveCredential(
            .password("demo-password"),
            identityID: passwordBackedServer.identity.id
        )
        await harness.model.load()

        await harness.model.beginServerRepair(for: workspace.id)

        guard let setup = harness.model.connectionSetup else {
            XCTFail("expected setup state")
            return
        }

        XCTAssertEqual(setup.draft.displayName, server.displayName)
        XCTAssertEqual(setup.draft.sessionName, workspace.sessionName)
        XCTAssertEqual(setup.draft.password, "demo-password")
        XCTAssertEqual(setup.validation, .empty)
        XCTAssertEqual(setup.mode, .editServer(server.id, reconnectWorkspaceID: workspace.id))
    }

    func testServerRepairReconnectsOriginalWorkspaceWithoutDuplication() async throws {
        let passwordBackedServer = makePasswordBackedServer()
        let server = passwordBackedServer.server
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let harness = makeHarness(
            servers: [server],
            workspaces: [workspace],
            identities: [passwordBackedServer.identity]
        )
        try await harness.credentialStore.saveCredential(
            .password("demo-password"),
            identityID: passwordBackedServer.identity.id
        )
        await harness.model.load()

        await harness.model.beginServerRepair(for: workspace.id)
        harness.model.updateDraft { draft in
            draft.host = "reachable.example.test"
        }

        await harness.model.saveAndConnect()

        guard
            case .terminal(let activeWorkspaceID) = harness.model.state,
            let activeSession = harness.model.activeSessions.first
        else {
            XCTFail("expected terminal state")
            return
        }

        XCTAssertEqual(activeWorkspaceID, workspace.id)
        XCTAssertEqual(activeSession.target.workspace.id, workspace.id)
        XCTAssertEqual(activeSession.target.workspace.sessionName, workspace.sessionName)
        XCTAssertEqual(activeSession.target.server.host, "reachable.example.test")

        let snapshot = try await harness.profileRepository.loadSnapshot()
        XCTAssertEqual(snapshot.workspaces.map(\.id), [workspace.id])
        XCTAssertEqual(snapshot.servers.map(\.host), ["reachable.example.test"])
    }

    func testBeginEditWorkspaceUsesSessionScopedEditing() async throws {
        let passwordBackedServer = makePasswordBackedServer()
        let server = passwordBackedServer.server
        let base = SavedWorkspace(serverID: server.id, sessionName: "base")
        let logs = SavedWorkspace(serverID: server.id, sessionName: "logs")
        let harness = makeHarness(
            servers: [server],
            workspaces: [base, logs],
            identities: [passwordBackedServer.identity]
        )
        try await harness.credentialStore.saveCredential(
            .password("demo-password"),
            identityID: passwordBackedServer.identity.id
        )
        await harness.model.load()

        await harness.model.beginEditWorkspace(serverID: server.id, workspaceID: logs.id)

        guard let setup = harness.model.connectionSetup else {
            XCTFail("expected setup state")
            return
        }

        XCTAssertEqual(setup.draft.displayName, server.displayName)
        XCTAssertEqual(setup.draft.sessionName, "logs")
        XCTAssertEqual(setup.draft.password, "")
        XCTAssertEqual(setup.validation, .empty)
        XCTAssertEqual(setup.mode, .editWorkspace(server.id, logs.id))
    }

    func testEditServerSavesServerWithoutCreatingWorkspaceOrOpeningTerminal() async throws {
        let passwordBackedServer = makePasswordBackedServer()
        let server = passwordBackedServer.server
        let harness = makeHarness(
            servers: [server],
            workspaces: [],
            identities: [passwordBackedServer.identity]
        )
        try await harness.credentialStore.saveCredential(
            .password("demo-password"),
            identityID: passwordBackedServer.identity.id
        )
        await harness.model.load()
        await harness.model.beginEditServer(serverID: server.id)
        harness.model.updateDraft { draft in
            draft.displayName = "Build Host Updated"
            draft.host = "updated.example.com"
            draft.password = "updated-demo-password"
        }

        await harness.model.saveAndConnect()

        XCTAssertEqual(harness.model.state, .library)
        XCTAssertEqual(harness.model.activeSessions, [])
        let snapshot = try await harness.profileRepository.loadSnapshot()
        XCTAssertEqual(snapshot.servers.map(\.displayName), ["Build Host Updated"])
        XCTAssertEqual(snapshot.servers.map(\.host), ["updated.example.com"])
        XCTAssertEqual(snapshot.servers.first?.identityID, passwordBackedServer.identity.id)
        XCTAssertEqual(snapshot.workspaces, [])
        let savedCredential = try await harness.credentialStore.loadCredential(
            identityID: passwordBackedServer.identity.id
        )
        XCTAssertEqual(savedCredential, .password("updated-demo-password"))
    }

    func testEditServerChecksSessionsAgainWithTheSavedProfile() async throws {
        let passwordBackedServer = makePasswordBackedServer()
        let server = passwordBackedServer.server
        let discoverer = RecordingTmuxSessionDiscoverer(results: [
            .failure(
                RemoteProgramFailure.notFound
            ),
            .success(["base"]),
        ])
        let harness = makeHarness(
            servers: [server],
            identities: [passwordBackedServer.identity],
            tmuxSessionDiscoverer: { target, _, _ in
                try await discoverer.discover(target)
            }
        )
        try await harness.credentialStore.saveCredential(
            .password("demo-password"),
            identityID: passwordBackedServer.identity.id
        )
        await harness.model.load()
        let sawMissingTmux = await waitUntil {
            harness.model.sessionDiscovery(for: server.id).tmux.problem == .notFound
        }
        XCTAssertTrue(sawMissingTmux)

        await harness.model.beginEditServer(serverID: server.id)
        harness.model.updateDraft { draft in
            draft.tmuxExecutablePath = "/opt/homebrew/bin/tmux"
        }
        await harness.model.saveAndConnect()

        let didCheckAgain = await waitUntil {
            harness.model.sessionDiscovery(for: server.id).tmux.sessionNames == ["base"]
        }
        XCTAssertTrue(didCheckAgain)
        let targets = await discoverer.targets()
        XCTAssertEqual(targets.last?.server.tmuxExecutablePath, "/opt/homebrew/bin/tmux")
    }

    func testEditServerIgnoresALateResultFromTheOldSessionCheck() async throws {
        let passwordBackedServer = makePasswordBackedServer()
        let server = passwordBackedServer.server
        let discoverer = FirstSuspendingTmuxSessionDiscoverer(laterNames: ["new"])
        let harness = makeHarness(
            servers: [server],
            identities: [passwordBackedServer.identity],
            tmuxSessionDiscoverer: { target, _, _ in
                await discoverer.discover(target)
            }
        )
        try await harness.credentialStore.saveCredential(
            .password("demo-password"),
            identityID: passwordBackedServer.identity.id
        )
        await harness.model.load()
        // The launch check, with the profile from before the edit, stays in flight.
        await discoverer.waitForFirstCall()

        await harness.model.beginEditServer(serverID: server.id)
        harness.model.updateDraft { draft in
            draft.host = "updated.example.com"
        }
        await harness.model.saveAndConnect()

        let didCheckAgain = await waitUntil {
            harness.model.sessionDiscovery(for: server.id).tmux.sessionNames == ["new"]
        }
        XCTAssertTrue(didCheckAgain)
        await discoverer.resumeFirst(with: ["old"])
        let showedOldResult = await waitUntil(timeout: 0.3) {
            harness.model.sessionDiscovery(for: server.id).tmux.sessionNames == ["old"]
        }
        XCTAssertFalse(showedOldResult)
    }

    func testEditServerChecksNoSessionsWhenTheSavedServerFailsToLoad() async throws {
        let passwordBackedServer = makePasswordBackedServer()
        let server = passwordBackedServer.server
        let discoverer = RecordingTmuxSessionDiscoverer(results: [
            .success(["base"]),
            .success(["base"]),
        ])
        let harness = makeHarness(
            servers: [server],
            identities: [passwordBackedServer.identity],
            tmuxSessionDiscoverer: { target, _, _ in
                try await discoverer.discover(target)
            }
        )
        try await harness.credentialStore.saveCredential(
            .password("demo-password"),
            identityID: passwordBackedServer.identity.id
        )
        await harness.model.load()
        let didCheck = await waitUntil {
            harness.model.sessionDiscovery(for: server.id).tmux.sessionNames == ["base"]
        }
        XCTAssertTrue(didCheck)

        await harness.model.beginEditServer(serverID: server.id)
        harness.model.updateDraft { draft in
            draft.host = "updated.example.com"
            draft.password = "updated-password"
        }
        await harness.profileRepository.suspendNextLoad(
            thenThrow: ConnectionProfileRepositoryError.missingServer(server.id)
        )
        let saveTask = Task {
            await harness.model.saveAndConnect()
        }
        await harness.profileRepository.waitForSuspendedLoad()
        await harness.profileRepository.resumeSuspendedLoad()
        _ = await saveTask.value
        guard case .failed = harness.model.state else {
            return XCTFail("expected the reload after the save to fail")
        }

        // The library still has the old host, while the new password is saved.
        harness.model.retryUnavailableServers()
        XCTAssertTrue(harness.model.sessionDiscovery(for: server.id).isIdle)
        try await Task.sleep(for: .milliseconds(300))
        let checkedHosts = await discoverer.targets().map(\.server.host)
        XCTAssertEqual(checkedHosts, [server.host], "Only the launch check should reach a server.")
    }

    func testEditServerFromPasswordToNoneDeletesCredential() async throws {
        let passwordBackedServer = makePasswordBackedServer()
        let server = passwordBackedServer.server
        let harness = makeHarness(
            servers: [server],
            workspaces: [],
            identities: [passwordBackedServer.identity]
        )
        try await harness.credentialStore.saveCredential(
            .password("demo-password"),
            identityID: passwordBackedServer.identity.id
        )
        await harness.model.load()
        await harness.model.beginEditServer(serverID: server.id)
        harness.model.updateDraft { draft in
            draft.authenticationKind = .none
            draft.password = ""
        }

        await harness.model.saveAndConnect()

        XCTAssertEqual(harness.model.state, .library)
        let snapshot = try await harness.profileRepository.loadSnapshot()
        let identity = try XCTUnwrap(snapshot.identity(id: passwordBackedServer.identity.id))
        let savedCredential = try await harness.credentialStore.loadCredential(
            identityID: passwordBackedServer.identity.id
        )
        XCTAssertEqual(identity.authenticationKind, .none)
        XCTAssertNil(savedCredential)
    }

    func testEditServerFromPasswordToNoneRestoresCredentialWhenServerSaveFails() async throws {
        let passwordBackedServer = makePasswordBackedServer()
        let server = passwordBackedServer.server
        let harness = makeHarness(
            servers: [server],
            workspaces: [],
            identities: [passwordBackedServer.identity]
        )
        try await harness.credentialStore.saveCredential(
            .password("demo-password"),
            identityID: passwordBackedServer.identity.id
        )
        await harness.model.load()
        await harness.model.beginEditServer(serverID: server.id)
        harness.model.updateDraft { draft in
            draft.authenticationKind = .none
            draft.password = ""
        }
        await harness.profileRepository.failNextSaveServer(
            with: ConnectionProfileRepositoryError.missingServer(server.id)
        )

        await harness.model.saveAndConnect()

        let snapshot = try await harness.profileRepository.loadSnapshot()
        let identity = try XCTUnwrap(snapshot.identity(id: passwordBackedServer.identity.id))
        let savedCredential = try await harness.credentialStore.loadCredential(
            identityID: passwordBackedServer.identity.id
        )
        XCTAssertEqual(identity, passwordBackedServer.identity)
        XCTAssertEqual(savedCredential, .password("demo-password"))
    }

    func testEditServerRestoresIdentityAndCredentialWhenServerSaveFails() async throws {
        let passwordBackedServer = makePasswordBackedServer()
        let server = passwordBackedServer.server
        let harness = makeHarness(
            servers: [server],
            workspaces: [],
            identities: [passwordBackedServer.identity]
        )
        try await harness.credentialStore.saveCredential(
            .password("demo-password"),
            identityID: passwordBackedServer.identity.id
        )
        await harness.model.load()
        await harness.model.beginEditServer(serverID: server.id)
        harness.model.updateDraft { draft in
            draft.displayName = "Build Host Updated"
            draft.password = "updated-demo-password"
        }
        await harness.profileRepository.failNextSaveServer(
            with: ConnectionProfileRepositoryError.missingServer(server.id)
        )

        await harness.model.saveAndConnect()

        let snapshot = try await harness.profileRepository.loadSnapshot()
        let restoredIdentity = try XCTUnwrap(snapshot.identity(id: passwordBackedServer.identity.id))
        let restoredCredential = try await harness.credentialStore.loadCredential(
            identityID: passwordBackedServer.identity.id
        )
        XCTAssertEqual(restoredIdentity, passwordBackedServer.identity)
        XCTAssertEqual(restoredCredential, .password("demo-password"))
    }

    func testEditServerRefreshesIdleActiveSessionAuthBeforeAttach() async throws {
        let passwordBackedServer = makePasswordBackedServer()
        let server = passwordBackedServer.server
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let modelFactory = RecordingTerminalScreenModelFactory()
        let transportFactory = RecordingRootTransportFactory()
        let harness = makeHarness(
            servers: [server],
            workspaces: [workspace],
            identities: [passwordBackedServer.identity],
            transportFactory: { target, trustedHostStore, _ in
                transportFactory.makeTransport(
                    target: target,
                    trustedHostStore: trustedHostStore
                )
            },
            terminalScreenModelFactory: modelFactory.factory
        )
        try await harness.credentialStore.saveCredential(
            .password("demo-password"),
            identityID: passwordBackedServer.identity.id
        )
        await harness.model.load()
        await harness.model.connect(to: workspace.id)
        let originalSession = try XCTUnwrap(harness.model.activeSessions.first)
        let originalModel = harness.model.terminalRuntime(for: originalSession).tmuxModel

        await harness.model.beginEditServer(serverID: server.id)
        harness.model.updateDraft { draft in
            draft.host = "updated.example.com"
            draft.username = "deploy"
            draft.password = "updated-demo-password"
        }

        await harness.model.saveAndConnect()

        let refreshedSession = try XCTUnwrap(harness.model.activeSessions.first)
        XCTAssertEqual(harness.model.state, .terminal(workspace.id))
        XCTAssertEqual(refreshedSession.instanceID, originalSession.instanceID)
        XCTAssertEqual(refreshedSession.target.server.host, "updated.example.com")
        XCTAssertEqual(refreshedSession.target.server.username, "deploy")
        XCTAssertEqual(refreshedSession.target.sshAuth.username, "deploy")
        XCTAssertEqual(refreshedSession.target.sshAuth.credential, .password("updated-demo-password"))
        // A connecting model is not replaced by the edit (it would drop
        // the user's session); the refreshed target applies to the NEXT
        // runtime attempt.
        let refreshedModel = harness.model.terminalRuntime(for: refreshedSession).tmuxModel
        XCTAssertTrue(originalModel === refreshedModel)
        XCTAssertEqual(modelFactory.createdKeys.count, 1)

        harness.model.reconnectActiveSession(workspace.id, source: .manualButton)
        let attachedTarget = try XCTUnwrap(transportFactory.targets.last)
        XCTAssertEqual(attachedTarget.server.host, "updated.example.com")
        XCTAssertEqual(attachedTarget.server.username, "deploy")
        XCTAssertEqual(attachedTarget.sshAuth.username, "deploy")
        XCTAssertEqual(attachedTarget.sshAuth.credential, .password("updated-demo-password"))
    }

    func testEditServerKeepsRunningAttachmentTargetPinnedToVisibleTerminal() async throws {
        let passwordBackedServer = makePasswordBackedServer()
        let server = passwordBackedServer.server
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let modelFactory = RecordingTerminalScreenModelFactory()
        let attachmentFactory = RecordingAttachmentTransferServiceFactory()
        let harness = makeHarness(
            servers: [server],
            workspaces: [workspace],
            identities: [passwordBackedServer.identity],
            attachmentTransferServiceFactory: attachmentFactory.factory,
            terminalScreenModelFactory: modelFactory.factory
        )
        try await harness.credentialStore.saveCredential(
            .password("demo-password"),
            identityID: passwordBackedServer.identity.id
        )
        await harness.model.load()
        await harness.model.connect(to: workspace.id)
        let originalSession = try XCTUnwrap(harness.model.activeSessions.first)
        let runningModel = harness.model.terminalRuntime(for: originalSession).tmuxModel
        await waitForConnecting(runningModel)

        await harness.model.beginEditServer(serverID: server.id)
        harness.model.updateDraft { draft in
            draft.host = "updated.example.com"
            draft.username = "deploy"
            draft.password = "updated-demo-password"
        }

        await harness.model.saveAndConnect()

        let refreshedSession = try XCTUnwrap(harness.model.activeSessions.first)
        XCTAssertEqual(refreshedSession.target.server.host, "updated.example.com")
        XCTAssertEqual(refreshedSession.target.sshAuth.username, "deploy")
        XCTAssertTrue(runningModel === harness.model.terminalRuntime(for: refreshedSession).tmuxModel)

        let entry = try XCTUnwrap(harness.model.activeTerminalScreenEntries.first)
        _ = entry.attachmentTransferServiceFactory()

        let attachmentTarget = try XCTUnwrap(attachmentFactory.targets.last)
        XCTAssertEqual(attachmentTarget.server.host, server.host)
        XCTAssertEqual(attachmentTarget.server.username, server.username)
        XCTAssertEqual(attachmentTarget.sshAuth.username, server.username)
        XCTAssertEqual(attachmentTarget.sshAuth.credential, .password("demo-password"))

        await harness.model.askToDelete(RemoteSessionIdentity(serverID: server.id, locator: workspace.locator))
        harness.model.answerDeletePrompt(agreed: true)
        let refused = await waitUntil { harness.model.deletePrompt != nil }
        XCTAssertTrue(refused)
        XCTAssertEqual(harness.model.activeSessions.first?.id, workspace.id)
    }

    func testEditWorkspaceSavesSessionWithoutOpeningTerminalOrChangingLastOpenedTime() async throws {
        let lastOpenedAt = Date(timeIntervalSince1970: 500)
        let server = SavedServer(
            displayName: "Build Host",
            host: "build.example.test",
            username: "builder"
        )
        let workspace = SavedWorkspace(
            serverID: server.id,
            sessionName: "base",
            lastOpenedAt: lastOpenedAt
        )
        let harness = makeHarness(servers: [server], workspaces: [workspace])
        try await harness.credentialHelper.savePassword("demo-password", for: server.id)
        await harness.model.load()
        await harness.model.beginEditWorkspace(serverID: server.id, workspaceID: workspace.id)
        harness.model.updateDraft { draft in
            draft.sessionName = "logs"
        }

        await harness.model.saveAndConnect()

        XCTAssertEqual(harness.model.state, .library)
        XCTAssertEqual(harness.model.activeSessions, [])
        let snapshot = try await harness.profileRepository.loadSnapshot()
        XCTAssertEqual(snapshot.workspaces.map(\.sessionName), ["logs"])
        XCTAssertEqual(snapshot.workspaces.first?.lastOpenedAt, lastOpenedAt)
    }

    func testEditActiveWorkspaceRefreshesScreenPresentationWithoutReplacingModel() async throws {
        let settings = TerminalSettings(fontSize: 13, theme: .remuxLight)
        let server = SavedServer(
            displayName: "Build Host",
            host: "build.example.test",
            username: "builder"
        )
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let modelFactory = RecordingTerminalScreenModelFactory()
        let harness = makeHarness(
            servers: [server],
            workspaces: [workspace],
            settings: settings,
            terminalScreenModelFactory: modelFactory.factory
        )
        try await harness.credentialHelper.savePassword("demo-password", for: server.id)
        await harness.model.load()
        await harness.model.connect(to: workspace.id)

        let sessionBeforeEdit = try XCTUnwrap(harness.model.activeSessions.first)
        let terminalModel = harness.model.terminalRuntime(for: sessionBeforeEdit).tmuxModel
        XCTAssertEqual(harness.model.activeTerminalScreenEntries.first?.presentation.sessionName, "base")

        await harness.model.beginEditWorkspace(serverID: server.id, workspaceID: workspace.id)
        harness.model.updateDraft { draft in
            draft.sessionName = "logs"
        }

        await harness.model.saveAndConnect()

        let sessionAfterEdit = try XCTUnwrap(harness.model.activeSessions.first)
        let entry = try XCTUnwrap(harness.model.activeTerminalScreenEntries.first)
        XCTAssertEqual(sessionAfterEdit.instanceID, sessionBeforeEdit.instanceID)
        XCTAssertTrue(entry.runtime.tmuxModel === terminalModel)
        XCTAssertEqual(entry.presentation.workspaceID, workspace.id)
        XCTAssertEqual(entry.presentation.sessionName, "logs")
        XCTAssertEqual(entry.presentation.terminalTheme, settings.theme)
        XCTAssertEqual(sessionAfterEdit.target.workspace.sessionName, "logs")
    }

    func testConnectMultipleWorkspacesKeepsBothActiveWhileReturningToLibrary() async throws {
        let server = SavedServer(
            displayName: "Build Host",
            host: "build.example.test",
            username: "builder"
        )
        let base = SavedWorkspace(serverID: server.id, sessionName: "base")
        let logs = SavedWorkspace(serverID: server.id, sessionName: "logs")
        let harness = makeHarness(servers: [server], workspaces: [base, logs])
        try await harness.credentialHelper.savePassword("demo-password", for: server.id)

        await harness.model.load()
        await harness.model.connect(to: base.id)
        await harness.model.showLibrary()
        await harness.model.connect(to: logs.id)

        XCTAssertEqual(Set(harness.model.activeSessions.map(\.id)), Set([base.id, logs.id]))
        XCTAssertEqual(harness.model.state, .terminal(logs.id))

        await harness.model.showLibrary()

        XCTAssertEqual(harness.model.state, .library)
        XCTAssertEqual(Set(harness.model.activeSessions.map(\.id)), Set([base.id, logs.id]))

        harness.model.showActiveSession(base.id)

        XCTAssertEqual(harness.model.state, .terminal(base.id))
    }

    func testConnectInstallsTerminalModelForActiveAttempt() async throws {
        let server = SavedServer(
            displayName: "Build Host",
            host: "build.example.test",
            username: "builder"
        )
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let modelFactory = RecordingTerminalScreenModelFactory()
        let harness = makeHarness(
            servers: [server],
            workspaces: [workspace],
            terminalScreenModelFactory: modelFactory.factory
        )
        try await harness.credentialHelper.savePassword("secret", for: server.id)

        await harness.model.load()
        await harness.model.connect(to: workspace.id)

        let session = try XCTUnwrap(harness.model.activeSessions.first)
        let key = TerminalRuntimeAttemptKey(session: session)
        let terminalModel = harness.model.terminalRuntime(for: session).tmuxModel

        XCTAssertTrue(harness.model.hasTerminalRuntime(for: session))
        XCTAssertEqual(modelFactory.createdKeys, [key])
        XCTAssertTrue(terminalModel === modelFactory.createdModels[key])
    }

    func testConnectUsesLinkedPasswordIdentity() async throws {
        let identity = SSHIdentity(
            name: "Deploy Password",
            authenticationKind: .password
        )
        let server = SavedServer(
            displayName: "Build Host",
            host: "build.example.test",
            username: "builder",
            identityID: identity.id
        )
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let harness = makeHarness(
            servers: [server],
            workspaces: [workspace],
            identities: [identity]
        )
        try await harness.credentialStore.saveCredential(.password("identity-secret"), identityID: identity.id)

        await harness.model.load()
        await harness.model.connect(to: workspace.id)

        let session = try XCTUnwrap(harness.model.activeSessions.first)
        XCTAssertEqual(session.target.sshAuth.credential, .password("identity-secret"))
        XCTAssertEqual(session.target.sshAuth.identityID, identity.id)
        XCTAssertEqual(session.target.sshAuth.displayLabel, "Deploy Password")
    }

    func testNewWorkspaceUsesLinkedPasswordIdentity() async throws {
        let identity = SSHIdentity(
            name: "Deploy Password",
            authenticationKind: .password
        )
        let server = SavedServer(
            displayName: "Build Host",
            host: "build.example.test",
            username: "builder",
            identityID: identity.id
        )
        let harness = makeHarness(servers: [server], identities: [identity])
        try await harness.credentialStore.saveCredential(.password("identity-secret"), identityID: identity.id)

        await harness.model.load()
        harness.model.beginNewWorkspace(for: server.id)
        harness.model.updateDraft { draft in
            draft.sessionName = "logs"
        }

        await harness.model.saveAndConnect()

        let session = try XCTUnwrap(harness.model.activeSessions.first)
        XCTAssertEqual(session.target.workspace.sessionName, "logs")
        XCTAssertEqual(session.target.sshAuth.credential, .password("identity-secret"))
        XCTAssertEqual(session.target.sshAuth.identityID, identity.id)
    }

    func testConnectUsesLinkedNoneIdentity() async throws {
        let identity = SSHIdentity(
            name: "Tailscale Node",
            authenticationKind: .none
        )
        let server = SavedServer(
            displayName: "Build Host",
            host: "build.example.test",
            username: "builder",
            identityID: identity.id
        )
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let harness = makeHarness(
            servers: [server],
            workspaces: [workspace],
            identities: [identity]
        )
        await harness.model.load()
        await harness.model.connect(to: workspace.id)

        let session = try XCTUnwrap(harness.model.activeSessions.first)
        XCTAssertEqual(session.target.sshAuth.credential, .none)
        XCTAssertEqual(session.target.sshAuth.identityID, identity.id)
        XCTAssertEqual(session.target.sshAuth.displayLabel, "Tailscale Node")
        let savedCredential = try await harness.credentialStore.loadCredential(identityID: identity.id)
        XCTAssertNil(savedCredential)
    }

    func testActiveTerminalScreenEntriesPairSessionsWithExactAttemptModels() async throws {
        let server = SavedServer(
            displayName: "Build Host",
            host: "build.example.test",
            username: "builder"
        )
        let base = SavedWorkspace(serverID: server.id, sessionName: "base")
        let logs = SavedWorkspace(serverID: server.id, sessionName: "logs")
        let modelFactory = RecordingTerminalScreenModelFactory()
        let harness = makeHarness(
            servers: [server],
            workspaces: [base, logs],
            terminalScreenModelFactory: modelFactory.factory
        )
        try await harness.credentialHelper.savePassword("secret", for: server.id)

        await harness.model.load()
        await harness.model.connect(to: base.id)
        await harness.model.connect(to: logs.id)

        let entries = harness.model.activeTerminalScreenEntries
        XCTAssertEqual(entries.map(\.id), harness.model.activeSessions.map(\.id))
        XCTAssertEqual(entries.map(\.instanceID), harness.model.activeSessions.map(\.instanceID))

        for (entry, session) in zip(entries, harness.model.activeSessions) {
            let key = TerminalRuntimeAttemptKey(session: session)
            let recordedModel = try XCTUnwrap(modelFactory.createdModels[key])

            XCTAssertEqual(entry.runtimeAttemptKey, key)
            XCTAssertTrue(entry.runtime.tmuxModel === recordedModel)
            XCTAssertEqual(entry.presentation.workspaceID, session.target.workspace.id)
            XCTAssertEqual(entry.presentation.sessionName, session.target.workspace.sessionName)
            XCTAssertEqual(entry.presentation.terminalTheme, session.target.terminalSettings.theme)
        }
    }

    func testShowLibraryKeepsOwnedTerminalModelsAlive() async throws {
        let server = SavedServer(
            displayName: "Build Host",
            host: "build.example.test",
            username: "builder"
        )
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let modelFactory = RecordingTerminalScreenModelFactory()
        let harness = makeHarness(
            servers: [server],
            workspaces: [workspace],
            terminalScreenModelFactory: modelFactory.factory
        )
        try await harness.credentialHelper.savePassword("secret", for: server.id)

        await harness.model.load()
        await harness.model.connect(to: workspace.id)
        let session = try XCTUnwrap(harness.model.activeSessions.first)
        let terminalModel = harness.model.terminalRuntime(for: session).tmuxModel

        await harness.model.showLibrary()

        XCTAssertEqual(harness.model.state, .library)
        XCTAssertTrue(harness.model.terminalRuntime(for: session).tmuxModel === terminalModel)
    }

    func testDisconnectActiveSessionStopsOwnedTerminalModel() async throws {
        let server = SavedServer(
            displayName: "Build Host",
            host: "build.example.test",
            username: "builder"
        )
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let modelFactory = RecordingTerminalScreenModelFactory()
        let harness = makeHarness(
            servers: [server],
            workspaces: [workspace],
            terminalScreenModelFactory: modelFactory.factory
        )
        try await harness.credentialHelper.savePassword("secret", for: server.id)

        await harness.model.load()
        await harness.model.connect(to: workspace.id)
        let session = try XCTUnwrap(harness.model.activeSessions.first)
        let terminalModel = harness.model.terminalRuntime(for: session).tmuxModel
        await waitForConnecting(terminalModel)

        harness.model.disconnectActiveSession(workspace.id)

        XCTAssertFalse(harness.model.hasTerminalRuntime(for: session))
        XCTAssertEqual(harness.model.state, .library)
        await waitForStopped(terminalModel)
    }

    func testAppLifecyclePhaseForegroundReportsDisconnectedModel() async throws {
        let server = SavedServer(
            displayName: "Build Host",
            host: "build.example.test",
            username: "builder"
        )
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let modelFactory = RecordingTerminalScreenModelFactory()
        let harness = makeHarness(
            servers: [server],
            workspaces: [workspace],
            terminalScreenModelFactory: modelFactory.factory
        )
        try await harness.credentialHelper.savePassword("secret", for: server.id)

        await harness.model.load()
        await harness.model.connect(to: workspace.id)
        let session = try XCTUnwrap(harness.model.activeSessions.first)
        let terminalModel = harness.model.terminalRuntime(for: session).tmuxModel
        await waitForConnecting(terminalModel)

        // Disconnect outside the terminal screen so the root's
        // auto-reconnect policy does not replace the model.
        await harness.model.showLibrary()
        await terminalModel.session?.disconnect()
        let didDetach = await waitUntil(timeout: 5) {
            if case .detached = terminalModel.session?.state { return true }
            return false
        }
        XCTAssertTrue(didDetach)

        // Foreground re-reports the disconnected state with the
        // foreground source so the root's policy can act on it.
        modelFactory.clearRecordedUpdates()
        harness.model.handleAppLifecyclePhase(.active)
        let foregroundReports = modelFactory.recordedUpdates.filter {
            $0.source == .foreground
        }
        XCTAssertEqual(foregroundReports.count, 1)
        XCTAssertNotNil(foregroundReports.first?.state.disconnectedReason)
    }

    func testAppLifecyclePhaseDoesNotInventForegroundStateForConnectingModel() async throws {
        let server = SavedServer(
            displayName: "Build Host",
            host: "build.example.test",
            username: "builder"
        )
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let modelFactory = RecordingTerminalScreenModelFactory()
        let harness = makeHarness(
            servers: [server],
            workspaces: [workspace],
            terminalScreenModelFactory: modelFactory.factory
        )
        try await harness.credentialHelper.savePassword("secret", for: server.id)

        await harness.model.load()
        harness.model.handleAppLifecyclePhase(.active)
        await harness.model.connect(to: workspace.id)
        let session = try XCTUnwrap(harness.model.activeSessions.first)
        let terminalModel = harness.model.terminalRuntime(for: session).tmuxModel
        await waitForConnecting(terminalModel)

        modelFactory.clearRecordedUpdates()
        harness.model.handleAppLifecyclePhase(.active)
        XCTAssertTrue(modelFactory.recordedUpdates.allSatisfy {
            $0.source != .foreground
        })
    }

    func testAppLifecyclePhaseDoesNotForwardToReplacedTerminalModel() async throws {
        let server = SavedServer(
            displayName: "Build Host",
            host: "build.example.test",
            username: "builder"
        )
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let modelFactory = RecordingTerminalScreenModelFactory()
        let harness = makeHarness(
            servers: [server],
            workspaces: [workspace],
            terminalScreenModelFactory: modelFactory.factory
        )
        try await harness.credentialHelper.savePassword("secret", for: server.id)

        await harness.model.load()
        await harness.model.connect(to: workspace.id)
        let oldSession = try XCTUnwrap(harness.model.activeSessions.first)
        let oldModel = harness.model.terminalRuntime(for: oldSession).tmuxModel
        await waitForConnecting(oldModel)

        harness.model.reconnectActiveSession(workspace.id, source: .manualButton)
        let newSession = try XCTUnwrap(harness.model.activeSessions.first)
        XCTAssertNotEqual(newSession.instanceID, oldSession.instanceID)
        await waitForStopped(oldModel)

        modelFactory.clearRecordedUpdates()
        harness.model.handleAppLifecyclePhase(.active)
        XCTAssertTrue(modelFactory.recordedUpdates.allSatisfy {
            $0.instanceID != oldSession.instanceID
        })
    }

    func testReconnectStopsOldAttemptModelAndInstallsNewAttemptModel() async throws {
        let server = SavedServer(
            displayName: "Build Host",
            host: "build.example.test",
            username: "builder"
        )
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let modelFactory = RecordingTerminalScreenModelFactory()
        let harness = makeHarness(
            servers: [server],
            workspaces: [workspace],
            terminalScreenModelFactory: modelFactory.factory
        )
        try await harness.credentialHelper.savePassword("secret", for: server.id)

        await harness.model.load()
        await harness.model.connect(to: workspace.id)
        let oldSession = try XCTUnwrap(harness.model.activeSessions.first)
        let oldModel = harness.model.terminalRuntime(for: oldSession).tmuxModel
        await waitForConnecting(oldModel)

        harness.model.reconnectActiveSession(workspace.id, source: .manualButton)

        let newSession = try XCTUnwrap(harness.model.activeSessions.first)
        XCTAssertNotEqual(newSession.instanceID, oldSession.instanceID)
        XCTAssertFalse(harness.model.hasTerminalRuntime(for: oldSession))
        XCTAssertTrue(harness.model.hasTerminalRuntime(for: newSession))
        await waitForStopped(oldModel)
        XCTAssertTrue(harness.model.hasTerminalRuntime(for: newSession))
        XCTAssertEqual(
            modelFactory.createdKeys,
            [TerminalRuntimeAttemptKey(session: oldSession), TerminalRuntimeAttemptKey(session: newSession)]
        )
    }

    func testRepeatedConnectToSameWorkspaceStopsOldAttemptModel() async throws {
        let server = SavedServer(
            displayName: "Build Host",
            host: "build.example.test",
            username: "builder"
        )
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let modelFactory = RecordingTerminalScreenModelFactory()
        let harness = makeHarness(
            servers: [server],
            workspaces: [workspace],
            terminalScreenModelFactory: modelFactory.factory
        )
        try await harness.credentialHelper.savePassword("secret", for: server.id)

        await harness.model.load()
        await harness.model.connect(to: workspace.id)
        let oldSession = try XCTUnwrap(harness.model.activeSessions.first)
        let oldModel = harness.model.terminalRuntime(for: oldSession).tmuxModel
        await waitForConnecting(oldModel)

        await harness.model.connect(to: workspace.id)

        let newSession = try XCTUnwrap(harness.model.activeSessions.first)
        XCTAssertNotEqual(newSession.instanceID, oldSession.instanceID)
        XCTAssertFalse(harness.model.hasTerminalRuntime(for: oldSession))
        XCTAssertTrue(harness.model.hasTerminalRuntime(for: newSession))
        await waitForStopped(oldModel)
    }

    /// Remove lets go of a session open here and forgets the phone's record of it; nothing is sent to its computer.
    func testRemoveSessionLetsGoAndForgetsTheRecordOnly() async throws {
        let server = SavedServer(
            displayName: "Build Host",
            host: "build.example.test",
            username: "builder"
        )
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let modelFactory = RecordingTerminalScreenModelFactory()
        let ended = SessionEndRecorder()
        let harness = makeHarness(
            servers: [server],
            workspaces: [workspace],
            sessionEnder: { session, _ in ended.record(session) },
            terminalScreenModelFactory: modelFactory.factory
        )
        try await harness.credentialHelper.savePassword("secret", for: server.id)

        await harness.model.load()
        await harness.model.connect(to: workspace.id)
        let session = try XCTUnwrap(harness.model.activeSessions.first)
        let terminalModel = harness.model.terminalRuntime(for: session).tmuxModel
        await waitForConnecting(terminalModel)

        await harness.model.removeSession(workspace.id)

        XCTAssertEqual(harness.model.state, .library)
        XCTAssertFalse(harness.model.hasTerminalRuntime(for: session))
        XCTAssertTrue(harness.model.library.workspaces.isEmpty)
        XCTAssertNil(harness.model.deletePrompt)
        await waitForStopped(terminalModel)
        XCTAssertEqual(ended.sessions, [])
    }

    /// Delete asks first, in words that say the session ends on its computer; agreed, it ends it there, and the row
    /// leaves at once: its record, and its computer's listing of it.
    func testDeleteAsksThenEndsATmuxSessionOnItsComputer() async throws {
        let pair = makePasswordBackedServer()
        let workspace = SavedWorkspace(serverID: pair.server.id, sessionName: "base")
        let ended = SessionEndRecorder()
        let harness = makeHarness(
            servers: [pair.server],
            workspaces: [workspace],
            identities: [pair.identity],
            tmuxSessionDiscoverer: { _, _, _ in ["base", "logs", "$0", "base;"] },
            sessionEnder: { session, _ in ended.record(session) }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()
        await harness.model.refreshSessionsAndWait(for: pair.server.id)
        for name in ["$0", "base;"] {
            let locator = SessionLocator(backend: .tmux, name: name)
            await harness.model.askToDelete(RemoteSessionIdentity(serverID: pair.server.id, locator: locator))
            guard case .failure = harness.model.deletePrompt else { return XCTFail("Offered to delete \(name)") }
            harness.model.answerDeletePrompt(agreed: false)
        }
        let identity = RemoteSessionIdentity(serverID: pair.server.id, locator: workspace.locator)
        let row = SessionRow(session: identity, saved: workspace.id)
        XCTAssertEqual(harness.model.sessionRowActions(row), SessionRowActions(edit: .edit, deletes: true))

        await harness.model.askToDelete(identity)

        XCTAssertEqual(harness.model.deletePrompt, .question(SessionDeleteQuestion(
            session: identity, name: "base", ending: .named(pair.server)
        )))
        XCTAssertEqual(harness.model.deletePrompt?.alert, GhosttyCloseAlert(
            title: "Delete “base”?",
            message: "This will permanently delete the session from Build Host.",
            action: "Delete",
            confirmIdentifier: "session.delete.confirm"
        ))

        harness.model.answerDeletePrompt(agreed: true)
        let didEnd = await waitUntil { ended.sessions == [workspace.locator] }
        XCTAssertTrue(didEnd)
        let didForget = await waitUntil { harness.model.library.workspaces.isEmpty }
        XCTAssertTrue(didForget)
        XCTAssertNil(harness.model.deletePrompt)
    }

    func testDeleteKeepsTheSavedSessionIfTheServerChangedWhileWaiting() async throws {
        let pair = makePasswordBackedServer()
        let workspace = SavedWorkspace(serverID: pair.server.id, sessionName: "base")
        let started = LockedFlag()
        let (wait, reply) = AsyncStream<Void>.makeStream()
        defer { reply.finish() }
        let listings = SessionEndRecorder()
        let harness = makeHarness(
            servers: [pair.server],
            workspaces: [workspace],
            identities: [pair.identity],
            tmuxSessionDiscoverer: { _, _, _ in
                listings.record(workspace.locator)
                return ["base"]
            },
            sessionEnder: { _, target in
                XCTAssertEqual(target.server.host, pair.server.host)
                started.value = true
                for await _ in wait {}
            }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        let model = harness.model
        await model.load()
        await model.refreshSessionsAndWait(for: pair.server.id)
        await model.askToDelete(RemoteSessionIdentity(serverID: pair.server.id, locator: workspace.locator))
        model.answerDeletePrompt(agreed: true)
        guard await waitUntil(condition: { started.value }) else { return XCTFail("Delete never started") }

        await model.beginEditServer(serverID: pair.server.id)
        model.updateDraft { $0.host = "changed.example.test" }
        await model.saveAndConnect()
        await model.refreshSessionsAndWait(for: pair.server.id)
        XCTAssertEqual(model.library.server(id: pair.server.id)?.host, "changed.example.test")
        let beforeReply = listings.sessions.count
        reply.finish()
        let refreshed = await waitUntil { listings.sessions.count > beforeReply }
        XCTAssertTrue(refreshed)
        XCTAssertNotNil(model.library.workspace(id: workspace.id))
    }

    /// Cancel sends nothing and leaves everything as it was.
    func testDeleteCancelledEndsNothing() async throws {
        let pair = makePasswordBackedServer()
        let workspace = SavedWorkspace(serverID: pair.server.id, sessionName: "base")
        let ended = SessionEndRecorder()
        let harness = makeHarness(
            servers: [pair.server],
            workspaces: [workspace],
            identities: [pair.identity],
            tmuxSessionDiscoverer: { _, _, _ in ["base"] },
            sessionEnder: { session, _ in ended.record(session) }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()
        await harness.model.refreshSessionsAndWait(for: pair.server.id)
        let identity = RemoteSessionIdentity(serverID: pair.server.id, locator: workspace.locator)

        await harness.model.askToDelete(identity)
        harness.model.answerDeletePrompt(agreed: false)
        await Task.yield()

        XCTAssertNil(harness.model.deletePrompt)
        XCTAssertEqual(harness.model.library.workspaces, [workspace])
        XCTAssertEqual(ended.sessions, [])
    }

    func testHerdrDeleteConfirmationIgnoresLastListedRunningState() async throws {
        let pair = makePasswordBackedServer()
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity],
            herdrSessionDiscoverer: { _, _, _ in
                [DiscoveredSession(name: "notes", isRunning: false), DiscoveredSession(name: "work", isRunning: true)]
            }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()
        await harness.model.refreshSessionsAndWait(for: pair.server.id)
        for name in ["notes", "work"] {
            let identity = RemoteSessionIdentity(
                serverID: pair.server.id, locator: SessionLocator(backend: .herdr, name: name)
            )
            XCTAssertEqual(harness.model.sessionRowActions(SessionRow(session: identity)), SessionRowActions(deletes: true))
            await harness.model.askToDelete(identity)
            XCTAssertEqual(harness.model.deletePrompt?.alert, GhosttyCloseAlert(
                title: "Delete “\(name)”?",
                message: "This will permanently delete the session from Build Host.",
                action: "Delete",
                confirmIdentifier: "session.delete.confirm"
            ))
            harness.model.answerDeletePrompt(agreed: false)
        }
    }

    /// A Delete the computer refused leaves the session as Disconnect would: let go, its record kept and its row listed;
    /// it says why, in the program's words, and the computer's listing is read again.
    func testFailedDeleteOfAnOpenSessionLeavesItLetGoAndSaysWhy() async throws {
        let pair = makePasswordBackedServer()
        let workspace = SavedWorkspace(serverID: pair.server.id, sessionName: "base")
        let modelFactory = RecordingTerminalScreenModelFactory()
        let listings = SessionEndRecorder()
        let harness = makeHarness(
            servers: [pair.server],
            workspaces: [workspace],
            identities: [pair.identity],
            tmuxSessionDiscoverer: { _, _, _ in
                listings.record(workspace.locator)
                return ["base"]
            },
            sessionEnder: { _, _ in throw RemoteSessionEndError.refused("can't find session: base") },
            terminalScreenModelFactory: modelFactory.factory
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()
        await harness.model.refreshSessionsAndWait(for: pair.server.id)
        await harness.model.connect(to: workspace.id)
        let opened = try XCTUnwrap(harness.model.activeSessions.first)
        XCTAssertEqual(harness.model.state, .terminal(workspace.id))
        let identity = RemoteSessionIdentity(serverID: pair.server.id, locator: workspace.locator)
        let listedBefore = listings.sessions.count

        await harness.model.askToDelete(identity)
        harness.model.answerDeletePrompt(agreed: true)

        let didFail = await waitUntil { harness.model.deletePrompt != nil }
        XCTAssertTrue(didFail)
        XCTAssertEqual(harness.model.deletePrompt, .failure(SessionDeleteFailure(
            title: "Couldn’t Delete “base”",
            message: "can't find session: base"
        )))
        XCTAssertEqual(harness.model.state, .library)
        XCTAssertTrue(harness.model.activeSessions.isEmpty)
        XCTAssertFalse(harness.model.hasTerminalRuntime(for: opened))
        XCTAssertEqual(harness.model.library.workspaces.map(\.id), [workspace.id])
        XCTAssertEqual(harness.model.sessionDiscovery(for: pair.server.id).tmux.sessionNames, ["base"])
        let didListAgain = await waitUntil { listings.sessions.count > listedBefore }
        XCTAssertTrue(didListAgain)

        harness.model.answerDeletePrompt(agreed: false)
        XCTAssertNil(harness.model.deletePrompt)
    }

    /// A Delete that can't reach the computer changes nothing on the phone: a session not open here keeps its record
    /// and its row, from the last listing, which the failed check keeps.
    func testFailedDeleteWithTheComputerGoneKeepsTheRow() async throws {
        let pair = makePasswordBackedServer()
        let workspace = SavedWorkspace(serverID: pair.server.id, sessionName: "base")
        let gone = LockedFlag()
        let harness = makeHarness(
            servers: [pair.server],
            workspaces: [workspace],
            identities: [pair.identity],
            tmuxSessionDiscoverer: { _, _, _ in
                if gone.value { throw RemuxSSHConnectError.unreachable(underlying: URLError(.cannotConnectToHost)) }
                return ["base"]
            },
            sessionEnder: { _, _ in throw RemuxSSHConnectError.unreachable(underlying: URLError(.cannotConnectToHost)) }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()
        await harness.model.refreshSessionsAndWait(for: pair.server.id)
        let identity = RemoteSessionIdentity(serverID: pair.server.id, locator: workspace.locator)
        await harness.model.askToDelete(identity)
        gone.value = true

        harness.model.answerDeletePrompt(agreed: true)
        let didFail = await waitUntil {
            if case .failure? = harness.model.deletePrompt { return true }
            return false
        }
        XCTAssertTrue(didFail)
        XCTAssertEqual(harness.model.deletePrompt?.alert.title, "Couldn’t Delete “base”")
        await harness.model.refreshSessionsAndWait(for: pair.server.id)
        XCTAssertEqual(harness.model.library.workspaces.map(\.id), [workspace.id])
        XCTAssertEqual(harness.model.sessionDiscovery(for: pair.server.id).tmux.sessionNames, ["base"])
        XCTAssertTrue(SessionReconciliation.includesSavedWorkspace(workspace, discoveries: harness.model.sessionDiscoveries))
    }

    /// A Herdr core session's Delete asks in core's own sentence, on a link opened for the question when no screen holds
    /// one. Cancel lets the link go. Agreed, core closes the space as the desktop's Close Space does, its saved record
    /// goes, and the link is let go once core has answered.
    func testDeleteClosesAHerdrCoreSpaceThatIsntOpenHere() async throws {
        let pair = makePasswordBackedServer()
        let layout = #"{"spaces":[{"id":"s1","name":"work","tabs":[]}]}"#
        let transports = HerdrCoreTransports()
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity],
            herdrCoreBridgeOpener: { _, _, _ in
                let transport = try await Self.herdrCore(layout: layout)
                await transports.append(transport)
                return transport
            }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()
        await harness.model.refreshSessionsAndWait(for: pair.server.id)
        let listed = try XCTUnwrap(harness.model.sessionDiscovery(for: pair.server.id).herdrCore.sessions.first)
        let locator = listed.locator(on: .herdrCore)
        let saved = SavedWorkspace(serverID: pair.server.id, backend: .herdrCore, sessionName: "work", core: locator.core)
        try await harness.profileRepository.saveWorkspace(saved)
        await harness.model.load()
        let identity = RemoteSessionIdentity(serverID: pair.server.id, locator: locator)
        XCTAssertEqual(
            harness.model.sessionRowActions(SessionRow(session: identity, saved: saved.id)),
            SessionRowActions(deletes: true)
        )
        let settled = await waitUntil(timeout: 5) { !harness.model.sessionDiscovery(for: pair.server.id).isLoading }
        XCTAssertTrue(settled)

        await harness.model.askToDelete(identity)
        guard case .question(let asked)? = harness.model.deletePrompt, case .core = asked.ending else {
            return XCTFail("\(String(describing: harness.model.deletePrompt))")
        }
        XCTAssertEqual(asked.confirmation.title, "Delete “work”?")
        XCTAssertTrue(asked.confirmation.message.hasPrefix("Its "), asked.confirmation.message)
        harness.model.answerDeletePrompt(agreed: false)
        for _ in 0..<200 where await !transports.allClosed() {
            try await Task.sleep(for: .milliseconds(10))
        }
        let cancelledLetGo = await transports.allClosed()
        XCTAssertTrue(cancelledLetGo, "Cancel kept the link")

        await harness.model.askToDelete(identity)
        harness.model.answerDeletePrompt(agreed: true)
        let opened = await transports.last
        let transport = try XCTUnwrap(opened)
        // The link reads the layout again after its subscription; the close goes from that read.
        let read = try await CoreTest.request(transport, "doc.get", index: 1)
        await transport.serve(CoreTest.reply(read.id, #"{"value":\#(layout),"version":1}"#))
        let write = try await CoreTest.request(transport, "doc.set")
        await transport.serve(CoreTest.reply(write.id, #"{"version":2}"#))
        let forgotten = await waitUntil(timeout: 5) { harness.model.library.workspace(id: saved.id) == nil }
        XCTAssertTrue(forgotten, "the deleted space is still saved")
        for _ in 0..<200 where await !transports.allClosed() {
            try await Task.sleep(for: .milliseconds(10))
        }
        let agreedLetGo = await transports.allClosed()
        XCTAssertTrue(agreedLetGo, "the link was kept after core answered")
        XCTAssertNil(harness.model.deletePrompt)
    }

    /// A row's actions read the session's state: open here, saved, listed, and whether its computer answers.
    func testRowActionsFollowTheSessionsState() async throws {
        let pair = makePasswordBackedServer()
        let workspace = SavedWorkspace(serverID: pair.server.id, sessionName: "base")
        let failing = LockedFlag()
        let harness = makeHarness(
            servers: [pair.server],
            workspaces: [workspace],
            identities: [pair.identity],
            tmuxSessionDiscoverer: { _, _, _ in
                if failing.value { throw RemuxSSHConnectError.unreachable(underlying: URLError(.cannotConnectToHost)) }
                return ["base"]
            },
            herdrSessionDiscoverer: { _, _, _ in
                if failing.value { throw RemuxSSHConnectError.unreachable(underlying: URLError(.cannotConnectToHost)) }
                return [DiscoveredSession(name: "default", isRunning: true)]
            }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()
        await harness.model.refreshSessionsAndWait(for: pair.server.id)
        let identity = RemoteSessionIdentity(serverID: pair.server.id, locator: workspace.locator)
        let saved = SessionRow(session: identity, saved: workspace.id)
        let recent = SessionRow(session: identity, saved: workspace.id, isRecent: true)
        let herdrDefault = SessionRow(session: RemoteSessionIdentity(
            serverID: pair.server.id, locator: SessionLocator(backend: .herdr, name: "default")
        ))

        XCTAssertEqual(harness.model.sessionRowActions(saved), SessionRowActions(edit: .edit, deletes: true))
        XCTAssertEqual(harness.model.sessionRowActions(recent), SessionRowActions(edit: .edit, removes: true))
        XCTAssertEqual(harness.model.sessionRowActions(herdrDefault), SessionRowActions())

        await harness.model.connect(to: workspace.id)
        XCTAssertEqual(
            harness.model.sessionRowActions(saved),
            SessionRowActions(disconnects: true, edit: .edit, deletes: true)
        )
        harness.model.disconnectActiveSession(workspace.id)

        failing.value = true
        await harness.model.refreshSessionsAndWait(for: pair.server.id)
        XCTAssertEqual(harness.model.sessionRowActions(saved), SessionRowActions(edit: .edit, removes: true))
    }

    func testDeleteServerStopsAssociatedTerminalModels() async throws {
        let passwordBackedServer = makePasswordBackedServer()
        let server = passwordBackedServer.server
        let base = SavedWorkspace(serverID: server.id, sessionName: "base")
        let logs = SavedWorkspace(serverID: server.id, sessionName: "logs")
        let modelFactory = RecordingTerminalScreenModelFactory()
        let harness = makeHarness(
            servers: [server],
            workspaces: [base, logs],
            identities: [passwordBackedServer.identity],
            terminalScreenModelFactory: modelFactory.factory
        )
        try await harness.credentialStore.saveCredential(
            .password("secret"),
            identityID: passwordBackedServer.identity.id
        )

        await harness.model.load()
        await harness.model.connect(to: base.id)
        await harness.model.connect(to: logs.id)
        let sessions = harness.model.activeSessions

        await harness.model.deleteServer(server.id)

        XCTAssertEqual(harness.model.state, .library)
        XCTAssertTrue(harness.model.activeSessions.isEmpty)
        XCTAssertTrue(sessions.allSatisfy { !harness.model.hasTerminalRuntime(for: $0) })
        let snapshot = try await harness.profileRepository.loadSnapshot()
        let credential = try await harness.credentialStore.loadCredential(
            identityID: passwordBackedServer.identity.id
        )
        XCTAssertTrue(snapshot.identities.isEmpty)
        XCTAssertNil(credential)
    }

    func testFailedSettingsSaveKeepsActiveTerminalAndPreviousSettings() async throws {
        let server = SavedServer(
            displayName: "Build Host",
            host: "build.example.test",
            username: "builder"
        )
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let transportFactory = RecordingRootTransportFactory()
        let modelFactory = RecordingTerminalScreenModelFactory()
        let harness = makeHarness(
            servers: [server],
            workspaces: [workspace],
            settingsRepository: FailingSaveTerminalSettingsRepository(),
            transportFactory: { target, trustedHostStore, sshConnectionPool in
                _ = sshConnectionPool
                return transportFactory.makeTransport(
                    target: target,
                    trustedHostStore: trustedHostStore
                )
            },
            terminalScreenModelFactory: modelFactory.factory
        )
        try await harness.credentialHelper.savePassword("secret", for: server.id)

        await harness.model.load()
        await harness.model.connect(to: workspace.id)
        let session = try XCTUnwrap(harness.model.activeSessions.first)
        let terminalModel = harness.model.terminalRuntime(for: session).tmuxModel
        await waitForConnecting(terminalModel)
        let previousSettings = harness.model.terminalSettings

        await harness.model.updateTerminalSettings { settings in
            settings.fontSize = 19
        }

        XCTAssertEqual(harness.model.state, .terminal(workspace.id))
        XCTAssertEqual(harness.model.terminalSettings, previousSettings)
        XCTAssertEqual(harness.model.activeSessions.map(\.id), [workspace.id])
        XCTAssertEqual(harness.model.activeTerminalScreenEntries.map(\.id), [workspace.id])
        XCTAssertTrue(harness.model.hasTerminalRuntime(for: session))
        XCTAssertTrue(harness.model.terminalRuntime(for: session).tmuxModel === terminalModel)
        XCTAssertNotNil(terminalModel.session)
        XCTAssertTrue(harness.model.terminalSettingsSaveFailed)

        harness.model.dismissTerminalSettingsSaveFailure()

        XCTAssertFalse(harness.model.terminalSettingsSaveFailed)
    }

    func testRuntimeDisconnectMarksActiveSessionDisconnected() async throws {
        let server = SavedServer(
            displayName: "Build Host",
            host: "build.example.test",
            username: "builder"
        )
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let harness = makeHarness(servers: [server], workspaces: [workspace])
        try await harness.credentialHelper.savePassword("secret", for: server.id)
        await harness.model.load()
        await harness.model.connect(to: workspace.id)
        await harness.model.showLibrary()

        let instanceID = try XCTUnwrap(harness.model.activeSessions.first?.instanceID)
        let reason = TerminalDisconnectReason(
            kind: .transportIO,
            message: "tmux transport write failed: closed"
        )

        let outcome = harness.model.handleTerminalRuntimeStateUpdate(
            TerminalRuntimeStateUpdate(
                workspaceID: workspace.id,
                instanceID: instanceID,
                state: .disconnected(reason),
                source: .runtime
            )
        )

        XCTAssertEqual(outcome, .applied(.disconnected(reason)))
        XCTAssertEqual(harness.model.activeSessions.first?.runtimeState, .disconnected(reason))
        XCTAssertEqual(harness.model.state, .library)
    }

    func testRuntimeUpdateOutcomeReportsMissingSessionWithoutMutation() {
        let harness = makeHarness()
        let update = TerminalRuntimeStateUpdate(
            workspaceID: UUID(),
            instanceID: UUID(),
            state: .connected,
            source: .readiness
        )

        let outcome = harness.model.handleTerminalRuntimeStateUpdate(update)

        XCTAssertEqual(outcome, .missingSession)
        XCTAssertTrue(harness.model.activeSessions.isEmpty)
        XCTAssertEqual(harness.model.state, .loading)
    }

    func testConnectingRuntimeUpdatePreservesReconnectingState() async throws {
        let server = SavedServer(
            displayName: "Build Host",
            host: "build.example.test",
            username: "builder"
        )
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let harness = makeHarness(servers: [server], workspaces: [workspace])
        try await harness.credentialHelper.savePassword("secret", for: server.id)
        await harness.model.load()
        await harness.model.connect(to: workspace.id)

        harness.model.reconnectActiveSession(workspace.id, source: .manualButton)
        let instanceID = try XCTUnwrap(harness.model.activeSessions.first?.instanceID)

        let outcome = harness.model.handleTerminalRuntimeStateUpdate(
            TerminalRuntimeStateUpdate(
                workspaceID: workspace.id,
                instanceID: instanceID,
                state: .connecting,
                source: .runtime
            )
        )

        XCTAssertEqual(outcome, .applied(.reconnecting(.manualButton)))
        XCTAssertEqual(harness.model.activeSessions.first?.runtimeState, .reconnecting(.manualButton))
    }

    func testTappingDisconnectedActiveSessionRecreatesTerminalRuntime() async throws {
        let server = SavedServer(
            displayName: "Build Host",
            host: "build.example.test",
            username: "builder"
        )
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let harness = makeHarness(servers: [server], workspaces: [workspace])
        try await harness.credentialHelper.savePassword("secret", for: server.id)
        await harness.model.load()
        await harness.model.connect(to: workspace.id)
        await harness.model.showLibrary()

        let oldInstanceID = try XCTUnwrap(harness.model.activeSessions.first?.instanceID)
        let reason = TerminalDisconnectReason(
            kind: .transportIO,
            message: "tmux transport disconnected after 2048 bytes"
        )
        harness.model.handleTerminalRuntimeStateUpdate(
            TerminalRuntimeStateUpdate(
                workspaceID: workspace.id,
                instanceID: oldInstanceID,
                state: .disconnected(reason),
                source: .runtime
            )
        )

        harness.model.showActiveSession(workspace.id)

        let session = try XCTUnwrap(harness.model.activeSessions.first)
        XCTAssertNotEqual(session.instanceID, oldInstanceID)
        XCTAssertEqual(session.runtimeState, .reconnecting(.activeSessionTap))
        XCTAssertEqual(harness.model.state, .terminal(workspace.id))
    }

    /// Remux creates a tmux session only when asked: opening a saved one and reconnecting attach, Restart creates.
    func testOnlyRestartCreatesASavedSession() async throws {
        let pair = makePasswordBackedServer()
        let workspace = SavedWorkspace(serverID: pair.server.id, sessionName: "base")
        let factory = RecordingTerminalScreenModelFactory()
        let harness = makeHarness(
            servers: [pair.server],
            workspaces: [workspace],
            identities: [pair.identity],
            terminalScreenModelFactory: factory.factory
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()

        await harness.model.connect(to: workspace.id)
        harness.model.reconnectActiveSession(workspace.id, source: .manualButton)
        harness.model.reconnectActiveSession(workspace.id, source: .restart)
        harness.model.reconnectActiveSession(workspace.id, source: .transportLoss)

        XCTAssertEqual(factory.createdTargets.map(\.opening), [.attach, .attach, .create, .attach])
    }

    func testNewSessionCreatesTheSession() async throws {
        let pair = makePasswordBackedServer()
        let factory = RecordingTerminalScreenModelFactory()
        let harness = makeHarness(
            servers: [pair.server],
            identities: [pair.identity],
            terminalScreenModelFactory: factory.factory
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()

        XCTAssertTrue(harness.model.beginNewWorkspace(for: pair.server.id))
        harness.model.updateDraft { $0.sessionName = "fresh" }
        _ = await harness.model.saveAndConnect()

        XCTAssertEqual(factory.createdTargets.map(\.opening), [.create])
        XCTAssertEqual(factory.createdTargets.first?.workspace.sessionName, "fresh")
    }

    func testTrustHostKeyUpdatesTrustAndReconnectsActiveSession() async throws {
        let pair = makePasswordBackedServer()
        let server = pair.server
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let harness = makeHarness(
            servers: [server],
            workspaces: [workspace],
            identities: [pair.identity]
        )
        try await harness.credentialHelper.savePassword("secret", for: server.id)
        try saveTrustedHostIdentity(
            TrustedHostIdentity(
                serverID: server.id,
                host: server.host,
                keyType: "ssh-ed25519",
                openSSHPublicKey: "ssh-ed25519 trusted",
                trustedAt: Date(timeIntervalSince1970: 1)
            ),
            root: harness.trustedHostRoot
        )
        await harness.model.load()
        await harness.model.connect(to: workspace.id)

        let oldSession = try XCTUnwrap(harness.model.activeSessions.first)
        let challenge = SSHHostKeyTrustChallenge(
            kind: .changed,
            serverID: server.id,
            host: server.host,
            trustedKeyType: "ssh-ed25519",
            trustedOpenSSHPublicKey: "ssh-ed25519 trusted",
            receivedKeyType: "ecdsa-sha2-nistp256",
            receivedOpenSSHPublicKey: "ecdsa-sha2-nistp256 cmVjZWl2ZWQ="
        )
        let reason = TerminalDisconnectReason(
            kind: .hostKey,
            message: "host key changed",
            hostKeyChallenge: challenge
        )
        _ = harness.model.handleTerminalRuntimeStateUpdate(
            TerminalRuntimeStateUpdate(
                workspaceID: workspace.id,
                instanceID: oldSession.instanceID,
                state: .disconnected(reason),
                source: .runtime
            )
        )

        harness.model.trustHostKeyAndReconnect(workspace.id)

        let identities = try loadTrustedHostIdentities(root: harness.trustedHostRoot)
        XCTAssertEqual(identities.count, 1)
        XCTAssertEqual(identities[0].serverID, server.id)
        XCTAssertEqual(identities[0].keyType, "ecdsa-sha2-nistp256")
        XCTAssertEqual(
            identities[0].openSSHPublicKey,
            "ecdsa-sha2-nistp256 cmVjZWl2ZWQ="
        )

        let session = try XCTUnwrap(harness.model.activeSessions.first)
        XCTAssertNotEqual(session.instanceID, oldSession.instanceID)
        XCTAssertEqual(session.runtimeState, .reconnecting(.manualButton))
        XCTAssertEqual(harness.model.state, .terminal(workspace.id))
    }

    func testAutomaticTransportReconnectIsBoundedUntilManualReconnect() async throws {
        let server = SavedServer(
            displayName: "Build Host",
            host: "build.example.test",
            username: "builder"
        )
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let harness = makeHarness(servers: [server], workspaces: [workspace])
        try await harness.credentialHelper.savePassword("secret", for: server.id)
        await harness.model.load()
        await harness.model.connect(to: workspace.id)

        let firstInstanceID = try XCTUnwrap(harness.model.activeSessions.first?.instanceID)
        let reason = TerminalDisconnectReason(
            kind: .transportIO,
            message: "tmux transport ended: closed"
        )
        let firstOutcome = harness.model.handleTerminalRuntimeStateUpdate(
            TerminalRuntimeStateUpdate(
                workspaceID: workspace.id,
                instanceID: firstInstanceID,
                state: .disconnected(reason),
                source: .runtime
            )
        )

        var session = try XCTUnwrap(harness.model.activeSessions.first)
        XCTAssertEqual(
            firstOutcome,
            .automaticReconnectStarted(source: .transportLoss, state: .disconnected(reason))
        )
        XCTAssertNotEqual(session.instanceID, firstInstanceID)
        XCTAssertEqual(session.runtimeState, .reconnecting(.transportLoss))
        XCTAssertTrue(session.automaticReconnectAttemptedSources.contains(.transportLoss))

        let secondInstanceID = session.instanceID
        let secondOutcome = harness.model.handleTerminalRuntimeStateUpdate(
            TerminalRuntimeStateUpdate(
                workspaceID: workspace.id,
                instanceID: secondInstanceID,
                state: .disconnected(reason),
                source: .runtime
            )
        )

        session = try XCTUnwrap(harness.model.activeSessions.first)
        XCTAssertEqual(
            secondOutcome,
            .automaticReconnectSkipped(source: .transportLoss, state: .disconnected(reason))
        )
        XCTAssertEqual(session.instanceID, secondInstanceID)
        XCTAssertEqual(session.runtimeState, .disconnected(reason))
    }

    func testForegroundDisconnectRequestsForegroundReconnect() async throws {
        let server = SavedServer(
            displayName: "Build Host",
            host: "build.example.test",
            username: "builder"
        )
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let harness = makeHarness(servers: [server], workspaces: [workspace])
        try await harness.credentialHelper.savePassword("secret", for: server.id)
        await harness.model.load()
        await harness.model.connect(to: workspace.id)

        let instanceID = try XCTUnwrap(harness.model.activeSessions.first?.instanceID)
        let reason = TerminalDisconnectReason(
            kind: .transportIO,
            message: "tmux transport unavailable after foreground"
        )
        let outcome = harness.model.handleTerminalRuntimeStateUpdate(
            TerminalRuntimeStateUpdate(
                workspaceID: workspace.id,
                instanceID: instanceID,
                state: .disconnected(reason),
                source: .foreground
            )
        )

        let session = try XCTUnwrap(harness.model.activeSessions.first)
        XCTAssertEqual(
            outcome,
            .automaticReconnectStarted(source: .foreground, state: .disconnected(reason))
        )
        XCTAssertNotEqual(session.instanceID, instanceID)
        XCTAssertEqual(session.runtimeState, .reconnecting(.foreground))
        XCTAssertTrue(session.automaticReconnectAttemptedSources.contains(.foreground))
    }

    func testReadinessDisconnectDoesNotRequestAutomaticReconnect() async throws {
        let server = SavedServer(
            displayName: "Build Host",
            host: "build.example.test",
            username: "builder"
        )
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let harness = makeHarness(servers: [server], workspaces: [workspace])
        try await harness.credentialHelper.savePassword("secret", for: server.id)
        await harness.model.load()
        await harness.model.connect(to: workspace.id)

        let instanceID = try XCTUnwrap(harness.model.activeSessions.first?.instanceID)
        let reason = TerminalDisconnectReason(
            kind: .transportIO,
            message: "readiness observed disconnected"
        )
        let outcome = harness.model.handleTerminalRuntimeStateUpdate(
            TerminalRuntimeStateUpdate(
                workspaceID: workspace.id,
                instanceID: instanceID,
                state: .disconnected(reason),
                source: .readiness
            )
        )

        let session = try XCTUnwrap(harness.model.activeSessions.first)
        XCTAssertEqual(outcome, .applied(.disconnected(reason)))
        XCTAssertEqual(session.instanceID, instanceID)
        XCTAssertEqual(session.runtimeState, .disconnected(reason))
        XCTAssertTrue(session.automaticReconnectAttemptedSources.isEmpty)
    }

    func testRuntimeStateReportTrackerReportsForegroundDisconnectAfterRuntimeDisconnect() {
        var tracker = TerminalRuntimeStateReportTracker()
        let reason = TerminalDisconnectReason(
            kind: .transportIO,
            message: "tmux transport ended: closed"
        )
        let disconnectedState = TerminalRuntimeState.disconnected(reason)

        XCTAssertTrue(tracker.shouldReport(state: .connecting, source: .readiness))
        XCTAssertFalse(tracker.shouldReport(state: .connecting, source: .foreground))
        XCTAssertTrue(tracker.shouldReport(state: disconnectedState, source: .runtime))
        XCTAssertFalse(tracker.shouldReport(state: disconnectedState, source: .readiness))
        XCTAssertTrue(tracker.shouldReport(state: disconnectedState, source: .foreground))
        XCTAssertFalse(tracker.shouldReport(state: disconnectedState, source: .foreground))
        XCTAssertFalse(tracker.shouldReport(state: disconnectedState, source: .runtime))
    }

    func testNonAutomaticDisconnectReasonsDoNotAutoReconnect() async throws {
        let reasons = [
            TerminalDisconnectReason(kind: .authentication, message: "permission denied"),
            TerminalDisconnectReason(kind: .hostKey, message: "host key changed"),
            TerminalDisconnectReason(kind: .profile, message: "invalid profile"),
            TerminalDisconnectReason(kind: .remoteExit, message: "remote exited"),
            TerminalDisconnectReason(kind: .runtime, message: "runtime rejected output"),
            TerminalDisconnectReason(kind: .userClosed, message: "closed by user"),
            TerminalDisconnectReason(kind: .unknown, message: "unknown failure"),
        ]

        for reason in reasons {
            let server = SavedServer(
                displayName: "Build Host",
                host: "build.example.test",
                username: "builder"
            )
            let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
            let harness = makeHarness(servers: [server], workspaces: [workspace])
            try await harness.credentialHelper.savePassword("secret", for: server.id)
            await harness.model.load()
            await harness.model.connect(to: workspace.id)

            let instanceID = try XCTUnwrap(harness.model.activeSessions.first?.instanceID)
            harness.model.handleTerminalRuntimeStateUpdate(
                TerminalRuntimeStateUpdate(
                    workspaceID: workspace.id,
                    instanceID: instanceID,
                    state: .disconnected(reason),
                    source: .runtime
                )
            )

            let session = try XCTUnwrap(harness.model.activeSessions.first)
            XCTAssertEqual(session.instanceID, instanceID, "\(reason.kind)")
            XCTAssertEqual(session.runtimeState, .disconnected(reason), "\(reason.kind)")
            XCTAssertTrue(session.automaticReconnectAttemptedSources.isEmpty, "\(reason.kind)")
            XCTAssertEqual(harness.model.state, .terminal(workspace.id), "\(reason.kind)")
        }
    }

    func testStaleRuntimeFailureCallbackAfterReconnectIsIgnored() async throws {
        let server = SavedServer(
            displayName: "Build Host",
            host: "build.example.test",
            username: "builder"
        )
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let harness = makeHarness(servers: [server], workspaces: [workspace])
        try await harness.credentialHelper.savePassword("secret", for: server.id)
        await harness.model.load()
        await harness.model.connect(to: workspace.id)

        let oldInstanceID = try XCTUnwrap(harness.model.activeSessions.first?.instanceID)
        harness.model.reconnectActiveSession(workspace.id, source: .manualButton)
        let newInstanceID = try XCTUnwrap(harness.model.activeSessions.first?.instanceID)
        XCTAssertNotEqual(newInstanceID, oldInstanceID)

        let outcome = harness.model.handleTerminalRuntimeStateUpdate(
            TerminalRuntimeStateUpdate(
                workspaceID: workspace.id,
                instanceID: oldInstanceID,
                state: .disconnected(
                    TerminalDisconnectReason(
                        kind: .transportIO,
                        message: "stale tmux transport write failed: closed"
                    )
                ),
                source: .runtime
            )
        )

        let session = try XCTUnwrap(harness.model.activeSessions.first)
        XCTAssertEqual(outcome, .staleInstance(current: newInstanceID, stale: oldInstanceID))
        XCTAssertEqual(session.instanceID, newInstanceID)
        XCTAssertEqual(session.runtimeState, .reconnecting(.manualButton))
    }

    func testConnectPreparesTransportAndTerminalClaimsPreparedTransport() async throws {
        let server = SavedServer(
            displayName: "Build Host",
            host: "build.example.test",
            username: "builder"
        )
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let transportFactory = RecordingRootTransportFactory()
        let harness = makeHarness(
            servers: [server],
            workspaces: [workspace],
            transportFactory: { target, trustedHostStore, sshConnectionPool in
                _ = sshConnectionPool
                return transportFactory.makeTransport(
                    target: target,
                    trustedHostStore: trustedHostStore
                )
            }
        )
        try await harness.credentialHelper.savePassword("secret", for: server.id)

        await harness.model.load()
        await harness.model.connect(to: workspace.id)

        let prepared = await waitUntil {
            transportFactory.events.contains { event in
                if case .prepared = event { return true }
                return false
            }
        }
        XCTAssertTrue(prepared)

        // The activation's model claimed the prepared transport (eager
        // connect): exactly one transport exists, and a later request
        // for the same target must create a fresh one because the pool
        // was consumed.
        let target = try XCTUnwrap(harness.model.activeSessions.first?.target)
        let createdID = try XCTUnwrap(transportFactory.createdIDs.last)
        XCTAssertEqual(transportFactory.createdIDs.count, 1)

        let fresh = harness.model.makeTransport(for: target)
        let freshTransport = try XCTUnwrap(fresh as? RecordingRootTmuxControlTransport)
        XCTAssertNotEqual(freshTransport.id, createdID)
    }

    func testDisconnectSelectedSessionSelectsRemainingRuntimeSession() async throws {
        let server = SavedServer(
            displayName: "Build Host",
            host: "build.example.test",
            username: "builder"
        )
        let base = SavedWorkspace(serverID: server.id, sessionName: "base")
        let logs = SavedWorkspace(serverID: server.id, sessionName: "logs")
        let harness = makeHarness(servers: [server], workspaces: [base, logs])
        try await harness.credentialHelper.savePassword("demo-password", for: server.id)

        await harness.model.load()
        await harness.model.connect(to: base.id)
        await harness.model.connect(to: logs.id)

        harness.model.disconnectActiveSession(logs.id)

        XCTAssertEqual(harness.model.state, .terminal(base.id))
        XCTAssertEqual(harness.model.activeSessions.map(\.id), [base.id])
    }

    func testDisconnectSelectedSessionSelectsNextInDisplayedOrder() async throws {
        let server = SavedServer(
            displayName: "Build Host",
            host: "build.example.test",
            username: "builder"
        )
        let zeta = SavedWorkspace(serverID: server.id, sessionName: "zeta")
        let mid = SavedWorkspace(serverID: server.id, sessionName: "mid")
        let alpha = SavedWorkspace(serverID: server.id, sessionName: "alpha")
        let harness = makeHarness(servers: [server], workspaces: [zeta, mid, alpha])
        try await harness.credentialHelper.savePassword("demo-password", for: server.id)

        await harness.model.load()
        await harness.model.connect(to: zeta.id)
        await harness.model.connect(to: mid.id)
        await harness.model.connect(to: alpha.id)
        harness.model.showActiveSession(mid.id)

        harness.model.disconnectActiveSession(mid.id)

        // Displayed order is most-recent-first: [alpha, mid, zeta].
        // The session taking mid's display position is zeta.
        XCTAssertEqual(harness.model.state, .terminal(zeta.id))
    }

    func testUpdateTerminalSettingsPersistsSettings() async throws {
        let harness = makeHarness()
        await harness.model.load()
        let updated = TerminalSettings(fontSize: 18, theme: .remuxLight)

        await harness.model.updateTerminalSettings { settings in
            settings = updated
        }

        XCTAssertEqual(harness.model.terminalSettings, updated)
        let savedSettings = try await harness.settingsRepository.loadSettings()
        XCTAssertEqual(savedSettings, updated)
    }

    func testUpdateTerminalSettingsRefreshesActiveSessionModelsWithoutReplacingRuntimeAttempt() async throws {
        let server = SavedServer(
            displayName: "Build Host",
            host: "build.example.test",
            username: "builder"
        )
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let factory = RecordingTerminalScreenModelFactory()
        let harness = makeHarness(
            servers: [server],
            workspaces: [workspace],
            settings: TerminalSettings(fontSize: nil, theme: .remuxDark),
            terminalScreenModelFactory: factory.factory
        )
        try await harness.credentialHelper.savePassword("demo-password", for: server.id)

        await harness.model.load()
        await harness.model.connect(to: workspace.id)

        let originalSession = try XCTUnwrap(harness.model.activeSessions.first)
        let originalKey = TerminalRuntimeAttemptKey(session: originalSession)
        let originalModel = try XCTUnwrap(factory.createdModels[originalKey])
        let updated = TerminalSettings(
            fontSize: nil,
            theme: .remuxLight,
            zoomMultipaneWindowsByDefault: true
        )

        await harness.model.updateTerminalSettings { settings in
            settings = updated
        }

        let refreshedSession = try XCTUnwrap(harness.model.activeSessions.first)
        XCTAssertEqual(refreshedSession.instanceID, originalSession.instanceID)
        XCTAssertEqual(refreshedSession.target.terminalSettings, updated)
        XCTAssertTrue(harness.model.hasTerminalRuntime(for: refreshedSession))
        XCTAssertTrue(originalModel === harness.model.terminalRuntime(for: refreshedSession).tmuxModel)
        XCTAssertEqual(
            harness.model.activeTerminalScreenEntries.first?.presentation.terminalTheme,
            updated.theme
        )

        var rsaUpdated = updated
        rsaUpdated.allowInsecureRSAHostKeys = true
        await harness.model.updateTerminalSettings { settings in
            settings = rsaUpdated
        }

        let rsaRefreshedSession = try XCTUnwrap(harness.model.activeSessions.first)
        XCTAssertEqual(rsaRefreshedSession.instanceID, originalSession.instanceID)
        XCTAssertEqual(rsaRefreshedSession.target.terminalSettings, rsaUpdated)
        XCTAssertTrue(originalModel === harness.model.terminalRuntime(for: rsaRefreshedSession).tmuxModel)

        var toolbarUpdated = rsaUpdated
        toolbarUpdated.toolbarKeys = TerminalToolbarKeys(
            first: .pageDown,
            second: .control,
            third: .home
        )
        await harness.model.updateTerminalSettings { settings in
            settings = toolbarUpdated
        }

        let toolbarRefreshedSession = try XCTUnwrap(harness.model.activeSessions.first)
        let toolbarEntry = try XCTUnwrap(harness.model.activeTerminalScreenEntries.first)
        XCTAssertEqual(toolbarRefreshedSession.instanceID, originalSession.instanceID)
        XCTAssertEqual(toolbarEntry.runtimeAttemptKey, originalKey)
        XCTAssertEqual(toolbarEntry.presentation.toolbarKeys, toolbarUpdated.toolbarKeys)
        XCTAssertTrue(originalModel === harness.model.terminalRuntime(for: toolbarRefreshedSession).tmuxModel)
        XCTAssertEqual(factory.createdKeys, [originalKey])
        let savedSettings = try await harness.settingsRepository.loadSettings()
        XCTAssertEqual(savedSettings, toolbarUpdated)
    }

    private func makeHarness(
        servers: [SavedServer] = [],
        workspaces: [SavedWorkspace] = [],
        identities: [SSHIdentity] = [],
        settings: TerminalSettings = .default,
        settingsRepository: (any TerminalSettingsRepository)? = nil,
        transportFactory: (@Sendable (
            SessionTarget,
            TrustedHostStore,
            RemuxSSHRootService
        ) -> any TmuxControlTransport)? = nil,
        sshConnectionPrewarmer: (@Sendable (
            SessionTarget,
            TrustedHostStore,
            RemuxSSHRootService
        ) async -> Void)? = nil,
        sshConnectionChecker: (@Sendable (String, RemuxSSHRootService) async -> Void)? = nil,
        networkPath: TestNetworkPath = TestNetworkPath(),
        attachmentTransferServiceFactory: (@Sendable (
            SessionTarget,
            TrustedHostStore,
            RemuxSSHRootService
        ) -> any GhosttyAttachmentTransferService)? = nil,
        tmuxSessionDiscoverer: (@Sendable (
            SessionTarget,
            TrustedHostStore,
            RemuxSSHRootService
        ) async throws -> [String])? = nil,
        sshAccessVerifier: (@Sendable (
            SessionTarget,
            TrustedHostStore,
            RemuxSSHRootService
        ) async throws -> Void)? = nil,
        publicKeyInstaller: SSHPublicKeyInstaller? = nil,
        herdrBridgeOpener: (@Sendable (
            SessionTarget,
            HerdrBridgeKind,
            TrustedHostStore,
            RemuxSSHRootService
        ) async throws -> any HerdrBridgeTransport)? = nil,
        herdrSessionDiscoverer: (@Sendable (
            SessionTarget,
            TrustedHostStore,
            RemuxSSHRootService
        ) async throws -> [DiscoveredSession])? = nil,
        herdrCoreBridgeOpener: (@Sendable (
            SessionTarget,
            TrustedHostStore,
            RemuxSSHRootService
        ) async throws -> any HerdrBridgeTransport)? = nil,
        sessionEnder: (@Sendable (SessionLocator, SessionTarget) async throws -> Void)? = nil,
        terminalScreenModelFactory: RemuxRootModel.TerminalScreenModelFactory? = nil
    ) -> RemuxRootModelHarness {
        let profileRepository = TestConnectionProfileRepository(
            servers: servers,
            workspaces: workspaces,
            identities: identities
        )
        let settingsRepository = settingsRepository ?? TestTerminalSettingsRepository(settings: settings)
        let shortcutRepository = FileBackedShortcutRepository(rootURL: temporaryRoot())
        let credentialStore = TestSSHCredentialStore()
        let credentialHelper = TestServerCredentialStore(
            profileRepository: profileRepository,
            credentialStore: credentialStore
        )
        let trustedHostRoot = temporaryRoot()
        let trustedHostStore = TrustedHostStore(rootURL: trustedHostRoot)
        let resolvedTransportFactory = transportFactory ?? { _, _, _ in
            DeterministicTmuxControlTransport(chunks: [])
        }
        let resolvedSSHConnectionPrewarmer = sshConnectionPrewarmer ?? { _, _, _ in }
        let resolvedAttachmentTransferServiceFactory = attachmentTransferServiceFactory ?? { _, _, _ in
            FailingGhosttyAttachmentTransferService()
        }
        let resolvedTmuxSessionDiscoverer = tmuxSessionDiscoverer ?? { _, _, _ in [] }
        let resolvedHerdrSessionDiscoverer = herdrSessionDiscoverer ?? { _, _, _ in [] }
        let resolvedPublicKeyInstaller = publicKeyInstaller ?? makePublicKeyInstaller(
            recorder: RootModelPublicKeyInstallerRecorder(results: [])
        )
        let resolvedTerminalScreenModelFactory = terminalScreenModelFactory ?? makeTestTerminalScreenModel
        let dependencies = RemuxAppDependencies(
            profileRepository: profileRepository,
            settingsRepository: settingsRepository,
            shortcutRepository: shortcutRepository,
            credentialStore: credentialStore,
            trustedHostStore: trustedHostStore,
            publicKeyInstaller: resolvedPublicKeyInstaller,
            transportFactory: resolvedTransportFactory,
            sshConnectionPrewarmer: resolvedSSHConnectionPrewarmer,
            sshConnectionChecker: sshConnectionChecker ?? { _, _ in },
            attachmentTransferServiceFactory: resolvedAttachmentTransferServiceFactory,
            tmuxSessionDiscoverer: { target, trustedHostStore, sshRootService in
                SessionListing(
                    executablePath: Self.tmuxPath,
                    sessions: try await resolvedTmuxSessionDiscoverer(target, trustedHostStore, sshRootService)
                        .map { DiscoveredSession(name: $0, isRunning: true) }
                )
            },
            herdrSessionDiscoverer: { target, trustedHostStore, sshRootService in
                SessionListing(
                    executablePath: Self.herdrPath,
                    sessions: try await resolvedHerdrSessionDiscoverer(target, trustedHostStore, sshRootService)
                )
            },
            sessionEnder: { session, target, _, _ in
                try await sessionEnder?(session, target)
            },
            sshAccessVerifier: sshAccessVerifier ?? { _, _, _ in },
            herdrBridgeOpener: herdrBridgeOpener ?? { _, _, _, _ in
                throw HerdrBridgeError.channel("this test opens no Herdr bridge")
            },
            // Unless a test says otherwise, the server runs a core with nothing in it.
            herdrCoreBridgeOpener: herdrCoreBridgeOpener ?? { _, _, _ in
                try await Self.herdrCore(layout: #"{"spaces":[]}"#)
            },
            debugConnectionSeeder: { _, _ in false }
        )

        return RemuxRootModelHarness(
            model: RemuxRootModel(
                dependencies: dependencies,
                terminalScreenModelFactory: resolvedTerminalScreenModelFactory,
                makeNetworkPathObserver: { onPathChange in
                    networkPath.attach(onPathChange)
                    return networkPath
                }
            ),
            profileRepository: profileRepository,
            settingsRepository: settingsRepository,
            credentialHelper: credentialHelper,
            credentialStore: credentialStore,
            trustedHostRoot: trustedHostRoot
        )
    }

    /// A core that answers the link's hello, subscription and first read of the layout with `layout`.
    private nonisolated static func herdrCore(layout: String, terminals: [String] = []) async throws -> FakeBridgeTransport {
        let transport = FakeBridgeTransport()
        let records = terminals.joined(separator: ",")
        await transport.serve(
            try CoreTest.hello()
                + CoreTest.reply(1, #"{"channel":3,"seq":5,"terminals":[\#(records)]}"#)
                + CoreTest.reply(2, #"{"value":\#(layout),"version":1}"#)
        )
        return transport
    }

    /// Serves core's answers to a connection's hello, its subscription and its first read of the layout, which has no
    /// spaces: the link lists once it reads them.
    private nonisolated static func serveListing(_ transport: FakeBridgeTransport) async throws {
        await transport.serve(try CoreTest.hello() + CoreTest.subscribed([]) + CoreTest.reply(2, #"{"value":{"spaces":[]},"version":1}"#))
    }

    /// A core link whose bridge ends with `failure`, as `connect` failing on the server ends it.
    private nonisolated static func failingHerdrCore(_ failure: HerdrBridgeError) async -> FakeBridgeTransport {
        let transport = FakeBridgeTransport()
        await transport.finishServing(throwing: failure)
        return transport
    }

    private func running(_ names: [String]) -> [DiscoveredSession] {
        names.map { DiscoveredSession(name: $0, isRunning: true) }
    }

    /// What tmux's discovery finds in these tests: tmux at `tmuxPath`, with these sessions.
    private func tmuxListing(_ names: [String]) -> SessionListing {
        SessionListing(executablePath: Self.tmuxPath, sessions: running(names))
    }

    /// Where the harness's discovery finds tmux and Herdr.
    private nonisolated static let tmuxPath = "/usr/bin/tmux"
    private nonisolated static let herdrPath = "/usr/local/bin/herdr"

    /// `TmuxScreenModel` starts connecting in `init`.
    private func waitForConnecting(
        _ model: TmuxScreenModel,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let didConnect = await waitUntil(timeout: 5) {
            switch model.session?.state {
            case .attaching, .syncing, .ready: return true
            default: return false
            }
        }
        XCTAssertTrue(didConnect, file: file, line: line)
    }

    /// stop() is async (surface -> link -> controller teardown); the
    /// session is nilled when it completes.
    private func waitForStopped(
        _ model: TmuxScreenModel,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let didStop = await waitUntil(timeout: 5) {
            model.session == nil
        }
        XCTAssertTrue(didStop, file: file, line: line)
    }

    private func descendants<View: UIView>(
        of view: UIView,
        matching _: View.Type
    ) -> [View] {
        var matches: [View] = []
        if let match = view as? View {
            matches.append(match)
        }
        for subview in view.subviews {
            matches.append(contentsOf: descendants(
                of: subview,
                matching: View.self
            ))
        }
        return matches
    }

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    private func saveTrustedHostIdentity(_ identity: TrustedHostIdentity, root: URL) throws {
        try saveTrustedHostIdentities([identity], root: root)
    }

    private func saveTrustedHostIdentities(
        _ identities: [TrustedHostIdentity],
        root: URL
    ) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(identities)
        try data.write(to: root.appendingPathComponent("trusted-hosts.json"), options: .atomic)
    }

    private func loadTrustedHostIdentities(root: URL) throws -> [TrustedHostIdentity] {
        let data = try Data(contentsOf: root.appendingPathComponent("trusted-hosts.json"))
        return try JSONDecoder().decode([TrustedHostIdentity].self, from: data)
    }

    private func makePublicKeyInstallDraft() -> TmuxConnectionDraft {
        let generatedKey = SSHPrivateKeyInspector.generateEd25519()
        var draft = TmuxConnectionDraft(
            serverID: UUID(uuidString: "1B42C2B6-BE4B-4FA6-A637-641071273214")!
        )
        draft.host = "server.example.test"
        draft.port = "22"
        draft.username = "remux"
        draft.privateKeyPEM = generatedKey.privateKeyPEM
        return draft
    }

    private func assertPublicKeyInstallTargetError(
        _ expected: SSHPublicKeyInstallDraftError,
        model: RemuxRootModel,
        mutation: (inout TmuxConnectionDraft) -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        var draft = makePublicKeyInstallDraft()
        mutation(&draft)

        XCTAssertThrowsError(try model.publicKeyInstallTarget(for: draft), file: file, line: line) {
            XCTAssertEqual($0 as? SSHPublicKeyInstallDraftError, expected, file: file, line: line)
        }
    }

    private func setupDraft(from model: RemuxRootModel) throws -> TmuxConnectionDraft {
        guard let setup = model.connectionSetup else {
            throw RootModelSetupTestError.expectedSetup
        }
        return setup.draft
    }

    private func makeHostKeyChallenge(
        serverID: SavedServer.ID,
        host: String
    ) -> SSHHostKeyTrustChallenge {
        SSHHostKeyTrustChallenge(
            kind: .unknown,
            serverID: serverID,
            host: host,
            trustedKeyType: nil,
            trustedOpenSSHPublicKey: nil,
            receivedKeyType: "ssh-ed25519",
            receivedOpenSSHPublicKey: "ssh-ed25519 c2V0dXAtaG9zdC1rZXk="
        )
    }

    private func makeChangedHostKeyChallenge(
        serverID: SavedServer.ID,
        host: String,
        trustedIdentity: TrustedHostIdentity,
        receivedOpenSSHPublicKey: String
    ) -> SSHHostKeyTrustChallenge {
        SSHHostKeyTrustChallenge(
            kind: .changed,
            serverID: serverID,
            host: host,
            trustedKeyType: trustedIdentity.keyType,
            trustedOpenSSHPublicKey: trustedIdentity.openSSHPublicKey,
            receivedKeyType: "ssh-ed25519",
            receivedOpenSSHPublicKey: receivedOpenSSHPublicKey
        )
    }

    private func makePublicKeyInstaller(
        recorder: RootModelPublicKeyInstallerRecorder
    ) -> SSHPublicKeyInstaller {
        SSHPublicKeyInstaller(
            installationCommand: "fixture installation command",
            commandRunner: { target, credential, command, stdin in
                try await recorder.run(
                    target: target,
                    credential: credential,
                    command: command,
                    stdin: stdin
                )
            }
        )
    }

    // MARK: - Herdr sessions

    /// A Herdr session opens its bridge through the app's dependencies and gets no tmux transport.
    /// The root shows it while it's the selected session: Home hides it, coming back shows it again,
    /// and disconnecting closes its bridge.
    func testHerdrSessionOpensItsBridgeAndIsShownWhileSelected() async throws {
        let pair = makePasswordBackedServer()
        let workspace = SavedWorkspace(serverID: pair.server.id, backend: .herdr, sessionName: "agents")
        let opener = RecordingHerdrBridgeOpener()
        let transportFactory = RecordingRootTransportFactory()
        let harness = makeHarness(
            servers: [pair.server],
            workspaces: [workspace],
            identities: [pair.identity],
            transportFactory: { target, trustedHostStore, _ in
                transportFactory.makeTransport(target: target, trustedHostStore: trustedHostStore)
            },
            herdrBridgeOpener: { target, _, _, _ in await opener.open(target) }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()
        await harness.model.connect(to: workspace.id)

        let session = try XCTUnwrap(harness.model.activeSessions.first)
        guard case .herdr(let model) = harness.model.terminalRuntime(for: session) else {
            return XCTFail("expected a Herdr runtime")
        }
        let bridge = try await opener.bridge(0)
        let openedLocators = await opener.targets.map(\.locator)
        XCTAssertEqual(openedLocators, [SessionLocator(backend: .herdr, name: "agents")])
        XCTAssertTrue(transportFactory.targets.isEmpty, "\(transportFactory.targets)")

        model.terminalScreenAdapter.prepareInitialViewport(size: CGSize(width: 390, height: 844), scale: 3)
        await bridge.serve(try HerdrServerScript.welcome() + HerdrServerScript.snapshot(revision: 1))
        var index = 0
        let shown = try await nextSurfaceSet(bridge, from: &index)
        XCTAssertTrue(shown)

        await harness.model.showLibrary()
        let hiddenAtHome = try await nextSurfaceSet(bridge, from: &index)
        XCTAssertFalse(hiddenAtHome)

        harness.model.showActiveSession(workspace.id)
        let shownAgain = try await nextSurfaceSet(bridge, from: &index)
        XCTAssertTrue(shownAgain)

        harness.model.disconnectActiveSession(workspace.id)
        let closed = await eventually { await bridge.isClosed }
        XCTAssertTrue(closed)
    }

    /// A reconnect keeps a Herdr session's model and instance, so its panes keep the last frame, and
    /// the model opens a new bridge in place of the old one.
    func testHerdrReconnectKeepsTheModelAndOpensANewBridge() async throws {
        let pair = makePasswordBackedServer()
        let workspace = SavedWorkspace(serverID: pair.server.id, backend: .herdr, sessionName: "agents")
        let opener = RecordingHerdrBridgeOpener()
        let harness = makeHarness(
            servers: [pair.server],
            workspaces: [workspace],
            identities: [pair.identity],
            herdrBridgeOpener: { target, _, _, _ in await opener.open(target) }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()
        await harness.model.connect(to: workspace.id)
        let session = try XCTUnwrap(harness.model.activeSessions.first)
        guard case .herdr(let model) = harness.model.terminalRuntime(for: session) else {
            return XCTFail("expected a Herdr runtime")
        }
        let first = try await opener.bridge(0)

        harness.model.reconnectActiveSession(workspace.id, source: .manualButton)

        _ = try await opener.bridge(1)
        let reconnected = try XCTUnwrap(harness.model.activeSessions.first)
        XCTAssertEqual(reconnected.instanceID, session.instanceID)
        guard case .herdr(let reconnectedModel) = harness.model.terminalRuntime(for: reconnected) else {
            return XCTFail("expected a Herdr runtime")
        }
        XCTAssertTrue(reconnectedModel === model)
        let firstClosed = await eventually { await first.isClosed }
        XCTAssertTrue(firstClosed)
    }

    /// A Herdr session reconnects by itself, on Herdr's schedule, so the root doesn't reconnect it too
    /// when it reports a lost connection.
    func testTheRootLeavesAHerdrSessionsReconnectsToIt() async throws {
        let pair = makePasswordBackedServer()
        let workspace = SavedWorkspace(serverID: pair.server.id, backend: .herdr, sessionName: "agents")
        let opener = RecordingHerdrBridgeOpener()
        let harness = makeHarness(
            servers: [pair.server],
            workspaces: [workspace],
            identities: [pair.identity],
            herdrBridgeOpener: { target, _, _, _ in await opener.open(target) }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()
        await harness.model.connect(to: workspace.id)
        let session = try XCTUnwrap(harness.model.activeSessions.first)
        _ = try await opener.bridge(0)

        let reason = TerminalDisconnectReason(kind: .transportIO, message: "The connection to Herdr closed.")
        let outcome = harness.model.handleTerminalRuntimeStateUpdate(
            TerminalRuntimeStateUpdate(
                workspaceID: workspace.id,
                instanceID: session.instanceID,
                state: .disconnected(reason),
                source: .runtime
            )
        )

        XCTAssertEqual(outcome, .applied(.disconnected(reason)))
        XCTAssertEqual(harness.model.activeSessions.first?.instanceID, session.instanceID)
        try await Task.sleep(for: .milliseconds(200))
        let opened = await opener.targets.count
        XCTAssertEqual(opened, 1)
    }

    /// A Herdr model made before its server was edited isn't reconnected in place: the reconnect
    /// replaces it, as for tmux, and the new bridge opens with the edited profile.
    func testHerdrReconnectAfterAServerEditReplacesTheModel() async throws {
        let pair = makePasswordBackedServer()
        let workspace = SavedWorkspace(serverID: pair.server.id, backend: .herdr, sessionName: "agents")
        let opener = RecordingHerdrBridgeOpener()
        let harness = makeHarness(
            servers: [pair.server],
            workspaces: [workspace],
            identities: [pair.identity],
            herdrBridgeOpener: { target, _, _, _ in await opener.open(target) }
        )
        try await harness.credentialStore.saveCredential(
            .password("demo-password"),
            identityID: pair.identity.id
        )
        await harness.model.load()
        await harness.model.connect(to: workspace.id)
        let session = try XCTUnwrap(harness.model.activeSessions.first)
        guard case .herdr(let model) = harness.model.terminalRuntime(for: session) else {
            return XCTFail("expected a Herdr runtime")
        }
        _ = try await opener.bridge(0)

        await harness.model.beginEditServer(serverID: pair.server.id)
        harness.model.updateDraft { draft in
            draft.host = "updated.example.com"
        }
        await harness.model.saveAndConnect()
        harness.model.reconnectActiveSession(workspace.id, source: .manualButton)

        _ = try await opener.bridge(1)
        let reconnected = try XCTUnwrap(harness.model.activeSessions.first)
        XCTAssertNotEqual(reconnected.instanceID, session.instanceID)
        guard case .herdr(let replacement) = harness.model.terminalRuntime(for: reconnected) else {
            return XCTFail("expected a Herdr runtime")
        }
        XCTAssertFalse(replacement === model)
        let hosts = await opener.targets.map(\.server.host)
        XCTAssertEqual(hosts, ["build.example.test", "updated.example.com"])
    }

    /// A Herdr session stays attached through an edit of its server, and reconnects by itself when the
    /// connection drops. That reconnect goes to the server as it's saved now: the root replaces the model,
    /// and the session stays behind Home. The replacement connects at the viewport the model had, without
    /// waiting for its screen to report one.
    func testAHerdrSessionsOwnReconnectAfterAServerEditOpensTheEditedServer() async throws {
        let opened = try await herdrSessionThatHasConnected()
        let harness = opened.harness
        await harness.model.showLibrary()

        await harness.model.beginEditServer(serverID: opened.session.target.server.id)
        harness.model.updateDraft { $0.host = "updated.example.com" }
        await harness.model.saveAndConnect()
        XCTAssertEqual(harness.model.activeSessions.first?.instanceID, opened.session.instanceID)
        XCTAssertTrue(opened.model.isConnectionOpen)

        await opened.bridge.finishServing()

        let bridge = try await opened.opener.bridge(1)
        let hosts = await opened.opener.targets.map(\.server.host)
        XCTAssertEqual(hosts, ["build.example.test", "updated.example.com"])
        let reconnected = try XCTUnwrap(harness.model.activeSessions.first)
        XCTAssertNotEqual(reconnected.instanceID, opened.session.instanceID)
        guard case .herdr(let replacement) = harness.model.terminalRuntime(for: reconnected) else {
            return XCTFail("expected a Herdr runtime")
        }
        XCTAssertFalse(replacement === opened.model)
        XCTAssertEqual(harness.model.state, .library)

        await bridge.serve(try HerdrServerScript.welcome() + HerdrServerScript.snapshot(revision: 1))
        let ready = await waitUntil(timeout: 3) { replacement.isConnectionReady }
        XCTAssertTrue(ready, "the replacement didn't connect")
    }

    /// The model that replaces a Herdr session's at its own reconnect after a server edit keeps retrying:
    /// an opening that can't reach the edited server is tried again until one connects.
    func testAHerdrSessionsOwnReconnectAfterAServerEditKeepsRetryingOnTheEditedServer() async throws {
        let opened = try await herdrSessionThatHasConnected()
        let harness = opened.harness
        await harness.model.showLibrary()
        await harness.model.beginEditServer(serverID: opened.session.target.server.id)
        harness.model.updateDraft { $0.host = "updated.example.com" }
        await harness.model.saveAndConnect()

        await opened.opener.failOpenings(with: ChannelError.connectTimeout(.seconds(10)))
        await opened.bridge.finishServing()
        let failed = await eventually { await opened.opener.targets.count == 2 }
        XCTAssertTrue(failed)
        await opened.opener.failOpenings(with: nil)

        let bridge = try await opened.opener.bridge(1)
        let hosts = await opened.opener.targets.map(\.server.host)
        XCTAssertEqual(hosts, ["build.example.test", "updated.example.com", "updated.example.com"])
        let reconnected = try XCTUnwrap(harness.model.activeSessions.first)
        guard case .herdr(let replacement) = harness.model.terminalRuntime(for: reconnected) else {
            return XCTFail("expected a Herdr runtime")
        }
        await bridge.serve(try HerdrServerScript.welcome() + HerdrServerScript.snapshot(revision: 1))
        let ready = await waitUntil(timeout: 3) { replacement.isConnectionReady }
        XCTAssertTrue(ready, "the replacement didn't connect")
    }

    /// A sign-in the edited server turns down at a Herdr session's own reconnect is reported for the user
    /// to act on, not retried.
    func testAHerdrSessionsOwnReconnectAfterAServerEditReportsASignInTheServerTurnsDown() async throws {
        let opened = try await herdrSessionThatHasConnected()
        let harness = opened.harness
        await harness.model.beginEditServer(serverID: opened.session.target.server.id)
        harness.model.updateDraft { $0.password = "mistyped-password" }
        await harness.model.saveAndConnect()

        await opened.opener.failOpenings(with: SSHClientError.allAuthenticationOptionsFailed)
        await opened.bridge.finishServing()

        let reported = await waitUntil(timeout: 2) {
            harness.model.activeSessions.first?.runtimeState.disconnectedReason?.kind == .authentication
        }
        XCTAssertTrue(reported)
        try await Task.sleep(for: .milliseconds(800))
        let credentials = await opened.opener.targets.map(\.sshAuth.credential)
        XCTAssertEqual(credentials, [.password("demo-password"), .password("mistyped-password")])
    }

    /// A Herdr model between its own retries is replaced when the server edit is saved, and the
    /// replacement keeps retrying: an opening that can't reach the edited server is tried again.
    func testAHerdrSessionEditedBetweenItsOwnRetriesKeepsRetryingOnTheEditedServer() async throws {
        let opened = try await herdrSessionThatHasConnected()
        let harness = opened.harness
        await harness.model.showLibrary()
        await opened.opener.failOpenings(with: ChannelError.connectTimeout(.seconds(10)))
        await opened.bridge.finishServing()
        let retried = await eventually { await opened.opener.targets.count == 2 }
        XCTAssertTrue(retried)
        let waiting = await waitUntil { opened.model.isDisconnected }
        XCTAssertTrue(waiting)

        await harness.model.beginEditServer(serverID: opened.session.target.server.id)
        harness.model.updateDraft { $0.host = "updated.example.com" }
        await harness.model.saveAndConnect()
        let failed = await eventually { await opened.opener.targets.count == 3 }
        XCTAssertTrue(failed)
        await opened.opener.failOpenings(with: nil)

        let bridge = try await opened.opener.bridge(1)
        let hosts = await opened.opener.targets.map(\.server.host)
        XCTAssertEqual(
            hosts,
            ["build.example.test", "build.example.test", "updated.example.com", "updated.example.com"]
        )
        let reconnected = try XCTUnwrap(harness.model.activeSessions.first)
        guard case .herdr(let replacement) = harness.model.terminalRuntime(for: reconnected) else {
            return XCTFail("expected a Herdr runtime")
        }
        XCTAssertFalse(replacement === opened.model)
        await bridge.serve(try HerdrServerScript.welcome() + HerdrServerScript.snapshot(revision: 1))
        let ready = await waitUntil(timeout: 3) { replacement.isConnectionReady }
        XCTAssertTrue(ready, "the replacement didn't connect")
    }

    /// A Herdr model that had given up is replaced when the server edit is saved, and the replacement
    /// reports why its opening failed instead of retrying.
    func testAHerdrSessionEditedAfterItGaveUpDoesNotRetryOnTheEditedServer() async throws {
        let opened = try await herdrSessionThatHasConnected()
        let harness = opened.harness
        await opened.opener.failOpenings(with: SSHClientError.allAuthenticationOptionsFailed)
        await opened.bridge.finishServing()
        let gaveUp = await waitUntil(timeout: 2) {
            harness.model.activeSessions.first?.runtimeState.disconnectedReason?.kind == .authentication
        }
        XCTAssertTrue(gaveUp)

        await opened.opener.failOpenings(with: ChannelError.connectTimeout(.seconds(10)))
        await harness.model.beginEditServer(serverID: opened.session.target.server.id)
        harness.model.updateDraft { $0.host = "updated.example.com" }
        await harness.model.saveAndConnect()
        let failed = await eventually { await opened.opener.targets.count == 3 }
        XCTAssertTrue(failed)

        try await Task.sleep(for: .milliseconds(800))
        let hosts = await opened.opener.targets.map(\.server.host)
        XCTAssertEqual(hosts, ["build.example.test", "build.example.test", "updated.example.com"])
    }

    /// A Herdr model whose session the user has closed doesn't reconnect by itself, even when the app
    /// comes back before its stop has run.
    func testAHerdrModelTheRootHasLetGoDoesNotReconnectByItself() async throws {
        let opened = try await herdrSessionThatHasConnected()
        let harness = opened.harness
        harness.model.handleAppLifecyclePhase(.background)
        await opened.bridge.finishServing()
        let dropped = await waitUntil { opened.model.isDisconnected }
        XCTAssertTrue(dropped)

        harness.model.disconnectActiveSession(opened.session.id)
        opened.model.handleAppLifecyclePhase(.active)

        XCTAssertTrue(opened.model.isDisconnected)
    }

    /// A server edit saved while a Herdr session's reconnect is already opening leaves that opening alone;
    /// the session's next attempt goes to the edited server.
    func testAHerdrSessionAlreadyReconnectingTakesAServerEditOnItsNextAttempt() async throws {
        let opened = try await herdrSessionThatHasConnected()
        let harness = opened.harness
        await opened.bridge.finishServing()
        let underWay = try await opened.opener.bridge(1)

        await harness.model.beginEditServer(serverID: opened.session.target.server.id)
        harness.model.updateDraft { $0.host = "updated.example.com" }
        await harness.model.saveAndConnect()
        XCTAssertEqual(harness.model.activeSessions.first?.instanceID, opened.session.instanceID)

        await underWay.finishServing()

        _ = try await opened.opener.bridge(2)
        let hosts = await opened.opener.targets.map(\.server.host)
        XCTAssertEqual(hosts, ["build.example.test", "build.example.test", "updated.example.com"])
        XCTAssertNotEqual(harness.model.activeSessions.first?.instanceID, opened.session.instanceID)
        XCTAssertEqual(harness.model.state, .terminal(opened.session.id))
    }

    /// A Herdr connection lost in the background is opened again when the app comes back, and after a
    /// server edit that reconnect goes to the edited server.
    func testAHerdrSessionReconnectingOnReturnFromTheBackgroundAfterAServerEditOpensTheEditedServer() async throws {
        let opened = try await herdrSessionThatHasConnected()
        let harness = opened.harness
        await harness.model.beginEditServer(serverID: opened.session.target.server.id)
        harness.model.updateDraft { $0.host = "updated.example.com" }
        await harness.model.saveAndConnect()

        harness.model.handleAppLifecyclePhase(.background)
        await opened.bridge.finishServing()
        let dropped = await waitUntil { !opened.model.isConnectionOpen }
        XCTAssertTrue(dropped)
        let openedInTheBackground = await opened.opener.targets.count
        XCTAssertEqual(openedInTheBackground, 1)
        harness.model.handleAppLifecyclePhase(.active)

        _ = try await opened.opener.bridge(1)
        let hosts = await opened.opener.targets.map(\.server.host)
        XCTAssertEqual(hosts, ["build.example.test", "updated.example.com"])
        XCTAssertNotEqual(harness.model.activeSessions.first?.instanceID, opened.session.instanceID)
    }

    /// After only the server's password is edited, a Herdr session's own reconnect signs in with the new
    /// password.
    func testAHerdrSessionsOwnReconnectAfterItsPasswordIsEditedSignsInWithTheNewOne() async throws {
        let opened = try await herdrSessionThatHasConnected()
        let harness = opened.harness
        await harness.model.beginEditServer(serverID: opened.session.target.server.id)
        harness.model.updateDraft { $0.password = "updated-demo-password" }
        await harness.model.saveAndConnect()
        XCTAssertEqual(harness.model.activeSessions.first?.instanceID, opened.session.instanceID)

        await opened.bridge.finishServing()

        _ = try await opened.opener.bridge(1)
        let credentials = await opened.opener.targets.map(\.sshAuth.credential)
        XCTAssertEqual(credentials, [.password("demo-password"), .password("updated-demo-password")])
    }

    /// After the session's name is edited, a Herdr session's own reconnect opens the Herdr session under
    /// the new name.
    func testAHerdrSessionsOwnReconnectAfterItsSessionNameIsEditedOpensTheNamedSession() async throws {
        let opened = try await herdrSessionThatHasConnected()
        let harness = opened.harness

        await harness.model.beginEditWorkspace(
            serverID: opened.session.target.server.id,
            workspaceID: opened.session.id
        )
        harness.model.updateDraft { $0.sessionName = "review" }
        await harness.model.saveAndConnect()
        XCTAssertEqual(harness.model.activeSessions.first?.instanceID, opened.session.instanceID)

        await opened.bridge.finishServing()

        _ = try await opened.opener.bridge(1)
        let locators = await opened.opener.targets.map(\.locator)
        XCTAssertEqual(locators, [
            SessionLocator(backend: .herdr, name: "agents"),
            SessionLocator(backend: .herdr, name: "review"),
        ])
        XCTAssertNotEqual(harness.model.activeSessions.first?.instanceID, opened.session.instanceID)
    }

    /// Renaming a server while its Herdr session is connected keeps the session's model: after a drop,
    /// the same model opens the next bridge.
    func testAHerdrSessionsOwnReconnectAfterItsServerIsRenamedKeepsTheModel() async throws {
        let opened = try await herdrSessionThatHasConnected()
        let harness = opened.harness

        await harness.model.beginEditServer(serverID: opened.session.target.server.id)
        harness.model.updateDraft { $0.displayName = "Renamed Host" }
        await harness.model.saveAndConnect()
        XCTAssertEqual(harness.model.activeSessions.first?.target.server.displayName, "Renamed Host")

        await opened.bridge.finishServing()

        _ = try await opened.opener.bridge(1)
        let reconnected = try XCTUnwrap(harness.model.activeSessions.first)
        XCTAssertEqual(reconnected.instanceID, opened.session.instanceID)
        guard case .herdr(let model) = harness.model.terminalRuntime(for: reconnected) else {
            return XCTFail("expected a Herdr runtime")
        }
        XCTAssertTrue(model === opened.model)
        let hosts = await opened.opener.targets.map(\.server.host)
        XCTAssertEqual(hosts, ["build.example.test", "build.example.test"])
    }

    /// An agent waiting in another tab of a Herdr session behind Home shows as a banner naming the
    /// session; tapping it opens the session and asks Herdr to focus the agent's pane right after the
    /// show, which takes the phone to the pane's tab.
    func testTappingAHerdrNotificationOpensItsSessionAtItsPane() async throws {
        let (harness, workspace, bridge) = try await connectedHerdrSession(agentStatus: .blocked)
        await harness.model.showLibrary()
        XCTAssertEqual(harness.model.state, .library)

        await bridge.serve(HerdrServerScript.notification(
            .needsAttention,
            title: "claude needs attention",
            body: "w1 · 1 · build",
            agent: "claude",
            workspace: "w1",
            tab: "t2",
            pane: "w1:p3"
        ))
        let shown = await waitUntil(timeout: 3) { harness.model.herdrNotifications.banner != nil }
        XCTAssertTrue(shown, "no banner")
        let banner = try XCTUnwrap(harness.model.herdrNotifications.banner)
        XCTAssertEqual(banner.notification.title, "claude needs attention")
        XCTAssertEqual(banner.origin.sessionName, "agents")
        XCTAssertEqual(banner.origin.serverName, "Build Host")
        XCTAssertEqual(banner.origin.place, HerdrNotificationPlace(workspace: "remux", tab: "t2"))
        XCTAssertEqual(
            HerdrNotificationBannerContent(banner, fromShownSession: false).place,
            "Build Host · agents · remux › t2"
        )

        let beforeTap = await bridge.writtenCount
        harness.model.openHerdrNotification(banner)

        XCTAssertEqual(harness.model.state, .terminal(workspace.id))
        XCTAssertEqual(harness.model.terminalReveal?.session, workspace.id, "in front of what it showed over its terminal")
        XCTAssertNil(harness.model.herdrNotifications.banner)
        var writes: [ClientWrite] = []
        for position in beforeTap..<(beforeTap + 4) {
            writes.append(try ClientWrite.decode(try await bridge.written(position)))
        }
        let show = try XCTUnwrap(writes.firstIndex { if case .surfaceSet(_, true) = $0 { true } else { false } })
        let focus = try XCTUnwrap(writes.firstIndex { if case .paneFocus(_, "w1:p3") = $0 { true } else { false } })
        XCTAssertLessThan(show, focus)
    }

    /// New Workspace under a Herdr session that isn't on screen shows the session and makes the workspace as
    /// part of its show, beside the workspace this phone has there.
    func testNewWorkspaceUnderASessionNotOnScreenShowsItAndMakesTheWorkspace() async throws {
        let (harness, workspace, bridge) = try await connectedHerdrSession(agentStatus: .working)
        let listed = await waitUntil(timeout: 3) { harness.model.herdrPlaces(of: workspace.id)?.outline != nil }
        XCTAssertTrue(listed, "the session's workspaces weren't listed")
        await harness.model.showLibrary()
        // Leaving for Home hides the session; the New Workspace's writes follow the hide's.
        var beforeTap = 0
        while true {
            let write = try ClientWrite.decode(try await bridge.written(beforeTap))
            beforeTap += 1
            if case .surfaceSet(_, false) = write { break }
        }

        harness.model.createHerdrWorkspace(in: workspace.id)

        XCTAssertEqual(harness.model.state, .terminal(workspace.id))
        var writes: [ClientWrite] = []
        for position in beforeTap..<(beforeTap + 4) {
            writes.append(try ClientWrite.decode(try await bridge.written(position)))
        }
        let show = try XCTUnwrap(writes.firstIndex { if case .surfaceSet(_, true) = $0 { true } else { false } })
        let created = try XCTUnwrap(writes.firstIndex {
            if case .command(_, "workspace.create", ["source_workspace_id": "w1", "focus": "true"]) = $0 { true } else { false }
        })
        XCTAssertLessThan(show, created)
    }

    /// A workspace row offers its close and rename only for the session on screen, since Herdr refuses
    /// commands from a hidden session. Its close always asks first, saying what closes, and agreeing closes
    /// it with Herdr's client's `workspace.close`.
    func testAHerdrWorkspaceRowClosesOnlyInTheSessionOnScreen() async throws {
        let (harness, workspace, bridge) = try await connectedHerdrSession(agentStatus: .working)
        let listed = await waitUntil(timeout: 3) { harness.model.herdrPlaces(of: workspace.id)?.outline != nil }
        XCTAssertTrue(listed, "the session's workspaces weren't listed")

        let confirmation = try XCTUnwrap(harness.model.herdrWorkspaceCloseConfirmation("w1", in: workspace.id))
        XCTAssertEqual([confirmation.label, "\(confirmation.tabCount)", "\(confirmation.paneCount)"], ["remux", "2", "2"])
        XCTAssertEqual(harness.model.herdrWorkspaceRenameField("w1", in: workspace.id)?.name, "remux")
        let before = await bridge.writtenCount
        harness.model.closeHerdrWorkspace(confirmed: confirmation, in: workspace.id)
        var close: (method: String, params: [String: String])?
        for position in before..<(before + 6) {
            if case .command(_, let method, let params) = try ClientWrite.decode(try await bridge.written(position)) {
                close = (method, params)
                break
            }
        }
        XCTAssertEqual(close?.method, "workspace.close")
        XCTAssertEqual(close?.params, ["workspace_id": "w1", "close_group": "false"])

        await harness.model.showLibrary()
        XCTAssertNil(harness.model.herdrWorkspaceCloseConfirmation("w1", in: workspace.id))
        XCTAssertNil(harness.model.herdrWorkspaceRenameField("w1", in: workspace.id))
    }

    /// Sessions observes the actual adapter notice, rather than reading a copied error once on opening.
    func testWorkspaceCommandFailurePublishesThroughTheCurrentSessionsScreen() async throws {
        let (harness, workspace, _) = try await connectedHerdrSession(agentStatus: .idle)
        let screen = try XCTUnwrap(harness.model.herdrScreen(of: workspace.id))
        var published: [String] = []
        let watch = screen.objectWillChange.sink {
            if let message = screen.commandFailureEvent?.message { published.append(message) }
        }
        defer { watch.cancel() }

        harness.model.renameHerdrWorkspace("removed", to: "docs", bootID: "boot", in: workspace.id)

        XCTAssertEqual(published, ["Herdr: rename workspace failed"])
        XCTAssertEqual(screen.commandFailureEvent?.message, "Herdr: rename workspace failed")
        await harness.model.showLibrary()
        XCTAssertNil(harness.model.herdrScreen(of: workspace.id), "A hidden session cannot issue workspace commands.")
    }

    /// An open Herdr session's agents are listed, as the phone shows them, until the session closes; an
    /// agent's row opens the session and asks Herdr to focus the agent's pane right after the show, as a
    /// banner does.
    func testAnAgentsRowOpensItsSessionAtItsPane() async throws {
        let (harness, workspace, bridge) = try await connectedHerdrSession(agentStatus: .blocked)
        let listed = await waitUntil(timeout: 3) { harness.model.herdrAgents(of: workspace.id)?.agents.isEmpty == false }
        XCTAssertTrue(listed, "the session's agents weren't listed")
        let agents = try XCTUnwrap(harness.model.herdrAgents(of: workspace.id))
        XCTAssertEqual(agents.agents.map(\.paneID), ["w1:p3"])
        XCTAssertEqual(agents.status(ofTab: "t2"), .blocked)
        await harness.model.showLibrary()
        // Leaving for Home hides the session; the tap's writes follow the hide's.
        var beforeTap = 0
        while true {
            let write = try ClientWrite.decode(try await bridge.written(beforeTap))
            beforeTap += 1
            if case .surfaceSet(_, false) = write { break }
        }

        harness.model.openHerdrSession(workspace.id, atPane: "w1:p3", bootID: agents.bootID)

        XCTAssertEqual(harness.model.state, .terminal(workspace.id))
        var writes: [ClientWrite] = []
        for position in beforeTap..<(beforeTap + 4) {
            writes.append(try ClientWrite.decode(try await bridge.written(position)))
        }
        let show = try XCTUnwrap(writes.firstIndex { if case .surfaceSet(_, true) = $0 { true } else { false } })
        let focus = try XCTUnwrap(writes.firstIndex { if case .paneFocus(_, "w1:p3") = $0 { true } else { false } })
        XCTAssertLessThan(show, focus)

        harness.model.disconnectActiveSession(workspace.id)
        XCTAssertNil(harness.model.herdrAgents(of: workspace.id))
    }

    /// Nothing shows for the tab on screen; a session's banner goes when the session is closed.
    func testAHerdrBannerSkipsTheTabOnScreenAndGoesWithItsSession() async throws {
        let (harness, workspace, bridge) = try await connectedHerdrSession(agentStatus: .blocked, agentTab: "t1")
        await bridge.serve(HerdrServerScript.notification(
            .needsAttention,
            title: "claude needs attention",
            workspace: "w1",
            tab: "t1",
            pane: "w1:p3"
        ))
        try await Task.sleep(for: .milliseconds(1300))
        XCTAssertNil(harness.model.herdrNotifications.banner, "a banner showed for the tab on screen")

        await bridge.serve(HerdrServerScript.notification(.custom, title: "build passed"))
        let shown = await waitUntil(timeout: 2) { harness.model.herdrNotifications.banner != nil }
        XCTAssertTrue(shown, "no banner")
        harness.model.disconnectActiveSession(workspace.id)
        XCTAssertNil(harness.model.herdrNotifications.banner)
    }

    /// A bell in the Herdr session on screen vibrates at once, and an agent's banner for another tab
    /// when it shows, as its pairing with the bell decides.
    func testAHerdrBellAndAnAgentsBannerVibrate() async throws {
        let (harness, _, bridge) = try await connectedHerdrSession(agentStatus: .blocked)
        let recorder = VibrationRecorder()
        harness.model.herdrNotifications.vibrate = { recorder.alerts.append($0) }

        await bridge.serve(HerdrServerScript.bell() + HerdrServerScript.notification(
            .needsAttention,
            title: "claude needs attention",
            workspace: "w1",
            tab: "t2",
            pane: "w1:p3"
        ))
        let rang = await waitUntil(timeout: 5) { recorder.alerts.first == .bell }
        XCTAssertTrue(rang, "the bell didn't vibrate: \(recorder.alerts)")
        let shown = await waitUntil(timeout: 5) { harness.model.herdrNotifications.banner != nil }
        XCTAssertTrue(shown, "no banner")
        let banner = try XCTUnwrap(harness.model.herdrNotifications.banner)
        XCTAssertEqual(recorder.alerts, [.bell, try XCTUnwrap(banner.alert)])
    }

    /// The Haptics switches apply as loaded at launch and as soon as they change.
    func testHapticsFollowTheSettings() async throws {
        addTeardownBlock { @MainActor in Haptic.follow(.default) }
        var saved = TerminalSettings.default
        saved.vibratesForBellsAndAgents = false
        let harness = makeHarness(settings: saved)
        await harness.model.load()
        XCTAssertFalse(Haptic.rules.allows(.bellsAndAgents))
        XCTAssertTrue(Haptic.rules.allows(.keysAndButtons))

        await harness.model.updateTerminalSettings { settings in
            settings.vibratesForBellsAndAgents = true
            settings.vibratesForKeysAndButtons = false
        }
        XCTAssertTrue(Haptic.rules.allows(.bellsAndAgents))
        XCTAssertFalse(Haptic.rules.allows(.keysAndButtons))
    }

    @MainActor
    private final class VibrationRecorder {
        var alerts: [HapticAlert] = []
    }

    /// A Herdr session on screen that has shown its first snapshot, so its model reconnects by itself
    /// when the connection drops.
    private func herdrSessionThatHasConnected() async throws -> (
        harness: RemuxRootModelHarness,
        session: ActiveTerminalSession,
        model: HerdrScreenModel,
        opener: RecordingHerdrBridgeOpener,
        bridge: FakeBridgeTransport
    ) {
        let pair = makePasswordBackedServer()
        let workspace = SavedWorkspace(serverID: pair.server.id, backend: .herdr, sessionName: "agents")
        let opener = RecordingHerdrBridgeOpener()
        let harness = makeHarness(
            servers: [pair.server],
            workspaces: [workspace],
            identities: [pair.identity],
            herdrBridgeOpener: { target, _, _, _ in try await opener.openUnlessFailing(target) }
        )
        try await harness.credentialStore.saveCredential(.password("demo-password"), identityID: pair.identity.id)
        await harness.model.load()
        await harness.model.connect(to: workspace.id)
        addTeardownBlock { @MainActor in harness.model.disconnectActiveSession(workspace.id) }
        let session = try XCTUnwrap(harness.model.activeSessions.first)
        guard case .herdr(let model) = harness.model.terminalRuntime(for: session) else {
            XCTFail("expected a Herdr runtime")
            throw CancellationError()
        }
        model.terminalScreenAdapter.prepareInitialViewport(size: CGSize(width: 390, height: 844), scale: 3)
        let bridge = try await opener.bridge(0)
        await bridge.serve(try HerdrServerScript.welcome() + HerdrServerScript.snapshot(revision: 1))
        let connected = await waitUntil(timeout: 3) { model.notificationState != nil && model.isConnectionOpen }
        XCTAssertTrue(connected, "the session didn't connect")
        return (harness, session, model, opener, bridge)
    }

    /// A Herdr session shown and connected, its snapshot with tab `t1` in front, a second tab `t2`, and
    /// an agent in pane `w1:p3` of `agentTab`. It returns once the show is sent: Herdr rings only the
    /// session in front, so a bell comes after it.
    private func connectedHerdrSession(
        agentStatus: HerdrAgentStatus,
        agentTab: String = "t2"
    ) async throws -> (RemuxRootModelHarness, SavedWorkspace, FakeBridgeTransport) {
        let pair = makePasswordBackedServer()
        let workspace = SavedWorkspace(serverID: pair.server.id, backend: .herdr, sessionName: "agents")
        let opener = RecordingHerdrBridgeOpener()
        let harness = makeHarness(
            servers: [pair.server],
            workspaces: [workspace],
            identities: [pair.identity],
            herdrBridgeOpener: { target, _, _, _ in await opener.open(target) }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()
        await harness.model.connect(to: workspace.id)
        let session = try XCTUnwrap(harness.model.activeSessions.first)
        guard case .herdr(let model) = harness.model.terminalRuntime(for: session) else {
            XCTFail("expected a Herdr runtime")
            throw CancellationError()
        }
        addTeardownBlock { @MainActor in await model.stop() }
        model.terminalScreenAdapter.prepareInitialViewport(size: CGSize(width: 390, height: 844), scale: 3)
        let bridge = try await opener.bridge(0)
        await bridge.serve(try HerdrServerScript.welcome() + HerdrServerScript.snapshot(
            revision: 1,
            workspaceLabel: "remux",
            otherTabs: ["t2"],
            panes: [HerdrServerScript.snapshotPane("w1:p1"), HerdrServerScript.snapshotPane("w1:p3", tab: agentTab)],
            agents: [HerdrServerScript.snapshotAgent("w1:p3", tab: agentTab, status: agentStatus, stateChange: 2)]
        ))
        let connected = await waitUntil(timeout: 3) { model.notificationState != nil && model.isConnectionOpen }
        XCTAssertTrue(connected, "the session didn't connect")
        var position = 0
        while true {
            let write = try ClientWrite.decode(try await bridge.written(position))
            position += 1
            if case .surfaceSet(_, true) = write { break }
        }
        return (harness, workspace, bridge)
    }

    /// Opening a Herdr session leaves the server's tmux discovery running: only a connected tmux session
    /// starts discovery again, and the bridge shares the server's pooled SSH connection with it.
    func testOpeningAHerdrSessionLeavesTmuxDiscoveryRunning() async throws {
        let pair = makePasswordBackedServer()
        let workspace = SavedWorkspace(serverID: pair.server.id, backend: .herdr, sessionName: "agents")
        let discoverer = SuspendingTmuxSessionDiscoverer()
        let opener = RecordingHerdrBridgeOpener()
        let harness = makeHarness(
            servers: [pair.server],
            workspaces: [workspace],
            identities: [pair.identity],
            tmuxSessionDiscoverer: { target, _, _ in
                await discoverer.discover(target)
            },
            herdrBridgeOpener: { target, _, _, _ in await opener.open(target) }
        )
        try await harness.credentialHelper.savePassword("secret", for: pair.server.id)
        await harness.model.load()
        await discoverer.waitForCall()

        await harness.model.connect(to: workspace.id)

        XCTAssertEqual(harness.model.sessionDiscovery(for: pair.server.id).tmux.phase, .loading)
        await discoverer.resumeAll(with: ["main"])
        let discovered = await waitUntil {
            harness.model.sessionDiscovery(for: pair.server.id).tmux.sessionNames == ["main"]
        }
        XCTAssertTrue(discovered)
    }

    /// The library warms a Herdr workspace's SSH connection, which its bridge claims when it opens, and
    /// prepares no tmux transport for it.
    func testLibraryPrewarmWarmsAHerdrWorkspacesConnectionWithoutATmuxTransport() async throws {
        let now = Date()
        let herdrServer = SavedServer(displayName: "Agents Host", host: "agents.example.test", username: "builder")
        let tmuxServer = SavedServer(displayName: "Build Host", host: "build.example.test", username: "builder")
        let herdrWorkspace = SavedWorkspace(
            serverID: herdrServer.id,
            backend: .herdr,
            sessionName: "agents",
            lastOpenedAt: now
        )
        let tmuxWorkspace = SavedWorkspace(
            serverID: tmuxServer.id,
            sessionName: "base",
            lastOpenedAt: now.addingTimeInterval(-30)
        )
        let prewarmer = RecordingSSHConnectionPrewarmer()
        let transportFactory = RecordingRootTransportFactory()
        let harness = makeHarness(
            servers: [herdrServer, tmuxServer],
            workspaces: [herdrWorkspace, tmuxWorkspace],
            transportFactory: { target, trustedHostStore, _ in
                transportFactory.makeTransport(target: target, trustedHostStore: trustedHostStore)
            },
            sshConnectionPrewarmer: { target, _, _ in
                prewarmer.record(target)
            }
        )
        try await harness.credentialHelper.savePassword("agents-secret", for: herdrServer.id)
        try await harness.credentialHelper.savePassword("build-secret", for: tmuxServer.id)

        await harness.model.load()

        // The newest workspace is warmed first, so the tmux one is prepared after the Herdr one was
        // passed over.
        let didPrepare = await waitUntil { !transportFactory.preparedIDs.isEmpty }
        XCTAssertTrue(didPrepare)
        XCTAssertEqual(prewarmer.targets.map(\.workspace.id), [herdrWorkspace.id, tmuxWorkspace.id])
        XCTAssertEqual(transportFactory.targets.map(\.workspace.id), [tmuxWorkspace.id])
    }

    /// The next `surface.set` from `index` on; whether it shows the session.
    private func nextSurfaceSet(_ bridge: FakeBridgeTransport, from index: inout Int) async throws -> Bool {
        while true {
            let write = try ClientWrite.decode(try await bridge.written(index))
            index += 1
            if case .surfaceSet(_, let active) = write { return active }
        }
    }

    private func eventually(
        timeout: Duration = .seconds(2),
        _ condition: () async -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    private func waitUntil(
        timeout: TimeInterval = 1.0,
        condition: () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    private func makePasswordBackedServer(
        displayName: String = "Build Host",
        host: String = "build.example.test",
        username: String = "builder"
    ) -> (
        server: SavedServer,
        identity: SSHIdentity
    ) {
        let identity = SSHIdentity(
            name: displayName,
            authenticationKind: .password
        )
        let server = SavedServer(
            displayName: displayName,
            host: host,
            username: username,
            identityID: identity.id
        )

        return (server, identity)
    }
}

private struct RemuxRootModelHarness {
    let model: RemuxRootModel
    let profileRepository: TestConnectionProfileRepository
    let settingsRepository: any TerminalSettingsRepository
    let credentialHelper: TestServerCredentialStore
    let credentialStore: TestSSHCredentialStore
    let trustedHostRoot: URL
}

private enum RootModelSetupTestError: Error {
    case expectedSetup
}

private actor RecordingSSHAccessVerifier {
    private var results: [Result<Void, Error>]
    private var recordedTargets: [SessionTarget] = []

    init(results: [Result<Void, Error>]) {
        self.results = results
    }

    func verify(_ target: SessionTarget) throws {
        recordedTargets.append(target)
        try results.removeFirst().get()
    }

    func appendResults(_ newResults: [Result<Void, Error>]) {
        results.append(contentsOf: newResults)
    }

    func targets() -> [SessionTarget] {
        recordedTargets
    }
}

private actor RecordingTmuxSessionDiscoverer {
    private var results: [Result<[String], Error>]
    private var recordedTargets: [SessionTarget] = []

    init(results: [Result<[String], Error>]) {
        self.results = results
    }

    func discover(_ target: SessionTarget) throws -> [String] {
        recordedTargets.append(target)
        return try results.removeFirst().get()
    }

    func appendResults(_ newResults: [Result<[String], Error>]) {
        results.append(contentsOf: newResults)
    }

    func targets() -> [SessionTarget] {
        recordedTargets
    }
}

/// Hands the root a fake bridge for each Herdr session it opens.
private actor RecordingHerdrBridgeOpener {
    private(set) var targets: [SessionTarget] = []
    private var bridges: [FakeBridgeTransport] = []
    private var failure: Error?

    func open(_ target: SessionTarget) -> any HerdrBridgeTransport {
        targets.append(target)
        let bridge = FakeBridgeTransport()
        bridges.append(bridge)
        return bridge
    }

    /// Openings through `openUnlessFailing` fail with `error` from now on, until it's nil again.
    func failOpenings(with error: Error?) {
        failure = error
    }

    /// A failed opening counts in `targets` and opens no bridge.
    func openUnlessFailing(_ target: SessionTarget) throws -> any HerdrBridgeTransport {
        if let failure {
            targets.append(target)
            throw failure
        }
        return open(target)
    }

    /// The bridge opened `index`th, waiting up to two seconds for it.
    func bridge(_ index: Int) async throws -> FakeBridgeTransport {
        for _ in 0..<200 where bridges.count <= index {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard index < bridges.count else { throw CancellationError() }
        return bridges[index]
    }
}

private actor SuspendingTmuxSessionDiscoverer {
    private var continuations: [CheckedContinuation<[String], Never>] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func discover(_ target: SessionTarget) async -> [String] {
        _ = target
        let waiters = waiters
        self.waiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        return await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func waitForCall() async {
        guard continuations.isEmpty else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func resumeAll(with names: [String]) {
        let continuations = continuations
        self.continuations.removeAll()
        for continuation in continuations {
            continuation.resume(returning: names)
        }
    }
}

/// Holds the first discovery until released; later ones answer at once.
private actor FirstSuspendingTmuxSessionDiscoverer {
    private let laterNames: [String]
    private var calls = 0
    private var firstCall: CheckedContinuation<[String], Never>?
    private var firstCallWaiter: CheckedContinuation<Void, Never>?

    init(laterNames: [String]) {
        self.laterNames = laterNames
    }

    func discover(_ target: SessionTarget) async -> [String] {
        _ = target
        calls += 1
        guard calls == 1 else { return laterNames }
        firstCallWaiter?.resume()
        firstCallWaiter = nil
        return await withCheckedContinuation { continuation in
            firstCall = continuation
        }
    }

    func waitForFirstCall() async {
        guard calls == 0 else { return }
        await withCheckedContinuation { continuation in
            firstCallWaiter = continuation
        }
    }

    func resumeFirst(with names: [String]) {
        firstCall?.resume(returning: names)
        firstCall = nil
    }
}

private actor RootModelPublicKeyInstallerRecorder {
    private var results: [Result<RemuxSSHExecResult, Error>]
    private var targets: [SSHPublicKeyInstallTarget] = []
    private var credentials: [SSHCredential] = []

    init(results: [Result<RemuxSSHExecResult, Error>]) {
        self.results = results
    }

    func run(
        target: SSHPublicKeyInstallTarget,
        credential: SSHCredential,
        command: String,
        stdin: Data?
    ) throws -> RemuxSSHExecResult {
        _ = command
        _ = stdin
        targets.append(target)
        credentials.append(credential)
        return try results.removeFirst().get()
    }

    func recordedTargets() -> [SSHPublicKeyInstallTarget] {
        targets
    }

    func recordedCredentials() -> [SSHCredential] {
        credentials
    }
}

@MainActor
private func makeTestTerminalScreenModel(
    target: SessionTarget,
    sessionInstanceID: UUID,
    transportFactory: @escaping TmuxScreenModel.TransportFactory,
    onRuntimeStateChange: @escaping (TerminalRuntimeStateUpdate) -> Void,
    initialClientSize: TmuxSessionController.ClientSize?
) -> TmuxScreenModel {
    TmuxScreenModel(
        target: target,
        sessionInstanceID: sessionInstanceID,
        transportFactory: transportFactory,
        onRuntimeStateChange: onRuntimeStateChange,
        initialClientSize: initialClientSize ?? .rootModelTestViewport
    )
}

private extension TerminalRuntime {
    /// These tests' sessions are tmux sessions.
    var tmuxModel: TmuxScreenModel {
        guard case .tmux(let model) = self else { preconditionFailure("expected a tmux runtime") }
        return model
    }
}

@MainActor
private final class RecordingTerminalScreenModelFactory: @unchecked Sendable {
    private(set) var createdKeys: [TerminalRuntimeAttemptKey] = []
    private(set) var createdModels: [TerminalRuntimeAttemptKey: TmuxScreenModel] = [:]
    private(set) var createdTargets: [SessionTarget] = []
    private(set) var recordedUpdates: [TerminalRuntimeStateUpdate] = []

    var factory: RemuxRootModel.TerminalScreenModelFactory {
        { target, sessionInstanceID, transportFactory, onRuntimeStateChange, initialClientSize in
            self.makeModel(
                target: target,
                sessionInstanceID: sessionInstanceID,
                transportFactory: transportFactory,
                onRuntimeStateChange: onRuntimeStateChange,
                initialClientSize: initialClientSize
            )
        }
    }

    func clearRecordedUpdates() {
        recordedUpdates.removeAll()
    }

    func makeModel(
        target: SessionTarget,
        sessionInstanceID: UUID,
        transportFactory: @escaping TmuxScreenModel.TransportFactory,
        onRuntimeStateChange: @escaping (TerminalRuntimeStateUpdate) -> Void,
        initialClientSize: TmuxSessionController.ClientSize?
    ) -> TmuxScreenModel {
        let key = TerminalRuntimeAttemptKey(
            workspaceID: target.workspace.id,
            instanceID: sessionInstanceID
        )
        let model = TmuxScreenModel(
            target: target,
            sessionInstanceID: sessionInstanceID,
            transportFactory: transportFactory,
            onRuntimeStateChange: { update in
                self.recordedUpdates.append(update)
                onRuntimeStateChange(update)
            },
            initialClientSize: initialClientSize ?? .rootModelTestViewport
        )
        createdKeys.append(key)
        createdModels[key] = model
        createdTargets.append(target)
        return model
    }
}

private extension TmuxSessionController.ClientSize {
    static let rootModelTestViewport = Self(cols: 47, rows: 38)
}

private final class RecordingAttachmentTransferServiceFactory: @unchecked Sendable {
    private(set) var targets: [SessionTarget] = []

    var factory: @Sendable (SessionTarget, TrustedHostStore, RemuxSSHRootService) -> any GhosttyAttachmentTransferService {
        { target, _, _ in
            self.targets.append(target)
            return FailingGhosttyAttachmentTransferService()
        }
    }
}

private struct FailingGhosttyAttachmentTransferService: GhosttyAttachmentTransferService {
    func prepare() async {}

    func transfer(
        _ job: GhosttyAttachmentTransferJob,
        progress: @escaping GhosttyAttachmentTransferProgressHandler
    ) async throws -> GhosttyAttachmentTransferResult {
        _ = job
        _ = progress
        throw GhosttyAttachmentTransferError.noSources
    }
}

private enum RecordingRootTransportEvent: Equatable {
    case created(UUID)
    case prepared(UUID)
    case closed(UUID)
}

private final class SuspendingSSHConnectionPrewarmer: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedTargets: [SessionTarget] = []
    private var suspended: [(target: SessionTarget, continuation: CheckedContinuation<Void, Never>)] = []

    var targets: [SessionTarget] {
        lock.lock()
        defer { lock.unlock() }
        return recordedTargets
    }

    func recordAndSuspend(_ target: SessionTarget) async {
        await withCheckedContinuation { continuation in
            lock.lock()
            recordedTargets.append(target)
            suspended.append((target, continuation))
            lock.unlock()
        }
    }

    func resumeAll() {
        resume { _ in true }
    }

    /// Resumes the suspended prewarms whose target matches.
    func resume(where matches: (SessionTarget) -> Bool) {
        lock.lock()
        let resumed = suspended.filter { matches($0.target) }
        suspended.removeAll { matches($0.target) }
        lock.unlock()

        for entry in resumed {
            entry.continuation.resume()
        }
    }
}

private final class RecordingSSHConnectionPrewarmer: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedTargets: [SessionTarget] = []

    var targets: [SessionTarget] {
        lock.lock()
        defer { lock.unlock() }
        return recordedTargets
    }

    func record(_ target: SessionTarget) {
        lock.lock()
        recordedTargets.append(target)
        lock.unlock()
    }

    func reset() {
        lock.lock()
        recordedTargets.removeAll()
        lock.unlock()
    }
}

private final class RecordingRootTransportFactory: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedEvents: [RecordingRootTransportEvent] = []
    private var recordedTargets: [SessionTarget] = []

    var events: [RecordingRootTransportEvent] {
        lock.lock()
        defer { lock.unlock() }
        return recordedEvents
    }

    var createdIDs: [UUID] {
        events.compactMap { event in
            if case .created(let id) = event { return id }
            return nil
        }
    }

    /// Transports prepared at least once. The link re-prepares its
    /// claimed transport (contractually idempotent), so raw prepared
    /// EVENT counts over-count; identity is what the pool tests mean.
    var preparedIDs: Set<UUID> {
        Set(events.compactMap { event in
            if case .prepared(let id) = event { return id }
            return nil
        })
    }

    var targets: [SessionTarget] {
        lock.lock()
        defer { lock.unlock() }
        return recordedTargets
    }

    func makeTransport(
        target: SessionTarget,
        trustedHostStore: TrustedHostStore
    ) -> any TmuxControlTransport {
        _ = trustedHostStore
        let transport = RecordingRootTmuxControlTransport(factory: self)
        record(target: target)
        record(.created(transport.id))
        return transport
    }

    func record(target: SessionTarget) {
        lock.lock()
        recordedTargets.append(target)
        lock.unlock()
    }

    func record(_ event: RecordingRootTransportEvent) {
        lock.lock()
        recordedEvents.append(event)
        lock.unlock()
    }

    func reset() {
        lock.lock()
        recordedEvents.removeAll()
        recordedTargets.removeAll()
        lock.unlock()
    }
}

private actor RecordingRootTmuxControlTransport: TmuxControlTransport {
    nonisolated let id = UUID()
    nonisolated let receivedBytes: AsyncThrowingStream<Data, Error>

    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private let factory: RecordingRootTransportFactory

    init(factory: RecordingRootTransportFactory) {
        self.factory = factory

        var capturedContinuation: AsyncThrowingStream<Data, Error>.Continuation?
        receivedBytes = AsyncThrowingStream { continuation in
            capturedContinuation = continuation
        }
        continuation = capturedContinuation!
    }

    func prepare() async {
        factory.record(.prepared(id))
    }

    func start(initialViewport: TmuxControlViewport?) async throws {
        _ = initialViewport
    }

    func send(_ data: Data) async throws {
        if TmuxControlClientExit.isRequested(in: data) {
            continuation.finish()
        }
    }

    func close(disposition: TmuxControlTransportCloseDisposition) async {
        _ = disposition
        factory.record(.closed(id))
        continuation.finish()
    }
}

private actor TestConnectionProfileRepository: ConnectionProfileRepository {
    private var servers: [SavedServer]
    private var workspaces: [SavedWorkspace]
    private var identities: [SSHIdentity]
    private var saveServerError: Error?
    private var suspendedLoadError: Error?
    private var suspendedLoadContinuation: CheckedContinuation<Void, Never>?
    private var suspendedLoadWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        servers: [SavedServer] = [],
        workspaces: [SavedWorkspace] = [],
        identities: [SSHIdentity] = []
    ) {
        self.servers = servers
        self.workspaces = workspaces
        let existingIdentityIDs = Set(identities.map(\.id))
        self.identities = identities + servers.compactMap { server in
            guard !existingIdentityIDs.contains(server.identityID) else { return nil }
            return SSHIdentity(
                id: server.identityID,
                name: server.displayName,
                authenticationKind: .password
            )
        }
    }

    func loadSnapshot() async throws -> ConnectionLibrarySnapshot {
        if let suspendedLoadError {
            self.suspendedLoadError = nil
            let waiters = suspendedLoadWaiters
            suspendedLoadWaiters.removeAll()
            await withCheckedContinuation { continuation in
                suspendedLoadContinuation = continuation
                for waiter in waiters {
                    waiter.resume()
                }
            }
            throw suspendedLoadError
        }
        let serverIDs = Set(servers.map(\.id))
        return ConnectionLibrarySnapshot(
            servers: serverOrder.isEmpty ? servers.sorted {
                $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
            } : servers,
            workspaces: workspaces.filter { serverIDs.contains($0.serverID) },
            identities: identities.sorted {
                $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        ).orderingServers(by: serverOrder)
    }

    func loadProfile() async throws -> (SavedServer, SavedWorkspace)? {
        try await loadSnapshot().latestProfile
    }

    func saveServerOrder(_ ids: [SavedServer.ID]) async throws {
        try await beforeServerOrderSave?(ids)
        serverOrder = ids
        afterServerOrderSave?(ids)
    }

    private var serverOrder: [SavedServer.ID] = []
    private var beforeServerOrderSave: (@Sendable ([SavedServer.ID]) async throws -> Void)?
    private var afterServerOrderSave: (@Sendable ([SavedServer.ID]) -> Void)?

    func observeServerOrderSaves(
        before: @escaping @Sendable ([SavedServer.ID]) async throws -> Void,
        after: @escaping @Sendable ([SavedServer.ID]) -> Void
    ) {
        beforeServerOrderSave = before
        afterServerOrderSave = after
    }

    func saveServer(_ server: SavedServer) async throws {
        if let saveServerError {
            self.saveServerError = nil
            throw saveServerError
        }
        upsert(server, into: &servers)
    }

    func failNextSaveServer(with error: Error) {
        saveServerError = error
    }

    func suspendNextLoad(thenThrow error: Error) {
        suspendedLoadError = error
    }

    func waitForSuspendedLoad() async {
        guard suspendedLoadContinuation == nil else { return }
        await withCheckedContinuation { continuation in
            suspendedLoadWaiters.append(continuation)
        }
    }

    func resumeSuspendedLoad() {
        suspendedLoadContinuation?.resume()
        suspendedLoadContinuation = nil
    }

    func saveWorkspace(_ workspace: SavedWorkspace) async throws {
        guard servers.contains(where: { $0.id == workspace.serverID }) else {
            throw ConnectionProfileRepositoryError.missingServer(workspace.serverID)
        }

        upsert(workspace, into: &workspaces)
    }

    func saveSessionName(_ name: String, ofWorkspace id: SavedWorkspace.ID) async throws {
        guard let index = workspaces.firstIndex(where: { $0.id == id }) else { return }
        workspaces[index].sessionName = name
    }

    func saveIdentity(_ identity: SSHIdentity) async throws {
        upsert(identity, into: &identities)
    }

    func saveIdentityProfile(
        identity: SSHIdentity,
        server: SavedServer,
        workspace: SavedWorkspace
    ) async throws {
        upsert(identity, into: &identities)
        upsert(server, into: &servers)
        upsert(workspace, into: &workspaces)
    }

    func saveProfile(server: SavedServer, workspace: SavedWorkspace) async throws {
        upsert(server, into: &servers)
        upsert(workspace, into: &workspaces)
    }

    func deleteServer(id: SavedServer.ID) async throws {
        servers.removeAll { $0.id == id }
        workspaces.removeAll { $0.serverID == id }
    }

    func deleteWorkspace(id: SavedWorkspace.ID) async throws {
        workspaces.removeAll { $0.id == id }
    }

    func deleteIdentity(id: SSHIdentity.ID) async throws {
        identities.removeAll { $0.id == id }
    }

    private func upsert<Element: Identifiable>(_ element: Element, into elements: inout [Element]) where Element.ID: Equatable {
        if let index = elements.firstIndex(where: { $0.id == element.id }) {
            elements[index] = element
        } else {
            elements.append(element)
        }
    }
}

private actor TestTerminalSettingsRepository: TerminalSettingsRepository {
    private var settings: TerminalSettings

    init(settings: TerminalSettings = .default) {
        self.settings = settings
    }

    func loadSettings() async throws -> TerminalSettings {
        settings
    }

    func saveSettings(_ settings: TerminalSettings) async throws {
        self.settings = settings
    }
}

private actor FailingSaveTerminalSettingsRepository: TerminalSettingsRepository {
    enum Failure: Error {
        case saveFailed
    }

    private var settings = TerminalSettings.default

    func loadSettings() async throws -> TerminalSettings {
        settings
    }

    func saveSettings(_ settings: TerminalSettings) async throws {
        _ = settings
        throw Failure.saveFailed
    }
}

private actor TestServerCredentialStore {
    private let profileRepository: TestConnectionProfileRepository
    private let credentialStore: TestSSHCredentialStore

    init(
        profileRepository: TestConnectionProfileRepository,
        credentialStore: TestSSHCredentialStore
    ) {
        self.profileRepository = profileRepository
        self.credentialStore = credentialStore
    }

    func loadPassword(for serverID: SavedServer.ID) async throws -> String? {
        let snapshot = try await profileRepository.loadSnapshot()
        guard
            let server = snapshot.server(id: serverID),
            let identity = snapshot.identity(id: server.identityID),
            case .password(let password) = try await credentialStore.loadCredential(identityID: identity.id)
        else {
            return nil
        }
        return password
    }

    func savePassword(_ password: String, for serverID: SavedServer.ID) async throws {
        let snapshot = try await profileRepository.loadSnapshot()
        guard
            let server = snapshot.server(id: serverID),
            let identity = snapshot.identity(id: server.identityID)
        else {
            return
        }
        try await credentialStore.saveCredential(
            .password(password),
            identityID: identity.id
        )
    }

    func deletePassword(for serverID: SavedServer.ID) async throws {
        let snapshot = try await profileRepository.loadSnapshot()
        guard
            let server = snapshot.server(id: serverID),
            let identity = snapshot.identity(id: server.identityID)
        else {
            return
        }
        try await credentialStore.deleteCredential(identityID: identity.id)
    }
}

private actor TestSSHCredentialStore: SSHCredentialStore {
    private var credentials: [UUID: SSHCredential] = [:]
    private var loadFailure: (any Error)?
    private var shouldSuspendNextLoad = false
    private var suspendedLoadContinuation: CheckedContinuation<Void, Never>?
    private var suspendedLoadWaiters: [CheckedContinuation<Void, Never>] = []

    func loadCredential(identityID: UUID) async throws -> SSHCredential? {
        if shouldSuspendNextLoad {
            shouldSuspendNextLoad = false
            let waiters = suspendedLoadWaiters
            suspendedLoadWaiters.removeAll()
            await withCheckedContinuation { continuation in
                suspendedLoadContinuation = continuation
                for waiter in waiters {
                    waiter.resume()
                }
            }
        }
        if let loadFailure { throw loadFailure }
        return credentials[identityID]
    }

    func failLoads(with error: any Error) {
        loadFailure = error
    }

    func saveCredential(_ credential: SSHCredential, identityID: UUID) async throws {
        credentials[identityID] = credential
    }

    func deleteCredential(identityID: UUID) async throws {
        credentials.removeValue(forKey: identityID)
    }

    func credentialsSnapshot() -> [UUID: SSHCredential] {
        credentials
    }

    func suspendNextLoad() {
        shouldSuspendNextLoad = true
    }

    func waitForSuspendedLoad() async {
        guard suspendedLoadContinuation == nil else { return }
        await withCheckedContinuation { continuation in
            suspendedLoadWaiters.append(continuation)
        }
    }

    func resumeSuspendedLoad() {
        suspendedLoadContinuation?.resume()
        suspendedLoadContinuation = nil
    }
}

/// A network path the test controls: usable or not, and a usable change on demand.
final class TestNetworkPath: RemuxNetworkPathObserving, @unchecked Sendable {
    private let lock = NSLock()
    private var usable: Bool
    private var onPathChange: (@Sendable () -> Void)?

    init(isUsable: Bool = true) {
        usable = isUsable
    }

    var isUsable: Bool {
        lock.withLock { usable }
    }

    func attach(_ onPathChange: @escaping @Sendable () -> Void) {
        lock.withLock { self.onPathChange = onPathChange }
    }

    func becomeUsable() { setUsable(true) }

    func setUsable(_ value: Bool) {
        let onPathChange = lock.withLock { () -> (@Sendable () -> Void)? in
            usable = value
            return self.onPathChange
        }
        onPathChange?()
    }
}

/// The bridges a test's cores were reached on.
private actor HerdrCoreTransports {
    private var transports: [FakeBridgeTransport] = []

    func append(_ transport: FakeBridgeTransport) {
        transports.append(transport)
    }

    var count: Int { transports.count }

    var last: FakeBridgeTransport? { transports.last }

    /// Whether one was opened, and every one opened has closed.
    func allClosed() async -> Bool {
        for transport in transports where await !transport.isClosed {
            return false
        }
        return !transports.isEmpty
    }
}

/// The sessions a test's Delete asked a computer to end.
private final class SessionEndRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [SessionLocator] = []

    var sessions: [SessionLocator] {
        lock.withLock { recorded }
    }

    func record(_ session: SessionLocator) {
        lock.withLock { recorded.append(session) }
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false

    var value: Bool {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

extension SessionDiscoveryState {
    var sessionNames: [String] { sessions.map(\.name) }
}
