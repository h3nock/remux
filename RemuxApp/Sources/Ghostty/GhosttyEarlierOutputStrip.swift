import SwiftUI

/// What the top of a terminal's history offers (`GhosttyManagedSurface.earlierOutput`).
enum GhosttyEarlierOutput: Equatable {
    /// Older output may be loaded: a person's scroll that brings the strip above the oldest row into view starts a load.
    case offered
    /// A load is on its way.
    case loading
    /// A load didn't take the screen: none starts by itself until the terminal is attached again.
    case failed
}

/// The strip above a terminal's oldest row, which scrolls with its text (`GhosttyPaneScrollContainerView`): the system's
/// spinner at its middle while a load is on its way, nothing otherwise, at the same height either way, so the rows
/// below don't move as a load starts or ends. It gives way while a notice shows at the screen's top, where it would
/// draw under it.
struct GhosttyEarlierOutputStrip: View {
    let state: GhosttyEarlierOutput
    let isShown: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The strip's height: a touch target's, as a pull-to-refresh spinner's room.
    static let height: CGFloat = 44

    var body: some View {
        ZStack {
            if state == .loading {
                ProgressView()
                    .accessibilityLabel("Loading Earlier Output")
                    .accessibilityIdentifier("terminal.earlierOutput")
            }
        }
        .frame(maxWidth: .infinity, minHeight: Self.height)
        .opacity(isShown ? 1 : 0)
        // As "Latest Output" fades as it comes and goes, at once under Reduce Motion.
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: isShown)
        .allowsHitTesting(false)
        .accessibilityHidden(!isShown)
    }
}
