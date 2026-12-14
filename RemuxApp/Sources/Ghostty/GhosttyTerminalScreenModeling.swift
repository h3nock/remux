import CoreGraphics
import Foundation
import GhosttyKit

enum GhosttyTerminalActionOutcome: Equatable, Sendable {
    case queued
    case missingTarget(GhosttyTerminalActionMissingTarget)

    var isHandled: Bool {
        switch self {
        case .queued:
            true
        case .missingTarget:
            false
        }
    }

    var isQueued: Bool {
        self == .queued
    }
}

struct GhosttyTerminalCommandFailureEvent: Equatable {
    let token: UInt64
    let message: String
}

/// The status overlay's notice: a failed command, which is also an event the screen reacts to once, or
/// something a program did that the user should know, such as a copy. The overlay shows one at a time,
/// for its time, until a newer one replaces it.
@MainActor
final class GhosttyTerminalNotice {
    /// How long a failure stays on screen.
    nonisolated static let failureDuration: Duration = .seconds(4)

    private struct Shown {
        let token: UInt64
        let message: String
        let isFailure: Bool
    }

    private(set) var event: GhosttyTerminalCommandFailureEvent?
    private var shown: Shown?
    private var lastToken: UInt64 = 0
    private let onChange: () -> Void

    init(onChange: @escaping () -> Void) {
        self.onChange = onChange
    }

    var failureMessage: String? {
        shown.flatMap { $0.isFailure ? $0.message : nil }
    }

    var informationMessage: String? {
        shown.flatMap { $0.isFailure ? nil : $0.message }
    }

    func presentFailure(_ message: String) {
        let token = show(message, isFailure: true, for: Self.failureDuration)
        event = GhosttyTerminalCommandFailureEvent(token: token, message: message)
        onChange()
    }

    func presentInformation(_ message: String, for duration: Duration) {
        show(message, isFailure: false, for: duration)
        onChange()
    }

    @discardableResult
    private func show(_ message: String, isFailure: Bool, for duration: Duration) -> UInt64 {
        lastToken &+= 1
        let token = lastToken
        shown = Shown(token: token, message: message, isFailure: isFailure)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: duration)
            guard let self, self.shown?.token == token else { return }
            self.shown = nil
            self.onChange()
        }
        return token
    }
}

enum GhosttyAppLifecyclePhase: Equatable {
    case active
    case inactive
    case background
}

@MainActor
protocol GhosttyTerminalRenderingModeling: ObservableObject {
    var terminalScreenPresentationProjection: GhosttyTerminalScreenPresentationProjection { get }
    var terminalInteractionProjection: GhosttyTerminalInteractionProjection { get }
    var terminalManagedSurfaceLookup: GhosttyManagedSurfaceLookup { get }
    var commandFailureEvent: GhosttyTerminalCommandFailureEvent? { get }
    var stateTraceLabel: String { get }

    func prepareInitialViewport(
        size: CGSize,
        scale: CGFloat,
        claimActiveViewport: Bool
    )

    /// The area above the software keyboard while the terminal holds it, or nil when the keyboard is
    /// down. A backend that can resize a full-screen program to it does (slide-then-swap).
    func updateKeyboardViewport(_ request: GhosttyKeyboardViewportRequest?)

    /// Whether something presented over the terminal keeps it from being read: a sheet, a preview or a picker. A
    /// backend that shares what a person has read (Herdr core's `herdr.seen`) doesn't count it read under one.
    func setTerminalCovered(_ covered: Bool)

    /// Whether a grid taller than the terminal's area shows where its cursor is, as the terminal shows above the
    /// keyboard (`GhosttyKeyboardSlide`), rather than from its top row down.
    var slidesTallerGrid: Bool { get }
}

/// The area above the software keyboard.
struct GhosttyKeyboardViewportRequest: Equatable {
    let size: CGSize
    let scale: CGFloat
}

extension GhosttyTerminalRenderingModeling {
    func prepareInitialViewport(size: CGSize, scale: CGFloat) {
        prepareInitialViewport(
            size: size,
            scale: scale,
            claimActiveViewport: false
        )
    }

    func setTerminalCovered(_ covered: Bool) {}

    var slidesTallerGrid: Bool { false }
}

@MainActor
protocol GhosttyTerminalInputModeling: ObservableObject {
    /// The surface the focused input operations reach now, by the same checks they make; nil while
    /// they would refuse input. The keyboard's unfinished composition belongs to it.
    var focusedInputSurfaceID: UUID? { get }

    @discardableResult
    func sendInputToFocusedSurface(_ text: String) -> FocusedTerminalInputSubmissionResult

    /// Brings the focused pane back from its history to its live rows, as typing into it would.
    func returnFocusedPaneToLiveRows()

    /// Whether the screen offers "Latest Output", the way back to the focused pane's live rows, as the person reads its
    /// history on the phone toward them.
    var offersLatestOutput: Bool { get }

    /// Takes the focused pane to its live rows, as "Latest Output" does: with a scroll's animation, or at once.
    func scrollFocusedPaneToLiveRows(animated: Bool)

    /// Loads older output into the focused pane's history, while its session offers a load there and none is on its
    /// way: the terminal's accessibility action, for a person who doesn't scroll the history to its top. Nil otherwise.
    var loadFocusedPaneEarlierOutput: (() -> Void)? { get }

    @discardableResult
    func sendPasteToFocusedSurface(_ text: String) -> FocusedTerminalInputSubmissionResult

    @discardableResult
    func sendPaste(_ text: String, to surfaceID: UUID) -> FocusedTerminalInputSubmissionResult

    func sendPasteAwaitingCommandCompletion(_ text: String, to surfaceID: UUID) async -> Bool

    @discardableResult
    func sendKeyEvent(
        _ event: GhosttySurfaceKeyEvent,
        to surfaceID: UUID
    ) -> FocusedTerminalInputSubmissionResult

    func sendKeyEventAwaitingCommandCompletion(
        _ event: GhosttySurfaceKeyEvent,
        to surfaceID: UUID
    ) async -> Bool

    @discardableResult
    func sendKeyEventToFocusedSurface(_ event: GhosttySurfaceKeyEvent) -> FocusedTerminalInputSubmissionResult

    func isMouseCaptured(for surfaceID: UUID) -> Bool

    @discardableResult
    func sendMouseButton(
        to surfaceID: UUID,
        _ event: GhosttySurfaceMouseButtonEvent
    ) -> GhosttyMouseInputSubmissionOutcome

    @discardableResult
    func sendMousePosition(
        to surfaceID: UUID,
        _ position: CGPoint,
        mods: GhosttySurfaceKeyEvent.Mods
    ) -> GhosttyMouseInputSubmissionOutcome

    @discardableResult
    func sendMouseScroll(
        to surfaceID: UUID,
        _ event: GhosttySurfaceMouseScrollEvent
    ) -> GhosttyMouseInputSubmissionOutcome

    /// The text the pane's selection copies, from wherever the backend keeps the pane's history; nil
    /// when there is none to copy.
    /// Optional menu inspection is quiet; an explicit Copy keeps its normal failure notice.
    func selectedText(in surfaceID: UUID, reportResult: Bool) async -> String?

    /// Grows a long-press selection to the backend's visible link regions when it knows more.
    /// True authorizes destination inspection. False means incomplete, failed or stale; a valid
    /// visible expansion can still have been applied for Copy, so refresh selection geometry either way.
    func completeLinkSelection(
        in surfaceID: UUID,
        at point: CGPoint,
        selected: GhosttyLongPressSelection
    ) async -> Bool
}

extension GhosttyTerminalInputModeling {
    func selectedText(in surfaceID: UUID) async -> String? {
        await selectedText(in: surfaceID, reportResult: true)
    }

    var offersLatestOutput: Bool { false }

    var loadFocusedPaneEarlierOutput: (() -> Void)? { nil }

    func scrollFocusedPaneToLiveRows(animated: Bool) {
        returnFocusedPaneToLiveRows()
    }
}

/// What a long-press selected from a pane's terminal.
enum GhosttyLongPressSelection: Equatable, Sendable {
    /// An OSC 8 link, whose id marks every cell of it, so the terminal has all of it.
    case explicitLink
    /// Text the terminal's link patterns matched.
    case link
    /// The word at the press, where no link matched.
    case word
}

@MainActor
protocol GhosttyTerminalActionModeling: ObservableObject {
    func reclaimActiveTmuxViewport()

    func claimActiveTmuxViewportIfNeeded()

    func refreshPaneMetadata(inTopLevel id: UUID)

    @discardableResult
    func focusPane(_ id: UUID) -> GhosttyTerminalActionOutcome

    @discardableResult
    func focusTopLevel(_ id: UUID) -> GhosttyTerminalActionOutcome

    @discardableResult
    func focusAdjacentTopLevel(
        _ direction: GhosttyRuntimeSelectionDirection
    ) -> GhosttyTerminalActionOutcome

    /// `group`, when the backend groups its top-levels, is the group the window sheet shows.
    @discardableResult
    func createTopLevel(inGroup group: UUID?) -> GhosttyTerminalActionOutcome

    /// A new group, as a Herdr workspace, made from `group`, the group the window sheet shows.
    @discardableResult
    func createTopLevelGroup(from group: UUID?) -> GhosttyTerminalActionOutcome

    @discardableResult
    func splitFocusedPane(
        _ direction: ghostty_action_split_direction_e
    ) -> GhosttyTerminalActionOutcome

    @discardableResult
    func setFocusedPaneZoomed(_ zoomed: Bool) -> GhosttyTerminalActionOutcome

    @discardableResult
    func closePane(_ id: UUID) -> GhosttyTerminalActionOutcome

    @discardableResult
    func closeTopLevel(_ id: UUID) -> GhosttyTerminalActionOutcome

    /// Rename is offered only for projections with a rename field.
    @discardableResult
    func renameTopLevel(_ id: UUID, to name: String) -> Bool

    @discardableResult
    func renamePane(_ id: UUID, to name: String) -> Bool

    /// A close the backend's server asked the user to confirm, as Herdr's asks before a close that would
    /// close a worktree group, until the user answers it (`answerAskedCloseConfirmation(agreed:)`).
    var askedCloseConfirmation: GhosttyCloseConfirmation? { get }

    func answerAskedCloseConfirmation(agreed: Bool)

    // MARK: Topology action interaction effects

    func createTopLevelInteractionEffect() -> GhosttyTopologyActionInteractionEffect
    func splitFocusedPaneInteractionEffect() -> GhosttyTopologyActionInteractionEffect
    func closeTopLevelInteractionEffect(_ id: UUID) -> GhosttyTopologyActionInteractionEffect
    func closePaneInteractionEffect(
        _ id: UUID,
        inTopLevel topLevelID: UUID
    ) -> GhosttyTopologyActionInteractionEffect

    // MARK: Topology action capabilities

    /// Whether the backend makes, splits, zooms and closes; the selection sheets leave out what it doesn't, as they
    /// leave out Find (`TerminalFindModeling.canFindInPane`).
    var canCreateTopLevel: Bool { get }
    var canSplitPane: Bool { get }
    var canZoomPane: Bool { get }
    var canCloseTopLevel: Bool { get }
    var canClosePane: Bool { get }
}

extension GhosttyTerminalActionModeling {
    var canCreateTopLevel: Bool { true }
    var canSplitPane: Bool { true }
    var canZoomPane: Bool { true }
    var canCloseTopLevel: Bool { true }
    var canClosePane: Bool { true }
}

/// What a backend calls its top-level groups of panes, as the screen shows it:
/// a tmux window, a Herdr tab.
struct GhosttyTopLevelNoun: Equatable, Sendable {
    let singular: String
    let plural: String

    static let window = GhosttyTopLevelNoun(singular: "Window", plural: "Windows")
}

@MainActor
protocol GhosttyTerminalSelectionModeling: ObservableObject {
    var topLevelNoun: GhosttyTopLevelNoun { get }

    /// The window sheet's previews of `leafIDs`; nil for a backend whose sheet lists its windows as rows
    /// saying what each holds.
    func makePanePreviewSession(leafIDs: [UUID]) -> GhosttyPanePreviewSession?

    // MARK: Selection sheets

    func windowSheetPresentationProjection() -> GhosttyWindowSheetPresentationProjection?
    func selectedPaneSheetPresentationProjection() -> GhosttyPaneSheetPresentationProjection?
    func paneCount(topLevelID: UUID) -> Int
    func paneSelectionSheetTopologyProjection(
        topLevelID: UUID?
    ) -> GhosttyPaneSelectionSheetTopologyProjection
    /// The windows of `group`, or of the group on screen, for a backend that groups its top-levels.
    func windowSelectionSheetRenderProjection(group: UUID?) -> GhosttyWindowSelectionSheetRenderProjection
    func paneSelectionSheetRenderProjection(
        topLevelID: UUID
    ) -> GhosttyPaneSelectionSheetRenderProjection
}

/// The model surface `GhosttySurfaceScreen` renders against: projections of
/// terminal readiness/topology, focused-surface input routing, tmux topology
/// actions, and the selection-sheet/preview plumbing.
///
/// The tmux session stack implements it (`TmuxTerminalScreenAdapter`). The
/// screen owns presentation behavior only; everything engine-specific flows
/// through this boundary.
@MainActor
protocol GhosttyTerminalScreenModeling:
    GhosttyTerminalRenderingModeling,
    GhosttyTerminalInputModeling,
    GhosttyTerminalActionModeling,
    GhosttyTerminalSelectionModeling,
    TerminalFindModeling
{}

/// Presentation only. The Herdr engine owns requests, results and their validity.
struct TerminalFindPresentation: Equatable, Sendable {
    var status = ""
    var canNavigate = false
}

/// Optional backend Find capability. Unsupported backends expose no action.
@MainActor
protocol TerminalFindModeling {
    var canFindInPane: Bool { get }
    var paneFindPresentation: TerminalFindPresentation? { get }
    func beginFind(in surfaceID: UUID) -> Bool
    func updateFind(_ query: String)
    func navigateFind(_ step: Int)
    func endFind()
    func resumeFindInput()
}

extension TerminalFindModeling {
    var canFindInPane: Bool { false }
    var paneFindPresentation: TerminalFindPresentation? { nil }
    func beginFind(in surfaceID: UUID) -> Bool { false }
    func updateFind(_ query: String) {}
    func navigateFind(_ step: Int) {}
    func endFind() {}
    func resumeFindInput() {}
}
