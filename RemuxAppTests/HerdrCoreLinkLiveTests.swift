import Foundation
import Synchronization
import XCTest
@testable import Remux

/// The live SSH host with a core on it. `REMUX_LIVE_HERDR_CORE_CONFIG` names a JSON file with these fields (pass it
/// to `xcodebuild test` as `TEST_RUNNER_REMUX_LIVE_HERDR_CORE_CONFIG`); without it the live core tests skip. Every
/// command these tests run on the host goes through its SSH login, so the host decides which core they reach.
struct HerdrCoreLinkLiveConfiguration: Decodable {
    let host: String
    let port: Int
    /// The port the tests' own commands use, when it isn't `port`: the link's traffic alone then crosses `port`.
    let controlPort: Int?
    let username: String
    let privateKeyPEM: String
    /// The host's key as an OpenSSH public key line, trusted for these tests only.
    let hostKey: String
    /// herdr-core as the link runs it: a path, or a name to look for.
    let program: String
    /// A path where nothing is.
    let missingProgram: String
    /// A herdr-core whose `connect` fails and says why.
    let failingProgram: String
    /// A file on the host the programs add a line to for each run, to count them.
    let runLog: String
    /// What `pgrep -f` matches the core's `serve` process by, and nothing else.
    let coreProcess: String
    /// A command that gives the core's layout document a new version.
    let bumpDocument: String
    /// How many times `testTheFirstLayout` opens the link.
    let layoutRuns: Int?
    /// A folder on the host for `testANewSpaceIsMadeAndPlaced`'s second space; it skips without one.
    let spaceFolder: String?

    static func load() throws -> Self {
        guard let path = ProcessInfo.processInfo.environment["REMUX_LIVE_HERDR_CORE_CONFIG"], !path.isEmpty else {
            throw XCTSkip("Set REMUX_LIVE_HERDR_CORE_CONFIG to run the live Herdr core tests.")
        }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    }
}

/// The app's own opener and link, on a pooled SSH connection, against a live core: it starts one, joins one, fails
/// on a missing program, a killed core and `connect`'s own error, and retries. Each test prints its evidence as one
/// `N1-EVIDENCE` JSON line.
@MainActor
final class HerdrCoreLinkLiveTests: XCTestCase {
    private var configuration: HerdrCoreLinkLiveConfiguration!
    private var host: HerdrLiveConfiguration!
    private var controlHost: HerdrLiveConfiguration!
    private var trustedHostRoot: URL!
    private var server: SavedServer!
    private var target: SessionTarget!
    private var roots: RemuxSSHRootService!

    override func setUp() async throws {
        configuration = try HerdrCoreLinkLiveConfiguration.load()
        host = HerdrLiveConfiguration(
            host: configuration.host,
            port: configuration.port,
            username: configuration.username,
            privateKeyPEM: configuration.privateKeyPEM,
            hostKey: configuration.hostKey,
            herdrBinaries: [:]
        )
        controlHost = HerdrLiveConfiguration(
            host: configuration.host,
            port: configuration.controlPort ?? configuration.port,
            username: configuration.username,
            privateKeyPEM: configuration.privateKeyPEM,
            hostKey: configuration.hostKey,
            herdrBinaries: [:]
        )
        trustedHostRoot = FileManager.default.temporaryDirectory.appendingPathComponent("HerdrCoreLinkLive-\(UUID())")
        server = try host.signIn(trustedHostRoot: trustedHostRoot).server
        target = SessionTarget(
            server: server,
            workspace: SavedWorkspace(serverID: server.id, backend: .herdr, sessionName: "default"),
            sshAuth: try .privateKey(
                username: configuration.username,
                credential: SSHPrivateKeyCredential(privateKeyPEM: configuration.privateKeyPEM),
                identityID: server.identityID,
                displayLabel: "herdr-core-live"
            )
        )
        roots = RemuxSSHRootService()
    }

    override func tearDown() async throws {
        await roots?.closeAllConnectionsForTesting()
        if let trustedHostRoot { try? FileManager.default.removeItem(at: trustedHostRoot) }
    }

    // MARK: - Cases

    func testWithNoCoreRunningConnectStartsOne() async throws {
        try await stopCore()
        let stopped = try await corePID()
        XCTAssertNil(stopped, "no core runs")
        let before = try await runCount()
        let (link, timeline) = makeLink(program: configuration.program)
        let opened = ContinuousClock.now
        link.open()
        let connected = try await connected(link)
        let connectedAfter = ContinuousClock.now - opened
        try await until(link, "the layout") { $0.live?.document != nil }
        let layoutAfter = ContinuousClock.now - opened
        let pid = try await corePID()
        XCTAssertNotNil(pid, "connect started a core")
        let runs = try await runCount() - before
        XCTAssertEqual(runs, 1)
        evidence("no core running", link, connected, timeline, runs: runs, extra: [
            "core_pid": pid ?? 0,
            "open_to_connected_ms": connectedAfter.milliseconds,
            "open_to_layout_ms": layoutAfter.milliseconds,
        ])
        await close(link)
    }

    /// A core that runs is joined, and the terminals and layout follow its changes.
    func testARunningCoreIsJoinedAndFollowed() async throws {
        let pid = try await startedCorePID()
        let before = try await runCount()
        let (link, timeline) = makeLink(program: configuration.program)
        let opened = ContinuousClock.now
        link.open()
        let connected = try await connected(link)
        let connectedAfter = ContinuousClock.now - opened
        try await until(link, "the layout") { $0.live?.document != nil }
        let layoutAfter = ContinuousClock.now - opened
        let joinedPID = try await corePID()
        XCTAssertEqual(joinedPID, pid, "the same core")
        let runs = try await runCount() - before
        XCTAssertEqual(runs, 1)
        evidence("core running", link, connected, timeline, runs: runs, extra: [
            "core_pid": pid,
            "open_to_connected_ms": connectedAfter.milliseconds,
            "open_to_layout_ms": layoutAfter.milliseconds,
        ])

        // A new terminal, its end, and a new version of the layout, as core sends them.
        let name = "n1-\(UUID().uuidString.prefix(6).lowercased())"
        let started = try await control("herdr-core run --bg --json --name \(name) sleep 600")
        let record = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(started.utf8)) as? [String: Any])
        let address = try XCTUnwrap(record["address"] as? String)
        try await until(link, "the new terminal") { $0.live?.terminals[address]?.isLive == true }
        _ = try await control("herdr-core kill \(address)")
        try await until(link, "the terminal's end") { $0.live?.terminals[address]?.isLive == false }
        let version = try XCTUnwrap(link.live?.document?.version)
        _ = try await control(configuration.bumpDocument)
        try await until(link, "the new layout") { ($0.live?.document?.version ?? 0) > version }
        guard case .connected(let still) = link.state else { return XCTFail("\(link.state)") }
        XCTAssertEqual(still.generation, connected.generation, "the same connection throughout")
        let afterRuns = try await runCount() - before
        XCTAssertEqual(afterRuns, 1, "nothing ran again")
        evidence("core running, followed", link, connected, timeline, runs: afterRuns, extra: [
            "terminal": address,
            "layout_version_before": version,
            "layout_version_after": link.live?.document?.version ?? 0,
        ])
        await close(link)

        // The same core, found by name on the PATH as the app runs it by default.
        let (named, namedTimeline) = makeLink(program: HerdrCoreLink.defaultProgram)
        named.open()
        let namedConnected = try await self.connected(named)
        XCTAssertEqual(namedConnected.hello.core.id, connected.hello.core.id)
        try await until(named, "the layout") { $0.live?.document != nil }
        evidence("core running, by name", named, namedConnected, namedTimeline, runs: nil, extra: [:])
        await close(named)
    }

    /// Spaces made as the phone makes them (`HerdrCoreLink.newSpace`): one named, with no folder, in the home folder
    /// core says; one unnamed in `spaceFolder`. Each starts one terminal and goes in the layout after the others; the
    /// lab compares the layout core then holds with what the Herdr window stores for the same `space.new`.
    func testANewSpaceIsMadeAndPlaced() async throws {
        guard let folder = configuration.spaceFolder else { throw XCTSkip("No spaceFolder in the live config.") }
        let (link, timeline) = makeLink(program: configuration.program)
        link.open()
        let connected = try await connected(link)
        try await until(link, "the layout") { $0.editableLayout != nil }
        try await until(link, "the home folder") { $0.home != nil }
        let before = try XCTUnwrap(link.live?.terminals.live.count)
        let named = await link.newSpace(named: " notes ", in: nil).value
        let unnamed = await link.newSpace(named: "", in: folder).value
        var spaces: [String] = []
        for made in [named, unnamed] {
            guard case .made(let session, _, _) = made, case .space(let id) = session.place else { return XCTFail("\(made)") }
            spaces.append(id)
        }
        // The layout gets each space alongside: written, or found as meant where a Herdr window adopted the terminal first.
        try await until(link, "both spaces in the layout") { link in
            spaces.allSatisfy { id in link.live?.document?.spaces.contains { $0.id == id } == true }
        }
        try await until(link, "both terminals") { $0.live?.terminals.live.count == before + 2 }
        evidence("new space", link, connected, timeline, runs: nil, extra: [
            "home": link.home ?? "",
            "named": "\(named)",
            "unnamed": "\(unnamed)",
            "layout_version": link.live?.document?.version ?? 0,
        ])
        await close(link)
    }

    func testAMissingProgramFailsWithoutRunningAnything() async throws {
        let before = try await runCount()
        var reasons: [String] = []
        var writes: [String] = []
        for _ in 0..<5 {
            let (link, timeline) = makeLink(program: configuration.missingProgram)
            link.open()
            let reason = try await failure(link)
            XCTAssertEqual(reason as? HerdrCoreProgramFailure, .notFound)
            XCTAssertEqual(timeline.opened, 1)
            reasons.append(reason.localizedDescription)
            writes.append(timeline.firstWrite)
            await close(link)
        }
        let runs = try await runCount() - before
        XCTAssertEqual(runs, 0)
        evidence(["case": "wrong program path", "attempts": 5, "runs": runs, "reasons": reasons, "first_writes": writes])
    }

    /// Killing core ends the connection; the link stays failed with why, and a retry starts a core and connects.
    func testAKilledCoreFailsTheLinkAndARetryConnects() async throws {
        let pid = try await startedCorePID()
        let before = try await runCount()
        let (link, timeline) = makeLink(program: configuration.program)
        link.open()
        let first = try await connected(link)
        try await until(link, "the layout") { $0.live?.document != nil }

        _ = try await control("kill -9 \(pid)")
        let killed = ContinuousClock.now
        let reason = try await failure(link)
        let failedAfter = ContinuousClock.now - killed
        try await Task.sleep(for: .seconds(1))
        guard case .failed = link.state else { return XCTFail("it stays failed: \(link.state)") }
        XCTAssertEqual(timeline.opened, 1, "nothing retried by itself")

        link.retry()
        let retried = ContinuousClock.now
        let second = try await connected(link)
        let connectedAfter = ContinuousClock.now - retried
        try await until(link, "the layout again") { $0.live?.document != nil }
        XCTAssertEqual(second.generation, first.generation + 1)
        let newPID = try await corePID()
        XCTAssertNotNil(newPID)
        XCTAssertNotEqual(newPID, pid)
        let runs = try await runCount() - before
        XCTAssertEqual(runs, 2)
        evidence("core killed", link, second, timeline, runs: runs, extra: [
            "killed_pid": pid,
            "new_pid": newPID ?? 0,
            "reason": String(describing: reason),
            "reason_text": reason.localizedDescription,
            "kill_to_failed_ms": failedAfter.milliseconds,
            "retry_to_connected_ms": connectedAfter.milliseconds,
            "generations": [first.generation, second.generation],
            "first_core_id": first.hello.core.id,
        ])
        await close(link)
    }

    /// `connect`'s own error, shown in its words with its hint, the same every time.
    func testConnectsOwnErrorIsShownWithItsHint() async throws {
        let before = try await runCount()
        var shown: Set<String> = []
        var first: [String: Any] = [:]
        for attempt in 0..<5 {
            let (link, timeline) = makeLink(program: configuration.failingProgram)
            link.open()
            let reason = try await failure(link)
            guard case .connect(let kind, let message, let hint)? = reason as? HerdrCoreProgramFailure else {
                XCTFail("attempt \(attempt): \(reason)")
                continue
            }
            XCTAssertEqual(kind, "usage")
            XCTAssertFalse(hint.isEmpty)
            XCTAssertEqual(reason.localizedDescription, "\(message)\n\n\(hint)")
            shown.insert(reason.localizedDescription)
            if attempt == 0 { first = ["first_write": timeline.firstWrite, "writes": timeline.writes.count] }
            await close(link)
        }
        let runs = try await runCount() - before
        XCTAssertEqual(runs, 5)
        XCTAssertEqual(shown.count, 1)
        let fields: [String: Any] = ["case": "connect error", "attempts": 5, "runs": runs, "shown": Array(shown)]
        evidence(fields.merging(first) { $1 })
    }

    /// How long the first layout takes from the first write, and what crosses before it.
    func testTheFirstLayout() async throws {
        let runs = configuration.layoutRuns ?? 5
        _ = try await startedCorePID()
        var samples: [[String: Any]] = []
        for run in 0..<runs {
            let (link, timeline) = makeLink(program: configuration.program)
            link.open()
            var layoutAt: Duration?
            for _ in 0..<20_000 {
                if link.live?.document != nil {
                    layoutAt = timeline.elapsed
                    break
                }
                if case .failed(let reason) = link.state { throw reason }
                try await Task.sleep(for: .milliseconds(1))
            }
            let shown = try XCTUnwrap(layoutAt, "no layout")
            // Cut at the read that brought the document: what the layout waited for, and nothing sent after it.
            let brought = try XCTUnwrap(timeline.events.last { !$0.write && $0.at <= shown })
            let before = timeline.events.filter { $0.at <= brought.at }
            let firstWrite = try XCTUnwrap(before.first { $0.write })
            let writes = before.filter(\.write)
            let reads = before.filter { !$0.write }
            samples.append([
                "run": run,
                "first_write_to_layout_read_ms": (brought.at - firstWrite.at).milliseconds,
                "first_write_to_layout_shown_ms": (shown - firstWrite.at).milliseconds,
                "first_write_to_first_read_ms": (reads[0].at - firstWrite.at).milliseconds,
                "open_to_first_write_ms": firstWrite.at.milliseconds,
                "writes": writes.count,
                "write_bytes": writes.reduce(0) { $0 + $1.bytes },
                "reads": reads.count,
                "read_bytes": reads.reduce(0) { $0 + $1.bytes },
                "calls": writes.reduce(0) { $0 + $1.calls },
                "call_writes": writes.filter { $0.calls > 0 }.count,
                "first_write_bytes": firstWrite.bytes,
                "first_write_calls": firstWrite.calls,
                "layout_version": link.live?.document?.version ?? 0,
            ])
            await close(link)
        }
        let times = samples.compactMap { $0["first_write_to_layout_read_ms"] as? Double }.sorted()
        evidence([
            "case": "first layout",
            "runs": samples,
            "median_first_write_to_layout_read_ms": times[times.count / 2],
        ])
    }

    // MARK: - The link

    private func makeLink(program: String) -> (HerdrCoreLink, Timeline) {
        let timeline = Timeline()
        let target = target!
        let trustedHostStore = TrustedHostStore(rootURL: trustedHostRoot)
        let roots = roots!
        let link = HerdrCoreLink {
            timeline.opening()
            let bridge = try await RemuxAppDependencies.liveHerdrCoreBridgeOpener(
                target: target,
                program: program,
                trustedHostStore: trustedHostStore,
                sshRootService: roots
            )
            return TimelineTransport(bridge, timeline)
        }
        return (link, timeline)
    }

    /// Closes the link and gives its bridge time to close, so the next case's opening finds the pool idle.
    private func close(_ link: HerdrCoreLink) async {
        link.close()
        try? await Task.sleep(for: .milliseconds(300))
    }

    private struct TimedOut: Error, CustomStringConvertible {
        let description: String
    }

    /// Waits up to 40 s for `done`: longer than the hello's 20 s.
    private func until(_ link: HerdrCoreLink, _ what: String, _ done: (HerdrCoreLink) -> Bool) async throws {
        for _ in 0..<8000 {
            if done(link) { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw TimedOut(description: "no \(what): \(link.state)")
    }

    /// The connection the link's attempt ends in, or the reason it failed.
    private func connected(_ link: HerdrCoreLink) async throws -> HerdrCoreLink.Connected {
        try await until(link, "connection") {
            if case .connecting = $0.state { return false }
            return true
        }
        switch link.state {
        case .connected(let connected): return connected
        case .failed(let reason): throw reason
        default: throw TimedOut(description: "\(link.state)")
        }
    }

    private func failure(_ link: HerdrCoreLink) async throws -> any Error {
        var found: (any Error)?
        try await until(link, "failure") {
            if case .failed(let reason) = $0.state { found = reason }
            return found != nil
        }
        return try XCTUnwrap(found)
    }

    // MARK: - The host

    /// Runs `command` through the host's login on its own SSH connection; returns its output, failing on a non-zero
    /// exit.
    @discardableResult
    private func control(_ command: String) async throws -> String {
        let trace = RemuxTransportStartupTrace(flowID: "herdrCore.live.control")
        let root = try await controlHost.claimDedicatedRoot(trustedHostRoot: trustedHostRoot, trace: trace)
        let result = try await RemuxSSHExecSession.run(using: root, command: command, stdin: nil, trace: trace)
        let output = String(decoding: result.stdout, as: UTF8.self)
        guard result.exitStatus == 0 else {
            throw TimedOut(description: "\(command) exited \(result.exitStatus): \(String(decoding: result.stderr, as: UTF8.self))")
        }
        return output
    }

    private func corePID() async throws -> Int32? {
        let output = try await control("pgrep -f '\(configuration.coreProcess)' || true")
        let pids = output.split(separator: "\n").compactMap { Int32($0) }
        // More than one match may include a process that isn't this test's core, and a pid from here gets killed.
        guard pids.count <= 1 else { throw TimedOut(description: "more than one process matches the core: \(pids)") }
        return pids.first
    }

    /// Stops the core if one runs, and waits for its process to end. Asking a core that doesn't run would start one.
    private func stopCore() async throws {
        guard try await corePID() != nil else { return }
        try await control("herdr-core server stop")
        for _ in 0..<100 {
            if try await corePID() == nil { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw TimedOut(description: "the core didn't stop")
    }

    /// The running core's process, starting one first if none runs.
    private func startedCorePID() async throws -> Int32 {
        if let pid = try await corePID() { return pid }
        try await control("herdr-core server start")
        for _ in 0..<100 {
            if let pid = try await corePID() { return pid }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw TimedOut(description: "no core started")
    }

    private func runCount() async throws -> Int {
        let output = try await control("touch '\(configuration.runLog)' && wc -l < '\(configuration.runLog)'")
        return try XCTUnwrap(Int(output.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    // MARK: - Evidence

    private func evidence(
        _ name: String,
        _ link: HerdrCoreLink,
        _ connected: HerdrCoreLink.Connected,
        _ timeline: Timeline,
        runs: Int?,
        extra: [String: Any]
    ) {
        let live = link.live
        var fields: [String: Any] = [
            "case": name,
            "openings": timeline.opened,
            "first_write": timeline.firstWrite,
            "first_write_bytes": timeline.events.first { $0.write }?.bytes ?? 0,
            "first_read_bytes": timeline.events.first { !$0.write }?.bytes ?? 0,
            "bytes_written": timeline.events.filter(\.write).reduce(0) { $0 + $1.bytes },
            "bytes_read": timeline.events.filter { !$0.write }.reduce(0) { $0 + $1.bytes },
            "core_id": connected.hello.core.id,
            "core_name": connected.hello.core.name,
            "core_version": connected.hello.version,
            "generation": connected.generation,
            "snapshot_terminals": live?.terminals.all.count ?? -1,
            "snapshot_live": live?.terminals.live.count ?? -1,
            "layout_version": live?.document?.version ?? 0,
            "layout_spaces": live?.document?.spaces.map(\.name) ?? [],
        ]
        if let runs { fields["runs"] = runs }
        evidence(fields.merging(extra) { $1 })
    }

    private func evidence(_ fields: [String: Any]) {
        let data = try? JSONSerialization.data(withJSONObject: Self.printable(fields), options: [.sortedKeys])
        print("N1-EVIDENCE " + String(decoding: data ?? Data(), as: UTF8.self))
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

/// What crossed one link's bridges, with when, from its first opening.
private final class Timeline: Sendable {
    struct Event: Sendable {
        let at: Duration
        let write: Bool
        let bytes: Int
        /// The calls a write carries, the hello included.
        let calls: Int
    }

    private struct Recorded {
        var start: ContinuousClock.Instant?
        var opened = 0
        var events: [Event] = []
        var firstWrite: [UInt8]?
        /// What the newest bridge was written, as core reads it.
        var written = HerdrCoreFrameSplitter()
        var helloWritten = false
    }

    private let recorded = Mutex(Recorded())

    var opened: Int { recorded.withLock { $0.opened } }
    var events: [Event] { recorded.withLock { $0.events } }
    var writes: [Event] { events.filter(\.write) }
    var elapsed: Duration { recorded.withLock { $0.start.map { .now - $0 } ?? .zero } }

    /// The first write as text, with the frames' bytes escaped.
    var firstWrite: String {
        let bytes = recorded.withLock { $0.firstWrite } ?? []
        return bytes.map { (32..<127).contains($0) ? String(UnicodeScalar($0)) : String(format: "\\x%02x", $0) }.joined()
    }

    func opening() {
        recorded.withLock {
            if $0.start == nil { $0.start = .now }
            $0.opened += 1
            $0.written = HerdrCoreFrameSplitter()
            $0.helloWritten = false
        }
    }

    func record(write: Bool, _ bytes: [UInt8]) {
        recorded.withLock {
            let at = $0.start.map { .now - $0 } ?? .zero
            var calls = 0
            if write {
                if $0.firstWrite == nil { $0.firstWrite = bytes }
                $0.written.append(bytes)
                if !$0.helloWritten, (try? $0.written.nextLine()) != nil {
                    $0.helloWritten = true
                    calls += 1
                }
                while $0.helloWritten, let frame = try? $0.written.nextFrame() {
                    if frame.channel == 0, frame.kind == .data { calls += 1 }
                }
            }
            $0.events.append(Event(at: at, write: write, bytes: bytes.count, calls: calls))
        }
    }
}

/// A bridge that records what crosses it.
private final class TimelineTransport: HerdrBridgeTransport {
    private let inner: any HerdrBridgeTransport
    private let timeline: Timeline

    init(_ inner: any HerdrBridgeTransport, _ timeline: Timeline) {
        self.inner = inner
        self.timeline = timeline
    }

    func read() async throws -> [UInt8]? {
        let bytes = try await inner.read()
        if let bytes { timeline.record(write: false, bytes) }
        return bytes
    }

    func write(_ bytes: [UInt8]) async throws {
        timeline.record(write: true, bytes)
        try await inner.write(bytes)
    }

    func close(_ cause: HerdrBridgeCloseCause) async {
        await inner.close(cause)
    }
}
