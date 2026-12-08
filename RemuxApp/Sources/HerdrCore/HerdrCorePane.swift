import Foundation
import GhosttyKit
import Synchronization

/// `terminal.attach`'s result in framed mode: the stream's channel, the terminal's record as core read it once the
/// attach was in, and whether the stream takes AUTOMATIC_INPUT frames, absent from a core that has none.
struct HerdrCoreAttached: HerdrCoreAttachReply {
    let channel: UInt32
    let terminal: HerdrCoreTerminal
    let automaticInput: Bool?

    var address: String { terminal.address }

    private enum CodingKeys: String, CodingKey {
        case channel, terminal
        case automaticInput = "automatic_input"
    }
}

/// What a viewer tells core of its display (core `viewers.rs` `Display`): its default colours, which core answers the
/// program's colour queries with, and its cell in device pixels, which it answers size queries with. As the desktop
/// does (app `terminal.rs` `display_update`), all of them go again whenever one changed. Remux reads no cursor colour
/// from its settings, so it sends none, and core keeps what it had (`viewers.rs` `facts`).
struct HerdrCoreDisplay: Encodable, Equatable, Sendable {
    var fg: String?
    var bg: String?
    /// Width and height.
    var cell: [UInt32]?

    init(fg: String? = nil, bg: String? = nil, cell: [UInt32]? = nil) {
        self.fg = fg
        self.bg = bg
        self.cell = cell
    }

    init(colors: GhosttyTerminalColors?, cell: GhosttyTerminalCellDisplayMetrics) {
        fg = colors.map { Self.hex($0.foreground) }
        bg = colors.map { Self.hex($0.background) }
        self.cell = [cell.pixelWidth, cell.pixelHeight]
    }

    private static func hex(_ color: GhosttyTerminalColors.Color) -> String {
        String(format: "#%02x%02x%02x", color.red, color.green, color.blue)
    }
}

/// One attach to a core terminal as an ordinary typing viewer, as Herdr's desktop attaches a pane (app `hc.rs`
/// `attach`, `terminal.rs` `ingest`), with the desktop's 2,000 rows of history. It owns the phone's terminal for it,
/// the stream, and the stream's input route, and ends them together.
///
/// Core sends the terminal's picture first, its history rows and then its screen, and then its program's raw output
/// (core `schema/README.md`, Attach streams; `viewers.rs` `first_paint`). The phone's terminal keeps the history and
/// what scrolls off after it, up to `scrollbackBytes`, and scrolls through it on the phone. Each chunk is fed into the
/// terminal here, off the main thread and in the order it came, and core is credited for it once it is in, so a phone
/// that falls behind holds back this stream alone. The renderer registered over the terminal is woken after each
/// chunk. The terminal is handed to its owner once core's whole picture is in it (`HerdrCorePaintEnd`), so the renderer
/// made for it starts from the screen and never shows history rows where the screen will be; or at `pictureLimit` after
/// core answered, whatever the stream is doing, and the rest of the picture then shows as it arrives.
///
/// The terminal has one size on core, the grid of the typing viewer that typed, resized or focused last (`viewers.rs`
/// `apply_size`), and its program draws for that grid. The phone's terminal is always at core's grid: the attach's,
/// then each grid core gives it, taken between the bytes around it on the stream (`HerdrCoreStreamEvent.resize`). Core
/// hears the phone's grid when it changes and when a person touches the terminal, which makes it core's again, as a
/// click on the desktop's pane does; typing does that by itself on core.
///
/// A pane its owner takes off screen stays attached (`hide()`), as the desktop keeps a hidden tab's pane: core keeps
/// the phone's grid for it until another viewer takes the size, so its program doesn't redraw. It loses the keys, as
/// the desktop blurs a hidden pane (app `terminal.rs` `blur`), and sends core nothing that would make its grid core's
/// again, except on a core without AUTOMATIC_INPUT (0.1.11): there its answers to its program's questions go as DATA,
/// which core counts as typing, so a question can give the phone's grid back to it off screen. What its program prints
/// meanwhile is fed and credited as it comes, as the desktop takes a hidden pane's output (app `terminal.rs` `ingest`),
/// so the terminal is current whenever it is shown again. A stream the link can't carry fast enough is core's to
/// handle, on screen or off: past its 4 MiB queue core drops the backlog and repaints the stream (`wire.rs`
/// `Outbox::data`, `viewers.rs` `output`).
///
/// The terminal answers the program's questions that core leaves to viewers (core `relay.rs`): core's own screen answers
/// what it can and passes the rest on, and in-band size reports (mode 2048) are always a viewer's, since only a viewer
/// knows its pixels. What the terminal writes back goes once the call that fed or resized it has returned, as the
/// terminal's own input and not typing where core takes that (AUTOMATIC_INPUT), so it doesn't make the phone's grid
/// core's, as the desktop sends its own (app `hc.rs` `automatic_input`). It takes no pictures, so it answers no picture
/// question. What the person types goes through the input route, which closes the moment the pane ends however it
/// ends: its owner leaves it, its program ends, or its connection does.
///
/// A program's copy (OSC 52) goes to its owner for the phone's clipboard while the person allows it, by the desktop's
/// rule (`HerdrPaneProducer.copiedText`): the last one of each chunk, as the desktop writes its clipboard after each
/// (app `terminal.rs` `ingest`). A program never reads the phone's clipboard.
///
/// A load of earlier output (`init(loadingFrom:)`) is a second attach of the terminal on screen, with more history, on
/// the same connection while the first stays: core has no call for older rows alone. It attaches at the grid core
/// last heard from the phone, `resumed` exactly when core's grid is another viewer's, so core takes no size from it,
/// and its picture is drawn at core's grid. Until it takes over from the first (`takeOver`) it says nothing on its
/// stream: no size, no focus, no answer to the program (the first answers), and no copy; and its terminal is handed
/// to its owner only with core's whole picture in it, as a picture core dropped never comes.
actor HerdrCorePane: HerdrRendererHost {
    enum Event: Sendable {
        /// Core answered the attach: the stream is open, and its picture is on the way.
        case opened
        /// The terminal, once core's picture is in it, at the grid it has then.
        case terminal(HerdrRetainedTerminal, columns: UInt16, rows: UInt16)
        /// Core's whole picture is in the terminal: at once after `terminal`, or later for a terminal handed over at
        /// `pictureLimit`.
        case pictured
        /// The terminal took another grid core gave it, after its picture.
        case resized(columns: UInt16, rows: UInt16)
        /// A chunk is in the terminal, so what its program shows may have changed, as a full-screen program's start.
        case changed
        /// A program copied text, for the phone's clipboard.
        case copied(String)
        /// Nothing follows.
        case ended(Ending)
    }

    enum Ending: Equatable, Sendable {
        /// Its owner left it.
        case detached
        /// Core ended the stream: the terminal's program ended. Nil when core gave no reason Remux could read.
        case closed(HerdrCoreStreamEnd?)
        /// Core refused the attach, as for a terminal that has finished or is gone.
        case refused(HerdrCoreCallError)
        /// The connection ended, as it does when core doesn't answer the attach in time.
        case lost
        /// The terminal couldn't be made or fed; for a load, core sent no picture to feed it, or didn't answer its
        /// attach in time.
        case undrawable
    }

    /// What core last heard from the phone on a stream, and the grid core gives the terminal.
    struct Heard: Sendable {
        /// The phone's grid as core last heard it.
        let told: Geometry
        /// Core's grid, the terminal's.
        let grid: Geometry
        let display: HerdrCoreDisplay
        let focused: Bool
        /// The stream's picture began with CAN, as core's pictures do since 0.1.22 (`viewers.rs` `paint_state`), so
        /// another of this core's pictures does too.
        let marksPictures: Bool
        /// The phone told core a grid since core last gave one: core hasn't answered it yet.
        let awaitsGrid: Bool

        /// Core's grid is the phone's, or the phone's newest grid is on its way to core, as just after the phone turned:
        /// as far as the phone can tell, the size is its own.
        var leads: Bool { awaitsGrid || grid.hasGrid(of: told) }
    }

    typealias ProducerFactory = @Sendable (_ columns: UInt16, _ rows: UInt16) throws -> any HerdrPaneProducing

    /// A pane's terminal clusters graphemes (mode 2027) from the start, as Herdr's desktop's does with any core and
    /// core's does from 0.1.17 (app `vt.rs`, core `ghostty-vt`: `OPT_MODE_DEFAULT`), so an emoji sequence takes the
    /// cells it takes in core. GhosttyKit's producer has no option for a mode's default, so the mode is set before
    /// anything is fed: core's paint begins with a soft reset, which keeps it; a program's full reset (RIS) turns it off
    /// until the next attach.
    static let defaultProducer: ProducerFactory = { columns, rows in
        let producer = try HerdrPaneProducer(
            columns: columns, rows: rows, scrollbackBytes: HerdrCorePane.scrollbackBytes, images: false, answers: true,
            copies: true
        )
        let result = producer.feed(Array("\u{1b}[?2027h".utf8))
        guard result == GHOSTTY_TERMINAL_PRODUCER_RESULT_OK else { throw HerdrPaneProducer.Failure.create(result) }
        return producer
    }

    /// A grid and the cell, in pixels, its terminal has.
    struct Geometry: Equatable, Sendable {
        let columns: UInt16
        let rows: UInt16
        let cell: GhosttyTerminalCellDisplayMetrics

        /// The same columns and rows, whatever the cell.
        func hasGrid(of other: Geometry) -> Bool {
            columns == other.columns && rows == other.rows
        }
    }

    /// What the phone has now, which core hears once the stream is open: set from any thread, and taken whole by each
    /// application, so the newest always wins whatever order the applications run in.
    private struct Wanted: Sendable {
        var geometry: Geometry
        var display: HerdrCoreDisplay
        var focused = false
        /// Goes up each time a person touches the terminal.
        var touches: UInt64 = 0
        /// The terminal is on screen.
        var shown = true
    }

    /// The trace flow each pane's milestones go to.
    static let flow = "herdrCore.pane"

    /// The rows of history an attach asks core for, as the desktop asks (app `hc.rs` `attach`); a load asks for more.
    static let historyRows = 2_000

    /// The most history the phone's terminal keeps, in bytes of its own pages, the desktop's limit (app `vt.rs`
    /// `SCROLLBACK_MAX_BYTES`): the rows an attach brings and what scrolls off after them, oldest dropped first. That is
    /// 15,000 to 21,000 rows at a phone's 53 columns, and still 2,400 at the 400 a desktop's window can give core, so an
    /// attach's 2,000 rows always fit, where 4 MB keeps fewer than 2,000 from 250 columns on. Pages are taken as rows
    /// come, so a terminal holds that much only once that much output has scrolled off.
    static let scrollbackBytes = 10_000_000

    /// How long after core answers the terminal waits for core's whole picture before it is shown with what came, so the
    /// wait ends whatever the stream does: core sends nothing for a picture its queue can't hold (`wire.rs`
    /// `Outbox::data`, 4 MiB), a picture may end otherwise than `HerdrCorePaintEnd` knows, and output that never stops
    /// keeps a stream from going quiet. Chunks don't put it off; the end of the picture only shows the terminal sooner.
    static let pictureLimit = Duration.seconds(2)

    nonisolated let address: String
    nonisolated let updates: AsyncStream<Event>
    private let continuation: AsyncStream<Event>.Continuation
    private nonisolated let connection: HerdrCoreConnection
    /// The stream's channel while typing may go to it.
    private nonisolated let route = Mutex<UInt32?>(nil)
    private nonisolated let wanted: Mutex<Wanted>
    /// The person allows programs to copy: read before each chunk is fed, as the desktop reads its setting.
    private nonisolated let copies: Atomic<Bool>
    private let makeProducer: ProducerFactory
    /// The connection's hello offers AUTOMATIC_INPUT frames.
    private let offersAutomaticInput: Bool
    /// The terminal's answers go as AUTOMATIC_INPUT, as both the hello and the attach offer it; as DATA otherwise.
    private var answersAutomatically = false
    private var channel: UInt32?
    private var producer: (any HerdrPaneProducing)?
    private var terminal: HerdrRetainedTerminal?
    private var renderer: HerdrRendererSurface?
    /// The phone's terminal's grid, core's, at the phone's cell; nil until the stream opens.
    private var grid: Geometry?
    /// The phone's grid as core last heard it, from the attach or a RESIZE.
    private var told: Geometry?
    /// The touches core has heard of.
    private var toldTouches: UInt64 = 0
    /// The display as core last heard it.
    private var display: HerdrCoreDisplay
    /// Whether core heard the pane has the keys; a stream opens without them.
    private var focused = false
    /// The pane is on screen, as core last heard it.
    private var shown = true
    /// The terminal was handed to the owner.
    private var announced = false
    /// Core's whole picture is in the terminal.
    private var pictured = false
    /// For a load, the grid core gave while its picture was still coming in (`follow`).
    private var heldGrid: (columns: UInt16, rows: UInt16)?
    /// For a load, core gave its terminal another grid than the one it attached at: a viewer acted after the attach.
    private var regridded = false
    /// The stream told core a grid, and core hasn't given one since (`Heard.awaitsGrid`).
    private var awaitsGrid = false
    private var paintEnd = HerdrCorePaintEnd()
    private let pictureLimit: Duration
    /// The rows of history the attach asks for.
    private let history: Int
    /// A load (`init(loadingFrom:)`), not an ordinary attach.
    private let isLoad: Bool
    /// For a load, the pane on screen it loads for, until it has what that pane had told core (`run`): held no longer,
    /// so that pane and its terminal go once the screen leaves them.
    private var source: HerdrCorePane?
    /// For a load, what the pane on screen had told core as the load began.
    private var loading: Heard?
    /// A load that hasn't taken over: it says nothing on its stream.
    private var isQuiet: Bool
    /// Bytes fed so far, for the trace.
    private var fed = 0
    /// The first byte the stream brought.
    private var firstByte: UInt8?
    private var ending: Ending?

    /// `offersAutomaticInput`: the connection's hello offers AUTOMATIC_INPUT frames. `copies`: the person allows
    /// programs to copy.
    init(
        connection: HerdrCoreConnection,
        offersAutomaticInput: Bool,
        address: String,
        geometry: Geometry,
        display: HerdrCoreDisplay,
        copies: Bool,
        pictureLimit: Duration = HerdrCorePane.pictureLimit,
        makeProducer: @escaping ProducerFactory = HerdrCorePane.defaultProducer
    ) {
        self.init(
            connection: connection, offersAutomaticInput: offersAutomaticInput, address: address,
            wanted: Wanted(geometry: geometry, display: display), history: Self.historyRows, source: nil,
            copies: copies, pictureLimit: pictureLimit, makeProducer: makeProducer
        )
    }

    /// A load of `history` rows for the terminal `source`, a pane on the same connection, shows: it attaches with what
    /// `source` has told core once it begins (`heard()`).
    init(
        connection: HerdrCoreConnection,
        offersAutomaticInput: Bool,
        address: String,
        loadingFrom source: HerdrCorePane,
        history: Int,
        copies: Bool,
        makeProducer: @escaping ProducerFactory = HerdrCorePane.defaultProducer
    ) {
        self.init(
            connection: connection, offersAutomaticInput: offersAutomaticInput, address: address,
            // What `source` told core, from the moment the load begins (`run`).
            wanted: Wanted(geometry: Geometry(columns: 0, rows: 0, cell: .init(pixelWidth: 0, pixelHeight: 0, contentScale: 1)), display: HerdrCoreDisplay()),
            history: history, source: source, copies: copies, pictureLimit: Self.pictureLimit, makeProducer: makeProducer
        )
    }

    private init(
        connection: HerdrCoreConnection,
        offersAutomaticInput: Bool,
        address: String,
        wanted: Wanted,
        history: Int,
        source: HerdrCorePane?,
        copies: Bool,
        pictureLimit: Duration,
        makeProducer: @escaping ProducerFactory
    ) {
        self.connection = connection
        self.offersAutomaticInput = offersAutomaticInput
        self.address = address
        self.wanted = Mutex(wanted)
        self.copies = Atomic(copies)
        display = wanted.display
        self.history = history
        self.source = source
        isLoad = source != nil
        isQuiet = source != nil
        self.pictureLimit = pictureLimit
        self.makeProducer = makeProducer
        (updates, continuation) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
    }

    /// Attaches and feeds the stream until it ends; `updates` tells the rest.
    func run() async {
        if let source {
            self.source = nil
            // The pane on screen left meanwhile: there is nothing to load for.
            guard let heard = await source.heard() else { return end(.detached) }
            loading = heard
            wanted.withLock { $0 = Wanted(geometry: heard.told, display: heard.display, focused: heard.focused) }
            focused = heard.focused
        }
        guard let (attachment, asked, resumed) = await attach() else { return }
        let reply = attachment.reply
        // An attach takes the size before core paints (`viewers.rs` `attach`), so the paint is drawn at the grid asked,
        // as the desktop replays it (app `terminal.rs` `attached`). A resumed one takes none, so its paint is drawn at
        // core's grid, which the record core read after the attach gives.
        let painted = resumed
            ? Geometry(columns: reply.terminal.columns, rows: reply.terminal.rows, cell: asked.geometry.cell)
            : asked.geometry
        do {
            let producer = try makeProducer(painted.columns, painted.rows)
            guard resize(producer, to: painted) else {
                throw HerdrPaneProducer.Failure.create(GHOSTTY_TERMINAL_PRODUCER_RESULT_INVALID_INPUT)
            }
            terminal = try producer.retainTerminal()
            self.producer = producer
        } catch {
            await connection.closeChannel(reply.channel)
            return end(.undrawable)
        }
        channel = reply.channel
        // As the desktop decides it for each attach (app `hc.rs` `attach`).
        answersAutomatically = offersAutomaticInput && reply.automaticInput == true
        grid = painted
        told = asked.geometry
        toldTouches = asked.touches
        route.withLock { $0 = reply.channel }
        // What changed while the attach was on its way goes now, the grid before any of the paint is read.
        apply()
        continuation.yield(.opened)
        // A load is handed over with its whole picture or not at all.
        let limit = isLoad ? nil : Task {
            do { try await Task.sleep(for: self.pictureLimit) } catch { return }
            self.announce(by: "limit")
        }
        defer { limit?.cancel() }
        do {
            for try await event in attachment.events {
                switch event {
                case .data(let bytes):
                    take(bytes)
                case .resize(let columns, let rows):
                    follow(columns: columns, rows: rows)
                case .closed(let end):
                    return self.end(.closed(end))
                }
                guard ending == nil else { return }
            }
            end(.detached)
        } catch {
            end(.lost)
        }
    }

    /// Attaches at the phone's grid, and returns the stream with what was asked; nil once the pane has ended. Core paints
    /// for the grid asked. A grid that moved while core answered goes as a RESIZE on the stream once it opens (`apply`),
    /// as any later change does, so the paint for the grid asked is shown while core draws for the new one; the desktop
    /// drops that stream and attaches again (app `terminal.rs` `attached`), which shows nothing for one round trip more.
    ///
    /// A load asks at the grid core last heard from the phone, `resumed` when core's grid was another's then.
    private func attach() async -> (HerdrCoreAttachment<HerdrCoreAttached>, Wanted, resumed: Bool)? {
        // Left before it began: nothing is asked of core.
        guard ending == nil else { return nil }
        let asked = wanted.withLock { $0 }
        let resumed = loading.map { !$0.leads } ?? false
        display = asked.display
        GhosttyRuntimeTrace.flowEvent(Self.flow, event: "attach", fields: [
            "terminal": address, "grid": Self.label(asked.geometry), "history": "\(history)", "resumed": "\(resumed)",
        ])
        let attachment: HerdrCoreAttachment<HerdrCoreAttached>
        do {
            let call = try await connection.attach(
                AttachParams(
                    terminal: address,
                    cols: asked.geometry.columns,
                    rows: asked.geometry.rows,
                    history: history,
                    display: asked.display,
                    resumed: resumed ? true : nil
                ),
                returning: HerdrCoreAttached.self,
                // A load that can't be done changes nothing: the subscription's silence still ends a connection
                // whose path has gone.
                failsAlone: loading != nil
            )
            attachment = try await call.value
        } catch let refusal as HerdrCoreCallError {
            end(.refused(refusal))
            return nil
        } catch is HerdrCoreNoReply {
            end(.undrawable)
            return nil
        } catch {
            end(.lost)
            return nil
        }
        let reply = attachment.reply
        // Left while it was attaching: core opened the stream all the same.
        guard ending == nil else {
            await connection.closeChannel(reply.channel)
            return nil
        }
        GhosttyRuntimeTrace.flowEvent(Self.flow, event: "attached", fields: [
            "terminal": address, "channel": "\(reply.channel)", "asked": Self.label(asked.geometry),
            "record": "\(reply.terminal.columns)x\(reply.terminal.rows)", "now": Self.label(wanted.withLock { $0.geometry }),
        ])
        return (attachment, asked, resumed)
    }

    /// What core has heard from the phone on this stream, with what changed meanwhile told first; nil until the stream
    /// opens and once the pane has ended.
    func heard() -> Heard? {
        apply()
        guard ending == nil, let told, let grid else { return nil }
        // The grid core heard at the phone's cell now, which a new cell alone doesn't tell core.
        return Heard(
            told: Geometry(columns: told.columns, rows: told.rows, cell: grid.cell), grid: grid, display: display,
            focused: focused, marksPictures: firstByte == 0x18, awaitsGrid: awaitsGrid
        )
    }

    /// A load takes over from the pane that showed its terminal, which had told core `heard` and leaves next: from now
    /// on it says what any pane says, starting from what that one had told core.
    ///
    /// Core takes the size from its most recently active typing viewer (`viewers.rs` `apply_size`); once the other
    /// leaves, that is this attach as core recorded it attaching: unresumed, active at its attach with the grid it asked;
    /// resumed, never active, so another viewer's size comes back. Where the size is the phone's and that record
    /// wouldn't keep it, because the load attached `resumed`, the phone's grid changed since, or core gave the terminal
    /// another grid after the attach, so another viewer acted after it and the phone took the size back since, the load
    /// says the phone's grid once, before the other leaves. Otherwise it says nothing: a RESIZE counts as activity, and
    /// would take the size from a desktop used meanwhile.
    func takeOver(from heard: Heard) {
        guard isQuiet, ending == nil, let channel else { return }
        isQuiet = false
        let keeps = loading?.leads == true && told?.hasGrid(of: heard.told) == true && !regridded
        let resizes = heard.leads && !keeps
        toldTouches = wanted.withLock {
            $0.geometry = heard.told
            $0.display = heard.display
            $0.focused = heard.focused
            return $0.touches
        }
        told = heard.told
        display = heard.display
        focused = heard.focused
        if resizes {
            connection.send(.resize(channel, columns: heard.told.columns, rows: heard.told.rows))
        }
        awaitsGrid = resizes
        GhosttyRuntimeTrace.flowEvent(Self.flow, event: "tookOver", fields: [
            "terminal": address, "told": Self.label(heard.told), "core": Self.label(heard.grid), "resize": "\(resizes)",
        ])
    }

    /// Queues typed bytes for the program behind everything queued before them, without waiting; false once the route
    /// has ended, or before it opens.
    nonisolated func send(_ bytes: Data) -> Bool {
        guard let channel = route.withLock({ $0 }) else { return false }
        return connection.send(.data(channel, [UInt8](bytes)))
    }

    /// The phone's grid, display, or whether the pane has the keys changed. Core hears it once the stream is open.
    nonisolated func update(geometry: Geometry, display: HerdrCoreDisplay, focused: Bool) {
        wanted.withLock {
            $0.geometry = geometry
            $0.display = display
            $0.focused = focused
        }
        Task { await apply() }
    }

    /// The person allowed programs to copy, or stopped them, from the next chunk on.
    nonisolated func allowCopies(_ allowed: Bool) {
        copies.store(allowed, ordering: .relaxed)
    }

    /// A person touched the terminal: core hears the phone's grid again, changed or not, once the stream is open.
    nonisolated func touched() {
        wanted.withLock { $0.touches &+= 1 }
        Task { await apply() }
    }

    /// The terminal went off screen: the pane stays attached, without the keys, and takes its output as it comes.
    nonisolated func hide() {
        wanted.withLock { $0.shown = false }
        Task { await apply() }
    }

    /// The terminal is on screen again: core hears what `update` and `touched` gave meanwhile.
    nonisolated func show() {
        wanted.withLock { $0.shown = true }
        Task { await apply() }
    }

    /// Core hears what changed: the display's facts, then the size, as the desktop fits a pane (app `terminal.rs`
    /// `Grid::fit`), and whether the pane has the keys, as the desktop tells it (`render`).
    ///
    /// The size goes when the phone's grid changed, and again after a person touched the terminal, as the desktop
    /// sends its grid on each click in a pane (`terminal.rs`, its left `on_mouse_down`). Either makes the phone's
    /// grid core's (`viewers.rs` `touch`), and the terminal takes it when core says so, as it takes any grid core
    /// gives it. A new cell alone sends no size: the terminal takes it at once, and core hears it in the facts.
    ///
    /// Off screen, the pane has no keys, and its size and touches wait until it is shown: either would make the
    /// phone's grid core's for a terminal nobody on the phone is looking at.
    private func apply() {
        guard ending == nil, let channel, let producer, let grid, let told else { return }
        let wanted = wanted.withLock { $0 }
        if wanted.shown != shown {
            shown = wanted.shown
            GhosttyRuntimeTrace.flowEvent(Self.flow, event: shown ? "shown" : "hidden", fields: ["terminal": address])
        }
        if wanted.display != display, let json = try? JSONEncoder.sortedKeys.encode(wanted.display) {
            display = wanted.display
            connection.send(.facts(channel, [UInt8](json)))
            GhosttyRuntimeTrace.flowEvent(Self.flow, event: "facts", fields: ["terminal": address])
        }
        if wanted.geometry.cell != grid.cell {
            let celled = Geometry(columns: grid.columns, rows: grid.rows, cell: wanted.geometry.cell)
            guard resize(producer, to: celled) else { return end(.undrawable) }
            self.grid = celled
            report(at: celled)
            wake()
        }
        let touched = wanted.touches != toldTouches
        if shown, touched || !wanted.geometry.hasGrid(of: told) {
            self.told = wanted.geometry
            toldTouches = wanted.touches
            connection.send(.resize(channel, columns: wanted.geometry.columns, rows: wanted.geometry.rows))
            awaitsGrid = true
            GhosttyRuntimeTrace.flowEvent(Self.flow, event: "resize", fields: [
                "terminal": address, "grid": Self.label(wanted.geometry), "by": touched ? "touch" : "grid",
            ])
        }
        let focused = shown && wanted.focused
        if focused != self.focused {
            self.focused = focused
            connection.send(.focus(channel, focused: focused))
            GhosttyRuntimeTrace.flowEvent(Self.flow, event: "focus", fields: ["terminal": address, "focused": "\(focused)"])
        }
    }

    /// Core gave the terminal another grid: the phone's terminal takes it before the bytes core sent after it, whoever
    /// gave it, the phone included.
    ///
    /// A load's terminal takes it once core's whole picture is in: core made the picture for the grid of its answer
    /// and sends it on, while the grid reaches the phone by the subscription, ahead of a picture still on its way. A
    /// picture drawn at another grid isn't the terminal on screen's, which took its own at that grid and then the new
    /// grid, so the reader's rows wouldn't be where they are on screen.
    private func follow(columns: UInt16, rows: UInt16) {
        awaitsGrid = false
        if isLoad, let told, columns != told.columns || rows != told.rows { regridded = true }
        if isLoad, !pictured {
            heldGrid = (columns, rows)
            return
        }
        guard let producer, let grid, columns > 0, rows > 0, columns != grid.columns || rows != grid.rows else { return }
        let sized = Geometry(columns: columns, rows: rows, cell: grid.cell)
        guard resize(producer, to: sized) else { return end(.undrawable) }
        self.grid = sized
        GhosttyRuntimeTrace.flowEvent(Self.flow, event: "sized", fields: ["terminal": address, "grid": Self.label(sized)])
        report(at: sized)
        wake()
        if announced { continuation.yield(.resized(columns: columns, rows: rows)) }
    }

    /// The terminal took `geometry`, and wrote a size report if its program asked for them (mode 2048). The report goes
    /// for the grid the phone gave core alone: a grid another viewer gave is that viewer's to report, as the desktop
    /// reports only the size its own pane took (app `terminal.rs` `fit`), and with its own pixels.
    private func report(at geometry: Geometry) {
        guard let producer else { return }
        let report = producer.takeReplies()
        guard let told, geometry.hasGrid(of: told) else { return }
        answer(report)
    }

    /// Why the picture a load waits for won't come whole, if it won't, where core marks its pictures, as the pane on
    /// screen's picture tells (`Heard.marksPictures`): core's picture is the first thing on an attach's stream, and
    /// starts with CAN. Core sends nothing of one its queue can't hold (`wire.rs` `Outbox::data`, 4 MiB), so what comes
    /// first then is the program's output; and it cuts one short that the program's output overtakes there, for a
    /// picture without history (`HerdrCorePaintEnd.isCut`), which says nothing of what core holds. Elsewhere the load
    /// waits for the picture until it gives up. `bytes` are the stream's next ones, read by `paintEnd` already.
    private func missingPicture(_ bytes: [UInt8]) -> String? {
        guard loading?.marksPictures == true, !pictured else { return nil }
        if fed == 0, bytes.first.map({ $0 != 0x18 }) == true { return "noPicture" }
        return paintEnd.isCut ? "pictureCut" : nil
    }

    private func resize(_ producer: any HerdrPaneProducing, to geometry: Geometry) -> Bool {
        producer.resize(
            columns: geometry.columns,
            rows: geometry.rows,
            cellWidthPx: geometry.cell.pixelWidth,
            cellHeightPx: geometry.cell.pixelHeight
        ) == GHOSTTY_TERMINAL_PRODUCER_RESULT_OK
    }

    private static func label(_ geometry: Geometry) -> String {
        "\(geometry.columns)x\(geometry.rows)"
    }

    /// Leaves the terminal: the route closes at once, and core detaches the stream (`server.rs` `read_frames`).
    func detach() async {
        guard ending == nil else { return }
        let channel = channel
        end(.detached)
        if let channel { await connection.closeChannel(channel) }
    }

    // MARK: - Renderer registration

    /// Admits a renderer over the pane's terminal to the wakes. One renderer at a time.
    func register(_ surface: HerdrRendererSurface, terminal: HerdrRetainedTerminal) -> Result<Void, HerdrRendererRegistrationError> {
        guard ending == nil else { return .failure(.engineEnded) }
        guard self.terminal === terminal else { return .failure(.terminalGone) }
        guard renderer == nil else { return .failure(.alreadyRegistered) }
        // Output between the renderer's creation and now didn't wake it.
        guard ghostty_terminal_surface_terminal_changed(surface.handle) == GHOSTTY_TERMINAL_SURFACE_RESULT_OK else {
            return .failure(.rendererWakeFailed)
        }
        renderer = surface
        return .success(())
    }

    func unregister(_ surface: HerdrRendererSurface) {
        guard renderer == surface else { return }
        renderer = nil
    }

    // MARK: - Feeding

    private func take(_ bytes: [UInt8]) {
        guard let producer, let channel else { return }
        let ends = !pictured && paintEnd.ends(in: bytes)
        if let missing = missingPicture(bytes) {
            GhosttyRuntimeTrace.flowEvent(Self.flow, event: missing, fields: [
                "terminal": address, "fed": "\(fed)", "bytes": "\(bytes.count)",
            ])
            return end(.undrawable)
        }
        producer.allowCopies(copies.load(ordering: .relaxed))
        guard producer.feed(bytes) == GHOSTTY_TERMINAL_PRODUCER_RESULT_OK else { return end(.undrawable) }
        // Credit once the bytes are in the terminal, not as they arrive, on screen or off.
        connection.credit(channel, bytes: bytes.count)
        answer(producer.takeReplies())
        if let copy = producer.takeCopy(), !isQuiet {
            GhosttyRuntimeTrace.flowEvent(Self.flow, event: "copied", fields: ["terminal": address, "bytes": "\(copy.utf8.count)"])
            continuation.yield(.copied(copy))
        }
        if fed == 0 {
            firstByte = bytes.first
            GhosttyRuntimeTrace.flowEvent(Self.flow, event: "firstBytes", fields: ["terminal": address, "bytes": "\(bytes.count)"])
        }
        fed += bytes.count
        if GhosttyRuntimeTrace.latencyEnabled {
            GhosttyRuntimeTrace.observeInboundData(Data(bytes), source: "herdrCore")
        }
        wake()
        if ends {
            pictured = true
            if let held = heldGrid {
                heldGrid = nil
                follow(columns: held.columns, rows: held.rows)
            }
            announce(by: "picture")
            continuation.yield(.pictured)
        }
        guard announced else { return }
        continuation.yield(.changed)
    }

    /// Hands the terminal to the owner, once: with core's whole picture in it, or with what came of it by `pictureLimit`.
    private func announce(by cause: String) {
        guard !announced, ending == nil, let terminal, let grid else { return }
        announced = true
        GhosttyRuntimeTrace.flowEvent(Self.flow, event: "pictured", fields: [
            "terminal": address, "bytes": "\(fed)", "by": cause,
        ])
        continuation.yield(.terminal(terminal, columns: grid.columns, rows: grid.rows))
    }

    /// What the terminal wrote back goes to its program, behind everything queued before it: as AUTOMATIC_INPUT where
    /// core takes that, so it isn't typing, and as DATA otherwise, as the desktop sends it (app `hc.rs`
    /// `automatic_input`).
    /// A load that hasn't taken over answers nothing: the pane on screen gets the same questions and answers them, and
    /// on a core without AUTOMATIC_INPUT a second answer would be typing, which takes the size.
    private func answer(_ replies: [UInt8]) {
        guard ending == nil, !isQuiet, !replies.isEmpty, let channel else { return }
        connection.send(answersAutomatically ? .automaticInput(channel, replies) : .data(channel, replies))
        GhosttyRuntimeTrace.flowEvent(Self.flow, event: "answer", fields: [
            "terminal": address, "bytes": "\(replies.count)", "as": answersAutomatically ? "automatic" : "data",
        ])
    }

    private func wake() {
        guard let renderer else { return }
        if ghostty_terminal_surface_terminal_changed(renderer.handle) != GHOSTTY_TERMINAL_SURFACE_RESULT_OK {
            self.renderer = nil
        }
    }

    /// The first ending wins: the route closes, and the producer goes; a renderer over its terminal keeps the last
    /// picture.
    private func end(_ reason: Ending) {
        guard ending == nil else { return }
        ending = reason
        route.withLock { $0 = nil }
        producer = nil
        renderer = nil
        GhosttyRuntimeTrace.flowEvent(Self.flow, event: "ended", fields: [
            "terminal": address, "ending": String(describing: reason), "fed": "\(fed)",
        ])
        continuation.yield(.ended(reason))
        continuation.finish()
    }

    private struct AttachParams: Encodable, Sendable {
        let terminal: String
        let cols: UInt16
        let rows: UInt16
        let history: Int
        let display: HerdrCoreDisplay
        /// Back after a dropped line, in core's words: sets the size only once active again. Left out when false.
        let resumed: Bool?
    }
}

/// Finds where core's first picture ends on an attach's stream. Core gives no length for it, but writes the program's
/// win32-input mode (`ESC[?9001h` or `l`) right after the screen and its title, ahead of anything else that changes
/// the picture (`viewers.rs` `paint_state`, in every core since 0.1.11); the history and screen before it can't hold
/// it, since core's formatter never writes the mode and a row's text has no escapes. What follows it, the status
/// reports and the rest of a sequence the program had begun, draws nothing.
///
/// A CAN after the stream's first byte and before that end starts another picture, without history: core dropped the
/// rest of the first from its queue for this stream, which the program's output took past 4 MiB (`wire.rs`
/// `Outbox::data`), and painted the terminal again for a viewer that fell behind (`viewers.rs`, output: `first_paint`
/// with no history). Nothing else before the end holds a CAN: a terminal takes one as the end of a sequence, never as a
/// row's text or a title.
struct HerdrCorePaintEnd {
    private static let mode = Array("\u{1b}[?9001".utf8)
    private var matched = 0
    private var isFirst = true
    /// Core cut its first picture short: a CAN came after the stream's first byte, before the picture's end.
    private(set) var isCut = false

    /// Whether `bytes`, the stream's next ones, end the picture; a mode cut between two chunks is found in the second.
    mutating func ends(in bytes: [UInt8]) -> Bool {
        for byte in bytes {
            if matched == Self.mode.count {
                if byte == UInt8(ascii: "h") || byte == UInt8(ascii: "l") { return true }
                matched = 0
            }
            if byte == 0x18, !isFirst { isCut = true }
            isFirst = false
            if byte == Self.mode[matched] {
                matched += 1
            } else {
                matched = byte == Self.mode[0] ? 1 : 0
            }
        }
        return false
    }
}

private extension JSONEncoder {
    static let sortedKeys: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
}
