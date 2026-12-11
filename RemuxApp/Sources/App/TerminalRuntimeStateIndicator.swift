import SwiftUI

/// A session's state as its row says it: the state's word in its colour, without a dot, so a dot on a row always
/// means an agent.
struct TerminalRuntimeStateIndicator: View {
    let state: TerminalRuntimeState

    private var presentation: TerminalRuntimeStatusPresentation {
        TerminalRuntimeStatusPresentation.projection(for: state)
    }

    var body: some View {
        text
    }

    /// The word alone, to end a row's line with.
    var text: Text {
        Text(presentation.label)
            .font(.caption.weight(.medium))
            .foregroundStyle(color)
    }

    private var color: Color {
        switch presentation.tone {
        case .connecting:
            .blue
        case .reconnecting:
            .orange
        case .connected:
            Color(uiColor: .remuxConnectedStatus)
        case .disconnected:
            .red
        }
    }
}

private extension UIColor {
    static let remuxConnectedStatus = UIColor { traits in
        switch traits.userInterfaceStyle {
        case .dark:
            UIColor(red: 0.43, green: 0.89, blue: 0.66, alpha: 1.0)
        default:
            .systemGreen
        }
    }
}
