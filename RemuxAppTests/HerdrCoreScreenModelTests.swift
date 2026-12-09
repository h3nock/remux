import Combine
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
        try await hostViewport(harness) { offers.append($0) }
        let (container, scrollView) = try Self.scroll(of: surface)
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

    // MARK: - Earlier output

    /// A person's scroll starts a load as it brings the strip above the oldest row into view, once. The scroll view's
    /// own move into the strip doesn't, and the empty strip's room goes back above the screen at rest. A load that took
    /// the screen offers the next at the next arrival; one that failed offers none, until the terminal is attached
    /// again.
    func testAPersonsScrollToTheTopLoadsOncePerArrival() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        let refresh = try await hostViewport(harness)
        var managed = try XCTUnwrap(shown.managedSurface)
        try await Self.waitUntil("No load was offered") { managed.earlierOutput == .offered }
        func drag(to offset: CGFloat) throws {
            let (container, scrollView) = try Self.scroll(of: managed)
            container.scrollViewWillBeginDragging(scrollView)
            scrollView.contentOffset.y = offset
            container.scrollViewDidEndDragging(scrollView, willDecelerate: false)
        }

        try Self.scroll(of: managed).1.contentOffset.y = -GhosttyEarlierOutputStrip.height
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(managed.earlierOutput, .offered, "the scroll view's own move loaded")
        XCTAssertEqual(try Self.scroll(of: managed).1.contentOffset.y, 0, accuracy: 0.5, "the empty strip stayed in view")
        try drag(to: -20)
        XCTAssertEqual(managed.earlierOutput, .loading, "a scroll into the strip didn't load")
        let first = try await Self.call(harness.transport, "terminal.attach", index: 1)
        XCTAssertEqual(first.params["history"] as? Int, 5_000)
        await Self.answer(first, on: harness.transport, channel: 9, Self.rows(1_001...6_000))
        try await Self.waitUntil("the load didn't take the screen") { harness.model.surface?.renderer !== shown }
        refresh()
        managed = try XCTUnwrap(harness.model.surface?.renderer.managedSurface)
        try await Self.waitUntil("No second load was offered") { managed.earlierOutput == .offered }
        // The viewport takes the load's surface at the update after the swap.
        try await Task.sleep(for: .milliseconds(100))
        refresh()

        try drag(to: 400)
        try drag(to: 200)
        XCTAssertEqual(managed.earlierOutput, .offered, "a scroll short of the strip loaded")
        try drag(to: -10)
        XCTAssertEqual(managed.earlierOutput, .loading)
        let second = try await Self.call(harness.transport, "terminal.attach", index: 2)
        XCTAssertEqual(second.params["history"] as? Int, 10_000)
        let refusal = #"{"code":-32000,"data":{"hint":"try again","kind":"unavailable"},"message":"t1 is busy"}"#
        await harness.transport.serve(CoreTest.frame(0, #"{"error":\#(refusal),"id":\#(second.id),"jsonrpc":"2.0"}"#))
        try await Self.waitUntil("the refused load didn't fail") { managed.earlierOutput == .failed }

        try drag(to: 400)
        try drag(to: -10)
        try drag(to: -60)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(managed.earlierOutput, .failed)
        let attaches = try await Self.calls(harness.transport, "terminal.attach")
        XCTAssertEqual(attaches.count, 3, "a load started by itself after one failed")
    }

    /// After a load that started by itself failed, one a person asks for still starts, and its failure is said, as the
    /// first's wasn't.
    func testALoadAskedForAfterAFailureSaysWhyItFailed() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        try await hostViewport(harness)
        let managed = try XCTUnwrap(shown.managedSurface)
        try await Self.waitUntil("No load was offered") { managed.earlierOutput == .offered }
        let refusal = #"{"code":-32000,"data":{"hint":"try again","kind":"unavailable"},"message":"t1 is busy"}"#
        managed.loadEarlierOutput()
        let load = try await Self.call(harness.transport, "terminal.attach", index: 1)
        await harness.transport.serve(CoreTest.frame(0, #"{"error":\#(refusal),"id":\#(load.id),"jsonrpc":"2.0"}"#))
        try await Self.waitUntil("the refused load didn't fail") { managed.earlierOutput == .failed }
        XCTAssertNil(Self.failureNotice(harness))

        harness.model.loadEarlierOutput(asked: true)
        XCTAssertEqual(managed.earlierOutput, .loading)
        let asked = try await Self.call(harness.transport, "terminal.attach", index: 2)
        XCTAssertEqual(asked.params["history"] as? Int, 5_000)
        await harness.transport.serve(CoreTest.frame(0, #"{"error":\#(refusal),"id":\#(asked.id),"jsonrpc":"2.0"}"#))
        try await Self.waitUntil("the asked load's failure wasn't said") {
            Self.failureNotice(harness) == "Earlier output wasn't loaded: t1 is busy"
        }
        XCTAssertEqual(managed.earlierOutput, .failed)
    }

    /// A program that takes the screen takes the strip's room, and gives it back as it ends: a reader it left at the
    /// oldest row sees the strip again, its circle in view as before the program; one at the live rows stays there.
    func testTheStripShowsAgainAtTheOldestRowAsAProgramGivesBackTheScreen() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        let refresh = try await hostViewport(harness)
        let managed = try XCTUnwrap(shown.managedSurface)
        try await Self.waitUntil("No load was offered") { managed.earlierOutput == .offered }
        let (container, scrollView) = try Self.scroll(of: managed)
        func program(_ code: String, _ route: GhosttySurfaceScrollRoute) async throws {
            await harness.transport.serve(CoreTest.frame(4, code))
            try await Self.waitUntil("the program didn't change the scroll's route") { managed.scrollRoute == route }
            refresh()
            container.layoutIfNeeded()
        }
        let live = scrollView.contentOffset.y
        XCTAssertGreaterThan(live, 0)
        try await program("\u{1b}[?1049h", .altScreenCursor)
        try await program("\u{1b}[?1049l", .viewport)
        XCTAssertEqual(scrollView.contentOffset.y, live, accuracy: 0.5, "the rows left the live rows")

        container.scrollViewWillBeginDragging(scrollView)
        scrollView.contentOffset.y = -scrollView.contentInset.top
        container.scrollViewDidEndDragging(scrollView, willDecelerate: false)
        XCTAssertEqual(managed.earlierOutput, .loading)
        let load = try await Self.call(harness.transport, "terminal.attach", index: 1)
        let refusal = #"{"code":-32000,"data":{"hint":"try again","kind":"unavailable"},"message":"t1 is busy"}"#
        await harness.transport.serve(CoreTest.frame(0, #"{"error":\#(refusal),"id":\#(load.id),"jsonrpc":"2.0"}"#))
        try await Self.waitUntil("the refused load didn't fail") { managed.earlierOutput == .failed }
        let strip = scrollView.contentInset.top
        XCTAssertGreaterThan(strip, 0)
        try await program("\u{1b}[?1049h", .altScreenCursor)
        XCTAssertEqual(scrollView.contentInset.top, 0, "the program's screen kept the strip's room")
        try await program("\u{1b}[?1049l", .viewport)
        XCTAssertEqual(scrollView.contentInset.top, strip)
        XCTAssertEqual(scrollView.contentOffset.y, -strip, accuracy: 0.5, "the strip came back out of view")
    }

    /// An offered strip is empty until a scroll brings it in: a reader resting at the oldest row, the strip's room above
    /// the screen, keeps that row at the screen's top as a program gives the screen back, with no empty room in view.
    func testAnOfferedStripsRoomComesBackAboveTheScreenAtTheOldestRow() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        let refresh = try await hostViewport(harness)
        let managed = try XCTUnwrap(shown.managedSurface)
        try await Self.waitUntil("No load was offered") { managed.earlierOutput == .offered }
        let (container, scrollView) = try Self.scroll(of: managed)
        func program(_ code: String, _ route: GhosttySurfaceScrollRoute) async throws {
            await harness.transport.serve(CoreTest.frame(4, code))
            try await Self.waitUntil("the program didn't change the scroll's route") { managed.scrollRoute == route }
            refresh()
            container.layoutIfNeeded()
        }
        container.scrollViewWillBeginDragging(scrollView)
        scrollView.contentOffset.y = 0
        container.scrollViewDidEndDragging(scrollView, willDecelerate: false)
        refresh()
        container.layoutIfNeeded()
        XCTAssertEqual(managed.earlierOutput, .offered, "a scroll that left the strip out of view started a load")
        XCTAssertEqual(scrollView.contentOffset.y, 0, accuracy: 0.5)
        let strip = scrollView.contentInset.top
        XCTAssertGreaterThan(strip, 0)

        try await program("\u{1b}[?1049h", .altScreenCursor)
        try await program("\u{1b}[?1049l", .viewport)
        XCTAssertEqual(scrollView.contentInset.top, strip)
        XCTAssertEqual(scrollView.contentOffset.y, 0, accuracy: 0.5, "an empty strip's room came into view")
        XCTAssertEqual(managed.earlierOutput, .offered)
    }

    /// Leaving a terminal gives up its load: going back to it, kept at its oldest row, shows that row at the screen's
    /// top under the empty strip's room, as a person's scroll then brings the strip in and loads.
    func testAKeptTerminalLeftLoadingAtItsOldestRowComesBackWithThatRowAtTheTop() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        let refresh = try await hostViewport(harness)
        let managed = try XCTUnwrap(shown.managedSurface)
        try await Self.waitUntil("No load was offered") { managed.earlierOutput == .offered }
        let (container, scrollView) = try Self.scroll(of: managed)
        container.scrollViewWillBeginDragging(scrollView)
        scrollView.contentOffset.y = -scrollView.contentInset.top
        container.scrollViewDidEndDragging(scrollView, willDecelerate: false)
        XCTAssertEqual(managed.earlierOutput, .loading)
        _ = try await Self.call(harness.transport, "terminal.attach", index: 1)

        harness.model.show("t2", by: .sheet)
        let second = try await Self.call(harness.transport, "terminal.attach", index: 2)
        await Self.answer(second, on: harness.transport, channel: 9, "$ two", address: "t2")
        try await Self.waitUntil("t2 didn't come on screen") { harness.model.surface?.address == "t2" }
        refresh()
        harness.model.show("t1", by: .sheet)
        try await Self.waitUntil("t1 didn't come back") {
            harness.model.surface?.address == "t1" && harness.model.surface?.renderer !== shown
        }
        let back = try XCTUnwrap(harness.model.surface?.renderer.managedSurface)
        try await Self.waitUntil("the strip didn't offer a load again") { back.earlierOutput == .offered }
        try await Self.waitUntil("the area didn't show t1 again") {
            refresh()
            var ancestor = back.view.superview
            while let view = ancestor, !(view is GhosttyPaneScrollContainerView) { ancestor = view.superview }
            return ancestor != nil
        }
        let (_, backScroll) = try Self.scroll(of: back)
        XCTAssertEqual(back.scrollState.offset, 0)
        XCTAssertGreaterThan(backScroll.contentInset.top, 0)
        XCTAssertEqual(backScroll.contentOffset.y, 0, accuracy: 0.5, "an empty strip's room came into view")
    }

    /// The terminal's accessibility action loads earlier output, as a person asks for it, while the history offers a
    /// load and none is on its way.
    func testTheTerminalsAccessibilityActionLoadsEarlierOutput() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        try await hostViewport(harness)
        let managed = try XCTUnwrap(shown.managedSurface)
        try await Self.waitUntil("No load was offered") { managed.earlierOutput == .offered }
        let adapter = harness.model.terminalScreenAdapter

        let action = try XCTUnwrap(adapter.loadFocusedPaneEarlierOutput, "no action while a load was offered")
        action()
        XCTAssertEqual(managed.earlierOutput, .loading)
        XCTAssertNil(adapter.loadFocusedPaneEarlierOutput, "an action while a load was on its way")
        let load = try await Self.call(harness.transport, "terminal.attach", index: 1)
        XCTAssertEqual(load.params["history"] as? Int, 5_000)
        let refusal = #"{"code":-32000,"data":{"hint":"try again","kind":"unavailable"},"message":"t1 is busy"}"#
        await harness.transport.serve(CoreTest.frame(0, #"{"error":\#(refusal),"id":\#(load.id),"jsonrpc":"2.0"}"#))
        try await Self.waitUntil("the asked load's failure wasn't said") {
            Self.failureNotice(harness) == "Earlier output wasn't loaded: t1 is busy"
        }
        XCTAssertNotNil(adapter.loadFocusedPaneEarlierOutput, "no action after a load failed")
    }

    /// After a load failed, the terminal attached again, as on the app's return, offers loads again.
    func testAFailedLoadOffersNoneUntilTheTerminalIsAttachedAgain() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        let refresh = try await hostViewport(harness)
        let managed = try XCTUnwrap(shown.managedSurface)
        try await Self.waitUntil("No load was offered") { managed.earlierOutput == .offered }
        managed.loadEarlierOutput()
        let load = try await Self.call(harness.transport, "terminal.attach", index: 1)
        let refusal = #"{"code":-32000,"data":{"hint":"try again","kind":"unavailable"},"message":"t1 is busy"}"#
        await harness.transport.serve(CoreTest.frame(0, #"{"error":\#(refusal),"id":\#(load.id),"jsonrpc":"2.0"}"#))
        try await Self.waitUntil("the refused load didn't fail") { managed.earlierOutput == .failed }

        Self.appLeaves(harness)
        try await CoreTest.waitForWritten(harness.transport) { $0.contains(.close(4)) }
        Self.appReturns(harness)
        let again = try await Self.call(harness.transport, "terminal.attach", index: 2)
        await Self.answer(again, on: harness.transport, channel: 11, Self.rows(3_001...6_000))
        try await Self.waitUntil("the terminal didn't come back") { harness.model.surface?.renderer !== shown }
        refresh()
        let back = try XCTUnwrap(harness.model.surface?.renderer.managedSurface)
        try await Self.waitUntil("No load was offered on the new attach") { back.earlierOutput == .offered }
    }

    /// A load of earlier output asks core for the terminal on screen again, on the same connection, with 5,000 rows of
    /// history and then 10,000, at the grid core heard from the phone; each load takes the screen with the rows the
    /// reader was reading at the same place. Core holds the phone's grid for it from its attach, so it says nothing as it
    /// takes over, and the attach on screen is left. Once core held all it had, the strip goes, without a word.
    func testEachLoadBringsOlderRowsWithTheSameRowsAtTheSamePlace() async throws {
        let harness = try await makeHarness()
        var shown = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        let refresh = try await hostViewport(harness)
        let first = try await Self.call(harness.transport, "terminal.attach")
        let columns = try XCTUnwrap(first.params["cols"] as? Int), rows = try XCTUnwrap(first.params["rows"] as? Int)
        var managed = try XCTUnwrap(shown.managedSurface)
        try await Self.waitUntil("No load was offered") { managed.earlierOutput == .offered }

        var channel: UInt32 = 4
        let loads = [(5_000, Self.rows(1_001...6_000), 2_000), (10_000, Self.rows(1...6_000), 1_000)]
        for (index, (history, picture, gained)) in loads.enumerated() {
            managed.scrollToPosition(row: 100, cellOffset: 0)
            refresh()
            let reading = try XCTUnwrap(shown.viewportRows())
            XCTAssertEqual(reading.first, "row \(6_000 - (index == 0 ? 3_000 : 5_000) + 101)")
            managed.loadEarlierOutput()
            XCTAssertEqual(managed.earlierOutput, .loading)
            let load = try await Self.call(harness.transport, "terminal.attach", index: index + 1)
            XCTAssertEqual(load.params["history"] as? Int, history)
            XCTAssertEqual(load.params["cols"] as? Int, columns)
            XCTAssertEqual(load.params["rows"] as? Int, rows)
            XCTAssertNil(load.params["resumed"], "core's size is the phone's")
            let next = channel + 5
            await Self.answer(load, on: harness.transport, channel: next, picture)
            try await Self.waitUntil("load \(index) didn't take the screen") { harness.model.surface?.renderer !== shown }

            let loaded = try XCTUnwrap(harness.model.surface?.renderer)
            refresh()
            XCTAssertEqual(loaded.viewportRows(), reading, "load \(index) moved the rows on screen")
            XCTAssertEqual(loaded.managedSurface?.scrollState.offset, UInt64(100 + gained))
            let left = HerdrCoreFrame.close(channel)
            let written = try await CoreTest.waitForWritten(harness.transport) { $0.contains(left) }
            XCTAssertEqual(written.filter { $0.channel == next && $0.kind != .credit }, [], "load \(index) spoke taking over")
            shown = loaded
            channel = next
            managed = try XCTUnwrap(loaded.managedSurface)
        }
        try await Self.waitUntil("the strip stayed once core held all it had") { managed.earlierOutput == nil }
        XCTAssertNil(Self.failureNotice(harness))
    }

    /// "Latest Output", offered as the reader scrolls toward the live rows while a load waits, stays as the load takes
    /// the screen: the reader is in the same terminal's history, at the same place. Taken, it brings them to the load's
    /// live rows.
    func testLatestOutputStaysOfferedAsALoadTakesTheScreen() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        var offers: [Bool] = []
        let refresh = try await hostViewport(harness) { offers.append($0) }
        let managed = try XCTUnwrap(shown.managedSurface)
        try await Self.waitUntil("No load was offered") { managed.earlierOutput == .offered }
        managed.scrollToPosition(row: 100, cellOffset: 0)
        refresh()

        managed.loadEarlierOutput()
        let load = try await Self.call(harness.transport, "terminal.attach", index: 1)
        let (container, scrollView) = try Self.scroll(of: managed)
        container.scrollViewWillBeginDragging(scrollView)
        scrollView.contentOffset.y += 200
        container.scrollViewDidEndDragging(scrollView, willDecelerate: false)
        XCTAssertEqual(offers, [true])
        await Self.answer(load, on: harness.transport, channel: 9, Self.rows(1_001...6_000))
        try await Self.waitUntil("the load didn't take the screen") { harness.model.surface?.renderer !== shown }

        let loaded = try XCTUnwrap(harness.model.surface?.renderer.managedSurface)
        XCTAssertEqual(loaded.id, managed.id)
        refresh()
        // A withdrawal is told after the update that made it.
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(loaded.scrollState.isScrolledBack)
        XCTAssertEqual(offers, [true], "the load's surface withdrew the offer")
        harness.model.terminalScreenAdapter.scrollFocusedPaneToLiveRows(animated: false)
        XCTAssertFalse(loaded.scrollState.isScrolledBack)
        XCTAssertEqual(offers, [true, false])
    }

    /// A load that fails changes nothing on screen and says nothing, as a load nobody asked for: the top of the history
    /// then starts none by itself until the terminal is attached again. One that brings nothing older than the terminal
    /// on screen holds takes the strip away.
    func testALoadThatFailsOrBringsNothingOlderLeavesTheScreenAsItWas() async throws {
        let harness = try await makeHarness()
        let renderer = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        let refresh = try await hostViewport(harness)
        let managed = try XCTUnwrap(renderer.managedSurface)
        try await Self.waitUntil("No load was offered") { managed.earlierOutput == .offered }
        managed.scrollToPosition(row: 100, cellOffset: 0)
        refresh()
        let reading = try XCTUnwrap(renderer.viewportRows())

        managed.loadEarlierOutput()
        let refused = try await Self.call(harness.transport, "terminal.attach", index: 1)
        let refusal = #"{"code":-32000,"data":{"hint":"try again","kind":"unavailable"},"message":"t1 is busy"}"#
        await harness.transport.serve(CoreTest.frame(0, #"{"error":\#(refusal),"id":\#(refused.id),"jsonrpc":"2.0"}"#))
        try await Self.waitUntil("the refused load didn't fail") { managed.earlierOutput == .failed }
        XCTAssertNil(Self.failureNotice(harness), "a load nobody asked for was said to fail")

        managed.loadEarlierOutput()
        let elsewhere = try await Self.call(harness.transport, "terminal.attach", index: 2)
        await Self.answer(elsewhere, on: harness.transport, channel: 9, Self.rows(1...6_000, "other"))
        try await CoreTest.waitForWritten(harness.transport) { $0.contains(.close(9)) }
        XCTAssertEqual(managed.earlierOutput, .failed)
        XCTAssertNil(Self.failureNotice(harness))

        managed.loadEarlierOutput()
        let same = try await Self.call(harness.transport, "terminal.attach", index: 3)
        await Self.answer(same, on: harness.transport, channel: 11, Self.rows(3_001...6_000))
        try await CoreTest.waitForWritten(harness.transport) { $0.contains(.close(11)) }
        try await Self.waitUntil("the strip stayed with nothing older") { managed.earlierOutput == nil }

        XCTAssertTrue(harness.model.surface?.renderer === renderer, "the terminal on screen went")
        XCTAssertEqual(renderer.viewportRows(), reading, "the rows on screen moved")
        let written = try await CoreTest.writtenFrames(harness.transport)
        XCTAssertFalse(written.contains(.close(4)), "the attach on screen was left")
        XCTAssertEqual(written.filter { [9, 11].contains($0.channel) && $0.kind != .credit && $0.kind != .close }, [])
    }

    /// A load whose picture core cut short, its queue for the stream taken past 4 MiB by the program's output, and
    /// painted again without history, fails as one whose picture didn't come: the strip offers it again, and doesn't go
    /// as if core held nothing older; nothing is said, and the terminal on screen stays where it was.
    func testALoadWhosePictureCoreCutShortFailsAndDoesntSayCoreHoldsNoMore() async throws {
        let harness = try await makeHarness()
        let renderer = try await shownTerminal(harness, "t1", channel: 4, picture: "\u{18}" + Self.rows(3_001...6_000))
        let refresh = try await hostViewport(harness)
        let managed = try XCTUnwrap(renderer.managedSurface)
        try await Self.waitUntil("No load was offered") { managed.earlierOutput == .offered }
        managed.scrollToPosition(row: 100, cellOffset: 0)
        refresh()
        let reading = try XCTUnwrap(renderer.viewportRows())

        managed.loadEarlierOutput()
        let load = try await Self.call(harness.transport, "terminal.attach", index: 1)
        let columns = load.params["cols"] as? Int ?? 0, rows = load.params["rows"] as? Int ?? 0
        let attached = #"{"automatic_input":true,"channel":9,"resize_notifications":false,"terminal":{"address":"t1","cols":\#(columns),"rows":\#(rows)}}"#
        let begun = "\u{18}" + (1_001...1_500).map { "row \($0)" }.joined(separator: "\r\n")
        await harness.transport.serve(CoreTest.reply(load.id, attached) + CoreTest.frame(9, begun)
            + CoreTest.paint(9, "\u{18}\u{1b}[H\u{1b}[2Jrow 6000\r\n$ "))
        try await Self.waitUntil("the load whose picture was cut short didn't fail") { managed.earlierOutput == .failed }
        try await CoreTest.waitForWritten(harness.transport) { $0.contains(.close(9)) }
        XCTAssertNil(Self.failureNotice(harness), "a load nobody asked for was said to fail")
        XCTAssertTrue(harness.model.surface?.renderer === renderer, "the terminal on screen went")
        XCTAssertEqual(renderer.viewportRows(), reading, "the rows on screen moved")
    }

    /// A terminal opened while its program shows the alternate screen, as vim does, holds the history core painted on
    /// the screen under it: once the program leaves the alternate screen and that history shows, a load is
    /// offered.
    func testATerminalOpenedOnItsAlternateScreenOffersEarlierOutputOnceItsHistoryShows() async throws {
        let harness = try await makeHarness()
        let renderer = try await shownTerminal(
            harness, "t1", channel: 4, picture: Self.rows(3_001...6_000) + "\u{1b}[?1049h\u{1b}[Hvim"
        )
        try await hostViewport(harness)
        let managed = try XCTUnwrap(renderer.managedSurface)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(managed.earlierOutput, "offered over the alternate screen")
        let adapter = harness.model.terminalScreenAdapter
        XCTAssertNil(adapter.loadFocusedPaneEarlierOutput, "an accessibility action over the alternate screen")
        var published = 0
        let watch = adapter.objectWillChange.sink { _ in published += 1 }
        defer { watch.cancel() }

        await harness.transport.serve(CoreTest.frame(4, "\u{1b}[?1049l"))
        try await Self.waitUntil("No load was offered once the history showed") {
            managed.earlierOutput == .offered
        }
        XCTAssertGreaterThan(published, 0, "the screen didn't hear of the terminal's new accessibility action")
        XCTAssertNotNil(adapter.loadFocusedPaneEarlierOutput)
    }

    /// A load whose picture is in waits for rows on screen it can read, as while the program draws inside a
    /// synchronized update, which this terminal never ends by itself; but only for a while: then it fails, the terminal
    /// on screen stays, and no load starts by itself again.
    func testALoadThatCantReadTheRowsOnScreenGivesUpAfterAWhile() async throws {
        let harness = try await makeHarness()
        let renderer = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        let refresh = try await hostViewport(harness)
        let managed = try XCTUnwrap(renderer.managedSurface)
        try await Self.waitUntil("No load was offered") { managed.earlierOutput == .offered }
        managed.scrollToPosition(row: 100, cellOffset: 0)
        refresh()
        await harness.transport.serve(CoreTest.frame(4, "\u{1b}[?2026h"))
        try await Self.waitUntil("the synchronized update didn't start") { renderer.viewportRows() == nil }

        managed.loadEarlierOutput()
        let load = try await Self.call(harness.transport, "terminal.attach", index: 1)
        await Self.answer(load, on: harness.transport, channel: 9, Self.rows(1_001...6_000))
        // Past Ghostty's own wait on a synchronized update (`termio/Thread.zig` `sync_reset_ms`, 1 s), which a terminal
        // fed by a producer doesn't run.
        try await Task.sleep(for: .milliseconds(1_500))
        XCTAssertNil(renderer.viewportRows(), "the synchronized update ended by itself")
        try await Self.waitUntil("the load waited without end") {
            managed.earlierOutput == .failed
        }
        try await CoreTest.waitForWritten(harness.transport) { $0.contains(.close(9)) }
        XCTAssertNil(Self.failureNotice(harness))
        XCTAssertTrue(harness.model.surface?.renderer === renderer, "the terminal on screen went")
    }

    /// The wait on rows that can't be read doesn't end a person's scroll: it waits as long as the scroll goes on, and
    /// for as long again once it stops.
    func testALoadThatCantReadTheRowsOnScreenWaitsOutAScroll() async throws {
        let harness = try await makeHarness()
        let renderer = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        let refresh = try await hostViewport(harness)
        let managed = try XCTUnwrap(renderer.managedSurface)
        try await Self.waitUntil("No load was offered") { managed.earlierOutput == .offered }
        managed.scrollToPosition(row: 100, cellOffset: 0)
        refresh()
        await harness.transport.serve(CoreTest.frame(4, "\u{1b}[?2026h"))
        try await Self.waitUntil("the synchronized update didn't start") { renderer.viewportRows() == nil }

        managed.loadEarlierOutput()
        let load = try await Self.call(harness.transport, "terminal.attach", index: 1)
        await Self.answer(load, on: harness.transport, channel: 9, Self.rows(1_001...6_000))
        try await Task.sleep(for: .milliseconds(1_000))
        let (container, scrollView) = try Self.scroll(of: managed)
        container.scrollViewWillBeginDragging(scrollView)
        scrollView.contentOffset.y -= 40
        // Past the limit from the picture's arrival, with the finger still down.
        try await Task.sleep(for: .milliseconds(2_600))
        XCTAssertEqual(managed.earlierOutput, .loading)

        container.scrollViewDidEndDragging(scrollView, willDecelerate: false)
        let rest = ContinuousClock.now
        try await Self.waitUntil("the load waited without end after the scroll") {
            managed.earlierOutput == .failed
        }
        XCTAssertGreaterThan(ContinuousClock.now - rest, .milliseconds(2_500), "the limit didn't start again at the stop")
    }

    /// A load tapped in the history whose reader went to the live rows before its picture came takes the screen at its
    /// own live rows, which then follow the program's output.
    func testALoadTakenAtTheLiveRowsShowsItsLiveRowsAndFollowsOutput() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        let refresh = try await hostViewport(harness)
        let managed = try XCTUnwrap(shown.managedSurface)
        try await Self.waitUntil("No load was offered") { managed.earlierOutput == .offered }
        managed.scrollToPosition(row: 100, cellOffset: 0)
        refresh()

        managed.loadEarlierOutput()
        let load = try await Self.call(harness.transport, "terminal.attach", index: 1)
        harness.model.terminalScreenAdapter.scrollFocusedPaneToLiveRows(animated: false)
        refresh()
        XCTAssertFalse(managed.scrollState.isScrolledBack)
        await Self.answer(load, on: harness.transport, channel: 9, Self.rows(1_001...6_000))
        try await Self.waitUntil("the load didn't take the screen") { harness.model.surface?.renderer !== shown }

        let loaded = try XCTUnwrap(harness.model.surface?.renderer)
        refresh()
        XCTAssertEqual(loaded.managedSurface?.scrollState.isScrolledBack, false, "the load took the screen in its history")
        await harness.transport.serve(CoreTest.frame(9, "new 1\r\nnew 2\r\n$ "))
        try await Self.waitUntil("the live rows didn't follow the output") {
            refresh()
            return loaded.viewportRows()?.contains("new 2") == true
        }
        XCTAssertEqual(loaded.managedSurface?.scrollState.isScrolledBack, false)
    }

    /// A load after core's grid took another width, as another viewer's does: the terminal on screen keeps its picture's
    /// rows broken at the width core painted them at (`unwrap: false`), while the load's picture comes broken at core's
    /// new width. The reader's text is found all the same, and the load takes the screen with the same first line at
    /// the top.
    func testALoadAfterTheWidthChangedTakesTheScreenWithTheReadersFirstLineAtTheTop() async throws {
        try await assertLoadAfterTheWidthChanged(holding: 4_001...6_000, loading: 1...6_000)
    }

    /// The same, where the load brings older text in fewer rows than the terminal on screen holds: what each holds is
    /// told by its text, not its rows.
    func testALoadAfterTheWidthChangedInFewerRowsThanTheScreenHoldsStillBringsOlderText() async throws {
        try await assertLoadAfterTheWidthChanged(holding: 1_001...4_000, loading: 1...4_000)
    }

    private func assertLoadAfterTheWidthChanged(
        holding: ClosedRange<Int>, loading: ClosedRange<Int>, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4) { Self.paintedRows(holding, at: $0) }
        let refresh = try await hostViewport(harness)
        let managed = try XCTUnwrap(shown.managedSurface)
        await harness.transport.serve(CoreTest.frame(3, Self.sized(6, columns: 132, rows: 40)))
        try await Self.waitUntil("the terminal didn't follow core's grid") { harness.model.grid?.columns == 132 }
        try await Self.waitUntil("No load was offered") { managed.earlierOutput == .offered }
        managed.scrollToPosition(row: 100, cellOffset: 0)
        refresh()
        let reading = try XCTUnwrap(shown.viewportRows()).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }

        managed.loadEarlierOutput()
        let load = try await Self.call(harness.transport, "terminal.attach", index: 1)
        XCTAssertEqual(load.params["resumed"] as? Bool, true, file: file, line: line)
        let attached = #"{"automatic_input":true,"channel":9,"resize_notifications":false,"terminal":{"address":"t1","cols":132,"rows":40}}"#
        await harness.transport.serve(CoreTest.reply(load.id, attached) + CoreTest.paint(9, Self.paintedRows(loading, at: 132)))
        try await Self.waitUntil("the load neither took the screen nor ended") {
            harness.model.surface?.renderer !== shown || managed.earlierOutput != .loading
        }

        XCTAssertTrue(harness.model.surface?.renderer !== shown, "the load didn't take the screen; the strip: \(String(describing: managed.earlierOutput))", file: file, line: line)
        let loaded = try XCTUnwrap(harness.model.surface?.renderer)
        refresh()
        // The reader's first row with text starts in the load's first row with text, which may begin its line sooner;
        // compared without spaces, as it may run on into the next row.
        let rows = try XCTUnwrap(loaded.viewportRows()).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let text = { (rows: ArraySlice<String>) in rows.joined().filter { $0 != " " } }
        let first = text(reading.prefix(1)), top = text(rows.prefix(1)), two = text(rows.prefix(2))
        let starts = two.range(of: first).map { two.distance(from: two.startIndex, to: $0.lowerBound) }
        XCTAssertLessThan(starts ?? .max, top.count, "\(rows.prefix(2)) / \(reading[0])", file: file, line: line)
        XCTAssertTrue(text(rows[...]).contains(text(reading.prefix(3))), "the reader's rows aren't on screen", file: file, line: line)
    }

    /// A load whose place was looked for in the history, where the rows of its terminal couldn't be read, takes the
    /// screen at its own live rows once the reader went there.
    func testALoadSearchedInItsHistoryTakesTheScreenAtItsLiveRowsOnceTheReaderWentThere() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        let refresh = try await hostViewport(harness)
        let managed = try XCTUnwrap(shown.managedSurface)
        try await Self.waitUntil("No load was offered") { managed.earlierOutput == .offered }
        managed.scrollToPosition(row: 100, cellOffset: 0)
        refresh()

        managed.loadEarlierOutput()
        let load = try await Self.call(harness.transport, "terminal.attach", index: 1)
        await Self.answer(load, on: harness.transport, channel: 9, Self.rows(1_001...6_000) + "\u{1b}[?2026h")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(harness.model.surface?.renderer === shown, "the load took the screen with its rows unread")
        harness.model.terminalScreenAdapter.scrollFocusedPaneToLiveRows(animated: false)
        refresh()
        await harness.transport.serve(CoreTest.frame(9, "\u{1b}[?2026l"))
        try await Self.waitUntil("the load didn't take the screen") { harness.model.surface?.renderer !== shown }

        let loaded = try XCTUnwrap(harness.model.surface?.renderer)
        refresh()
        XCTAssertEqual(loaded.interactionState?.scrollState.isScrolledBack, false, "the load took the screen in its history")
        XCTAssertEqual(loaded.viewportRows()?.contains("row 6000"), true, "the load's live rows aren't on screen")
    }

    /// A load whose terminal opens on the program's alternate screen, as when vim starts as the load is asked, counts
    /// the history core painted under it once it takes over, after the program left: the next step is offered without
    /// more output.
    func testALoadOpenedOnTheAlternateScreenOffersTheNextStepOnceItTookTheScreen() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        let refresh = try await hostViewport(harness)
        let managed = try XCTUnwrap(shown.managedSurface)
        try await Self.waitUntil("No load was offered") { managed.earlierOutput == .offered }

        managed.loadEarlierOutput()
        let load = try await Self.call(harness.transport, "terminal.attach", index: 1)
        let vim = "\u{1b}[?1049h\u{1b}[Hvim"
        await harness.transport.serve(CoreTest.frame(4, vim))
        await Self.answer(load, on: harness.transport, channel: 9, Self.rows(1_001...6_000) + vim)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(harness.model.surface?.renderer === shown, "the load took the screen over the alternate screen")
        await harness.transport.serve(CoreTest.frame(4, "\u{1b}[?1049l") + CoreTest.frame(9, "\u{1b}[?1049l"))
        try await Self.waitUntil("the load didn't take the screen") { harness.model.surface?.renderer !== shown }

        let loaded = try XCTUnwrap(harness.model.surface?.renderer.managedSurface)
        refresh()
        try await Self.waitUntil("the next step wasn't offered") { loaded.earlierOutput == .offered }
    }

    /// A load whose program stays on its alternate screen, which shows no history to find the reader's place in, waits
    /// only `HerdrCoreEarlierOutput.screenLimit` from its picture at rest, then fails without a word; the strip, hidden
    /// while the program has the screen, shows no spinner meanwhile.
    func testALoadOverTheAlternateScreenGivesUpAfterTheScreenLimit() async throws {
        let harness = try await makeHarness()
        let shown = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        try await hostViewport(harness)
        let managed = try XCTUnwrap(shown.managedSurface)
        try await Self.waitUntil("No load was offered") { managed.earlierOutput == .offered }

        managed.loadEarlierOutput()
        let load = try await Self.call(harness.transport, "terminal.attach", index: 1)
        let vim = "\u{1b}[?1049h\u{1b}[Hvim"
        await harness.transport.serve(CoreTest.frame(4, vim))
        await Self.answer(load, on: harness.transport, channel: 9, Self.rows(1_001...6_000) + vim)
        let pictured = ContinuousClock.now
        try await Self.waitUntil("the strip stayed with the program on its alternate screen") { managed.scrollRoute != .viewport }
        try await Self.waitUntil("the load waited without end") { managed.earlierOutput == .failed }
        XCTAssertGreaterThan(ContinuousClock.now - pictured, .milliseconds(2_500))
        XCTAssertNil(Self.failureNotice(harness))
        try await CoreTest.waitForWritten(harness.transport) { $0.contains(.close(9)) }
        XCTAssertTrue(harness.model.surface?.renderer === shown, "the terminal on screen went")
    }

    /// A short scroll that begins and ends while a load waits on rows it can't read starts the wait again at its stop.
    func testALoadThatCantReadTheRowsOnScreenWaitsAgainAfterAShortScroll() async throws {
        let harness = try await makeHarness()
        let renderer = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        let refresh = try await hostViewport(harness)
        let managed = try XCTUnwrap(renderer.managedSurface)
        try await Self.waitUntil("No load was offered") { managed.earlierOutput == .offered }
        managed.scrollToPosition(row: 100, cellOffset: 0)
        refresh()
        await harness.transport.serve(CoreTest.frame(4, "\u{1b}[?2026h"))
        try await Self.waitUntil("the synchronized update didn't start") { renderer.viewportRows() == nil }

        managed.loadEarlierOutput()
        let load = try await Self.call(harness.transport, "terminal.attach", index: 1)
        await Self.answer(load, on: harness.transport, channel: 9, Self.rows(1_001...6_000))
        try await Task.sleep(for: .milliseconds(1_000))
        let (container, scrollView) = try Self.scroll(of: managed)
        container.scrollViewWillBeginDragging(scrollView)
        scrollView.contentOffset.y -= 40
        try await Task.sleep(for: .milliseconds(1_000))
        container.scrollViewDidEndDragging(scrollView, willDecelerate: false)
        let rest = ContinuousClock.now
        try await Self.waitUntil("the load waited without end after the scroll") {
            managed.earlierOutput == .failed
        }
        XCTAssertGreaterThan(ContinuousClock.now - rest, .milliseconds(2_500), "the limit didn't start again at the stop")
    }

    /// A load is let go when the screen goes to another tab before it took the screen. A terminal left after a load
    /// is kept with its loaded rows, and back on it, the next load asks for the next step.
    func testATabLeftDuringALoadLetsItGoAndOneLeftAfterKeepsItsLoadedRows() async throws {
        let harness = try await makeHarness()
        let renderer = try await shownTerminal(harness, "t1", channel: 4, picture: Self.rows(3_001...6_000))
        let original = try XCTUnwrap(harness.model.surface?.terminal)
        let refresh = try await hostViewport(harness)
        var managed = try XCTUnwrap(renderer.managedSurface)
        try await Self.waitUntil("No load was offered") { managed.earlierOutput == .offered }

        managed.loadEarlierOutput()
        let abandoned = try await Self.call(harness.transport, "terminal.attach", index: 1)
        harness.model.show("t2", by: .sheet)
        let two = try await Self.call(harness.transport, "terminal.attach", index: 2)
        XCTAssertEqual(two.params["terminal"] as? String, "t2")
        await Self.answer(two, on: harness.transport, channel: 13, "$ two", address: "t2")
        await Self.answer(abandoned, on: harness.transport, channel: 9, Self.rows(1_001...6_000))
        try await CoreTest.waitForWritten(harness.transport) { $0.contains(.close(9)) }
        try await Self.waitUntil("t2 didn't come on screen") { harness.model.surface?.address == "t2" }

        harness.model.show("t1", by: .sheet)
        try await Self.waitUntil("t1 didn't come back") {
            harness.model.surface?.terminal === original && harness.model.presentation == .ready
        }
        refresh()
        managed = try XCTUnwrap(harness.model.surface?.renderer.managedSurface)
        try await Self.waitUntil("No load was offered again") { managed.earlierOutput == .offered }
        managed.loadEarlierOutput()
        let load = try await Self.call(harness.transport, "terminal.attach", index: 3)
        XCTAssertEqual(load.params["history"] as? Int, 5_000)
        await Self.answer(load, on: harness.transport, channel: 15, Self.rows(1_001...6_000))
        try await Self.waitUntil("the load didn't take the screen") {
            harness.model.surface.map { $0.terminal !== original } == true
        }
        let loaded = try XCTUnwrap(harness.model.surface?.terminal)

        harness.model.show("t2", by: .sheet)
        try await Self.waitUntil("t2 didn't come back") { harness.model.surface?.address == "t2" }
        harness.model.show("t1", by: .sheet)
        try await Self.waitUntil("t1 didn't come back with its loaded rows") {
            harness.model.surface?.terminal === loaded && harness.model.presentation == .ready
        }
        refresh()
        managed = try XCTUnwrap(harness.model.surface?.renderer.managedSurface)
        try await Self.waitUntil("No load was offered again") { managed.earlierOutput == .offered }
        managed.loadEarlierOutput()
        let next = try await Self.call(harness.transport, "terminal.attach", index: 4)
        XCTAssertEqual(next.params["history"] as? Int, 10_000, "the kept terminal forgot its load")
        let attaches = try await Self.calls(harness.transport, "terminal.attach")
        XCTAssertEqual(attaches.count, 5, "going back attached again")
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

    // MARK: - Coming back by itself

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
        let message = "No tab was made: not connected to Herdr core."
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
        XCTAssertEqual(adapter.commandFailureEvent?.message, "No pane was made: not connected to Herdr core.")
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
        XCTAssertEqual(adapter.commandFailureEvent?.message, "Herdr core didn't start the terminal: cannot start a terminal")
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
            title: "Close Tab?", message: "Tab 1 will close, and 1 program will end.", action: "Close Tab"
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

        harness.model.close(try XCTUnwrap(harness.model.sessionCloseQuestion()))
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
                       "Closing from Remux needs Herdr core 0.1.13 or newer. This computer has 0.1.11.")
        XCTAssertNil(harness.model.sessionCloseQuestion())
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
            adapter.commandFailureEvent?.message == "Nothing was closed: not connected to Herdr core."
        }
        XCTAssertEqual(adapter.closeTopLevel(tab.id), .missingTarget(.topLevel(tab.id)))
        let message = "Nothing was closed: not connected to Herdr core."
        XCTAssertEqual(adapter.commandFailureEvent?.message, message)
        XCTAssertEqual(adapter.terminalScreenPresentationProjection.statusOverlay, .commandFailure(message))
        XCTAssertNil(harness.model.sessionCloseQuestion())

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

        harness.model.close(try XCTUnwrap(harness.model.sessionCloseQuestion()))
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

        let question = try XCTUnwrap(loose.model.sessionCloseQuestion())
        XCTAssertEqual(question.plan.place, .terminal("t3"))
        XCTAssertNil(question.plan.edit)
        loose.model.close(question)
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

        harness.model.close(try XCTUnwrap(harness.model.sessionCloseQuestion()))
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
            title: "Close Pane?", message: "“api” will close, and 1 program will end.", action: "Close Pane"
        ))
    }

    /// The session's row asks to close its space, with what ends in it.
    func testTheSessionsRowAsksToCloseItsSpace() async throws {
        let harness = try await makeHarness()
        let question = try XCTUnwrap(harness.model.sessionCloseQuestion())
        XCTAssertEqual(question.plan.edit, .removeSpace(id: "s"))
        XCTAssertEqual(question.confirmation.message, "“work” and its 2 tabs will close, and 2 programs will end.")
    }

    // MARK: - Harness

    /// Numbered rows, then a prompt, as core paints a terminal's history and screen.
    /// Numbered lines of words, some longer than a screen is wide, as core paints them for `columns`: each row a line
    /// of its own, broken at that width.
    private static func paintedRows(_ numbers: ClosedRange<Int>, at columns: Int) -> String {
        numbers.flatMap { number -> [String] in
            let line = "L\(number) " + String(repeating: "word\(number % 10) ", count: number % 23) + "end"
            return stride(from: 0, to: line.count, by: columns).map {
                let from = line.index(line.startIndex, offsetBy: $0)
                return String(line[from..<line.index(from, offsetBy: min(columns, line.count - $0))])
            }
        }.joined(separator: "\r\n") + "\r\n$ "
    }

    private static func rows(_ numbers: ClosedRange<Int>, _ word: String = "row") -> String {
        numbers.map { "\(word) \($0)" }.joined(separator: "\r\n") + "\r\n$ "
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
    private func hostViewport(_ harness: Harness, onLiveRowsOffer: @escaping (Bool) -> Void = { _ in }) async throws -> () -> Void {
        let adapter = harness.model.terminalScreenAdapter
        let view = {
            GhosttyCompositeViewportView(
                surfaceLookup: adapter.terminalManagedSurfaceLookup,
                projection: adapter.terminalScreenPresentationProjection.viewport,
                onLiveRowsOffer: onLiveRowsOffer,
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

    /// The scroll container showing `surface`, and the scroll view a person moves in it.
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

    /// The session on screen with `address` attached on `channel`, core's picture `picture`, or `painted` for the
    /// grid's columns, and drawn in a window.
    private func shownTerminal(
        _ harness: Harness, _ address: String, channel: UInt32, picture: String = "$ ", painted: ((Int) -> String)? = nil
    ) async throws -> TerminalPaneRenderer {
        harness.model.prepareViewport(size: Self.screen, scale: 3)
        harness.model.setSelected(true)
        let attach = try await Self.call(harness.transport, "terminal.attach")
        XCTAssertEqual(attach.params["terminal"] as? String, address)
        let columns = try XCTUnwrap(attach.params["cols"] as? Int), rows = try XCTUnwrap(attach.params["rows"] as? Int)
        let attached = #"{"automatic_input":true,"channel":\#(channel),"resize_notifications":false,"terminal":{"address":"\#(address)","cols":\#(columns),"rows":\#(rows)}}"#
        let picture = painted?(columns) ?? picture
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
