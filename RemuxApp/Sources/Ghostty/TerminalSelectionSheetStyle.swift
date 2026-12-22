import SwiftUI
import UIKit

enum TerminalSelectionSheetPalette {
    static let row = Color(uiColor: .secondarySystemFill)
    static let stroke = Color.primary.opacity(0.12)
    static let controlFill = Color(uiColor: .secondarySystemFill)
    static let controlPressedFill = Color.primary.opacity(0.08)
    static let controlGroupGlassTint = Color.primary.opacity(0.035)
    static let primary = Color.primary.opacity(0.92)
    static let secondary = Color.secondary
    static let tertiary = Color.secondary.opacity(0.56)
    static let selectedStroke = RemuxAccent.selectedStroke
}

/// Selector-sheet layout below the system navigation bar. The sheet's height
/// detent is the measured navigation bar height plus this fixed chrome plus
/// the content's bounded height.
enum TerminalSelectionSheetLayout {
    static let horizontalContentPadding: CGFloat = 16

    /// Standard iPhone sheet detents place root content eight points below
    /// the native navigation bar. Custom-height detents don't inherit that
    /// inset, so fitted selectors supply the same boundary explicitly.
    static let navigationToContextSpacing: CGFloat = 8
    static let contextHeight: CGFloat = 16
    /// The window sheet's group picker, in place of the context line.
    static let groupPickerHeight: CGFloat = 34
    static let contextToContentSpacing: CGFloat = 12
    static let contentToActionsSpacing: CGFloat = 16
    static let actionBarHeight: CGFloat = 44
    static let actionsBottomPadding: CGFloat = 8
    /// Under the content of a sheet without actions: what the actions have under them, so the sheet ends as the
    /// sheets with actions do.
    static let contentBottomPadding: CGFloat = actionsBottomPadding

    @MainActor
    static func nativeNavigationBarHeight(width: CGFloat) -> CGFloat {
        UINavigationBar().sizeThatFits(
            CGSize(width: width, height: .greatestFiniteMagnitude)
        ).height
    }

    /// Everything but the content; `hasActions` false for a sheet without a row of actions, whose content takes
    /// that room.
    static func fixedChromeHeight(
        navigationBarHeight: CGFloat,
        headerHeight: CGFloat = contextHeight,
        hasActions: Bool
    ) -> CGFloat {
        max(0, navigationBarHeight)
            + navigationToContextSpacing + headerHeight + contextToContentSpacing
            + (hasActions ? contentToActionsSpacing + actionBarHeight + actionsBottomPadding : contentBottomPadding)
    }

    static func maximumContentHeight(
        availableHeight: CGFloat,
        navigationBarHeight: CGFloat,
        headerHeight: CGFloat = contextHeight,
        hasActions: Bool
    ) -> CGFloat {
        guard availableHeight.isFinite else { return 0 }
        return max(
            0,
            availableHeight - fixedChromeHeight(
                navigationBarHeight: navigationBarHeight,
                headerHeight: headerHeight,
                hasActions: hasActions
            )
        )
    }

    static func sheetHeight(
        contentHeight: CGFloat,
        navigationBarHeight: CGFloat,
        headerHeight: CGFloat = contextHeight,
        hasActions: Bool
    ) -> CGFloat {
        fixedChromeHeight(navigationBarHeight: navigationBarHeight, headerHeight: headerHeight, hasActions: hasActions)
            + max(0, contentHeight)
    }

    static func contentWidth(availableWidth: CGFloat) -> CGFloat {
        guard availableWidth.isFinite else { return 1 }
        return max(1, availableWidth - horizontalContentPadding * 2)
    }
}

// Existing non-selector sheets keep their established palette name and styling.
typealias GhosttySheetPalette = TerminalSelectionSheetPalette

struct TerminalSelectionSheetContextLabel: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(TerminalSelectionSheetPalette.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: TerminalSelectionSheetLayout.contextHeight)
    }
}

extension EnvironmentValues {
    /// Where a selector sheet reports the height its navigation bar really takes.
    @Entry var selectionSheetBarHeight: Binding<CGFloat>?
}

/// Shared selector anatomy below a native navigation bar: a header, the context line unless a sheet
/// has its own, then the content and the actions; a sheet without actions gives their room to its content.
struct TerminalSelectionSheetContent<Header: View, Content: View, Actions: View>: View {
    @Environment(\.selectionSheetBarHeight) private var barHeight
    let header: Header
    let content: Content
    let actions: Actions
    let hasActions: Bool

    init(
        hasActions: Bool,
        @ViewBuilder header: () -> Header,
        @ViewBuilder content: () -> Content,
        @ViewBuilder actions: () -> Actions
    ) {
        self.hasActions = hasActions
        self.header = header()
        self.content = content()
        self.actions = actions()
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: TerminalSelectionSheetLayout.contextToContentSpacing) {
                header
                    .padding(
                        .horizontal,
                        TerminalSelectionSheetLayout.horizontalContentPadding
                    )

                // Content that scrolls takes the height its sheet has; other content has its own.
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

            if hasActions {
                actions
                    .padding(
                        .horizontal,
                        TerminalSelectionSheetLayout.horizontalContentPadding
                    )
                    .frame(maxWidth: .infinity)
                    .frame(height: TerminalSelectionSheetLayout.actionBarHeight)
                    .padding(.top, TerminalSelectionSheetLayout.contentToActionsSpacing)
                    .padding(.bottom, TerminalSelectionSheetLayout.actionsBottomPadding)
            }
        }
        .padding(.top, TerminalSelectionSheetLayout.navigationToContextSpacing)
        .padding(.bottom, hasActions ? 0 : TerminalSelectionSheetLayout.contentBottomPadding)
        // The sheet's own height, so content that doesn't fit yet can't move what is measured.
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { height in
            if height > 0 { barHeight?.wrappedValue = height }
        }
    }
}

extension TerminalSelectionSheetContent where Header == TerminalSelectionSheetContextLabel {
    init(
        context: String,
        hasActions: Bool,
        @ViewBuilder content: () -> Content,
        @ViewBuilder actions: () -> Actions
    ) {
        self.init(
            hasActions: hasActions,
            header: { TerminalSelectionSheetContextLabel(text: context) },
            content: content,
            actions: actions
        )
    }
}

struct TerminalSelectionSheetActionButton: View {
    let title: String
    let systemName: String
    let accessibilityIdentifier: String
    let action: (() -> Void)?

    var body: some View {
        let button = Button {
            Haptic.tap()
            action?()
        } label: {
            Label(title, systemImage: systemName)
                .font(.body.weight(.semibold))
                .foregroundStyle(TerminalSelectionSheetPalette.primary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityIdentifier(accessibilityIdentifier)
        .disabled(action == nil)

        if #available(iOS 26.0, *) {
            button
                .buttonStyle(.glass)
                .buttonSizing(.flexible)
                .controlSize(.regular)
        } else {
            button
                .buttonStyle(.bordered)
                .controlSize(.regular)
        }
    }
}

/// Fades a scroll view's content out at an edge it continues past, so a cut row reads as more to
/// scroll to rather than as an edge.
private struct TerminalSelectionSheetScrollFades: ViewModifier {
    private struct Edges: Equatable {
        var top = false
        var bottom = false
    }

    private static let length: CGFloat = 20

    @State private var continues = Edges()

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: Edges.self) { geometry in
                Edges(
                    top: geometry.contentOffset.y + geometry.contentInsets.top > 1,
                    bottom: geometry.contentOffset.y + geometry.containerSize.height
                        - geometry.contentInsets.bottom < geometry.contentSize.height - 1
                )
            } action: { _, edges in
                continues = edges
            }
            .mask {
                VStack(spacing: 0) {
                    LinearGradient(
                        colors: [continues.top ? .clear : .black, .black],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: Self.length)
                    Color.black
                    LinearGradient(
                        colors: [.black, continues.bottom ? .clear : .black],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: Self.length)
                }
            }
            .animation(.easeOut(duration: 0.15), value: continues)
    }
}

extension View {
    func terminalSelectionSheetScrollFades() -> some View {
        modifier(TerminalSelectionSheetScrollFades())
    }

    @ViewBuilder
    func terminalSelectionSheetControlGroupSurface() -> some View {
        let shape = Capsule()

        if #available(iOS 26.0, *) {
            self
                .clipShape(shape)
                .glassEffect(
                    .regular
                        .tint(TerminalSelectionSheetPalette.controlGroupGlassTint)
                        .interactive(),
                    in: shape
                )
                .overlay {
                    shape.strokeBorder(
                        TerminalSelectionSheetPalette.stroke,
                        lineWidth: 0.75
                    )
                }
        } else {
            self
                .background(TerminalSelectionSheetPalette.controlFill, in: shape)
                .clipShape(shape)
                .overlay {
                    shape.strokeBorder(
                        TerminalSelectionSheetPalette.stroke,
                        lineWidth: 1
                    )
                }
        }
    }
}
