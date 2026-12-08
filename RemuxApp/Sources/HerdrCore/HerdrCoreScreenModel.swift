import Foundation
import GhosttyKit

/// The renderer over one attach's terminal. It outlives the attach, so the last picture stays on screen after the
/// attach ends, until the next attach's terminal has a renderer.
@MainActor
final class HerdrCorePaneSurface: TerminalPaneInputSink {
    let address: String
    let terminal: HerdrRetainedTerminal
    let renderer: TerminalPaneRenderer
    /// The link connection the attach was on (`HerdrCoreLink.Connected.generation`).
    let generation: UInt64
    /// The terminal's grid, core's, which the renderer draws at the phone's cell.
    var grid: (columns: UInt16, rows: UInt16)
    /// Its first frame is in.
    var hasShownFrame = false
    /// Logs each frame the renderer publishes, while latency is traced.
    private var frameTrace: NSKeyValueObservation?

    init(
        address: String,
        terminal: HerdrRetainedTerminal,
        renderer: TerminalPaneRenderer,
        generation: UInt64,
        grid: (columns: UInt16, rows: UInt16)
    ) {
        self.address = address
        self.terminal = terminal
        self.renderer = renderer
        self.generation = generation
        self.grid = grid
        if GhosttyRuntimeTrace.latencyEnabled, let layer = GhosttyIOSurfaceFrame.rendererLayer(in: renderer.view.layer) {
            frameTrace = layer.observe(\.contents, options: [.new]) { _, _ in
                GhosttyRuntimeTrace.latency("herdrCore.frame terminal=\(address)")
            }
        }
    }

    func screenSurface(id: UUID) -> GhosttyManagedSurface {
        renderer.screenSurface(id: id, inputSink: self)
    }

    /// Core takes typed bytes on the stream and answers nothing for them, so the composer's input is delivered once
    /// it is queued there, as all typing is.
    func sendPasteAwaitingCommandCompletion(_ text: String) async -> Bool {
        renderer.inputControlSurface?.sendPaste(text) ?? false
    }

    func sendKeyEventAwaitingCommandCompletion(_ event: GhosttySurfaceKeyEvent) async -> Bool {
        renderer.inputControlSurface?.sendKeyEvent(event) ?? false
    }
}

/// The screen model for one Herdr core session, as `HerdrScreenModel` is for a Herdr TUI one: the session's tabs and
/// terminals as core's layout and records list them, followed live, and one terminal at a time on screen, attached as
/// a typing viewer on the computer's shared core link (`HerdrCoreLinks`), with a renderer over the phone's terminal for
/// it. It reports the domain `TerminalRuntimeState` the root reduces.
///
/// Which terminal is on screen is the phone's own (`HerdrCoreSpaceView`): at first the one last shown in this space,
/// else the first, or the session's own terminal when it is one in no space; then the one picked from the Tabs sheet,
/// the pane map or a swipe, or the one a New Tab started once core lists it; and when the shown one goes, its
/// neighbour. Going to another terminal keeps the one before attached off screen, as the desktop keeps a hidden tab's
/// pane (app `pane_size.rs` `fit_hidden_tabs`), so core keeps the phone's grid for it and its program doesn't redraw,
/// and its picture stays until the next terminal has drawn. A kept terminal takes its program's output as it comes, as
/// the desktop's hidden pane does, so going back to it shows it current, scrolled where it was left, with no request to
/// core. `keptLimit` bounds how many are kept. Only the session on screen, with the app not in the background, has terminals
/// attached: going Home or to another session leaves them all, closing their streams, and so does the app going away,
/// while its link is paused (`HerdrCoreLinks`); coming back attaches the one on screen again on the connection kept, at
/// once, while the link subscribes again.
///
/// A program that exits or is killed on screen moves the screen to its neighbour, as the desktop removes its pane; a
/// session with no terminal left says why. A stream that ended otherwise waits for core's listing, as the desktop's
/// does: a kept terminal keeps its last picture, without input, until core lists its new program, and attaches again
/// then. A connection that drops is the link's: while the link comes back by itself (`HerdrCoreLinks`), the last
/// picture stays without input and the session says it is reconnecting, and the terminal on screen attaches the
/// ordinary way on the new connection, taking the size, as the desktop's panes reattach (app `window.rs`
/// `reconnected`); a link that waits for the person says why. Anything else that ends an attach (core refused it, the
/// renderer failed) keeps the last picture and says why until the person taps Reconnect.
@MainActor
final class HerdrCoreScreenModel {
    let target: SessionTarget
    let sessionInstanceID: UUID
    let terminalScreenAdapter = HerdrCoreTerminalScreenAdapter()

    /// One attach: its pane, and what came of it.
    private final class Attempt {
        let generation: UInt64
        let address: String
        /// The program core listed in the terminal as the attach began; a kept terminal's next one is another. Nil once
        /// core refused the attach as unavailable before the link listed again on return: unknown, so whatever program
        /// the link lists then is attached.
        var pid: UInt32?
        /// Made for a kept terminal's next program, after an attach that waited for it.
        let resumes: Bool
        let pane: HerdrCorePane
        /// Core answered it.
        var isOpen = false
        /// The terminal it shows, once core's picture is in it.
        var terminal: HerdrRetainedTerminal?
        /// That terminal's grid, core's: the grid asked, until the pane says another.
        var grid: (columns: UInt16, rows: UInt16)
        var ending: HerdrCorePane.Ending?
        /// The last renderer made over its terminal, while it lives: the next one waits for it to close, as the pane
        /// admits one at a time. A renderer lives until its close has let the pane go.
        weak var renderer: TerminalPaneRenderer?
        /// Where the screen left its terminal scrolled. The terminal keeps the row; the part of a row was the last
        /// renderer's, and the next one takes it from here.
        var leftAt: GhosttyPaneScrollPosition?
        /// The rows the keyboard gives its program while that program is full screen (`reconcileKeyboardRows`), nil for
        /// the screen's own: each terminal's own, so the one the screen goes to never hears another's.
        var keyboardRows: UInt16?
        /// The rows of history it asked core for.
        let history: Int
        /// Core's whole picture is in its terminal (`HerdrCorePane.Event.pictured`).
        var isPictured = false
        /// The rows of history its terminal held once core's whole picture was in, counted by its first renderer.
        var pictureHistory: UInt64?
        /// A load found core holds nothing older than its terminal does.
        var holdsAllHistory = false
        /// A load for it didn't take the screen: none starts by itself again while it lasts, so a link or a picture
        /// that keeps failing isn't asked again at every return to the top.
        var loadFailed = false

        init(
            generation: UInt64,
            address: String,
            pid: UInt32?,
            resumes: Bool,
            pane: HerdrCorePane,
            grid: (columns: UInt16, rows: UInt16),
            history: Int = HerdrCorePane.historyRows
        ) {
            self.generation = generation
            self.address = address
            self.pid = pid
            self.resumes = resumes
            self.pane = pane
            self.grid = grid
            self.history = history
        }
    }

    /// A load of earlier output for the terminal on screen (`loadEarlierOutput`): a second attach of it with more
    /// history, quiet on its stream (`HerdrCorePane.init(loadingFrom:)`), whose terminal draws off screen at the place the
    /// reader is at, then takes the screen and the keys from the attach on screen, which is left then. Until then the
    /// attach on screen stays as it was, for reading, scrolling and typing; its terminal changing for any other reason
    /// gives the load up (`attempt`).
    private final class Load {
        /// The attach on screen at the tap.
        let base: Attempt
        /// The load's own attach.
        let attempt: Attempt
        /// The rows the terminal on screen held at the tap, its history and screen.
        let heldAtTap: UInt64
        /// A person asked for it, rather than reached the top: its failure is said.
        let isAsked: Bool
        /// Gives the load up if core's whole picture hasn't come `HerdrCoreEarlierOutput.pictureLimit` after core
        /// answered, and once it has, if the load hasn't taken over `HerdrCoreEarlierOutput.screenLimit` after the
        /// screen came to rest (`advanceLoad`).
        var deadline: Task<Void, Never>?
        /// Its terminal's renderer, off screen.
        var surface: HerdrCorePaneSurface?
        /// That renderer is being made.
        var isCreating = false
        /// Where the screen was in the terminal on screen when the reader's place was found in the load's terminal,
        /// which its renderer was scrolled to before its first frame; nil until then.
        var foundFor: GhosttyPaneScreenPlace?
        /// It has asked to take over from the attach on screen, or did.
        var isTakingOver = false

        init(base: Attempt, attempt: Attempt, heldAtTap: UInt64, isAsked: Bool) {
            self.base = base
            self.attempt = attempt
            self.heldAtTap = heldAtTap
            self.isAsked = isAsked
        }
    }

    /// Why a load of earlier output didn't take the screen, for the trace, and for the notice of one a person asked for.
    enum LoadFailure: Equatable {
        case notConnected
        case connectionLost
        case refused(String)
        /// Core's whole picture didn't come: it dropped it, cut it short, or took too long.
        case noPicture
        /// The rows the reader sees weren't found in the load's terminal.
        case placeNotFound
        /// The rows on screen couldn't be read for the reader's place for `HerdrCoreEarlierOutput.screenLimit`: the
        /// program kept drawing them, or showed its alternate screen.
        case unreadable
        case renderer
    }

    /// How many attaches the screen keeps for terminals it left, the least recently left let go first. Each one keeps its
    /// terminal on the phone, which holds up to `HerdrCorePane.scrollbackBytes` of history once its program has printed
    /// that much, and takes whatever its program prints over the link: eight bound both.
    static let keptLimit = 8

    /// What picked a terminal, for the trace.
    enum Pick: String {
        case sheet, map, swipe
        /// An agent opened from a list or a banner.
        case agent
    }

    /// A switch that takes longer than this says where it goes, as a Herdr TUI session's does, and the terminal on
    /// screen attached again on its connection says it is reconnecting.
    static let cueDelay = Duration.milliseconds(500)

    private let session: HerdrCoreSessionID
    private let links: HerdrCoreLinks
    /// Takes what a program copies.
    private let clipboard: TerminalClipboard
    private let onRuntimeStateChange: (TerminalRuntimeStateUpdate) -> Void
    /// Hears the terminal each attach shows, for the next open of the space.
    private let onShown: (String) -> Void
    /// Hears the terminal a person is looking at whenever it changes, nil for none (`lookedAt`).
    private let onLooking: (String?) -> Void
    /// Hears that core took a close the person agreed to that took the session itself off, its space or its terminal
    /// in no space (`RemuxRootModel.leaveClosedSession`), where a session that ended otherwise says so.
    private let onClosed: () -> Void
    /// A close of the session itself the person agreed to, until core answers it: worked out again, it may close less,
    /// so until then a session with nothing to show claims nothing, neither that it closed nor that it ended.
    private var isClosingSession = false
    /// The terminal `onLooking` last heard of.
    private var looked: String?
    /// The terminal this space showed last.
    private var remembered: String?
    /// The terminal on screen or going there, and the order terminals were shown in.
    private(set) var view = HerdrCoreSpaceView()
    /// Terminals whose program ended while attached, on screen or kept, until core lists them finished.
    private var ended: Set<String> = []
    /// Why the last attach ended with its terminal, for the session's screen once none is left.
    private var lastEnd: TerminalDisconnectReason?
    /// Runs while the screen waits for an attach to draw, a switch's or the terminal on screen's again.
    private var cueTimer: Task<Void, Never>?
    /// That wait has taken longer than `cueDelay`.
    private var isCueDue = false
    private var runtime: GhosttyKitRuntime?
    private var settings: TerminalSettings
    /// The theme's colours, which core answers the program's colour queries with.
    private var terminalColors: GhosttyTerminalColors?
    private var reportTracker = TerminalRuntimeStateReportTracker()
    private var stopped = false
    private(set) var isSelected = false
    private var appPhase = GhosttyAppLifecyclePhase.active
    /// Something presented over the terminal keeps it from being read (`setCovered`).
    private var isCovered = false
    private(set) var lastViewport: (size: CGSize, scale: CGFloat)?
    private(set) var measurement: GhosttyTerminalViewportMeasurement?
    /// The rows above the software keyboard while it is up.
    private var keyboardTargetRows: UInt16?
    /// The attach of the terminal on screen or going there. Whatever replaces it but a load's own swap gives the load
    /// up, as the screen left the terminal it was for.
    private var attempt: Attempt? {
        didSet {
            guard let load, attempt !== load.base else { return }
            GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "loadAbandoned", fields: ["terminal": load.base.address])
            self.load = nil
            abandon(load)
        }
    }
    /// A load of earlier output for the terminal on screen, until it takes the screen or is given up.
    private var load: Load?
    /// Attaches of terminals the screen left while the session is on screen, still attached and off screen, the one
    /// left last at the end (`keep`).
    private var kept: [Attempt] = []
    /// The renderer of the terminal on screen; it stays after its attach ends, until the next one has drawn.
    private(set) var surface: HerdrCorePaneSurface?
    /// The renderer of the terminal the screen goes to, drawing its first picture off screen while the one before
    /// stays on screen, as a Herdr TUI tab coming on screen draws its panes (`HerdrScreenModel.showPreparedFrameIfReady`).
    private var incoming: HerdrCorePaneSurface?
    /// Renderers the screen moved on from, each keeping its picture until the screen lets go of its view
    /// (`closeReleasedSurfaces`).
    private var retired: [HerdrCorePaneSurface] = []
    /// The terminal whose renderer is being made.
    private var creating: ObjectIdentifier?
    /// Why the session itself isn't live, until Reconnect: its terminals are gone, an attach failed, or the renderer
    /// did. Why its link isn't is the link's (`linkFailure`).
    private(set) var failure: TerminalDisconnectReason?
    /// Where the screen goes once core lists it: what the last New Tab or split started, until then, or until a person
    /// picks another terminal first.
    private var making: Making?
    /// The terminals New Tab, the splits and the session's making started, until core lists them finished
    /// (`noticeFailedStarts()`).
    private var started: Set<String> = []
    /// The terminal this phone made the session with (`made(with:forget:)`), until core lists it ended, and what
    /// forgets the session should it fail to start.
    private var madeWith: (address: String, forget: () -> Void)?

    private enum Making: Equatable {
        /// New Tab's tab: its first terminal, once core lists one there, whatever core answered the start.
        case tab(String)
        /// A split's terminal, once core answered its start; nil until then.
        case pane(String?)
    }

    /// Takes a use of the server's link now, so the link stays open from the tap on.
    init(
        target: SessionTarget,
        sessionInstanceID: UUID,
        session: HerdrCoreSessionID,
        links: HerdrCoreLinks,
        remembered: String?,
        onShown: @escaping (String) -> Void,
        onLooking: @escaping (String?) -> Void = { _ in },
        onClosed: @escaping () -> Void = {},
        clipboard: TerminalClipboard = .general,
        onRuntimeStateChange: @escaping (TerminalRuntimeStateUpdate) -> Void
    ) {
        self.target = target
        self.sessionInstanceID = sessionInstanceID
        self.session = session
        self.links = links
        self.clipboard = clipboard
        self.remembered = remembered
        self.onShown = onShown
        self.onLooking = onLooking
        self.onClosed = onClosed
        self.onRuntimeStateChange = onRuntimeStateChange
        settings = target.terminalSettings
        terminalScreenAdapter.attach(to: self)
        _ = links.use(target.server.id)
        do {
            runtime = try GhosttyKitRuntime(terminalSettings: target.terminalSettings)
        } catch {
            failure = TerminalDisconnectReason(kind: .runtime, message: "terminal runtime failed to initialize")
            didChange()
            return
        }
        terminalColors = try? runtime?.terminalColors()
        linkChanged()
    }

    private var link: HerdrCoreLink? {
        links.link(target.server.id)
    }

    /// True when the session has ended or its link isn't connected, so the root may replace this model.
    var isDisconnected: Bool {
        failure != nil || !isConnected
    }

    /// The link is connected, so the session's terminals can be attached.
    var isConnected: Bool {
        if case .connected? = link?.state { true } else { false }
    }

    /// The link is connected, and the terminal on screen, if any, is attached on its connection or isn't being
    /// attached there, so what the screen shows is live as far as it goes.
    var isConnectionReady: Bool {
        isConnected && !isReconnecting
    }

    /// Why the link failed, while it waits for the person: it never connected, or what failed is theirs to fix. Nil
    /// while it comes back by itself, and once it connects again, however it was opened.
    var linkFailure: TerminalDisconnectReason? {
        guard case .failed(let error)? = link?.state, !links.isReconnecting(target.server.id) else { return nil }
        return Self.reason(linkFailedWith: error, on: target.server)
    }

    /// The session lost the connection its picture came from and is coming back: the link is coming back by itself
    /// (`HerdrCoreLinks.isReconnecting`), or it is back and the terminal on screen attaches on the new connection, once
    /// that lists, until it has drawn. The terminal on screen attached again on the connection it was drawn from, as on
    /// return, says so too once core has taken `cueDelay` to answer, as one that died while the app was away never
    /// does. The last picture stays meanwhile, without input.
    var isReconnecting: Bool {
        guard failure == nil else { return false }
        guard case .connected(let connected)? = link?.state else { return links.isReconnecting(target.server.id) }
        guard isSelected, let surface else { return false }
        guard surface.generation != connected.generation else { return isReattaching && isCueDue }
        guard let attempt, attempt.generation == connected.generation else { return true }
        return attempt.ending == nil
    }

    /// The terminal on screen is attached again on the connection it was drawn from, when the app comes back to the
    /// front or the session back on screen, and core hasn't answered yet.
    private var isReattaching: Bool {
        guard let surface, let attempt, attempt.address == surface.address, attempt.generation == surface.generation
        else { return false }
        return attempt.ending == nil && !attempt.isOpen
    }

    // MARK: - The link

    /// The server's link changed: its listing moves the screen where the session's terminals now are, and a connection
    /// attaches. A failure is the link's to say (`linkFailure`), or to come back from.
    func linkChanged() {
        guard !stopped else { return }
        if case .connected? = link?.state { follow() }
        reconcile()
    }

    /// Takes the session's tabs as core lists them now, less the terminals whose program ended while attached.
    private func follow() {
        guard let listed = link?.listed else { return }
        let listing = HerdrCoreListing(core: listed.core, live: listed.live, home: link?.home)
        ended.formIntersection(listed.live.terminals.live.map(\.address))
        let tabs = listed.core == session.core ? sessionTabs(in: listing) : []
        view.follow(
            tabs.map { tab in
                HerdrCoreSpaceView.Tab(
                    id: tab.id,
                    name: tab.name,
                    terminals: tab.terminals.filter { !ended.contains($0) },
                    panes: tab.panes.filter { !ended.contains($0) }
                )
            },
            lastShown: remembered
        )
        showMade()
        noticeFailedStarts()
    }

    /// Goes to what New Tab or a split started, once core lists it: New Tab's among all its tab's terminals, as one a
    /// desktop floated is still the one started. Whether it went.
    @discardableResult
    private func showMade() -> Bool {
        let made: String? = switch making {
        case .tab(let tab): view.tabs.first { $0.id == tab }?.terminals.first
        case .pane(let address?): view.index(of: address) == nil ? nil : address
        case .pane(nil), nil: nil
        }
        guard let made else { return false }
        making = nil
        view.show(made)
        GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "made", fields: ["terminal": made])
        return true
    }

    /// A space's tabs, called as the desktop calls them; a terminal in no space is one tab of its own.
    private func sessionTabs(in listing: HerdrCoreListing) -> [HerdrCoreSpaceView.Tab] {
        switch session.place {
        case .space(let id):
            guard let space = listing.spaces.first(where: { $0.id == id }) else { return [] }
            return space.tabs.enumerated().map { index, tab in
                HerdrCoreSpaceView.Tab(
                    id: tab.id, name: tab.name.isEmpty ? String(index + 1) : tab.name, terminals: tab.terminals, panes: tab.panes
                )
            }
        case .terminal(let address):
            guard listing.terminal(at: session.place, lastShown: nil) != nil else { return [] }
            return [HerdrCoreSpaceView.Tab(id: nil, name: record(address).map(Self.name) ?? address, terminals: [address])]
        }
    }

    /// Attaches the terminal the screen wants, after leaving any other: on a new connection once it lists, when another
    /// is picked, when the session comes on screen, the app back in front included, or when a kept terminal it waits on
    /// has its new program. A session with no terminal left has ended.
    private func reconcileAttach(on connected: HerdrCoreLink.Connected) {
        // Back from the background, at once from what the connection listed before, while the link subscribes again.
        guard failure == nil, runtime != nil, let listed = link?.lastListed else { return }
        guard let wanted = view.shown else {
            // Only the current subscription's listing says a session has none: one opened during a return has none
            // shown until the link lists again.
            guard let live = link?.listed?.live else { return }
            if live.closed.contains(session.place) {
                // A close carried out took the session off (`HerdrCoreLive.State.closed`), as the desktop takes a space
                // off once it closes it, its programs asked to end.
                return leaveClosed()
            }
            if isClosingSession {
                if let attempt { leave(attempt) }
                return
            }
            failure = lastEnd ?? Self.listsNoTerminal
            if let attempt { leave(attempt) }
            return
        }
        guard isAttachable else { return }
        // The screen's size comes with its first layout, which attaches then.
        guard let measurement else { return }
        // The terminal the screen goes back to leaves the kept ones before the one it leaves joins them, so keeping that
        // one never lets it go at the limit.
        let back = kept.firstIndex { $0.address == wanted }.map { kept.remove(at: $0) }
        if let attempt, attempt.address != wanted { keep(attempt) }
        if let back { return restore(back) }
        var restarted = false
        if let attempt {
            // As the desktop reattaches a pane whose terminal has a program again (app `window.rs` `tend_terminals`),
            // which only the current subscription can say.
            let record = link?.listed?.live.terminals[wanted]
            restarted = attempt.ending != nil && record?.isLive == true && record?.pid != nil && record?.pid != attempt.pid
            guard attempt.generation != connected.generation || restarted else { return }
        }
        start(wanted, pid: listed.live.terminals[wanted]?.pid, resumes: restarted, on: connected, measurement: measurement)
    }

    /// Leaves an attach: its stream closes now, and its picture stays until the next terminal has drawn; one not on
    /// screen yet goes.
    private func leave(_ attempt: Attempt) {
        if self.attempt === attempt { self.attempt = nil }
        kept.removeAll { $0 === attempt }
        if let incoming, incoming.terminal === attempt.terminal {
            self.incoming = nil
            close(incoming.renderer)
        }
        Task { await attempt.pane.detach() }
    }

    /// Takes the screen off an attach but keeps it attached, off screen (`HerdrCorePane.hide()`): its picture stays
    /// until the next terminal has drawn, one not on screen yet goes, and the attach kept longest goes past
    /// `keptLimit`. One whose stream ended has nothing to keep.
    private func keep(_ attempt: Attempt) {
        guard attempt.ending == nil else { return leave(attempt) }
        if self.attempt === attempt { self.attempt = nil }
        if let incoming, incoming.terminal === attempt.terminal {
            self.incoming = nil
            close(incoming.renderer)
        }
        if let shown = surface, shown.terminal === attempt.terminal, let scrolled = shown.renderer.managedSurface?.scrollState {
            attempt.leftAt = GhosttyPaneScrollGeometry.position(for: scrolled)
        }
        attempt.pane.hide()
        kept.removeAll { $0 === attempt }
        kept.append(attempt)
        while kept.count > Self.keptLimit {
            leave(kept[0])
        }
        GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "kept", fields: [
            "terminal": attempt.address, "kept": "\(kept.count)",
        ])
    }

    /// Puts a kept attach back on screen: core is credited what came while it was off and hears the phone's grid and
    /// keys again, which change nothing on core while its grid is still the phone's; its terminal, as it was left,
    /// gets a renderer, unless the one on screen is still its own.
    private func restore(_ attempt: Attempt) {
        self.attempt = attempt
        attempt.pane.show()
        updatePane()
        GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "restored", fields: [
            "terminal": attempt.address, "kept": "\(kept.count)",
        ])
        // A picture still on its way makes its renderer once it is in (`handle`).
        guard let terminal = attempt.terminal else { return }
        remembered = attempt.address
        onShown(attempt.address)
        // Still on screen, scrolled where it was, or still being made for it.
        guard surface?.terminal !== terminal, creating != ObjectIdentifier(terminal) else {
            attempt.leftAt = nil
            return
        }
        guard let last = attempt.renderer else { return createRenderer(over: terminal, for: attempt) }
        retired.removeAll { $0.renderer === last }
        close(last)
        last.close { [weak self] in self?.createRenderer(over: terminal, for: attempt) }
    }

    /// Lets go of the kept attaches the session no longer keeps: all of them once it isn't on screen or the app is in
    /// the background, as the size goes back when the phone leaves; those whose connection isn't the link's now; and
    /// those of terminals the session no longer lists.
    private func releaseKept() {
        var connection: UInt64?
        if case .connected(let connected)? = link?.state { connection = connected.generation }
        for attempt in kept where !isAttachable || attempt.generation != connection || view.index(of: attempt.address) == nil {
            leave(attempt)
        }
    }

    private func start(
        _ address: String,
        pid: UInt32?,
        resumes: Bool,
        on connected: HerdrCoreLink.Connected,
        measurement: GhosttyTerminalViewportMeasurement
    ) {
        // A terminal not read yet has the screen's own rows until its program is seen.
        let geometry = paneGeometry(measurement, for: nil)
        let pane = HerdrCorePane(
            connection: connected.connection,
            offersAutomaticInput: connected.hello.offersAutomaticInput,
            address: address,
            geometry: geometry,
            display: display(measurement),
            copies: settings.allowProgramsToCopy
        )
        let attempt = Attempt(
            generation: connected.generation,
            address: address,
            pid: pid,
            resumes: resumes,
            pane: pane,
            grid: (geometry.columns, geometry.rows)
        )
        self.attempt = attempt
        Task { [weak self] in
            async let run: Void = pane.run()
            for await event in pane.updates {
                self?.handle(event, of: attempt)
            }
            await run
        }
        updatePane()
    }

    private func handle(_ event: HerdrCorePane.Event, of attempt: Attempt) {
        guard !stopped else { return }
        if let load, load.attempt === attempt { return handleLoad(event, of: load) }
        guard self.attempt === attempt else { return handleKept(event, of: attempt) }
        switch event {
        case .opened:
            attempt.isOpen = true
        case .terminal(let terminal, let columns, let rows):
            attempt.terminal = terminal
            attempt.grid = (columns, rows)
            lastEnd = nil
            remembered = attempt.address
            onShown(attempt.address)
            createRenderer(over: terminal, for: attempt)
        case .pictured:
            attempt.isPictured = true
            countPictureHistory(of: attempt)
            reconcileEarlierOutput()
            return
        case .resized(let columns, let rows):
            attempt.grid = (columns, rows)
            attachedSurface?.grid = (columns, rows)
            attachedSurface?.renderer.refreshInteractionState()
            updatePane()
            reconcileProgramKeyboardRows()
            didChange()
            return
        case .changed:
            // The terminal's history and where a scroll goes follow its output, as a tmux pane's do with each change
            // (`TmuxTerminalSession.handleActivePaneChanged`); a program entering or leaving the alternate screen
            // changes nothing else the screen shows.
            attachedSurface?.renderer.refreshInteractionState()
            reconcileProgramKeyboardRows()
            countPictureHistory(of: attempt)
            reconcileEarlierOutput()
            // A load waiting to read the screen's rows, which the program was drawing, reads them again.
            advanceLoad()
            return
        case .copied(let text):
            // As the desktop writes its clipboard, without a notice (app `terminal.rs` `ingest`).
            _ = clipboard.write(text)
            return
        case .ended(let ending):
            attempt.ending = ending
            // A load can't take over from an attach that ended; a dropped connection takes it too, which it says.
            if let load {
                if ending == .lost { failLoad(load, .connectionLost) } else { endLoad(load) }
            }
            switch ending {
            case .detached, .lost:
                // The link says what happened to the connection.
                break
            case .closed(let end):
                lastEnd = Self.reason(programEnded: end)
                // A program that exited or was killed is gone now; a stream that ended otherwise, as a kept
                // program's loss ends it, waits for core's listing (app `window.rs` `terminal_ended`).
                if let end, Self.finalEnds.contains(end.reason) { ended.insert(attempt.address) }
            case .refused(let refusal) where refusal.kind == "finished" || refusal.kind == "not_found":
                // Gone between being listed and being attached, as the desktop's pane goes (`terminal.rs` `attached`).
                lastEnd = Self.reason(attachRefused: refusal)
                ended.insert(attempt.address)
            case .refused(let refusal) where refusal.kind == "unavailable" && link?.listed == nil:
                // Attached on return from the listing before: the link's listing says whether the terminal waits for
                // its next program, and attaches it again if it lists one.
                attempt.pid = nil
            case .refused(let refusal) where refusal.kind == "unavailable" && isBetweenPrograms(attempt.address):
                // A kept terminal waiting for its next program: core lists it when it has one.
                break
            case .refused(let refusal):
                failure = Self.reason(attachRefused: refusal)
            case .undrawable:
                failure = TerminalDisconnectReason(kind: .runtime, message: "The terminal couldn't be drawn.")
            }
            follow()
        }
        reconcile()
    }

    /// What a kept attach says while it is off screen. A program that exits or is killed there is gone at once, as on
    /// screen; a stream that ended otherwise is let go, and the next visit attaches the ordinary way. A program's copy
    /// goes to the phone's clipboard, as the desktop takes one from a hidden tab (app `terminal.rs` `ingest`).
    private func handleKept(_ event: HerdrCorePane.Event, of attempt: Attempt) {
        guard kept.contains(where: { $0 === attempt }) else { return }
        switch event {
        case .opened:
            attempt.isOpen = true
        case .terminal(let terminal, let columns, let rows):
            attempt.terminal = terminal
            attempt.grid = (columns, rows)
        case .pictured:
            attempt.isPictured = true
        case .resized(let columns, let rows):
            attempt.grid = (columns, rows)
        case .changed:
            break
        case .copied(let text):
            _ = clipboard.write(text)
        case .ended(let ending):
            attempt.ending = ending
            kept.removeAll { $0 === attempt }
            GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "keptEnded", fields: [
                "terminal": attempt.address, "ending": String(describing: ending),
            ])
            if case .closed(let end?) = ending, Self.finalEnds.contains(end.reason) { ended.insert(attempt.address) }
            follow()
            reconcile()
        }
    }

    /// A live terminal with no program: a kept one between programs.
    private func isBetweenPrograms(_ address: String) -> Bool {
        link?.live?.terminals[address].map { $0.isLive && $0.pid == nil } ?? false
    }

    /// Before any terminal has drawn, the kept terminal the screen opened on while core waits to start its next
    /// program, which core attaches only once it has one; until that one draws, the screen shows the session's tabs
    /// and panes as it does while a terminal that has drawn waits, so a person can go elsewhere meanwhile.
    var awaitedTerminal: String? {
        guard isConnected, failure == nil, surface?.hasShownFrame != true, let wanted = view.shown else { return nil }
        let resuming = attempt.map { $0.address == wanted && $0.resumes } ?? false
        return isBetweenPrograms(wanted) || resuming ? wanted : nil
    }

    /// Attaches what the screen wants, and tells the screen. Only the session on screen has terminals attached, while
    /// the app isn't in the background: otherwise it leaves them all, and keeps its last picture.
    private func reconcile() {
        if !isAttachable, let attempt { leave(attempt) }
        releaseKept()
        if case .connected(let connected)? = link?.state { reconcileAttach(on: connected) }
        reconcileCue()
        reconcileActivity()
        didChange()
    }

    // MARK: - Moving around

    /// Goes to a terminal of the session at once, as a tmux or Herdr TUI session does for each swipe. A terminal passed
    /// on the way is left as soon as the next one is picked, like any other the screen no longer wants. The terminal
    /// on screen, tapped or picked again, takes the size back, as a click in the desktop's pane does (`HerdrCorePane`).
    /// Going to another terminal before core lists the one a New Tab started keeps the screen where it went.
    func show(_ address: String, by pick: Pick) {
        guard !stopped, view.index(of: address) != nil else { return }
        if address == view.shown, address == surface?.address, let attempt, attempt.address == address, attempt.ending == nil {
            return touch(attempt)
        }
        making = nil
        view.show(address)
        GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "pick", fields: ["terminal": address, "by": pick.rawValue])
        reconcile()
    }

    /// Core hears the phone's grid again, with the keyboard's rows as they are now.
    private func touch(_ attempt: Attempt) {
        reconcileKeyboardRows()
        attempt.pane.touched()
    }

    /// The screen goes to another terminal than the one it shows.
    var isSwitching: Bool {
        guard let drawn = surface?.address, let wanted = view.shown else { return false }
        return drawn != wanted
    }

    /// The tab a switch goes to, said once it has taken longer than `cueDelay`, so a quick one, whose pick
    /// is its own feedback, shows nothing in between. A move to another terminal of the tab on screen says nothing, as
    /// a Herdr TUI session's move between panes doesn't.
    var switchingCue: String? {
        guard isCueDue, let wanted = view.shown, let index = view.index(of: wanted),
              surface.flatMap({ view.index(of: $0.address) }) != index
        else { return nil }
        return view.tabs[index].name
    }

    /// Times the cue from the moment the screen starts waiting for an attach to draw, a switch's or the terminal on
    /// screen's again, until the wait ends: the switching cue says where a switch goes, and `isReconnecting` says the
    /// terminal on screen is coming back. A switch to another terminal on the way keeps the time of the first.
    private func reconcileCue() {
        guard isSwitching || isReattaching else {
            cueTimer?.cancel()
            cueTimer = nil
            isCueDue = false
            return
        }
        guard cueTimer == nil, !isCueDue else { return }
        cueTimer = Task { [weak self] in
            try? await Task.sleep(for: Self.cueDelay)
            guard !Task.isCancelled, let self, !self.stopped else { return }
            self.cueTimer = nil
            self.isCueDue = true
            self.didChange()
        }
    }

    /// The record core keeps of a terminal.
    func record(_ address: String) -> HerdrCoreTerminal? {
        link?.live?.terminals[address]
    }

    /// The agent in a terminal, as the link knows it.
    func agent(_ address: String) -> HerdrCoreAgent? {
        link?.agents[address]
    }

    /// The terminal a person is looking at: drawn in front, live, in the session on screen with the app in front, as
    /// the desktop counts a terminal in a pane of its active window (app `window.rs` `share_seen`). A picture kept from
    /// before, while the screen switches or the session reconnects, isn't the terminal now; nor is one under a sheet,
    /// a preview or a picker, which a person can't read (labels.md: "really in front of someone").
    var lookedAt: String? {
        guard isSelected, appPhase == .active, !isCovered, failure == nil, isAttached, let surface, surface.hasShownFrame
        else { return nil }
        return surface.address
    }

    /// The home folder of the session's computer, once its core said it (`HerdrCoreLink.home`).
    var home: String? {
        link?.home
    }

    /// The layout's tree of one of the session's tabs.
    func layoutRoot(ofTab id: String?) -> HerdrCoreLayoutDocument.Node? {
        guard let id, case .space(let spaceID) = session.place else { return nil }
        return link?.live?.document?.spaces.first { $0.id == spaceID }?.tabs.first { $0.id == id }?.root
    }

    // MARK: - Renaming

    /// What renaming one of the space's tabs starts with, while the layout can be written and holds the tab, or this
    /// phone is placing it: its name, the one it is being given while it is placed, as the layout may hold it unnamed
    /// meanwhile (a Herdr window that adopted its terminal first); and its number as the automatic name an empty one
    /// gives it (app `model.rs` `tab_name`).
    func renameField(ofTab id: String?) -> TerminalRenameField? {
        guard let id, case .space(let spaceID) = session.place else { return nil }
        let placing = link?.placing.lazy.compactMap { place -> String? in
            switch place {
            case .space(spaceID, _, _, id): ""
            case .tab(id, let name, spaceID, _): HerdrCoreLayoutDocument.trimmed(name)
            default: nil
            }
        }.first
        if let placing, let index = view.tabs.firstIndex(where: { $0.id == id }) {
            return TerminalRenameField(name: placing, placeholder: String(index + 1), allowsEmpty: true)
        }
        guard let space = editableSpace, let index = space.tabs.firstIndex(where: { $0.id == id }) else { return nil }
        return TerminalRenameField(name: space.tabs[index].name, placeholder: String(index + 1), allowsEmpty: true)
    }

    /// What renaming the space starts with, while the layout can be written and holds the space, or this phone is
    /// placing it: its name, the one it is being given while it is placed, as for a tab; and the automatic name an
    /// empty one gives it, its first terminal's folder (app `model.rs` `space_name`).
    var spaceRenameField: TerminalRenameField? {
        guard case .space(let id) = session.place, link?.listed?.core == session.core, let listed = link?.listed else {
            return nil
        }
        let placing = link?.placing.lazy.compactMap { place -> String? in
            if case .space(id, let name, _, _) = place { HerdrCoreLayoutDocument.trimmed(name) } else { nil }
        }.first
        guard let name = placing ?? editableSpace?.name else { return nil }
        let automatic = HerdrCoreListing(core: listed.core, live: listed.live, home: link?.home).spaces.first { $0.id == id }?.automaticName
        return TerminalRenameField(name: name, placeholder: automatic ?? "", allowsEmpty: true)
    }

    /// Renames one of the space's tabs, as the desktop's `tab.rename` does; false when it isn't offered.
    @discardableResult
    func renameTab(_ id: String, to name: String) -> Bool {
        guard renameField(ofTab: id) != nil else { return false }
        return afterPlacing { $0.write(.renameTab(id: id, name: name)) }
    }

    /// Renames the space, as the desktop's `space.rename` does; false when it isn't offered.
    @discardableResult
    func renameSpace(to name: String) -> Bool {
        guard spaceRenameField != nil, case .space(let id) = session.place else { return false }
        return afterPlacing { $0.write(.renameSpace(id: id, name: name)) }
    }

    /// The session's space in the layout as it can be written; nil for a terminal's session, and while the layout
    /// can't be written or doesn't hold the space, as one whose terminals' labels made it.
    private var editableSpace: HerdrCoreLayoutDocument.Space? {
        guard case .space(let id) = session.place, link?.listed?.core == session.core else { return nil }
        return link?.editableLayout?.spaces.first { $0.id == id }
    }

    /// Carries out an edit of the layout once this phone's placements have core's answer (`HerdrCoreLink.placed()`),
    /// at once while none is pending, with what that says: a split then finds its pane under the id core holds it by,
    /// which another screen may have given it, and an edit is made in a layout no placement's conflict reads past.
    /// True while it waits; not carried out if the screen has stopped by then.
    private func afterPlacing(_ act: @escaping (HerdrCoreScreenModel) -> Bool) -> Bool {
        guard let link, !link.placing.isEmpty else { return act(self) }
        Task { [weak self] in
            await link.placed()
            guard let self, !self.stopped else { return }
            _ = act(self)
        }
        return true
    }

    /// The link writes the edit, made in the layout shown; the screen says what kept it from the layout. Whether it
    /// went to the link.
    @discardableResult
    private func write(_ edit: HerdrCoreLayoutDocument.Edit) -> Bool {
        guard let link, let layout = link.editableLayout else { return false }
        Task { [weak self] in
            let outcome = await link.write(edit, in: layout)
            GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "layoutWrite", fields: ["outcome": "\(outcome)"])
            guard let self, !self.stopped, let message = Self.message(outcome) else { return }
            self.terminalScreenAdapter.presentFailure(message)
        }
        return true
    }

    /// What the screen says of an edit that didn't reach the layout: a layout changed elsewhere in the desktop's words
    /// (app `window.rs` `documents_updated`), and core's refusal in its own. Nothing for the rest: an edit that changes
    /// nothing has nothing to say, an unanswered write shows in the layout once core's next change brings it, an ended
    /// connection says so itself, and a place gone is gone from the screen.
    nonisolated static func message(_ outcome: HerdrCoreLayoutWrite) -> String? {
        switch outcome {
        case .changedElsewhere: "Layout changed elsewhere. The other screen's layout is shown."
        case .refused(let refusal): "Herdr core didn't save the layout: \(refusal.message)"
        case .written, .unchanged, .notFound, .unanswered, .ended: nil
        }
    }

    // MARK: - New tabs

    /// The session makes tabs: a space's does; a terminal in no space has no space to put one in.
    var makesTabs: Bool {
        if case .space = session.place { true } else { false }
    }

    /// New Tab: a terminal starts in a new tab of the space, as the desktop's `tab.new` starts one (app `window.rs`
    /// `new_tab`, `spawn`), at the phone's grid, where the terminal on screen is now, and the layout gets the tab, named
    /// `name` (empty: called by its number), after the tab on screen (`HerdrCoreLink.place`). The start goes once, and
    /// the screen goes to the terminal once core lists it in its tab, on this connection or the next, unless a person
    /// went to another terminal first; core's refusal is shown. False, and nothing is asked, then or later, while the
    /// session can't ask core: its link isn't connected and listed, which the screen says, in the Tabs sheet when it is
    /// open, as the sheet keeps New Tab; or the screen isn't measured yet.
    @discardableResult
    func newTab(named name: String = "") -> Bool {
        guard !stopped, case .space(let space) = session.place, let measurement else { return false }
        guard let link, link.listed?.core == session.core else {
            GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "newTab", fields: ["asked": "false"])
            terminalScreenAdapter.presentFailure("No tab was made: not connected to Herdr core.")
            return false
        }
        let tab = HerdrCoreLayoutDocument.freshID("tb")
        let after = view.shown.flatMap(view.index(of:)).flatMap { view.tabs[$0].id }
        making = .tab(tab)
        GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "newTab", fields: ["tab": tab])
        make(newTerminal(in: space, tab: tab, from: view.shown, measurement), at: .tab(id: tab, name: name, space: space, after: after))
        return true
    }

    /// Split right or down: a terminal starts in a new pane beside the one on screen, as the desktop's `pane.split`
    /// starts one (app `window.rs` `split`) in that pane's tab, at the phone's grid, where the terminal on screen is
    /// now, and the layout gets the pane (`HerdrCoreLink.place`). The start goes once, and the screen goes to the
    /// terminal once core answers with it and lists it, unless a person went to another terminal first. False, and
    /// nothing is asked, then or later, while the session can't ask core, as for New Tab; or while the terminal on
    /// screen has no pane of the layout to split, which the screen says too: as the desktop splits only a pane of its
    /// tree, not a terminal floating over one, nor one its labels alone place. While this phone is placing a terminal,
    /// the split waits for core's answer (`afterPlacing`), then splits the terminal that was on screen at the tap, in
    /// its folder; the screen goes to the new pane unless the person went elsewhere since the tap, as for any split.
    @discardableResult
    func split(_ axis: HerdrCoreLayoutDocument.Edit.Axis) -> Bool {
        guard !stopped, case .space = session.place, measurement != nil else { return false }
        guard let link, link.listed?.core == session.core else {
            GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "split", fields: ["asked": "false"])
            terminalScreenAdapter.presentFailure("No pane was made: not connected to Herdr core.")
            return false
        }
        let shown = view.shown
        let before = making
        making = .pane(nil)
        return afterPlacing { $0.split(axis, beside: shown, else: before) }
    }

    /// `before`: where the screen was to go before the tap, which it goes again if nothing is split.
    private func split(_ axis: HerdrCoreLayoutDocument.Edit.Axis, beside shown: String?, else before: Making?) -> Bool {
        var target: (tab: String, pane: String)?
        if let shown, case .space(let space) = session.place, let layout = link?.editableLayout {
            target = Self.pane(of: shown, in: space, layout)
        }
        guard case .space(let space) = session.place, let measurement, let link, let target else {
            if making == .pane(nil) { making = before }
            guard let link, measurement != nil else { return false }
            GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "split", fields: ["asked": "false", "pane": "none"])
            terminalScreenAdapter.presentFailure(link.editableLayout == nil
                ? "No pane was made: this computer's Herdr layout isn't available."
                : "No pane was made: this terminal isn't in a pane of the Herdr layout.")
            return false
        }
        GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "split", fields: ["pane": target.pane, "axis": axis.rawValue])
        make(
            newTerminal(in: space, tab: target.tab, from: shown, measurement),
            at: .split(pane: target.pane, axis: axis, container: HerdrCoreLayoutDocument.freshID("s"))
        )
        return true
    }

    /// The pane showing `terminal` in a tab of space `space`, and that tab: the first in the tabs' order, as the desktop
    /// finds a terminal's pane (`model.rs` `pane_of`).
    private static func pane(of terminal: String, in space: String, _ layout: HerdrCoreLayoutDocument) -> (tab: String, pane: String)? {
        for tab in layout.spaces.first(where: { $0.id == space })?.tabs ?? [] {
            if let pane = tab.root.pane(of: terminal) { return (tab.id, pane) }
        }
        return nil
    }

    /// The size a new space's terminal starts at (`HerdrCoreLink.newSpace`): the phone's grid and display, so its program
    /// starts at the size its screen's attach asks for, as the desktop starts a new space's at its pane's.
    struct NewSpaceSize {
        let grid: (columns: UInt16, rows: UInt16)
        let display: HerdrCoreDisplay

        /// What a Herdr core screen measured as `measurement`, with the colours `colors`, asks for (`paneGeometry`,
        /// `display`) while its program is on the main screen, as a new shell is.
        init(_ measurement: GhosttyTerminalViewportMeasurement, colors: GhosttyTerminalColors?) {
            grid = (measurement.controlViewport.columns, measurement.controlViewport.rows)
            display = HerdrCoreDisplay(colors: colors, cell: measurement.cellMetrics)
        }
    }

    /// The size a space made while this session is on screen, at terminal area `area`, starts at; nil unless the
    /// screen is measured at that area.
    func newSpaceSize(at area: (size: CGSize, scale: CGFloat)) -> NewSpaceSize? {
        guard let measurement, let lastViewport, lastViewport == area else { return nil }
        return NewSpaceSize(measurement, colors: terminalColors)
    }

    /// A terminal for tab `tab` of the space, as the desktop starts one (`spawn`) from `terminal`'s pane, at the phone's
    /// grid and display.
    private func newTerminal(
        in space: String, tab: String, from terminal: String?, _ measurement: GhosttyTerminalViewportMeasurement
    ) -> HerdrCoreNewTerminal {
        let geometry = paneGeometry(measurement, for: nil)
        return HerdrCoreNewTerminal(
            space: space,
            tab: tab,
            folder: newTerminalFolder(in: space, from: terminal),
            grid: (geometry.columns, geometry.rows),
            display: display(measurement)
        )
    }

    /// Starts `terminal`, then puts it where `place` says (`HerdrCoreLink.place`), and says what kept it from there:
    /// core's refusal of the start (`answered(_:at:)`), and what didn't reach the layout (`message(_:)`). A terminal that
    /// runs is placed even if the session closed meanwhile, as the person asked for it there.
    private func make(_ terminal: HerdrCoreNewTerminal, at place: HerdrCoreLayoutDocument.Edit.Place) {
        guard let link else { return }
        let starting = link.run(terminal)
        Task { [weak self] in
            let run = await starting.value
            GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "run", fields: ["outcome": "\(run)"])
            self?.answered(run, at: place)
            guard case .started(let address) = run, let written = await link.place(address, in: place).value else { return }
            GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "placed", fields: ["terminal": address, "layout": "\(written)"])
            guard let self, !self.stopped, let message = Self.message(written) else { return }
            self.terminalScreenAdapter.presentFailure(message)
        }
    }

    /// What core answered a start: a split's terminal is gone to once listed; a refusal is said. One core may start yet
    /// (`HerdrCoreRunOutcome.isHolderUnanswered`) is taken as no answer: New Tab's tab shows once core lists it.
    private func answered(_ run: HerdrCoreRunOutcome, at place: HerdrCoreLayoutDocument.Edit.Place) {
        guard !stopped else { return }
        switch run {
        case .started(let address):
            started.insert(address)
            if making == .pane(nil), case .split = place {
                making = .pane(address)
                if showMade() { reconcile() }
            }
            noticeFailedStarts()
        case .refused where run.isHolderUnanswered, .unanswered:
            if making == .pane(nil) { making = nil }
        case .refused(let refusal):
            if making == .pane(nil) { making = nil }
            terminalScreenAdapter.presentFailure("Herdr core didn't start the terminal: \(refusal.message)")
        }
    }

    /// The terminal the session was made with on this phone (`HerdrCoreLink.newSpace`), given once the session is saved:
    /// one that fails to start is said and taken out as New Tab's is, and where that leaves the session nothing to
    /// show, `forget` forgets the session, as a closed space is forgotten (`RemuxRootModel.leaveClosedSession`).
    func made(with address: String, forget: @escaping () -> Void) {
        guard !stopped else { return }
        started.insert(address)
        madeWith = (address, forget)
        noticeFailedStarts()
    }

    /// A terminal New Tab, a split or the session's making started that core lists finished: one whose program exited
    /// with an error within 2 s of starting failed to start, and the screen says so with the last line it wrote, as the
    /// desktop tells one it started (app `window.rs` `notify_launch_failure`, `launch_failure`): over the terminal on
    /// screen, or, where it was the session's last, under Session Ended, which covers the screen then, at once with
    /// what core lists, its exit code, and with the last line once it is read. Its pane, which may have gone in the
    /// layout before core said it ended, is taken out again, with its tab and space when it leaves them empty, as the
    /// desktop takes out its own (`check_closed`), so the layout doesn't keep it until a desktop opens. That is tidying
    /// alone: whatever comes of it, the screen says nothing.
    private func noticeFailedStarts() {
        guard let link else { return }
        for address in started {
            guard let terminal = record(address), !terminal.isLive else { continue }
            started.remove(address)
            let made = madeWith.flatMap { $0.address == address ? $0 : nil }
            if made != nil { madeWith = nil }
            guard let code = terminal.failedStartCode else { continue }
            // Where it leaves the session nothing to show, the session ended with it: Session Ended says so now, and
            // the session's own takes the session from the library now, whatever comes of the screen or the read.
            let isEnd = view.shown == nil
            if isEnd {
                made?.forget()
                sayEnded(HerdrCoreLink.failedStart(code: code))
            }
            // Made once this phone's placements have core's answer, as any edit of the screen's is (`afterPlacing`),
            // whatever comes of the screen meanwhile.
            Task {
                await link.placed()
                guard let layout = link.editableLayout else { return }
                let written = await link.write(.removeEndedPane(terminal: address), in: layout)
                GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "unplaced", fields: ["terminal": address, "layout": "\(written)"])
            }
            Task { [weak self] in
                let message = await link.failedStart(of: terminal)
                guard let self, let message, !self.stopped else { return }
                let ended = isEnd || self.failure?.kind == .sessionEnded
                GhosttyRuntimeTrace.flowEvent(
                    HerdrCorePane.flow, event: "failedStart", fields: ["terminal": address, "said": ended ? "ended" : "notice"]
                )
                if ended {
                    self.sayEnded(message)
                } else {
                    self.terminalScreenAdapter.presentFailure(message)
                }
            }
        }
    }

    /// Says why the session ended under Session Ended: now, where the screen shows it already, else once it does
    /// (`reconcileAttach`).
    private func sayEnded(_ detail: String) {
        let end = (failure?.kind == .sessionEnded ? failure : nil) ?? lastEnd ?? Self.listsNoTerminal
        lastEnd = TerminalDisconnectReason(kind: .sessionEnded, message: end.message, detail: detail)
        guard failure?.kind == .sessionEnded else { return }
        failure = lastEnd
        didChange()
    }

    /// Where a new terminal of the space starts, as the desktop picks it (app `window.rs` `folder_for`): where
    /// `terminal`, the one it starts from, is now, else the folder the space was made for; nil, where core runs, when
    /// neither is known.
    private func newTerminalFolder(in space: String, from terminal: String?) -> String? {
        let here = terminal.flatMap(record)?.folder
        let made = link?.live?.document?.spaces.first { $0.id == space }?.folder
        return [here, made].lazy.compactMap { $0 }.first { !$0.isEmpty }
    }

    // MARK: - Closing

    /// The close the person is asked about from the Tabs or the Panes, until they answer.
    private(set) var askedClose: HerdrCoreCloseQuestion?

    /// Asks the person before closing `target`, whatever it ends, where the desktop asks only before a space; when it
    /// can't close, the screen says why. Whether it asked.
    @discardableResult
    func askToClose(_ target: HerdrCoreCloseTarget) -> Bool {
        guard let question = closeQuestion(target) else { return false }
        askedClose = question
        didChange()
        return true
    }

    /// The person answered the close asked; agreeing closes it.
    func answerAskedClose(agreed: Bool) {
        guard let question = askedClose else { return }
        askedClose = nil
        if agreed { close(question) }
        didChange()
    }

    /// What closing the session itself asks, from its row in Sessions: its space, or its terminal in no space; nil,
    /// with the screen saying why, when it can't close.
    func sessionCloseQuestion() -> HerdrCoreCloseQuestion? {
        switch session.place {
        case .space(let id): closeQuestion(.space(id))
        case .terminal(let address): closeQuestion(.pane(address))
        }
    }

    /// What closing `target` asks, worked out from what the link lists now; nil, with the screen saying why, when it
    /// can't close, as while the link isn't connected and listed: Close stays offered, so the sheets keep their shape
    /// as a link drops and returns.
    private func closeQuestion(_ target: HerdrCoreCloseTarget) -> HerdrCoreCloseQuestion? {
        let planned = link.flatMap { $0.listed?.core == session.core ? $0.closePlan(target) : nil } ?? .failure(.disconnected)
        switch planned {
        case .success(let plan):
            GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "closeAsked", fields: Self.traceFields(plan))
            guard case .pane(let address) = target, plan.scope == .pane else { return HerdrCoreCloseQuestion(plan: plan) }
            return HerdrCoreCloseQuestion(plan: plan, pane: terminalScreenAdapter.paneTitle(of: address))
        case .failure(let refusal):
            GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "closeRefused", fields: ["refusal": "\(refusal)"])
            if let message = refusal.message { terminalScreenAdapter.presentFailure(message) }
            return nil
        }
    }

    /// Closes what the person agreed to, worked out again first; the screen says what kept it from closing. A close
    /// carried out that takes the session itself off, its space or its terminal in no space, takes the session off the
    /// screen once core takes it (`onClosed`); one worked out again to less, or short of that, leaves the session to say
    /// what came of it as it says any end. The close holds the link until core has answered it, so a session that
    /// leaves the screen meanwhile doesn't cut its kills.
    func close(_ question: HerdrCoreCloseQuestion) {
        let core = session.core
        let server = target.server.id
        let closesSession = question.plan.place == session.place
        if closesSession { isClosingSession = true }
        GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "closeAgreed", fields: Self.traceFields(question.plan))
        _ = links.use(server)
        Task { [weak self, link, links] in
            let outcome = await link?.close(question.plan, on: core) ?? .refused(.disconnected)
            links.release(server)
            var fields = Self.traceFields(question.plan)
            fields["outcome"] = switch outcome {
            case .closed(let carried, let refused): "closed(scope: \(carried.scope), refused: \(refused))"
            default: "\(outcome)"
            }
            GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "closed", fields: fields)
            guard let self, !self.stopped else { return }
            if let message = Self.message(outcome) { self.terminalScreenAdapter.presentFailure(message) }
            // Not one of the session, or one whose state took the session off already.
            guard closesSession, self.isClosingSession else { return }
            self.isClosingSession = false
            // Its state came first: a session still showing something now kept it, as a terminal its labels place in
            // it again.
            if case .closed(let carried, _) = outcome, carried.place == self.session.place, self.view.shown == nil {
                return self.leaveClosed()
            }
            self.linkChanged()
        }
    }

    /// Takes the session off the screen as the person's close took it off core.
    private func leaveClosed() {
        isClosingSession = false
        if let attempt { leave(attempt) }
        for attempt in kept { leave(attempt) }
        GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "sessionClosed", fields: [:])
        onClosed()
    }

    private static func traceFields(_ plan: HerdrCoreClosePlan) -> [String: String] {
        [
            "target": "\(plan.target)",
            "scope": "\(plan.scope)",
            "edit": plan.edit.map { "\($0)" } ?? "none",
            "kills": plan.kills.joined(separator: ","),
            "ends": plan.ends.sorted().joined(separator: ","),
        ]
    }

    /// What the screen says of a close that didn't go as agreed. Nothing for a connection that ended, which says so
    /// itself, nor for a terminal that was gone already.
    nonisolated static func message(_ outcome: HerdrCoreCloseOutcome) -> String? {
        switch outcome {
        case .closed(_, let refused):
            guard let refusal = refused.values.first(where: { $0.kind != "not_found" }) else { return nil }
            return "Herdr core didn't end every program: \(refusal.message)"
        case .grown:
            return "That changed since you were asked, so nothing was closed. Close it again to see what will end."
        case .refused(let refusal):
            return refusal.message
        case .notWritten(let write):
            switch write {
            case .changedElsewhere: return "Layout changed elsewhere, so nothing was closed."
            case .refused(let refusal): return "Herdr core didn't save the layout, so nothing was closed: \(refusal.message)"
            case .notFound, .unchanged, .written: return "Remux couldn't change this layout, so nothing was closed."
            // Asked, and no answer came: nothing is claimed, and core's next listing shows what came of it.
            case .unanswered, .ended: return nil
            }
        case .ended:
            return nil
        }
    }

    /// A terminal as the session names it: its name, else its title as the desktop shows it, else what runs in it.
    static func name(_ terminal: HerdrCoreTerminal) -> String {
        [terminal.name ?? "", HerdrCoreListing.shownTitle(terminal.title), terminal.foreground?.name ?? ""]
            .first { !$0.isEmpty } ?? terminal.address
    }

    // MARK: - What the root wants

    /// Whether the root shows this session; only a shown session has a terminal attached, draws and has the keys.
    func setSelected(_ selected: Bool) {
        guard !stopped, selected != isSelected else { return }
        isSelected = selected
        reconcile()
    }

    /// In the background the session leaves its attach while its link is paused (`HerdrCoreLinks.setActive`), and on
    /// return attaches again the ordinary way, taking the size, while the link subscribes again on the same connection.
    func handleAppLifecyclePhase(_ phase: GhosttyAppLifecyclePhase) {
        guard !stopped else { return }
        appPhase = phase
        updatePane()
        reconcile()
    }

    /// The session is shown and the app isn't in the background, so the terminal on screen may be attached.
    private var isAttachable: Bool {
        isSelected && appPhase != .background
    }

    /// A sheet, a preview or a picker over the terminal, or none: a person can't read the terminal under one, so it
    /// isn't looked at (`lookedAt`) until it is back in front.
    func setCovered(_ covered: Bool) {
        guard !stopped, covered != isCovered else { return }
        isCovered = covered
        didChange()
    }

    /// Live settings: the renderer takes the new appearance in place, core hears the new colours, and the attached
    /// terminal takes a program's copy or not from its next chunk on.
    func applyTerminalSettings(_ settings: TerminalSettings) throws {
        guard !stopped, settings != self.settings else { return }
        let panes = ([attempt, load?.attempt].compactMap { $0 } + kept).map(\.pane)
        guard !settings.hasSameTerminalAppearance(as: self.settings) else {
            self.settings = settings
            for pane in panes { pane.allowCopies(settings.allowProgramsToCopy) }
            return
        }
        try runtime?.applyTerminalSettings(settings)
        self.settings = settings
        for pane in panes { pane.allowCopies(settings.allowProgramsToCopy) }
        terminalColors = try? runtime?.terminalColors()
        if let renderer = surface?.renderer, !renderer.isClosing, !renderer.applyTerminalConfiguration(theme: settings.theme) {
            renderer.failPresentation(message: Self.configurationFailureMessage)
        }
        if let load, let made = load.surface, !made.renderer.applyTerminalConfiguration(theme: settings.theme) {
            failLoad(load, .renderer)
        }
        if let lastViewport {
            measurement = nil
            prepareViewport(size: lastViewport.size, scale: lastViewport.scale)
        } else {
            updatePane()
        }
    }

    /// Measures the terminal area: the grid the terminal is asked for, and the renderer's size.
    func prepareViewport(size: CGSize, scale: CGFloat) {
        guard !stopped, let runtime else { return }
        lastViewport = (size, scale)
        guard let measured = try? runtime.measureTmuxViewportLayout(size: size, scale: scale), measured != measurement else {
            return
        }
        measurement = measured
        updatePane()
        reconcile()
    }

    /// The area above the software keyboard, or nil when it is down. A full-screen program gets the rows above it,
    /// as a tmux or Herdr pane's does; anything else keeps its rows and slides.
    func updateKeyboardViewport(_ request: GhosttyKeyboardViewportRequest?) {
        guard !stopped else { return }
        if let request {
            guard let runtime, let viewport = try? runtime.measureTmuxViewport(size: request.size, scale: request.scale)
            else { return }
            keyboardTargetRows = viewport.rows
        } else {
            keyboardTargetRows = nil
        }
        reconcileKeyboardRows()
    }

    /// Gives the pane on screen the keyboard's rows while its program is on the alternate screen, and the screen's own
    /// otherwise, judged when the keyboard moves, a renderer comes, and each chunk is in, as a tmux pane is
    /// (`TmuxTerminalSession.reconcileKeyboardSize`). Acts only on a difference.
    private func reconcileKeyboardRows() {
        guard let attempt, keyboardTargetRows != nil || attempt.keyboardRows != nil else { return }
        let renderer = attachedSurface?.renderer
        let alternate = renderer?.interactionState?.alternateScreen
        // A terminal not read yet is judged once it can be, unless the keyboard is down.
        guard alternate != nil || keyboardTargetRows == nil else { return }
        let wanted = keyboardTargetRows.flatMap { rows in
            alternate == true && rows < (measurement?.controlViewport.rows ?? 0) ? rows : nil
        }
        guard wanted != attempt.keyboardRows else { return }
        attempt.keyboardRows = wanted
        updatePane()
        didChange()
    }

    /// A program's change of screen judges the keyboard's rows only while the terminal is at the phone's grid: while
    /// another client's grid holds it, a RESIZE for the keyboard would take the size with nobody touching the phone.
    private func reconcileProgramKeyboardRows() {
        guard let attempt, let measurement else { return }
        let grid = attempt.grid, phone = paneGeometry(measurement, for: attempt)
        guard grid.columns == phone.columns, grid.rows == phone.rows else { return }
        reconcileKeyboardRows()
    }

    /// Clears what ended the session and attaches again: now on a link that is connected, else once the link,
    /// opened again at once, connects.
    @discardableResult
    func reconnect() -> Bool {
        guard !stopped, runtime != nil else { return false }
        failure = nil
        lastEnd = nil
        if attempt?.ending != nil { attempt = nil }
        links.retry(target.server.id)
        linkChanged()
        return true
    }

    /// Leaves the terminals, kept ones and one a new attach was replacing included, lets the link go, and closes the
    /// renderers.
    func stop(_ reason: TerminalRuntimeStopReason = .sessionEnded) async {
        guard !stopped else { return }
        stopped = true
        if looked != nil { onLooking(nil) }
        cueTimer?.cancel()
        let loading = load
        load = nil
        if let made = loading?.surface { close(made.renderer) }
        loading?.deadline?.cancel()
        let attempts = [attempt, loading?.attempt].compactMap { $0 } + kept
        attempt = nil
        kept.removeAll()
        for surface in [surface, incoming].compactMap({ $0 }) + retired {
            close(surface.renderer)
        }
        surface = nil
        incoming = nil
        retired.removeAll()
        terminalScreenAdapter.invalidate()
        for attempt in attempts {
            await attempt.pane.detach()
        }
        links.release(target.server.id)
        runtime = nil
    }

    // MARK: - What the screen reads

    /// Running from the first picture on: a switch, a kept terminal's wait for its next program, or a reconnect keeps
    /// the picture before on screen without input.
    var runtimePhase: GhosttyTerminalRuntimePhase {
        if let failure = failure ?? linkFailure { return .failed(message: failure.message, reason: failure) }
        return surface == nil ? .starting : .running
    }

    /// The attach of the terminal on screen is live, so typing reaches its program.
    var isAttached: Bool {
        guard let attempt, attempt.ending == nil, let terminal = attempt.terminal else { return false }
        return surface?.terminal === terminal
    }

    var isInputAvailable: Bool {
        isSelected && failure == nil && isAttached
    }

    var presentation: TerminalPanePresentation {
        surface?.renderer.presentation ?? .pending
    }

    /// The grid the terminal on screen is at, core's, which the screen shows at the phone's cell; the phone's own
    /// until a terminal is on screen.
    var grid: (columns: UInt16, rows: UInt16)? {
        if let surface { return surface.grid }
        return measurement.map { paneGeometry($0, for: attempt) }.map { ($0.columns, $0.rows) }
    }

    var stateTraceLabel: String {
        if stopped { return "released" }
        if failure != nil || linkFailure != nil { return "ended" }
        if isReconnecting { return "reconnecting" }
        if isSwitching { return "switching" }
        guard let attempt else { return "waiting" }
        if attempt.ending != nil { return "lost" }
        return surface == nil ? "attaching" : "attached"
    }

    /// The record core keeps of the terminal on screen.
    var shownTerminal: HerdrCoreTerminal? {
        surface.flatMap { record($0.address) }
    }

    /// Where the terminal's program is now, as core last said, for a preview's relative path.
    func paneCurrentDirectory(from surfaceID: UUID) -> @Sendable () async throws -> String {
        guard terminalScreenAdapter.surfaceID == surfaceID, let terminal = shownTerminal else {
            return { throw TerminalPreviewPathError.invalidCurrentDirectory }
        }
        let directory = terminal.foreground.flatMap { $0.cwd.isEmpty ? nil : $0.cwd } ?? terminal.cwd
        guard !directory.isEmpty else { return { throw TerminalPreviewPathError.invalidCurrentDirectory } }
        return { directory }
    }

    /// Where the terminal the screen shows is now (`HerdrCoreTerminal.folder`); nil while it shows none, or core hasn't
    /// said.
    var shownFolder: String? {
        guard let folder = view.shown.flatMap(record)?.folder, !folder.isEmpty else { return nil }
        return folder
    }

    // MARK: - The pane

    /// The grid `attempt`'s pane asks for: the phone's, with the rows the keyboard gives its program while the keyboard
    /// is up. Without an attempt, or with the keyboard down, the phone's own rows.
    private func paneGeometry(
        _ measurement: GhosttyTerminalViewportMeasurement, for attempt: Attempt?
    ) -> HerdrCorePane.Geometry {
        HerdrCorePane.Geometry(
            columns: measurement.controlViewport.columns,
            rows: (keyboardTargetRows == nil ? nil : attempt?.keyboardRows) ?? measurement.controlViewport.rows,
            cell: measurement.cellMetrics
        )
    }

    private func display(_ measurement: GhosttyTerminalViewportMeasurement) -> HerdrCoreDisplay {
        HerdrCoreDisplay(colors: terminalColors, cell: measurement.cellMetrics)
    }

    /// The pane hears the phone's grid, display, and whether it has the keys: the session shown, in front, and live.
    /// The renderer draws the terminal's grid, which takes the phone's once core gives it, at the phone's cell.
    private func updatePane() {
        guard let measurement, let attempt, attempt.ending == nil else { return }
        attempt.pane.update(
            geometry: paneGeometry(measurement, for: attempt),
            display: display(measurement),
            focused: isSelected && appPhase == .active && failure == nil
        )
        if let surface = attachedSurface,
           let metrics = measurement.displayMetrics(columns: UInt32(surface.grid.columns), rows: UInt32(surface.grid.rows)),
           !surface.renderer.updateDisplay(metrics: metrics) {
            surface.renderer.failPresentation(message: Self.configurationFailureMessage)
        }
        // A load's terminal draws off screen at the screen's size too.
        if let made = load?.surface,
           let metrics = measurement.displayMetrics(columns: UInt32(made.grid.columns), rows: UInt32(made.grid.rows)) {
            made.renderer.updateDisplay(metrics: metrics)
        }
    }

    /// The renderer over the live attach's terminal: on screen, or drawing off screen to come on.
    private var attachedSurface: HerdrCorePaneSurface? {
        guard let terminal = attempt?.terminal else { return nil }
        return [incoming, surface].lazy.compactMap { $0 }.first { $0.terminal === terminal }
    }

    // MARK: - Input

    /// Typed bytes the renderer encoded go to the pane on screen while its attach is live.
    private func write(_ bytes: Data, to pane: HerdrCorePane) -> Bool {
        guard isInputAvailable, attempt?.pane === pane else { return false }
        return pane.send(bytes)
    }

    // MARK: - Earlier output

    /// What the top of the terminal on screen offers (`GhosttyManagedSurface.earlierOutput`): a load on its way, or one
    /// a person's scroll to the top starts while core may hold older output than the terminal does, and a step brings
    /// more than a screen of it (`HerdrCoreEarlierOutput.step`), unless one failed on this attach; nothing once core
    /// held all it had (`holdsAll`).
    var earlierOutput: GhosttyEarlierOutput? {
        guard let attempt, let surface, attempt.terminal === surface.terminal, failure == nil else { return nil }
        if load != nil { return .loading }
        guard !attempt.holdsAllHistory, let pictureHistory = attempt.pictureHistory,
              let state = surface.renderer.interactionState?.scrollState,
              !HerdrCoreEarlierOutput.holdsAll(pictureHistory: pictureHistory, asked: attempt.history, screenRows: state.len),
              HerdrCoreEarlierOutput.step(holding: state.total - state.len, screenRows: state.len) != nil
        else { return nil }
        return attempt.loadFailed ? .failed : .offered
    }

    /// The control on the terminal on screen shows what it offers now, and while a load waits for the person's scroll
    /// to stop, the stop goes on with it.
    private func reconcileEarlierOutput() {
        guard let managed = surface?.renderer.managedSurface else { return }
        let offer = earlierOutput
        // The terminal's accessibility action follows the offer (`loadFocusedPaneEarlierOutput`), which the terminal's
        // output changes too, as a program leaves its alternate screen.
        if managed.earlierOutput != offer { terminalScreenAdapter.objectWillChange.send() }
        managed.earlierOutput = offer
        managed.onLoadEarlierOutput = { [weak self] in self?.loadEarlierOutput(asked: $0) }
        managed.onScrollRest = load == nil ? nil : { [weak self] in self?.advanceLoad(rested: true) }
    }

    /// A load of earlier output: a second attach of the terminal on screen asks core for the next step's rows of history
    /// (`Load`). Nothing is asked while the terminal isn't live on the link: for a load a person asked for, the screen
    /// says so; for one a scroll to the top started, the link's own state on screen says enough.
    func loadEarlierOutput(asked: Bool = false) {
        guard !stopped, load == nil, let attempt, let surface, attempt.terminal === surface.terminal,
              let state = surface.renderer.interactionState?.scrollState
        else { return }
        guard isInputAvailable, case .connected(let connected)? = link?.state, connected.generation == attempt.generation
        else {
            GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "load", fields: ["asked": "false"])
            if asked { terminalScreenAdapter.presentFailure(Self.message(.notConnected)) }
            return
        }
        guard let step = HerdrCoreEarlierOutput.step(holding: state.total - state.len, screenRows: state.len) else {
            return didChange()
        }
        let pane = HerdrCorePane(
            connection: connected.connection,
            offersAutomaticInput: connected.hello.offersAutomaticInput,
            address: attempt.address,
            loadingFrom: attempt.pane,
            history: step,
            copies: settings.allowProgramsToCopy
        )
        let loading = Attempt(
            generation: attempt.generation,
            address: attempt.address,
            pid: attempt.pid,
            resumes: false,
            pane: pane,
            grid: attempt.grid,
            history: step
        )
        let load = Load(base: attempt, attempt: loading, heldAtTap: state.total, isAsked: asked)
        self.load = load
        GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "load", fields: [
            "terminal": attempt.address, "history": "\(step)", "held": "\(state.total - state.len)", "requested": "\(asked)",
        ])
        Task { [weak self] in
            async let run: Void = pane.run()
            for await event in pane.updates {
                self?.handle(event, of: loading)
            }
            await run
        }
        didChange()
    }

    /// What the load's attach says before it takes over. Its terminal gets a renderer off screen once core's whole
    /// picture is in it, and the load goes on from there (`advanceLoad`); its copies are the attach on screen's to
    /// take, which gets the same output.
    private func handleLoad(_ event: HerdrCorePane.Event, of load: Load) {
        let loading = load.attempt
        switch event {
        case .opened:
            loading.isOpen = true
            load.deadline = Task { [weak self] in
                try? await Task.sleep(for: HerdrCoreEarlierOutput.pictureLimit)
                guard !Task.isCancelled, let self, self.load === load, loading.terminal == nil else { return }
                GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "loadTimedOut", fields: ["terminal": loading.address])
                self.failLoad(load, .noPicture)
            }
        case .terminal(let terminal, let columns, let rows):
            loading.terminal = terminal
            limitScreenWait(of: load)
            loading.grid = (columns, rows)
            createLoadRenderer(for: load)
        case .pictured:
            loading.isPictured = true
            countPictureHistory(of: loading)
        case .resized(let columns, let rows):
            loading.grid = (columns, rows)
            guard let made = load.surface else { return }
            made.grid = (columns, rows)
            // Its rows flowed again at the new width: the place is found again, on a renderer drawn at that grid.
            redoLoad(load)
        case .changed:
            advanceLoad()
        case .copied:
            break
        case .ended(let ending):
            loading.ending = ending
            switch ending {
            case .detached: endLoad(load)
            case .lost: failLoad(load, .connectionLost)
            case .refused(let refusal): failLoad(load, .refused(refusal.message))
            case .closed, .undrawable: failLoad(load, .noPicture)
            }
        }
    }

    /// Takes the load a step further when it can: once its terminal's renderer is made, it decides whether the load
    /// brought anything older; then, with the screen at rest, finds the reader's place in it and draws its first frame
    /// there, off screen; once that is drawn, with the screen still at that place, the load takes over (`takeOver`).
    /// Called again by whatever it waits on: the program's output, a scroll that stops (`rested`), the renderer's frame.
    private func advanceLoad(rested: Bool = false) {
        guard let load, !load.isTakingOver, load.attempt.terminal != nil, let shown = surface,
              shown.terminal === load.base.terminal, let place = shown.renderer.managedSurface?.screenPlace
        else { return }
        // A person's scroll is waited for as long as it takes; at rest, the terminals and the renderer only for a while,
        // from the scroll's stop.
        guard !place.isMoving else {
            load.deadline?.cancel()
            load.deadline = nil
            return
        }
        if rested || load.deadline == nil { limitScreenWait(of: load) }
        guard let made = load.surface else { return }
        guard let found = load.foundFor else { return findPlace(for: load, in: made, from: shown, at: place) }
        switch made.renderer.presentation {
        case .pending, .awaitingFrame: return
        case .failed: return failLoad(load, .renderer)
        case .ready: break
        }
        guard place.isSamePlace(as: found) else { return redoLoad(load) }
        takeOver(for: load)
    }

    /// The load brought nothing older than the terminal on screen holds, so core holds nothing more: the screen stays
    /// as it is and the strip goes. Otherwise the reader's place is found in it, and its renderer starts there.
    ///
    /// Both terminals are read whole, as text (`HerdrCoreEarlierOutput.Text`): after a width change the same text fills
    /// other rows in each, so neither the rows each holds nor where the reader's are say how much text either holds.
    private func findPlace(
        for load: Load,
        in made: HerdrCorePaneSurface,
        from shown: HerdrCorePaneSurface,
        at place: GhosttyPaneScreenPlace
    ) {
        guard let loadedScreen = made.renderer.interactionState, let readingScreen = shown.renderer.interactionState,
              let reading = shown.renderer.managedSurface?.scrollState
        else { return }
        // A program on its alternate screen shows no history, so neither terminal's text says what it holds: the load
        // waits for the screen under it, as long as `advanceLoad` waits.
        guard !loadedScreen.alternateScreen, !readingScreen.alternateScreen else { return }
        let began = GhosttyRuntimeTrace.nowNanos()
        // Rows the program is drawing are read again after its next output.
        guard let heldRows = shown.renderer.rows(from: 0), let loadedRows = made.renderer.rows(from: 0) else { return }
        let held = HerdrCoreEarlierOutput.Text(heldRows), loaded = HerdrCoreEarlierOutput.Text(loadedRows)
        var fields = [
            "terminal": load.base.address, "held": "\(held.count)", "loaded": "\(loaded.count)",
            "heldRows": "\(heldRows.count)", "loadedRows": "\(loadedRows.count)",
            "ms": GhosttyRuntimeTrace.elapsedMilliseconds(from: began),
        ]
        guard loaded.count > held.count else {
            GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "loadedNothingOlder", fields: fields)
            self.load = nil
            load.base.holdsAllHistory = true
            abandon(load)
            return didChange()
        }
        // At the live rows the load's terminal starts at its own, where a renderer before over it may have left it
        // scrolled into its history, as one drawn for the reader's place before the screen went to the live rows. A row
        // past its last is its last as the terminal's scroll finds it, so output after the rows were read shows too.
        var start = GhosttyPaneScrollPosition(row: .max, cellOffset: 0)
        if !place.isAtLiveRows {
            // Output since the tap, which one terminal may have before the other, and a screen, at the wider grid.
            let slack = (max(0, Int(reading.total) - Int(load.heldAtTap)) + Int(reading.len))
                * Int(max(shown.grid.columns, made.grid.columns))
            let found = HerdrCoreEarlierOutput.place(
                of: held, top: Int(place.position.row), screenRows: Int(reading.len), slack: slack, in: loaded
            )
            fields.merge([
                "top": "\(place.position.row)", "slack": "\(slack)", "ms": GhosttyRuntimeTrace.elapsedMilliseconds(from: began),
            ]) { $1 }
            switch found {
            case .none:
                GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "loadPlaceNotFound", fields: fields)
                return failLoad(load, .placeNotFound)
            case .found(let row):
                // The reader's text at the same place on screen: the part of a row above the screen, and the strip
                // above the oldest row where it shows, become the loaded rows above.
                let at = Double(row) + place.position.cellOffset - place.rowsAbove
                let whole = max(0, at.rounded(.down))
                start = GhosttyPaneScrollPosition(row: UInt64(whole), cellOffset: max(0, at - whole))
                fields.merge(["row": "\(row)", "start": "\(at)"]) { $1 }
                GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "loadPlaceFound", fields: fields)
            }
        }
        made.renderer.startScrolled(at: start)
        load.foundFor = place
        made.renderer.prepare()
    }

    /// The screen moved while the load's first frame was drawn for where it was, or its grid changed: the load's
    /// terminal gets a new renderer, which the reader's place is found for again.
    private func redoLoad(_ load: Load) {
        guard self.load === load, let made = load.surface else { return }
        load.surface = nil
        load.foundFor = nil
        GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "loadRedo", fields: ["terminal": load.base.address])
        let runtime = runtime
        // The pane admits one renderer at a time: the next is made once this one has let it go.
        made.renderer.close { [weak self] in
            withExtendedLifetime(runtime) {}
            self?.createLoadRenderer(for: load)
        }
    }

    /// The load's attach takes over from the one on screen, with what that one told core (`HerdrCorePane.takeOver`);
    /// then, with the screen still where the load's terminal was drawn for, its terminal takes the screen and the
    /// keys, and the one on screen is left. Core never goes without the phone's viewer, and the size stays where it was.
    private func takeOver(for load: Load) {
        load.isTakingOver = true
        load.deadline?.cancel()
        load.deadline = nil
        Task { [weak self] in
            guard let heard = await load.base.pane.heard() else { return }
            await load.attempt.pane.takeOver(from: heard)
            self?.finishLoad(load)
        }
    }

    private func finishLoad(_ load: Load) {
        guard !stopped, self.load === load else { return }
        load.isTakingOver = false
        guard let made = load.surface, let shown = surface, shown.terminal === load.base.terminal,
              let place = shown.renderer.managedSurface?.screenPlace, let found = load.foundFor
        else { return }
        // A scroll that began during the hand-over: the load goes on once it stops (`advanceLoad`), at the place found
        // again if it moved.
        guard !place.isMoving else { return }
        guard place.isSamePlace(as: found) else { return redoLoad(load) }
        let base = load.base, loaded = load.attempt
        self.load = nil
        loaded.keyboardRows = base.keyboardRows
        shown.renderer.managedSurface?.onScrollRest = nil
        retired.append(shown)
        surface = made
        attempt = loaded
        // A picture that came on the program's alternate screen is counted now, with its history showing (`findPlace`).
        countPictureHistory(of: loaded)
        leave(base)
        GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "loaded", fields: [
            "terminal": loaded.address, "history": "\(loaded.history)",
            "rows": "\(made.renderer.interactionState.map { $0.scrollState.total - $0.scrollState.len } ?? 0)",
        ])
        updatePane()
        reconcileKeyboardRows()
        reconcile()
    }

    /// A load whose picture is in gives up `HerdrCoreEarlierOutput.screenLimit` from now, unless it takes over first or
    /// a scroll begins, whose stop starts the limit again (`advanceLoad`): whatever it still waits on, the rows on screen
    /// or a renderer, won't come.
    private func limitScreenWait(of load: Load) {
        load.deadline?.cancel()
        load.deadline = Task { [weak self] in
            try? await Task.sleep(for: HerdrCoreEarlierOutput.screenLimit)
            guard !Task.isCancelled, let self, self.load === load, !load.isTakingOver else { return }
            // A scroll that began meanwhile, with nothing else for the load to hear, is waited for: its stop starts
            // the limit again.
            guard self.surface?.renderer.managedSurface?.screenPlace?.isMoving != true else {
                load.deadline = nil
                return
            }
            // With its renderer made and no place found yet, it waited on the rows on screen; otherwise on a renderer.
            let failure: LoadFailure = load.surface != nil && load.foundFor == nil ? .unreadable : .renderer
            GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "loadTimedOut", fields: [
                "terminal": load.base.address, "failure": "\(failure)",
            ])
            self.failLoad(load, failure)
        }
    }

    /// The load didn't take the screen: nothing on screen changes, and the screen says why only for a load a person asked
    /// for; none starts by itself again until the terminal is attached again (`Attempt.loadFailed`).
    private func failLoad(_ load: Load, _ failure: LoadFailure) {
        guard self.load === load else { return }
        GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "loadFailed", fields: [
            "terminal": load.base.address, "failure": "\(failure)",
        ])
        self.load = nil
        load.base.loadFailed = true
        abandon(load)
        if load.isAsked { terminalScreenAdapter.presentFailure(Self.message(failure)) }
        didChange()
    }

    /// What the screen says of a load a person asked for that didn't take the screen.
    nonisolated static func message(_ failure: LoadFailure) -> String {
        switch failure {
        case .notConnected: "Earlier output wasn't loaded: not connected to Herdr core."
        case .connectionLost: "Earlier output wasn't loaded: the connection to Herdr core dropped."
        case .refused(let message): "Earlier output wasn't loaded: \(message)"
        case .noPicture: "Earlier output wasn't loaded: Herdr core didn't send it."
        case .placeNotFound: "Earlier output wasn't loaded: the rows on screen weren't found in it."
        case .unreadable: "Earlier output wasn't loaded: the rows on screen couldn't be read."
        case .renderer: "Earlier output wasn't loaded."
        }
    }

    /// The load ends without a word: the attach it was for ended, or left it.
    private func endLoad(_ load: Load) {
        guard self.load === load else { return }
        self.load = nil
        abandon(load)
        didChange()
    }

    /// Leaves a load's attach and closes its renderer; one still being made closes once made.
    private func abandon(_ load: Load) {
        load.deadline?.cancel()
        if let made = load.surface { close(made.renderer) }
        load.surface = nil
        leave(load.attempt)
    }

    /// The rows of history an attach's terminal held once core's whole picture was in, counted once by a renderer
    /// over it: now, or when its first renderer is made. A picture that ended on the program's alternate screen, which
    /// has no history, holds its history on the screen under it, as core painted it there (`ghostty-vt` `lib.rs`): it is
    /// counted once that screen shows again (`.changed`), or as a load whose picture it was takes the screen.
    private func countPictureHistory(of attempt: Attempt) {
        guard attempt.isPictured, attempt.pictureHistory == nil, let terminal = attempt.terminal else { return }
        let renderer = [surface, incoming, load?.surface].lazy.compactMap { $0 }.first { $0.terminal === terminal }?.renderer
        guard let state = renderer?.interactionState, !state.alternateScreen else { return }
        attempt.pictureHistory = state.scrollState.total - state.scrollState.len
    }

    /// A renderer over a load's terminal, drawn off screen: the reader's place is found in it before its first frame.
    private func createLoadRenderer(for load: Load) {
        let loading = load.attempt
        guard !stopped, self.load === load, !load.isCreating, load.surface == nil, let terminal = loading.terminal,
              let runtime, let measurement,
              let metrics = measurement.displayMetrics(columns: UInt32(loading.grid.columns), rows: UInt32(loading.grid.rows))
        else { return }
        let pane = loading.pane, grid = loading.grid
        load.isCreating = true
        TerminalPaneRenderer.create(
            app: runtime.appHandle,
            terminal: terminal,
            fence: HerdrRendererFence(attachment: pane, terminal: terminal),
            writeInput: { [weak self] bytes in self?.write(bytes, to: pane) ?? false },
            baseConfig: runtime.makeTmuxBaseSurfaceConfig(),
            metrics: metrics,
            theme: settings.theme,
            diagnosticName: "herdr core load terminal=\(loading.address)",
            onRendererFailure: { [weak self] in self?.rendererFailed(terminal) }
        ) { [weak self, runtime] result in
            load.isCreating = false
            guard let self, !self.stopped, self.load === load else {
                if case .success(let renderer) = result { renderer.close { withExtendedLifetime(runtime) {} } }
                return
            }
            switch result {
            case .failure(let error):
                GhosttyRuntimeTrace.diagnostics("herdrCore.loadCreateFailed terminal=\(loading.address) error=\(error)")
                self.failLoad(load, .renderer)
            case .success(let renderer):
                loading.renderer = renderer
                let made = HerdrCorePaneSurface(
                    address: loading.address,
                    terminal: terminal,
                    renderer: renderer,
                    generation: loading.generation,
                    grid: loading.grid
                )
                self.terminalScreenAdapter.makeScreenSurface(for: made)
                renderer.onPresentationChange = { [weak self] in self?.rendererChanged() }
                // The load owns the renderer from here, so a failure closes it (`abandon`).
                load.surface = made
                if !renderer.applyTerminalConfiguration(theme: self.settings.theme) {
                    return self.failLoad(load, .renderer)
                }
                renderer.setSceneActive(self.appPhase == .active)
                self.countPictureHistory(of: loading)
                // Core gave the terminal another grid while the renderer was made at the one before.
                guard loading.grid == grid else { return self.redoLoad(load) }
                self.advanceLoad()
            }
        }
    }

    // MARK: - Renderers

    private func createRenderer(over terminal: HerdrRetainedTerminal, for attempt: Attempt) {
        guard !stopped, self.attempt === attempt, let runtime, let measurement,
              let metrics = measurement.displayMetrics(columns: UInt32(attempt.grid.columns), rows: UInt32(attempt.grid.rows))
        else { return }
        let pane = attempt.pane
        creating = ObjectIdentifier(terminal)
        TerminalPaneRenderer.create(
            app: runtime.appHandle,
            terminal: terminal,
            fence: HerdrRendererFence(attachment: pane, terminal: terminal),
            writeInput: { [weak self] bytes in self?.write(bytes, to: pane) ?? false },
            // As the desktop encodes keys: from the terminal's own modes, which core's first paint sets.
            baseConfig: runtime.makeTmuxBaseSurfaceConfig(),
            metrics: metrics,
            theme: settings.theme,
            diagnosticName: "herdr core terminal=\(attempt.address)",
            onRendererFailure: { [weak self] in self?.rendererFailed(terminal) }
        ) { [weak self, runtime] result in
            guard let self, !self.stopped, self.creating == ObjectIdentifier(terminal), self.attempt === attempt else {
                // The screen went elsewhere meanwhile: a terminal kept and shown again makes its own.
                if let self, self.creating == ObjectIdentifier(terminal) { self.creating = nil }
                if case .success(let renderer) = result {
                    // A kept terminal's next renderer waits for this one to close.
                    attempt.renderer = renderer
                    renderer.close { withExtendedLifetime(runtime) {} }
                }
                return
            }
            self.creating = nil
            self.rendererCreated(result, terminal: terminal, for: attempt)
        }
    }

    private func rendererCreated(
        _ result: Result<TerminalPaneRenderer, TerminalPaneRenderer.CreateError>,
        terminal: HerdrRetainedTerminal,
        for attempt: Attempt
    ) {
        switch result {
        case .failure(let error):
            GhosttyRuntimeTrace.diagnostics("herdrCore.createFailed terminal=\(attempt.address) error=\(error)")
            failure = TerminalDisconnectReason(kind: .runtime, message: "Terminal renderer could not be created. Reconnect to try again.")
        case .success(let renderer):
            attempt.renderer = renderer
            let made = HerdrCorePaneSurface(
                address: attempt.address,
                terminal: terminal,
                renderer: renderer,
                generation: attempt.generation,
                grid: attempt.grid
            )
            terminalScreenAdapter.makeScreenSurface(for: made)
            // Only while the terminal is still at the row it was left at, which output that trims its oldest rows
            // moves.
            if let leftAt = attempt.leftAt {
                attempt.leftAt = nil
                if leftAt.cellOffset > 0, renderer.interactionState?.scrollState.offset == leftAt.row {
                    renderer.startScrolled(at: leftAt)
                }
            }
            renderer.onPresentationChange = { [weak self] in self?.rendererChanged() }
            if !renderer.applyTerminalConfiguration(theme: settings.theme) {
                renderer.failPresentation(message: Self.configurationFailureMessage)
            }
            if surface == nil {
                surface = made
            } else {
                if let incoming { close(incoming.renderer) }
                incoming = made
            }
            countPictureHistory(of: attempt)
            // The grids may have changed while the renderer was made, and the program may be full screen already.
            updatePane()
            reconcileKeyboardRows()
            if incoming === made { renderer.prepare() }
            showIncomingIfReady()
        }
        reconcile()
    }

    /// Puts the next terminal on screen once its first picture is drawn, or once it can't be, so the screen says why;
    /// the renderer before closes then.
    private func showIncomingIfReady() {
        guard let incoming, incoming.terminal === attempt?.terminal else { return }
        switch incoming.renderer.presentation {
        case .pending, .awaitingFrame: return
        case .ready, .failed: break
        }
        if let surface { retired.append(surface) }
        surface = incoming
        self.incoming = nil
        reconcile()
    }

    /// Closes the renderers the screen moved on from once their views can go: the session isn't shown, the view
    /// left the window, or the one on screen now is in it, as a Herdr TUI pane's retired surfaces close
    /// (`HerdrScreenModel.closeReleasedSurfaces`).
    private func closeReleasedSurfaces() {
        let released = retired.filter { old in
            !isSelected || old.renderer.view.window == nil || surface?.renderer.view.window != nil
        }
        guard !released.isEmpty else { return }
        retired.removeAll { old in released.contains { $0 === old } }
        for old in released { close(old.renderer) }
    }

    private func rendererChanged() {
        closeReleasedSurfaces()
        showIncomingIfReady()
        advanceLoad()
        if presentation == .ready, let surface, !surface.hasShownFrame {
            surface.hasShownFrame = true
            GhosttyRuntimeTrace.flowEvent(HerdrCorePane.flow, event: "firstFrame", fields: ["terminal": surface.address])
        }
        didChange()
    }

    private func rendererFailed(_ terminal: HerdrRetainedTerminal) {
        if let load, load.surface?.terminal === terminal { return failLoad(load, .renderer) }
        guard let failed = [surface, incoming].lazy.compactMap({ $0 }).first(where: { $0.terminal === terminal }) else { return }
        failed.renderer.failPresentation(message: Self.rendererFailureMessage)
        didChange()
    }

    /// Only a shown session's renderer is presented. A renderer whose attach ended shows its last picture without a
    /// cursor's focus, as a Herdr TUI pane does while its session isn't online.
    private func reconcileActivity() {
        closeReleasedSurfaces()
        // The next terminal, and a load's, draw their first picture off screen while the app is in front.
        incoming?.renderer.setSceneActive(appPhase == .active)
        load?.surface?.renderer.setSceneActive(appPhase == .active)
        guard let renderer = surface?.renderer else { return }
        renderer.setSceneActive(appPhase == .active)
        renderer.setPresented(isSelected)
        renderer.setFocused(isSelected && failure == nil && isAttached)
    }

    /// The Ghostty app must outlive every surface, so each close keeps it until the surface is freed.
    private func close(_ renderer: TerminalPaneRenderer) {
        let runtime = runtime
        renderer.close { withExtendedLifetime(runtime) {} }
    }

    // MARK: - Reporting

    private func didChange() {
        guard !stopped else { return }
        reconcileEarlierOutput()
        if lookedAt != looked {
            looked = lookedAt
            onLooking(looked)
        }
        terminalScreenAdapter.objectWillChange.send()
        let readiness = terminalScreenAdapter.terminalScreenPresentationProjection.readiness
        var state = TerminalReadinessProjector.runtimeState(readiness)
        // Coming back by itself, the session keeps its last picture and says so until it is back, as a Herdr TUI
        // session does.
        if isReconnecting, state == .connecting { state = .reconnecting(.transportLoss) }
        let source: TerminalRuntimeStateUpdateSource = readiness.phase == .running ? .readiness : .runtime
        guard reportTracker.shouldReport(state: state, source: source) else { return }
        onRuntimeStateChange(TerminalRuntimeStateUpdate(
            workspaceID: target.workspace.id,
            instanceID: sessionInstanceID,
            state: state,
            source: source
        ))
    }

    private static let rendererFailureMessage = "Terminal renderer is unavailable. Reconnect to try again."
    private static let configurationFailureMessage =
        "Terminal renderer could not apply its current configuration. Reconnect to try again."

    // MARK: - Reasons

    /// The program ended: the session's screen says so with core's reason, as the desktop marks the pane
    /// (`terminal.rs`, `[reason]`).
    static func reason(programEnded end: HerdrCoreStreamEnd?) -> TerminalDisconnectReason {
        TerminalDisconnectReason(kind: .sessionEnded, message: "The terminal's program ended", detail: end.map(exitDetail))
    }

    /// The session has no terminal left in core's listing, with nothing else said of why.
    static let listsNoTerminal = TerminalDisconnectReason(kind: .sessionEnded, message: "Herdr core lists no terminal of this session")

    /// Ends a stream gives when its program is gone for good, which the desktop removes the pane for at once
    /// (app `window.rs` `terminal_ended`).
    static let finalEnds: Set<String> = ["exited", "killed", "finished"]

    static func exitDetail(_ end: HerdrCoreStreamEnd) -> String {
        if let code = end.exitCode { return "\(end.reason), code \(code)" }
        if let signal = end.signal { return "\(end.reason), signal \(signal)" }
        return end.reason
    }

    /// As the desktop sorts an attach's refusals (`terminal.rs` `attached`): a terminal gone for good ended; one
    /// core is waiting on, or anything else, is a problem to reconnect from.
    static func reason(attachRefused refusal: HerdrCoreCallError) -> TerminalDisconnectReason {
        switch refusal.kind {
        case "finished", "not_found":
            TerminalDisconnectReason(kind: .sessionEnded, message: refusal.message, detail: refusal.message)
        default:
            TerminalDisconnectReason(kind: .runtime, message: refusal.message, detail: refusal.message)
        }
    }

    /// Why the server's link failed, as the session's screen tells it.
    static func reason(linkFailedWith error: any Error, on server: SavedServer) -> TerminalDisconnectReason {
        if error is HerdrCoreProgramFailure {
            return BackendProblem(herdrCoreError: error).disconnectReason(for: .herdrCore)
        }
        guard let error = error as? HerdrCoreConnectionError else {
            return GhosttyTerminalDisconnectReasonClassifier.transportStartFailure(error)
        }
        let message = error.errorDescription ?? "The connection to Herdr core failed."
        return switch error {
        case .bridge(let bridge): bridge.terminalDisconnectReason(on: server)
        case .closed, .transport, .unresponsive: TerminalDisconnectReason(kind: .transportIO, message: message)
        case .refused, .incompatible: TerminalDisconnectReason(kind: .backendUnavailable(.herdrCore), message: message)
        case .wire: TerminalDisconnectReason(kind: .runtime, message: message)
        }
    }
}
