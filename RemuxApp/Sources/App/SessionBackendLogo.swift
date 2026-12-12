import SwiftUI

/// The mark of the program a session runs in, in place of a generic terminal icon, so a tmux and a Herdr
/// session with the same name are told apart at a glance: each kind's own icon, Herdr core's the desktop app's. Every
/// mark carries its own colors, on a tile edged by a one-pixel line, since the core's ivory tile has no edge of its own
/// on a light row.
struct SessionBackendLogo: View {
    let backend: SessionBackend
    var size: CGFloat = 30

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let tile = RoundedRectangle(cornerRadius: size * 7 / 30)
        Image(backend.logoAssetName)
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(width: size, height: size)
            .clipShape(tile)
            .overlay {
                tile.strokeBorder(RemuxAppPalette.separator, lineWidth: 1 / displayScale)
            }
            .accessibilityLabel(backend.kindName)
    }
}

extension SessionBackend {
    /// The kind's full name, where no icon shows which program it is: the filter's menu, the search prompt, and what
    /// VoiceOver says on a session's row. The Herdr TUI is named as such.
    var kindName: String {
        self == .herdr ? "Herdr TUI" : displayName
    }

    /// The word every session row leads its second line with: short, since the icon beside it already shows which
    /// program it is.
    var rowWord: String {
        switch self {
        case .tmux: "tmux"
        case .herdr: "TUI"
        case .herdrCore: "Core"
        }
    }

    /// A row's second line in one run: the kind's word, then its parts, between " · ".
    func rowLine(_ parts: [String]) -> String {
        ([rowWord] + parts).joined(separator: " · ")
    }
}

private extension SessionBackend {
    var logoAssetName: String {
        switch self {
        case .tmux: "SessionBackendTmux"
        case .herdr: "SessionBackendHerdr"
        case .herdrCore: "SessionBackendHerdrCore"
        }
    }
}
