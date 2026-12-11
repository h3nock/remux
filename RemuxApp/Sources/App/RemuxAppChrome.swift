import SwiftUI
import UIKit

enum RemuxAppPalette {
    static let background = Color(uiColor: .remuxAppBackground)
    static let rowSurface = Color(uiColor: .remuxAppRowSurface)
    static let selectedRowSurface = Color(uiColor: .remuxAppSelectedRowSurface)
    static let separator = Color(uiColor: .remuxAppSeparator)
    static let sectionHeader = Color(uiColor: .remuxAppSectionHeader)
    static let rowIconForeground = Color(uiColor: .remuxAppRowIconForeground)
    static let rowIconSurface = Color(uiColor: .remuxAppRowIconSurface)
}

typealias LibraryHomePalette = RemuxAppPalette

/// The app's accent, the same in every terminal theme: a theme sets only the terminal's colours and whether
/// the chrome around it is light or dark.
enum RemuxAccent {
    static let fill = Color.accentColor
    /// Text and glyphs drawn on `fill`.
    static let onFill = Color.white

    static let selectedFill = fill.opacity(0.18)
    static let selectedStroke = fill.opacity(0.76)

    /// `fill` for UIKit: the app's named accent colour, or the system blue `Color.accentColor` is without one.
    static let uiFill = UIColor(named: "AccentColor") ?? .systemBlue
    static let uiOnFill = UIColor.white
}

extension UIApplication {
    /// The system's minimum side margin of the app's window, as its root view controller reports it, or nil before it
    /// has one. In portrait it's what a sheet's navigation bar buttons sit on too: 20 pt on the widest iPhones, 16 on
    /// the others. In landscape the window's is 16 while a sheet's stays 20. SwiftUI has no reading of either. The app
    /// has one scene, so its key window is the one showing.
    @MainActor
    var systemSideMargin: CGFloat? {
        let scenes = connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let window = scene?.windows.first(where: \.isKeyWindow) ?? scene?.windows.first
        guard let margin = window?.rootViewController?.systemMinimumLayoutMargins.leading, margin > 0 else { return nil }
        return margin
    }
}

extension View {
    func remuxAppListRowSurface() -> some View {
        listRowBackground(RemuxAppPalette.rowSurface)
            .listRowSeparatorTint(RemuxAppPalette.separator)
    }

    func remuxAppGroupedScrollBackground() -> some View {
        scrollContentBackground(.hidden)
            .background(RemuxAppPalette.background.ignoresSafeArea())
    }

    @ViewBuilder
    func remuxSheetPresentationBackground() -> some View {
        if #available(iOS 26.0, *) {
            self
        } else {
            presentationBackground(.regularMaterial)
        }
    }

    func libraryHomeListRowSurface() -> some View {
        remuxAppListRowSurface()
    }

    func libraryHomeGroupedScrollBackground() -> some View {
        remuxAppGroupedScrollBackground()
    }

    /// A list row's second line: at most `lines` lines, and as many as it needs at accessibility text sizes, where it
    /// no longer fits.
    func rowLineLimit(_ lines: Int) -> some View {
        modifier(RowLineLimit(lines: lines))
    }
}

private struct RowLineLimit: ViewModifier {
    let lines: Int

    @Environment(\.dynamicTypeSize) private var typeSize

    func body(content: Content) -> some View {
        content.lineLimit(typeSize.isAccessibilitySize ? nil : lines)
    }
}

private extension UIColor {
    static let remuxAppBackground = UIColor { traits in
        switch traits.userInterfaceStyle {
        case .dark:
            UIColor(red: 0.15, green: 0.17, blue: 0.21, alpha: 1.0)
        default:
            .systemGroupedBackground
        }
    }

    static let remuxAppRowSurface = UIColor { traits in
        switch traits.userInterfaceStyle {
        case .dark:
            UIColor(red: 0.21, green: 0.23, blue: 0.28, alpha: 1.0)
        default:
            .secondarySystemGroupedBackground
        }
    }

    /// A row while selected, as iOS fills one: its grey in light, and in dark the same lightening it gives its own
    /// rows, laid over this row surface.
    static let remuxAppSelectedRowSurface = UIColor { traits in
        switch traits.userInterfaceStyle {
        case .dark:
            UIColor(red: 0.318, green: 0.333, blue: 0.373, alpha: 1.0)
        default:
            .systemGray4
        }
    }

    static let remuxAppSeparator = UIColor { traits in
        switch traits.userInterfaceStyle {
        case .dark:
            UIColor.white.withAlphaComponent(0.08)
        default:
            .separator
        }
    }

    static let remuxAppSectionHeader = UIColor { traits in
        switch traits.userInterfaceStyle {
        case .dark:
            UIColor(red: 0.72, green: 0.74, blue: 0.80, alpha: 1.0)
        default:
            .secondaryLabel
        }
    }

    static let remuxAppRowIconForeground = UIColor { traits in
        switch traits.userInterfaceStyle {
        case .dark:
            UIColor(red: 0.79, green: 0.83, blue: 0.91, alpha: 1.0)
        default:
            .secondaryLabel
        }
    }

    static let remuxAppRowIconSurface = UIColor { traits in
        switch traits.userInterfaceStyle {
        case .dark:
            UIColor.white.withAlphaComponent(0.07)
        default:
            .tertiarySystemFill
        }
    }
}

extension View {
    /// Before iOS 26, the subtitle goes in a two-line title view.
    @ViewBuilder
    func navigationTitle(_ title: String, withSubtitle subtitle: String) -> some View {
        if #available(iOS 26.0, *) {
            navigationTitle(title)
                .navigationSubtitle(subtitle)
        } else {
            navigationTitle(title)
                .toolbar {
                    ToolbarItem(placement: .principal) {
                        VStack(spacing: 0) {
                            Text(title)
                                .font(.headline)
                            Text(subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
        }
    }
}
