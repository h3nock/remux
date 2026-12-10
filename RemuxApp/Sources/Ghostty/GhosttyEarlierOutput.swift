import SwiftUI

/// What the top of a terminal's history offers (`GhosttyManagedSurface.earlierOutput`).
enum GhosttyEarlierOutput: Equatable {
    /// Older output may be loaded: a person's scroll nearer the top than `lead` starts a load.
    case offered
    /// A load is on its way.
    case loading
    /// A load couldn't be done: none starts by itself until the terminal is attached again, but for a try a change of
    /// the terminal undid; a tap on the circle or a pull past the top tries again.
    case failed

    /// How near the top of the history, in rows, a person's scroll starts a load, so the rows are in before the reader
    /// gets there.
    static let lead: UInt64 = 1_000
}

/// Over the top of a terminal's history while its oldest row is on screen (`GhosttySurfaceScreen`), as "Latest Output"
/// is over its bottom, and the same round button: the system's spinner in it while older output is on its way; after a
/// load failed, its arrow asks for it again, as a pull past the top does. One circle, its glyph changing in place.
struct GhosttyEarlierOutputButton: View {
    let state: GhosttyEarlierOutput
    let retry: () -> Void

    var body: some View {
        let isLoading = state == .loading
        Button(action: retry) {
            Label {
                Text(isLoading ? "Loading Earlier Output" : "Retry Loading Earlier Output")
            } icon: {
                // The arrow keeps the circle's size, which grows with the text size, while the spinner shows in its
                // place.
                Image(systemName: "arrow.clockwise")
                    .opacity(isLoading ? 0 : 1)
                    .overlay {
                        if isLoading { ProgressView().controlSize(.regular) }
                    }
            }
        }
        .labelStyle(.iconOnly)
        .buttonBorderShape(.circle)
        // Regular is smaller than a 44 pt touch target at the default text size.
        .controlSize(.large)
        .modifier(GhosttyFloatingButtonStyle(shape: Circle()))
        // While a load is on its way, the circle only shows it: not a button, its touches the terminal's.
        .allowsHitTesting(!isLoading)
        .accessibilityRemoveTraits(isLoading ? .isButton : [])
        .accessibilityIdentifier("terminal.earlierOutput")
    }
}
