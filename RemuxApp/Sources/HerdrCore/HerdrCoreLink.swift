import Foundation
import Observation

/// One computer's Herdr core, reached as Herdr's desktop reaches its own, through `herdr-core connect` (app `hc.rs`
/// `Core::connect`), here on an SSH channel; `connect` starts a core when none runs. The link owns the current
/// connection and keeps the core's terminals and layout current from it.
///
/// One attempt at a time, each on its own connection. An attempt that fails leaves the link failed with why, until
/// `retry()`, which its owner decides on (`HerdrCoreLinks`). Whatever an attempt brings is taken only while it is the
/// current one, so a late result from an older attempt changes nothing. Its owner closes it: an open link keeps itself
/// while its connection lasts.
@MainActor
@Observable
final class HerdrCoreLink {
    typealias BridgeOpener = @Sendable () async throws -> any HerdrBridgeTransport

    /// A connection whose hello core answered and Remux accepted.
    struct Connected {
        let connection: HerdrCoreConnection
        let hello: HerdrCoreHello
        /// Goes up with each new connection, so whatever was tied to an older one can tell.
        let generation: UInt64
    }

    enum State {
        case idle
        case connecting
        case connected(Connected)
        /// The attempt failed, or its connection ended, for this reason; it stays so until `retry()`.
        case failed(any Error)
    }

    nonisolated static let defaultProgram = "herdr-core"

    private(set) var state = State.idle
    /// The terminals and the layout, from the newest connection's snapshot on. They stay after that connection ends,
    /// until the next one's snapshot, unless its hello names another core.
    private(set) var live: HerdrCoreLive.State?
    /// The agents in `live`'s terminals, as Herdr's desktop knows them; they go with `live` when a hello names another
    /// core.
    private(set) var agents = HerdrCoreAgents()

    /// Called after `state` or `live` changes, for an owner that keeps something of them elsewhere.
    @ObservationIgnored var onChange: (@MainActor () -> Void)?
    /// Hears the agents that became blocked or finished a turn nobody looked at, after `onChange` hears the state that
    /// brought them.
    @ObservationIgnored var onAlert: (@MainActor ([HerdrCoreAgentAlert]) -> Void)?

    @ObservationIgnored private let openBridge: BridgeOpener
    /// The newest attempt's number, which its connection takes as its generation.
    @ObservationIgnored private var attempt: UInt64 = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    /// The core `live` came from.
    @ObservationIgnored private var liveCoreID: String?
    /// The connection `live` came from.
    @ObservationIgnored private var liveGeneration: UInt64?
    /// Where the current connection's layout edits and what a person looks at go, from its subscription on, and that
    /// connection's generation.
    @ObservationIgnored private var following: (generation: UInt64, live: HerdrCoreLive.Following)?
    /// The terminals a person is looking at, as `see(_:)` last said.
    @ObservationIgnored private var looking: Set<String> = []

    init(openBridge: @escaping BridgeOpener) {
        self.openBridge = openBridge
    }

    /// `herdr-core connect` for the default core, with no `HC_SESSION`, as the desktop runs it, found as Remux finds
    /// tmux and Herdr. No locale is forced: `connect` may start the core, whose terminals inherit the environment.
    nonisolated static func command(program: String) -> String {
        RemoteProgramCommand.command(program: program, body: [#"exec "$resolved" connect"#])
    }

    /// The current connection's core and its terminals and layout, once that connection's first read of the layout
    /// has an answer, whatever it is; nil before, and while no connection is current.
    var listed: (core: String, live: HerdrCoreLive.State)? {
        guard case .connected(let connected) = state, liveGeneration == connected.generation, let live,
              live.document != nil || live.documentFailure != nil else { return nil }
        return (connected.hello.core.id, live)
    }

    /// The current connection's layout while it can be edited: its latest read succeeded, so it is the layout core
    /// holds as far as Remux knows; nil otherwise, as the desktop writes only a layout it has read (app `window.rs`
    /// `flush_documents`, `Slot::available`).
    var editableLayout: HerdrCoreLayoutDocument? {
        guard let live = listed?.live, live.documentFailure == nil else { return nil }
        return live.document
    }

    /// Writes `edit`, made in `layout`, on the current connection, in the layout it holds unless another screen's has
    /// overtaken `layout`; `live` follows what came of it. Returns once core has answered, or the connection ended.
    /// Never repeated: a connection that ends first is `.ended`, and the next connection's read says whether core
    /// holds it.
    func write(_ edit: HerdrCoreLayoutDocument.Edit, in layout: HerdrCoreLayoutDocument) async -> HerdrCoreLayoutWrite {
        guard case .connected(let connected) = state, let following, following.generation == connected.generation else {
            return .ended
        }
        return await following.live.write(edit, in: layout)
    }

    /// The terminals a person is looking at now: drawn in front, with the app in front. Each agent among them has its
    /// turn shared as seen with every client, on this connection and the ones after, once per turn while it stays so.
    func see(_ terminals: Set<String>) {
        guard terminals != looking else { return }
        looking = terminals
        following?.live.look(at: terminals)
    }

    /// Pins or unpins `terminal` for every client, as the desktop's `terminal.pin` writes it (app `window.rs`). Whether
    /// core took it; `agents` shows it once core sends the label back, as the desktop does.
    func pin(_ terminal: String, _ pinned: Bool) async -> Bool {
        guard case .connected(let connected) = state, live?.terminals[terminal]?.isLive == true else { return false }
        do {
            try await HerdrCoreLabel.write([HerdrCoreLabel.pinned: pinned ? "1" : ""], on: terminal, over: connected.connection)
            return true
        } catch {
            return false
        }
    }

    /// Opens core, once, from idle.
    func open() {
        guard case .idle = state else { return }
        begin()
    }

    /// Opens core again after a failure.
    func retry() {
        guard case .failed = state else { return }
        begin()
    }

    /// Ends the attempt or the connection, and the link is idle.
    func close() {
        task?.cancel()
        state = .idle
        onChange?()
    }

    private func begin() {
        attempt += 1
        let attempt = attempt
        let previous = task
        state = .connecting
        task = Task {
            // The attempt before has closed its bridge, so an SSH connection that one doubted is never handed on.
            await previous?.value
            await run(attempt)
        }
        onChange?()
    }

    private func run(_ attempt: UInt64) async {
        // Left while it waited for the attempt before: nothing is run on the server, where `connect` could start a core.
        guard isCurrent(attempt) else { return }
        let transport: any HerdrBridgeTransport
        do {
            transport = try await openBridge()
        } catch {
            return fail(attempt, error)
        }
        guard isCurrent(attempt) else { return await transport.close(.finished) }
        let connection = HerdrCoreConnection(transport: transport)
        var failure: any Error = HerdrCoreConnectionError.closed
        do {
            // The subscription and a read of the layout go in the hello's write, so what a person looks at, given
            // here and followed from here on, is in place before the snapshot can come.
            let followed = try await HerdrCoreLive.follow(connection)
            followed.look(at: looking)
            if isCurrent(attempt) { following = (attempt, followed) }
            let hello = try await connection.open()
            if isCurrent(attempt) {
                connected(Connected(connection: connection, hello: hello, generation: attempt))
            }
            for try await state in followed.states where isCurrent(attempt) {
                live = state
                liveCoreID = hello.core.id
                liveGeneration = attempt
                var agents = agents
                let alerts = agents.take(state, core: hello.core, connection: attempt)
                // Set only when it changes, so what follows the agents isn't told of every title.
                if agents != self.agents { self.agents = agents }
                onChange?()
                if !alerts.isEmpty { onAlert?(alerts) }
            }
        } catch {
            failure = error
        }
        if following?.generation == attempt { following = nil }
        // A connection that ended has closed its bridge already; one whose subscription failed closes it here, before
        // anyone hears of the failure.
        await connection.close()
        fail(attempt, failure)
    }

    private func connected(_ connected: Connected) {
        if liveCoreID != connected.hello.core.id {
            live = nil
            agents = HerdrCoreAgents()
        }
        state = .connected(connected)
        onChange?()
    }

    private func fail(_ attempt: UInt64, _ error: any Error) {
        guard isCurrent(attempt) else { return }
        state = .failed(Self.reason(error))
        onChange?()
    }

    /// The attempt still counts: it's the newest, and the link wasn't closed since.
    private func isCurrent(_ attempt: UInt64) -> Bool {
        attempt == self.attempt && !Task.isCancelled
    }

    /// herdr-core's own failures read as core's, not the Herdr TUI's whose bridge carried them.
    private static func reason(_ error: any Error) -> any Error {
        guard case .bridge(.program(let failure))? = error as? HerdrCoreConnectionError else { return error }
        return HerdrCoreProgramFailure(failure)
    }
}

/// herdr-core on the server didn't give Remux a connection.
enum HerdrCoreProgramFailure: Error, Equatable, LocalizedError {
    /// Nothing that can run was found by that name or at that path.
    case notFound
    /// The server's shell found it but couldn't start it, in the shell's words.
    case couldNotStart(String)
    /// `connect` failed and said why, as core's commands do with their output piped (core `cli.rs` `fail`): a kind
    /// such as `unavailable` or `usage`, a message, and a hint for the person, empty when it has none.
    case connect(kind: String, message: String, hint: String)
    /// It failed another way, in its own words; empty when it said nothing.
    case failed(String)

    init(_ failure: RemoteProgramFailure) {
        switch failure {
        case .notFound:
            self = .notFound
        case .couldNotStart(let message):
            self = .couldNotStart(message)
        case .failed(let message):
            if let printed = try? JSONDecoder().decode(Printed.self, from: Data(message.utf8)) {
                self = .connect(kind: printed.error.kind ?? "", message: printed.error.message, hint: printed.error.hint ?? "")
            } else {
                self = .failed(message)
            }
        }
    }

    var errorDescription: String? {
        switch self {
        case .notFound:
            "Remux couldn't find herdr-core on this server."
        case .couldNotStart(let message):
            "Running herdr-core failed: \(message)"
        case .connect(_, let message, let hint):
            // As the desktop shows it (app `hc.rs` `connect_error`).
            hint.isEmpty ? message : "\(message)\n\n\(hint)"
        case .failed(let message):
            message.isEmpty ? "herdr-core failed." : "herdr-core failed: \(message)"
        }
    }

    /// `{"error":{"kind","message","hint"}}`, one line on stderr.
    private struct Printed: Decodable {
        struct Detail: Decodable {
            let kind: String?
            let message: String
            let hint: String?
        }

        let error: Detail
    }
}
