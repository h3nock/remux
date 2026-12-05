import Foundation
import GhosttyKit

/// One reference to a Herdr pane's terminal, for the renderer that draws it. The engine's producer
/// writes the terminal; producer, this reference and the renderer's surface may be freed in any order
/// (ghostty.h), so a renderer can outlive the pane it showed.
final class HerdrRetainedTerminal: RetainedGhosttyTerminal, @unchecked Sendable {
    /// Immutable, and released exactly once, when the last holder lets go.
    let handle: ghostty_terminal_t

    fileprivate init(handle: ghostty_terminal_t) {
        self.handle = handle
    }

    deinit {
        ghostty_terminal_release(handle)
    }
}

/// A renderer surface registered with the engine. GhosttyKit lets `terminal_changed` run on the
/// engine's thread; the registration fence guarantees no call is in progress once the surface is
/// unregistered, before the main thread frees it.
struct HerdrRendererSurface: Equatable, @unchecked Sendable {
    let handle: ghostty_terminal_surface_t
}

/// What the engine needs of a pane's terminal producer. Its only caller is the engine, which
/// serializes every call as GhosttyKit requires.
protocol HerdrPaneProducing: AnyObject {
    func retainTerminal() throws -> HerdrRetainedTerminal
    /// What the terminal wrote back to the program since the last take; always empty for a terminal that doesn't
    /// answer.
    func takeReplies() -> [UInt8]
    /// Whether the next feeds take a program's copy, for a terminal that takes copies.
    func allowCopies(_ allowed: Bool)
    /// The text a program copied last since the last take; nil when none was taken.
    func takeCopy() -> String?
    func feed(_ bytes: [UInt8]) -> ghostty_terminal_producer_result_e
    func resizeAndFeed(
        columns: UInt16,
        rows: UInt16,
        cellWidthPx: UInt32,
        cellHeightPx: UInt32,
        bytes: [UInt8]
    ) -> ghostty_terminal_producer_result_e
    func resize(
        columns: UInt16,
        rows: UInt16,
        cellWidthPx: UInt32,
        cellHeightPx: UInt32
    ) -> ghostty_terminal_producer_result_e
}

/// One Herdr pane's terminal producer, on GhosttyKit.
final class HerdrPaneProducer: HerdrPaneProducing {
    enum Failure: Error, Equatable {
        case create(ghostty_terminal_producer_result_e)
        case retain(ghostty_terminal_producer_result_e)
    }

    /// The most bytes of text a program's copy may hold, as the desktop takes it (app `vt.rs` `MAX_CLIPBOARD_BYTES`).
    static let maxCopyBytes = 1 << 20

    /// What the terminal gives the host during the producer's calls, until taken.
    private final class Host {
        var replies: [UInt8] = []
        var allowsCopies = true
        var copy: String?
    }

    private let producer: ghostty_terminal_producer_t
    private let host = Host()

    /// A terminal of `columns` × `rows` that keeps up to `scrollbackBytes` bytes of history. The Herdr TUI's
    /// panes keep none: Herdr holds a pane's history on the server and sends only what is on screen.
    ///
    /// `images`: whether it takes kitty graphics; without them it keeps no images and answers no image query, as a
    /// terminal without the protocol does. `answers`: whether it answers the program's queries; its replies are kept
    /// for `takeReplies()`, since GhosttyKit writes them inside the call that fed or resized the terminal, under its
    /// lock (`ghostty_terminal_producer_write_cb`). `copies`: whether it takes what a program copies (OSC 52), as
    /// `copiedText` judges it, for `takeCopy()` the same way; without it a program's copy is dropped.
    init(
        columns: UInt16,
        rows: UInt16,
        scrollbackBytes: Int = 0,
        images: Bool = true,
        answers: Bool = false,
        copies: Bool = false
    ) throws(Failure) {
        var config = ghostty_terminal_producer_config_new()
        config.columns = columns
        config.rows = rows
        config.max_scrollback = scrollbackBytes
        config.kitty_graphics = images
        // The producer keeps `host`, and GhosttyKit calls back only during the producer's own calls.
        config.userdata = Unmanaged.passUnretained(host).toOpaque()
        if answers {
            config.write = { userdata, bytes, count in
                guard let userdata, let bytes else { return }
                Unmanaged<Host>.fromOpaque(userdata).takeUnretainedValue().replies
                    .append(contentsOf: UnsafeBufferPointer(start: bytes, count: count))
            }
        }
        if copies {
            config.clipboard_write = { userdata, location, forms, count in
                guard let userdata else { return false }
                let host = Unmanaged<Host>.fromOpaque(userdata).takeUnretainedValue()
                guard host.allowsCopies,
                      let text = HerdrPaneProducer.copiedText(
                          location: location, forms: UnsafeBufferPointer(start: forms, count: count)
                      )
                else { return false }
                // The last copy of a feed is the one the clipboard gets.
                host.copy = text
                return true
            }
            config.clipboard_write_max_bytes = Self.maxCopyBytes
        }
        var created: ghostty_terminal_producer_t?
        let result = ghostty_terminal_producer_new(&config, &created)
        guard result == GHOSTTY_TERMINAL_PRODUCER_RESULT_OK, let created else {
            throw .create(result)
        }
        producer = created
    }

    deinit {
        ghostty_terminal_producer_free(producer)
    }

    /// A program's write to a clipboard as the desktop takes it (app `vt.rs` `on_clipboard_write`): to the standard
    /// clipboard, as one form of `text/plain` holding at most `maxCopyBytes` of UTF-8, or none, which clears it.
    /// Nil for any other write.
    static func copiedText(
        location: ghostty_clipboard_e,
        forms: UnsafeBufferPointer<ghostty_terminal_producer_clipboard_content_s>
    ) -> String? {
        guard location == GHOSTTY_CLIPBOARD_STANDARD else { return nil }
        guard let form = forms.first else { return "" }
        guard forms.count == 1, form.data_len <= maxCopyBytes,
              UnsafeRawBufferPointer(start: form.mime, count: form.mime_len).elementsEqual("text/plain".utf8)
        else { return nil }
        return String(validating: UnsafeBufferPointer(start: form.data, count: form.data_len), as: UTF8.self)
    }

    func takeReplies() -> [UInt8] {
        let taken = host.replies
        host.replies = []
        return taken
    }

    func allowCopies(_ allowed: Bool) {
        host.allowsCopies = allowed
    }

    func takeCopy() -> String? {
        defer { host.copy = nil }
        return host.copy
    }

    func retainTerminal() throws(Failure) -> HerdrRetainedTerminal {
        var terminal: ghostty_terminal_t?
        let result = ghostty_terminal_producer_retain_terminal(producer, &terminal)
        guard result == GHOSTTY_TERMINAL_PRODUCER_RESULT_OK, let terminal else {
            throw .retain(result)
        }
        return HerdrRetainedTerminal(handle: terminal)
    }

    func feed(_ bytes: [UInt8]) -> ghostty_terminal_producer_result_e {
        bytes.withUnsafeBufferPointer { buffer in
            ghostty_terminal_producer_feed(producer, buffer.baseAddress, buffer.count)
        }
    }

    /// The new size and the content written for it, under one hold of the terminal lock, so a
    /// renderer never draws the resized terminal before its repaint.
    func resizeAndFeed(
        columns: UInt16,
        rows: UInt16,
        cellWidthPx: UInt32,
        cellHeightPx: UInt32,
        bytes: [UInt8]
    ) -> ghostty_terminal_producer_result_e {
        bytes.withUnsafeBufferPointer { buffer in
            ghostty_terminal_producer_resize_and_feed(
                producer, columns, rows, cellWidthPx, cellHeightPx, buffer.baseAddress, buffer.count
            )
        }
    }

    func resize(
        columns: UInt16,
        rows: UInt16,
        cellWidthPx: UInt32,
        cellHeightPx: UInt32
    ) -> ghostty_terminal_producer_result_e {
        ghostty_terminal_producer_resize(producer, columns, rows, cellWidthPx, cellHeightPx)
    }
}
