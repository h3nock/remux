import Darwin
import Foundation
import XCTest
@testable import Remux

/// The live SSH host with a core on it and a lab agent: a program that reports each state word written to its FIFO
/// through OSC 7501. `REMUX_LIVE_HERDR_CORE_AGENTS_CONFIG` names a JSON file with these fields (pass it to
/// `xcodebuild test` as `TEST_RUNNER_REMUX_LIVE_HERDR_CORE_AGENTS_CONFIG`); without it the tests skip. Every command
/// they run on the host goes through its SSH login, so the host decides which core they reach.
struct HerdrCoreAgentsLiveConfiguration: Decodable {
    let host: String
    /// The host's SSH server behind a link the tests can cut, which the app's link crosses.
    let port: Int
    /// The same server reached directly, for the tests' own commands.
    let controlPort: Int
    /// The cuttable link's control port: `drop`, `refuse on|off`.
    let linkControlPort: Int
    let username: String
    let privateKeyPEM: String
    /// The host's key as an OpenSSH public key line, trusted for these tests only.
    let hostKey: String
    /// herdr-core as the link runs it, and as the tests' commands run it.
    let program: String
    /// The lab agent on the host: `agent <fifo>`.
    let agent: String
    /// A folder on the host for the agents' FIFOs.
    let fifoDirectory: String
    /// Names the evidence of this run, such as the core's version.
    let label: String?

    static func load() throws -> Self {
        guard let path = ProcessInfo.processInfo.environment["REMUX_LIVE_HERDR_CORE_AGENTS_CONFIG"], !path.isEmpty else {
            throw XCTSkip("Set REMUX_LIVE_HERDR_CORE_AGENTS_CONFIG to run the live Herdr core agents tests.")
        }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    }
}

/// The app's own opener and link against a live core whose terminals run lab agents: what the link knows of each agent
/// matches what core says at every step, only a parent alerts, both apps' seen and pinned labels go both ways, and a
/// restarted core or a cut link alerts nothing twice. Each test prints its evidence as one `N14A-EVIDENCE` JSON line.
@MainActor
final class HerdrCoreAgentsLiveTests: XCTestCase {
    private var configuration: HerdrCoreAgentsLiveConfiguration!
    private var host: HerdrLiveConfiguration!
    private var controlHost: HerdrLiveConfiguration!
    private var trustedHostRoot: URL!
    private var target: SessionTarget!
    private var roots: RemuxSSHRootService!
    /// The terminals this test started, ended in tearDown.
    private var started: [String] = []
    /// Every alert the link gave, with the turn its agent was at.
    private var alerts: [(alert: HerdrCoreAgentAlert, turn: UInt64)] = []
    private var steps: [[String: Any]] = []

    override func setUp() async throws {
        configuration = try HerdrCoreAgentsLiveConfiguration.load()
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
            port: configuration.controlPort,
            username: configuration.username,
            privateKeyPEM: configuration.privateKeyPEM,
            hostKey: configuration.hostKey,
            herdrBinaries: [:]
        )
        trustedHostRoot = FileManager.default.temporaryDirectory.appendingPathComponent("HerdrCoreAgentsLive-\(UUID())")
        let server = try host.signIn(trustedHostRoot: trustedHostRoot).server
        target = SessionTarget(
            server: server,
            workspace: SavedWorkspace(serverID: server.id, backend: .herdr, sessionName: "default"),
            sshAuth: try .privateKey(
                username: configuration.username,
                credential: SSHPrivateKeyCredential(privateKeyPEM: configuration.privateKeyPEM),
                identityID: server.identityID,
                displayLabel: "herdr-core-agents-live"
            )
        )
        roots = RemuxSSHRootService()
        _ = try? linkControl("refuse off")
    }

    override func tearDown() async throws {
        // Skipped: nothing was set up.
        guard configuration != nil else { return }
        _ = try? linkControl("refuse off")
        for address in started {
            _ = try? await control("\(configuration.program) kill \(address) >/dev/null 2>&1; \(configuration.program) rm \(address) >/dev/null 2>&1; true")
        }
        await roots?.closeAllConnectionsForTesting()
        if let trustedHostRoot { try? FileManager.default.removeItem(at: trustedHostRoot) }
    }

    // MARK: - Cases

    /// A parent and the sub-agent it started each go through working, blocked and done. At each step what the link
    /// knows of both matches what core says, and only the parent alerts: blocked, then a turn finished unseen.
    func testAParentAndItsSubAgentAndOnlyTheParentAlerts() async throws {
        let lead = try await startAgent("lead", parent: nil)
        let sub = try await startAgent("sub", parent: lead.address)
        let link = makeLink()
        link.open()
        let connected = try await connected(link)
        try await until("both terminals") { link.live?.terminals[lead.address] != nil && link.live?.terminals[sub.address] != nil }
        XCTAssertNil(link.agents[lead.address], "no agent before it reports")

        try await step("lead working", link, lead, says: "working", expect: [lead: .working])
        try await step("sub working", link, sub, says: "working", expect: [lead: .working, sub: .working])
        try await step("lead blocked", link, lead, says: "blocked permission", expect: [lead: .blocked, sub: .working])
        try await step("sub blocked", link, sub, says: "blocked permission", expect: [lead: .blocked, sub: .blocked])
        try await step("sub done", link, sub, says: "done", expect: [lead: .blocked, sub: .done])
        try await step("lead working again", link, lead, says: "working", expect: [lead: .working, sub: .done])
        try await step("lead idle", link, lead, says: "idle", expect: [lead: .done, sub: .done])

        XCTAssertEqual(link.agents[sub.address]?.parent, lead.address)
        XCTAssertNil(link.agents[lead.address]?.parent)
        XCTAssertEqual(alerts.map(\.alert), [
            HerdrCoreAgentAlert(terminal: lead.address, status: .blocked),
            HerdrCoreAgentAlert(terminal: lead.address, status: .done),
        ])
        evidence("parent and sub-agent", connected)
        link.close()
    }

    /// The seen turn and the pin go both ways: the phone shares the turn it looks at, once per turn, and the lab's
    /// raise and "mark unread" show on the phone; each side pins and unpins what the other shows.
    func testSeenAndPinnedGoBothWays() async throws {
        let lead = try await startAgent("lead", parent: nil)
        let link = makeLink()
        link.open()
        let connected = try await connected(link)
        try await until("the terminal") { link.live?.terminals[lead.address] != nil }

        try await step("working", link, lead, says: "working", expect: [lead: .working])
        let working = try XCTUnwrap(link.agents[lead.address]?.since)
        try await step("idle, nobody looking", link, lead, says: "idle", expect: [lead: .done])
        let idle = try XCTUnwrap(link.agents[lead.address]?.since)
        XCTAssertGreaterThan(idle, working, "a new word, a new time")
        try await step("the lab marks it seen", link, lead, labels: "herdr.seen=1", expect: [lead: .idle])
        XCTAssertEqual(link.agents[lead.address]?.since, idle, "a seen turn leaves the time")
        try await step("the lab marks it unread", link, lead, labels: "herdr.seen=0", expect: [lead: .done])

        link.see([lead.address])
        try await step("the phone looks", link, lead, expect: [lead: .idle], seen: "1")
        try await step("working, looked at", link, lead, says: "working", expect: [lead: .working], seen: "1")
        try await step("idle, looked at", link, lead, says: "idle", expect: [lead: .idle], seen: "2")
        try await step("the lab marks it unread, still looked at", link, lead, labels: "herdr.seen=1", expect: [lead: .done], seen: "1")
        // Once per turn: the phone that still looks doesn't overrule the other client.
        try await Task.sleep(for: .seconds(1))
        try await step("a second later", link, lead, expect: [lead: .done], seen: "1")
        link.see([])

        let pinned = await link.pin(lead.address, true)
        XCTAssertTrue(pinned)
        try await step("the phone pins", link, lead, expect: [lead: .done], pinned: true)
        try await step("the lab unpins", link, lead, labels: "herdr.pinned=", expect: [lead: .done], pinned: false)
        try await step("the lab pins", link, lead, labels: "herdr.pinned=1", expect: [lead: .done], pinned: true)
        let unpinned = await link.pin(lead.address, false)
        XCTAssertTrue(unpinned)
        try await step("the phone unpins", link, lead, expect: [lead: .done], pinned: false)

        XCTAssertEqual(alerts.map(\.alert), [HerdrCoreAgentAlert(terminal: lead.address, status: .done)], "the unseen turn alone")
        XCTAssertEqual(alerts.map(\.turn), [1])
        evidence("seen and pinned", connected)
        link.close()
    }

    /// A core killed mid-turn and started again, and a link cut across a finished turn: each new connection's first
    /// state alerts for nothing, so no turn alerts twice; the turns that end on a connection alert once each.
    func testARestartedCoreAndACutLinkAlertNothingTwice() async throws {
        let lead = try await startAgent("lead", parent: nil)
        let link = makeLink()
        link.open()
        _ = try await connected(link)
        try await until("the terminal") { link.live?.terminals[lead.address] != nil }
        try await step("working", link, lead, says: "working", expect: [lead: .working])
        try await step("turn 1 ends", link, lead, says: "idle", expect: [lead: .done])
        try await step("working again", link, lead, says: "working", expect: [lead: .working])

        let killed = try await corePID()
        try await control("kill -9 \(killed)")
        _ = try await failure(link)
        let restarted = try await corePID()
        XCTAssertNotEqual(restarted, killed)
        link.retry()
        let afterRestart = try await connected(link)
        try await step("after the restart, still mid-turn", link, lead, expect: [lead: .working])
        try await step("turn 2 ends", link, lead, says: "idle", expect: [lead: .done])

        _ = try linkControl("refuse on")
        _ = try linkControl("drop")
        _ = try await failure(link)
        try await say(lead, "working")
        try await say(lead, "idle")
        try await until("turn 3 on core") { try await self.record(lead.address).turn == 3 }
        _ = try linkControl("refuse off")
        link.retry()
        let afterCut = try await connected(link)
        try await step("after the cut, turn 3 ended unseen", link, lead, expect: [lead: .done])
        try await step("working once more", link, lead, says: "working", expect: [lead: .working])
        try await step("turn 4 ends", link, lead, says: "idle", expect: [lead: .done])

        XCTAssertEqual(alerts.map(\.alert), Array(repeating: HerdrCoreAgentAlert(terminal: lead.address, status: .done), count: 3))
        XCTAssertEqual(alerts.map(\.turn), [1, 2, 4], "no turn twice; turn 3, ended between connections, is in the first state")
        evidence("restarted core and cut link", afterCut, extra: [
            "killed_core_pid": killed,
            "restarted_core_pid": restarted,
            "generations": [afterRestart.generation, afterCut.generation],
        ])
        link.close()
    }

    // MARK: - Steps

    private struct Agent: Hashable {
        let address: String
        let fifo: String
    }

    /// What core says of one terminal (`get --json`).
    private struct Record {
        let word: String?
        /// `status_ms`, as the link decodes it.
        let statusMs: UInt64?
        let turn: UInt64
        let labels: [String: String]
        let parent: String?

        var seen: String? { labels[HerdrCoreLabel.seen] }
        var pinned: Bool { !(labels[HerdrCoreLabel.pinned] ?? "").isEmpty }

        var statusChanged: Date? { statusMs.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) } }

        var fields: [String: Any] {
            ["word": word ?? NSNull(), "status_ms": statusMs ?? NSNull(), "turn": turn, "seen": seen ?? NSNull(), "pinned": pinned, "parent": parent ?? NSNull()]
        }
    }

    /// Makes the agent say `says`, or the lab write `labels` on it, then waits until each agent in `expect` has that
    /// status on the link and the link agrees with core on its turn, seen turn, pin and parent; `seen` and `pinned`
    /// say what core should hold as well.
    private func step(
        _ name: String,
        _ link: HerdrCoreLink,
        _ agent: Agent,
        says: String? = nil,
        labels: String? = nil,
        expect: [Agent: TerminalAgentStatus],
        seen: String? = nil,
        pinned: Bool? = nil
    ) async throws {
        let alertsBefore = alerts.count
        if let says { try await say(agent, says) }
        if let labels { try await control("\(configuration.program) label \(agent.address) '\(labels)' >/dev/null") }
        var records: [Agent: Record] = [:]
        var mismatch = ""
        do {
            try await until(name) {
                records = [:]
                for agent in expect.keys { records[agent] = try await self.record(agent.address) }
                mismatch = Self.mismatch(link, records, expect, seen: seen, pinned: pinned, focus: agent)
                return mismatch.isEmpty
            }
        } catch {
            XCTFail("\(name): \(mismatch)")
            throw error
        }
        steps.append([
            "step": name,
            "core": Dictionary(uniqueKeysWithValues: records.map { ($0.key.address, $0.value.fields) }),
            "remux": Dictionary(uniqueKeysWithValues: expect.keys.map { ($0.address, Self.fields(link.agents[$0.address])) }),
            "alerts": alerts[alertsBefore...].map { "\($0.alert.terminal) \($0.alert.status) turn \($0.turn)" },
        ])
    }

    /// Why the link doesn't match core and `expect` yet; empty once it does.
    private static func mismatch(
        _ link: HerdrCoreLink,
        _ records: [Agent: Record],
        _ expect: [Agent: TerminalAgentStatus],
        seen: String?,
        pinned: Bool?,
        focus: Agent
    ) -> String {
        for (agent, status) in expect {
            guard let record = records[agent] else { return "\(agent.address): no record" }
            guard let known = link.agents[agent.address] else { return "\(agent.address): no agent on the link" }
            let wanted = HerdrCoreAgent(
                status: status,
                since: record.statusChanged,
                turn: record.turn,
                seenTurn: record.seen.flatMap { UInt64($0) },
                isPinned: record.pinned,
                parent: record.parent
            )
            if known != wanted { return "\(agent.address): link \(known), core \(record.fields), want \(status)" }
            if agent == focus, let seen, record.seen != seen { return "\(agent.address): core seen \(record.seen ?? "none"), want \(seen)" }
            if agent == focus, let pinned, record.pinned != pinned { return "\(agent.address): core pinned \(record.pinned)" }
        }
        return ""
    }

    private static func fields(_ agent: HerdrCoreAgent?) -> [String: Any] {
        guard let agent else { return [:] }
        return [
            "status": "\(agent.status)",
            "since": agent.since.map { UInt64(($0.timeIntervalSince1970 * 1000).rounded()) as Any } ?? NSNull(),
            "turn": agent.turn,
            "seen": agent.seenTurn.map { $0 as Any } ?? NSNull(),
            "pinned": agent.isPinned,
            "parent": agent.parent ?? NSNull(),
        ]
    }

    // MARK: - The link

    private func makeLink() -> HerdrCoreLink {
        let target = target!
        let program = configuration.program
        let trustedHostStore = TrustedHostStore(rootURL: trustedHostRoot)
        let roots = roots!
        let link = HerdrCoreLink {
            try await RemuxAppDependencies.liveHerdrCoreBridgeOpener(
                target: target,
                program: program,
                trustedHostStore: trustedHostStore,
                sshRootService: roots
            )
        }
        link.onAlert = { [weak self, weak link] alerts in
            guard let self else { return }
            for alert in alerts { self.alerts.append((alert, link?.agents[alert.terminal]?.turn ?? 0)) }
        }
        return link
    }

    private struct TimedOut: Error, CustomStringConvertible {
        let description: String
    }

    /// Waits up to 40 s for `done`: longer than the hello's 20 s.
    private func until(_ what: String, _ done: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(40)
        while ContinuousClock.now < deadline {
            if try await done() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw TimedOut(description: "no \(what)")
    }

    private func connected(_ link: HerdrCoreLink) async throws -> HerdrCoreLink.Connected {
        var found: HerdrCoreLink.Connected?
        try await until("connection") {
            switch link.state {
            case .connected(let connected): found = connected
            case .failed(let reason): throw reason
            default: break
            }
            return found != nil
        }
        return try XCTUnwrap(found)
    }

    private func failure(_ link: HerdrCoreLink) async throws -> any Error {
        var found: (any Error)?
        try await until("failure") {
            if case .failed(let reason) = link.state { found = reason }
            return found != nil
        }
        return try XCTUnwrap(found)
    }

    // MARK: - The host

    /// Starts a lab agent, under `parent` or under none, labelled into a space, so it may alert.
    private func startAgent(_ name: String, parent: String?) async throws -> Agent {
        let unique = "n14a-\(name)-\(UUID().uuidString.prefix(6).lowercased())"
        let fifo = "\(configuration.fifoDirectory)/\(unique)"
        let under = parent.map { "--parent \($0)" } ?? "--no-parent"
        let output = try await control(
            "mkdir -p '\(configuration.fifoDirectory)' && mkfifo '\(fifo)' && \(configuration.program) run --bg --json \(under) "
                + "--name \(unique) --label herdr.space=n14a '\(configuration.agent)' '\(fifo)'"
        )
        let started = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
        let address = try XCTUnwrap(started["address"] as? String)
        self.started.append(address)
        return Agent(address: address, fifo: fifo)
    }

    /// Writes `word` to the agent's FIFO, which it reports as its state.
    private func say(_ agent: Agent, _ word: String) async throws {
        try await control("printf '%s\\n' '\(word)' > '\(agent.fifo)'")
    }

    private func record(_ address: String) async throws -> Record {
        let output = try await control("\(configuration.program) get --json \(address)")
        let fields = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
        return Record(
            word: (fields["status"] as? [String: Any])?["state"] as? String,
            statusMs: (fields["status_ms"] as? NSNumber)?.uint64Value,
            turn: (fields["turn"] as? NSNumber)?.uint64Value ?? 0,
            labels: fields["labels"] as? [String: String] ?? [:],
            parent: fields["parent"] as? String
        )
    }

    /// The core's own process, which `server status` starts when none runs.
    private func corePID() async throws -> Int {
        let output = try await control("\(configuration.program) server status")
        let status = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
        return try XCTUnwrap((status["pid"] as? NSNumber)?.intValue)
    }

    /// Runs `command` through the host's login on its own SSH connection, not across the cuttable link; returns its
    /// output, failing on a non-zero exit.
    @discardableResult
    private func control(_ command: String) async throws -> String {
        let trace = RemuxTransportStartupTrace(flowID: "herdrCore.agents.live.control")
        let root = try await controlHost.claimDedicatedRoot(trustedHostRoot: trustedHostRoot, trace: trace)
        let result = try await RemuxSSHExecSession.run(using: root, command: command, stdin: nil, trace: trace)
        let output = String(decoding: result.stdout, as: UTF8.self)
        guard result.exitStatus == 0 else {
            throw TimedOut(description: "\(command) exited \(result.exitStatus): \(String(decoding: result.stderr, as: UTF8.self))")
        }
        return output
    }

    /// One command to the cuttable link's control port, and its one-line reply.
    private func linkControl(_ command: String) throws -> String {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard socket >= 0 else { throw TimedOut(description: "socket") }
        defer { Darwin.close(socket) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(configuration.linkControlPort).bigEndian)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { throw TimedOut(description: "the link's control port refused") }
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

    // MARK: - Evidence

    private func evidence(_ name: String, _ connected: HerdrCoreLink.Connected, extra: [String: Any] = [:]) {
        var fields: [String: Any] = [
            "case": name,
            "label": configuration.label ?? "",
            "core_version": connected.hello.version,
            "core_id": connected.hello.core.id,
            "steps": steps,
            "alerts": alerts.map { "\($0.alert.terminal) \($0.alert.status) turn \($0.turn)" },
        ]
        fields.merge(extra) { $1 }
        let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        print("N14A-EVIDENCE " + String(decoding: data ?? Data(), as: UTF8.self))
    }
}
