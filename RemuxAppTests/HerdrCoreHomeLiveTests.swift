import Darwin
import Foundation
import Synchronization
import XCTest
@testable import Remux

/// The live SSH host with a core on it, as Home lists it. `REMUX_LIVE_HERDR_CORE_HOME_CONFIG` names a JSON file with
/// these fields (pass it to `xcodebuild test` as `TEST_RUNNER_REMUX_LIVE_HERDR_CORE_HOME_CONFIG`); without it the tests
/// skip. Every command they run on the host goes through its SSH login, so the host decides which core they reach.
struct HerdrCoreHomeLiveConfiguration: Decodable {
    let host: String
    /// The host's SSH server, reached directly.
    let port: Int
    /// The same server behind a shaped link, whose traffic the link counts.
    let shapedPort: Int?
    /// The shaped link's control port: `reset` and `stats`.
    let linkControlPort: Int?
    let username: String
    let privateKeyPEM: String
    /// The host's key as an OpenSSH public key line, trusted for these tests only.
    let hostKey: String
    /// herdr-core as the app runs it.
    let program: String
    /// A path where nothing is, given as each saved server's tmux and Herdr, so only core answers.
    let missingPath: String
    /// A file on the host the program adds a line to for each run.
    let runLog: String
    /// What `pgrep -f` matches the program's `connect` processes by, and nothing else.
    let connectProcess: String
    /// Names the evidence of this run.
    let label: String?
    let firstListRuns: Int?
    let idleSeconds: Int?

    static func load() throws -> Self {
        guard let path = ProcessInfo.processInfo.environment["REMUX_LIVE_HERDR_CORE_HOME_CONFIG"], !path.isEmpty else {
            throw XCTSkip("Set REMUX_LIVE_HERDR_CORE_HOME_CONFIG to run the live Herdr core Home tests.")
        }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    }
}

/// The app's own model, dependencies and opener, with servers saved in a temporary folder, against a live core: a
/// refresh of several computers, users sharing one link, the link at rest, and the first list. Each test prints its
/// evidence as one `N2-EVIDENCE` JSON line.
@MainActor
final class HerdrCoreHomeLiveTests: XCTestCase {
    private var configuration: HerdrCoreHomeLiveConfiguration!
    private var controlHost: HerdrLiveConfiguration!
    private var temporaryRoots: [URL] = []
    private var rootServices: [RemuxSSHRootService] = []

    override func setUp() async throws {
        configuration = try HerdrCoreHomeLiveConfiguration.load()
        controlHost = HerdrLiveConfiguration(
            host: configuration.host,
            port: configuration.port,
            username: configuration.username,
            privateKeyPEM: configuration.privateKeyPEM,
            hostKey: configuration.hostKey,
            herdrBinaries: [:]
        )
    }

    override func tearDown() async throws {
        for service in rootServices { await service.closeAllConnectionsForTesting() }
        for root in temporaryRoots { try? FileManager.default.removeItem(at: root) }
    }

    // MARK: - Cases

    /// Home's launch refresh of three saved computers runs the program once for each, lists each, and leaves no link
    /// open: every bridge closed and no `connect` left on the host.
    func testARefreshOfThreeComputersLeavesNoLinkOpen() async throws {
        let home = try await makeHome(computers: 3, port: configuration.port, discoversTmuxAndHerdr: true)
        let runsBefore = try await runCount()
        let started = ContinuousClock.now
        // The launch's own refresh of every saved server, waited on without asking for another.
        await home.model.load()
        try await until("every computer checked") {
            home.servers.allSatisfy { !home.model.sessionDiscovery(for: $0.id).isLoading }
        }
        let listedAfter = ContinuousClock.now - started
        for server in home.servers {
            XCTAssertEqual(home.model.sessionDiscovery(for: server.id).herdrCore.phase, .loaded, server.displayName)
        }
        let allClosed = (try? await until("every bridge closed") {
            let counts = home.bridges.counts
            return counts.opened == 3 && counts.closed == 3
        }) != nil
        try await until("no connect left on the host") { try await self.connectCount() == 0 }
        let runs = try await runCount() - runsBefore
        XCTAssertEqual(runs, 3)
        let counts = home.bridges.counts
        XCTAssertTrue(allClosed, "bridges closing \(counts.closing), closed \(counts.closed), of \(counts.opened)")
        XCTAssertEqual(counts.opened, 3)
        XCTAssertEqual(counts.subscriptions, 3)
        evidence([
            "case": "refresh of three computers",
            "runs": runs,
            "bridges_opened": counts.opened,
            "bridges_closing": counts.closing,
            "bridges_closed": counts.closed,
            "subscriptions": counts.subscriptions,
            "connect_left": try await connectCount(),
            "all_listed_ms": listedAfter.milliseconds,
            "phases": home.servers.map { "\(home.model.sessionDiscovery(for: $0.id).herdrCore.phase)" },
            "listed": home.servers.map { server in
                home.model.sessionDiscovery(for: server.id).herdrCore.sessions.map(\.name)
            },
            "tmux": home.servers.map { "\(home.model.discoveryNotices(for: $0.id).backendProblems[.tmux].map { "\($0)" } ?? "none")" },
            "herdr": home.servers.map { "\(home.model.discoveryNotices(for: $0.id).backendProblems[.herdr].map { "\($0)" } ?? "none")" },
        ])
    }

    /// The server page and its Show All list hold the computer's link while Home's refresh lists through it: one
    /// run of the program and one subscription for all of them, and none left once all have let go.
    func testUsersOfOneComputerShareOneRunAndOneSubscription() async throws {
        let home = try await makeHome(computers: 1, port: configuration.port, discoversTmuxAndHerdr: true)
        let server = try XCTUnwrap(home.servers.first)
        let runsBefore = try await runCount()
        await home.model.load()
        let page = Task { await home.model.holdHerdrCore(on: server.id) }
        let showAll = Task { await home.model.holdHerdrCore(on: server.id) }
        await home.model.refreshSessionsAndWait(for: server.id)
        XCTAssertEqual(home.model.sessionDiscovery(for: server.id).herdrCore.phase, .loaded)
        // A refresh while they're shown lists through the same link.
        await home.model.refreshSessionsAndWait(for: server.id)
        try await Task.sleep(for: .milliseconds(500))
        let whileShown = (runs: try await runCount() - runsBefore, connects: try await connectCount(), counts: home.bridges.counts)
        XCTAssertEqual(whileShown.runs, 1)
        XCTAssertEqual(whileShown.connects, 1)
        XCTAssertEqual(whileShown.counts.opened, 1)
        XCTAssertEqual(whileShown.counts.subscriptions, 1)
        XCTAssertEqual(whileShown.counts.closed, 0)

        page.cancel()
        await page.value
        try await Task.sleep(for: .milliseconds(300))
        let afterOne = home.bridges.counts
        XCTAssertEqual(afterOne.closed, 0, "one user still holds it")
        showAll.cancel()
        await showAll.value
        try await until("the bridge closed") { home.bridges.counts.closed == 1 }
        try await until("no connect left on the host") { try await self.connectCount() == 0 }
        evidence([
            "case": "users of one computer",
            "users": "server page + Show All held, two refreshes",
            "runs": whileShown.runs,
            "connect_processes_while_shown": whileShown.connects,
            "bridges_opened": whileShown.counts.opened,
            "subscriptions": whileShown.counts.subscriptions,
            "closed_after_first_let_go": afterOne.closed,
            "closed_after_last_let_go": home.bridges.counts.closed,
            "connect_left": try await connectCount(),
            "listed": home.model.sessionDiscovery(for: server.id).herdrCore.sessions.map(\.name),
        ])
    }

    /// A computer's list on screen with nothing changing: what crosses the shaped link in `idleSeconds`.
    func testTheLinkAtRest() async throws {
        let port = try XCTUnwrap(configuration.shapedPort)
        let seconds = configuration.idleSeconds ?? 60
        let home = try await makeHome(computers: 1, port: port, discoversTmuxAndHerdr: false)
        let server = try XCTUnwrap(home.servers.first)
        await home.model.load()
        let page = Task { await home.model.holdHerdrCore(on: server.id) }
        await home.model.refreshSessionsAndWait(for: server.id)
        XCTAssertEqual(home.model.sessionDiscovery(for: server.id).herdrCore.phase, .loaded)
        try await Task.sleep(for: .seconds(3))
        _ = try linkControl("reset")
        let before = home.bridges.counts
        try await Task.sleep(for: .seconds(seconds))
        let link = try linkControl("stats")
        let after = home.bridges.counts
        XCTAssertEqual(after.opened, 1)
        page.cancel()
        await page.value
        evidence([
            "case": "link at rest",
            "label": configuration.label ?? "",
            "seconds": seconds,
            "link": try JSONSerialization.jsonObject(with: Data(link.utf8)),
            "bridge_bytes_read": after.bytesRead - before.bytesRead,
            "bridge_bytes_written": after.bytesWritten - before.bytesWritten,
            "bridges_opened": after.opened,
            "listed": home.model.sessionDiscovery(for: server.id).herdrCore.sessions.map(\.name),
        ])
    }

    /// Home's first list of a computer over a new SSH connection, through the shaped link: from load to listed, and
    /// what crossed the link, `firstListRuns` times. tmux and the Herdr TUI aren't asked, so only core's traffic and
    /// the SSH connection cross it.
    func testTheFirstList() async throws {
        let port = try XCTUnwrap(configuration.shapedPort)
        var samples: [[String: Any]] = []
        for _ in 0..<(configuration.firstListRuns ?? 3) {
            let home = try await makeHome(computers: 1, port: port, discoversTmuxAndHerdr: false)
            let server = try XCTUnwrap(home.servers.first)
            _ = try linkControl("reset")
            let started = ContinuousClock.now
            await home.model.load()
            await home.model.refreshSessionsAndWait(for: server.id)
            let listedAfter = ContinuousClock.now - started
            let link = try linkControl("stats")
            let discovery = home.model.sessionDiscovery(for: server.id).herdrCore
            XCTAssertEqual(discovery.phase, .loaded)
            let counts = home.bridges.counts
            samples.append([
                "load_to_listed_ms": listedAfter.milliseconds,
                "link": try JSONSerialization.jsonObject(with: Data(link.utf8)),
                "bridge_bytes_read": counts.bytesRead,
                "bridge_bytes_written": counts.bytesWritten,
                "listed": discovery.sessions.count,
                "load": Self.loadAverage(),
            ])
            try await until("the bridge closed") { home.bridges.counts.closed == 1 }
            await home.roots.closeAllConnectionsForTesting()
            try await Task.sleep(for: .milliseconds(500))
        }
        let times = samples.compactMap { $0["load_to_listed_ms"] as? Double }.sorted()
        evidence([
            "case": "first list",
            "label": configuration.label ?? "",
            "runs": samples,
            "median_load_to_listed_ms": times[times.count / 2],
        ])
    }

    // MARK: - Home

    private struct Home {
        let model: RemuxRootModel
        let servers: [SavedServer]
        let bridges: BridgeCounter
        let roots: RemuxSSHRootService
    }

    /// The app's model with live dependencies and `computers` servers saved, each its own sign-in to the host at
    /// `port`. Without `discoversTmuxAndHerdr`, tmux and the Herdr TUI answer "not found" without the network.
    private func makeHome(computers: Int, port: Int, discoversTmuxAndHerdr: Bool) async throws -> Home {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("HerdrCoreHomeLive-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        temporaryRoots.append(root)
        let profiles = FileBackedConnectionProfileRepository(rootURL: root)
        let credentials = LiveCredentials()
        let trustedHostStore = TrustedHostStore(rootURL: root)
        let roots = RemuxSSHRootService()
        rootServices.append(roots)
        let bridges = BridgeCounter()
        let program = configuration.program
        let keyParts = configuration.hostKey.split(separator: " ")
        var servers: [SavedServer] = []
        for index in 1...computers {
            let identity = SSHIdentity(name: "Lab \(index)", authenticationKind: .privateKey)
            let server = SavedServer(
                displayName: "Lab \(index)",
                host: configuration.host,
                port: port,
                username: configuration.username,
                identityID: identity.id,
                tmuxExecutablePath: configuration.missingPath,
                herdrExecutablePath: configuration.missingPath
            )
            try await profiles.saveIdentity(identity)
            try await profiles.saveServer(server)
            try await credentials.saveCredential(
                .privateKey(SSHPrivateKeyCredential(privateKeyPEM: configuration.privateKeyPEM)),
                identityID: identity.id
            )
            try trustedHostStore.trustHostKey(SSHHostKeyTrustChallenge(
                kind: .unknown,
                serverID: server.id,
                host: configuration.host,
                trustedKeyType: nil,
                trustedOpenSSHPublicKey: nil,
                receivedKeyType: String(keyParts[0]),
                receivedOpenSSHPublicKey: "\(keyParts[0]) \(keyParts[1])"
            ))
            servers.append(server)
        }
        let opener: @Sendable (SessionTarget, TrustedHostStore, RemuxSSHRootService) async throws -> any HerdrBridgeTransport = {
            target, trustedHostStore, sshRootService in
            let bridge = try await RemuxAppDependencies.liveHerdrCoreBridgeOpener(
                target: target,
                program: program,
                trustedHostStore: trustedHostStore,
                sshRootService: sshRootService
            )
            return CountedBridge(bridge, bridges)
        }
        let settings = FileBackedTerminalSettingsRepository(rootURL: root)
        let shortcuts = FileBackedShortcutRepository(rootURL: root)
        let installer = try SSHPublicKeyInstaller(trustedHostStore: trustedHostStore)
        // Nothing signs in ahead of the refresh, so a first list opens its own connection.
        let dependencies = if discoversTmuxAndHerdr {
            RemuxAppDependencies(
                profileRepository: profiles,
                settingsRepository: settings,
                shortcutRepository: shortcuts,
                credentialStore: credentials,
                trustedHostStore: trustedHostStore,
                publicKeyInstaller: installer,
                sshRootService: roots,
                sshConnectionPrewarmer: { _, _, _ in },
                herdrCoreBridgeOpener: opener
            )
        } else {
            RemuxAppDependencies(
                profileRepository: profiles,
                settingsRepository: settings,
                shortcutRepository: shortcuts,
                credentialStore: credentials,
                trustedHostStore: trustedHostStore,
                publicKeyInstaller: installer,
                sshRootService: roots,
                sshConnectionPrewarmer: { _, _, _ in },
                tmuxSessionDiscoverer: { _, _, _ in throw RemoteProgramFailure.notFound },
                herdrSessionDiscoverer: { _, _, _ in throw RemoteProgramFailure.notFound },
                herdrCoreBridgeOpener: opener
            )
        }
        return Home(model: RemuxRootModel(dependencies: dependencies), servers: servers, bridges: bridges, roots: roots)
    }

    // MARK: - The host and the link

    private struct Failed: Error, CustomStringConvertible {
        let description: String
    }

    /// Waits up to 20 s for `done`.
    private func until(_ what: String, _ done: () async throws -> Bool) async throws {
        for _ in 0..<200 {
            if try await done() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw Failed(description: "timed out waiting for \(what)")
    }

    /// Runs `command` through the host's login on its own SSH connection, not the link's; returns its output.
    @discardableResult
    private func control(_ command: String) async throws -> String {
        let trustedHostRoot = FileManager.default.temporaryDirectory.appendingPathComponent("HerdrCoreHomeControl-\(UUID())")
        temporaryRoots.append(trustedHostRoot)
        let trace = RemuxTransportStartupTrace(flowID: "herdrCore.live.control")
        let root = try await controlHost.claimDedicatedRoot(trustedHostRoot: trustedHostRoot, trace: trace)
        let result = try await RemuxSSHExecSession.run(using: root, command: command, stdin: nil, trace: trace)
        guard result.exitStatus == 0 else {
            throw Failed(description: "\(command) exited \(result.exitStatus): \(String(decoding: result.stderr, as: UTF8.self))")
        }
        return String(decoding: result.stdout, as: UTF8.self)
    }

    private func runCount() async throws -> Int {
        let output = try await control("touch '\(configuration.runLog)' && wc -l < '\(configuration.runLog)'")
        return try XCTUnwrap(Int(output.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    /// The program's `connect` processes on the host.
    private func connectCount() async throws -> Int {
        let output = try await control("pgrep -f '\(configuration.connectProcess)' || true")
        return output.split(separator: "\n").count
    }

    /// One command to the shaped link's control port, and its one-line reply.
    private func linkControl(_ command: String) throws -> String {
        let port = try XCTUnwrap(configuration.linkControlPort)
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard socket >= 0 else { throw Failed(description: "socket") }
        defer { Darwin.close(socket) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { throw Failed(description: "the link's control port refused") }
        let line = Array("\(command)\n".utf8)
        _ = line.withUnsafeBytes { Darwin.send(socket, $0.baseAddress, $0.count, 0) }
        var reply: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 4096)
        while !reply.contains(UInt8(ascii: "\n")) {
            let count = buffer.withUnsafeMutableBytes { Darwin.recv(socket, $0.baseAddress, $0.count, 0) }
            guard count > 0 else { break }
            reply += buffer[0..<count]
        }
        return String(decoding: reply, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func loadAverage() -> Double {
        var loads = [Double](repeating: 0, count: 3)
        return getloadavg(&loads, 3) > 0 ? (loads[0] * 100).rounded() / 100 : -1
    }

    // MARK: - Evidence

    private func evidence(_ fields: [String: Any]) {
        let data = try? JSONSerialization.data(withJSONObject: Self.printable(fields), options: [.sortedKeys])
        print("N2-EVIDENCE " + String(decoding: data ?? Data(), as: UTF8.self))
    }

    /// Times with one decimal, as written.
    private static func printable(_ value: Any) -> Any {
        switch value {
        case let number as Double: NSDecimalNumber(string: String(format: "%.1f", number))
        case let fields as [String: Any]: fields.mapValues(printable)
        case let values as [Any]: values.map(printable)
        default: value
        }
    }
}

private extension Duration {
    var milliseconds: Double {
        let (seconds, attoseconds) = components
        return ((Double(seconds) * 1000 + Double(attoseconds) / 1e15) * 10).rounded() / 10
    }
}

private actor LiveCredentials: SSHCredentialStore {
    private var credentials: [UUID: SSHCredential] = [:]

    func loadCredential(identityID: SSHIdentity.ID) async throws -> SSHCredential? {
        credentials[identityID]
    }

    func saveCredential(_ credential: SSHCredential, identityID: SSHIdentity.ID) async throws {
        credentials[identityID] = credential
    }

    func deleteCredential(identityID: SSHIdentity.ID) async throws {
        credentials.removeValue(forKey: identityID)
    }
}

/// What crossed the core bridges a Home opened: how many opened and closed, the subscriptions written, and the bytes.
private final class BridgeCounter: Sendable {
    struct Counts {
        var opened = 0
        /// Asked to close, and finished closing.
        var closing = 0
        var closed = 0
        var subscriptions = 0
        var bytesRead = 0
        var bytesWritten = 0
    }

    private struct State {
        var counts = Counts()
        /// What each bridge was written, as core reads it, by bridge.
        var written: [ObjectIdentifier: (splitter: HerdrCoreFrameSplitter, helloRead: Bool)] = [:]
    }

    private let state = Mutex(State())

    var counts: Counts { state.withLock { $0.counts } }

    func opened(_ bridge: ObjectIdentifier) {
        state.withLock {
            $0.counts.opened += 1
            $0.written[bridge] = (HerdrCoreFrameSplitter(), false)
        }
    }

    func closing(_ bridge: ObjectIdentifier) {
        state.withLock { $0.counts.closing += 1 }
    }

    func closed(_ bridge: ObjectIdentifier) {
        state.withLock { $0.counts.closed += 1 }
    }

    func read(_ count: Int) {
        state.withLock { $0.counts.bytesRead += count }
    }

    func wrote(_ bytes: [UInt8], on bridge: ObjectIdentifier) {
        state.withLock { state in
            state.counts.bytesWritten += bytes.count
            guard var written = state.written[bridge] else { return }
            written.splitter.append(bytes)
            if !written.helloRead, (try? written.splitter.nextLine()) != nil { written.helloRead = true }
            while written.helloRead, let frame = try? written.splitter.nextFrame() {
                if frame.channel == 0, frame.kind == .data,
                   let call = try? JSONSerialization.jsonObject(with: Data(frame.payload)) as? [String: Any],
                   call["method"] as? String == "events.subscribe" {
                    state.counts.subscriptions += 1
                }
            }
            state.written[bridge] = written
        }
    }
}

private final class CountedBridge: HerdrBridgeTransport {
    private let inner: any HerdrBridgeTransport
    private let counter: BridgeCounter

    init(_ inner: any HerdrBridgeTransport, _ counter: BridgeCounter) {
        self.inner = inner
        self.counter = counter
        counter.opened(ObjectIdentifier(self))
    }

    func read() async throws -> [UInt8]? {
        let bytes = try await inner.read()
        if let bytes { counter.read(bytes.count) }
        return bytes
    }

    func write(_ bytes: [UInt8]) async throws {
        counter.wrote(bytes, on: ObjectIdentifier(self))
        try await inner.write(bytes)
    }

    func close(_ cause: HerdrBridgeCloseCause) async {
        counter.closing(ObjectIdentifier(self))
        await inner.close(cause)
        counter.closed(ObjectIdentifier(self))
    }
}
