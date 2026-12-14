import GhosttyKit
import XCTest
@testable import Remux

/// What a Herdr core pane's terminal takes of a program's copy, by the rule of Herdr's desktop (app `vt.rs`
/// `on_clipboard_write`, its test `osc52_writes_are_decoded_and_bounded`).
final class HerdrPaneProducerCopyTests: XCTestCase {
    private static let write = "\u{1b}]5522;type=write\u{1b}\\"
    private static let commit = "\u{1b}]5522;type=wdata\u{1b}\\"
    /// text/plain "Ghostty", as a kitty clipboard protocol program sends it.
    private static let ghostty = "\u{1b}]5522;type=wdata:mime=dGV4dC9wbGFpbg==;R2hvc3R0eQ==\u{1b}\\"

    /// The terminals need the terminal library started, which the app's runtime does before any pane.
    @MainActor
    override func setUp() async throws {
        _ = try GhosttyKitRuntime()
    }

    func testTakesUTF8TextForTheStandardClipboardAndNothingElse() throws {
        let producer = try Self.producer()
        Self.feed(producer, "\u{1b}]52;c;aGVs")
        XCTAssertNil(producer.takeCopy(), "half a sequence")
        Self.feed(producer, "bG8=\u{07}")
        XCTAssertEqual(producer.takeCopy(), "hello")
        Self.feed(producer, "\u{1b}]52;c;8J+YgA==\u{1b}\\")
        XCTAssertEqual(producer.takeCopy(), "😀")
        for selector in "01234567" {
            Self.feed(producer, "\u{1b}]52;\(selector);aGk=\u{07}")
            XCTAssertEqual(producer.takeCopy(), "hi", "cut buffer \(selector)")
        }
        Self.feed(producer, "\u{1b}]1337;Copy=:aVRlcm0y\u{1b}\\")
        XCTAssertEqual(producer.takeCopy(), "iTerm2")
        // Linux's primary selection and the selection clipboard, a read, a payload that isn't base64, and bytes that
        // aren't UTF-8: nothing is taken, and nothing is answered.
        for sequence in [
            "\u{1b}]52;p;aGk=\u{07}", "\u{1b}]52;s;aGk=\u{07}", "\u{1b}]52;c;?\u{07}", "\u{1b}]52;c;%%%\u{07}", "\u{1b}]52;c;/w==\u{07}",
        ] {
            Self.feed(producer, sequence)
            XCTAssertNil(producer.takeCopy(), sequence)
            XCTAssertEqual(producer.takeReplies(), [], sequence)
        }
    }

    func testTakesAtMostOneMiB() throws {
        let producer = try Self.producer()
        let limit = Data(repeating: UInt8(ascii: "x"), count: HerdrPaneProducer.maxCopyBytes).base64EncodedString()
        Self.feed(producer, "\u{1b}]52;c;\(limit)\u{07}")
        XCTAssertEqual(producer.takeCopy()?.utf8.count, 1 << 20)
        let over = Data(repeating: UInt8(ascii: "x"), count: HerdrPaneProducer.maxCopyBytes + 1).base64EncodedString()
        Self.feed(producer, "\u{1b}]52;c;\(over)\u{07}")
        XCTAssertNil(producer.takeCopy())
    }

    func testTheLastCopyOfAFeedIsTakenAndAnEmptyOneClears() throws {
        let producer = try Self.producer()
        Self.feed(producer, "\u{1b}]52;c;YQ==\u{07}\u{1b}]52;c;Yg==\u{07}")
        XCTAssertEqual(producer.takeCopy(), "b")
        XCTAssertNil(producer.takeCopy(), "taken already")
        Self.feed(producer, "\u{1b}]52;c;YQ==\u{07}\u{1b}]52;c;/w==\u{07}")
        XCTAssertEqual(producer.takeCopy(), "a", "a copy not taken replaced the one before it")
        Self.feed(producer, "\u{1b}]52;c;YQ==\u{07}\u{1b}]52;c;\u{07}")
        XCTAssertEqual(producer.takeCopy(), "")
    }

    func testTakesNoCopyWhileCopiesArentAllowed() throws {
        let producer = try Self.producer()
        producer.allowCopies(false)
        Self.feed(producer, "\u{1b}]52;c;aGk=\u{07}")
        XCTAssertNil(producer.takeCopy())
        producer.allowCopies(true)
        Self.feed(producer, "\u{1b}]52;c;aGk=\u{07}")
        XCTAssertEqual(producer.takeCopy(), "hi")
    }

    /// A kitty clipboard protocol program hears whether its write was taken: plain text alone is, as on the desktop.
    func testAKittyClipboardProgramHearsWhetherItsWriteWasTaken() throws {
        let producer = try Self.producer()
        Self.feed(producer, Self.write + Self.ghostty + Self.commit)
        XCTAssertEqual(producer.takeCopy(), "Ghostty")
        XCTAssertEqual(Self.text(producer.takeReplies()), "\u{1b}]5522;type=write:status=DONE\u{1b}\\")

        let html = "\u{1b}]5522;type=wdata:mime=dGV4dC9odG1s;PGI+aGk8L2I+\u{1b}\\"
        for forms in [html, Self.ghostty + html] {
            Self.feed(producer, Self.write + forms + Self.commit)
            XCTAssertNil(producer.takeCopy())
            XCTAssertEqual(Self.text(producer.takeReplies()), "\u{1b}]5522;type=write:status=EPERM\u{1b}\\")
        }

        producer.allowCopies(false)
        Self.feed(producer, Self.write + Self.ghostty + Self.commit)
        XCTAssertNil(producer.takeCopy())
        XCTAssertEqual(Self.text(producer.takeReplies()), "\u{1b}]5522;type=write:status=EPERM\u{1b}\\")

        // A write of more than the limit is refused before it is gathered whole.
        producer.allowCopies(true)
        let over = Data(repeating: UInt8(ascii: "x"), count: HerdrPaneProducer.maxCopyBytes + 1).base64EncodedString()
        Self.feed(producer, Self.write + "\u{1b}]5522;type=wdata:mime=dGV4dC9wbGFpbg==;\(over)\u{1b}\\" + Self.commit)
        XCTAssertNil(producer.takeCopy())
        XCTAssertEqual(Self.text(producer.takeReplies()), "\u{1b}]5522;type=write:status=EFBIG\u{1b}\\")
    }

    /// A Herdr TUI pane's terminal takes no copy: Herdr sends a program's copy as a message of its own.
    func testATerminalThatTakesNoCopyDropsAProgramsCopy() throws {
        let producer = try HerdrPaneProducer(columns: 80, rows: 24)
        Self.feed(producer, "\u{1b}]52;c;aGk=\u{07}")
        XCTAssertNil(producer.takeCopy())
    }

    private static func producer() throws -> HerdrPaneProducer {
        try HerdrPaneProducer(columns: 80, rows: 24, images: false, answers: true, copies: true)
    }

    private static func feed(_ producer: HerdrPaneProducer, _ text: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(producer.feed(Array(text.utf8)), GHOSTTY_TERMINAL_PRODUCER_RESULT_OK, file: file, line: line)
    }

    private static func text(_ bytes: [UInt8]) -> String {
        String(decoding: bytes, as: UTF8.self)
    }
}
