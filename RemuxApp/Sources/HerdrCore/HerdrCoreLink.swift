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
///
/// While the app is away its owner pauses it: the connection stays, or goes on opening, and core sends nothing on it,
/// since it sends a connection only what it subscribed to and the terminals attached on it (core `server.rs`
/// `heartbeat`, `write_frames`). Resumed, it subscribes again on that connection.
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
        /// The home folder asked in the hello's write, once core answers; nil when it didn't say.
        let home: Task<String?, Never>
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
    /// The terminals and the layout, from the newest snapshot on. They stay after that connection ends, and while the
    /// link is paused, until the next snapshot, unless a new connection's hello names another core.
    private(set) var live: HerdrCoreLive.State?
    /// The agents in `live`'s terminals, as Herdr's desktop knows them; they go with `live` when a hello names another
    /// core.
    private(set) var agents = HerdrCoreAgents()
    /// The home folder of the computer core runs on, as core's own environment has it, which core starts a terminal in
    /// for a caller from afar (core `exec.rs` `folder`) and the desktop takes as its own (app `window.rs` `home`): asked
    /// in each connection's hello write, and again when a new space needs it and that ask didn't say it. Nil until core
    /// said; it stays while the link reaches that core.
    private(set) var home: String?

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
    /// The core `home` came from.
    @ObservationIgnored private var homeCoreID: String?
    /// The subscription `live` came from, and its connection's generation.
    @ObservationIgnored private var liveSubscription: UInt64?
    @ObservationIgnored private var liveGeneration: UInt64?
    /// The current connection's subscription while the link follows core on it: where layout edits and what a person
    /// looks at go, that connection's generation, and the subscription's number. Nil while paused.
    @ObservationIgnored private var following: (generation: UInt64, number: UInt64, live: HerdrCoreLive.Following)?
    /// The number the last subscription took.
    @ObservationIgnored private var subscriptions: UInt64 = 0
    /// The current attempt's connection, from the moment it is made, and the attempt's number.
    @ObservationIgnored private var connection: (generation: UInt64, connection: HerdrCoreConnection)?
    /// The app is away: nothing is followed, and the connection's waits are stopped.
    @ObservationIgnored private var isPaused = false
    /// The current attempt, paused, waiting to follow core again.
    @ObservationIgnored private var waitingToResume: CheckedContinuation<Void, Never>?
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

    /// The current connection's core and its terminals and layout, once its subscription's first read of the layout
    /// has an answer, whatever it is; nil before, while the link is paused until the subscription it then makes has
    /// one, and while no connection is current.
    var listed: (core: String, live: HerdrCoreLive.State)? {
        guard case .connected(let connected) = state, let following, following.generation == connected.generation,
              liveSubscription == following.number, let live,
              live.document != nil || live.documentFailure != nil else { return nil }
        return (connected.hello.core.id, live)
    }

    /// What the current connection listed last: `listed`, and while the link is paused and until the subscription it
    /// makes on return has an answer, the listing before, from which the screen was drawn. A terminal can be attached
    /// from it at once on return, as the desktop reattaches its panes while it subscribes again (app `window.rs`
    /// `reconnected`); core takes the subscription's snapshot and an attach's size each whole, so the subscription
    /// misses none of the attach's changes, whichever core takes first.
    var lastListed: (core: String, live: HerdrCoreLive.State)? {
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

    /// What closing `target` does now, as the desktop would close it, for the person to agree to: on the current
    /// connection's listing, from core 0.1.13 (`HerdrCoreHello.endsSubAgentsWithParent`).
    func closePlan(_ target: HerdrCoreCloseTarget) -> Result<HerdrCoreClosePlan, HerdrCoreCloseRefusal> {
        guard case .connected(let connected) = state, let live = listed?.live else { return .failure(.disconnected) }
        guard connected.hello.endsSubAgentsWithParent else { return .failure(.needsNewerCore(version: connected.hello.version)) }
        return Result { () throws(HerdrCoreCloseRefusal) in try HerdrCoreClosePlan(target, in: live, home: home) }
    }

    /// Closes what the person agreed to on `core`, worked out again on the current connection as it then holds the
    /// terminals and the layout (`HerdrCoreLive.Following.close`). Returns once core has answered, or the connection
    /// ended. Never repeated: one the link can't ask now, as it isn't connected and listed, its subscription's first
    /// listing still to come after a return included, is refused as `.disconnected`, with nothing sent then or later;
    /// one the connection ends under is `.ended`, and the next connection's listing says what came of it.
    func close(_ asked: HerdrCoreClosePlan, on core: String) async -> HerdrCoreCloseOutcome {
        guard case .connected(let connected) = state, listed != nil, let following else { return .refused(.disconnected) }
        guard connected.hello.core.id == core else { return .refused(.gone) }
        guard connected.hello.endsSubAgentsWithParent else { return .refused(.needsNewerCore(version: connected.hello.version)) }
        return await following.live.close(asked)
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

    /// Starts `terminal` on the current connection, as the desktop's `terminal.run` does (app `hc.rs` `run`); the task
    /// returns what core answered. The call goes to the connection at once, off the main actor, so it doesn't wait for
    /// the rest of the tap that asked for it, such as the keyboard going down. Sent once, and never again: whether it
    /// ran when no answer came is core's listing's to say, on this connection or the next.
    func run(_ terminal: HerdrCoreNewTerminal) -> Task<HerdrCoreRunOutcome, Never> {
        guard case .connected(let connected) = state else { return Task { .unanswered } }
        let connection = connected.connection
        return Task.detached(priority: .userInitiated) {
            do {
                let started = try await connection.call("terminal.run", terminal, returning: Started.self).value
                return .started(started.address)
            } catch let refusal as HerdrCoreCallError {
                return .refused(refusal)
            } catch {
                return .unanswered
            }
        }
    }

    /// `terminal.run`'s result: the new terminal's record, of which only the address is read.
    private struct Started: Decodable, Sendable {
        let address: String
    }

    /// Puts terminal `address`, started already, in the layout where `place` says, in a pane of its own
    /// (`HerdrCoreLayoutDocument.Edit.place`), as the desktop's command that starts one places its own. Its labels place
    /// it on every screen until then, and for good where it isn't written: nil while there's no layout to write it in.
    /// One whose program ended while it was written is taken out again once core holds it, in the layout then held, as
    /// the desktop takes out a pane whose terminal ended (app `window.rs` `check_closed`); one that ends later is the
    /// screen's to take out (`HerdrCoreScreenModel.noticeFailedStarts`). The task answers what came of it; until core
    /// has answered, it is pending (`placing`, `placed()`).
    func place(_ address: String, in place: HerdrCoreLayoutDocument.Edit.Place) -> Task<HerdrCoreLayoutWrite?, Never> {
        guard let layout = editableLayout else { return Task { nil } }
        let edit = HerdrCoreLayoutDocument.Edit.place(terminal: address, pane: HerdrCoreLayoutDocument.freshID("p"), in: place)
        let writing = Task { () -> HerdrCoreLayoutWrite? in
            let written = await write(edit, in: layout)
            placements[address] = nil
            if written == .written, listed?.live.terminals[address]?.isLive == false, let layout = editableLayout {
                let removed = await write(.removeEndedPane(terminal: address), in: layout)
                GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "unplaced", fields: ["terminal": address, "layout": "\(removed)"])
            }
            return written
        }
        placements[address] = (place, writing)
        return writing
    }

    /// This phone's placements whose write core hasn't answered yet (`place`), by the terminal each places: where it
    /// goes, and the write.
    private var placements: [String: (place: HerdrCoreLayoutDocument.Edit.Place, writing: Task<HerdrCoreLayoutWrite?, Never>)] = [:]

    /// Where this phone's pending placements go. The labels of a terminal being placed list its space and tab
    /// meanwhile; the layout gets them, with the names given, once core takes the write.
    var placing: [HerdrCoreLayoutDocument.Edit.Place] {
        placements.values.map(\.place)
    }

    /// Returns once each placement asked so far, and each asked meanwhile, has core's answer. An edit of the layout
    /// made before then can find it without what is being placed, or be made in a layout that a placement's conflict
    /// then reads past, which the layout drops (`HerdrCoreLive`): a split or a rename waits for this.
    func placed() async {
        while let pending = placements.values.first?.writing {
            _ = await pending.value
        }
    }

    /// The names of the spaces this phone made whose layout write core hasn't answered yet, by space: listed by their
    /// labels meanwhile, each is called by its folder, and its session keeps the name it was given until then.
    var namesBeingWritten: [String: String] {
        placing.reduce(into: [:]) { names, place in
            if case .space(let id, let name, _, _) = place, !name.isEmpty { names[id] = name }
        }
    }

    /// A space made as the desktop's `space.new` makes one (app `window.rs` `new_space`): its terminal starts in
    /// `folder`, followed from a terminal, else in the computer's home folder, labelled with a new space and tab, at
    /// `grid` when given, else at core's own. The start goes to core before this returns where its folder is known: the
    /// one followed, or the home folder core said already. The task answers once core lists the terminal it answered
    /// with: made, while it runs; one listed ended took the space with it, and says why. Meanwhile, and not in front of
    /// it, the layout gets the space after the others, named `name` (empty: called by its folder), made for the folder
    /// it started in, with that one tab (`place`). A start core refused for good in the followed folder, as it refuses a
    /// folder that is gone, goes once more in the home folder, as the desktop's does (`run_following_folder`); each start
    /// goes once, and one core may yet start is unanswered. Nothing is asked, then or later, while the link isn't
    /// connected and listed, or where it needs the home folder and core doesn't say it. A home folder core hasn't said
    /// yet is waited for from the hello's ask, and asked again only when that one didn't say it.
    func newSpace(
        named name: String,
        in folder: String?,
        grid: (columns: UInt16, rows: UInt16)? = nil,
        display: HerdrCoreDisplay? = nil
    ) -> Task<HerdrCoreNewSpace, Never> {
        guard case .connected(let connected) = state, listed != nil else { return Task { .failed(HerdrCoreNewSpace.disconnected) } }
        let space = HerdrCoreLayoutDocument.freshID("sp")
        let tab = HerdrCoreLayoutDocument.freshID("tb")
        let session = HerdrCoreSessionID(core: connected.hello.core.id, place: .space(space))
        func start(in folder: String) -> Task<HerdrCoreRunOutcome, Never> {
            run(HerdrCoreNewTerminal(space: space, tab: tab, folder: folder, grid: grid, display: display))
        }
        let known = folder ?? (homeCoreID == connected.hello.core.id ? home : nil)
        let first = known.map { (folder: $0, start: start(in: $0)) }
        return Task {
            var folder = first?.folder
            var outcome = await first?.start.value
            if outcome == nil || outcome?.isRefusedForGood == true,
               let home = await homeFolder(on: connected), home != folder,
               case .connected(let now) = state, now.generation == connected.generation, listed != nil {
                folder = home
                outcome = await start(in: home).value
            }
            guard let outcome, let folder else {
                guard case .connected(let now) = state, now.generation == connected.generation, listed != nil else {
                    return .failed(HerdrCoreNewSpace.disconnected)
                }
                return .failed("No session was made: Herdr core didn't say where its home folder is.")
            }
            switch outcome {
            case .started(let address):
                // Core lists it as it answers; a connection that ended first leaves the space to the next one's listing,
                // as any space is listed.
                let listedTerminal = await listedTerminal(address, on: connected)
                if let listedTerminal, !listedTerminal.isLive {
                    return .failed(await failedStart(of: listedTerminal) ?? "No session was made: its terminal ended as it started.")
                }
                let placing = place(address, in: .space(id: space, name: name, folder: folder, tab: tab))
                Task {
                    let placed = await placing.value
                    GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "placed", fields: ["terminal": address, "layout": "\(String(describing: placed))"])
                }
                return .made(session, terminal: address, folder: folder)
            case .refused where outcome.isHolderUnanswered, .unanswered:
                return .unanswered(session)
            case .refused(let refusal):
                return .failed("Herdr core didn't start the terminal: \(refusal.message)")
            }
        }
    }

    /// Terminal `address` as `connected` lists it, once it does; nil when that connection ends first.
    private func listedTerminal(_ address: String, on connected: Connected) async -> HerdrCoreTerminal? {
        while case .connected(let now) = state, now.generation == connected.generation {
            if let terminal = listed?.live.terminals[address] { return terminal }
            await withCheckedContinuation { changed in
                withObservationTracking { _ = (state, live) } onChange: { changed.resume() }
            }
        }
        return nil
    }

    /// What a terminal that failed to start says, as the desktop tells one it started (app `window.rs`
    /// `notify_launch_failure`, `launch_failure`): its exit code and the last line its program wrote; nil for one that
    /// didn't fail to start.
    func failedStart(of terminal: HerdrCoreTerminal) async -> String? {
        guard let code = terminal.failedStartCode else { return nil }
        let output = await read(terminal.address, lines: 5)
        let last = output?.split(whereSeparator: \.isNewline).last { !$0.allSatisfy(\.isWhitespace) }
        return Self.failedStart(code: code) + (last.map { ": \($0)" } ?? "")
    }

    /// What core's listing alone says of a terminal that failed to start with `code`, before its last line is read.
    static func failedStart(code: Int32) -> String {
        "Terminal failed to start (exit code \(code))"
    }

    /// `home` for the core on `connected`: as the link knows it, else core's answer to the hello's ask, once it comes;
    /// asked again only when that one didn't say it.
    private func homeFolder(on connected: Connected) async -> String? {
        if homeCoreID == connected.hello.core.id, let home { return home }
        if let home = await connected.home.value { return home }
        guard let asked = try? await Self.askHome(on: connected.connection) else { return nil }
        let home = await Self.home(from: asked)
        took(home, from: connected.hello.core.id)
        return home
    }

    /// Takes `home` while the link reaches the core it came from.
    private func took(_ home: String?, from core: String) {
        guard let home, case .connected(let connected) = state, connected.hello.core.id == core,
              home != self.home || core != homeCoreID
        else { return }
        self.home = home
        homeCoreID = core
        onChange?()
    }

    /// Asks core for its `HOME`, as a program it runs on its computer sees it (`machine.exec`, on every core release
    /// Remux runs on), without waiting for the answer.
    private static func askHome(on connection: HerdrCoreConnection) async throws -> HerdrCoreCall<Ran> {
        try await connection.call("machine.exec", Exec(argv: ["/bin/sh", "-c", #"printf %s "$HOME""#]), returning: Ran.self)
    }

    /// The home folder in core's answer: a path, or nil when core didn't run it, or it printed none.
    private static func home(from call: HerdrCoreCall<Ran>) async -> String? {
        guard let ran = try? await call.value, ran.code == 0, let bytes = Data(base64Encoded: ran.stdout) else { return nil }
        let home = String(decoding: bytes, as: UTF8.self)
        return home.hasPrefix("/") ? home : nil
    }

    private struct Exec: Encodable, Sendable {
        let argv: [String]
    }

    /// `machine.exec`'s result: how the program ended and what it wrote, base64.
    private struct Ran: Decodable, Sendable {
        let code: Int32?
        let stdout: String
    }

    /// The text a terminal shows, with `lines` of history above its screen, as core's `terminal.read` gives it; nil
    /// when core doesn't give it.
    func read(_ address: String, lines: Int) async -> String? {
        guard case .connected(let connected) = state else { return nil }
        let read = try? await connected.connection.call(
            "terminal.read", Read(terminal: address, lines: lines), returning: Text.self
        ).value
        return read?.text
    }

    private struct Read: Encodable, Sendable {
        let terminal: String
        let lines: Int
    }

    private struct Text: Decodable, Sendable {
        let text: String
    }

    /// Opens core, once, from idle.
    func open() {
        guard case .idle = state else { return }
        begin()
    }

    /// Opens core again after a failure, or from idle; one connecting or connected stays as it is.
    func retry() {
        switch state {
        case .idle, .failed: begin()
        case .connecting, .connected: break
        }
    }

    /// Ends the attempt or the connection, and the link is idle.
    func close() {
        task?.cancel()
        waitingToResume?.resume()
        waitingToResume = nil
        state = .idle
        onChange?()
    }

    /// The app went away: the connection stays, or goes on opening, and core sends nothing on it. The subscription
    /// ends, so the terminals and layout stay as they were, and nothing is listed until the link resumes; no wait on
    /// the connection runs out meanwhile. A terminal attached on it is for whoever attached it to leave.
    func pause() {
        guard !isPaused else { return }
        isPaused = true
        connection?.connection.setAppActive(false)
        following?.live.end()
        following = nil
    }

    /// The app is back: on the connection kept, the subscription and a read of the layout go now, and every wait on
    /// it starts over.
    func resume() {
        guard isPaused else { return }
        isPaused = false
        connection?.connection.setAppActive(true)
        waitingToResume?.resume()
        waitingToResume = nil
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
        self.connection = (attempt, connection)
        // Paused while the bridge opened: the hello is answered whenever the app is back, however long it was away.
        if isPaused { connection.setAppActive(false) }
        var failure: any Error = HerdrCoreConnectionError.closed
        do {
            // The subscription and a read of the layout go in the hello's write, so what a person looks at, given
            // here and followed from here on, is in place before the snapshot can come.
            var followed: (number: UInt64, live: HerdrCoreLive.Following)?
            if !isPaused { followed = try await follow(connection, attempt) }
            // And the home folder, which the listing names a space in `~` by, as the desktop does.
            let askedHome = try await Self.askHome(on: connection)
            let hello = try await connection.open()
            if isCurrent(attempt) {
                let home = Task { [weak self] in
                    let home = await Self.home(from: askedHome)
                    self?.took(home, from: hello.core.id)
                    return home
                }
                connected(Connected(connection: connection, hello: hello, generation: attempt, home: home))
            }
            while isCurrent(attempt) {
                if let followed { try await take(followed, from: hello, attempt) }
                // Paused: core sends nothing on the connection until the link resumes and subscribes again. A
                // connection that ended meanwhile fails that subscription.
                await resumed()
                followed = nil
                // Away again before this went on: it waits again, subscribing to nothing.
                if isCurrent(attempt), !isPaused { followed = try await follow(connection, attempt) }
            }
        } catch {
            failure = error
        }
        if following?.generation == attempt { following = nil }
        if self.connection?.generation == attempt { self.connection = nil }
        // A connection that ended has closed its bridge already; one whose subscription failed closes it here, before
        // anyone hears of the failure.
        await connection.close()
        fail(attempt, failure)
    }

    /// Subscribes on `connection` and asks for the layout, and follows core there from now on, unless the link paused
    /// or left the attempt meanwhile, which ends the subscription at once.
    private func follow(
        _ connection: HerdrCoreConnection,
        _ attempt: UInt64
    ) async throws -> (number: UInt64, live: HerdrCoreLive.Following) {
        subscriptions += 1
        let number = subscriptions
        let followed = try await HerdrCoreLive.follow(connection)
        followed.look(at: looking)
        if isCurrent(attempt), !isPaused {
            following = (attempt, number, followed)
        } else {
            followed.end()
        }
        return (number, followed)
    }

    /// Takes the subscription's states while the link follows it: throws what ended the connection, and returns once
    /// the subscription ended, or the attempt was left.
    private func take(
        _ followed: (number: UInt64, live: HerdrCoreLive.Following),
        from hello: HerdrCoreHello,
        _ attempt: UInt64
    ) async throws {
        for try await state in followed.live.states where isCurrent(attempt) && following?.number == followed.number {
            live = state
            liveCoreID = hello.core.id
            liveSubscription = followed.number
            liveGeneration = attempt
            var agents = agents
            let alerts = agents.take(state, core: hello.core, subscription: followed.number)
            // Set only when it changes, so what follows the agents isn't told of every title.
            if agents != self.agents { self.agents = agents }
            onChange?()
            if !alerts.isEmpty { onAlert?(alerts) }
        }
    }

    /// Returns once the link resumes, or the attempt is left.
    private func resumed() async {
        guard isPaused, !Task.isCancelled else { return }
        await withCheckedContinuation { waitingToResume = $0 }
    }

    private func connected(_ connected: Connected) {
        if liveCoreID != connected.hello.core.id {
            live = nil
            agents = HerdrCoreAgents()
        }
        if homeCoreID != connected.hello.core.id {
            home = nil
            homeCoreID = nil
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

/// A new terminal for a tab of a space, started as Herdr's desktop starts one (app `window.rs` `spawn`, `hc.rs`
/// `run`): that computer's own shell, with the desktop's terminal identity, kept through a lost program, and labelled
/// with its space and tab, which places it there on every screen; a desktop with no pane for it adopts it into its
/// layout (`window.rs` `reconcile`, `adopt_layout`). It starts at the grid it will be attached at, and with the display
/// that answers its program's questions until then, when they are known. A core older than these fields ignores the
/// ones it lacks.
struct HerdrCoreNewTerminal: Encodable, Equatable, Sendable {
    struct Size: Encodable, Equatable, Sendable {
        let cols: UInt16
        let rows: UInt16
    }

    /// None: core starts that computer's shell.
    let argv: [String] = []
    /// Nil starts it where core runs.
    let cwd: String?
    let env = ["TERM": "xterm-256color", "COLORTERM": "truecolor", "TERM_PROGRAM": "herdr"]
    let labels: [String: String]
    let keep = true
    /// Nil: core's own, until a client attaches it.
    let size: Size?
    let display: HerdrCoreDisplay?

    /// In tab `tab` of space `space`, unseen as the desktop starts each (`herdr.seen` 0), in `folder`.
    init(space: String, tab: String, folder: String?, grid: (columns: UInt16, rows: UInt16)?, display: HerdrCoreDisplay?) {
        cwd = folder
        labels = [HerdrCoreLabel.space: space, HerdrCoreLabel.tab: tab, HerdrCoreLabel.seen: "0"]
        size = grid.map { Size(cols: $0.columns, rows: $0.rows) }
        self.display = display
    }
}

/// What core answered a `terminal.run`. It is asked once whatever the answer: where none came, and where core
/// refused it after all, its listing says whether the terminal runs (core keeps one whose start it gave up waiting
/// on, `api/run.rs` `start`).
enum HerdrCoreRunOutcome: Equatable, Sendable {
    /// It runs at this address.
    case started(String)
    case refused(HerdrCoreCallError)
    /// No answer came in time, or before the connection ended, or there was no connection to ask on.
    case unanswered

    /// Core refused it for good, with nothing started: a `spawn_failed` that isn't a holder that didn't answer.
    var isRefusedForGood: Bool {
        guard case .refused(let refusal) = self else { return false }
        return refusal.kind == "spawn_failed" && !isHolderUnanswered
    }

    /// Core gave up waiting on the computer to start it and keeps it pending (core `api/run.rs` `run`,
    /// `remote/run.rs` `not_started`): it may run yet, as one with no answer may.
    var isHolderUnanswered: Bool {
        guard case .refused(let refusal) = self else { return false }
        return refusal.kind == "spawn_failed" && refusal.message.contains("the holder did not answer")
    }
}

/// What came of making a space (`HerdrCoreLink.newSpace`).
enum HerdrCoreNewSpace: Equatable, Sendable {
    /// Its terminal, `terminal`, runs as core lists it, in `folder`, and the space is this session; or the connection
    /// ended before core listed it, and the next one's listing says. The layout gets the space meanwhile; where it
    /// can't, the terminal's labels make the space, unnamed.
    case made(HerdrCoreSessionID, terminal: String, folder: String)
    /// Core didn't answer the start, or gave up waiting on the computer to start it and keeps it pending; the start
    /// isn't asked again: core's listing says whether this space came.
    case unanswered(HerdrCoreSessionID)
    /// No space is left, for this reason, in words for the person: nothing was made, or its terminal ended as it
    /// started.
    case failed(String)

    static let disconnected = "No session was made: not connected to Herdr core."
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
