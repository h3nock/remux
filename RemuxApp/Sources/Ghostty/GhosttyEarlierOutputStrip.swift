import SwiftUI

/// What the top of a terminal's history offers (`GhosttyManagedSurface.earlierOutput`).
enum GhosttyEarlierOutput: Equatable {
    /// Older output may be loaded: a person's scroll nearer the top than `lead` starts a load.
    case offered
    /// A load is on its way.
    case loading
    /// A load couldn't be done: none starts by itself until the terminal is attached again, but for a try a change of
    /// the terminal undid; a tap on the circle or a pull that brings it whole into view tries again.
    case failed

    /// How near the top of the history, in rows, a person's scroll starts a load, so the rows are in before the reader
    /// gets there.
    static let lead: UInt64 = 1_000
}

/// The strip above a terminal's oldest row while a load is on its way or one failed, which scrolls with its text
/// (`GhosttyPaneScrollContainerView`): the system's spinner at its middle while a load is on its way; after one failed,
/// a small glass circle, as "Latest Output"'s, that asks for it again, as does a pull that brings it whole into view.
/// It keeps its height as these come and go, so the rows below don't move. It gives way while a notice shows at the
/// screen's top, where it would draw under it.
struct GhosttyEarlierOutputStrip: View {
    let state: GhosttyEarlierOutput
    let isShown: Bool
    let load: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The strip's least height: a touch target's, as a pull-to-refresh spinner's room.
    static let height: CGFloat = 44

    var body: some View {
        ZStack {
            // The circle's room in every state: it grows with the text size, past the least height at the larger
            // accessibility sizes, and the strip keeps one height as the spinner and the circle come and go.
            retry
                .hidden()
                .accessibilityHidden(true)
            switch state {
            case .loading:
                ProgressView()
                    .accessibilityLabel("Loading Earlier Output")
                    .accessibilityIdentifier("terminal.earlierOutput")
            case .failed:
                retry
            case .offered:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, minHeight: Self.height)
        .opacity(isShown ? 1 : 0)
        // As "Latest Output" fades as it comes and goes, at once under Reduce Motion.
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: isShown)
        .allowsHitTesting(state == .failed && isShown)
        .accessibilityHidden(!isShown)
    }

    private var retry: some View {
        Button(action: load) {
            Image(systemName: "arrow.clockwise")
        }
        .buttonBorderShape(.circle)
        .modifier(GhosttyFloatingButtonStyle(shape: Circle()))
        .accessibilityLabel("Retry Loading Earlier Output")
        .accessibilityIdentifier("terminal.earlierOutput")
        // The circle is smaller than a touch target at the default text size, so the taps around it are its own.
        .background {
            Color.clear
                .frame(minWidth: Self.height, minHeight: Self.height)
                .contentShape(Rectangle())
                .onTapGesture(perform: load)
                .accessibilityHidden(true)
        }
    }
}
