import GhosttyKit
import SwiftUI
import UIKit
import XCTest
@testable import Remux

/// `HerdrCoreScreenModel` over an in-memory core link, with real terminals and Ghostty renderers: which terminal is
/// attached as the session comes on screen and leaves it, and what the screen may do while a terminal isn't attached.
@MainActor
final class HerdrCoreScreenModelTests: XCTestCase {
    private static let core = "core-1"
    private static let layout = #"{"spaces":[{"id":"s","name":"work","tabs":["#
        + #"{"id":"a","name":"","root":{"id":"a","type":"row","children":[{"id":"p1","type":"block","content":{"terminal":"t1"}}]}},"#
        + #"{"id":"b","name":"","root":{"id":"b","type":"row","children":[{"id":"p2","type":"block","content":{"terminal":"t2"}}]}}"#
        + "]}]}"

    private var harnesses: [Harness] = []
    private var windows: [UIWindow] = []

    override func tearDown() async throws {
        for window in windows { window.isHidden = true }
        windows.removeAll()
        for harness in harnesses { await harness.model.stop() }
        harnesses.removeAll()
    }

    // MARK: - Only the session on screen is attached

    /// A session opened behind another, or listed again while it isn't shown, attaches nothing until it comes on
    /// screen.
    func testASessionOffScreenAttachesNothingUntilItIsShown() async throws {
        let harness = try await makeHarness()
        harness.model.prepareViewport(size: Self.screen, scale: 3)
        try await Task.sleep(for: .milliseconds(200))
        let early = try await Self.calls(harness.transport, "terminal.attach")
        XCTAssertEqual(early.count, 0, "a session nobody looks at attached")

        harness.model.setSelected(true)
        let attach = try await Self.call(harness.transport, "terminal.attach")
        XCTAssertEqual(attach.params["terminal"] as? String, "t1")
    }

    /// Going Home or to another session leaves the attach, as a tab switch does, and keeps the last picture;
    /// coming back attaches again.
    func testLeavingTheScreenLeavesTheAttachAndKeepsThePictureUntilItComesBack() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4)

        harness.model.setSelected(false)
        try await Self.waitUntil("the attach wasn't left") {
            (try? await CoreTest.writtenFrames(harness.transport))?.contains(.close(4)) == true
        }
        XCTAssertTrue(harness.model.surface?.renderer === shown, "the last picture went")
        XCTAssertFalse(shown.isClosing)
        XCTAssertFalse(harness.model.isInputAvailable)

        harness.model.setSelected(true)
        let again = try await Self.call(harness.transport, "terminal.attach", index: 1)
        XCTAssertEqual(again.params["terminal"] as? String, "t1")
        XCTAssertTrue(harness.model.surface?.renderer === shown, "the picture went before the new attach drew")
    }

    /// The link drops and opens again: a session that isn't shown stays unattached on the new connection until it is
    /// shown.
    func testANewConnectionAttachesNothingForASessionOffScreen() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        harness.model.setSelected(false)
        let second = await harness.opener.bridge()
        await harness.transport.finishServing()
        try await Self.serveCore(second)
        try await Self.waitUntil("the new connection didn't list") { harness.model.isConnected && harness.links.link(harness.server)?.listed != nil }
        try await Task.sleep(for: .milliseconds(200))
        let attaches = try await Self.calls(second, "terminal.attach")
        XCTAssertEqual(attaches.count, 0, "a reconnect attached a session nobody looks at")

        harness.model.setSelected(true)
        let attach = try await Self.call(second, "terminal.attach")
        XCTAssertEqual(attach.params["terminal"] as? String, "t1")
    }

    /// The link pauses behind the app and resumes on return: a session that isn't shown stays unattached once the link
    /// lists again, until it is shown.
    func testComingBackAttachesNothingForASessionOffScreen() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        harness.model.setSelected(false)
        Self.appLeaves(harness)
        Self.appReturns(harness)
        try await Self.serveSubscription(harness.transport, index: 1, channel: 5)
        try await Self.waitUntil("the link didn't list again") { harness.links.link(harness.server)?.listed != nil }
        try await Task.sleep(for: .milliseconds(200))
        let attaches = try await Self.calls(harness.transport, "terminal.attach")
        XCTAssertEqual(attaches.count, 1, "coming back attached a session nobody looks at")

        harness.model.setSelected(true)
        let attach = try await Self.call(harness.transport, "terminal.attach", index: 1)
        XCTAssertEqual(attach.params["terminal"] as? String, "t1")
    }

    // MARK: - The app away

    /// Behind the app the session leaves its attach, as its link ends the subscription on the connection it keeps, and
    /// the last picture stays; back in front the terminal on screen attaches again on that connection at once, beside
    /// the link's new subscription, the ordinary way, at the phone's grid, so it takes the size.
    func testTheAppAwayLeavesTheAttachAndOnReturnItAttachesAgainOnTheSameConnection() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4)
        let phone = try XCTUnwrap(harness.model.grid)

        Self.appLeaves(harness)
        try await CoreTest.waitForWritten(harness.transport) { $0.contains(.close(3)) && $0.contains(.close(4)) }
        XCTAssertTrue(harness.model.surface?.renderer === shown, "the last picture went")
        XCTAssertFalse(shown.isClosing)
        XCTAssertFalse(harness.model.isInputAvailable)
        XCTAssertFalse(harness.model.isReconnecting)
        XCTAssertNil(harness.model.linkFailure)
        XCTAssertNil(harness.model.failure)

        Self.appReturns(harness)
        // Neither waits for the other's answer.
        _ = try await Self.call(harness.transport, "events.subscribe", index: 1)
        let attach = try await Self.call(harness.transport, "terminal.attach", index: 1)
        XCTAssertEqual(attach.params["terminal"] as? String, "t1")
        XCTAssertEqual(attach.params["cols"] as? Int, Int(phone.columns))
        XCTAssertEqual(attach.params["rows"] as? Int, Int(phone.rows))
        XCTAssertFalse(harness.model.isReconnecting)
        XCTAssertTrue(harness.model.surface?.renderer === shown, "the picture went before the new attach drew")

        await Self.answer(attach, on: harness.transport, channel: 9, "$ back")
        try await Self.waitUntil("the terminal didn't come back") {
            harness.model.isInputAvailable && harness.model.surface?.renderer !== shown
        }
        try await Self.serveSubscription(harness.transport, index: 1, channel: 5)
        try await Self.waitUntil("the link didn't list again") { harness.links.link(harness.server)?.listed != nil }
        try await Task.sleep(for: .milliseconds(100))
        let attaches = try await Self.calls(harness.transport, "terminal.attach")
        XCTAssertEqual(attaches.count, 2, "the listing attached again")
        let opened = await harness.opener.opened
        XCTAssertEqual(opened, 1, "coming back opened a new connection")
    }

    /// Back from the background on a connection that died while away, the attach on it goes unanswered: once that has
    /// taken the switching cue's time, the session says it is reconnecting over its last picture, until the terminal
    /// is back.
    func testAReturnAttachCoreDoesntAnswerSaysReconnectingAfterTheCueDelay() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4)
        Self.appLeaves(harness)

        let returned = ContinuousClock.now
        Self.appReturns(harness)
        let attach = try await Self.call(harness.transport, "terminal.attach", index: 1)
        XCTAssertFalse(harness.model.isReconnecting, "said at once")
        try await Self.waitUntil("the session didn't say it reconnects") { harness.model.isReconnecting }
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - returned, HerdrCoreScreenModel.cueDelay)
        XCTAssertEqual(harness.model.stateTraceLabel, "reconnecting")
        XCTAssertEqual(harness.log.states.last, .reconnecting(.transportLoss))
        XCTAssertTrue(harness.model.surface?.renderer === shown, "the last picture went")
        XCTAssertFalse(harness.model.isInputAvailable)
        XCTAssertNil(harness.model.failure)

        await Self.answer(attach, on: harness.transport, channel: 9, "$ back")
        try await Self.waitUntil("the terminal didn't come back") {
            harness.model.isInputAvailable && harness.model.surface?.renderer !== shown
        }
        XCTAssertFalse(harness.model.isReconnecting)
        XCTAssertEqual(harness.log.states.last, .connected)
    }

    /// A session opened as the app comes back, before the link lists again, waits for that listing, which shows its
    /// terminal, rather than ending as one with none: the listing from before is for attaching what was shown.
    func testASessionOpenedDuringAReturnWaitsForTheLinksListing() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        harness.model.setSelected(false)
        Self.appLeaves(harness)
        Self.appReturns(harness)

        let other = anotherSession(of: harness)
        other.model.prepareViewport(size: Self.screen, scale: 3)
        other.model.setSelected(true)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(other.model.failure, "ended by the listing from before the app left")

        try await Self.serveSubscription(harness.transport, index: 1, channel: 5)
        let attach = try await Self.call(harness.transport, "terminal.attach", index: 1)
        XCTAssertNotNil(attach.params["terminal"] as? String)
        XCTAssertNil(other.model.failure)
    }

    /// A return core answers within the switching cue's time says nothing on the way.
    func testAReturnCoreAnswersSoonNeverSaysReconnecting() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4)
        Self.appLeaves(harness)
        let reported = harness.log.states.count

        Self.appReturns(harness)
        let attach = try await Self.call(harness.transport, "terminal.attach", index: 1)
        await Self.answer(attach, on: harness.transport, channel: 9, "$ back")
        try await Self.waitUntil("the terminal didn't come back") {
            harness.model.isInputAvailable && harness.model.surface?.renderer !== shown
        }
        try await Task.sleep(for: HerdrCoreScreenModel.cueDelay + .milliseconds(200))
        XCTAssertFalse(harness.model.isReconnecting)
        XCTAssertFalse(harness.log.states[reported...].contains(.reconnecting(.transportLoss)), "said it reconnects")
    }

    /// A return core answered soon, whose picture takes longer than the cue's time to come on a slow link, says nothing
    /// on the way either: the connection is there, and the last picture stays without input until the new one is in.
    func testAReturnWhosePictureComesSlowlyNeverSaysReconnecting() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4)
        Self.appLeaves(harness)
        let reported = harness.log.states.count

        Self.appReturns(harness)
        let attach = try await Self.call(harness.transport, "terminal.attach", index: 1)
        let columns = try XCTUnwrap(attach.params["cols"] as? Int), rows = try XCTUnwrap(attach.params["rows"] as? Int)
        let attached = #"{"automatic_input":true,"channel":9,"resize_notifications":false,"terminal":{"address":"t1","cols":\#(columns),"rows":\#(rows)}}"#
        await harness.transport.serve(CoreTest.reply(attach.id, attached) + CoreTest.frame(9, "\u{18}1\r\n2\r\n"))
        try await Task.sleep(for: HerdrCoreScreenModel.cueDelay + .milliseconds(200))
        XCTAssertFalse(harness.model.isReconnecting)
        XCTAssertFalse(harness.model.isInputAvailable, "the last picture took input")
        XCTAssertTrue(harness.model.surface?.renderer === shown, "the picture showed before it was in")

        await harness.transport.serve(CoreTest.paint(9, "$ back"))
        try await Self.waitUntil("the terminal didn't come back") {
            harness.model.isInputAvailable && harness.model.surface?.renderer !== shown
        }
        XCTAssertFalse(harness.log.states[reported...].contains(.reconnecting(.transportLoss)), "said it reconnects")
    }

    /// A terminal that went while the app was away is refused on return, and once the link lists again the screen
    /// moves to its neighbour, as it does when one goes between being listed and being attached.
    func testATerminalThatWentWhileAwayGivesWayToItsNeighbourOnReturn() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)

        Self.appLeaves(harness)
        Self.appReturns(harness)
        let refused = try await Self.call(harness.transport, "terminal.attach", index: 1)
        XCTAssertEqual(refused.params["terminal"] as? String, "t1")
        let refusal = #"{"code":-32000,"data":{"kind":"not_found"},"message":"no terminal t1"}"#
        await harness.transport.serve(CoreTest.frame(0, #"{"error":\#(refusal),"id":\#(refused.id),"jsonrpc":"2.0"}"#))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(harness.model.failure)

        try await Self.serveSubscription(harness.transport, index: 1, channel: 5, records: [HerdrCoreTerminalsTests.record("t2", pid: 12)])
        let attach = try await Self.call(harness.transport, "terminal.attach", index: 2)
        XCTAssertEqual(attach.params["terminal"] as? String, "t2")
        XCTAssertNil(harness.model.failure)
    }

    /// A kept terminal that lost its program while the app was away is refused on return before the link lists again:
    /// the screen waits for the listing, which shows it waiting for its next program, and attaches it again once core
    /// starts one.
    func testAKeptTerminalThatLostItsProgramWhileAwayIsWaitedForOnReturn() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4)

        Self.appLeaves(harness)
        Self.appReturns(harness)
        try await Self.refuseAsBetweenPrograms(try await Self.call(harness.transport, "terminal.attach", index: 1), on: harness.transport)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(harness.model.failure, "judged by the listing before the app left")
        Self.assertWaitsWithThePicture(harness, shown)

        try await Self.serveSubscription(harness.transport, index: 1, channel: 5, records: [HerdrCoreTerminalsTests.record("t1"), HerdrCoreTerminalsTests.record("t2", pid: 12)])
        try await Self.waitUntil("the link didn't list again") { harness.links.link(harness.server)?.listed != nil }
        try await Task.sleep(for: .milliseconds(100))
        var attaches = try await Self.calls(harness.transport, "terminal.attach")
        XCTAssertEqual(attaches.count, 2, "attached a terminal with no program")
        XCTAssertNil(harness.model.failure)
        Self.assertWaitsWithThePicture(harness, shown)

        let restarted = #"{"jsonrpc":"2.0","method":"event","params":{"data":\#(HerdrCoreTerminalsTests.record("t1", pid: 21)),"seq":10,"terminal":"t1","type":"restarted"}}"#
        await harness.transport.serve(CoreTest.frame(5, restarted + "\n"))
        let again = try await Self.call(harness.transport, "terminal.attach", index: 2)
        XCTAssertEqual(again.params["terminal"] as? String, "t1")
        attaches = try await Self.calls(harness.transport, "terminal.attach")
        XCTAssertEqual(attaches.count, 3)
    }

    /// Refused as unavailable on return while the link lists the terminal's program still: once the link lists, the
    /// screen attaches once more, and a second refusal is the session's failure, as one is in front.
    func testAnAttachRefusedOnReturnWhileItsProgramRunsFailsOnceTheLinkLists() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)

        Self.appLeaves(harness)
        Self.appReturns(harness)
        try await Self.refuseAsBetweenPrograms(try await Self.call(harness.transport, "terminal.attach", index: 1), on: harness.transport)
        try await Self.serveSubscription(harness.transport, index: 1, channel: 5)
        let again = try await Self.call(harness.transport, "terminal.attach", index: 2)
        XCTAssertEqual(again.params["terminal"] as? String, "t1")
        XCTAssertNil(harness.model.failure)

        try await Self.refuseAsBetweenPrograms(again, on: harness.transport)
        try await Self.waitUntil("a second refusal wasn't a failure") { harness.model.failure != nil }
    }

    /// Back in front only for a moment, the app goes behind again without becoming active: the attach that went is left
    /// and closed once core answers it, and the link, still paused, subscribes to nothing.
    func testAGlimpseOfTheAppLeavesNoViewerAndNoSubscription() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4)

        Self.appLeaves(harness)
        harness.model.handleAppLifecyclePhase(.inactive)
        let attach = try await Self.call(harness.transport, "terminal.attach", index: 1)
        harness.model.handleAppLifecyclePhase(.background)
        await Self.answer(attach, on: harness.transport, channel: 9, "$ glimpse")
        try await CoreTest.waitForWritten(harness.transport) { $0.contains(.close(9)) }

        let subscriptions = try await Self.calls(harness.transport, "events.subscribe")
        XCTAssertEqual(subscriptions.count, 1, "subscribed while the app stayed away")
        XCTAssertTrue(harness.model.surface?.renderer === shown, "the last picture went")
        XCTAssertNil(harness.model.failure)
        XCTAssertNil(harness.model.linkFailure)
    }

    /// Quick flips between behind and in front, with core's answers on their way, leave one viewer and one
    /// subscription on core: every attach and subscription left is closed, those core answers after they were left
    /// included.
    func testQuickFlipsLeaveOneViewerAndOneSubscription() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)

        Self.appLeaves(harness)
        Self.appReturns(harness)
        let left = try await Self.call(harness.transport, "terminal.attach", index: 1)
        _ = try await Self.call(harness.transport, "events.subscribe", index: 1)
        // Away and back before core answers either: each is closed once answered.
        Self.appLeaves(harness)
        Self.appReturns(harness)
        let attach = try await Self.call(harness.transport, "terminal.attach", index: 2)
        _ = try await Self.call(harness.transport, "events.subscribe", index: 2)
        await Self.answer(left, on: harness.transport, channel: 9, "$ left")
        try await Self.serveSubscription(harness.transport, index: 1, channel: 5)
        try await Self.serveSubscription(harness.transport, index: 2, channel: 7)
        await Self.answer(attach, on: harness.transport, channel: 11, "$ back")
        try await Self.waitUntil("the terminal didn't come back") { harness.model.isInputAvailable }
        try await Self.waitUntil("the link didn't list again") { harness.links.link(harness.server)?.listed != nil }

        try await Task.sleep(for: .milliseconds(100))
        let closed = Set(try await CoreTest.writtenFrames(harness.transport).filter { $0.kind == .close }.map(\.channel))
        XCTAssertEqual(closed, [3, 4, 5, 9])
        let attaches = try await Self.calls(harness.transport, "terminal.attach")
        XCTAssertEqual(attaches.count, 3)
        let subscriptions = try await Self.calls(harness.transport, "events.subscribe")
        XCTAssertEqual(subscriptions.count, 3)
    }

    // MARK: - Terminals left stay attached

    /// A switch keeps the terminal left attached off screen, without the keys and with no size sent, and going back to
    /// it asks core nothing: the terminal as it was left gets a new renderer, and the one left now is kept in turn.
    func testASwitchKeepsTheTerminalLeftAttachedAndGoingBackAsksCoreNothing() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        let left = try XCTUnwrap(harness.model.surface?.terminal)

        harness.model.show("t2", by: .sheet)
        let attach = try await Self.call(harness.transport, "terminal.attach", index: 1)
        XCTAssertEqual(attach.params["terminal"] as? String, "t2")
        await Self.answer(attach, on: harness.transport, channel: 9, "$ two", address: "t2")
        try await Self.waitUntil("t2 didn't come on screen") {
            harness.model.surface?.address == "t2" && harness.model.isInputAvailable
        }
        harness.model.show("t1", by: .sheet)
        try await Self.waitUntil("t1 didn't come back") {
            harness.model.surface?.terminal === left && harness.model.isInputAvailable && harness.model.presentation == .ready
        }

        try await Task.sleep(for: .milliseconds(100))
        let attaches = try await Self.calls(harness.transport, "terminal.attach")
        XCTAssertEqual(attaches.count, 2, "going back attached again")
        let written = try await CoreTest.writtenFrames(harness.transport)
        XCTAssertFalse(written.contains { $0.kind == .close && $0.channel > 3 }, "a terminal left was detached")
        XCTAssertEqual(written.filter { $0.channel == 4 && ($0.kind == .focus || $0.kind == .resize) }, [
            .focus(4, focused: true), .focus(4, focused: false), .focus(4, focused: true),
        ])
        XCTAssertEqual(written.filter { $0.channel == 9 && ($0.kind == .focus || $0.kind == .resize) }, [
            .focus(9, focused: true), .focus(9, focused: false),
        ])
    }

    /// Going back to a kept terminal shows it scrolled where it was left, to the part of a row: the terminal keeps the
    /// row, and its new renderer takes the rest from the one before.
    func testGoingBackToAKeptTerminalShowsItScrolledWhereItWasLeft() async throws {
        let harness = try await makeHarness()
        let renderer = try await shownTerminal(harness, "t1", channel: 4)
        let surface = try XCTUnwrap(renderer.managedSurface)
        await harness.transport.serve(CoreTest.frame(4, (1...200).map { "\($0)\r\n" }.joined()))
        try await Self.waitUntil("no history to scroll") { surface.scrollState.maxRow > 100 }
        surface.scrollToPosition(row: 50, cellOffset: 0.5)

        harness.model.show("t2", by: .sheet)
        let second = try await Self.call(harness.transport, "terminal.attach", index: 1)
        await Self.answer(second, on: harness.transport, channel: 9, "$ two", address: "t2")
        try await Self.waitUntil("t2 didn't come on screen") { harness.model.surface?.address == "t2" }
        harness.model.show("t1", by: .sheet)
        try await Self.waitUntil("t1 didn't come back") {
            harness.model.surface?.address == "t1" && harness.model.surface?.renderer !== renderer
        }

        let back = try XCTUnwrap(harness.model.surface?.renderer.managedSurface?.scrollState)
        XCTAssertEqual(back.offset, 50)
        XCTAssertEqual(back.cellOffset, 0.5, accuracy: 0.01)
    }

    /// A kept terminal takes its program's output off screen as it comes, past core's window, and going back to it
    /// shows that terminal again, current, with no new attach.
    func testAKeptTerminalTakesItsOutputOffScreenAndComesBackWithoutAttachingAgain() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        let left = try XCTUnwrap(harness.model.surface?.terminal)
        harness.model.show("t2", by: .sheet)
        let second = try await Self.call(harness.transport, "terminal.attach", index: 1)
        await Self.answer(second, on: harness.transport, channel: 9, "$ two", address: "t2")
        try await Self.waitUntil("t2 didn't come on screen") { harness.model.surface?.address == "t2" }
        let chunk = String(repeating: "x", count: 100_000)
        let before = Self.credited(try await CoreTest.writtenFrames(harness.transport), channel: 4)
        for _ in 0..<4 { await harness.transport.serve(CoreTest.frame(4, chunk)) }
        try await CoreTest.waitForWritten(harness.transport) { frames in
            Self.credited(frames, channel: 4) >= before + 4 * 100_000
        }

        harness.model.show("t1", by: .sheet)
        try await Self.waitUntil("t1 didn't come back") {
            harness.model.surface?.terminal === left && harness.model.isInputAvailable && harness.model.presentation == .ready
        }
        try await Task.sleep(for: .milliseconds(100))
        let attaches = try await Self.calls(harness.transport, "terminal.attach")
        XCTAssertEqual(attaches.count, 2, "going back attached again")
        let written = try await CoreTest.writtenFrames(harness.transport)
        XCTAssertFalse(written.contains(.close(4)), "the kept stream was left")
        XCTAssertFalse(written.contains(.close(9)), "t2, kept, was detached")
    }

    nonisolated private static func credited(_ frames: [HerdrCoreFrame], channel: UInt32) -> Int {
        frames.filter { $0.channel == channel && $0.kind == .credit }.map { frame in
            frame.payload.withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self).littleEndian) }
        }.reduce(0, +)
    }

    /// Quick picks back and forth, while a terminal's first renderer is still being made, end on the terminal picked
    /// last, drawn, with each terminal attached once: a kept terminal's renderer waits for its last one to close.
    func testQuickPicksBetweenKeptTerminalsEndOnTheLastOneDrawn() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        harness.model.show("t2", by: .swipe)
        let second = try await Self.call(harness.transport, "terminal.attach", index: 1)
        await Self.answer(second, on: harness.transport, channel: 9, "$ two", address: "t2")
        for address in ["t1", "t2", "t1", "t2"] {
            harness.model.show(address, by: .swipe)
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Self.waitUntil("t2 didn't come on screen") {
            harness.model.surface?.address == "t2" && harness.model.isInputAvailable && harness.model.presentation == .ready
        }
        let attaches = try await Self.calls(harness.transport, "terminal.attach")
        XCTAssertEqual(attaches.count, 2)
        XCTAssertNil(harness.model.failure)
    }

    /// With as many terminals kept as the screen keeps, going back to the one kept longest shows it kept: the terminal
    /// left takes the place of another, never of the one the screen goes to.
    func testGoingBackToTheTerminalKeptLongestAtTheLimitShowsItKept() async throws {
        let others = Array(3...(HerdrCoreScreenModel.keptLimit + 1))
        let tabs = (1...(HerdrCoreScreenModel.keptLimit + 1)).map { index in
            #"{"id":"a\#(index)","name":"","root":{"id":"a\#(index)","type":"row","children":[{"id":"p\#(index)","type":"block","content":{"terminal":"t\#(index)"}}]}}"#
        }
        let harness = try await makeHarness(
            extra: others.map { HerdrCoreTerminalsTests.record("t\($0)", pid: UInt32(10 + $0)) },
            layout: #"{"spaces":[{"id":"s","name":"work","tabs":[\#(tabs.joined(separator: ","))]}]}"#,
            tabs: tabs.count
        )
        _ = try await shownTerminal(harness, "t1", channel: 4)
        let first = try XCTUnwrap(harness.model.surface?.terminal)
        for index in [2] + others {
            harness.model.show("t\(index)", by: .sheet)
            let attach = try await Self.call(harness.transport, "terminal.attach", index: index - 1)
            await Self.answer(attach, on: harness.transport, channel: UInt32(10 + index), "$ \(index)", address: "t\(index)")
            try await Self.waitUntil("t\(index) didn't come on screen") { harness.model.surface?.address == "t\(index)" }
        }

        harness.model.show("t1", by: .sheet)
        try await Self.waitUntil("t1 neither came back nor was attached again") {
            let attaches = (try? await Self.calls(harness.transport, "terminal.attach").count) ?? 0
            return harness.model.surface?.address == "t1" || attaches > tabs.count
        }
        let attaches = try await Self.calls(harness.transport, "terminal.attach")
        XCTAssertEqual(attaches.count, tabs.count, "going back attached t1 again")
        let written = try await CoreTest.writtenFrames(harness.transport)
        XCTAssertFalse(written.contains(.close(4)), "t1 was let go")
        XCTAssertFalse(written.contains(.close(12)), "a terminal was let go with t1 back off the kept ones")
        try await Self.waitUntil("t1 didn't come back") {
            harness.model.surface?.terminal === first && harness.model.isInputAvailable && harness.model.presentation == .ready
        }
    }

    /// With the keyboard up over a full-screen program, the terminal the screen goes to hears only its own rows: a shell
    /// attached for the first time or kept is at the phone's rows from the start, and the program back on screen keeps
    /// the keyboard's. Nothing is resized that the phone didn't change.
    func testWithTheKeyboardUpATerminalTheScreenGoesToHearsOnlyItsOwnRows() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        let first = try await Self.call(harness.transport, "terminal.attach").params
        let phone = try (XCTUnwrap(first["cols"] as? Int), XCTUnwrap(first["rows"] as? Int))
        await harness.transport.serve(CoreTest.frame(4, "\u{1b}[?1049h"))
        harness.model.updateKeyboardViewport(
            GhosttyKeyboardViewportRequest(size: CGSize(width: Self.screen.width, height: Self.screen.height / 2), scale: 3)
        )
        try await Self.waitUntil("the program didn't get the keyboard's rows") {
            (try? await Self.sizes(harness.transport))?.isEmpty == false
        }
        let program = try await Self.sizes(harness.transport)
        let keyboard = try XCTUnwrap(program.first).payload
        let keyboardRows = UInt16(keyboard[2]) | UInt16(keyboard[3]) << 8
        XCTAssertEqual(program, [.resize(4, columns: UInt16(phone.0), rows: keyboardRows)])
        XCTAssertLessThan(Int(keyboardRows), phone.1)

        harness.model.show("t2", by: .swipe)
        let attach = try await Self.call(harness.transport, "terminal.attach", index: 1)
        XCTAssertEqual(attach.params["rows"] as? Int, phone.1, "a shell attached for the first time at the program's rows")
        await Self.answer(attach, on: harness.transport, channel: 9, "$ two", address: "t2")
        try await Self.waitUntil("t2 didn't come on screen") {
            harness.model.surface?.address == "t2" && harness.model.isInputAvailable
        }
        for address in ["t1", "t2"] {
            harness.model.show(address, by: .swipe)
            try await Self.waitUntil("\(address) didn't come back") {
                harness.model.surface?.address == address && harness.model.isInputAvailable
            }
            try await Task.sleep(for: .milliseconds(100))
        }

        let sizes = try await Self.sizes(harness.transport)
        XCTAssertEqual(sizes, program, "a terminal the screen went to was resized")
    }

    /// Going Home, or the app going away, lets every kept terminal go with the one on screen, as the size goes back
    /// when the phone leaves; coming back attaches the one on screen again.
    func testLeavingTheScreenOrTheAppLetsEveryKeptTerminalGo() async throws {
        for leaves in [{ (harness: Harness) in harness.model.setSelected(false) }, { Self.appLeaves($0) }] {
            let harness = try await makeHarness()
            _ = try await shownTerminal(harness, "t1", channel: 4)
            harness.model.show("t2", by: .sheet)
            let second = try await Self.call(harness.transport, "terminal.attach", index: 1)
            await Self.answer(second, on: harness.transport, channel: 9, "$ two", address: "t2")
            try await Self.waitUntil("t2 didn't come on screen") { harness.model.surface?.address == "t2" }

            leaves(harness)
            try await CoreTest.waitForWritten(harness.transport) { $0.contains(.close(4)) && $0.contains(.close(9)) }
        }
    }

    /// A kept terminal's program that exits off screen is gone at once, as on screen: its stream isn't kept, and the
    /// way back to it is gone with its tab.
    func testAKeptTerminalWhoseProgramExitsIsLetGo() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        harness.model.show("t2", by: .sheet)
        let second = try await Self.call(harness.transport, "terminal.attach", index: 1)
        await Self.answer(second, on: harness.transport, channel: 9, "$ two", address: "t2")
        try await Self.waitUntil("t2 didn't come on screen") { harness.model.surface?.address == "t2" }

        let end = #"{"exit_code":0,"reason":"exited","signal":null}"#
        await harness.transport.serve(HerdrCoreFrame(channel: 4, kind: .close, payload: Array(end.utf8)).bytes)
        try await Self.waitUntil("t1's tab stayed") { harness.model.view.index(of: "t1") == nil }
        XCTAssertEqual(harness.model.surface?.address, "t2")
        XCTAssertTrue(harness.model.isInputAvailable)
    }

    // MARK: - Navigation stays while input doesn't

    /// During a switch the screen keeps the Tabs and Panes, so a person can go elsewhere, while the keys and the
    /// composer's message reach no terminal, as a Herdr TUI session's switch does.
    func testASwitchKeepsNavigationAndDropsTheKeys() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        let adapter = harness.model.terminalScreenAdapter
        let left = try XCTUnwrap(adapter.surfaceID)

        harness.model.show("t2", by: .sheet)
        _ = try await Self.call(harness.transport, "terminal.attach", index: 1)
        XCTAssertTrue(harness.model.isSwitching)
        XCTAssertTrue(adapter.terminalInteractionProjection.isInputAvailable, "the switch took the Tabs and Panes")
        XCTAssertFalse(harness.model.isInputAvailable)
        XCTAssertEqual(adapter.sendInputToFocusedSurface("a"), .transportUnavailable)
        let composed = await adapter.sendPasteAwaitingCommandCompletion("b", to: left)
        XCTAssertFalse(composed, "the composer's message went during the switch")
        try await Self.assertNoInput(harness.transport)
    }

    /// While a kept terminal waits for its next program, its last picture stays with the Tabs and Panes, and the keys
    /// go nowhere.
    func testAKeptTerminalWaitingForItsProgramKeepsNavigationAndDropsTheKeys() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        let adapter = harness.model.terminalScreenAdapter
        let lost = #"{"exit_code":null,"reason":"signaled","signal":9}"#
        await harness.transport.serve(HerdrCoreFrame(channel: 4, kind: .close, payload: Array(lost.utf8)).bytes)
        try await Self.waitUntil("the stream didn't end") { harness.model.stateTraceLabel == "lost" }

        XCTAssertTrue(adapter.terminalInteractionProjection.isInputAvailable, "the wait took the Tabs and Panes")
        XCTAssertFalse(harness.model.isInputAvailable)
        XCTAssertEqual(adapter.sendInputToFocusedSurface("a"), .transportUnavailable)
        try await Self.assertNoInput(harness.transport)
    }

    /// A session opened while its first terminal, a kept one, waits for its next program, which core won't attach
    /// until it has one: the Tabs and Panes work from the start, with the session's tabs and that tab's map, and a pick
    /// goes to another tab, while the keys go nowhere.
    func testOpeningWhileAKeptTerminalWaitsForItsProgramGivesTheTabsAndPanes() async throws {
        let harness = try await makeHarness(t1: HerdrCoreTerminalsTests.record("t1"))
        let adapter = harness.model.terminalScreenAdapter
        try await refuseFirstAttachAsBetweenPrograms(harness)

        let navigation = Self.navigation(adapter)
        XCTAssertTrue(navigation.isTabsEnabled, "no Tabs while the terminal waits")
        XCTAssertTrue(navigation.isPanesEnabled, "no Panes while the terminal waits")
        let interaction = adapter.terminalInteractionProjection
        XCTAssertEqual([interaction.windowCount, interaction.paneCount], [2, 1])
        XCTAssertEqual(interaction.selectedWindowIndex, 0)
        XCTAssertNotNil(adapter.windowSheetPresentationProjection())
        let tab = try XCTUnwrap(adapter.selectedPaneSheetPresentationProjection()).topLevelID
        XCTAssertEqual(adapter.paneSelectionSheetRenderProjection(topLevelID: tab).panes.map { $0.frame != nil }, [true])

        XCTAssertFalse(interaction.isInputAvailable)
        XCTAssertEqual(adapter.sendInputToFocusedSurface("a"), .transportUnavailable)
        try await Self.assertNoInput(harness.transport)

        let other = adapter.windowSelectionSheetRenderProjection(group: nil).windows[1].id
        XCTAssertEqual(adapter.focusTopLevel(other), .queued)
        let attach = try await Self.call(harness.transport, "terminal.attach", index: 1)
        XCTAssertEqual(attach.params["terminal"] as? String, "t2")
    }

    /// Once core starts the waited-for terminal's next program, the screen attaches it again and keeps the Tabs and
    /// Panes until it draws, so a sheet open on them stays as it is.
    func testTheTabsAndPanesStayWhileTheWaitedForTerminalIsAttachedAgain() async throws {
        let harness = try await makeHarness(t1: HerdrCoreTerminalsTests.record("t1"))
        let adapter = harness.model.terminalScreenAdapter
        try await refuseFirstAttachAsBetweenPrograms(harness)

        let restarted = #"{"jsonrpc":"2.0","method":"event","params":{"data":\#(HerdrCoreTerminalsTests.record("t1", pid: 21)),"seq":6,"terminal":"t1","type":"restarted"}}"#
        await harness.transport.serve(CoreTest.frame(3, restarted + "\n"))
        let again = try await Self.call(harness.transport, "terminal.attach", index: 1)
        XCTAssertEqual(again.params["terminal"] as? String, "t1")
        XCTAssertNil(harness.model.surface)
        XCTAssertTrue(Self.navigation(adapter).isTabsEnabled, "the Tabs went while the terminal was attached again")
        XCTAssertTrue(Self.navigation(adapter).isPanesEnabled, "the Panes went while the terminal was attached again")

        // Its first chunk makes its renderer, which draws only in a window: on screen, not drawn yet.
        let columns = try XCTUnwrap(again.params["cols"] as? Int), rows = try XCTUnwrap(again.params["rows"] as? Int)
        let attached = #"{"automatic_input":true,"channel":7,"resize_notifications":false,"terminal":{"address":"t1","cols":\#(columns),"rows":\#(rows)}}"#
        await harness.transport.serve(CoreTest.reply(again.id, attached) + CoreTest.paint(7, "$ "))
        try await Self.waitUntil("no renderer") { harness.model.surface != nil }
        XCTAssertNotEqual(harness.model.presentation, .ready)
        XCTAssertTrue(Self.navigation(adapter).isTabsEnabled, "the Tabs went before the terminal drew")
        XCTAssertTrue(Self.navigation(adapter).isPanesEnabled, "the Panes went before the terminal drew")
    }

    /// An ordinary first open, of a terminal with a program, has no Tabs or Panes, and no counts for them, until its
    /// first frame, as before.
    func testAnOrdinaryFirstOpenGivesTheTabsAndPanesWithItsFirstFrame() async throws {
        let harness = try await makeHarness()
        let adapter = harness.model.terminalScreenAdapter
        harness.model.prepareViewport(size: Self.screen, scale: 3)
        harness.model.setSelected(true)
        let attach = try await Self.call(harness.transport, "terminal.attach")

        let before = adapter.terminalInteractionProjection
        XCTAssertFalse(Self.navigation(adapter).isTabsEnabled)
        XCTAssertFalse(Self.navigation(adapter).isPanesEnabled)
        XCTAssertEqual([before.windowCount, before.paneCount], [0, 0])
        XCTAssertNil(adapter.windowSheetPresentationProjection())

        // Its first chunk makes its renderer, which draws only in a window: on screen, not drawn yet.
        let columns = try XCTUnwrap(attach.params["cols"] as? Int), rows = try XCTUnwrap(attach.params["rows"] as? Int)
        let attached = #"{"automatic_input":true,"channel":4,"resize_notifications":false,"terminal":{"address":"t1","cols":\#(columns),"rows":\#(rows)}}"#
        await harness.transport.serve(CoreTest.reply(attach.id, attached) + CoreTest.paint(4, "$ "))
        try await Self.waitUntil("no renderer") { harness.model.surface != nil }
        XCTAssertNotEqual(harness.model.presentation, .ready)
        XCTAssertFalse(Self.navigation(adapter).isTabsEnabled, "the Tabs came before the first frame")
        XCTAssertFalse(Self.navigation(adapter).isPanesEnabled, "the Panes came before the first frame")
    }

    // MARK: - Looking

    /// A person looks at the terminal once it has drawn, live, in the session on screen with the app in front, as the
    /// desktop counts a terminal in a pane of its active window; not while the app is away or behind Control Center,
    /// nor once the session leaves the screen, nor once it ends.
    func testTheTerminalIsLookedAtOnceDrawnOnScreenWithTheAppInFront() async throws {
        let harness = try await makeHarness()
        XCTAssertNil(harness.model.lookedAt)
        _ = try await shownTerminal(harness, "t1", channel: 4)
        XCTAssertEqual(harness.model.lookedAt, "t1")

        harness.model.handleAppLifecyclePhase(.inactive)
        XCTAssertNil(harness.model.lookedAt)
        harness.model.handleAppLifecyclePhase(.active)
        XCTAssertEqual(harness.model.lookedAt, "t1")
        harness.model.setSelected(false)
        XCTAssertNil(harness.model.lookedAt)
        XCTAssertEqual(harness.log.looks, ["t1", nil, "t1", nil])
    }

    /// A terminal under a sheet, a preview or a picker can't be read, so it isn't looked at until it is back in front.
    /// What isn't looked at isn't shared as seen (`HerdrCoreLiveSeenTests`) and its alert shows
    /// (`HerdrCoreAlertBannerTests`).
    func testATerminalUnderASheetIsntLookedAtUntilItIsBackInFront() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        let adapter = harness.model.terminalScreenAdapter
        XCTAssertEqual(harness.model.lookedAt, "t1")

        adapter.setTerminalCovered(true)
        XCTAssertNil(harness.model.lookedAt)
        adapter.setTerminalCovered(false)
        XCTAssertEqual(harness.model.lookedAt, "t1")
        XCTAssertEqual(harness.log.looks, ["t1", nil, "t1"])
    }

    /// A session that ends while a person looks at its terminal says it looks at nothing.
    func testASessionThatEndsLooksAtNothing() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        await harness.model.stop()
        XCTAssertEqual(harness.log.looks, ["t1", nil])
    }

    // MARK: - Opening an agent

    /// An agent opened from a list or a banner, in a space open on another of its terminals, is the terminal the
    /// session shows and attaches next.
    func testAnAgentOpenedInItsOpenSpaceIsAttached() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        harness.model.show("t2", by: .agent)
        XCTAssertEqual(harness.model.view.shown, "t2")
        let attach = try await Self.call(harness.transport, "terminal.attach", index: 1)
        XCTAssertEqual(attach.params["terminal"] as? String, "t2")
    }

    /// An agent opened in a space that isn't open opens the space on the agent's terminal, not the one core's layout
    /// shows first.
    func testAnAgentOpenedInASpaceNotOpenOpensOnItsTerminal() async throws {
        let harness = try await makeHarness(remembered: "t2")
        harness.model.prepareViewport(size: Self.screen, scale: 3)
        harness.model.setSelected(true)
        let attach = try await Self.call(harness.transport, "terminal.attach")
        XCTAssertEqual(attach.params["terminal"] as? String, "t2")
    }

    // MARK: - One terminal, two clients

    /// Another client took the size: the terminal on screen takes core's grid, which the screen shows at the phone's
    /// cell, and core hears nothing back. A tap on it sends the phone's grid once, unchanged as it is, and the
    /// terminal takes that when core gives it.
    func testTheShownTerminalFollowsCoresGridAndATapTakesItBack() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        let adapter = harness.model.terminalScreenAdapter
        let phone = try XCTUnwrap(harness.model.grid)
        let tapped = try XCTUnwrap(adapter.surfaceID)

        await harness.transport.serve(CoreTest.frame(3, Self.sized(6, columns: 132, rows: 40)))
        try await Self.waitUntil("the terminal didn't follow") { harness.model.grid?.columns == 132 }
        XCTAssertEqual(harness.model.grid?.rows, 40)
        let shown = try XCTUnwrap(adapter.terminalScreenPresentationProjection.viewport.windowGrid)
        XCTAssertEqual([shown.columns, shown.rows], [132, 40])
        try await Task.sleep(for: .milliseconds(100))
        let answered = try await Self.sizes(harness.transport)
        XCTAssertEqual(answered, [], "the phone answered core's size")

        XCTAssertEqual(adapter.focusPane(tapped), .queued)
        try await Self.waitUntil("the tap sent no size") { (try? await Self.sizes(harness.transport))?.isEmpty == false }
        try await Task.sleep(for: .milliseconds(100))
        let sent = try await Self.sizes(harness.transport)
        XCTAssertEqual(sent, [.resize(4, columns: phone.columns, rows: phone.rows)])
        XCTAssertEqual(harness.model.grid?.columns, 132, "the terminal took the size before core gave it")

        await harness.transport.serve(CoreTest.frame(3, Self.sized(7, columns: phone.columns, rows: phone.rows)))
        try await Self.waitUntil("the terminal didn't take the size back") { harness.model.grid?.columns == phone.columns }
        try await Task.sleep(for: .milliseconds(100))
        let after = try await Self.sizes(harness.transport)
        XCTAssertEqual(after.count, 1, "the phone answered core's size")
    }

    /// Another client took the size with a grid taller than the phone's screen, as a desktop's pane taller than the
    /// phone gives, and its output reached the grid's last row: the prompt there is on screen.
    func testThePromptOnATallerGridCoreGivesIsOnScreen() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(1...100))
        let refresh = try await hostViewport(harness)
        let phone = try XCTUnwrap(harness.model.grid)
        let managed = try XCTUnwrap(shown.managedSurface)
        let taller = phone.rows + 11

        await harness.transport.serve(CoreTest.frame(3, Self.sized(6, columns: phone.columns, rows: taller)))
        try await Self.waitUntil("the terminal didn't follow core's grid") { harness.model.grid?.rows == taller }
        await harness.transport.serve(CoreTest.frame(4, "\r\n" + Self.rows(101...200)))
        // The 202 lines written are in and the terminal is at core's grid, so the prompt is on the grid's last row.
        try await Self.waitUntil("the output didn't reach the grid's last row") {
            managed.refreshInteractionState()
            return managed.scrollState.len == UInt64(taller) && managed.scrollState.total >= 202
        }
        refresh()

        let cell = try XCTUnwrap(harness.model.measurement?.cellMetrics)
        let row = CGFloat(cell.pixelHeight) / CGFloat(cell.contentScale)
        let promptBottom = { managed.view.convert(CGPoint(x: 0, y: CGFloat(taller) * row), to: nil).y }
        // The test's window has no scene, so no frame lays out what the update asked for: the test does, as the app's
        // next frame does.
        try await Self.waitUntil("the prompt stayed below the screen") {
            managed.view.window?.layoutIfNeeded()
            return promptBottom() <= Self.screen.height + 0.5
        }
    }

    // MARK: - Scrolling

    /// The terminal's scroll follows its output with no touch between, as a tmux pane's does: rows that scroll off are
    /// history to scroll through, a program that takes the screen takes a scroll as the cursor's, and one that takes
    /// the mouse takes it as the wheel.
    func testTheTerminalsScrollFollowsItsOutput() async throws {
        let harness = try await makeHarness()
        let renderer = try await shownTerminal(harness, "t1", channel: 4)
        let surface = try XCTUnwrap(renderer.managedSurface)
        XCTAssertEqual(surface.scrollState.maxRow, 0)

        await harness.transport.serve(CoreTest.frame(4, (1...200).map { "\($0)\r\n" }.joined()))
        try await Self.waitUntil("no history to scroll") { surface.scrollState.maxRow > 100 }
        XCTAssertEqual(surface.scrollRoute, .viewport)
        await harness.transport.serve(CoreTest.frame(4, "\u{1b}[?1049h"))
        try await Self.waitUntil("the program didn't take the scroll") { surface.scrollRoute == .altScreenCursor }
        await harness.transport.serve(CoreTest.frame(4, "\u{1b}[?1000h"))
        try await Self.waitUntil("the program didn't take the wheel") { surface.scrollRoute == .mouseReport }
    }

    /// "Latest Output" is offered as the reader scrolls the terminal's history back down toward its live rows, and
    /// withdrawn as they scroll back up again or reach the live rows, whether they scroll there or take it there; taken,
    /// it brings them there with the scroll's animation, or at once.
    func testLatestOutputIsOfferedWhileTheReaderScrollsTowardTheLiveRows() async throws {
        let harness = try await makeHarness()
        let renderer = try await shownTerminal(harness, "t1", channel: 4)
        let surface = try XCTUnwrap(renderer.managedSurface)
        let adapter = harness.model.terminalScreenAdapter
        XCTAssertTrue(adapter.offersLatestOutput)
        await harness.transport.serve(CoreTest.frame(4, (1...200).map { "\($0)\r\n" }.joined()))
        try await Self.waitUntil("no history to scroll") { surface.scrollState.maxRow > 100 }
        var offers: [Bool] = []
        let host = UIHostingController(rootView: GhosttyCompositeViewportView(
            surfaceLookup: adapter.terminalManagedSurfaceLookup,
            projection: adapter.terminalScreenPresentationProjection.viewport,
            onLiveRowsOffer: { offers.append($0) },
            terminalTheme: TerminalTheme.allCases[0],
            trackpadDriver: GhosttyKeyboardCursorTrackpadDriver(),
            onSurfaceTap: nil,
            onPreviewSelection: nil,
            onWindowSwipe: nil,
            sendKeyEventToSurface: { _, _ in false },
            isMouseCaptured: { _ in false },
            submitMouseButton: nil,
            submitMousePosition: nil,
            submitMouseScroll: nil,
            selectionSource: nil
        ))
        host.safeAreaRegions = []
        let window = UIWindow(frame: CGRect(origin: .zero, size: Self.screen))
        window.rootViewController = host
        window.isHidden = false
        windows.append(window)
        try await Task.sleep(for: .milliseconds(100))
        host.view.layoutIfNeeded()
        var ancestor = surface.view.superview
        while let view = ancestor, !(view is GhosttyPaneScrollContainerView) { ancestor = view.superview }
        let container = try XCTUnwrap(ancestor as? GhosttyPaneScrollContainerView, "the area doesn't show the terminal")
        let scrollView = try XCTUnwrap(
            container.subviews.compactMap { $0 as? UIScrollView }.first { !($0 is GhosttyScrollPhysicsView) }
        )
        func drag(_ points: CGFloat) {
            container.scrollViewWillBeginDragging(scrollView)
            scrollView.contentOffset.y += points
            container.scrollViewDidEndDragging(scrollView, willDecelerate: false)
        }

        drag(-600)
        XCTAssertTrue(surface.scrollState.isScrolledBack)
        XCTAssertEqual(offers, [], "offered scrolling back")
        drag(200)
        XCTAssertEqual(offers, [true])
        drag(100)
        XCTAssertEqual(offers, [true], "offered again")
        drag(-50)
        XCTAssertEqual(offers, [true, false])
        drag(50)
        XCTAssertEqual(offers, [true, false, true])
        adapter.scrollFocusedPaneToLiveRows(animated: false)
        XCTAssertFalse(surface.scrollState.isScrolledBack)
        XCTAssertEqual(offers, [true, false, true, false])

        drag(-600)
        drag(300)
        XCTAssertEqual(offers.last, true)
        adapter.scrollFocusedPaneToLiveRows(animated: true)
        XCTAssertTrue(surface.scrollState.isScrolledBack, "the animation jumped")
        try await Self.waitUntil("the animation didn't reach the live rows") { !surface.scrollState.isScrolledBack }
        XCTAssertEqual(offers.last, false)
        drag(scrollView.contentSize.height)
        XCTAssertEqual(offers.last, false, "offered at the live rows")

        // Taken while a fling still coasts toward the live rows, it stops the fling, as input does, so the coasting
        // doesn't carry the pane back into history.
        drag(-600)
        container.scrollViewWillBeginDragging(scrollView)
        scrollView.contentOffset.y += 200
        container.scrollViewDidEndDragging(scrollView, willDecelerate: true)
        // The display link takes the scroll to the terminal.
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(offers.last, true)
        scrollView.contentOffset.y += 40
        adapter.scrollFocusedPaneToLiveRows(animated: true)
        try await Self.waitUntil("the animation didn't reach the live rows") { !surface.scrollState.isScrolledBack }
        container.scrollViewDidEndDecelerating(scrollView)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(surface.scrollState.isScrolledBack, "the fling carried the pane back into history")
        XCTAssertEqual(offers.last, false)
    }

    // MARK: - A program's copy

    /// A program's copy in the terminal on screen goes on the iPhone clipboard, as on the desktop, without a notice.
    /// Turning the setting off reaches the attached terminal: its next copy goes nowhere, and on again, the one after
    /// goes.
    func testAProgramsCopyReachesTheClipboardWhileTheSettingAllowsIt() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)

        await harness.transport.serve(CoreTest.frame(4, "\u{1b}]52;c;Y29waWVk\u{07}"))
        try await Self.waitUntil("the copy didn't reach the clipboard") { harness.pasteboard.writes == ["copied"] }
        XCTAssertEqual(harness.model.terminalScreenAdapter.terminalScreenPresentationProjection.statusOverlay, .ready)

        var settings = harness.model.target.terminalSettings
        settings.allowProgramsToCopy = false
        try harness.model.applyTerminalSettings(settings)
        // A cursor question after the copy: its answer says the chunk is in the terminal.
        await harness.transport.serve(CoreTest.frame(4, "\u{1b}]52;c;YmxvY2tlZA==\u{07}\u{1b}[?6n"))
        try await Self.waitUntil("the chunk wasn't fed") {
            (try? await CoreTest.writtenFrames(harness.transport))?.contains { $0.channel == 4 && $0.kind == .automaticInput } == true
        }
        settings.allowProgramsToCopy = true
        try harness.model.applyTerminalSettings(settings)
        await harness.transport.serve(CoreTest.frame(4, "\u{1b}]52;c;YWxsb3dlZA==\u{07}"))
        try await Self.waitUntil("the copy after didn't reach the clipboard") { harness.pasteboard.writes.count == 2 }
        XCTAssertEqual(harness.pasteboard.writes, ["copied", "allowed"])
    }

    // MARK: - Reconnecting

    func testReconnectAfterRendererFailureReattachesOnTheSameLink() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4)
        shown.reportRendererFailure()
        guard case .failed = harness.model.presentation else { return XCTFail("the renderer didn't fail") }

        XCTAssertTrue(harness.model.reconnect())
        let attach = try await Self.call(harness.transport, "terminal.attach", index: 1)
        XCTAssertEqual(attach.params["terminal"] as? String, "t1")
        try await CoreTest.waitForWritten(harness.transport) { $0.contains(.close(4)) }
        await Self.answer(attach, on: harness.transport, channel: 9, "$ back")
        try await Self.waitUntil("the replacement didn't draw") { harness.model.presentation == .ready }
        XCTAssertEqual(harness.model.terminalScreenAdapter.sendInputToFocusedSurface("a"), .accepted)
        try await CoreTest.waitForWritten(harness.transport) { $0.contains(.data(9, Array("a".utf8))) }
    }

    /// A dropped connection keeps the last picture, without input, and the session says it is reconnecting; on the
    /// link's new connection the terminal on screen attaches the ordinary way, at the phone's grid, so it takes the
    /// size as the desktop's panes do, and is live again once that attach has drawn.
    func testADroppedConnectionKeepsThePictureAndTheTerminalAttachesAgainOnTheNextOne() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4)
        let phone = try XCTUnwrap(harness.model.grid)
        let second = await harness.opener.bridge()
        let reported = harness.log.states.count

        await harness.transport.finishServing()
        try await Self.waitUntil("the session didn't say it reconnects") { harness.model.isReconnecting }
        XCTAssertNil(harness.model.failure)
        XCTAssertNil(harness.model.linkFailure)
        XCTAssertEqual(harness.model.runtimePhase, .running)
        XCTAssertTrue(harness.model.surface?.renderer === shown, "the last picture went")
        XCTAssertFalse(shown.isClosing)
        XCTAssertFalse(harness.model.isInputAvailable)
        XCTAssertEqual(harness.model.stateTraceLabel, "reconnecting")
        XCTAssertEqual(harness.log.states.last, .reconnecting(.transportLoss))

        try await Self.serveCore(second)
        let attach = try await Self.call(second, "terminal.attach")
        XCTAssertEqual(attach.params["terminal"] as? String, "t1")
        XCTAssertEqual(attach.params["cols"] as? Int, Int(phone.columns))
        XCTAssertEqual(attach.params["rows"] as? Int, Int(phone.rows))
        XCTAssertNil(attach.params["resumed"], "the desktop attaches again as any viewer, which takes the size")
        XCTAssertTrue(harness.model.isReconnecting, "live again before the terminal on screen was attached")
        XCTAssertEqual(harness.log.states.last, .reconnecting(.transportLoss))

        let attached = #"{"automatic_input":true,"channel":9,"resize_notifications":false,"terminal":{"address":"t1","cols":\#(phone.columns),"rows":\#(phone.rows)}}"#
        await second.serve(CoreTest.reply(attach.id, attached) + CoreTest.paint(9, "$ again"))
        try await Self.waitUntil("the terminal didn't come back") {
            harness.model.isInputAvailable && harness.model.surface?.renderer !== shown
        }
        XCTAssertFalse(harness.model.isReconnecting)
        // Reconnecting from the drop until the terminal is live again: never opening, between the hello and the
        // listing either.
        let since = harness.log.states[reported...].reduce(into: [TerminalRuntimeState]()) { states, state in
            if states.last != state { states.append(state) }
        }
        XCTAssertEqual(since, [.reconnecting(.transportLoss), .connected])
        let opened = await harness.opener.opened
        XCTAssertEqual(opened, 2)
    }

    /// A connection that ends again while the terminal attaches on it, as one does whose attach core never answers
    /// (`HerdrCoreConnection.Timing.reply`), leaves the session reconnecting: the terminal attaches on the next one
    /// without a tap.
    func testADropWhileTheTerminalAttachesAgainComesBackWithoutATap() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4)
        let phone = try XCTUnwrap(harness.model.grid)
        let second = await harness.opener.bridge()
        let third = await harness.opener.bridge()

        await harness.transport.finishServing()
        try await Self.waitUntil("the session didn't say it reconnects") { harness.model.isReconnecting }
        try await Self.serveCore(second)
        _ = try await Self.call(second, "terminal.attach")
        await second.finishServing()
        try await Self.waitUntil("the session didn't reconnect again") { await harness.opener.opened == 3 }
        XCTAssertNil(harness.model.failure, "the attach the drop cut short ended the session's own way")
        XCTAssertTrue(harness.model.isReconnecting)
        XCTAssertTrue(harness.model.surface?.renderer === shown, "the last picture went")

        try await Self.serveCore(third)
        let attach = try await Self.call(third, "terminal.attach")
        XCTAssertEqual(attach.params["terminal"] as? String, "t1")
        let attached = #"{"automatic_input":true,"channel":9,"resize_notifications":false,"terminal":{"address":"t1","cols":\#(phone.columns),"rows":\#(phone.rows)}}"#
        await third.serve(CoreTest.reply(attach.id, attached) + CoreTest.paint(9, "$ back"))
        try await Self.waitUntil("the terminal didn't come back") {
            harness.model.isInputAvailable && harness.model.surface?.renderer !== shown
        }
        XCTAssertNil(harness.model.failure)
        XCTAssertFalse(harness.model.isReconnecting)
    }

    /// Keys typed and messages sent while the session reconnects go nowhere, and never arrive once it is back.
    func testKeysTypedWhileReconnectingNeverArriveLater() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        let adapter = harness.model.terminalScreenAdapter
        let left = try XCTUnwrap(adapter.surfaceID)
        let phone = try XCTUnwrap(harness.model.grid)
        let second = await harness.opener.bridge()
        await harness.transport.finishServing()
        try await Self.waitUntil("the session didn't say it reconnects") { harness.model.isReconnecting }

        XCTAssertEqual(adapter.sendInputToFocusedSurface("a"), .transportUnavailable)
        let composed = await adapter.sendPasteAwaitingCommandCompletion("b", to: left)
        XCTAssertFalse(composed, "the composer's message went while reconnecting")
        try await Self.serveCore(second)
        let attach = try await Self.call(second, "terminal.attach")
        XCTAssertEqual(adapter.sendInputToFocusedSurface("c"), .transportUnavailable, "typed before the attach drew")

        let attached = #"{"automatic_input":true,"channel":9,"resize_notifications":false,"terminal":{"address":"t1","cols":\#(phone.columns),"rows":\#(phone.rows)}}"#
        await second.serve(CoreTest.reply(attach.id, attached) + CoreTest.paint(9, "$ "))
        try await Self.waitUntil("the terminal didn't come back") { harness.model.isInputAvailable }
        try await Self.assertNoInput(second)
        try await Self.assertNoInput(harness.transport)
    }

    /// A hello from another core at the address attaches nothing there: the session has ended, and the list shows
    /// what that core has.
    func testAHelloFromAnotherCoreAttachesNothingAndTheSessionEnds() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        let second = await harness.opener.bridge()
        await harness.transport.finishServing()
        try await Self.waitUntil("the session didn't say it reconnects") { harness.model.isReconnecting }

        try await Self.serveCore(second, core: "core-2")
        try await Self.waitUntil("the session didn't end") { harness.model.failure != nil }
        XCTAssertEqual(harness.model.failure?.kind, .sessionEnded)
        XCTAssertFalse(harness.model.isReconnecting)
        XCTAssertFalse(harness.model.isInputAvailable)
        try await Task.sleep(for: .milliseconds(200))
        let attaches = try await Self.calls(second, "terminal.attach")
        XCTAssertEqual(attaches.count, 0, "a terminal of another core was attached")
        try await Self.assertNoInput(second)
    }

    /// Two sessions of one computer: one reconnect serves both, and only the one on screen attaches on it. The one
    /// off screen, which never drew, reconnects too rather than opening.
    func testOneReconnectServesBothSessionsAndOnlyTheOneOnScreenAttaches() async throws {
        let harness = try await makeHarness()
        let other = anotherSession(of: harness)
        other.model.prepareViewport(size: Self.screen, scale: 3)
        _ = try await shownTerminal(harness, "t1", channel: 4)
        let second = await harness.opener.bridge()

        await harness.transport.finishServing()
        try await Self.waitUntil("the sessions didn't say they reconnect") {
            harness.model.isReconnecting && other.model.isReconnecting
        }
        XCTAssertEqual(other.log.states.last, .reconnecting(.transportLoss))
        try await Self.serveCore(second)
        let attach = try await Self.call(second, "terminal.attach")
        XCTAssertEqual(attach.params["terminal"] as? String, "t1")
        try await Self.waitUntil("the session off screen didn't come back") { !other.model.isReconnecting }
        try await Task.sleep(for: .milliseconds(200))
        let attaches = try await Self.calls(second, "terminal.attach")
        XCTAssertEqual(attaches.count, 1, "the session off screen attached")
        let subscriptions = try await Self.calls(second, "events.subscribe")
        XCTAssertEqual(subscriptions.count, 1)
        let opened = await harness.opener.opened
        XCTAssertEqual(opened, 2, "one reconnect for both")
    }

    /// A link that fails with what the person must fix says why on the session; once the link connects again, here
    /// for a refresh of Home, the session attaches without a tap.
    func testALinkThatComesBackForARefreshTakesTheSessionBackWithoutATap() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        await harness.opener.fail(TrustedHostStoreError.staleHostKeyTrust(host: "lab"))
        let third = await harness.opener.bridge()

        await harness.transport.finishServing()
        try await Self.waitUntil("the session didn't say why") { harness.model.linkFailure != nil }
        XCTAssertEqual(harness.model.linkFailure?.kind, .hostKey)
        XCTAssertFalse(harness.model.isReconnecting)
        guard case .failed = harness.model.runtimePhase else { return XCTFail("\(harness.model.runtimePhase)") }
        XCTAssertEqual(harness.log.states.last?.disconnectedReason?.kind, .hostKey)

        let refresh = Task { await harness.links.list(harness.server) }
        try await Self.serveCore(third)
        await refresh.value
        let attach = try await Self.call(third, "terminal.attach")
        XCTAssertEqual(attach.params["terminal"] as? String, "t1")
        XCTAssertNil(harness.model.linkFailure)
        XCTAssertNil(harness.model.failure)
    }

    // MARK: - New Tab

    /// New Tab starts a terminal as the desktop's `tab.new` does: that computer's shell, the desktop's identity, kept,
    /// labelled with the space and a new tab, at the phone's grid and display, where the terminal on screen is. Core's
    /// answer alone moves nothing; its listing of the terminal in that tab does.
    func testNewTabStartsATerminalAsTheDesktopDoesAndGoesThereOnceCoreListsIt() async throws {
        let shell = #"{"name":"zsh","cwd":"/work/api"}"#
        let harness = try await makeHarness(t1: HerdrCoreTerminalsTests.record("t1", foreground: shell, pid: 11))
        _ = try await shownTerminal(harness, "t1", channel: 4)
        let adapter = harness.model.terminalScreenAdapter
        XCTAssertTrue(adapter.canCreateTopLevel)
        XCTAssertEqual(adapter.createTopLevelInteractionEffect(), .refocusAndDismissOnQueued)

        XCTAssertEqual(adapter.createTopLevel(inGroup: nil), .queued)
        let run = try await Self.call(harness.transport, "terminal.run")
        let attach = try await Self.call(harness.transport, "terminal.attach")
        let tab = try Self.tab(of: run)
        XCTAssertNotNil(tab.wholeMatch(of: /tb[0-9a-f]{32}/), tab)
        XCTAssertEqual(run.params["labels"] as? [String: String], ["herdr.space": "s", "herdr.tab": tab, "herdr.seen": "0"])
        XCTAssertEqual(run.params["argv"] as? [String], [])
        XCTAssertEqual(run.params["cwd"] as? String, "/work/api")
        XCTAssertEqual(
            run.params["env"] as? [String: String],
            ["TERM": "xterm-256color", "COLORTERM": "truecolor", "TERM_PROGRAM": "herdr"]
        )
        XCTAssertEqual(run.params["keep"] as? Bool, true)
        let columns = try XCTUnwrap(attach.params["cols"] as? Int), rows = try XCTUnwrap(attach.params["rows"] as? Int)
        XCTAssertEqual(run.params["size"] as? [String: Int], ["cols": columns, "rows": rows])
        XCTAssertEqual(run.params["display"] as? NSDictionary, attach.params["display"] as? NSDictionary)
        XCTAssertEqual(Set(run.params.keys), ["argv", "cwd", "env", "labels", "keep", "size", "display"])

        await harness.transport.serve(CoreTest.reply(run.id, Self.made("t3", tab: tab)))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(harness.model.view.shown, "t1", "went before core listed it")

        await harness.transport.serve(CoreTest.frame(3, Self.created("t3", tab: tab)))
        let next = try await Self.call(harness.transport, "terminal.attach", index: 1)
        XCTAssertEqual(next.params["terminal"] as? String, "t3")
        XCTAssertEqual(harness.model.view.shown, "t3")
        XCTAssertEqual(harness.model.view.tabs.map(\.id), ["a", "b", tab])
        let runs = try await Self.calls(harness.transport, "terminal.run")
        XCTAssertEqual(runs.count, 1)
    }

    /// A session made from New Session while this one is on screen starts as the desktop's `space.new` from a focused
    /// pane: where the terminal in front is now, at the grid and display its own attach asked for, while the terminal's
    /// area is still the one it was measured at.
    func testANewSessionStartsWhereTheTerminalOnScreenIsAtItsGrid() async throws {
        let shell = #"{"name":"zsh","cwd":"/work/api"}"#
        let harness = try await makeHarness(t1: HerdrCoreTerminalsTests.record("t1", foreground: shell, pid: 11))
        XCTAssertNil(harness.model.newSpaceSize(at: (Self.screen, 3)), "no grid before the screen is measured")
        harness.model.prepareViewport(size: Self.screen, scale: 3)
        harness.model.setSelected(true)
        let attach = try await Self.call(harness.transport, "terminal.attach")

        XCTAssertEqual(harness.model.shownFolder, "/work/api")
        let turned = CGSize(width: Self.screen.height, height: Self.screen.width)
        XCTAssertNil(harness.model.newSpaceSize(at: (turned, 3)), "a grid for an area the screen isn't measured at")
        let size = try XCTUnwrap(harness.model.newSpaceSize(at: (Self.screen, 3)))
        let columns = try XCTUnwrap(attach.params["cols"] as? Int), rows = try XCTUnwrap(attach.params["rows"] as? Int)
        XCTAssertEqual([Int(size.grid.columns), Int(size.grid.rows)], [columns, rows])
        let display = try JSONSerialization.jsonObject(with: JSONEncoder().encode(size.display))
        XCTAssertEqual(display as? NSDictionary, attach.params["display"] as? NSDictionary)
    }

    /// The link ends right after the start went: it is never asked again, and the next connection's listing, which
    /// has the terminal in its tab, moves the screen there.
    func testANewTabWhoseLinkEndsIsNeverAskedAgainAndTheNextListingShowsIt() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        XCTAssertTrue(harness.model.newTab())
        let run = try await Self.call(harness.transport, "terminal.run")
        let tab = try Self.tab(of: run)

        let second = await harness.opener.bridge()
        await harness.transport.finishServing()
        try await Self.serveCore(second, extra: [Self.made("t3", tab: tab)])
        let attach = try await Self.call(second, "terminal.attach")
        XCTAssertEqual(attach.params["terminal"] as? String, "t3")
        XCTAssertEqual(harness.model.view.shown, "t3")
        try await Task.sleep(for: .milliseconds(100))
        let again = try await Self.calls(second, "terminal.run")
        XCTAssertEqual(again.count, 0, "the start was asked again")
    }

    /// Core gives up waiting on its holder to start the terminal, and keeps it pending (`api/run.rs` `run`): the screen
    /// takes that as no answer, says nothing and stays; once core lists the terminal in the tab, the screen goes there,
    /// without a second start.
    func testANewTabWhoseHolderDidNotAnswerGoesThereOnlyIfCoreListsItAfterAll() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        let adapter = harness.model.terminalScreenAdapter
        XCTAssertEqual(adapter.createTopLevel(inGroup: nil), .queued)
        let run = try await Self.call(harness.transport, "terminal.run")
        let tab = try Self.tab(of: run)

        let refusal = #"{"code":-32000,"data":{"hint":"check the program name and cwd","kind":"spawn_failed"},"message":"the holder did not answer"}"#
        await harness.transport.serve(CoreTest.frame(0, #"{"error":\#(refusal),"id":\#(run.id),"jsonrpc":"2.0"}"#))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(adapter.commandFailureEvent, "the start was said to have failed")
        XCTAssertEqual(harness.model.view.shown, "t1")
        XCTAssertNil(harness.model.failure)

        let restarted = CoreTest.event(6, type: "restarted", terminal: "t3", data: Self.made("t3", tab: tab))
        await harness.transport.serve(CoreTest.frame(3, restarted))
        let attach = try await Self.call(harness.transport, "terminal.attach", index: 1)
        XCTAssertEqual(attach.params["terminal"] as? String, "t3")
        let runs = try await Self.calls(harness.transport, "terminal.run")
        XCTAssertEqual(runs.count, 1)
    }

    /// A person goes to another terminal before core lists the new one: the screen stays where they went, and the new
    /// tab is listed.
    func testGoingElsewhereBeforeCoreListsTheNewTerminalKeepsTheScreenThere() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        XCTAssertTrue(harness.model.newTab())
        let run = try await Self.call(harness.transport, "terminal.run")
        let tab = try Self.tab(of: run)

        harness.model.show("t2", by: .sheet)
        let attach = try await Self.call(harness.transport, "terminal.attach", index: 1)
        XCTAssertEqual(attach.params["terminal"] as? String, "t2")
        await harness.transport.serve(CoreTest.reply(run.id, Self.made("t3", tab: tab)) + CoreTest.frame(3, Self.created("t3", tab: tab)))
        try await Self.waitUntil("the new tab wasn't listed") { harness.model.view.tabs.count == 3 }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(harness.model.view.shown, "t2")
        let attaches = try await Self.calls(harness.transport, "terminal.attach")
        XCTAssertEqual(attaches.count, 2, "the new terminal was attached")
    }

    /// The new terminal runs, but core refuses its attach: its tab is listed, the screen is on it and says why, and
    /// nothing is started again.
    func testANewTerminalThatCantBeAttachedIsListedAndSaysWhy() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        XCTAssertTrue(harness.model.newTab())
        let run = try await Self.call(harness.transport, "terminal.run")
        let tab = try Self.tab(of: run)
        await harness.transport.serve(CoreTest.reply(run.id, Self.made("t3", tab: tab)) + CoreTest.frame(3, Self.created("t3", tab: tab)))

        let attach = try await Self.call(harness.transport, "terminal.attach", index: 1)
        XCTAssertEqual(attach.params["terminal"] as? String, "t3")
        let refusal = #"{"code":-32000,"data":{"hint":"run hc server restart on this machine","kind":"unavailable"},"message":"no holder: it went away"}"#
        await harness.transport.serve(CoreTest.frame(0, #"{"error":\#(refusal),"id":\#(attach.id),"jsonrpc":"2.0"}"#))
        try await Self.waitUntil("the session didn't say why") { harness.model.failure != nil }
        XCTAssertEqual(harness.model.failure?.message, "no holder: it went away")
        XCTAssertEqual(harness.model.view.shown, "t3")
        XCTAssertEqual(harness.model.view.tabs.map(\.id), ["a", "b", tab])
        let runs = try await Self.calls(harness.transport, "terminal.run")
        XCTAssertEqual(runs.count, 1)
    }

    /// The new terminal's program exits with an error at once: its tab goes, the screen goes to its neighbour as when
    /// any terminal on screen goes, and says the terminal failed to start, with the last line it wrote, as the
    /// desktop's toast does.
    func testANewTerminalWhoseProgramFailsAtOnceSaysItFailedToStart() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        XCTAssertTrue(harness.model.newTab())
        let run = try await Self.call(harness.transport, "terminal.run")
        let tab = try Self.tab(of: run)
        let finished = CoreTest.event(7, type: "finished", terminal: "t3", data: #"{"exit_code":3,"finished_ms":1500,"reason":"exited","signal":null}"#)
        await harness.transport.serve(
            CoreTest.reply(run.id, Self.made("t3", tab: tab)) + CoreTest.frame(3, Self.created("t3", tab: tab)) + CoreTest.frame(3, finished)
        )

        let read = try await Self.call(harness.transport, "terminal.read")
        XCTAssertEqual(read.params["terminal"] as? String, "t3")
        XCTAssertEqual(read.params["lines"] as? Int, 5)
        await harness.transport.serve(CoreTest.reply(read.id, #"{"complete":true,"how":"screen","text":"zsh: bad option\nno shell here\n\n"}"#))
        let adapter = harness.model.terminalScreenAdapter
        try await Self.waitUntil("the failed start wasn't told") { adapter.commandFailureEvent != nil }
        XCTAssertEqual(adapter.commandFailureEvent?.message, "Terminal failed to start (exit code 3): no shell here")
        XCTAssertEqual(harness.model.view.shown, "t2")
        XCTAssertEqual(harness.model.view.tabs.map(\.id), ["a", "b"])
    }

    /// A new tab whose terminal core says ended while the tab is on its way into the layout, as on a real link: once the
    /// layout holds it, the tab is taken out again, as the desktop takes out its own (`check_closed`), and the screen
    /// says only that the terminal failed to start.
    func testAFailedStartsTabThatWentInTheLayoutIsTakenOutAgain() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        try await Self.answerSecondRead(harness.transport)
        XCTAssertTrue(harness.model.newTab())
        let run = try await Self.call(harness.transport, "terminal.run")
        let tab = try Self.tab(of: run)
        await harness.transport.serve(CoreTest.reply(run.id, Self.made("t3", tab: tab)))
        let placement = try await Self.call(harness.transport, "doc.set")
        let finished = CoreTest.event(7, type: "finished", terminal: "t3", data: #"{"exit_code":3,"finished_ms":1500,"reason":"exited","signal":null}"#)
        await harness.transport.serve(CoreTest.frame(3, Self.created("t3", tab: tab)) + CoreTest.frame(3, finished))
        let read = try await Self.call(harness.transport, "terminal.read")
        await harness.transport.serve(CoreTest.reply(read.id, #"{"complete":true,"how":"screen","text":"no shell here\n"}"#))
        await harness.transport.serve(CoreTest.reply(placement.id, #"{"version":2}"#))

        let tidy = try await Self.call(harness.transport, "doc.set", index: 1)
        XCTAssertEqual(tidy.params["version"] as? Int, 2)
        let value = try XCTUnwrap(tidy.params["value"] as? [String: Any])
        let tabs = try XCTUnwrap((value["spaces"] as? [[String: Any]])?.first?["tabs"] as? [[String: Any]])
        XCTAssertEqual(tabs.map { $0["id"] as? String }, ["a", "b"])
        await harness.transport.serve(CoreTest.reply(tidy.id, #"{"version":3}"#))
        let adapter = harness.model.terminalScreenAdapter
        try await Self.waitUntil("the failed start wasn't told") { adapter.commandFailureEvent != nil }
        XCTAssertEqual(adapter.commandFailureEvent?.message, "Terminal failed to start (exit code 3): no shell here")
        try await Task.sleep(for: .milliseconds(150))
        let writes = try await Self.calls(harness.transport, "doc.set")
        XCTAssertEqual(writes.count, 2)
        XCTAssertEqual(harness.model.view.tabs.map(\.id), ["a", "b"])
    }

    /// A split whose terminal core lists ended before it answers the start: nothing goes in the layout, so nothing is
    /// taken out of it.
    func testASplitWhoseStartFailedFirstWritesNothing() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        try await Self.answerSecondRead(harness.transport)
        let adapter = harness.model.terminalScreenAdapter
        XCTAssertEqual(adapter.splitFocusedPane(GHOSTTY_SPLIT_DIRECTION_DOWN), .queued)
        let run = try await Self.call(harness.transport, "terminal.run")
        let finished = CoreTest.event(7, type: "finished", terminal: "t3", data: #"{"exit_code":3,"finished_ms":1500,"reason":"exited","signal":null}"#)
        await harness.transport.serve(CoreTest.frame(3, Self.created("t3", tab: "a")) + CoreTest.frame(3, finished))
        try await Self.waitUntil("t3 wasn't listed ended") { harness.model.record("t3").map { !$0.isLive } == true }
        await harness.transport.serve(CoreTest.reply(run.id, Self.made("t3", tab: "a")))
        let read = try await Self.call(harness.transport, "terminal.read")
        await harness.transport.serve(CoreTest.reply(read.id, #"{"complete":true,"how":"screen","text":"no shell here\n"}"#))
        try await Self.waitUntil("the failed start wasn't told") { adapter.commandFailureEvent != nil }
        try await Task.sleep(for: .milliseconds(150))
        let writes = try await Self.calls(harness.transport, "doc.set")
        XCTAssertEqual(writes.count, 0)
        XCTAssertEqual(harness.model.view.tabs.map(\.id), ["a", "b"])
    }

    /// The terminal a new session was made with, opened running, fails to start after all: the session's space, which
    /// it alone held, goes from the layout with it, and the session has ended, saying why under Session Ended, and is
    /// forgotten, once.
    func testASessionsTerminalThatFailsToStartAfterOpeningTakesItsSpace() async throws {
        let lone = #"{"spaces":[{"id":"s","name":"work","tabs":[{"id":"a","name":"","root":{"id":"a","type":"row","children":[{"id":"p1","type":"block","content":{"terminal":"t1"}}]}}]}]}"#
        let harness = try await makeHarness(layout: lone, tabs: 1)
        _ = try await shownTerminal(harness, "t1", channel: 4)
        let second = try await Self.call(harness.transport, "doc.get", index: 1)
        await harness.transport.serve(CoreTest.reply(second.id, #"{"value":\#(lone),"version":1}"#))
        try await Task.sleep(for: .milliseconds(50))
        var forgotten = 0
        harness.model.made(with: "t1") { forgotten += 1 }

        // As on a device: the screen's stream closes with the program's exit, then core lists it finished.
        let end = #"{"exit_code":3,"reason":"exited","signal":null}"#
        await harness.transport.serve(HerdrCoreFrame(channel: 4, kind: .close, payload: Array(end.utf8)).bytes)
        try await Task.sleep(for: .milliseconds(50))
        let finished = CoreTest.event(7, type: "finished", terminal: "t1", data: #"{"exit_code":3,"finished_ms":1500,"reason":"exited","signal":null}"#)
        await harness.transport.serve(CoreTest.frame(3, finished))
        let tidy = try await Self.call(harness.transport, "doc.set")
        XCTAssertEqual(tidy.params["version"] as? Int, 1)
        XCTAssertEqual(((tidy.params["value"] as? [String: Any])?["spaces"] as? [[String: Any]])?.count, 0)
        await harness.transport.serve(CoreTest.reply(tidy.id, #"{"version":2}"#))
        let read = try await Self.call(harness.transport, "terminal.read")
        XCTAssertEqual(read.params["terminal"] as? String, "t1")
        await harness.transport.serve(CoreTest.reply(read.id, #"{"complete":true,"how":"screen","text":"no shell here\n"}"#))
        let said = "Terminal failed to start (exit code 3): no shell here"
        try await Self.waitUntil("the failed start wasn't told") { harness.model.failure?.detail == said }
        XCTAssertEqual(harness.model.failure?.kind, .sessionEnded)
        XCTAssertEqual(harness.model.failure?.detail, "Terminal failed to start (exit code 3): no shell here")
        XCTAssertNil(harness.model.terminalScreenAdapter.commandFailureEvent, "said under Session Ended, not under it")
        XCTAssertEqual(forgotten, 1)
    }

    /// The same, where core lists the terminal ended before the session is saved and the screen hears it was made with
    /// it: the screen has said the session ended meanwhile, then says why under it, once, and the session is forgotten.
    func testASessionsTerminalListedEndedBeforeItIsSavedIsSaidOnce() async throws {
        let lone = #"{"spaces":[{"id":"s","name":"work","tabs":[{"id":"a","name":"","root":{"id":"a","type":"row","children":[{"id":"p1","type":"block","content":{"terminal":"t1"}}]}}]}]}"#
        let harness = try await makeHarness(layout: lone, tabs: 1)
        _ = try await shownTerminal(harness, "t1", channel: 4)
        let second = try await Self.call(harness.transport, "doc.get", index: 1)
        await harness.transport.serve(CoreTest.reply(second.id, #"{"value":\#(lone),"version":1}"#))
        try await Task.sleep(for: .milliseconds(50))
        let finished = CoreTest.event(7, type: "finished", terminal: "t1", data: #"{"exit_code":3,"finished_ms":1500,"reason":"exited","signal":null}"#)
        await harness.transport.serve(CoreTest.frame(3, finished))
        let end = #"{"exit_code":3,"reason":"exited","signal":null}"#
        await harness.transport.serve(HerdrCoreFrame(channel: 4, kind: .close, payload: Array(end.utf8)).bytes)
        try await Self.waitUntil("the session didn't end") { harness.model.failure?.kind == .sessionEnded }
        XCTAssertNil(harness.model.failure?.detail)

        var forgotten = 0
        harness.model.made(with: "t1") { forgotten += 1 }
        let tidy = try await Self.call(harness.transport, "doc.set")
        XCTAssertEqual(((tidy.params["value"] as? [String: Any])?["spaces"] as? [[String: Any]])?.count, 0)
        await harness.transport.serve(CoreTest.reply(tidy.id, #"{"version":2}"#))
        let read = try await Self.call(harness.transport, "terminal.read")
        await harness.transport.serve(CoreTest.reply(read.id, #"{"complete":true,"how":"screen","text":"no shell here\n"}"#))
        let said = "Terminal failed to start (exit code 3): no shell here"
        try await Self.waitUntil("the failed start wasn't told") { harness.model.failure?.detail == said }
        XCTAssertEqual(harness.model.failure?.kind, .sessionEnded)
        XCTAssertNil(harness.model.terminalScreenAdapter.commandFailureEvent)
        try await Task.sleep(for: .milliseconds(150))
        let reads = try await Self.calls(harness.transport, "terminal.read")
        XCTAssertEqual(reads.count, 1)
        XCTAssertEqual(forgotten, 1)
    }

    /// The terminal a session was made with fails to start once a person has another terminal of it on screen, as one
    /// a New Tab made at once: it is said over that terminal, and the session, which goes on, isn't forgotten.
    func testASessionsTerminalThatFailsBesideAnotherKeepsTheSession() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        try await Self.answerSecondRead(harness.transport)
        var forgotten = 0
        harness.model.made(with: "t2") { forgotten += 1 }
        let finished = CoreTest.event(7, type: "finished", terminal: "t2", data: #"{"exit_code":3,"finished_ms":1500,"reason":"exited","signal":null}"#)
        await harness.transport.serve(CoreTest.frame(3, finished))
        let tidy = try await Self.call(harness.transport, "doc.set")
        await harness.transport.serve(CoreTest.reply(tidy.id, #"{"version":2}"#))
        let read = try await Self.call(harness.transport, "terminal.read")
        XCTAssertEqual(read.params["terminal"] as? String, "t2")
        await harness.transport.serve(CoreTest.reply(read.id, #"{"complete":true,"how":"screen","text":"no shell here\n"}"#))
        let adapter = harness.model.terminalScreenAdapter
        try await Self.waitUntil("the failed start wasn't told") { adapter.commandFailureEvent != nil }
        XCTAssertEqual(adapter.commandFailureEvent?.message, "Terminal failed to start (exit code 3): no shell here")
        XCTAssertNil(harness.model.failure)
        XCTAssertEqual(forgotten, 0)
    }

    /// A new terminal whose program ends with an error later than 2 s after it started, as a shell left with `exit`
    /// after a failed command does, started fine: nothing is told.
    func testANewTerminalThatEndsLaterIsNoFailedStart() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        XCTAssertTrue(harness.model.newTab())
        let run = try await Self.call(harness.transport, "terminal.run")
        let tab = try Self.tab(of: run)
        let finished = CoreTest.event(7, type: "finished", terminal: "t3", data: #"{"exit_code":1,"finished_ms":2002,"reason":"exited","signal":null}"#)
        await harness.transport.serve(
            CoreTest.reply(run.id, Self.made("t3", tab: tab)) + CoreTest.frame(3, Self.created("t3", tab: tab)) + CoreTest.frame(3, finished)
        )
        // Listed, gone to, and gone: the screen is on its neighbour.
        try await Self.waitUntil("the ended terminal's tab stayed") { harness.model.view.shown == "t2" && harness.model.view.tabs.count == 2 }
        try await Task.sleep(for: .milliseconds(150))
        let reads = try await Self.calls(harness.transport, "terminal.read")
        XCTAssertEqual(reads.count, 0)
        XCTAssertNil(harness.model.terminalScreenAdapter.commandFailureEvent)
    }

    /// A space's session offers New Tab whatever its link's state. While the link isn't connected, New Tab asks core
    /// nothing, then or once it is back, and the screen says no tab was made and why, which the open Tabs sheet shows
    /// over its New Tab; a terminal's session, in no space, offers none.
    func testNewTabIsASpacesAndWhileTheLinkIsDownAsksNothingAndSaysSo() async throws {
        let harness = try await makeHarness()
        let loose = makeSession(
            on: harness.model.target.server, links: harness.links, opener: harness.opener, transport: harness.transport,
            box: harness.box, place: .terminal("t2")
        )
        XCTAssertFalse(loose.model.terminalScreenAdapter.canCreateTopLevel)
        XCTAssertEqual(loose.model.terminalScreenAdapter.createTopLevel(inGroup: nil), .missingTarget(.host))

        _ = try await shownTerminal(harness, "t1", channel: 4)
        // The next connection opens, and is answered only after New Tab.
        let second = await harness.opener.bridge()
        await harness.transport.finishServing()
        try await Self.waitUntil("the link stayed connected") { !harness.model.isConnected }
        let adapter = harness.model.terminalScreenAdapter
        XCTAssertTrue(adapter.canCreateTopLevel)
        XCTAssertEqual(adapter.createTopLevel(inGroup: nil), .missingTarget(.host))
        let message = "No tab was made: not connected to Herdr Core."
        XCTAssertEqual(adapter.commandFailureEvent?.message, message)
        XCTAssertEqual(adapter.terminalScreenPresentationProjection.statusOverlay, .commandFailure(message))

        try await Self.serveCore(second)
        let attach = try await Self.call(second, "terminal.attach")
        XCTAssertEqual(attach.params["terminal"] as? String, "t1")
        try await Task.sleep(for: .milliseconds(100))
        let runs = try await Self.calls(harness.transport, "terminal.run") + Self.calls(second, "terminal.run")
        XCTAssertEqual(runs.count, 0)
        XCTAssertEqual(harness.model.view.tabs.map(\.id), ["a", "b"])
    }

    // MARK: - Through the layout

    /// New Tab puts its tab in the layout after the tab on screen, named as given, as the desktop's `tab.new` does,
    /// once core answers with its terminal; the screen goes there once core lists it.
    func testNewTabPutsItsTabInTheLayoutAfterTheTabOnScreen() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        try await Self.answerSecondRead(harness.transport)
        XCTAssertTrue(harness.model.newTab(named: "docs"))
        let run = try await Self.call(harness.transport, "terminal.run")
        let tab = try Self.tab(of: run)
        await harness.transport.serve(CoreTest.reply(run.id, Self.made("t3", tab: tab)))

        let write = try await Self.call(harness.transport, "doc.set")
        let value = try XCTUnwrap(write.params["value"] as? [String: Any])
        let tabs = try XCTUnwrap((value["spaces"] as? [[String: Any]])?.first?["tabs"] as? [[String: Any]])
        XCTAssertEqual(tabs.map { $0["id"] as? String }, ["a", tab, "b"])
        XCTAssertEqual(tabs[1]["name"] as? String, "docs")
        let block = try XCTUnwrap(((tabs[1]["root"] as? [String: Any])?["children"] as? [[String: Any]])?.first)
        XCTAssertEqual(block["content"] as? [String: String], ["terminal": "t3"])
        XCTAssertEqual(write.params["version"] as? Int, 1)
        await harness.transport.serve(CoreTest.reply(write.id, #"{"version":2}"#) + CoreTest.frame(3, Self.created("t3", tab: tab)))

        try await Self.waitUntil("the screen didn't go to the new tab") { harness.model.view.shown == "t3" }
        try await Self.waitUntil("the layout's tab wasn't listed") { harness.model.view.tabs.map(\.id) == ["a", tab, "b"] }
        XCTAssertEqual(harness.model.view.tabs[1].name, "docs")
        XCTAssertNil(harness.model.terminalScreenAdapter.commandFailureEvent)
        let runs = try await Self.calls(harness.transport, "terminal.run")
        XCTAssertEqual(runs.count, 1)
    }

    /// Split down starts a terminal in the tab on screen, as the desktop's `pane.split` does, and puts it in a new pane
    /// below the one on screen once core answers with it; the screen goes there once core lists it. Split right and
    /// down are offered; Herdr has no split left or up.
    func testSplitPutsANewPaneBesideTheOneOnScreen() async throws {
        let shell = #"{"name":"zsh","cwd":"/work/api"}"#
        let harness = try await makeHarness(t1: HerdrCoreTerminalsTests.record("t1", foreground: shell, pid: 11))
        _ = try await shownTerminal(harness, "t1", channel: 4)
        try await Self.answerSecondRead(harness.transport)
        let adapter = harness.model.terminalScreenAdapter
        XCTAssertTrue(adapter.canSplitPane)
        XCTAssertEqual(adapter.splitFocusedPaneInteractionEffect(), .refocusAndDismissOnQueued)
        XCTAssertEqual(adapter.splitFocusedPane(GHOSTTY_SPLIT_DIRECTION_LEFT), .missingTarget(.focusedPane))
        XCTAssertEqual(adapter.splitFocusedPane(GHOSTTY_SPLIT_DIRECTION_DOWN), .queued)

        let run = try await Self.call(harness.transport, "terminal.run")
        XCTAssertEqual(run.params["labels"] as? [String: String], ["herdr.space": "s", "herdr.tab": "a", "herdr.seen": "0"])
        XCTAssertEqual(run.params["cwd"] as? String, "/work/api")
        XCTAssertEqual(Set(run.params.keys), ["argv", "cwd", "env", "labels", "keep", "size", "display"])
        await harness.transport.serve(CoreTest.reply(run.id, Self.made("t3", tab: "a")))

        let write = try await Self.call(harness.transport, "doc.set")
        let value = try XCTUnwrap(write.params["value"] as? [String: Any])
        let tabs = try XCTUnwrap((value["spaces"] as? [[String: Any]])?.first?["tabs"] as? [[String: Any]])
        let root = try XCTUnwrap(tabs.first?["root"] as? [String: Any])
        let column = try XCTUnwrap((root["children"] as? [[String: Any]])?.first)
        XCTAssertEqual(column["type"] as? String, "column")
        let panes = try XCTUnwrap(column["children"] as? [[String: Any]])
        XCTAssertEqual(panes.map { ($0["content"] as? [String: String])?["terminal"] }, ["t1", "t3"])
        XCTAssertEqual(panes.first?["id"] as? String, "p1")
        await harness.transport.serve(CoreTest.frame(3, Self.created("t3", tab: "a")))

        let attach = try await Self.call(harness.transport, "terminal.attach", index: 1)
        XCTAssertEqual(attach.params["terminal"] as? String, "t3")
        XCTAssertEqual(harness.model.view.shown, "t3")
        XCTAssertEqual(harness.model.view.tabs.map(\.id), ["a", "b"])
        let runs = try await Self.calls(harness.transport, "terminal.run")
        XCTAssertEqual(runs.count, 1)
    }

    /// A split of a terminal no pane of the layout holds, here one only its labels place in the tab, asks nothing and
    /// says why, as the desktop splits only a pane of its tree; so does one while the link is down.
    func testASplitWithNoPaneToSplitOrNoLinkAsksNothingAndSaysSo() async throws {
        let harness = try await makeHarness(extra: [Self.made("t3", tab: "a")])
        _ = try await shownTerminal(harness, "t1", channel: 4)
        let adapter = harness.model.terminalScreenAdapter
        harness.model.show("t3", by: .sheet)
        XCTAssertEqual(adapter.splitFocusedPane(GHOSTTY_SPLIT_DIRECTION_RIGHT), .missingTarget(.focusedPane))
        XCTAssertEqual(adapter.commandFailureEvent?.message, "No pane was made: this terminal isn't in a pane of the Herdr layout.")

        harness.model.show("t1", by: .sheet)
        let second = await harness.opener.bridge()
        await harness.transport.finishServing()
        try await Self.waitUntil("the link stayed connected") { !harness.model.isConnected }
        XCTAssertTrue(adapter.canSplitPane)
        XCTAssertEqual(adapter.splitFocusedPane(GHOSTTY_SPLIT_DIRECTION_RIGHT), .missingTarget(.focusedPane))
        XCTAssertEqual(adapter.commandFailureEvent?.message, "No pane was made: not connected to Herdr Core.")
        try await Self.serveCore(second)
        _ = try await Self.call(second, "terminal.attach")
        try await Task.sleep(for: .milliseconds(100))
        let runs = try await Self.calls(harness.transport, "terminal.run") + Self.calls(second, "terminal.run")
        XCTAssertEqual(runs.count, 0)
    }

    /// A split refused while New Tab's terminal is on its way leaves New Tab's going there: the screen still goes to
    /// the new tab once core lists it.
    func testARefusedSplitLeavesNewTabsGoingThere() async throws {
        let harness = try await makeHarness(extra: [Self.made("t3", tab: "a")])
        _ = try await shownTerminal(harness, "t1", channel: 4)
        try await Self.answerSecondRead(harness.transport)
        harness.model.show("t3", by: .sheet)
        XCTAssertTrue(harness.model.newTab())
        XCTAssertFalse(harness.model.split(.row))
        let run = try await Self.call(harness.transport, "terminal.run")
        let tab = try Self.tab(of: run)
        await harness.transport.serve(CoreTest.frame(3, Self.created("t6", tab: tab)) + CoreTest.reply(run.id, Self.made("t6", tab: tab)))
        try await Self.waitUntil("the screen didn't go to New Tab's terminal") { harness.model.view.shown == "t6" }
    }

    /// Core refuses a split's start: the screen says so in core's words, stays, and writes nothing.
    func testARefusedSplitSaysWhyAndWritesNothing() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        try await Self.answerSecondRead(harness.transport)
        XCTAssertTrue(harness.model.split(.row))
        let run = try await Self.call(harness.transport, "terminal.run")
        let refusal = #"{"code":-32000,"data":{"hint":"","kind":"spawn_failed"},"message":"cannot start a terminal"}"#
        await harness.transport.serve(CoreTest.frame(0, #"{"error":\#(refusal),"id":\#(run.id),"jsonrpc":"2.0"}"#))
        let adapter = harness.model.terminalScreenAdapter
        try await Self.waitUntil("the refusal wasn't shown") { adapter.commandFailureEvent != nil }
        XCTAssertEqual(adapter.commandFailureEvent?.message, "Herdr Core didn't start the terminal: cannot start a terminal")
        XCTAssertEqual(harness.model.view.shown, "t1")
        try await Task.sleep(for: .milliseconds(100))
        let writes = try await Self.calls(harness.transport, "doc.set")
        XCTAssertEqual(writes.count, 0)
    }

    /// The link ends after core answered the start and before the layout's write was answered: nothing is said, and
    /// neither the start nor the write is asked again; the next connection's listing, where the terminal's labels
    /// place it, moves the screen there.
    func testALinkThatEndsBeforeThePlacementIsAnsweredLeavesTheTerminalToItsLabels() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        try await Self.answerSecondRead(harness.transport)
        XCTAssertTrue(harness.model.newTab(named: "docs"))
        let run = try await Self.call(harness.transport, "terminal.run")
        let tab = try Self.tab(of: run)
        await harness.transport.serve(CoreTest.reply(run.id, Self.made("t3", tab: tab)))
        _ = try await Self.call(harness.transport, "doc.set")

        let second = await harness.opener.bridge()
        await harness.transport.finishServing()
        try await Self.serveCore(second, extra: [Self.made("t3", tab: tab)])
        let attach = try await Self.call(second, "terminal.attach")
        XCTAssertEqual(attach.params["terminal"] as? String, "t3")
        XCTAssertEqual(harness.model.view.tabs.map(\.id), ["a", "b", tab])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(harness.model.terminalScreenAdapter.commandFailureEvent)
        let again = try await Self.calls(second, "terminal.run") + Self.calls(second, "doc.set")
        XCTAssertEqual(again.count, 0, "asked again")
    }

    /// A split and a rename tapped while this phone's placement of New Tab's terminal hasn't been answered, as on a slow
    /// link with a Herdr window open on the same core: the window adopts the terminal under a pane of its own first, so
    /// core refuses the placement as a conflict, the layout read then holds the window's pane, and the placement is
    /// written in it. Both wait for that: the rename is made in that layout and stored, and the split goes beside the
    /// pane core holds, one terminal for it.
    func testASplitAndARenameInAPlacementsWindowWaitForIt() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        try await Self.answerSecondRead(harness.transport)
        XCTAssertTrue(harness.model.newTab())
        let run = try await Self.call(harness.transport, "terminal.run")
        let tab = try Self.tab(of: run)
        await harness.transport.serve(CoreTest.frame(3, Self.created("t3", tab: tab)) + CoreTest.reply(run.id, Self.made("t3", tab: tab)))
        let placement = try await Self.call(harness.transport, "doc.set")
        try await Self.waitUntil("New Tab's terminal wasn't shown") { harness.model.view.shown == "t3" }

        XCTAssertEqual(harness.model.renameField(ofTab: tab)?.name, "")
        XCTAssertTrue(harness.model.renameTab(tab, to: "docs"))
        XCTAssertTrue(harness.model.split(.row))
        try await Task.sleep(for: .milliseconds(100))
        let early = try await Self.calls(harness.transport, "terminal.run")
        XCTAssertEqual(early.count, 1, "the split started before the placement was answered")
        let writes = try await Self.calls(harness.transport, "doc.set")
        XCTAssertEqual(writes.count, 1, "the rename went before the placement was answered")

        let conflict = #"{"code":-32000,"data":{"hint":"","kind":"conflict"},"message":"elsewhere"}"#
        await harness.transport.serve(CoreTest.frame(0, #"{"error":\#(conflict),"id":\#(placement.id),"jsonrpc":"2.0"}"#))
        let read = try await Self.call(harness.transport, "doc.get", index: 2)
        let adopted = String(Self.layout.dropLast(4))
            + #",{"id":"\#(tab)","name":"","root":{"id":"\#(tab)","type":"row","children":[{"id":"w3","type":"block","content":{"terminal":"t3"}}]}}]}]}"#
        await harness.transport.serve(CoreTest.reply(read.id, #"{"value":\#(adopted),"version":2}"#))
        let again = try await Self.call(harness.transport, "doc.set", index: 1)
        XCTAssertEqual(again.params["version"] as? Int, 2)
        await harness.transport.serve(CoreTest.reply(again.id, #"{"version":3}"#))

        let rename = try await Self.call(harness.transport, "doc.set", index: 2)
        XCTAssertEqual(rename.params["version"] as? Int, 3)
        let renamed = try XCTUnwrap(((rename.params["value"] as? [String: Any])?["spaces"] as? [[String: Any]])?.first?["tabs"] as? [[String: Any]])
        XCTAssertEqual(renamed.first { $0["id"] as? String == tab }?["name"] as? String, "docs")
        await harness.transport.serve(CoreTest.reply(rename.id, #"{"version":4}"#))

        let split = try await Self.call(harness.transport, "terminal.run", index: 1)
        XCTAssertEqual(try Self.tab(of: split), tab)
        await harness.transport.serve(CoreTest.frame(3, CoreTest.event(7, type: "created", terminal: "t4", data: Self.made("t4", tab: tab))) + CoreTest.reply(split.id, Self.made("t4", tab: tab)))
        let beside = try await Self.call(harness.transport, "doc.set", index: 3)
        XCTAssertEqual(beside.params["version"] as? Int, 4)
        let tabs = try XCTUnwrap(((beside.params["value"] as? [String: Any])?["spaces"] as? [[String: Any]])?.first?["tabs"] as? [[String: Any]])
        let root = try XCTUnwrap(tabs.first { $0["id"] as? String == tab }?["root"] as? [String: Any])
        func blocks(_ node: [String: Any]) -> [(pane: String?, terminal: String?)] {
            guard node["type"] as? String != "block" else {
                return [(node["id"] as? String, (node["content"] as? [String: String])?["terminal"])]
            }
            return (node["children"] as? [[String: Any]] ?? []).flatMap(blocks)
        }
        XCTAssertEqual(blocks(root).map(\.terminal), ["t3", "t4"])
        XCTAssertEqual(blocks(root).first?.pane, "w3")
        let runs = try await Self.calls(harness.transport, "terminal.run")
        XCTAssertEqual(runs.count, 2)
    }

    /// A split tapped while a placement is pending, after which the person goes to another terminal before it runs:
    /// it splits the pane on screen at the tap, in that terminal's folder, and the screen stays where the person went,
    /// as for a split that doesn't wait.
    func testASplitThatWaitsTakesItsTerminalAtTheTapAndLeavesALaterPickAlone() async throws {
        let api = #"{"name":"zsh","cwd":"/work/api"}"#
        let harness = try await makeHarness(t1: HerdrCoreTerminalsTests.record("t1", foreground: api, pid: 11))
        _ = try await shownTerminal(harness, "t1", channel: 4)
        try await Self.answerSecondRead(harness.transport)
        XCTAssertTrue(harness.model.newTab())
        let run = try await Self.call(harness.transport, "terminal.run")
        let tab = try Self.tab(of: run)
        let docs = HerdrCoreTerminalsTests.record("t3", foreground: #"{"name":"zsh","cwd":"/work/docs"}"#, pid: 13).replacingOccurrences(
            of: #""labels":{}"#,
            with: #""labels":{"herdr.seen":"0","herdr.space":"s","herdr.tab":"\#(tab)"}"#
        )
        await harness.transport.serve(CoreTest.frame(3, CoreTest.event(6, type: "created", terminal: "t3", data: docs)) + CoreTest.reply(run.id, docs))
        let placement = try await Self.call(harness.transport, "doc.set")
        try await Self.waitUntil("New Tab's terminal wasn't shown") { harness.model.view.shown == "t3" }

        XCTAssertTrue(harness.model.split(.column))
        harness.model.show("t1", by: .sheet)
        await harness.transport.serve(CoreTest.reply(placement.id, #"{"version":2}"#))

        let split = try await Self.call(harness.transport, "terminal.run", index: 1)
        XCTAssertEqual(try Self.tab(of: split), tab)
        XCTAssertEqual(split.params["cwd"] as? String, "/work/docs")
        let made = Self.made("t4", tab: tab)
        await harness.transport.serve(CoreTest.frame(3, CoreTest.event(7, type: "created", terminal: "t4", data: made)) + CoreTest.reply(split.id, made))
        let beside = try await Self.call(harness.transport, "doc.set", index: 1)
        let tabs = try XCTUnwrap(((beside.params["value"] as? [String: Any])?["spaces"] as? [[String: Any]])?.first?["tabs"] as? [[String: Any]])
        XCTAssertNotNil(tabs.first { $0["id"] as? String == tab })
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(harness.model.view.shown, "t1")
    }

    /// While this phone places the session's space under a name, Rename Session starts with that name, though the
    /// layout holds another meanwhile (a Herdr window that adopted the terminal first stores it unnamed); once core
    /// has answered, with the name the layout holds.
    func testRenameSessionStartsWithTheNameBeingPlaced() async throws {
        // A window adopted t3 in tab a, as it adopts a terminal labelled there.
        let adopted = Self.layout.replacingOccurrences(
            of: #"{"id":"p1","type":"block","content":{"terminal":"t1"}}"#,
            with: #"{"id":"p1","type":"block","content":{"terminal":"t1"}},{"id":"w3","type":"block","content":{"terminal":"t3"}}"#
        )
        let harness = try await makeHarness(extra: [Self.made("t3", tab: "a")], layout: adopted)
        _ = try await shownTerminal(harness, "t1", channel: 4)
        let read = try await Self.call(harness.transport, "doc.get", index: 1)
        await harness.transport.serve(CoreTest.reply(read.id, #"{"value":\#(adopted),"version":1}"#))
        try await Self.waitUntil("the layout wasn't read") { harness.model.spaceRenameField != nil }
        XCTAssertEqual(harness.model.spaceRenameField?.name, "work")
        let link = try XCTUnwrap(harness.links.link(harness.server))
        let placing = link.place("t3", in: .space(id: "s", name: "notes", folder: "/work", tab: "a"))
        let write = try await Self.call(harness.transport, "doc.set")
        XCTAssertEqual(harness.model.spaceRenameField?.name, "notes")

        await harness.transport.serve(CoreTest.reply(write.id, #"{"version":2}"#))
        _ = await placing.value
        XCTAssertEqual(harness.model.spaceRenameField?.name, "notes")
        XCTAssertTrue(link.placing.isEmpty)
    }

    /// The tab a start labels its terminal with.
    private static func tab(of run: Call) throws -> String {
        try XCTUnwrap((run.params["labels"] as? [String: String])?["herdr.tab"])
    }

    /// A live record of `address` with a program, labelled into `tab` of space s as New Tab labels it.
    private static func made(_ address: String, tab: String) -> String {
        HerdrCoreTerminalsTests.record(address, pid: 13).replacingOccurrences(
            of: #""labels":{}"#,
            with: #""labels":{"herdr.seen":"0","herdr.space":"s","herdr.tab":"\#(tab)"}"#
        )
    }

    /// Core's event that `address` started in `tab`, after the snapshot's.
    private static func created(_ address: String, tab: String) -> String {
        CoreTest.event(6, type: "created", terminal: address, data: made(address, tab: tab))
    }

    // MARK: - Closing

    /// A tab's Close in the Tabs sheet asks first and changes nothing until the person agrees; then the layout loses
    /// the tab, and once core holds that, its terminal is asked to end.
    func testATabsCloseIsAskedFirstAndGoesOnceAgreed() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        // The read after the subscription, which a write waits for.
        let read = try await Self.call(harness.transport, "doc.get", index: 1)
        await harness.transport.serve(CoreTest.reply(read.id, #"{"value":\#(Self.layout),"version":1}"#))
        let adapter = harness.model.terminalScreenAdapter
        XCTAssertTrue(adapter.canCloseTopLevel)
        XCTAssertTrue(adapter.canClosePane)
        let tab = try XCTUnwrap(adapter.windowSelectionSheetRenderProjection(group: nil).windows.first)
        XCTAssertNil(tab.closeConfirmation, "the tile asks; the model's question is the one that counts")

        XCTAssertEqual(adapter.closeTopLevel(tab.id), .queued)
        XCTAssertEqual(adapter.askedCloseConfirmation, GhosttyCloseConfirmation(
            title: "Close Tab 1?", message: "The program in it will end.", action: "Close"
        ))
        adapter.answerAskedCloseConfirmation(agreed: false)
        XCTAssertNil(adapter.askedCloseConfirmation)
        try await Task.sleep(for: .milliseconds(100))
        let declined = try await Self.calls(harness.transport, "doc.set")
        XCTAssertEqual(declined.count, 0, "a close declined wrote the layout")

        XCTAssertEqual(adapter.closeTopLevel(tab.id), .queued)
        adapter.answerAskedCloseConfirmation(agreed: true)
        // The dialog answers no as it goes, after the yes.
        adapter.answerAskedCloseConfirmation(agreed: false)
        let write = try await Self.call(harness.transport, "doc.set")
        let kills = try await Self.calls(harness.transport, "terminal.kill")
        XCTAssertEqual(kills.count, 0, "a kill went before core held the layout")
        await harness.transport.serve(CoreTest.reply(write.id, #"{"version":2}"#))
        let kill = try await Self.call(harness.transport, "terminal.kill")
        XCTAssertEqual(kill.params["terminal"] as? String, "t1")
        try await Self.waitUntil("the screen stayed on the closing terminal") { harness.model.view.tabs.map(\.id) == ["b"] }
    }

    /// The Tabs sheet closes once the session's space has gone, as the Panes sheet does once its tab goes.
    func testTheTabsSheetClosesOnceTheSpaceIsGone() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        let read = try await Self.call(harness.transport, "doc.get", index: 1)
        await harness.transport.serve(CoreTest.reply(read.id, #"{"value":\#(Self.layout),"version":1}"#))
        let adapter = harness.model.terminalScreenAdapter
        XCTAssertFalse(adapter.paneSelectionSheetTopologyProjection(topLevelID: nil).shouldDismissSheet)

        XCTAssertTrue(harness.model.askToClose(.space("s")))
        harness.model.answerAskedClose(agreed: true)
        let write = try await Self.call(harness.transport, "doc.set")
        await harness.transport.serve(CoreTest.reply(write.id, #"{"version":2}"#))
        try await Self.waitUntil("the session kept its tabs") { harness.model.view.tabs.isEmpty }
        XCTAssertTrue(adapter.paneSelectionSheetTopologyProjection(topLevelID: nil).shouldDismissSheet)
    }

    /// On a core older than 0.1.13 Close says it needs a newer one, and nothing is asked or written.
    func testAnOlderCoreSaysClosingNeedsANewerOne() async throws {
        let harness = try await makeHarness(version: "0.1.11")
        _ = try await shownTerminal(harness, "t1", channel: 4)
        let adapter = harness.model.terminalScreenAdapter
        let tab = try XCTUnwrap(adapter.windowSelectionSheetRenderProjection(group: nil).windows.first)
        XCTAssertEqual(adapter.closeTopLevel(tab.id), .missingTarget(.topLevel(tab.id)))
        XCTAssertNil(adapter.askedCloseConfirmation)
        XCTAssertEqual(adapter.commandFailureEvent?.message,
                       "Closing from Remux needs Herdr Core 0.1.13 or newer. This computer has 0.1.11.")
        try await Task.sleep(for: .milliseconds(100))
        let written = try await Self.calls(harness.transport, "doc.set") + Self.calls(harness.transport, "terminal.kill")
        XCTAssertEqual(written.count, 0)
    }

    /// While the link isn't connected Close stays offered: asking says nothing was closed, and nothing is sent, then or
    /// once the link is back. A close agreed to before the link dropped is said the same way.
    func testACloseTheLinkCantAskSaysSoAndSendsNothing() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        let adapter = harness.model.terminalScreenAdapter
        let tab = try XCTUnwrap(adapter.windowSelectionSheetRenderProjection(group: nil).windows.first)
        XCTAssertEqual(adapter.closeTopLevel(tab.id), .queued)
        let asked = try XCTUnwrap(harness.model.askedClose)
        let second = await harness.opener.bridge()

        await harness.transport.finishServing()
        try await Self.waitUntil("the session didn't say it reconnects") { harness.model.isReconnecting }
        XCTAssertTrue(adapter.canCloseTopLevel)
        XCTAssertTrue(adapter.canClosePane)
        harness.model.answerAskedClose(agreed: true)
        try await Self.waitUntil("the agreed close didn't say why nothing closed") {
            adapter.commandFailureEvent?.message == "Nothing was closed: not connected to Herdr Core."
        }
        XCTAssertEqual(adapter.closeTopLevel(tab.id), .missingTarget(.topLevel(tab.id)))
        let message = "Nothing was closed: not connected to Herdr Core."
        XCTAssertEqual(adapter.commandFailureEvent?.message, message)
        XCTAssertEqual(adapter.terminalScreenPresentationProjection.statusOverlay, .commandFailure(message))

        try await Self.serveCore(second)
        _ = try await Self.call(second, "terminal.attach")
        try await Task.sleep(for: .milliseconds(200))
        for transport in [harness.transport, second] {
            let sent = try await Self.calls(transport, "doc.set") + Self.calls(transport, "terminal.kill")
            XCTAssertEqual(sent.count, 0, "a close the link couldn't ask went later")
        }
        XCTAssertEqual(asked.plan.kills, ["t1"])
    }

    /// A space the person closed leaves the screen as Disconnect leaves it once core holds the layout without it, its
    /// programs asked to end, without waiting for them to go; the close keeps the link until core has answered them.
    func testASpaceThePersonClosedLeavesTheScreenOnceCoreTakesTheClose() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        let read = try await Self.call(harness.transport, "doc.get", index: 1)
        await harness.transport.serve(CoreTest.reply(read.id, #"{"value":\#(Self.layout),"version":1}"#))

        XCTAssertTrue(harness.model.askToClose(.space("s")))
        harness.model.answerAskedClose(agreed: true)
        let write = try await Self.call(harness.transport, "doc.set")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(harness.log.closed, 0, "the session went before core took the close")
        await harness.transport.serve(CoreTest.reply(write.id, #"{"version":2}"#))
        try await Self.waitUntil("the closed session stayed on screen") { harness.log.closed == 1 }
        XCTAssertNil(harness.log.states.last?.disconnectedReason, "the closed session said it ended")
        // Disconnect stops the session, which lets its use of the link go: the close's own use keeps it for its kills.
        await harness.model.stop()
        let kills = [try await Self.call(harness.transport, "terminal.kill"), try await Self.call(harness.transport, "terminal.kill", index: 1)]
        XCTAssertEqual(Set(kills.compactMap { $0.params["terminal"] as? String }), ["t1", "t2"])
        XCTAssertTrue(harness.links.isHeld(harness.server), "the link closed under the close's kills")
        for kill in kills {
            let address = try XCTUnwrap(kill.params["terminal"] as? String)
            await harness.transport.serve(CoreTest.reply(kill.id, HerdrCoreTerminalsTests.record(address, state: "finished")))
        }
        try await Self.waitUntil("the close kept the link once answered") { !harness.links.isHeld(harness.server) }
        XCTAssertEqual(harness.log.closed, 1)
    }

    /// A terminal in no space the person closed leaves the screen once its kill is asked, as there is no layout to
    /// write; the close keeps the link until core has answered it.
    func testATerminalInNoSpaceThePersonClosedLeavesTheScreenOnceItsKillIsAsked() async throws {
        let harness = try await makeHarness(extra: [HerdrCoreTerminalsTests.record("t3", pid: 13)])
        let loose = makeSession(
            on: harness.model.target.server, links: harness.links, opener: harness.opener, transport: harness.transport,
            box: harness.box, place: .terminal("t3")
        )
        _ = try await shownTerminal(loose, "t3", channel: 4)
        let read = try await Self.call(harness.transport, "doc.get", index: 1)
        await harness.transport.serve(CoreTest.reply(read.id, #"{"value":\#(Self.layout),"version":1}"#))

        XCTAssertTrue(loose.model.askToClose(.pane("t3")))
        let question = try XCTUnwrap(loose.model.askedClose)
        XCTAssertEqual(question.plan.place, .terminal("t3"))
        XCTAssertNil(question.plan.edit)
        loose.model.answerAskedClose(agreed: true)
        let kill = try await Self.call(harness.transport, "terminal.kill")
        XCTAssertEqual(kill.params["terminal"] as? String, "t3")
        try await Self.waitUntil("the closed terminal stayed on screen") { loose.log.closed == 1 }
        XCTAssertNil(loose.log.states.last?.disconnectedReason, "the closed session said it ended")
        await loose.model.stop()
        await harness.model.stop()
        XCTAssertTrue(harness.links.isHeld(harness.server), "the link closed under the close's kill")
        await harness.transport.serve(CoreTest.reply(kill.id, HerdrCoreTerminalsTests.record("t3", state: "finished")))
        try await Self.waitUntil("the close kept the link once answered") { !harness.links.isHeld(harness.server) }
        XCTAssertEqual(loose.log.closed, 1)
        XCTAssertEqual(harness.log.closed, 0, "the space's session was taken for closed")
    }

    /// A close of the space that core met with another screen's layout, without the space, ends nothing and doesn't
    /// take the session off the screen: it says why, and that the session has ended.
    func testASpaceCloseCoreDidntTakeLeavesTheSessionSayingItEnded() async throws {
        let harness = try await makeHarness()
        _ = try await shownTerminal(harness, "t1", channel: 4)
        let read = try await Self.call(harness.transport, "doc.get", index: 1)
        await harness.transport.serve(CoreTest.reply(read.id, #"{"value":\#(Self.layout),"version":1}"#))

        XCTAssertTrue(harness.model.askToClose(.space("s")))
        harness.model.answerAskedClose(agreed: true)
        let write = try await Self.call(harness.transport, "doc.set")
        await harness.transport.serve(CoreTest.frame(0, #"{"error":{"code":-32000,"data":{"hint":"","kind":"conflict"},"message":"elsewhere"},"id":\#(write.id),"jsonrpc":"2.0"}"#))
        let readBack = try await Self.call(harness.transport, "doc.get", index: 2)
        await harness.transport.serve(CoreTest.reply(readBack.id, #"{"value":{"spaces":[]},"version":3}"#))
        try await Self.waitUntil("the refused close wasn't said") {
            harness.model.terminalScreenAdapter.commandFailureEvent?.message == "Layout changed elsewhere, so nothing was closed."
        }
        try await Self.waitUntil("the session didn't say it ended") { harness.log.states.last?.disconnectedReason?.kind == .sessionEnded }
        XCTAssertEqual(harness.log.closed, 0, "a close core didn't take left the screen")
        let kills = try await Self.calls(harness.transport, "terminal.kill")
        XCTAssertEqual(kills.count, 0)
    }

    /// A close asked as the space's, which a tab added before the person agreed narrows to its tab, takes only the tab
    /// off: the session stays on its other tab, and once that ends by itself, before the close's answer or after it,
    /// the session says it ended, as any end.
    func testACloseNarrowedToATabLeavesTheSessionToSayALaterEnd() async throws {
        for endsBeforeTheAnswer in [false, true] {
            let harness = try await makeHarness()
            _ = try await shownTerminal(harness, "t1", channel: 4)
            let read = try await Self.call(harness.transport, "doc.get", index: 1)
            let single = #"{"spaces":[{"id":"s","tabs":[{"id":"a","root":{"id":"p1","type":"block","content":{"terminal":"t1"}}}]}]}"#
            await harness.transport.serve(CoreTest.reply(read.id, #"{"value":\#(single),"version":2}"#))
            try await Self.waitUntil("the space didn't hold one tab") { harness.model.view.tabs.count == 1 }
            XCTAssertTrue(harness.model.askToClose(.tab(id: "a", holding: "t1")))
            let question = try XCTUnwrap(harness.model.askedClose)
            guard case .space = question.plan.scope else { return XCTFail("asked \(question.plan.scope)") }
            await harness.transport.serve(CoreTest.frame(3, CoreTest.event(6, type: "doc", data: #"{"name":"herdr-app","version":3}"#)))
            let refreshed = try await Self.call(harness.transport, "doc.get", index: 2)
            await harness.transport.serve(CoreTest.reply(refreshed.id, #"{"value":\#(Self.layout),"version":3}"#))
            try await Self.waitUntil("the tab added didn't show") { harness.model.view.tabs.count == 2 }

            harness.model.answerAskedClose(agreed: true)
            let write = try await Self.call(harness.transport, "doc.set")
            await harness.transport.serve(CoreTest.reply(write.id, #"{"version":4}"#))
            let kill = try await Self.call(harness.transport, "terminal.kill")
            XCTAssertEqual(kill.params["terminal"] as? String, "t1")
            let t2Ended = CoreTest.frame(3, CoreTest.event(7, type: "finished", terminal: "t2", data: #"{"exit_code":0,"finished_ms":2002,"reason":"exited","signal":null}"#))
            if endsBeforeTheAnswer {
                try await Self.waitUntil("the session didn't move to its other tab") { harness.model.view.shown == "t2" }
                await harness.transport.serve(t2Ended)
                try await Self.waitUntil("the ended tab stayed") { harness.model.view.shown == nil }
                try await Task.sleep(for: .milliseconds(100))
                XCTAssertNil(harness.log.states.last?.disconnectedReason, "an end was said before the close's answer")
                await harness.transport.serve(CoreTest.reply(kill.id, "{}"))
            } else {
                await harness.transport.serve(CoreTest.reply(kill.id, "{}"))
                try await Self.waitUntil("the session didn't move to its other tab") { harness.model.view.shown == "t2" }
                try await Task.sleep(for: .milliseconds(100))
                await harness.transport.serve(t2Ended)
            }
            try await Self.waitUntil("the session didn't say it ended") { harness.log.states.last?.disconnectedReason?.kind == .sessionEnded }
            XCTAssertEqual(harness.log.closed, 0, "an end after a tab's close was taken for the person's")
            await harness.model.stop()
        }
    }

    /// A pane's question names the pane as its tile names it.
    func testAPanesCloseQuestionNamesThePaneAsItsTileDoes() async throws {
        let split = Self.layout.replacingOccurrences(
            of: #"{"id":"p1","type":"block","content":{"terminal":"t1"}}"#,
            with: #"{"id":"p1","type":"block","content":{"terminal":"t1"}},{"id":"p3","type":"block","content":{"terminal":"t3"}}"#
        )
        let t3 = HerdrCoreTerminalsTests.record("t3", pid: 13)
            .replacingOccurrences(of: #""cwd":"/""#, with: #""cwd":"/home/lab/api""#)
        let harness = try await makeHarness(extra: [t3], layout: split)
        _ = try await shownTerminal(harness, "t1", channel: 4)
        let read = try await Self.call(harness.transport, "doc.get", index: 1)
        await harness.transport.serve(CoreTest.reply(read.id, #"{"value":\#(split),"version":1}"#))
        let adapter = harness.model.terminalScreenAdapter
        let tab = try XCTUnwrap(adapter.selectedPaneSheetPresentationProjection()).topLevelID
        let panes = adapter.paneSelectionSheetRenderProjection(topLevelID: tab).panes
        XCTAssertEqual(panes.map(\.title), ["/", "api"])

        XCTAssertEqual(adapter.closePane(panes[1].id), .queued)
        XCTAssertEqual(adapter.askedCloseConfirmation, GhosttyCloseConfirmation(
            title: "Close “api”?", message: "The program in it will end.", action: "Close"
        ))
    }

    // MARK: - Earlier output

    /// Each load adds the older rows above the terminal on screen, from an observer's attach on the same connection
    /// that leaves once its picture is in: the rows on screen stay where they are, the program's grid stays, and once
    /// core held fewer rows than a load asked for, nothing more is offered.
    func testEachLoadAddsOlderRowsAboveTheTerminalOnScreenWithItsRowsWhereTheyWere() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        let first = try await Self.call(harness.transport, "terminal.attach")
        let managed = try XCTUnwrap(shown.managedSurface)
        try await Self.waitUntil("no load was offered") { managed.earlierOutput == .offered }
        let terminal = try XCTUnwrap(harness.model.surface?.terminal)
        managed.scrollToPosition(row: 100, cellOffset: 0)
        let reading = try Self.viewportText(terminal, managed)

        let loads = [(5_000, Self.rows(1_001...6_000), 2_000), (10_000, Self.rows(1...6_000), 1_000)]
        var offset: UInt64 = 100
        for (index, (history, picture, added)) in loads.enumerated() {
            managed.loadEarlierOutput()
            XCTAssertEqual(managed.earlierOutput, .loading)
            let load = try await Self.call(harness.transport, "terminal.attach", index: index + 1)
            XCTAssertEqual(load.params["history"] as? Int, history)
            XCTAssertEqual(load.params["observe"] as? Bool, true)
            XCTAssertNil(load.params["resize_notifications"])
            XCTAssertEqual(load.params["cols"] as? Int, first.params["cols"] as? Int)
            let channel = UInt32(9 + index)
            await Self.answer(load, on: harness.transport, channel: channel, picture)
            try await Self.waitUntil("load \(index) didn't land") { managed.earlierOutput != .loading }
            offset += UInt64(added)
            XCTAssertEqual(managed.scrollState.offset, offset, "load \(index)")
            XCTAssertEqual(try Self.viewportText(terminal, managed), reading, "load \(index) moved the rows on screen")
            let written = try await CoreTest.waitForWritten(harness.transport) { $0.contains(.close(channel)) }
            XCTAssertEqual(written.filter { $0.channel == channel && $0.kind != .credit && $0.kind != .close }, [])
        }
        XCTAssertTrue(harness.model.surface?.renderer === shown, "a load replaced the terminal on screen")
        XCTAssertEqual(try XCTUnwrap(terminal.readRows()).text.prefix(5), Array("row 1".utf8)[...])
        XCTAssertNil(managed.earlierOutput, "offered once core held all it had")
        let sizes = try await Self.sizes(harness.transport)
        XCTAssertEqual(sizes, [], "a load resized core")
    }

    /// A person's scroll nearer the top than the lead starts a load once; the rows landing mid-scroll move the scroll
    /// with them, so the same rows stay on screen and the scroll goes on.
    func testAScrollNearTheTopStartsALoadAndItsRowsLandUnderTheMovingScroll() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        try await hostViewport(harness)
        let managed = try XCTUnwrap(shown.managedSurface)
        try await Self.waitUntil("no load was offered") { managed.earlierOutput == .offered }
        let terminal = try XCTUnwrap(harness.model.surface?.terminal)
        let (container, scrollView) = try Self.scroll(of: managed)
        let cell = CGFloat(managed.controlSurface.currentSize().cell_height_px) / scrollView.traitCollection.displayScale

        container.scrollViewWillBeginDragging(scrollView)
        scrollView.contentOffset.y = CGFloat(GhosttyEarlierOutput.lead + 10) * cell
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(managed.earlierOutput, .offered, "a load before the lead")
        scrollView.contentOffset.y = CGFloat(GhosttyEarlierOutput.lead - 10) * cell
        XCTAssertEqual(managed.earlierOutput, .loading)
        scrollView.contentOffset.y -= 20 * cell
        let load = try await Self.call(harness.transport, "terminal.attach", index: 1)
        try await Task.sleep(for: .milliseconds(50))
        let before = scrollView.contentOffset.y
        let reading = try Self.viewportText(terminal, managed)
        await Self.answer(load, on: harness.transport, channel: 9, Self.rows(1_001...6_000))
        try await Self.waitUntil("the load didn't land") { managed.earlierOutput != .loading }

        XCTAssertEqual(scrollView.contentOffset.y, before + 2_000 * cell, accuracy: 0.01)
        XCTAssertEqual(try Self.viewportText(terminal, managed), reading)
        scrollView.contentOffset.y -= 5 * cell
        container.scrollViewDidEndDragging(scrollView, willDecelerate: false)
        XCTAssertEqual(Double(managed.scrollState.offset), Double(scrollView.contentOffset.y / cell), accuracy: 1)
        XCTAssertEqual(try Self.viewportText(terminal, managed).first, "row \(1_001 + Int(managed.scrollState.offset))")
        let attaches = try await Self.calls(harness.transport, "terminal.attach")
        XCTAssertEqual(attaches.count, 2, "one load per approach")
    }

    /// A load that can't be done, here a picture without the terminal's history, leaves the history as it was and
    /// shows the circle; a tap tries again. A full-screen program takes the offer away, whichever way a load is asked
    /// for, and gives it back as it leaves.
    func testALoadThatCantBeDoneShowsTheCircleAndATapTriesAgain() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        let managed = try XCTUnwrap(shown.managedSurface)
        try await Self.waitUntil("no load was offered") { managed.earlierOutput == .offered }
        let adapter = harness.model.terminalScreenAdapter
        let total = managed.scrollState.total

        let action = try XCTUnwrap(adapter.loadFocusedPaneEarlierOutput, "no action while a load was offered")
        action()
        XCTAssertNil(adapter.loadFocusedPaneEarlierOutput, "an action while a load was on its way")
        let load = try await Self.call(harness.transport, "terminal.attach", index: 1)
        await Self.answer(load, on: harness.transport, channel: 9, "$ ")
        try await Self.waitUntil("the load didn't fail") { managed.earlierOutput == .failed }
        XCTAssertEqual(managed.scrollState.total, total)
        XCTAssertNil(Self.failureNotice(harness))
        XCTAssertNotNil(adapter.loadFocusedPaneEarlierOutput)

        await harness.transport.serve(CoreTest.frame(4, "\u{1b}[?1049h"))
        try await Self.waitUntil("a full-screen program left the offer") { managed.earlierOutput == nil }
        XCTAssertNil(adapter.loadFocusedPaneEarlierOutput)
        managed.loadEarlierOutput()
        await harness.transport.serve(CoreTest.frame(4, "\u{1b}[?1049l"))
        try await Self.waitUntil("the offer didn't come back") { managed.earlierOutput == .failed }
        let attaches = try await Self.calls(harness.transport, "terminal.attach")
        XCTAssertEqual(attaches.count, 2, "a load under a program")

        managed.loadEarlierOutput()
        let again = try await Self.call(harness.transport, "terminal.attach", index: 2)
        await Self.answer(again, on: harness.transport, channel: 10, Self.rows(1_001...6_000))
        try await Self.waitUntil("the retry didn't land") { managed.earlierOutput == .offered }
        XCTAssertEqual(managed.scrollState.total, total + 2_000)
    }

    /// After a load failed, a finger pulling the screen past the top tries again, as a tap on the circle does, once a
    /// pull: a retry that fails during the same pull waits for the next one. A scroll to the top edge that doesn't pull
    /// past it, a pull while a notice covers the top, or a fling coasting past it starts nothing.
    func testAPullPastTheTopTriesAFailedLoadAgainOnceAPull() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        try await hostViewport(harness)
        let managed = try XCTUnwrap(shown.managedSurface)
        try await Self.waitUntil("no load was offered") { managed.earlierOutput == .offered }
        let (container, scrollView) = try Self.scroll(of: managed)
        func fail(_ index: Int, channel: UInt32) async throws {
            let load = try await Self.call(harness.transport, "terminal.attach", index: index)
            await Self.answer(load, on: harness.transport, channel: channel, "$ ")
            try await Self.waitUntil("load \(index) didn't fail") { managed.earlierOutput == .failed }
        }
        managed.loadEarlierOutput()
        try await fail(1, channel: 9)

        container.scrollViewWillBeginDragging(scrollView)
        scrollView.contentOffset.y = 100
        scrollView.contentOffset.y = 0
        XCTAssertEqual(managed.earlierOutput, .failed, "a load at the top edge")
        container.hidesEarlierOutput = true
        scrollView.contentOffset.y = -30
        XCTAssertEqual(managed.earlierOutput, .failed, "a load under the screen's notice")
        container.hidesEarlierOutput = false
        scrollView.contentOffset.y = -1
        XCTAssertEqual(managed.earlierOutput, .loading)
        try await fail(2, channel: 10)
        scrollView.contentOffset.y = 100
        scrollView.contentOffset.y = -30
        XCTAssertEqual(managed.earlierOutput, .failed, "a second load in one pull")
        container.scrollViewDidEndDragging(scrollView, willDecelerate: true)
        scrollView.contentOffset.y = -40
        XCTAssertEqual(managed.earlierOutput, .failed, "a load from a fling")
        container.scrollViewDidEndDecelerating(scrollView)

        container.scrollViewWillBeginDragging(scrollView)
        scrollView.contentOffset.y = -10
        XCTAssertEqual(managed.earlierOutput, .loading, "the next pull didn't try again")
        let load = try await Self.call(harness.transport, "terminal.attach", index: 3)
        await Self.answer(load, on: harness.transport, channel: 11, Self.rows(1_001...6_000))
        // Its rows wait for the pull to end (`testRowsComingWhileAScrollHoldsTheViewPastItsTopEdgeWaitForItToComeBack`).
        container.scrollViewDidEndDragging(scrollView, willDecelerate: false)
        try await Self.waitUntil("the retry didn't land") { managed.earlierOutput == .offered }
        let attaches = try await Self.calls(harness.transport, "terminal.attach")
        XCTAssertEqual(attaches.count, 4, "one load a pull")
    }

    /// Rows that come while a person's scroll holds the view past its top edge, a finger stretching it or the spring
    /// taking it back, wait: the spring's last step puts the view on the edge, and the rows land once the scroll has
    /// stopped; during a drag, they land as the finger brings the view back inside the edge.
    func testRowsComingWhileAScrollHoldsTheViewPastItsTopEdgeWaitForItToComeBack() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        try await hostViewport(harness)
        let managed = try XCTUnwrap(shown.managedSurface)
        try await Self.waitUntil("no load was offered") { managed.earlierOutput == .offered }
        let (container, scrollView) = try Self.scroll(of: managed)
        let total = managed.scrollState.total
        func pull(_ index: Int, channel: UInt32, _ picture: String) async throws {
            managed.loadEarlierOutput()
            container.scrollViewWillBeginDragging(scrollView)
            scrollView.contentOffset.y = -30
            let load = try await Self.call(harness.transport, "terminal.attach", index: index)
            await Self.answer(load, on: harness.transport, channel: channel, picture)
            // The fetch closes its channel once it holds the picture; the rows are found soon after.
            _ = try await CoreTest.waitForWritten(harness.transport) { $0.contains(.close(channel)) }
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertTrue(managed.holdsRowsAbove)
            XCTAssertEqual(managed.earlierOutput, .loading, "rows landed under the stretch")
        }

        try await pull(1, channel: 9, Self.rows(1_001...6_000))
        container.scrollViewDidEndDragging(scrollView, willDecelerate: true)
        scrollView.contentOffset.y = 0
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(managed.earlierOutput, .loading, "rows landed under the spring")
        XCTAssertEqual(managed.scrollState.total, total)
        container.scrollViewDidEndDecelerating(scrollView)
        try await Self.waitUntil("the rows didn't land at rest") { managed.scrollState.total == total + 2_000 }

        try await pull(2, channel: 10, Self.rows(1...6_000))
        XCTAssertEqual(managed.scrollState.total, total + 2_000)
        scrollView.contentOffset.y = 1
        try await Self.waitUntil("the rows didn't land inside the edge") { managed.scrollState.total == total + 3_000 }
        container.scrollViewDidEndDragging(scrollView, willDecelerate: false)
    }

    /// Rows that waited on a pull land as the finger lifts at the top edge without a fling, in the turn UIKit tells the
    /// drag ended, still reporting the touch: the screen keeps the same rows, through the first step after that takes
    /// the screen's place from the terminal, before the screen's next frame.
    func testRowsLandingAsAPullEndsWithoutAFlingKeepTheRowsOnScreen() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        try await hostViewport(harness)
        let managed = try XCTUnwrap(shown.managedSurface)
        try await Self.waitUntil("no load was offered") { managed.earlierOutput == .offered }
        let (container, scrollView) = try Self.scroll(of: managed)
        let total = managed.scrollState.total
        managed.loadEarlierOutput()
        container.scrollViewWillBeginDragging(scrollView)
        scrollView.contentOffset.y = 0
        let load = try await Self.call(harness.transport, "terminal.attach", index: 1)
        await Self.answer(load, on: harness.transport, channel: 9, Self.rows(1_001...6_000))
        _ = try await CoreTest.waitForWritten(harness.transport) { $0.contains(.close(9)) }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(managed.earlierOutput, .loading, "rows landed under the finger")
        let height = scrollView.contentSize.height

        let plain: AnyClass = try XCTUnwrap(object_getClass(scrollView))
        XCTAssertTrue(plain == UIScrollView.self, "the scroll view isn't a plain one to stand in for")
        object_setClass(scrollView, TouchReportingScrollView.self)
        container.scrollViewDidEndDragging(scrollView, willDecelerate: false)
        object_setClass(scrollView, plain)
        XCTAssertEqual(managed.scrollState.total, total + 2_000, "the rows didn't land as the finger lifted")
        let grown = scrollView.contentSize.height - height
        XCTAssertGreaterThan(grown, 0)

        container.setNeedsLayout()
        container.layoutIfNeeded()
        XCTAssertEqual(scrollView.contentOffset.y, grown, accuracy: 1, "the text jumped")
    }

    /// Rows that come while a finger still stretches the screen past the top, after a stop ended its scroll and with it
    /// the hold, land at once: the screen showed the oldest row at its top, and goes on from the edge with that row
    /// there, not with the stretch's part of the rows added above it.
    func testRowsLandingUnderAStretchAStopLeftGoOnFromTheEdge() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        try await hostViewport(harness)
        let managed = try XCTUnwrap(shown.managedSurface)
        try await Self.waitUntil("no load was offered") { managed.earlierOutput == .offered }
        let (container, scrollView) = try Self.scroll(of: managed)
        let total = managed.scrollState.total
        managed.loadEarlierOutput()
        container.scrollViewWillBeginDragging(scrollView)
        scrollView.contentOffset.y = -30
        try await Self.waitUntil("the terminal didn't follow the scroll") { managed.scrollState.offset == 0 }
        let height = scrollView.contentSize.height

        let plain: AnyClass = try XCTUnwrap(object_getClass(scrollView))
        XCTAssertTrue(plain == UIScrollView.self, "the scroll view isn't a plain one to stand in for")
        object_setClass(scrollView, TouchReportingScrollView.self)
        defer { object_setClass(scrollView, plain) }
        managed.stopScrolling()
        XCTAssertFalse(managed.holdsRowsAbove)
        XCTAssertEqual(scrollView.contentOffset.y, -30, "the stop let go of the stretch")
        let load = try await Self.call(harness.transport, "terminal.attach", index: 1)
        await Self.answer(load, on: harness.transport, channel: 9, Self.rows(1_001...6_000))
        try await Self.waitUntil("the rows didn't land") { managed.scrollState.total == total + 2_000 }
        let grown = scrollView.contentSize.height - height
        XCTAssertGreaterThan(grown, 0)
        XCTAssertEqual(scrollView.contentOffset.y, grown, accuracy: 1, "the text moved by the stretch")
        XCTAssertEqual(managed.scrollState.offset, 2_000)
    }

    /// The top of the terminal shows a load on its way, or one that failed, only while its oldest row is on screen: not
    /// while a scroll further down starts the load, nor below the top, nor once the rows have landed.
    func testTheTopShowsALoadOnlyWhileTheOldestRowIsOnScreen() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        var changes: [GhosttyEarlierOutput?] = []
        try await hostViewport(harness, onEarlierOutputChange: { changes.append($0) })
        let managed = try XCTUnwrap(shown.managedSurface)
        try await Self.waitUntil("no load was offered") { managed.earlierOutput == .offered }
        let (container, scrollView) = try Self.scroll(of: managed)
        let cell = CGFloat(managed.controlSurface.currentSize().cell_height_px) / scrollView.traitCollection.displayScale
        func scroll(to offset: CGFloat, row: UInt64) async throws {
            scrollView.contentOffset.y = offset
            try await Self.waitUntil("the terminal didn't follow the scroll") { managed.scrollState.offset == row }
        }

        container.scrollViewWillBeginDragging(scrollView)
        try await scroll(to: CGFloat(GhosttyEarlierOutput.lead - 10) * cell, row: GhosttyEarlierOutput.lead - 10)
        XCTAssertEqual(managed.earlierOutput, .loading)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(changes, [], "the top showed a load started further down")
        try await scroll(to: cell / 2, row: 0)
        try await Self.waitUntil("the top didn't show the load") { changes == [.loading] }
        let load = try await Self.call(harness.transport, "terminal.attach", index: 1)
        await Self.answer(load, on: harness.transport, channel: 9, "$ ")
        try await Self.waitUntil("the top didn't show the failure") { changes == [.loading, .failed] }
        try await scroll(to: 5 * cell, row: 5)
        try await Self.waitUntil("the top showed the failure below the top") { changes == [.loading, .failed, nil] }
        try await scroll(to: 0, row: 0)
        try await Self.waitUntil("the top didn't show the failure again") { changes == [.loading, .failed, nil, .failed] }

        scrollView.contentOffset.y = -10
        XCTAssertEqual(managed.earlierOutput, .loading, "the pull didn't try again")
        try await Self.waitUntil("the top didn't show the retry") { changes.last == .loading }
        let retry = try await Self.call(harness.transport, "terminal.attach", index: 2)
        await Self.answer(retry, on: harness.transport, channel: 10, Self.rows(1_001...6_000))
        _ = try await CoreTest.waitForWritten(harness.transport) { $0.contains(.close(10)) }
        container.scrollViewDidEndDragging(scrollView, willDecelerate: false)
        try await Self.waitUntil("the rows didn't land") { managed.scrollState.offset == 2_000 }
        try await Self.waitUntil("the top still showed the load") {
            changes == [.loading, .failed, nil, .failed, .loading, nil]
        }
    }

    /// On a core whose pictures begin with CAN, a fetch whose stream doesn't, or whose picture core cut short, ends at
    /// the circle at once; a grid core gives the terminal during a load drops it without one.
    func testAFetchWithoutItsPictureFailsAtOnceAndANewGridDropsALoadQuietly() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4, picture: "\u{18}" + Self.rows(3_001...6_000))
        let managed = try XCTUnwrap(shown.managedSurface)
        try await Self.waitUntil("no load was offered") { managed.earlierOutput == .offered }

        managed.loadEarlierOutput()
        let load = try await Self.call(harness.transport, "terminal.attach", index: 1)
        let attached = #"{"automatic_input":true,"channel":9,"resize_notifications":false,"terminal":{"address":"t1","cols":\#(load.params["cols"] as? Int ?? 0),"rows":\#(load.params["rows"] as? Int ?? 0)}}"#
        await harness.transport.serve(CoreTest.reply(load.id, attached) + CoreTest.frame(9, "program output"))
        try await Self.waitUntil("a stream without its picture didn't fail") { managed.earlierOutput == .failed }
        _ = try await CoreTest.waitForWritten(harness.transport) { $0.contains(.close(9)) }

        managed.loadEarlierOutput()
        let cut = try await Self.call(harness.transport, "terminal.attach", index: 2)
        await Self.answer(cut, on: harness.transport, channel: 10, "\u{18}\u{1b}[!prow 1\r\n\u{18}\u{1b}[!p$ ")
        try await Self.waitUntil("a cut picture didn't fail") { managed.earlierOutput == .failed }

        managed.loadEarlierOutput()
        _ = try await Self.call(harness.transport, "terminal.attach", index: 3)
        await harness.transport.serve(CoreTest.frame(3, Self.sized(6, columns: 132, rows: 40)))
        try await Self.waitUntil("a new grid didn't drop the load") { managed.earlierOutput != .loading }
        XCTAssertEqual(managed.earlierOutput, .failed, "the circle from before stays, and no other")
    }

    /// A load goes on as the screen goes to another terminal and keeps the one it left: its rows are added to that
    /// terminal off screen, or under its picture while that still shows, and going back shows them above the rows left on
    /// screen, which stay where they were to the part of a row, with nothing attached again.
    func testALoadGoesOnAfterASwitchAndItsRowsAreThereOnReturn() async throws {
        for landsUnderTheLastPicture in [false, true] {
            let harness = try await makeHarness()
            let renderer = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
            let managed = try XCTUnwrap(renderer.managedSurface)
            try await Self.waitUntil("no load was offered") { managed.earlierOutput == .offered }
            let terminal = try XCTUnwrap(harness.model.surface?.terminal)
            managed.scrollToPosition(row: 100, cellOffset: 0.5)
            let reading = try Self.viewportText(terminal, managed)
            let total = try XCTUnwrap(terminal.readRows()).total
            managed.loadEarlierOutput()
            let load = try await Self.call(harness.transport, "terminal.attach", index: 1)

            harness.model.show("t2", by: .sheet)
            let second = try await Self.call(harness.transport, "terminal.attach", index: 2)
            XCTAssertEqual(second.params["terminal"] as? String, "t2")
            if landsUnderTheLastPicture {
                await Self.answer(load, on: harness.transport, channel: 9, Self.rows(1_001...6_000))
                try await Self.waitUntil("the rows weren't added") { terminal.readRows()?.total == total + 2_000 }
                XCTAssertTrue(harness.model.surface?.terminal === terminal, "t1's picture went before t2 drew")
            }
            await Self.answer(second, on: harness.transport, channel: 10, "$ two", address: "t2")
            try await Self.waitUntil("t2 didn't come on screen") { harness.model.surface?.address == "t2" }
            if !landsUnderTheLastPicture {
                await Self.answer(load, on: harness.transport, channel: 9, Self.rows(1_001...6_000))
                try await Self.waitUntil("the rows weren't added off screen") { terminal.readRows()?.total == total + 2_000 }
            }

            harness.model.show("t1", by: .sheet)
            try await Self.waitUntil("t1 didn't come back") {
                harness.model.surface?.terminal === terminal && harness.model.surface?.renderer !== renderer
            }
            let back = try XCTUnwrap(harness.model.surface?.renderer.managedSurface)
            XCTAssertEqual(back.scrollState.offset, 2_100, "lands under the last picture: \(landsUnderTheLastPicture)")
            XCTAssertEqual(back.scrollState.cellOffset, 0.5, accuracy: 0.01)
            XCTAssertEqual(try Self.viewportText(terminal, back), reading)
            XCTAssertEqual(back.earlierOutput, .offered)
            let attaches = try await Self.calls(harness.transport, "terminal.attach")
            XCTAssertEqual(attaches.count, 3, "going back loaded or attached again")
            await harness.model.stop()
        }
    }

    /// A grid of another width drops a load on its way, whose rows were drawn at the old one, and the load starts again
    /// by itself at the new width while the reader is still near the top, once; further down, the next load waits for
    /// a scroll, as any does. A grid of other rows alone keeps a load: its rows land, the rows on screen where they were.
    func testANewWidthStartsALoadAgainAndNewRowsAloneKeepIt() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        let managed = try XCTUnwrap(shown.managedSurface)
        try await Self.waitUntil("no load was offered") { managed.earlierOutput == .offered }
        let terminal = try XCTUnwrap(harness.model.surface?.terminal)
        let first = try await Self.call(harness.transport, "terminal.attach")
        let columns = try XCTUnwrap(first.params["cols"] as? Int), rows = try XCTUnwrap(first.params["rows"] as? Int)
        managed.scrollToPosition(row: 100, cellOffset: 0)
        let top = try XCTUnwrap(Self.viewportText(terminal, managed).first)

        managed.loadEarlierOutput()
        _ = try await Self.call(harness.transport, "terminal.attach", index: 1)
        await harness.transport.serve(CoreTest.frame(3, Self.sized(6, columns: UInt16(columns + 10), rows: UInt16(rows))))
        let again = try await Self.call(harness.transport, "terminal.attach", index: 2)
        XCTAssertEqual(again.params["cols"] as? Int, columns + 10)
        XCTAssertEqual(again.params["observe"] as? Bool, true)
        await Self.answer(again, on: harness.transport, channel: 10, Self.rows(1_001...6_000))
        try await Self.waitUntil("the load at the new width didn't land") { managed.earlierOutput == .offered }
        XCTAssertEqual(managed.scrollState.offset, 2_100)
        XCTAssertEqual(try Self.viewportText(terminal, managed).first, top)

        managed.loadEarlierOutput()
        _ = try await Self.call(harness.transport, "terminal.attach", index: 3)
        await harness.transport.serve(CoreTest.frame(3, Self.sized(7, columns: UInt16(columns), rows: UInt16(rows))))
        try await Self.waitUntil("a new width far from the top didn't drop the load") { managed.earlierOutput == .offered }
        try await Task.sleep(for: .milliseconds(200))
        var attaches = try await Self.calls(harness.transport, "terminal.attach")
        XCTAssertEqual(attaches.count, 4, "a load started by itself far from the top")

        let total = try XCTUnwrap(terminal.readRows()).total
        managed.loadEarlierOutput()
        let load = try await Self.call(harness.transport, "terminal.attach", index: 4)
        await harness.transport.serve(CoreTest.frame(3, Self.sized(8, columns: UInt16(columns), rows: UInt16(rows + 6))))
        try await Self.waitUntil("core's new rows didn't come") { harness.model.grid?.rows == UInt16(rows + 6) }
        XCTAssertEqual(managed.earlierOutput, .loading, "new rows alone dropped the load")
        await Self.answer(load, on: harness.transport, channel: 11, Self.rows(1...6_000))
        try await Self.waitUntil("the load didn't land") { managed.earlierOutput != .loading }
        XCTAssertEqual(terminal.readRows()?.total, total + 1_000)
        XCTAssertEqual(try Self.viewportText(terminal, managed).first, top)
        attaches = try await Self.calls(harness.transport, "terminal.attach")
        XCTAssertEqual(attaches.count, 5)
    }

    /// Rows that come while a program shows its alternate screen aren't added, and the load starts again by itself as the
    /// program hands the screen back while the reader is still near the top, once: one that fails then shows the circle,
    /// which starts nothing more by itself.
    func testALoadRefusedUnderAFullScreenProgramStartsAgainAsTheProgramLeaves() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        let managed = try XCTUnwrap(shown.managedSurface)
        try await Self.waitUntil("no load was offered") { managed.earlierOutput == .offered }
        let terminal = try XCTUnwrap(harness.model.surface?.terminal)
        managed.scrollToPosition(row: 100, cellOffset: 0)
        let total = try XCTUnwrap(terminal.readRows()).total

        managed.loadEarlierOutput()
        let load = try await Self.call(harness.transport, "terminal.attach", index: 1)
        await harness.transport.serve(CoreTest.frame(4, "\u{1b}[?1049h"))
        try await Self.waitUntil("a full-screen program left the offer") { managed.earlierOutput == nil }
        await Self.answer(load, on: harness.transport, channel: 9, Self.rows(1_001...6_000))
        _ = try await CoreTest.waitForWritten(harness.transport) { $0.contains(.close(9)) }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(terminal.readRows()?.total, total, "rows were added under the program")

        await harness.transport.serve(CoreTest.frame(4, "\u{1b}[?1049l"))
        let again = try await Self.call(harness.transport, "terminal.attach", index: 2)
        XCTAssertEqual(again.params["observe"] as? Bool, true)
        await Self.answer(again, on: harness.transport, channel: 10, "$ ")
        try await Self.waitUntil("the load didn't fail") { managed.earlierOutput == .failed }
        await harness.transport.serve(CoreTest.frame(4, "output\r\n"))
        try await Task.sleep(for: .milliseconds(200))
        let attaches = try await Self.calls(harness.transport, "terminal.attach")
        XCTAssertEqual(attaches.count, 3, "a failed load started again by itself")
        XCTAssertEqual(managed.scrollState.offset, 100)
    }

    /// A try from the circle that a new width undoes tries once more by itself while the reader is near the top: the
    /// person asked for it. One that fails then shows the circle again, which starts nothing more by itself.
    func testATryFromTheCircleThatANewWidthUndoesTriesOnceMore() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        let managed = try XCTUnwrap(shown.managedSurface)
        try await Self.waitUntil("no load was offered") { managed.earlierOutput == .offered }
        let first = try await Self.call(harness.transport, "terminal.attach")
        let columns = try XCTUnwrap(first.params["cols"] as? Int), rows = try XCTUnwrap(first.params["rows"] as? Int)
        managed.scrollToPosition(row: 100, cellOffset: 0)
        managed.loadEarlierOutput()
        let failing = try await Self.call(harness.transport, "terminal.attach", index: 1)
        await Self.answer(failing, on: harness.transport, channel: 9, "$ ")
        try await Self.waitUntil("the load didn't fail") { managed.earlierOutput == .failed }

        managed.loadEarlierOutput()
        _ = try await Self.call(harness.transport, "terminal.attach", index: 2)
        await harness.transport.serve(CoreTest.frame(3, Self.sized(6, columns: UInt16(columns + 10), rows: UInt16(rows))))
        let again = try await Self.call(harness.transport, "terminal.attach", index: 3)
        XCTAssertEqual(again.params["cols"] as? Int, columns + 10)
        await Self.answer(again, on: harness.transport, channel: 10, "$ ")
        try await Self.waitUntil("the try didn't fail") { managed.earlierOutput == .failed }
        await harness.transport.serve(CoreTest.frame(4, "output\r\n"))
        try await Task.sleep(for: .milliseconds(200))
        let attaches = try await Self.calls(harness.transport, "terminal.attach")
        XCTAssertEqual(attaches.count, 4, "a failed try started again by itself")
    }

    /// One request starts again by itself once: the start again that a second new width undoes too, as two turns of the
    /// phone during a slow load, waits for the reader's scroll, offered as before, since nothing failed.
    func testALoadUndoneTwiceStartsAgainByItselfOnce() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        let managed = try XCTUnwrap(shown.managedSurface)
        try await Self.waitUntil("no load was offered") { managed.earlierOutput == .offered }
        let first = try await Self.call(harness.transport, "terminal.attach")
        let columns = try XCTUnwrap(first.params["cols"] as? Int), rows = try XCTUnwrap(first.params["rows"] as? Int)
        managed.scrollToPosition(row: 100, cellOffset: 0)

        managed.loadEarlierOutput()
        _ = try await Self.call(harness.transport, "terminal.attach", index: 1)
        await harness.transport.serve(CoreTest.frame(3, Self.sized(6, columns: UInt16(columns + 10), rows: UInt16(rows))))
        let again = try await Self.call(harness.transport, "terminal.attach", index: 2)
        XCTAssertEqual(again.params["cols"] as? Int, columns + 10)
        await harness.transport.serve(CoreTest.frame(3, Self.sized(7, columns: UInt16(columns), rows: UInt16(rows))))
        try await Self.waitUntil("core's second width didn't come") { harness.model.grid?.columns == UInt16(columns) }
        try await Task.sleep(for: .milliseconds(300))
        var attaches = try await Self.calls(harness.transport, "terminal.attach")
        XCTAssertEqual(attaches.count, 3, "a start again that a new width undid started again by itself")
        XCTAssertEqual(managed.earlierOutput, .offered)

        // The reader's next request has its own start again.
        managed.loadEarlierOutput()
        _ = try await Self.call(harness.transport, "terminal.attach", index: 3)
        await harness.transport.serve(CoreTest.frame(3, Self.sized(8, columns: UInt16(columns + 10), rows: UInt16(rows))))
        _ = try await Self.call(harness.transport, "terminal.attach", index: 4)
        attaches = try await Self.calls(harness.transport, "terminal.attach")
        XCTAssertEqual(attaches.count, 5)
    }

    /// Each terminal's load is its own: one asked for on another terminal while the first's is still on its way lands
    /// in that terminal, and the first's, answered after, in the first, kept off screen.
    func testTwoTerminalsLoadsOnTheirWayAtOnceLandEachInItsOwn() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        let managed = try XCTUnwrap(shown.managedSurface)
        try await Self.waitUntil("no load was offered") { managed.earlierOutput == .offered }
        let one = try XCTUnwrap(harness.model.surface?.terminal)
        let oneTotal = try XCTUnwrap(one.readRows()).total
        managed.loadEarlierOutput()
        let oneLoad = try await Self.call(harness.transport, "terminal.attach", index: 1)
        XCTAssertEqual(oneLoad.params["terminal"] as? String, "t1")

        harness.model.show("t2", by: .sheet)
        let second = try await Self.call(harness.transport, "terminal.attach", index: 2)
        await Self.answer(second, on: harness.transport, channel: 10, Self.rows(3_001...6_000), address: "t2")
        try await Self.waitUntil("t2 didn't come on screen offering a load") {
            harness.model.surface?.address == "t2" && harness.model.surface?.renderer.managedSurface?.earlierOutput == .offered
        }
        let two = try XCTUnwrap(harness.model.surface?.terminal)
        let twoTotal = try XCTUnwrap(two.readRows()).total
        try XCTUnwrap(harness.model.surface?.renderer.managedSurface).loadEarlierOutput()
        let twoLoad = try await Self.call(harness.transport, "terminal.attach", index: 3)
        XCTAssertEqual(twoLoad.params["terminal"] as? String, "t2")
        XCTAssertEqual(one.readRows()?.total, oneTotal)

        await Self.answer(twoLoad, on: harness.transport, channel: 11, Self.rows(1_001...6_000), address: "t2")
        try await Self.waitUntil("t2's load didn't land") { two.readRows()?.total == twoTotal + 2_000 }
        XCTAssertEqual(one.readRows()?.total, oneTotal, "t2's rows went to t1")
        await Self.answer(oneLoad, on: harness.transport, channel: 12, Self.rows(1_001...6_000))
        try await Self.waitUntil("t1's load didn't land") { one.readRows()?.total == oneTotal + 2_000 }
        XCTAssertEqual(two.readRows()?.total, twoTotal + 2_000)
        let attaches = try await Self.calls(harness.transport, "terminal.attach")
        XCTAssertEqual(attaches.count, 4)
    }

    /// Rows that wait for a pull past the top edge land as the screen goes to another terminal, under the picture left,
    /// so the terminal kept offers loads again on return instead of waiting on a pull that will never end.
    func testRowsWaitingOnAPullLandAsTheScreenGoesElsewhere() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        try await hostViewport(harness)
        let managed = try XCTUnwrap(shown.managedSurface)
        try await Self.waitUntil("no load was offered") { managed.earlierOutput == .offered }
        let terminal = try XCTUnwrap(harness.model.surface?.terminal)
        let (container, scrollView) = try Self.scroll(of: managed)
        let total = try XCTUnwrap(terminal.readRows()).total
        managed.loadEarlierOutput()
        container.scrollViewWillBeginDragging(scrollView)
        scrollView.contentOffset.y = -30
        let load = try await Self.call(harness.transport, "terminal.attach", index: 1)
        await Self.answer(load, on: harness.transport, channel: 9, Self.rows(1_001...6_000))
        _ = try await CoreTest.waitForWritten(harness.transport) { $0.contains(.close(9)) }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(managed.holdsRowsAbove)
        XCTAssertEqual(terminal.readRows()?.total, total, "rows landed under the stretch")

        harness.model.show("t2", by: .sheet)
        try await Self.waitUntil("the waiting rows didn't land") { terminal.readRows()?.total == total + 2_000 }
        let second = try await Self.call(harness.transport, "terminal.attach", index: 2)
        await Self.answer(second, on: harness.transport, channel: 10, "$ two", address: "t2")
        try await Self.waitUntil("t2 didn't come on screen") { harness.model.surface?.address == "t2" }
        harness.model.show("t1", by: .sheet)
        try await Self.waitUntil("t1 didn't come back offering loads") {
            harness.model.surface?.terminal === terminal && harness.model.surface?.renderer.managedSurface?.earlierOutput == .offered
        }
    }

    /// A grid of another width core gives a kept terminal drops its load, and the load starts again by itself once the
    /// terminal is back on screen with its reader near the top.
    func testANewWidthForAKeptTerminalStartsItsLoadAgainOnReturn() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        let managed = try XCTUnwrap(shown.managedSurface)
        try await Self.waitUntil("no load was offered") { managed.earlierOutput == .offered }
        let terminal = try XCTUnwrap(harness.model.surface?.terminal)
        let first = try await Self.call(harness.transport, "terminal.attach")
        let columns = try XCTUnwrap(first.params["cols"] as? Int), rows = try XCTUnwrap(first.params["rows"] as? Int)
        managed.scrollToPosition(row: 100, cellOffset: 0)
        managed.loadEarlierOutput()
        _ = try await Self.call(harness.transport, "terminal.attach", index: 1)
        harness.model.show("t2", by: .sheet)
        let second = try await Self.call(harness.transport, "terminal.attach", index: 2)
        await Self.answer(second, on: harness.transport, channel: 10, "$ two", address: "t2")
        try await Self.waitUntil("t2 didn't come on screen") { harness.model.surface?.address == "t2" }

        let top = try XCTUnwrap(terminal.readRows()).top
        await harness.transport.serve(CoreTest.frame(3, Self.sized(6, columns: UInt16(columns + 10), rows: UInt16(rows))))
        try await Self.waitUntil("the kept terminal didn't take the width") { terminal.readRows()?.top != top }
        try await Task.sleep(for: .milliseconds(200))
        var attaches = try await Self.calls(harness.transport, "terminal.attach")
        XCTAssertEqual(attaches.count, 3, "a load started off screen")

        harness.model.show("t1", by: .sheet)
        let again = try await Self.call(harness.transport, "terminal.attach", index: 3)
        XCTAssertEqual(again.params["cols"] as? Int, columns + 10)
        XCTAssertEqual(again.params["observe"] as? Bool, true)
        let total = try XCTUnwrap(terminal.readRows()).total
        await Self.answer(again, on: harness.transport, channel: 11, Self.rows(1_001...6_000))
        try await Self.waitUntil("the load didn't land") { terminal.readRows()?.total == total + 2_000 }
        attaches = try await Self.calls(harness.transport, "terminal.attach")
        XCTAssertEqual(attaches.count, 4)
    }

    /// A load whose terminal's oldest row went meanwhile, as output past the history's limit or a clear takes it, is
    /// offered again and waits for a scroll: starting again by itself, it could be dropped again at each row output takes.
    func testALoadWhoseOldestRowWentWaitsForAScroll() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        let managed = try XCTUnwrap(shown.managedSurface)
        try await Self.waitUntil("no load was offered") { managed.earlierOutput == .offered }
        managed.scrollToPosition(row: 100, cellOffset: 0)

        let terminal = try XCTUnwrap(harness.model.surface?.terminal)
        managed.loadEarlierOutput()
        let load = try await Self.call(harness.transport, "terminal.attach", index: 1)
        await harness.transport.serve(CoreTest.frame(4, "\u{1b}[3J" + Self.rows(7_001...10_000)))
        try await Self.waitUntil("the output didn't come") {
            terminal.readRows().map { String(decoding: $0.text, as: UTF8.self).contains("row 10000") } ?? false
        }
        let total = try XCTUnwrap(terminal.readRows()).total
        await Self.answer(load, on: harness.transport, channel: 9, Self.rows(1_001...6_000))
        try await Self.waitUntil("the load wasn't dropped") { managed.earlierOutput == .offered }
        XCTAssertEqual(terminal.readRows()?.total, total, "rows were added above a cleared history")
        managed.scrollToPosition(row: 100, cellOffset: 0)
        await harness.transport.serve(CoreTest.frame(4, "output\r\n"))
        try await Task.sleep(for: .milliseconds(200))
        let attaches = try await Self.calls(harness.transport, "terminal.attach")
        XCTAssertEqual(attaches.count, 2, "a dropped load started again by itself")
    }

    // MARK: - Harness

    /// Numbered rows, then a prompt, as core paints a terminal's history and screen.
    private static func rows(_ numbers: ClosedRange<Int>, _ word: String = "row") -> String {
        numbers.map { "\(word) \($0)" }.joined(separator: "\r\n") + "\r\n$ "
    }

    /// The rows `surface`'s screen shows of `terminal`, as text.
    private static func viewportText(_ terminal: HerdrRetainedTerminal, _ surface: GhosttyManagedSurface) throws -> [String] {
        let read = try XCTUnwrap(terminal.readRows())
        let lines = String(decoding: read.text, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
        let top = Int(surface.scrollState.offset)
        return lines[top..<min(lines.count, top + Int(surface.scrollState.len))].map(String.init)
    }

    /// What the screen says failed, while it says it.
    private static func failureNotice(_ harness: Harness) -> String? {
        if case .commandFailure(let message) = harness.model.terminalScreenAdapter.terminalScreenPresentationProjection.statusOverlay {
            return message
        }
        return nil
    }

    /// The terminal screen's viewport as the app draws it, in a window, over the terminal on screen; the closure draws
    /// it again for what the session shows now, as the app's view is on each change.
    @discardableResult
    private func hostViewport(
        _ harness: Harness,
        onLiveRowsOffer: @escaping (Bool) -> Void = { _ in },
        onEarlierOutputChange: @escaping (GhosttyEarlierOutput?) -> Void = { _ in }
    ) async throws -> () -> Void {
        let adapter = harness.model.terminalScreenAdapter
        let view = {
            GhosttyCompositeViewportView(
                surfaceLookup: adapter.terminalManagedSurfaceLookup,
                projection: adapter.terminalScreenPresentationProjection.viewport,
                slidesTallerGrid: adapter.slidesTallerGrid,
                onLiveRowsOffer: onLiveRowsOffer,
                onEarlierOutputChange: onEarlierOutputChange,
                terminalTheme: TerminalTheme.allCases[0],
                trackpadDriver: GhosttyKeyboardCursorTrackpadDriver(),
                onSurfaceTap: nil,
                onPreviewSelection: nil,
                onWindowSwipe: nil,
                sendKeyEventToSurface: { _, _ in false },
                isMouseCaptured: { _ in false },
                submitMouseButton: nil,
                submitMousePosition: nil,
                submitMouseScroll: nil,
                selectionSource: nil
            )
        }
        let host = UIHostingController(rootView: view())
        host.safeAreaRegions = []
        let window = UIWindow(frame: CGRect(origin: .zero, size: Self.screen))
        window.rootViewController = host
        window.isHidden = false
        windows.append(window)
        try await Task.sleep(for: .milliseconds(100))
        host.view.layoutIfNeeded()
        return {
            host.rootView = view()
            host.view.layoutIfNeeded()
        }
    }

    /// The scroll container showing `surface`, and its scroll view.
    private static func scroll(of surface: GhosttyManagedSurface) throws -> (GhosttyPaneScrollContainerView, UIScrollView) {
        var ancestor = surface.view.superview
        while let view = ancestor, !(view is GhosttyPaneScrollContainerView) { ancestor = view.superview }
        let container = try XCTUnwrap(ancestor as? GhosttyPaneScrollContainerView, "the area doesn't show the terminal")
        let scrollView = try XCTUnwrap(
            container.subviews.compactMap { $0 as? UIScrollView }.first { !($0 is GhosttyScrollPhysicsView) }
        )
        return (container, scrollView)
    }

    private static let screen = CGSize(width: 390, height: 600)

    /// Core's event that t1 is at another grid.
    private static func sized(_ seq: UInt64, columns: UInt16, rows: UInt16) -> String {
        CoreTest.event(seq, type: "size", terminal: "t1", data: #"{"cols":\#(columns),"rows":\#(rows)}"#)
    }

    /// The sizes written on the terminals' channels.
    private static func sizes(_ transport: FakeBridgeTransport) async throws -> [HerdrCoreFrame] {
        try await CoreTest.writtenFrames(transport).filter { $0.channel > 3 && $0.kind == .resize }
    }

    private struct Harness {
        let model: HerdrCoreScreenModel
        let links: HerdrCoreLinks
        let opener: FakeOpener
        let transport: FakeBridgeTransport
        let server: SavedServer.ID
        let log: StateLog
        /// Every session on the link, which hears each change of it.
        let box: ModelBox
        let pasteboard: FakePasteboard
    }

    @MainActor
    private final class ModelBox {
        var models: [HerdrCoreScreenModel] = []
    }

    /// The states a session reported to the root.
    @MainActor
    private final class StateLog {
        var states: [TerminalRuntimeState] = []
        /// What the session said a person looks at, each time it changed.
        var looks: [String?] = []
        /// How many times the session said the person closed it.
        var closed = 0
    }

    /// What the toolbar's Tabs and Panes do with the session's interaction.
    private static func navigation(_ adapter: HerdrCoreTerminalScreenAdapter) -> GhosttyKeyboardChromeNavigation {
        let interaction = adapter.terminalInteractionProjection
        return GhosttyKeyboardChromeNavigation(
            isEnabled: interaction.isNavigationAvailable,
            isHeldByPopup: false,
            windowCount: interaction.windowCount,
            paneCount: interaction.paneCount
        )
    }

    /// The session comes on screen, and core refuses the attach of t1 as a kept terminal waiting for its next program
    /// ("t1 is lost, waiting for its new shell", as core 0.1.22 answers it).
    private func refuseFirstAttachAsBetweenPrograms(_ harness: Harness) async throws {
        harness.model.prepareViewport(size: Self.screen, scale: 3)
        harness.model.setSelected(true)
        let attach = try await Self.call(harness.transport, "terminal.attach")
        XCTAssertEqual(attach.params["terminal"] as? String, "t1")
        let refusal = #"{"code":-32000,"data":{"hint":"retry after the restarted event","kind":"unavailable"},"message":"t1 is lost, waiting for its new shell"}"#
        await harness.transport.serve(CoreTest.frame(0, #"{"error":\#(refusal),"id":\#(attach.id),"jsonrpc":"2.0"}"#))
        try await Self.waitUntil("the attach wasn't refused") { harness.model.stateTraceLabel == "lost" }
        XCTAssertNil(harness.model.failure, "the wait was taken for a failure")
        XCTAssertNil(harness.model.surface)
    }

    /// A session of space `s` on a connected core that lists t1 (`t1`, by default with a program) and t2 in tabs a
    /// and b, or in the `tabs` tabs `layout` gives it.
    private func makeHarness(
        t1: String = HerdrCoreTerminalsTests.record("t1", pid: 11),
        extra: [String] = [],
        layout: String = layout,
        tabs: Int = 2,
        remembered: String? = nil,
        version: String? = nil
    ) async throws -> Harness {
        let opener = FakeOpener()
        let transport = await opener.bridge()
        let box = ModelBox()
        let links = HerdrCoreLinks(open: { _ in try await opener.open() }) { _, _ in
            for model in box.models { model.linkChanged() }
        }
        let server = SavedServer(displayName: "Lab", host: "lab.example.test", username: "builder")
        let harness = makeSession(
            on: server, links: links, opener: opener, transport: transport, box: box, remembered: remembered
        )
        try await Self.serveCore(transport, t1: t1, extra: extra, layout: layout, version: version)
        try await Self.waitUntil("the session didn't list its tabs") { harness.model.view.tabs.count == tabs }
        return harness
    }

    /// Another session of space `s` on the harness's computer, on its link.
    private func anotherSession(of harness: Harness) -> Harness {
        makeSession(
            on: harness.model.target.server, links: harness.links, opener: harness.opener, transport: harness.transport,
            box: harness.box
        )
    }

    private func makeSession(
        on server: SavedServer,
        links: HerdrCoreLinks,
        opener: FakeOpener,
        transport: FakeBridgeTransport,
        box: ModelBox,
        remembered: String? = nil,
        place: HerdrCoreSessionID.Place = .space("s")
    ) -> Harness {
        let target = SessionTarget(
            server: server,
            workspace: SavedWorkspace(serverID: server.id, sessionName: "work"),
            sshAuth: .password(username: server.username, password: "secret", identityID: server.identityID, displayLabel: server.displayName),
            terminalSettings: .default
        )
        let log = StateLog()
        let pasteboard = FakePasteboard()
        let model = HerdrCoreScreenModel(
            target: target,
            sessionInstanceID: UUID(),
            session: HerdrCoreSessionID(core: Self.core, place: place),
            links: links,
            remembered: remembered,
            onShown: { _ in },
            onLooking: { log.looks.append($0) },
            onClosed: { log.closed += 1 },
            clipboard: TerminalClipboard(pasteboard: pasteboard),
            onRuntimeStateChange: { log.states.append($0.state) }
        )
        box.models.append(model)
        let harness = Harness(
            model: model, links: links, opener: opener, transport: transport, server: server.id, log: log, box: box,
            pasteboard: pasteboard
        )
        harnesses.append(harness)
        return harness
    }

    /// The session on screen with `address` attached on `channel` and drawn in a window.
    private func shownTerminal(
        _ harness: Harness, _ address: String, channel: UInt32, picture: String = "$ "
    ) async throws -> TerminalPaneRenderer {
        harness.model.prepareViewport(size: Self.screen, scale: 3)
        harness.model.setSelected(true)
        let attach = try await Self.call(harness.transport, "terminal.attach")
        XCTAssertEqual(attach.params["terminal"] as? String, address)
        let columns = try XCTUnwrap(attach.params["cols"] as? Int), rows = try XCTUnwrap(attach.params["rows"] as? Int)
        let attached = #"{"automatic_input":true,"channel":\#(channel),"resize_notifications":false,"terminal":{"address":"\#(address)","cols":\#(columns),"rows":\#(rows)}}"#
        await harness.transport.serve(CoreTest.reply(attach.id, attached) + CoreTest.paint(channel, picture))
        try await Self.waitUntil("no renderer") { harness.model.surface != nil }
        let renderer = try XCTUnwrap(harness.model.surface?.renderer)
        let window = UIWindow(frame: CGRect(origin: .zero, size: Self.screen))
        let viewController = UIViewController()
        window.rootViewController = viewController
        viewController.view.addSubview(renderer.view)
        window.isHidden = false
        windows.append(window)
        try await Self.waitUntil("the terminal didn't draw") { harness.model.isInputAvailable && harness.model.presentation == .ready }
        return renderer
    }

    /// The app goes to the background, as the root tells it: the links, then the session.
    private static func appLeaves(_ harness: Harness) {
        harness.links.setActive(false)
        harness.model.handleAppLifecyclePhase(.background)
    }

    /// The app comes back to the front, as iOS and the root tell it: the session hears the app inactive first, then
    /// the links and the session hear it active.
    private static func appReturns(_ harness: Harness) {
        harness.model.handleAppLifecyclePhase(.inactive)
        harness.links.setActive(true)
        harness.model.handleAppLifecyclePhase(.active)
    }

    /// The session waits as it does in front for a kept terminal's next program: its last picture stays with the Tabs
    /// and Panes, and the keys go nowhere.
    private static func assertWaitsWithThePicture(_ harness: Harness, _ shown: TerminalPaneRenderer) {
        XCTAssertEqual(harness.model.stateTraceLabel, "lost")
        XCTAssertEqual(harness.model.runtimePhase, .running)
        XCTAssertTrue(harness.model.surface?.renderer === shown, "the last picture went")
        XCTAssertTrue(harness.model.terminalScreenAdapter.terminalInteractionProjection.isInputAvailable, "the wait took the Tabs and Panes")
        XCTAssertFalse(harness.model.isInputAvailable)
    }

    /// Core refuses `attach` of t1 as a kept terminal waiting for its next program.
    private static func refuseAsBetweenPrograms(_ attach: Call, on transport: FakeBridgeTransport) async throws {
        let refusal = #"{"code":-32000,"data":{"hint":"retry after the restarted event","kind":"unavailable"},"message":"t1 is lost, waiting for its new shell"}"#
        await transport.serve(CoreTest.frame(0, #"{"error":\#(refusal),"id":\#(attach.id),"jsonrpc":"2.0"}"#))
    }

    /// Answers the `index`th subscription with `records` (t1 and t2) on `channel`, and the read of the layout asked with
    /// it.
    private static func serveSubscription(
        _ transport: FakeBridgeTransport,
        index: Int,
        channel: UInt32,
        records: [String] = [HerdrCoreTerminalsTests.record("t1", pid: 11), HerdrCoreTerminalsTests.record("t2", pid: 12)]
    ) async throws {
        let subscribe = try await call(transport, "events.subscribe", index: index)
        // The read asked with it: the first after it, an attach maybe between.
        var reads: [Call] = []
        try await waitUntil("no read of the layout after subscription #\(index)") {
            reads = ((try? await calls(transport, "doc.get")) ?? []).filter { $0.id > subscribe.id }
            return !reads.isEmpty
        }
        let read = reads[0]
        await transport.serve(CoreTest.reply(subscribe.id, #"{"channel":\#(channel),"seq":9,"terminals":[\#(records.joined(separator: ","))]}"#)
            + CoreTest.reply(read.id, #"{"value":\#(layout),"version":1}"#))
    }

    /// Core answers `attach` of `address`, at the grid it asked, on `channel`, with `text` first on it.
    private static func answer(
        _ attach: Call, on transport: FakeBridgeTransport, channel: UInt32, _ text: String, address: String = "t1"
    ) async {
        let columns = attach.params["cols"] as? Int ?? 0, rows = attach.params["rows"] as? Int ?? 0
        let attached = #"{"automatic_input":true,"channel":\#(channel),"resize_notifications":false,"terminal":{"address":"\#(address)","cols":\#(columns),"rows":\#(rows)}}"#
        await transport.serve(CoreTest.reply(attach.id, attached) + CoreTest.paint(channel, text))
    }

    /// Answers the read of the layout a connection makes once its subscription has answered, with the layout of the
    /// first, so the layout is read and a write goes at once.
    private static func answerSecondRead(_ transport: FakeBridgeTransport) async throws {
        let read = try await call(transport, "doc.get", index: 1)
        await transport.serve(CoreTest.reply(read.id, #"{"value":\#(layout),"version":1}"#))
    }

    /// Answers the hello of `core`, the subscription with t1, t2 and `extra`, and the layout's first read.
    private static func serveCore(
        _ transport: FakeBridgeTransport,
        t1: String = HerdrCoreTerminalsTests.record("t1", pid: 11),
        extra: [String] = [],
        layout: String = layout,
        core: String = core,
        version: String? = nil
    ) async throws {
        let hello = try CoreTest.hello {
            $0["core"] = ["id": core, "name": "lab"]
            if let version { $0["version"] = version }
        }
        let records = [t1, HerdrCoreTerminalsTests.record("t2", pid: 12)] + extra
        let subscribed = CoreTest.reply(1, #"{"channel":3,"seq":5,"terminals":[\#(records.joined(separator: ","))]}"#)
        await transport.serve(hello + subscribed)
        let read = try await call(transport, "doc.get")
        await transport.serve(CoreTest.reply(read.id, #"{"value":\#(layout),"version":1}"#))
    }

    private struct Call {
        let id: UInt64
        let params: [String: Any]
    }

    /// The calls of `method` written so far.
    private static func calls(_ transport: FakeBridgeTransport, _ method: String) async throws -> [Call] {
        try await CoreTest.writtenFrames(transport).compactMap { frame -> Call? in
            guard frame.channel == 0, frame.kind == .data,
                  let call = try JSONSerialization.jsonObject(with: Data(frame.payload)) as? [String: Any],
                  call["method"] as? String == method, let id = call["id"] as? Int
            else { return nil }
            return Call(id: UInt64(id), params: call["params"] as? [String: Any] ?? [:])
        }
    }

    /// The `index`th call of `method`, once written.
    private static func call(_ transport: FakeBridgeTransport, _ method: String, index: Int = 0) async throws -> Call {
        var found: [Call] = []
        try await waitUntil("no \(method) #\(index)") {
            found = (try? await calls(transport, method)) ?? []
            return found.count > index
        }
        return found[index]
    }

    /// Nothing typed reached core: no data on a terminal's channel.
    private static func assertNoInput(_ transport: FakeBridgeTransport) async throws {
        try await Task.sleep(for: .milliseconds(100))
        let typed = try await CoreTest.writtenFrames(transport).filter { $0.channel > 3 && $0.kind == .data }
        XCTAssertEqual(typed, [], "keys reached core")
    }

    private struct Late: Error {}

    /// Waits up to five seconds for `done`.
    private static func waitUntil(_ what: String, _ done: () async -> Bool) async throws {
        for _ in 0..<500 {
            if await done() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail(what)
        throw Late()
    }
}

/// A scroll view reporting a touch, as UIKit's does while it tells its delegate a drag ended; a test has no touch. It
/// stands in for a plain one for a moment (`object_setClass`), so it adds no stored properties.
private final class TouchReportingScrollView: UIScrollView {
    override var isTracking: Bool { true }
}
