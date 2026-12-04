import GhosttyKit
import Synchronization
import XCTest
@testable import Remux

/// A pane's attach, as core sees it on the wire: what it asks for, what it feeds and credits, what it sends while the
/// stream is open, and how it ends.
final class HerdrCorePaneTests: XCTestCase {
    private static let cell = GhosttyTerminalCellDisplayMetrics(pixelWidth: 24, pixelHeight: 53, contentScale: 3)
    private static let phone = HerdrCorePane.Geometry(columns: 50, rows: 41, cell: cell)
    private static let display = HerdrCoreDisplay(fg: "#ffffff", bg: "#282c34", cell: [24, 53])

    /// The pane's terminals need the terminal library started, which the app's runtime does before any pane.
    @MainActor
    override func setUp() async throws {
        _ = try GhosttyKitRuntime()
    }

    func testAttachesAsATypingViewerAtTheScreensSizeWithItsDisplayAndNoHistory() async throws {
        let (transport, connection) = try await opened()
        let pane = HerdrCorePane(connection: connection, address: "t1", geometry: Self.phone, display: Self.display)
        let running = Task { await pane.run() }
        defer { running.cancel() }

        let written = try await CoreTest.waitForWritten(transport) { !$0.isEmpty }
        let call = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(written[0].payload)) as? [String: Any])
        XCTAssertEqual(call["method"] as? String, "terminal.attach")
        let params = try XCTUnwrap(call["params"] as? [String: Any])
        XCTAssertEqual(params["terminal"] as? String, "t1")
        XCTAssertEqual(params["cols"] as? Int, 50)
        XCTAssertEqual(params["rows"] as? Int, 41)
        XCTAssertEqual(params["history"] as? Int, 0)
        XCTAssertNil(params["observe"], "a typing viewer")
        let display = try XCTUnwrap(params["display"] as? [String: Any])
        XCTAssertEqual(display["fg"] as? String, "#ffffff")
        XCTAssertEqual(display["bg"] as? String, "#282c34")
        XCTAssertEqual(display["cell"] as? [Int], [24, 53])
    }

    /// Chunks go into the terminal in the order core sent them; core hears "send more" once 64 KiB are in; the
    /// terminal is handed over once, after the first chunk, at the grid core drew it for.
    func testFeedsInOrderCreditsIn64KiBStepsAndHandsTheTerminalOverOnce() async throws {
        let (transport, connection) = try await opened()
        let producers = CorePaneProducers()
        let pane = HerdrCorePane(
            connection: connection, address: "t1", geometry: Self.phone, display: Self.display, makeProducer: producers.factory
        )
        let running = Task { await pane.run() }
        defer { running.cancel() }
        let big = [UInt8](repeating: UInt8(ascii: "x"), count: 40_000)
        try await Self.waitForTheAttach(transport)
        await transport.serve(CoreTest.reply(1, Self.attached(channel: 4, columns: 50, rows: 40)))
        await transport.serve(CoreTest.frame(4, "paint") + CoreTest.frame(4, big) + CoreTest.frame(4, big))

        let first = await Self.next(pane.updates)
        guard case .terminal(_, let columns, let rows) = first else { return XCTFail("got \(String(describing: first))") }
        let written = try await CoreTest.waitForWritten(transport) { $0.contains { $0.kind == .credit } }
        XCTAssertEqual(written.filter { $0.kind == .credit }, [.credit(4, count: 80_005)])
        XCTAssertEqual(producers.fed, [Array("paint".utf8), big, big])
        // The phone's grid is a row taller than the one core answered at: the terminal is made at core's, then takes
        // the phone's, which core hears.
        XCTAssertEqual(producers.sizes, [[50, 40], [50, 41]])
        XCTAssertTrue(written.contains(.resize(4, columns: 50, rows: 41)))
        XCTAssertEqual([columns, rows], [50, 41])
    }

    /// Each chunk, once in the terminal, is told as a change, so the screen reads what the program shows now, as a
    /// full-screen program's start.
    func testEachChunkInTheTerminalIsToldAsAChange() async throws {
        let (transport, connection) = try await opened()
        let pane = HerdrCorePane(connection: connection, address: "t1", geometry: Self.phone, display: Self.display)
        let running = Task { await pane.run() }
        defer { running.cancel() }
        try await Self.waitForTheAttach(transport)
        await transport.serve(CoreTest.reply(1, Self.attached(channel: 4, columns: 50, rows: 41)))
        await transport.serve(CoreTest.frame(4, "paint") + CoreTest.frame(4, "\u{1b}[?1049h"))

        var events: [String] = []
        for _ in 0..<3 {
            switch await Self.next(pane.updates, changes: true) {
            case .terminal?: events.append("terminal")
            case .changed?: events.append("changed")
            case let other: events.append(String(describing: other))
            }
        }
        XCTAssertEqual(events, ["terminal", "changed", "changed"])
    }

    /// Typing goes to the stream only while its route is open: not before core answers, and not after the program
    /// ended, which ends the pane with core's reason.
    func testTypingGoesOnlyWhileTheRouteIsOpenAndAnEndedProgramSaysWhy() async throws {
        let (transport, connection) = try await opened()
        let pane = HerdrCorePane(connection: connection, address: "t1", geometry: Self.phone, display: Self.display)
        let running = Task { await pane.run() }
        defer { running.cancel() }
        XCTAssertFalse(pane.send(Data("early".utf8)))
        try await Self.waitForTheAttach(transport)
        await transport.serve(CoreTest.reply(1, Self.attached(channel: 4, columns: 50, rows: 41)) + CoreTest.frame(4, "paint"))
        _ = await Self.next(pane.updates)

        XCTAssertTrue(pane.send(Data("ls\r".utf8)))
        _ = try await CoreTest.waitForWritten(transport) { $0.contains(.data(4, Array("ls\r".utf8))) }
        let end = #"{"exit_code":0,"reason":"exited","signal":null}"#
        await transport.serve(HerdrCoreFrame(channel: 4, kind: .close, payload: Array(end.utf8)).bytes)
        let ended = await Self.next(pane.updates)
        XCTAssertEqual(ended.flatMap(Self.ending), .closed(HerdrCoreStreamEnd(reason: "exited", exitCode: 0, signal: nil)))
        XCTAssertFalse(pane.send(Data("late".utf8)))
    }

    /// Core hears the size, the display and the keys only when they change, the display whole; the phone's terminal
    /// takes the new size.
    func testSizeFocusAndDisplayGoOnlyWhenTheyChange() async throws {
        let (transport, connection) = try await opened()
        let producers = CorePaneProducers()
        let pane = HerdrCorePane(
            connection: connection, address: "t1", geometry: Self.phone, display: Self.display, makeProducer: producers.factory
        )
        let running = Task { await pane.run() }
        defer { running.cancel() }
        try await Self.waitForTheAttach(transport)
        await transport.serve(CoreTest.reply(1, Self.attached(channel: 4, columns: 50, rows: 41)) + CoreTest.frame(4, "paint"))
        _ = await Self.next(pane.updates)

        pane.update(geometry: Self.phone, display: Self.display, focused: true)
        _ = try await CoreTest.waitForWritten(transport) { $0.contains(.focus(4, focused: true)) }
        let landscape = HerdrCorePane.Geometry(columns: 93, rows: 18, cell: Self.cell)
        pane.update(geometry: landscape, display: Self.display, focused: true)
        _ = try await CoreTest.waitForWritten(transport) { $0.contains(.resize(4, columns: 93, rows: 18)) }
        pane.update(geometry: landscape, display: Self.display, focused: true)
        var darker = Self.display
        darker.bg = "#000000"
        pane.update(geometry: landscape, display: darker, focused: false)
        let written = try await CoreTest.waitForWritten(transport) { $0.contains(.focus(4, focused: false)) }

        let sent = written.filter { $0.channel == 4 && $0.kind != .credit }
        XCTAssertEqual(sent, [
            .focus(4, focused: true),
            .resize(4, columns: 93, rows: 18),
            .facts(4, Array(##"{"bg":"#000000","cell":[24,53],"fg":"#ffffff"}"##.utf8)),
            .focus(4, focused: false),
        ])
        XCTAssertEqual(producers.sizes.last, [93, 18])
    }

    func testARefusedAttachEndsWithCoresError() async throws {
        let (transport, connection) = try await opened()
        let pane = HerdrCorePane(connection: connection, address: "t1", geometry: Self.phone, display: Self.display)
        let running = Task { await pane.run() }
        defer { running.cancel() }
        try await Self.waitForTheAttach(transport)
        await transport.serve(CoreTest.frame(0, #"{"error":{"code":-32000,"data":{"hint":"read what it left: hc read t1","kind":"finished"},"message":"t1 has finished"},"id":1,"jsonrpc":"2.0"}"#))

        let ended = await Self.next(pane.updates)
        guard case .refused(let refusal) = ended.flatMap(Self.ending) else { return XCTFail("got \(String(describing: ended))") }
        XCTAssertEqual(refusal.kind, "finished")
        XCTAssertEqual(refusal.message, "t1 has finished")
    }

    /// Leaving closes the route at once and the channel with it, also when it leaves before core answered.
    func testLeavingClosesTheRouteAndTheChannelEvenMidAttach() async throws {
        let (transport, connection) = try await opened()
        let pane = HerdrCorePane(connection: connection, address: "t1", geometry: Self.phone, display: Self.display)
        let running = Task { await pane.run() }
        defer { running.cancel() }
        try await Self.waitForTheAttach(transport)
        await pane.detach()
        await transport.serve(CoreTest.reply(1, Self.attached(channel: 4, columns: 50, rows: 41)) + CoreTest.frame(4, "paint"))

        _ = try await CoreTest.waitForWritten(transport) { $0.contains(.close(4)) }
        let ended = await Self.next(pane.updates)
        XCTAssertEqual(ended.flatMap(Self.ending), .detached)
        XCTAssertFalse(pane.send(Data("x".utf8)))
    }

    // MARK: - Support

    private func opened() async throws -> (FakeBridgeTransport, HerdrCoreConnection) {
        let transport = FakeBridgeTransport()
        let timing = HerdrCoreConnection.Timing(reply: .seconds(10), subscription: .seconds(45))
        let connection = HerdrCoreConnection(transport: transport, timing: timing, clock: ContinuousClock(), onEnd: { _ in })
        await transport.serve(try CoreTest.hello())
        _ = try await connection.open()
        return (transport, connection)
    }

    /// The attach call, once written: core's answers to it can't come before.
    @discardableResult
    private static func waitForTheAttach(_ transport: FakeBridgeTransport) async throws -> [HerdrCoreFrame] {
        try await CoreTest.waitForWritten(transport) { !$0.isEmpty }
    }

    private static func attached(channel: UInt32, columns: Int, rows: Int) -> String {
        #"{"automatic_input":true,"channel":\#(channel),"resize_notifications":false,"terminal":{"address":"t1","cols":\#(columns),"rows":\#(rows)}}"#
    }

    private static func ending(_ event: HerdrCorePane.Event) -> HerdrCorePane.Ending? {
        if case .ended(let ending) = event { return ending }
        return nil
    }

    /// The stream's next event, within five seconds; past the changes each chunk tells of unless they're asked for.
    private static func next(
        _ updates: AsyncStream<HerdrCorePane.Event>, changes: Bool = false
    ) async -> HerdrCorePane.Event? {
        await withTaskGroup(of: HerdrCorePane.Event?.self) { group in
            group.addTask {
                var iterator = updates.makeAsyncIterator()
                while let event = await iterator.next() {
                    if !changes, case .changed = event { continue }
                    return event
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(5))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}

/// Real producers that record what they're fed and the sizes they take.
private final class CorePaneProducers: Sendable {
    private let state = Mutex<(feeds: [[UInt8]], sizes: [[UInt16]])>(([], []))

    var fed: [[UInt8]] { state.withLock { $0.feeds } }
    var sizes: [[UInt16]] { state.withLock { $0.sizes } }

    var factory: HerdrCorePane.ProducerFactory {
        { [self] columns, rows in
            Recording(producer: try HerdrPaneProducer(columns: columns, rows: rows), owner: self)
        }
    }

    fileprivate func record(feed bytes: [UInt8]) { state.withLock { $0.feeds.append(bytes) } }
    fileprivate func record(size columns: UInt16, _ rows: UInt16) { state.withLock { $0.sizes.append([columns, rows]) } }

    private final class Recording: HerdrPaneProducing {
        let producer: HerdrPaneProducer
        let owner: CorePaneProducers

        init(producer: HerdrPaneProducer, owner: CorePaneProducers) {
            self.producer = producer
            self.owner = owner
        }

        func retainTerminal() throws -> HerdrRetainedTerminal { try producer.retainTerminal() }

        func feed(_ bytes: [UInt8]) -> ghostty_terminal_producer_result_e {
            owner.record(feed: bytes)
            return producer.feed(bytes)
        }

        func resizeAndFeed(columns: UInt16, rows: UInt16, cellWidthPx: UInt32, cellHeightPx: UInt32, bytes: [UInt8]) -> ghostty_terminal_producer_result_e {
            owner.record(size: columns, rows)
            owner.record(feed: bytes)
            return producer.resizeAndFeed(columns: columns, rows: rows, cellWidthPx: cellWidthPx, cellHeightPx: cellHeightPx, bytes: bytes)
        }

        func resize(columns: UInt16, rows: UInt16, cellWidthPx: UInt32, cellHeightPx: UInt32) -> ghostty_terminal_producer_result_e {
            owner.record(size: columns, rows)
            return producer.resize(columns: columns, rows: rows, cellWidthPx: cellWidthPx, cellHeightPx: cellHeightPx)
        }
    }
}
