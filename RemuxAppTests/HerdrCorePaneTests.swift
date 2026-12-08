import GhosttyKit
import UIKit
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

    func testAttachesAsATypingViewerAtTheScreensSizeWithItsDisplayAndTheDesktopsHistory() async throws {
        let (transport, connection) = try await opened()
        let pane = HerdrCorePane(
            connection: connection, offersAutomaticInput: true, address: "t1", geometry: Self.phone, display: Self.display, copies: true
        )
        let running = Task { await pane.run() }
        defer { running.cancel() }

        let written = try await CoreTest.waitForWritten(transport) { !$0.isEmpty }
        let call = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(written[0].payload)) as? [String: Any])
        XCTAssertEqual(call["method"] as? String, "terminal.attach")
        let params = try XCTUnwrap(call["params"] as? [String: Any])
        XCTAssertEqual(params["terminal"] as? String, "t1")
        XCTAssertEqual(params["cols"] as? Int, 50)
        XCTAssertEqual(params["rows"] as? Int, 41)
        XCTAssertEqual(params["history"] as? Int, 2_000)
        XCTAssertNil(params["observe"], "a typing viewer")
        let display = try XCTUnwrap(params["display"] as? [String: Any])
        XCTAssertEqual(display["fg"] as? String, "#ffffff")
        XCTAssertEqual(display["bg"] as? String, "#282c34")
        XCTAssertEqual(display["cell"] as? [Int], [24, 53])
    }

    /// Chunks go into the terminal in the order core sent them; core hears "send more" once 64 KiB are in; the
    /// terminal is handed over once, when core's picture is in it, at the grid core drew it for: the grid the attach
    /// asked, which core applies before it paints (`viewers.rs` `attach`), whatever the record it read after.
    func testFeedsInOrderCreditsIn64KiBStepsAndHandsTheTerminalOverOnce() async throws {
        let (transport, connection) = try await opened()
        let producers = CorePaneProducers()
        let pane = HerdrCorePane(
            connection: connection, offersAutomaticInput: true, address: "t1", geometry: Self.phone, display: Self.display, copies: true,
            makeProducer: producers.factory
        )
        let running = Task { await pane.run() }
        defer { running.cancel() }
        let big = [UInt8](repeating: UInt8(ascii: "x"), count: 40_000)
        try await Self.waitForTheAttach(transport)
        await transport.serve(CoreTest.reply(1, Self.attached(channel: 4, columns: 50, rows: 40)))
        await transport.serve(CoreTest.paint(4, "paint") + CoreTest.frame(4, big) + CoreTest.frame(4, big))

        let first = await Self.next(pane.updates)
        guard case .terminal(_, let columns, let rows) = first else { return XCTFail("got \(String(describing: first))") }
        let written = try await CoreTest.waitForWritten(transport) { $0.contains { $0.kind == .credit } }
        XCTAssertEqual(written.filter { $0.kind == .credit }, [.credit(4, count: 80_013)])
        XCTAssertEqual(producers.fed, [Array(CoreTest.painted("paint").utf8), big, big])
        XCTAssertEqual(producers.sizes, [[50, 41]])
        XCTAssertFalse(written.contains { $0.kind == .resize }, "core heard the grid it was asked for again")
        XCTAssertEqual([columns, rows], [50, 41])
    }

    /// Core gave the terminal another grid (a `size` event): the phone's terminal takes it between the bytes core sent
    /// before it and those after, says so, and core hears nothing back.
    func testASizeEventResizesTheTerminalBetweenTheBytesAroundItAndTellsCoreNothing() async throws {
        let (transport, connection) = try await opened()
        let subscription = try await Self.subscribed(transport, connection)
        let producers = CorePaneProducers()
        let pane = HerdrCorePane(
            connection: connection, offersAutomaticInput: true, address: "t1", geometry: Self.phone, display: Self.display, copies: true,
            makeProducer: producers.factory
        )
        let running = Task { await pane.run() }
        defer { running.cancel() }
        let attach = try await Self.waitForTheAttach(transport)
        await transport.serve(CoreTest.reply(attach, Self.attached(channel: 4, columns: 50, rows: 41)) + CoreTest.paint(4, "paint"))
        _ = await Self.next(pane.updates)

        await transport.serve(CoreTest.frame(4, "before") + CoreTest.frame(3, Self.sized(6, columns: 132, rows: 40))
            + CoreTest.frame(4, "after"))
        let resized = await Self.next(pane.updates)
        guard case .resized(132, 40) = resized else { return XCTFail("got \(String(describing: resized))") }
        try await Self.waitUntil { producers.log.count == 5 }
        try await Task.sleep(for: .milliseconds(100))

        withExtendedLifetime(subscription) {}
        XCTAssertEqual(producers.log, [
            .size(50, 41), .feed(Array(CoreTest.painted("paint").utf8)), .feed(Array("before".utf8)), .size(132, 40), .feed(Array("after".utf8)),
        ])
        let sent = try await CoreTest.writtenFrames(transport).filter { $0.channel == 4 && $0.kind != .credit }
        XCTAssertEqual(sent, [], "the phone answered core's size")
    }

    /// A tap sends the phone's grid once on the open stream, changed or not, as the desktop does on each click in a
    /// pane (`terminal.rs` `on_mouse_down`), and not FOCUS; the terminal keeps core's grid until core gives it the
    /// phone's. A grid the phone already sent isn't sent again for a size event.
    func testATapSendsThePhonesGridOnceEvenUnchanged() async throws {
        let (transport, connection) = try await opened()
        let subscription = try await Self.subscribed(transport, connection)
        let producers = CorePaneProducers()
        let pane = HerdrCorePane(
            connection: connection, offersAutomaticInput: true, address: "t1", geometry: Self.phone, display: Self.display, copies: true,
            makeProducer: producers.factory
        )
        let running = Task { await pane.run() }
        defer { running.cancel() }
        let attach = try await Self.waitForTheAttach(transport)
        await transport.serve(CoreTest.reply(attach, Self.attached(channel: 4, columns: 50, rows: 41)) + CoreTest.paint(4, "paint"))
        _ = await Self.next(pane.updates)
        await transport.serve(CoreTest.frame(3, Self.sized(6, columns: 132, rows: 40)))
        _ = await Self.next(pane.updates)
        pane.update(geometry: Self.phone, display: Self.display, focused: false)

        pane.touched()
        _ = try await CoreTest.waitForWritten(transport) { $0.contains(.resize(4, columns: 50, rows: 41)) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(producers.sizes, [[50, 41], [132, 40]], "the terminal took the size before core gave it")
        await transport.serve(CoreTest.frame(3, Self.sized(7, columns: 50, rows: 41)))
        let back = await Self.next(pane.updates)
        guard case .resized(50, 41) = back else { return XCTFail("got \(String(describing: back))") }
        pane.update(geometry: Self.phone, display: Self.display, focused: false)
        pane.touched()
        let written = try await CoreTest.waitForWritten(transport) { $0.filter { $0.kind == .resize }.count == 2 }
        try await Task.sleep(for: .milliseconds(100))

        withExtendedLifetime(subscription) {}
        XCTAssertEqual(producers.sizes, [[50, 41], [132, 40], [50, 41]])
        let sent = try await CoreTest.writtenFrames(transport).filter { $0.channel == 4 && $0.kind != .credit }
        XCTAssertEqual(sent, [.resize(4, columns: 50, rows: 41), .resize(4, columns: 50, rows: 41)])
        XCTAssertEqual(written.filter { $0.kind == .focus }, [])
    }

    /// The phone's grid moved while core answered: the stream stays, its paint is shown at the grid asked, and core hears
    /// the new grid as a RESIZE on it before anything else, once; the terminal takes the new grid when core gives it,
    /// between the bytes around it. One attach, where the desktop drops the stream and attaches again.
    func testAGridThatMovesWhileAttachingKeepsTheStreamAndResizesOnIt() async throws {
        let (transport, connection) = try await opened()
        let subscription = try await Self.subscribed(transport, connection)
        let producers = CorePaneProducers()
        let pane = HerdrCorePane(
            connection: connection, offersAutomaticInput: true, address: "t1", geometry: Self.phone, display: Self.display, copies: true,
            makeProducer: producers.factory
        )
        let running = Task { await pane.run() }
        defer { running.cancel() }
        let attach = try await Self.waitForTheAttach(transport)
        let landscape = HerdrCorePane.Geometry(columns: 93, rows: 18, cell: Self.cell)
        pane.update(geometry: landscape, display: Self.display, focused: false)
        await transport.serve(CoreTest.reply(attach, Self.attached(channel: 4, columns: 50, rows: 41)) + CoreTest.paint(4, "old paint"))

        let shown = await Self.next(pane.updates)
        guard case .terminal(_, 50, 41) = shown else { return XCTFail("got \(String(describing: shown))") }
        _ = try await CoreTest.waitForWritten(transport) { $0.contains(.resize(4, columns: 93, rows: 18)) }
        await transport.serve(CoreTest.frame(3, Self.sized(6, columns: 93, rows: 18)) + CoreTest.frame(4, "new paint"))
        let resized = await Self.next(pane.updates)
        guard case .resized(93, 18) = resized else { return XCTFail("got \(String(describing: resized))") }
        try await Self.waitUntil { producers.fed.count == 2 }
        try await Task.sleep(for: .milliseconds(100))

        withExtendedLifetime(subscription) {}
        XCTAssertEqual(producers.log, [
            .size(50, 41), .feed(Array(CoreTest.painted("old paint").utf8)), .size(93, 18), .feed(Array("new paint".utf8)),
        ])
        let attaches = try await Self.attachCalls(transport).count
        XCTAssertEqual(attaches, 1)
        let sent = try await CoreTest.writtenFrames(transport).filter { $0.channel == 4 && $0.kind != .credit }
        XCTAssertEqual(sent, [.resize(4, columns: 93, rows: 18)])
    }

    /// Core's answer is told at once, and its picture is in the terminal before it is handed over: the history and
    /// screen ahead of the mode that ends the picture are fed, but not told, wherever the chunks cut that mode, and the
    /// preamble's mouse mode isn't taken for it; the chunk that ends it hands the terminal over and is told as a change,
    /// as is each one after it.
    func testTheTerminalIsHandedOverOnceCoresWholePictureIsIn() async throws {
        let (transport, connection) = try await opened()
        let producers = CorePaneProducers()
        let pane = HerdrCorePane(
            connection: connection, offersAutomaticInput: true, address: "t1", geometry: Self.phone, display: Self.display, copies: true,
            makeProducer: producers.factory
        )
        let running = Task { await pane.run() }
        defer { running.cancel() }
        try await Self.waitForTheAttach(transport)
        let chunks = ["\u{18}\u{1b}[!p\u{1b}[?9l1\r\n2\r\n", "\u{1b}[H\u{1b}[2J$ \u{1b}[?90", "01h\r\u{1b}[K$ ", "\u{1b}]52;c;YQ==\u{07}"]
        await transport.serve(CoreTest.reply(1, Self.attached(channel: 4, columns: 50, rows: 41)) + chunks.flatMap { CoreTest.frame(4, $0) })

        var events: [String] = []
        while events.last != "copied", events.count < 6 {
            switch await Self.next(pane.updates, changes: true, pictured: true) {
            case .opened?: events.append("opened")
            case .terminal?: events.append("terminal")
            case .pictured?: events.append("pictured")
            case .changed?: events.append("changed")
            case .copied?: events.append("copied")
            case let other: events.append(String(describing: other))
            }
        }
        XCTAssertEqual(events, ["opened", "terminal", "pictured", "changed", "copied"])
        XCTAssertEqual(producers.fed, chunks.map { Array($0.utf8) })
    }

    /// A picture that never ends as core ends it is shown at the limit after core's answer, whatever the stream does
    /// meanwhile: as when core sends nothing for a picture too big for its queue (`wire.rs` `Outbox::data`), a screen
    /// without the mode, or output that doesn't stop. Chunks don't put the limit off; the terminal comes at the grid the
    /// attach asked, and the chunks after it are told as they come.
    func testAPictureThatDoesntEndIsShownAtTheLimitWhateverTheStreamDoes() async throws {
        let limit = Duration.milliseconds(400)
        // No chunk at all, one chunk and then nothing, and a chunk every 50 ms for 3 s, through the limit and past it.
        for chunks in [0, 1, 60] {
            let (transport, connection) = try await opened()
            let pane = HerdrCorePane(
                connection: connection, offersAutomaticInput: true, address: "t1", geometry: Self.phone, display: Self.display, copies: true,
                pictureLimit: limit
            )
            let running = Task { await pane.run() }
            defer { running.cancel() }
            try await Self.waitForTheAttach(transport)
            let answered = ContinuousClock.now
            await transport.serve(CoreTest.reply(1, Self.attached(channel: 4, columns: 50, rows: 41)))
            let output = Task {
                for line in 0..<chunks {
                    await transport.serve(CoreTest.frame(4, "\(line)\r\n"))
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
            defer { output.cancel() }

            let shown = await Self.next(pane.updates)
            let waited = ContinuousClock.now - answered
            guard case .terminal(_, 50, 41) = shown else { return XCTFail("\(chunks): got \(String(describing: shown))") }
            XCTAssertGreaterThanOrEqual(waited, limit, "\(chunks)")
            XCTAssertLessThan(waited, .seconds(2), "\(chunks): the chunks put the limit off")
            if chunks > 1 {
                let after = await Self.next(pane.updates, changes: true)
                guard case .changed = after else { return XCTFail("got \(String(describing: after)) after the terminal") }
            }
        }
    }

    /// The picture's end is found in core's own pictures, as 0.1.22 sends them with live output after the end in the same
    /// chunk, and without the cancel that 0.1.11's lack, wherever a chunk cuts them; nothing before the mode ends it.
    func testThePicturesEndIsFoundInCoresPicturesWhereverAChunkCutsThem() throws {
        let recording = try CoreRecording.load()
        let pictures = recording.expected.server.frames.filter { $0.channel != 0 && $0.kind == 0 && $0.bytes.first == 0x18 }
            .map(\.bytes)
        XCTAssertEqual(pictures.count, 2)
        let mode = Array("\u{1b}[?9001l".utf8)
        for picture in pictures + pictures.map({ Array($0.dropFirst()) }) {
            let end = try XCTUnwrap(picture.indices.first { picture[$0...].starts(with: mode) }) + mode.count
            for cut in 0...picture.count {
                var finder = HerdrCorePaintEnd()
                let first = finder.ends(in: Array(picture[..<cut]))
                XCTAssertEqual(first, cut >= end, "cut at \(cut) of \(picture.count)")
                if !first { XCTAssertTrue(finder.ends(in: Array(picture[cut...])), "cut at \(cut) of \(picture.count)") }
                XCTAssertFalse(finder.isCut, "cut at \(cut) of \(picture.count)")
            }
        }
    }

    /// A CAN after the stream's first byte and before the picture's end is core painting the terminal again without
    /// history, over a picture it cut short, wherever a chunk cuts the stream; the end then found is the second
    /// picture's. A CAN after the end is the stream's own, as a picture for a viewer core recovers.
    func testACANBeforeThePicturesEndSaysCoreCutThePictureShort() {
        let again = "\u{18}" + CoreTest.painted("$ ")
        for (stream, isCut) in [("\u{18}\u{1b}[!pearlier rows\r\n" + again, true), (again + again, false)] {
            let bytes = Array(stream.utf8)
            for cut in 0...bytes.count {
                var finder = HerdrCorePaintEnd()
                let ends = finder.ends(in: Array(bytes[..<cut])) || finder.ends(in: Array(bytes[cut...]))
                XCTAssertTrue(ends, "cut at \(cut) of \(bytes.count)")
                XCTAssertEqual(finder.isCut, isCut, "cut at \(cut) of \(bytes.count)")
            }
        }
    }

    /// The phone's terminal keeps the 2,000 rows an attach brings and what scrolls off after them, each row with its
    /// own colours, even at 400 columns, as wide as core's grid gets from a desktop's window (`scrollbackBytes`).
    @MainActor
    func testThePhonesTerminalKeepsAnAttachsHistoryAtADesktopWideGrid() throws {
        let columns: UInt16 = 400, screenRows: UInt16 = 44
        let producer = try HerdrPaneProducer(
            columns: columns, rows: screenRows, scrollbackBytes: HerdrCorePane.scrollbackBytes, images: false, answers: true,
            copies: true
        )
        let rows = HerdrCorePane.historyRows + Int(screenRows) + 200
        var bytes: [UInt8] = []
        for row in 0..<rows {
            let colour = row % 216
            let text = "\(row) " + String(repeating: "x", count: Int(columns) - 8)
            bytes += Array("\u{1b}[38;5;\(colour)m\u{1b}[48;5;\(215 - colour)m\(text)\u{1b}[0m\r\n".utf8)
        }
        XCTAssertEqual(producer.feed(bytes), GHOSTTY_TERMINAL_PRODUCER_RESULT_OK)

        let terminal = try producer.retainTerminal()
        let runtime = try GhosttyKitRuntime()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        let view = GhosttyKitSurfaceView(frame: window.bounds)
        window.addSubview(view)
        window.isHidden = false
        defer { window.isHidden = true }
        var config = runtime.makeTmuxBaseSurfaceConfig()
        config.platform_tag = GHOSTTY_PLATFORM_IOS
        config.platform = ghostty_platform_u(ios: ghostty_platform_ios_s(uiview: Unmanaged.passUnretained(view).toOpaque()))
        config.scale_factor = 3
        config.width_px = 1170
        config.height_px = 1800
        config.visible = false
        var surface: ghostty_terminal_surface_t?
        XCTAssertEqual(
            ghostty_terminal_surface_new(runtime.appHandleForTesting, terminal.handle, &config, &surface),
            GHOSTTY_TERMINAL_SURFACE_RESULT_OK
        )
        defer { ghostty_terminal_surface_free(surface) }
        var state = ghostty_terminal_surface_interaction_state_s()
        XCTAssertEqual(ghostty_terminal_surface_interaction_state(surface, &state), GHOSTTY_TERMINAL_SURFACE_RESULT_OK)
        XCTAssertGreaterThanOrEqual(state.scrollbar.total, UInt64(rows), "rows were dropped")
    }

    /// Each chunk, once in the terminal, is told as a change, so the screen reads what the program shows now, as a
    /// full-screen program's start.
    func testEachChunkInTheTerminalIsToldAsAChange() async throws {
        let (transport, connection) = try await opened()
        let pane = HerdrCorePane(
            connection: connection, offersAutomaticInput: true, address: "t1", geometry: Self.phone, display: Self.display, copies: true
        )
        let running = Task { await pane.run() }
        defer { running.cancel() }
        try await Self.waitForTheAttach(transport)
        await transport.serve(CoreTest.reply(1, Self.attached(channel: 4, columns: 50, rows: 41)))
        await transport.serve(CoreTest.paint(4, "paint") + CoreTest.frame(4, "\u{1b}[?1049h"))

        var events: [String] = []
        for _ in 0..<4 {
            switch await Self.next(pane.updates, changes: true) {
            case .opened?: events.append("opened")
            case .terminal?: events.append("terminal")
            case .changed?: events.append("changed")
            case let other: events.append(String(describing: other))
            }
        }
        XCTAssertEqual(events, ["opened", "terminal", "changed", "changed"])
    }

    /// Typing goes to the stream only while its route is open: not before core answers, and not after the program
    /// ended, which ends the pane with core's reason.
    func testTypingGoesOnlyWhileTheRouteIsOpenAndAnEndedProgramSaysWhy() async throws {
        let (transport, connection) = try await opened()
        let pane = HerdrCorePane(
            connection: connection, offersAutomaticInput: true, address: "t1", geometry: Self.phone, display: Self.display, copies: true
        )
        let running = Task { await pane.run() }
        defer { running.cancel() }
        XCTAssertFalse(pane.send(Data("early".utf8)))
        try await Self.waitForTheAttach(transport)
        await transport.serve(CoreTest.reply(1, Self.attached(channel: 4, columns: 50, rows: 41)) + CoreTest.paint(4, "paint"))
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
    /// keeps core's grid until core gives it the new one.
    func testSizeFocusAndDisplayGoOnlyWhenTheyChange() async throws {
        let (transport, connection) = try await opened()
        let producers = CorePaneProducers()
        let pane = HerdrCorePane(
            connection: connection, offersAutomaticInput: true, address: "t1", geometry: Self.phone, display: Self.display, copies: true,
            makeProducer: producers.factory
        )
        let running = Task { await pane.run() }
        defer { running.cancel() }
        try await Self.waitForTheAttach(transport)
        await transport.serve(CoreTest.reply(1, Self.attached(channel: 4, columns: 50, rows: 41)) + CoreTest.paint(4, "paint"))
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
        XCTAssertEqual(producers.sizes, [[50, 41]])
    }

    /// Off screen the pane stays attached without the keys, and takes what comes as on screen: each chunk is credited once
    /// it is fed, past core's window too, as the desktop takes a hidden pane's output; a new grid or a tap there tells
    /// core nothing, so the phone's grid doesn't become core's for a terminal nobody looks at. Shown again, core hears
    /// the grid and the keys.
    func testAHiddenPaneTakesItsOutputAsItComesWithoutKeysOrGrid() async throws {
        let (transport, connection) = try await opened()
        let producers = CorePaneProducers()
        let pane = HerdrCorePane(
            connection: connection, offersAutomaticInput: true, address: "t1", geometry: Self.phone, display: Self.display, copies: true,
            makeProducer: producers.factory
        )
        let running = Task { await pane.run() }
        defer { running.cancel() }
        let attach = try await Self.waitForTheAttach(transport)
        let paint = CoreTest.paint(4, "paint")
        await transport.serve(CoreTest.reply(attach, Self.attached(channel: 4, columns: 50, rows: 41)) + paint)
        _ = await Self.next(pane.updates)
        pane.update(geometry: Self.phone, display: Self.display, focused: true)
        _ = try await CoreTest.waitForWritten(transport) { $0.contains(.focus(4, focused: true)) }

        pane.hide()
        _ = try await CoreTest.waitForWritten(transport) { $0.contains(.focus(4, focused: false)) }
        let landscape = HerdrCorePane.Geometry(columns: 93, rows: 18, cell: Self.cell)
        pane.update(geometry: landscape, display: Self.display, focused: true)
        pane.touched()
        let chunk = [UInt8](repeating: UInt8(ascii: "x"), count: 100_000)
        for _ in 0..<4 { await transport.serve(CoreTest.frame(4, chunk)) }
        let fed = paint.count - HerdrCoreWire.headerLength + 4 * chunk.count
        let hidden = try await CoreTest.waitForWritten(transport) { frames in
            Self.credited(frames, channel: 4) == fed
        }
        XCTAssertGreaterThan(4 * chunk.count, HerdrCoreWire.window, "the test should go past core's window")
        XCTAssertEqual(
            hidden.filter { $0.channel == 4 && $0.kind != .credit && $0.kind != .focus }, [], "a hidden pane told core its grid"
        )

        pane.show()
        let written = try await CoreTest.waitForWritten(transport) { $0.filter { $0.kind == .focus }.count == 3 }
        XCTAssertEqual(Self.credited(written, channel: 4), fed, "core was credited again on the way back")
        XCTAssertEqual(written.filter { $0.channel == 4 && $0.kind != .credit }, [
            .focus(4, focused: true), .focus(4, focused: false), .resize(4, columns: 93, rows: 18), .focus(4, focused: true),
        ])
    }

    private static func credited(_ frames: [HerdrCoreFrame], channel: UInt32) -> Int {
        frames.filter { $0.channel == channel && $0.kind == .credit }.map { frame in
            frame.payload.withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self).littleEndian) }
        }.reduce(0, +)
    }

    /// The terminal answers what core leaves to viewers, from the first paint on: a size report for a program in mode
    /// 2048 that the phone attached to, and a question core's screen doesn't answer (DECXCPR, the cursor with its page),
    /// each once the feed that wrote it has returned, as AUTOMATIC_INPUT where the hello and the attach both offer it.
    func testAnswersGoAsAutomaticInputFromTheFirstPaintOn() async throws {
        let (transport, connection) = try await opened()
        let pane = HerdrCorePane(
            connection: connection, offersAutomaticInput: true, address: "t1", geometry: Self.phone, display: Self.display, copies: true
        )
        let running = Task { await pane.run() }
        defer { running.cancel() }
        let attach = try await Self.waitForTheAttach(transport)
        await transport.serve(CoreTest.reply(attach, Self.attached(channel: 4, columns: 50, rows: 41))
            + CoreTest.paint(4, "paint\u{1b}[?2048h"))
        _ = await Self.next(pane.updates)
        await transport.serve(CoreTest.frame(4, "\u{1b}[?6n"))

        let written = try await CoreTest.waitForWritten(transport) { $0.filter { $0.kind == .automaticInput }.count == 2 }
        XCTAssertEqual(written.filter { $0.channel == 4 && $0.kind != .credit }, [
            .automaticInput(4, Array("\u{1b}[48;41;50;2173;1200t".utf8)),
            .automaticInput(4, Array("\u{1b}[?1;6;1R".utf8)),
        ])
    }

    /// The terminal clusters graphemes (mode 2027) from the start, as Herdr's desktop's does and core's from 0.1.17
    /// (app `vt.rs`, core `ghostty-vt`: `OPT_MODE_DEFAULT`): each of these takes two cells there, so the cursor after
    /// it is where core has it, through the paint's soft reset and in live output alike.
    func testGraphemesTakeTheCellsTheyTakeInCore() async throws {
        let (transport, connection) = try await opened()
        let pane = HerdrCorePane(
            connection: connection, offersAutomaticInput: true, address: "t1", geometry: Self.phone, display: Self.display, copies: true
        )
        let running = Task { await pane.run() }
        defer { running.cancel() }
        let attach = try await Self.waitForTheAttach(transport)
        // Core's paint begins with a soft reset (ghostty-vt `paint`).
        await transport.serve(CoreTest.reply(attach, Self.attached(channel: 4, columns: 50, rows: 41))
            + CoreTest.frame(4, "\u{1b}[!ppaint"))
        _ = await Self.next(pane.updates)
        // VS16, a ZWJ family, a flag, a skin tone.
        let sequences = ["\u{270d}\u{fe0f}", "\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}", "\u{1f1fa}\u{1f1f8}", "\u{1f44d}\u{1f3fd}"]
        for sequence in sequences {
            await transport.serve(CoreTest.frame(4, "\r\nx\(sequence)\u{1b}[6n"))
        }

        let written = try await CoreTest.waitForWritten(transport) {
            $0.filter { $0.kind == .automaticInput }.count == sequences.count
        }
        XCTAssertEqual(
            written.filter { $0.kind == .automaticInput },
            (2...5).map { .automaticInput(4, Array("\u{1b}[\($0);4R".utf8)) }
        )
    }

    /// A load's terminal clusters graphemes as the pane's on screen does (`defaultProducer`), so the terminal that takes
    /// the screen puts an emoji sequence in the cells core puts it in.
    func testALoadsTerminalClustersGraphemesAsThePaneOnScreensDoes() async throws {
        let (transport, connection) = try await opened()
        let shown = try await Self.shownPane(transport, connection)
        let load = HerdrCorePane(
            connection: connection, offersAutomaticInput: true, address: "t1", loadingFrom: shown, history: 5_000, copies: true
        )
        let loading = Task { await load.run() }
        defer { loading.cancel() }
        let attach = try await Self.waitForTheAttach(transport, count: 2)
        await transport.serve(CoreTest.reply(attach, Self.attached(channel: 6, columns: 50, rows: 41))
            + CoreTest.paint(6, "\u{18}\u{1b}[!pearlier\r\n$ "))
        let handed = await Self.next(load.updates)
        guard case .terminal = handed else { return XCTFail("got \(String(describing: handed))") }

        let shownHeard = await shown.heard()
        await load.takeOver(from: try XCTUnwrap(shownHeard))
        // A ZWJ family: two cells there, six without clustering.
        await transport.serve(CoreTest.frame(6, "\r\nx\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}\u{1b}[6n"))
        let written = try await CoreTest.waitForWritten(transport) { $0.contains { $0.channel == 6 && $0.kind == .automaticInput } }
        XCTAssertEqual(written.filter { $0.channel == 6 && $0.kind == .automaticInput }, [
            .automaticInput(6, Array("\u{1b}[3;4R".utf8)),
        ])
    }

    /// Answers go as DATA where the hello or the attach doesn't offer AUTOMATIC_INPUT, as core 0.1.11's don't: core
    /// ignores a kind it doesn't know (`schema/README.md`), and DATA is what it takes.
    func testAnswersGoAsDataWhereTheHelloOrTheAttachDoesNotOfferAutomaticInput() async throws {
        for (hello, attachOffers) in [(false, true), (true, false)] {
            let (transport, connection) = try await opened()
            let pane = HerdrCorePane(
                connection: connection, offersAutomaticInput: hello, address: "t1", geometry: Self.phone, display: Self.display, copies: true
            )
            let running = Task { await pane.run() }
            let attach = try await Self.waitForTheAttach(transport)
            await transport.serve(CoreTest.reply(attach, Self.attached(channel: 4, columns: 50, rows: 41, automaticInput: attachOffers))
                + CoreTest.paint(4, "paint\u{1b}[?2048h"))

            let written = try await CoreTest.waitForWritten(transport) { $0.contains { $0.channel == 4 && $0.kind == .data } }
            XCTAssertEqual(
                written.filter { $0.channel == 4 && $0.kind != .credit },
                [.data(4, Array("\u{1b}[48;41;50;2173;1200t".utf8))],
                "hello \(hello), attach \(attachOffers)"
            )
            running.cancel()
        }
    }

    /// A program in mode 2048 hears the phone's grid each time the phone's terminal takes it, as the desktop's does
    /// when its pane takes a size (app `terminal.rs` `fit`): after the phone's touch or rotation, and after a new cell at
    /// the phone's grid. A grid another viewer gave core is that viewer's to report, so the phone sends none for it.
    func testASizeReportGoesForEachGridThePhoneGaveCoreAlone() async throws {
        let (transport, connection) = try await opened()
        let subscription = try await Self.subscribed(transport, connection)
        let pane = HerdrCorePane(
            connection: connection, offersAutomaticInput: true, address: "t1", geometry: Self.phone, display: Self.display, copies: true
        )
        let running = Task { await pane.run() }
        defer { running.cancel() }
        let attach = try await Self.waitForTheAttach(transport)
        await transport.serve(CoreTest.reply(attach, Self.attached(channel: 4, columns: 50, rows: 41))
            + CoreTest.paint(4, "paint\u{1b}[?2048h"))
        _ = await Self.next(pane.updates)

        await transport.serve(CoreTest.frame(3, Self.sized(6, columns: 132, rows: 40)))
        _ = await Self.next(pane.updates)
        pane.touched()
        _ = try await CoreTest.waitForWritten(transport) { $0.contains(.resize(4, columns: 50, rows: 41)) }
        await transport.serve(CoreTest.frame(3, Self.sized(7, columns: 50, rows: 41)))
        _ = await Self.next(pane.updates)
        let landscape = HerdrCorePane.Geometry(columns: 93, rows: 18, cell: Self.cell)
        pane.update(geometry: landscape, display: Self.display, focused: false)
        _ = try await CoreTest.waitForWritten(transport) { $0.contains(.resize(4, columns: 93, rows: 18)) }
        await transport.serve(CoreTest.frame(3, Self.sized(8, columns: 93, rows: 18)))
        _ = await Self.next(pane.updates)
        let larger = GhosttyTerminalCellDisplayMetrics(pixelWidth: 30, pixelHeight: 66, contentScale: 3)
        pane.update(geometry: HerdrCorePane.Geometry(columns: 93, rows: 18, cell: larger), display: Self.display, focused: false)
        _ = try await CoreTest.waitForWritten(transport) { $0.filter { $0.kind == .automaticInput }.count == 4 }
        try await Task.sleep(for: .milliseconds(100))

        withExtendedLifetime(subscription) {}
        let reports = try await CoreTest.writtenFrames(transport).filter { $0.kind == .automaticInput }
        XCTAssertEqual(reports.map { String(decoding: $0.payload, as: UTF8.self) }, [
            "\u{1b}[48;41;50;2173;1200t",
            "\u{1b}[48;41;50;2173;1200t",
            "\u{1b}[48;18;93;954;2232t",
            "\u{1b}[48;18;93;1188;2790t",
        ])
    }

    /// The terminal takes no pictures: a program's question whether it can show them gets no answer from the phone,
    /// while the question after it does.
    func testThePanesTerminalAnswersNoPictureQuestion() async throws {
        let (transport, connection) = try await opened()
        let pane = HerdrCorePane(
            connection: connection, offersAutomaticInput: true, address: "t1", geometry: Self.phone, display: Self.display, copies: true
        )
        let running = Task { await pane.run() }
        defer { running.cancel() }
        let attach = try await Self.waitForTheAttach(transport)
        await transport.serve(CoreTest.reply(attach, Self.attached(channel: 4, columns: 50, rows: 41)) + CoreTest.paint(4, "paint"))
        _ = await Self.next(pane.updates)

        await transport.serve(CoreTest.frame(4, "\u{1b}_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\u{1b}\\\u{1b}[?2048h"))
        _ = try await CoreTest.waitForWritten(transport) { $0.contains { $0.kind == .automaticInput } }
        try await Task.sleep(for: .milliseconds(100))

        let sent = try await CoreTest.writtenFrames(transport).filter { $0.channel == 4 && $0.kind != .credit }
        XCTAssertEqual(sent, [.automaticInput(4, Array("\u{1b}[48;41;50;2173;1200t".utf8))])
    }

    /// A program's copy goes to the pane's owner, the last of each chunk, and core hears nothing back: not for a copy,
    /// and not for a program's question what the clipboard holds.
    func testAProgramsCopyGoesToTheOwnerTheLastOfEachChunk() async throws {
        let (transport, connection) = try await opened()
        let pane = HerdrCorePane(
            connection: connection, offersAutomaticInput: true, address: "t1", geometry: Self.phone, display: Self.display, copies: true
        )
        let running = Task { await pane.run() }
        defer { running.cancel() }
        let attach = try await Self.waitForTheAttach(transport)
        await transport.serve(CoreTest.reply(attach, Self.attached(channel: 4, columns: 50, rows: 41)) + CoreTest.paint(4, "paint"))
        _ = await Self.next(pane.updates)

        await transport.serve(CoreTest.frame(4, "\u{1b}]52;c;YQ==\u{07}\u{1b}]52;c;?\u{07}\u{1b}]52;c;Yg==\u{07}"))
        let copied = await Self.next(pane.updates)
        guard case .copied("b") = copied else { return XCTFail("got \(String(describing: copied))") }

        try await Task.sleep(for: .milliseconds(100))
        let sent = try await CoreTest.writtenFrames(transport).filter { $0.channel == 4 && $0.kind != .credit }
        XCTAssertEqual(sent, [], "the phone answered the program")
    }

    /// While the person doesn't allow programs to copy, a copy goes nowhere; allowed again, the next chunk's does.
    func testACopyGoesNowhereWhileCopiesArentAllowed() async throws {
        let (transport, connection) = try await opened()
        let pane = HerdrCorePane(
            connection: connection, offersAutomaticInput: true, address: "t1", geometry: Self.phone, display: Self.display, copies: false
        )
        let running = Task { await pane.run() }
        defer { running.cancel() }
        let attach = try await Self.waitForTheAttach(transport)
        await transport.serve(CoreTest.reply(attach, Self.attached(channel: 4, columns: 50, rows: 41)) + CoreTest.paint(4, "paint"))
        _ = await Self.next(pane.updates)
        let painted = await Self.next(pane.updates, changes: true)
        guard case .changed = painted else { return XCTFail("got \(String(describing: painted))") }

        await transport.serve(CoreTest.frame(4, "\u{1b}]52;c;YQ==\u{07}"))
        // A copy would be told before the chunk's change.
        let refused = await Self.next(pane.updates, changes: true)
        guard case .changed = refused else { return XCTFail("got \(String(describing: refused))") }
        pane.allowCopies(true)
        await transport.serve(CoreTest.frame(4, "\u{1b}]52;c;Yg==\u{07}"))
        let copied = await Self.next(pane.updates)
        guard case .copied("b") = copied else { return XCTFail("got \(String(describing: copied))") }
    }

    func testARefusedAttachEndsWithCoresError() async throws {
        let (transport, connection) = try await opened()
        let pane = HerdrCorePane(
            connection: connection, offersAutomaticInput: true, address: "t1", geometry: Self.phone, display: Self.display, copies: true
        )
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
        let pane = HerdrCorePane(
            connection: connection, offersAutomaticInput: true, address: "t1", geometry: Self.phone, display: Self.display, copies: true
        )
        let running = Task { await pane.run() }
        defer { running.cancel() }
        try await Self.waitForTheAttach(transport)
        await pane.detach()
        await transport.serve(CoreTest.reply(1, Self.attached(channel: 4, columns: 50, rows: 41)) + CoreTest.paint(4, "paint"))

        _ = try await CoreTest.waitForWritten(transport) { $0.contains(.close(4)) }
        let ended = await Self.next(pane.updates)
        XCTAssertEqual(ended.flatMap(Self.ending), .detached)
        XCTAssertFalse(pane.send(Data("x".utf8)))
    }

    // MARK: - Loading earlier output

    /// A load attaches the terminal again on the same connection with more history, at the grid core last heard from
    /// the pane on screen, not `resumed` where that grid is core's. Its terminal is handed over with core's whole
    /// picture, and until it takes over it says nothing on its stream: no size, no focus, no answer, no copy. Taking
    /// over with the phone's grid unchanged since it attached, it says no size either: core already holds that grid for
    /// it, from its attach, which came after the pane on screen last spoke. It answers from then on.
    func testALoadSaysNothingUntilItTakesOverAndNoSizeWhereItAttachedAtThePhonesGrid() async throws {
        let (transport, connection) = try await opened()
        let shown = try await Self.shownPane(transport, connection)
        let producers = CorePaneProducers()
        let load = HerdrCorePane(
            connection: connection, offersAutomaticInput: true, address: "t1", loadingFrom: shown, history: 5_000, copies: true,
            makeProducer: producers.factory
        )
        let loading = Task { await load.run() }
        defer { loading.cancel() }

        let attach = try await Self.waitForTheAttach(transport, count: 2)
        let params = try await Self.attachCalls(transport)[1]
        XCTAssertEqual(params["terminal"] as? String, "t1")
        XCTAssertEqual(params["cols"] as? Int, 50)
        XCTAssertEqual(params["rows"] as? Int, 41)
        XCTAssertEqual(params["history"] as? Int, 5_000)
        XCTAssertNil(params["resumed"], "core's size is the phone's")
        XCTAssertNil(params["observe"], "a typing viewer")
        await transport.serve(CoreTest.reply(attach, Self.attached(channel: 6, columns: 50, rows: 41))
            + CoreTest.paint(6, "\u{18}earlier\r\n$ \u{1b}[?2048h") + CoreTest.frame(6, "\u{1b}[?6n\u{1b}]52;c;YQ==\u{07}"))
        let handed = await Self.next(load.updates)
        guard case .terminal(_, 50, 41) = handed else { return XCTFail("got \(String(describing: handed))") }
        let pictured = await Self.next(load.updates, pictured: true)
        guard case .pictured = pictured else { return XCTFail("got \(String(describing: pictured))") }
        try await Self.waitUntil { producers.fed.count == 2 }
        try await Task.sleep(for: .milliseconds(100))
        let quiet = try await CoreTest.writtenFrames(transport).filter { $0.channel == 6 && $0.kind != .credit }
        XCTAssertEqual(quiet, [], "a load spoke before it took over")
        let copied = await Self.next(load.updates, within: .milliseconds(200))
        XCTAssertNil(copied, "a load passed a copy on")

        let shownHeard = await shown.heard()
        let heard = try XCTUnwrap(shownHeard)
        await load.takeOver(from: heard)
        await transport.serve(CoreTest.frame(6, "\u{1b}[?6n"))
        let written = try await CoreTest.waitForWritten(transport) { $0.contains { $0.channel == 6 && $0.kind == .automaticInput } }
        XCTAssertEqual(written.filter { $0.channel == 6 && $0.kind != .credit }, [
            .automaticInput(6, Array("\u{1b}[?2;3;1R".utf8)),
        ])
        XCTAssertEqual(producers.sizes, [[50, 41]])
    }

    /// The phone turned during a load, so the pane on screen told core the new grid, after the load had attached at the
    /// one before: once the pane on screen leaves, core would take the load's grid from its attach, so the load says the
    /// phone's grid as it takes over.
    func testALoadTakingOverAfterThePhoneTurnedSaysThePhonesNewGrid() async throws {
        let (transport, connection) = try await opened()
        let subscription = try await Self.subscribed(transport, connection)
        let shown = try await Self.shownPane(transport, connection)
        let load = HerdrCorePane(
            connection: connection, offersAutomaticInput: true, address: "t1", loadingFrom: shown, history: 5_000, copies: true
        )
        let loading = Task { await load.run() }
        defer { loading.cancel() }
        let attach = try await Self.waitForTheAttach(transport, count: 2)
        await transport.serve(CoreTest.reply(attach, Self.attached(channel: 6, columns: 50, rows: 41))
            + CoreTest.paint(6, "\u{18}earlier\r\n$ "))
        let handed = await Self.next(load.updates)
        guard case .terminal(_, 50, 41) = handed else { return XCTFail("got \(String(describing: handed))") }

        let landscape = HerdrCorePane.Geometry(columns: 81, rows: 23, cell: Self.phone.cell)
        shown.update(geometry: landscape, display: Self.display, focused: true)
        _ = try await CoreTest.waitForWritten(transport) { $0.contains(.resize(4, columns: 81, rows: 23)) }
        await transport.serve(CoreTest.frame(3, Self.sized(6, columns: 81, rows: 23)))
        let resized = await Self.next(shown.updates)
        guard case .resized(81, 23) = resized else { return XCTFail("got \(String(describing: resized))") }

        let shownHeard = await shown.heard()
        let heard = try XCTUnwrap(shownHeard)
        XCTAssertTrue(heard.leads)
        await load.takeOver(from: heard)
        try await Task.sleep(for: .milliseconds(100))
        withExtendedLifetime(subscription) {}
        let written = try await CoreTest.writtenFrames(transport)
        XCTAssertEqual(written.filter { $0.channel == 6 && $0.kind != .credit }, [.resize(6, columns: 81, rows: 23)])
    }

    /// The phone turned as a load took over, before core answered the pane on screen with the new grid, as when the
    /// turn brings the scroll to rest and the load's picture is in: the phone's grid is still its own, and the load says
    /// it, or core would give the terminal the load's grid from its attach once the pane on screen leaves.
    func testALoadTakingOverAsThePhoneTurnsSaysThePhonesNewGridBeforeCoreAnswers() async throws {
        let (transport, connection) = try await opened()
        let subscription = try await Self.subscribed(transport, connection)
        let shown = try await Self.shownPane(transport, connection)
        let load = HerdrCorePane(
            connection: connection, offersAutomaticInput: true, address: "t1", loadingFrom: shown, history: 5_000, copies: true
        )
        let loading = Task { await load.run() }
        defer { loading.cancel() }
        let attach = try await Self.waitForTheAttach(transport, count: 2)
        await transport.serve(CoreTest.reply(attach, Self.attached(channel: 6, columns: 50, rows: 41))
            + CoreTest.paint(6, "\u{18}earlier\r\n$ "))
        let handed = await Self.next(load.updates)
        guard case .terminal(_, 50, 41) = handed else { return XCTFail("got \(String(describing: handed))") }

        let landscape = HerdrCorePane.Geometry(columns: 81, rows: 23, cell: Self.phone.cell)
        shown.update(geometry: landscape, display: Self.display, focused: true)
        _ = try await CoreTest.waitForWritten(transport) { $0.contains(.resize(4, columns: 81, rows: 23)) }

        let shownHeard = await shown.heard()
        let heard = try XCTUnwrap(shownHeard)
        XCTAssertTrue(heard.leads)
        await load.takeOver(from: heard)
        try await Task.sleep(for: .milliseconds(100))
        withExtendedLifetime(subscription) {}
        let written = try await CoreTest.writtenFrames(transport)
        XCTAssertEqual(written.filter { $0.channel == 6 && $0.kind != .credit }, [.resize(6, columns: 81, rows: 23)])
    }

    /// A load attached `resumed`, the size another viewer's, and then a touch on the phone took the size: core holds no
    /// activity for the load, so once the pane on screen leaves it would give the size back to the other viewer; the
    /// load says the phone's grid as it takes over.
    func testAResumedLoadTakingOverAfterThePhoneTookTheSizeSaysThePhonesGrid() async throws {
        let (transport, connection) = try await opened()
        let subscription = try await Self.subscribed(transport, connection)
        let shown = try await Self.shownPane(transport, connection)
        await transport.serve(CoreTest.frame(3, Self.sized(6, columns: 132, rows: 40)))
        let wide = await Self.next(shown.updates)
        guard case .resized(132, 40) = wide else { return XCTFail("got \(String(describing: wide))") }
        let load = HerdrCorePane(
            connection: connection, offersAutomaticInput: true, address: "t1", loadingFrom: shown, history: 5_000, copies: true
        )
        let loading = Task { await load.run() }
        defer { loading.cancel() }
        let attach = try await Self.waitForTheAttach(transport, count: 2)
        let params = try await Self.attachCalls(transport)[1]
        XCTAssertEqual(params["resumed"] as? Bool, true)
        await transport.serve(CoreTest.reply(attach, Self.attached(channel: 6, columns: 132, rows: 40))
            + CoreTest.paint(6, "\u{18}earlier\r\n$ "))
        _ = await Self.next(load.updates)

        shown.touched()
        _ = try await CoreTest.waitForWritten(transport) { $0.contains(.resize(4, columns: 50, rows: 41)) }
        await transport.serve(CoreTest.frame(3, Self.sized(7, columns: 50, rows: 41)))
        let taken = await Self.next(shown.updates)
        guard case .resized(50, 41) = taken else { return XCTFail("got \(String(describing: taken))") }

        let shownHeard = await shown.heard()
        let heard = try XCTUnwrap(shownHeard)
        XCTAssertTrue(heard.leads)
        await load.takeOver(from: heard)
        try await Task.sleep(for: .milliseconds(100))
        withExtendedLifetime(subscription) {}
        let written = try await CoreTest.writtenFrames(transport)
        XCTAssertEqual(written.filter { $0.channel == 6 && $0.kind != .credit }, [.resize(6, columns: 50, rows: 41)])
    }

    /// A load attached at the phone's grid; then another viewer took the size, and a touch on the phone took it back.
    /// Core holds that viewer's activity after the load's attach, so once the pane on screen leaves it would give the
    /// size back to that viewer: the load says the phone's grid as it takes over.
    func testALoadTakingOverAfterThePhoneTookTheSizeBackSaysThePhonesGrid() async throws {
        let (transport, connection) = try await opened()
        let subscription = try await Self.subscribed(transport, connection)
        let shown = try await Self.shownPane(transport, connection)
        let load = HerdrCorePane(
            connection: connection, offersAutomaticInput: true, address: "t1", loadingFrom: shown, history: 5_000, copies: true
        )
        let loading = Task { await load.run() }
        defer { loading.cancel() }
        let attach = try await Self.waitForTheAttach(transport, count: 2)
        let params = try await Self.attachCalls(transport)[1]
        XCTAssertNil(params["resumed"], "core's size is the phone's")
        await transport.serve(CoreTest.reply(attach, Self.attached(channel: 6, columns: 50, rows: 41))
            + CoreTest.paint(6, "\u{18}earlier\r\n$ "))
        let handed = await Self.next(load.updates)
        guard case .terminal(_, 50, 41) = handed else { return XCTFail("got \(String(describing: handed))") }

        await transport.serve(CoreTest.frame(3, Self.sized(6, columns: 81, rows: 52)))
        let mac = await Self.next(load.updates)
        guard case .resized(81, 52) = mac else { return XCTFail("got \(String(describing: mac))") }
        shown.touched()
        _ = try await CoreTest.waitForWritten(transport) { $0.contains(.resize(4, columns: 50, rows: 41)) }
        await transport.serve(CoreTest.frame(3, Self.sized(7, columns: 50, rows: 41)))
        let back = await Self.next(load.updates)
        guard case .resized(50, 41) = back else { return XCTFail("got \(String(describing: back))") }
        _ = await Self.next(shown.updates)
        let phone = await Self.next(shown.updates)
        guard case .resized(50, 41) = phone else { return XCTFail("got \(String(describing: phone))") }

        let shownHeard = await shown.heard()
        let heard = try XCTUnwrap(shownHeard)
        XCTAssertTrue(heard.leads)
        await load.takeOver(from: heard)
        try await Task.sleep(for: .milliseconds(100))
        withExtendedLifetime(subscription) {}
        let written = try await CoreTest.writtenFrames(transport)
        XCTAssertEqual(written.filter { $0.channel == 6 && $0.kind != .credit }, [.resize(6, columns: 50, rows: 41)])
    }

    /// A load holds the pane it loads for only until it has what that pane told core: the pane, and its terminal, go
    /// once nothing else holds them.
    func testALoadLetsThePaneItLoadsForGoOnceItHasWhatThatPaneToldCore() async throws {
        let (transport, connection) = try await opened()
        weak var released: HerdrCorePane?
        var load: HerdrCorePane?
        var loading: Task<Void, Never>?
        defer { loading?.cancel() }
        do {
            let shown = try await Self.shownPane(transport, connection)
            released = shown
            let made = HerdrCorePane(
                connection: connection, offersAutomaticInput: true, address: "t1", loadingFrom: shown, history: 5_000,
                copies: true
            )
            load = made
            loading = Task { await made.run() }
            try await Self.waitForTheAttach(transport, count: 2)
            // As the screen leaves the pane on screen once the load took over.
            await shown.detach()
        }
        try await Self.waitUntil { released == nil }
        withExtendedLifetime(load) {}
    }

    /// Where core's size is another viewer's, a load attaches `resumed`, so core takes no size from it, and its picture,
    /// drawn at core's grid, goes into a terminal at that grid; taking over, it says no size either.
    func testALoadOfATerminalAnotherViewerSizedAttachesResumedAtCoresGrid() async throws {
        let (transport, connection) = try await opened()
        let subscription = try await Self.subscribed(transport, connection)
        let shown = try await Self.shownPane(transport, connection)
        await transport.serve(CoreTest.frame(3, Self.sized(6, columns: 132, rows: 40)))
        let resized = await Self.next(shown.updates)
        guard case .resized(132, 40) = resized else { return XCTFail("got \(String(describing: resized))") }

        let producers = CorePaneProducers()
        let load = HerdrCorePane(
            connection: connection, offersAutomaticInput: true, address: "t1", loadingFrom: shown, history: 10_000, copies: true,
            makeProducer: producers.factory
        )
        let loading = Task { await load.run() }
        defer { loading.cancel() }
        let attach = try await Self.waitForTheAttach(transport, count: 2)
        let params = try await Self.attachCalls(transport)[1]
        XCTAssertEqual(params["cols"] as? Int, 50)
        XCTAssertEqual(params["rows"] as? Int, 41)
        XCTAssertEqual(params["history"] as? Int, 10_000)
        XCTAssertEqual(params["resumed"] as? Bool, true)
        await transport.serve(CoreTest.reply(attach, Self.attached(channel: 6, columns: 132, rows: 40))
            + CoreTest.paint(6, "\u{18}earlier\r\n$ "))
        let handed = await Self.next(load.updates)
        guard case .terminal(_, 132, 40) = handed else { return XCTFail("got \(String(describing: handed))") }

        let shownHeard = await shown.heard()
        let heard = try XCTUnwrap(shownHeard)
        XCTAssertFalse(heard.leads)
        await load.takeOver(from: heard)
        try await Task.sleep(for: .milliseconds(100))
        withExtendedLifetime(subscription) {}
        let written = try await CoreTest.writtenFrames(transport)
        XCTAssertEqual(written.filter { $0.channel == 6 && $0.kind != .credit }, [], "the load took the size")
        XCTAssertEqual(producers.sizes, [[132, 40]])
    }

    /// Core's grid changes while a load's picture is still coming in, as when the phone turns: the picture, made for
    /// the grid of core's answer, goes into the terminal at that grid, as the pane on screen took its own, and the
    /// terminal takes the new grid once the picture is in, before it is handed over.
    func testALoadTakesAGridCoreGaveDuringItsPictureOnceThePictureIsIn() async throws {
        let (transport, connection) = try await opened()
        let subscription = try await Self.subscribed(transport, connection)
        let shown = try await Self.shownPane(transport, connection)
        let producers = CorePaneProducers()
        let load = HerdrCorePane(
            connection: connection, offersAutomaticInput: true, address: "t1", loadingFrom: shown, history: 5_000, copies: true,
            makeProducer: producers.factory
        )
        let loading = Task { await load.run() }
        defer { loading.cancel() }
        let attach = try await Self.waitForTheAttach(transport, count: 2)
        await transport.serve(CoreTest.reply(attach, Self.attached(channel: 6, columns: 50, rows: 41))
            + CoreTest.frame(6, "\u{18}earlier\r\n") + CoreTest.frame(3, Self.sized(6, columns: 93, rows: 18))
            + CoreTest.paint(6, "$ "))

        let handed = await Self.next(load.updates)
        guard case .terminal(_, 93, 18) = handed else { return XCTFail("got \(String(describing: handed))") }
        withExtendedLifetime(subscription) {}
        XCTAssertEqual(producers.log, [
            .size(50, 41), .feed(Array("\u{18}earlier\r\n".utf8)), .feed(Array(CoreTest.painted("$ ").utf8)), .size(93, 18),
        ])
    }

    /// A load whose picture core dropped, too big for its queue, gets the program's output first: where core marks its
    /// pictures, as the pane on screen's picture shows, the load ends at once; where it doesn't, as 0.1.11 doesn't, it
    /// waits for the picture. Either way its terminal is never handed over without it, past any limit.
    func testALoadWhosePictureCoreDroppedIsNeverHandedOver() async throws {
        for marked in [true, false] {
            let (transport, connection) = try await opened()
            let shown = try await Self.shownPane(transport, connection, picture: marked ? "\u{18}$ " : "$ ")
            let load = HerdrCorePane(
                connection: connection, offersAutomaticInput: true, address: "t1", loadingFrom: shown, history: 5_000, copies: true
            )
            let loading = Task { await load.run() }
            defer { loading.cancel() }
            let attach = try await Self.waitForTheAttach(transport, count: 2)
            await transport.serve(CoreTest.reply(attach, Self.attached(channel: 6, columns: 50, rows: 41))
                + CoreTest.frame(6, "output\r\n"))

            let event = await Self.next(load.updates, within: HerdrCorePane.pictureLimit + .milliseconds(500))
            if marked {
                XCTAssertEqual(event.flatMap(Self.ending), .undrawable)
            } else {
                XCTAssertNil(event, "handed over without core's picture")
            }
        }
    }

    /// A load whose attach core doesn't answer in time ends as one core sent no picture for, alone: the connection and
    /// the pane on screen stay, its output still coming.
    func testALoadWhoseAttachCoreDoesntAnswerInTimeEndsAlone() async throws {
        let (transport, connection) = try await opened(reply: .seconds(2))
        let shown = try await Self.shownPane(transport, connection)
        let load = HerdrCorePane(
            connection: connection, offersAutomaticInput: true, address: "t1", loadingFrom: shown, history: 5_000, copies: true
        )
        let loading = Task { await load.run() }
        defer { loading.cancel() }
        try await Self.waitForTheAttach(transport, count: 2)

        let event = await Self.next(load.updates, within: .seconds(4))
        XCTAssertEqual(event.flatMap(Self.ending), .undrawable)
        await transport.serve(CoreTest.frame(4, "output\r\n"))
        let output = await Self.next(shown.updates, changes: true)
        guard case .changed = output else { return XCTFail("the pane on screen got \(String(describing: output))") }
        let closes = await transport.closes
        XCTAssertEqual(closes, [])
    }

    /// Core cuts a load's picture short when the program's output takes its queue for the stream past 4 MiB, and paints
    /// the terminal again without history: the load ends at once, before that picture goes into its terminal, whether
    /// it comes in a chunk of its own or in the one the first picture began in.
    func testALoadWhosePictureCoreCutShortEndsBeforeThePictureWithoutHistory() async throws {
        for together in [false, true] {
            let (transport, connection) = try await opened()
            let shown = try await Self.shownPane(transport, connection)
            let producers = CorePaneProducers()
            let load = HerdrCorePane(
                connection: connection, offersAutomaticInput: true, address: "t1", loadingFrom: shown, history: 5_000, copies: true,
                makeProducer: producers.factory
            )
            let loading = Task { await load.run() }
            defer { loading.cancel() }
            let attach = try await Self.waitForTheAttach(transport, count: 2)
            let begun = "\u{18}earlier\r\n", again = "\u{18}" + CoreTest.painted("$ ")
            await transport.serve(CoreTest.reply(attach, Self.attached(channel: 6, columns: 50, rows: 41))
                + (together ? CoreTest.frame(6, begun + again) : CoreTest.frame(6, begun) + CoreTest.frame(6, again)))

            let event = await Self.next(load.updates)
            XCTAssertEqual(event.flatMap(Self.ending), .undrawable, together ? "one chunk" : "two chunks")
            XCTAssertEqual(producers.log, [.size(50, 41)] + (together ? [] : [.feed(Array(begun.utf8))]))
        }
    }

    /// A load for a pane that has left asks core nothing.
    func testALoadForAPaneThatLeftAsksNothing() async throws {
        let (transport, connection) = try await opened()
        let shown = try await Self.shownPane(transport, connection)
        await shown.detach()
        let load = HerdrCorePane(
            connection: connection, offersAutomaticInput: true, address: "t1", loadingFrom: shown, history: 5_000, copies: true
        )
        let loading = Task { await load.run() }
        defer { loading.cancel() }

        let ended = await Self.next(load.updates)
        XCTAssertEqual(ended.flatMap(Self.ending), .detached)
        let attaches = try await Self.attachCalls(transport)
        XCTAssertEqual(attaches.count, 1)
    }

    // MARK: - Support

    /// A pane on screen, attached on channel 4 at the phone's grid with `picture`, core's own since 0.1.22, with the
    /// keys.
    private static func shownPane(
        _ transport: FakeBridgeTransport, _ connection: HerdrCoreConnection, picture: String = "\u{18}$ "
    ) async throws -> HerdrCorePane {
        let pane = HerdrCorePane(
            connection: connection, offersAutomaticInput: true, address: "t1", geometry: phone, display: display, copies: true
        )
        Task { await pane.run() }
        let attach = try await waitForTheAttach(transport)
        await transport.serve(CoreTest.reply(attach, attached(channel: 4, columns: 50, rows: 41)) + CoreTest.paint(4, picture))
        _ = await next(pane.updates)
        pane.update(geometry: phone, display: display, focused: true)
        _ = try await CoreTest.waitForWritten(transport) { $0.contains(.focus(4, focused: true)) }
        return pane
    }

    private func opened(reply: Duration = .seconds(10)) async throws -> (FakeBridgeTransport, HerdrCoreConnection) {
        let transport = FakeBridgeTransport()
        let timing = HerdrCoreConnection.Timing(reply: reply, subscription: .seconds(45))
        let connection = HerdrCoreConnection(transport: transport, timing: timing, clock: ContinuousClock(), onEnd: { _ in })
        await transport.serve(try CoreTest.hello())
        _ = try await connection.open()
        return (transport, connection)
    }

    /// The `count`th attach call's id, once written: core's answers to it can't come before.
    @discardableResult
    private static func waitForTheAttach(_ transport: FakeBridgeTransport, count: Int = 1) async throws -> UInt64 {
        try await CoreTest.waitForWritten(transport) { ((try? attaches($0)) ?? []).count >= count }
        let written = try await CoreTest.writtenFrames(transport)
        return try attaches(written)[count - 1].id
    }

    private static func attachCalls(_ transport: FakeBridgeTransport) async throws -> [[String: Any]] {
        try attaches(try await CoreTest.writtenFrames(transport)).map(\.params)
    }

    private static func attaches(_ frames: [HerdrCoreFrame]) throws -> [(id: UInt64, params: [String: Any])] {
        try frames.compactMap { frame in
            guard frame.channel == 0, frame.kind == .data,
                  let call = try JSONSerialization.jsonObject(with: Data(frame.payload)) as? [String: Any],
                  call["method"] as? String == "terminal.attach", let id = call["id"] as? Int
            else { return nil }
            return (UInt64(id), call["params"] as? [String: Any] ?? [:])
        }
    }

    /// The terminals' events on channel 3, as the app's link subscribes for them on the pane's connection.
    private static func subscribed(
        _ transport: FakeBridgeTransport,
        _ connection: HerdrCoreConnection
    ) async throws -> HerdrCoreSubscription<HerdrCoreTerminalSnapshot, HerdrCoreEvent> {
        let subscribing = try await connection.subscribe(snapshot: HerdrCoreTerminalSnapshot.self, event: HerdrCoreEvent.self)
        await transport.serve(CoreTest.reply(1, #"{"channel":3,"seq":5,"terminals":[]}"#))
        return try await subscribing.value
    }

    private static func sized(_ seq: UInt64, columns: Int, rows: Int) -> String {
        CoreTest.event(seq, type: "size", terminal: "t1", data: #"{"cols":\#(columns),"rows":\#(rows)}"#)
    }

    private struct Late: Error {}

    private static func waitUntil(_ done: () -> Bool) async throws {
        for _ in 0..<500 {
            if done() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw Late()
    }

    /// As core 0.1.22 answers an attach; `automaticInput` false answers as 0.1.11 does, without the key.
    private static func attached(channel: UInt32, columns: Int, rows: Int, automaticInput: Bool = true) -> String {
        let offer = automaticInput ? #""automatic_input":true,"# : ""
        return #"{\#(offer)"channel":\#(channel),"resize_notifications":false,"terminal":{"address":"t1","cols":\#(columns),"rows":\#(rows)}}"#
    }

    private static func ending(_ event: HerdrCorePane.Event) -> HerdrCorePane.Ending? {
        if case .ended(let ending) = event { return ending }
        return nil
    }

    /// The stream's next event, within `within`; past core's answer and the changes each chunk tells of, and past the
    /// whole picture's arrival, unless they're asked for.
    private static func next(
        _ updates: AsyncStream<HerdrCorePane.Event>, changes: Bool = false, pictured: Bool = false, within: Duration = .seconds(5)
    ) async -> HerdrCorePane.Event? {
        await withTaskGroup(of: HerdrCorePane.Event?.self) { group in
            group.addTask {
                var iterator = updates.makeAsyncIterator()
                while let event = await iterator.next() {
                    if !changes, case .changed = event { continue }
                    if !changes, case .opened = event { continue }
                    if !pictured, case .pictured = event { continue }
                    return event
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: within)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}

/// Real producers that record what they're fed and the sizes they take, in order.
private final class CorePaneProducers: Sendable {
    enum Step: Equatable {
        case feed([UInt8])
        case size(UInt16, UInt16)
    }

    private let state = Mutex<[Step]>([])

    var log: [Step] { state.withLock { $0 } }
    var fed: [[UInt8]] {
        log.compactMap { if case .feed(let bytes) = $0 { bytes } else { nil } }
    }
    var sizes: [[UInt16]] {
        log.compactMap { if case .size(let columns, let rows) = $0 { [columns, rows] } else { nil } }
    }

    var factory: HerdrCorePane.ProducerFactory {
        { [self] columns, rows in
            Recording(
                producer: try HerdrPaneProducer(columns: columns, rows: rows, images: false, answers: true, copies: true),
                owner: self
            )
        }
    }

    fileprivate func record(feed bytes: [UInt8]) { state.withLock { $0.append(.feed(bytes)) } }
    fileprivate func record(size columns: UInt16, _ rows: UInt16) { state.withLock { $0.append(.size(columns, rows)) } }

    private final class Recording: HerdrPaneProducing {
        let producer: HerdrPaneProducer
        let owner: CorePaneProducers

        init(producer: HerdrPaneProducer, owner: CorePaneProducers) {
            self.producer = producer
            self.owner = owner
        }

        func retainTerminal() throws -> HerdrRetainedTerminal { try producer.retainTerminal() }

        func takeReplies() -> [UInt8] { producer.takeReplies() }

        func allowCopies(_ allowed: Bool) { producer.allowCopies(allowed) }

        func takeCopy() -> String? { producer.takeCopy() }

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
