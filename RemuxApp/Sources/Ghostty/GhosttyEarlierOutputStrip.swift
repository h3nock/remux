import SwiftUI

/// The control at the top of a terminal's history that loads older output (`GhosttyManagedSurface.earlierOutput`).
enum GhosttyEarlierOutput: Equatable {
    case offered
    /// A load is on its way.
    case loading
}

/// The strip above a terminal's oldest row, which scrolls with its text (`GhosttyPaneScrollContainerView`): "Load
/// Earlier Output" as the system's glass button, a capsule beside "Latest Output"'s circle. While a load is on its way
/// the same button stays, its arrow a spinner, so it keeps its place and width under the finger, and takes no tap.
struct GhosttyEarlierOutputStrip: View {
    let state: GhosttyEarlierOutput
    let load: () -> Void

    /// Room drawn above the strip and outside its height, so the glass's shadow isn't cut at the strip's top edge.
    static let overdraw: CGFloat = 24

    var body: some View {
        Button(action: load) {
            Label {
                Text("Load Earlier Output")
            } icon: {
                if state == .loading {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "arrow.up")
                }
            }
        }
        .buttonBorderShape(.capsule)
        // Regular is smaller than a 44 pt touch target at the default text size.
        .controlSize(.large)
        .modifier(GhosttyFloatingButtonStyle(shape: Capsule()))
        .allowsHitTesting(state == .offered)
        .accessibilityLabel(state == .loading ? "Loading Earlier Output" : "Load Earlier Output")
        .accessibilityIdentifier("terminal.earlierOutput")
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .padding(.top, Self.overdraw)
    }
}
