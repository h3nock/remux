import UIKit

/// What `TerminalClipboard` needs of a pasteboard.
protocol TerminalPasteboard: AnyObject {
    var changeCount: Int { get }
    var string: String? { get set }
}

extension UIPasteboard: TerminalPasteboard {}

/// The iPhone clipboard as programs in a session's panes write it (OSC 52), one for the app, as the
/// clipboard is. As Herdr's client skips a write the clipboard already holds, a write of the bytes the last
/// one left there, untouched since, isn't written again: the same UTF-8, so a copy lands exactly as the program
/// sent it, not as text that only reads the same. The pasteboard's change count tells that without reading the
/// pasteboard, which iOS asks the user to allow when another app wrote it.
@MainActor
final class TerminalClipboard {
    static let general = TerminalClipboard(pasteboard: UIPasteboard.general)

    private let pasteboard: any TerminalPasteboard
    private var lastWrite: (text: String, changeCount: Int)?

    init(pasteboard: any TerminalPasteboard) {
        self.pasteboard = pasteboard
    }

    /// Puts `text` on the clipboard. False when the clipboard already held it from the last write. Setting
    /// the pasteboard's string has no failure to report.
    func write(_ text: String) -> Bool {
        if let lastWrite, lastWrite.text.utf8.elementsEqual(text.utf8), lastWrite.changeCount == pasteboard.changeCount {
            return false
        }
        pasteboard.string = text
        lastWrite = (text, pasteboard.changeCount)
        return true
    }
}
