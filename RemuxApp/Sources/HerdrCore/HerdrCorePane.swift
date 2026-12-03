import Foundation
import GhosttyKit
import Synchronization

/// `terminal.attach`'s result in framed mode: the stream's channel, and the terminal's record as the attach left it,
/// at this viewer's size.
struct HerdrCoreAttached: HerdrCoreChannelReply {
    let channel: UInt32
    let terminal: HerdrCoreTerminal
}

/// What a viewer tells core of its display (core `viewers.rs` `Display`): its default colours, which core answers the
/// program's colour queries with, and its cell in device pixels, which it answers size queries with. As the desktop
/// sends them (app `terminal.rs` `display_update`), a change carries only the facts that changed; core keeps the rest.
/// Remux reads no cursor colour from its settings, so it sends none.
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

    /// The facts of `self` that `sent` doesn't have; nil when there are none.
    func changes(since sent: HerdrCoreDisplay) -> HerdrCoreDisplay? {
        let changes = HerdrCoreDisplay(
            fg: fg == sent.fg ? nil : fg,
            bg: bg == sent.bg ? nil : bg,
            cell: cell == sent.cell ? nil : cell
        )
        return changes == HerdrCoreDisplay() ? nil : changes
    }

    private static func hex(_ color: GhosttyTerminalColors.Color) -> String {
        String(format: "#%02x%02x%02x", color.red, color.green, color.blue)
    }
}

/// One attach to a core terminal as an ordinary typing viewer, as Herdr's desktop attaches a pane (app `hc.rs`
/// `attach`, `terminal.rs` `ingest`), without history. It owns the phone's terminal for it, the stream, and the
/// stream's input route, and ends them together.
///
/// Core sends the terminal's screen first, then its program's raw output (core `schema/README.md`, Attach streams).
/// Each chunk is fed into the terminal here, off the main thread and in the order it came, and core is credited for it
/// once it is in, so a phone that falls behind holds back this stream alone. The renderer registered over the terminal
/// is woken after each chunk. The terminal is handed to its owner once core's first chunk is in it, so the renderer
/// made for it starts from core's picture.
///
/// Core answers the program's terminal queries itself, and the terminal here answers nothing (it has no write
/// callback), so the only bytes sent on the stream are what the person types, through the input route. The route
/// closes the moment the pane ends however it ends: its owner leaves it, its program ends, or its connection does.
actor HerdrCorePane: HerdrRendererHost {
    enum Event: Sendable {
        /// The terminal, once core's first chunk is in it, at the grid core drew that for.
        case terminal(HerdrRetainedTerminal, columns: UInt16, rows: UInt16)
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
        /// Core didn't answer the attach in time.
        case unanswered
        /// The connection ended.
        case lost
        /// The terminal couldn't be made or fed.
        case undrawable
    }

    typealias ProducerFactory = @Sendable (_ columns: UInt16, _ rows: UInt16) throws -> any HerdrPaneProducing

    /// A grid and the cell, in pixels, its terminal has.
    struct Geometry: Equatable, Sendable {
        let columns: UInt16
        let rows: UInt16
        let cell: GhosttyTerminalCellDisplayMetrics
    }

    /// What the phone has now, which core hears once the stream is open: set from any thread, and taken whole by each
    /// application, so the newest always wins whatever order the applications run in.
    private struct Wanted: Sendable {
        var geometry: Geometry
        var display: HerdrCoreDisplay
        var focused = false
    }

    /// The trace flow each pane's milestones go to.
    static let flow = "herdrCore.pane"

    nonisolated let address: String
    nonisolated let updates: AsyncStream<Event>
    private let continuation: AsyncStream<Event>.Continuation
    private nonisolated let connection: HerdrCoreConnection
    /// The stream's channel while typing may go to it.
    private nonisolated let route = Mutex<UInt32?>(nil)
    private nonisolated let wanted: Mutex<Wanted>
    private let makeProducer: ProducerFactory
    private var channel: UInt32?
    private var producer: (any HerdrPaneProducing)?
    private var terminal: HerdrRetainedTerminal?
    private var renderer: HerdrRendererSurface?
    /// The grid core holds the terminal at for this viewer, which the phone's terminal has too; nil until the stream
    /// opens.
    private var grid: Geometry?
    /// The display as core last heard it.
    private var display: HerdrCoreDisplay
    /// Whether core heard the pane has the keys; a stream opens without them.
    private var focused = false
    private var announced = false
    /// Bytes fed so far, for the trace.
    private var fed = 0
    private var ending: Ending?

    init(
        connection: HerdrCoreConnection,
        address: String,
        geometry: Geometry,
        display: HerdrCoreDisplay,
        makeProducer: @escaping ProducerFactory = { try HerdrPaneProducer(columns: $0, rows: $1) }
    ) {
        self.connection = connection
        self.address = address
        wanted = Mutex(Wanted(geometry: geometry, display: display))
        self.display = display
        self.makeProducer = makeProducer
        (updates, continuation) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
    }

    /// Attaches and feeds the stream until it ends; `updates` tells the rest.
    func run() async {
        let asked = wanted.withLock { $0 }
        display = asked.display
        GhosttyRuntimeTrace.flowEvent(Self.flow, event: "attach", fields: [
            "terminal": address, "grid": "\(asked.geometry.columns)x\(asked.geometry.rows)",
        ])
        let attachment: HerdrCoreAttachment<HerdrCoreAttached>
        do {
            let call = try await connection.attach(
                AttachParams(
                    terminal: address,
                    cols: asked.geometry.columns,
                    rows: asked.geometry.rows,
                    history: 0,
                    display: asked.display
                ),
                returning: HerdrCoreAttached.self
            )
            attachment = try await call.value
        } catch let refusal as HerdrCoreCallError {
            return end(.refused(refusal))
        } catch is HerdrCoreNoReply {
            return end(.unanswered)
        } catch {
            return end(.lost)
        }
        let reply = attachment.reply
        // Left while it was attaching: core opened the stream all the same.
        guard ending == nil else { return await connection.closeChannel(reply.channel) }
        GhosttyRuntimeTrace.flowEvent(Self.flow, event: "attached", fields: [
            "terminal": address, "channel": "\(reply.channel)", "grid": "\(reply.terminal.columns)x\(reply.terminal.rows)",
        ])
        // Core sizes a typing viewer's terminal before it answers, so its record has the grid the paint is drawn at.
        let painted = reply.terminal.columns > 0 && reply.terminal.rows > 0
            ? Geometry(columns: reply.terminal.columns, rows: reply.terminal.rows, cell: asked.geometry.cell)
            : asked.geometry
        do {
            let producer = try makeProducer(painted.columns, painted.rows)
            guard producer.resize(
                columns: painted.columns,
                rows: painted.rows,
                cellWidthPx: painted.cell.pixelWidth,
                cellHeightPx: painted.cell.pixelHeight
            ) == GHOSTTY_TERMINAL_PRODUCER_RESULT_OK else { throw HerdrPaneProducer.Failure.create(GHOSTTY_TERMINAL_PRODUCER_RESULT_INVALID_INPUT) }
            terminal = try producer.retainTerminal()
            self.producer = producer
        } catch {
            await connection.closeChannel(reply.channel)
            return end(.undrawable)
        }
        channel = reply.channel
        grid = painted
        route.withLock { $0 = reply.channel }
        // What changed while the attach was on its way goes now.
        apply()
        do {
            for try await event in attachment.events {
                switch event {
                case .data(let bytes):
                    take(bytes)
                case .resize:
                    // Only an observer that asked for them gets these.
                    break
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

    /// Queues typed bytes for the program behind everything queued before them, without waiting; false once the route
    /// has ended, or before it opens.
    nonisolated func send(_ bytes: Data) -> Bool {
        guard let channel = route.withLock({ $0 }) else { return false }
        return connection.send(.data(channel, [UInt8](bytes)))
    }

    /// The phone's grid, display, or whether the pane has the keys changed. Core hears it once the stream is open.
    nonisolated func update(geometry: Geometry, display: HerdrCoreDisplay, focused: Bool) {
        wanted.withLock { $0 = Wanted(geometry: geometry, display: display, focused: focused) }
        Task { await apply() }
    }

    /// Core hears what changed: the display's facts, then the size, as the desktop fits a pane (app `terminal.rs`
    /// `Grid::fit`), and whether the pane has the keys, as the desktop tells it (`render`). The phone's terminal takes a
    /// new size at once. An unchanged grid and cell send no size.
    private func apply() {
        guard ending == nil, let channel, let producer, let grid else { return }
        let wanted = wanted.withLock { $0 }
        if let changes = wanted.display.changes(since: display), let json = try? JSONEncoder.sortedKeys.encode(changes) {
            display = wanted.display
            connection.send(.facts(channel, [UInt8](json)))
        }
        if wanted.geometry != grid {
            self.grid = wanted.geometry
            guard producer.resize(
                columns: wanted.geometry.columns,
                rows: wanted.geometry.rows,
                cellWidthPx: wanted.geometry.cell.pixelWidth,
                cellHeightPx: wanted.geometry.cell.pixelHeight
            ) == GHOSTTY_TERMINAL_PRODUCER_RESULT_OK
            else { return end(.undrawable) }
            connection.send(.resize(channel, columns: wanted.geometry.columns, rows: wanted.geometry.rows))
            wake()
        }
        if wanted.focused != focused {
            focused = wanted.focused
            connection.send(.focus(channel, focused: focused))
        }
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
        guard let producer, let terminal, let channel, let grid else { return }
        guard producer.feed(bytes) == GHOSTTY_TERMINAL_PRODUCER_RESULT_OK else { return end(.undrawable) }
        // Credit once the bytes are in the terminal, not as they arrive.
        connection.credit(channel, bytes: bytes.count)
        fed += bytes.count
        GhosttyRuntimeTrace.observeInboundData(Data(bytes), source: "herdrCore")
        if !announced {
            announced = true
            GhosttyRuntimeTrace.flowEvent(Self.flow, event: "firstBytes", fields: ["terminal": address, "bytes": "\(bytes.count)"])
            continuation.yield(.terminal(terminal, columns: grid.columns, rows: grid.rows))
        }
        wake()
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
    }
}

private extension JSONEncoder {
    static let sortedKeys: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
}
