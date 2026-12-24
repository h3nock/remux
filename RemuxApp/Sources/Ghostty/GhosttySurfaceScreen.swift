import AVFoundation
import Combine
import SwiftUI
import UIKit
import CoreTransferable
import GhosttyKit
import PhotosUI
import UniformTypeIdentifiers
import GameController

struct GhosttySurfaceScreenPresentation: Equatable {
    let workspaceID: SavedWorkspace.ID
    let sessionName: String
    let serverName: String
    let terminalTheme: TerminalTheme
    let toolbarKeys: TerminalToolbarKeys
    let loadingTitle: String
}

struct GhosttyAttachmentInputOwnerProjection: Equatable {
    let isCameraPresented: Bool
    let isPhotosPickerPresented: Bool
    let isFileImporterPresented: Bool
    let isPreviewPresented: Bool

    var isTransientInputOwnerPresented: Bool {
        isCameraPresented
            || isPhotosPickerPresented
            || isFileImporterPresented
            || isPreviewPresented
    }
}

struct GhosttyPendingAttachmentInteractionProjection: Equatable {
    let hasPreviewableAttachments: Bool
    let isTransferInProgress: Bool

    var canOpenPreview: Bool {
        hasPreviewableAttachments && !isTransferInProgress
    }
}

enum GhosttyTerminalCoverPhase: Equatable {
    case visible
    case covered(restoreKeyboard: Bool)
    case restoringKeyboard

    var ownsTerminalInput: Bool {
        if case .covered = self { return true }
        return false
    }

    var isRestoringKeyboard: Bool {
        self == .restoringKeyboard
    }
}

struct GhosttySurfaceScreen<Model: GhosttyTerminalScreenModeling>: View {
    private struct AttachmentPreviewRequest: Identifiable {
        let attachmentID: GhosttyPendingAttachment.ID

        var id: GhosttyPendingAttachment.ID {
            attachmentID
        }
    }

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.terminalControlsPlacement) private var controlsPlacement
    @ObservedObject private var model: Model
    private let composer: GhosttyComposerModel
    private let presentation: GhosttySurfaceScreenPresentation
    private let isSelected: Bool
    private let isTerminalCovered: Bool
    private let shortcutStore: ShortcutStore
    @State private var inputCoordinator = GhosttyTerminalInputCoordinator()
    @State private var terminalInputController = GhosttyTerminalInputController()
    /// The toolbar key page on show, kept while the keyboard, composer or find bar come and go.
    @State private var toolbarKeyPage = 0
    @State private var keyboardResponderHandoff = GhosttyKeyboardResponderHandoff()
    @State private var selectionSheet: GhosttySurfaceSelectionSheet?
    @State private var isFindPresented = false
    @State private var findQuery = ""
    @State private var findWantsKeyboard = false
    @State private var findSurfaceID: UUID?
    @State private var isReadingAfterFind = false
    /// The group whose windows the window sheet lists, when the backend groups them; nil is the group on
    /// screen.
    @State private var shownWindowGroupID: UUID?
    /// The height the open selection sheet's navigation bar takes, once it has been shown.
    @State private var selectionSheetBarHeight: CGFloat = 0
    @State private var bottomChromeReservation = GhosttyBottomChromeReservation()
    @State private var softwareKeyboardOverlapHeight: CGFloat = 0
    @State private var lastSoftwareKeyboardOverlapHeight: CGFloat = 0
    @State private var terminalViewportCoordinator = GhosttyTerminalViewportCoordinator()
    @State private var terminalSizeSettler = GhosttyTerminalSizeSettler()
    @State private var terminalCoverPhase = GhosttyTerminalCoverPhase.visible
    @State private var isTerminalResponderFirstResponder = false
    @State private var keyboardViewportTransitionCoordinator = GhosttyKeyboardViewportTransitionCoordinator()
    @State private var topologyActionInputRefocusCoordinator = GhosttyTopologyActionInputRefocusCoordinator()
    @State private var trackpadDriver = GhosttyKeyboardCursorTrackpadDriver()
    @State private var isShortcutPalettePresented = false
    @State private var isShortcutsSettingsPresented = false
    @State private var shortcutEditorRequest: ShortcutEditorRequest?
    @State private var isAttachmentCameraPresented = false
    @State private var isAttachmentPhotosPickerPresented = false
    @State private var isAttachmentFileImporterPresented = false
    @State private var attachmentPhotoSelections: [PhotosPickerItem] = []
    @State private var attachmentPreviewRequest: AttachmentPreviewRequest?
    @State private var attachmentNotice: GhosttyAttachmentNotice?
    /// The reader scrolls the focused pane's history toward its live rows (`onLiveRowsOffer`).
    @State private var isLiveRowsOffered = false
    /// What shows over the top of the focused pane's history (`onEarlierOutputChange`).
    @State private var shownEarlierOutput: GhosttyEarlierOutput?
    @State private var composerRevision: UInt64 = 0
#if DEBUG
    @State private var uiTestKeyboardWillHideCount = 0
#endif

    private let onReconnect: () -> Void
    private let onCloseSession: () -> Void
    private let onRestartSession: (() -> Void)?
    private let onShowSessions: () -> Void
    private let onShowLibrary: () -> Void
    /// What the Home button says of the agents waiting out of sight, read when the toolbar is drawn.
    private let waitingAgentStatus: () -> TerminalAgentStatus?
    private let onUpdateCredentials: () -> Void
    private let onEditServer: () -> Void
    private let onTrustHostKey: () -> Void
    private let attachmentTransferServiceFactory: @Sendable () -> any GhosttyAttachmentTransferService
    private let onPreviewSelection: ((UUID, TerminalPreviewCandidate) -> Void)?
    private static var maxAttachmentPhotoSelectionCount: Int { 10 }

    init(
        model: Model,
        presentation: GhosttySurfaceScreenPresentation,
        isSelected: Bool,
        composer: GhosttyComposerModel,
        isTerminalCovered: Bool = false,
        shortcutStore: ShortcutStore,
        attachmentTransferServiceFactory: @escaping @Sendable () -> any GhosttyAttachmentTransferService,
        onPreviewSelection: ((UUID, TerminalPreviewCandidate) -> Void)? = nil,
        onReconnect: @escaping () -> Void,
        onCloseSession: @escaping () -> Void,
        onRestartSession: (() -> Void)?,
        onShowSessions: @escaping () -> Void,
        onShowLibrary: @escaping () -> Void,
        waitingAgentStatus: @escaping () -> TerminalAgentStatus? = { nil },
        onUpdateCredentials: @escaping () -> Void,
        onEditServer: @escaping () -> Void,
        onTrustHostKey: @escaping () -> Void
    ) {
        self.model = model
        self.composer = composer
        self.presentation = presentation
        self.isSelected = isSelected
        self.isTerminalCovered = isTerminalCovered
        self.shortcutStore = shortcutStore
        self.attachmentTransferServiceFactory = attachmentTransferServiceFactory
        self.onPreviewSelection = onPreviewSelection
        self.onReconnect = onReconnect
        self.onCloseSession = onCloseSession
        self.onRestartSession = onRestartSession
        self.onShowSessions = onShowSessions
        self.onShowLibrary = onShowLibrary
        self.waitingAgentStatus = waitingAgentStatus
        self.onUpdateCredentials = onUpdateCredentials
        self.onEditServer = onEditServer
        self.onTrustHostKey = onTrustHostKey
        // First struct init marks when SwiftUI starts building the
        // pushed screen (SwiftUI re-inits view values repeatedly;
        // only the first is the milestone).
        GhosttyRuntimeTrace.flowEventOnce(
            "session.open.\(presentation.workspaceID.uuidString)",
            event: "ui.terminalScreen.init"
        )
    }

    private var isAwaitingSystemKeyboardPresentation: Bool {
        keyboardViewportTransitionCoordinator.isAwaitingSystemKeyboardPresentation
    }

    private var composerUpdates: AnyPublisher<Void, Never> {
        guard isSelected else {
            return Empty(completeImmediately: false).eraseToAnyPublisher()
        }
        // Draft keystrokes and dictation updates re-render only the compose
        // bar, which observes the composer directly. The screen re-evaluates
        // solely for composer state its own chrome and sheets render. Each
        // branch drops the value replayed on (re)subscription so body
        // evaluations don't feed back into new invalidations.
        let presented = composer.$isPresented
            .removeDuplicates().dropFirst()
            .map { _ in () }.eraseToAnyPublisher()
        let submitting = composer.$isSubmitting
            .removeDuplicates().dropFirst()
            .map { _ in () }.eraseToAnyPublisher()
        let attachments = composer.$attachments
            .removeDuplicates().dropFirst()
            .map { _ in () }.eraseToAnyPublisher()
        return Publishers.MergeMany([presented, submitting, attachments])
            .eraseToAnyPublisher()
    }

    private var isActiveComposerPresented: Bool {
        isSelected && composer.isPresented
    }

    private var isComposerChromeHeightTransient: Bool {
        isActiveComposerPresented && composer.dictationController.phase.isActive
    }

    private var composerAttachmentsBinding: Binding<[GhosttyPendingAttachment]> {
        Binding(
            get: { composer.attachments },
            set: { composer.attachments = $0 }
        )
    }

    var body: some View {
        let _ = composerRevision
#if DEBUG
        let _ = GhosttySurfaceScreenPerfProbe.recordBodyEval()
#endif
        // The terminal's size comes from the screen as if no keyboard were up: the keyboard, like the composer,
        // covers the bottom of the terminal, which slides up to keep its cursor in view, instead of resizing it.
        Color.clear
            .background {
                GeometryReader { container in
                    Color.clear.preference(key: GhosttyTerminalContainerSizePreferenceKey.self, value: container.size)
                }
                .fillsTerminalContainer(controlsPlacement)
            }
            .overlayPreferenceValue(GhosttyTerminalContainerSizePreferenceKey.self) { containerSize in
                terminalScreen(containerSize: containerSize)
                    // Beside a rail the composer and the find bar stay above the inset, over a terminal that keeps
                    // its size.
                    .usesBottomInset(controlsPlacement.usesBottomEdge && !showsControlsBelowRail)
            }
            .onChange(of: isTerminalHidden, initial: true) { _, hidden in
                model.setTerminalCovered(hidden)
            }
    }

    private var showsControlsBelowRail: Bool {
        controlsPlacement.usesRail && (isActiveComposerPresented || isFindPresented)
    }

    private func terminalScreen(containerSize: CGSize) -> some View {
        GeometryReader { screenProxy in
            let renderedKeyboardMode = inputCoordinator.keyboardMode
            let chrome = GhosttyPhoneChromeLayout(screenSize: containerSize, usesRail: controlsPlacement.usesRail)
            // Beside a rail the bottom holds only the composer and the find bar.
            let showsBottomChrome = !controlsPlacement.usesRail || showsControlsBelowRail
            let bottomChromeHeight = showsBottomChrome
                ? bottomChromeReservation.layoutHeight(fallback: chrome.toolbarHeight)
                : 0
            let screenProjection = model.terminalScreenPresentationProjection
            let readiness = screenProjection.readiness
            let interactionProjection = screenProjection.interaction
            let terminalResponderFocusPolicy = GhosttyTerminalResponderFocusPolicy(
                isSelected: isSelected,
                keyboardMode: inputCoordinator.keyboardMode,
                keyboardOwner: inputCoordinator.keyboardOwner,
                isInputAvailable: interactionProjection.isInputAvailable,
                isKeyboardFocusAvailable: TerminalReadinessProjector.isKeyboardFocusAvailable(readiness),
                isTransientInputOwnerPresented: isTransientInputOwnerPresented
            )
            let paneSelectionSheetTopologyProjection = model.paneSelectionSheetTopologyProjection(
                topLevelID: selectionSheet?.paneTopLevelIDForTopologyValidation
            )

            ZStack {
                presentation.terminalTheme.terminalSurfaceBackground
                    .ignoresSafeArea(.all, edges: .all)

                GeometryReader { proxy in
                    // The area shown, above the toolbar, the composer and the keyboard.
                    let terminalAreaSize = GhosttyTerminalViewportCoordinator.normalized(proxy.size)
                    let liveTerminalViewportSize = chrome.terminalSize
                    let terminalViewportSize = terminalViewportCoordinator.effectiveSize(
                        liveSize: liveTerminalViewportSize
                    )
                    // While the terminal itself holds the software keyboard, the area above it, for a
                    // backend that resizes a full-screen program to it (slide-then-swap).
                    let keyboardViewportRequest: GhosttyKeyboardViewportRequest? =
                        isSelected && scenePhase != .background
                        && inputCoordinator.keyboardOwner == .terminal
                        && inputCoordinator.isSoftwareKeyboardVisible
                        && softwareKeyboardOverlapHeight > 0
                        && selectionSheet == nil && !isFindPresented
                        ? GhosttyKeyboardViewportRequest(size: terminalAreaSize, scale: displayScale)
                        : nil
                    let viewportTraceContext = GhosttyTerminalViewportTraceLayoutContext(
                        screenSize: screenProxy.size,
                        safeAreaInsets: screenProxy.safeAreaInsets,
                        keyboardMode: inputCoordinator.keyboardMode,
                        renderedKeyboardMode: renderedKeyboardMode,
                        bottomChromeHeight: bottomChromeHeight,
                        softwareKeyboardOverlapHeight: softwareKeyboardOverlapHeight,
                        lastSoftwareKeyboardOverlapHeight: lastSoftwareKeyboardOverlapHeight,
                        selectionSheet: selectionSheet,
                        isViewportFrozen: isTerminalViewportFrozen,
                        transitionActive: terminalViewportCoordinator.isKeyboardTransitionActive,
                        transitionTarget: terminalViewportCoordinator.keyboardTransitionTarget,
                        awaitingSystemKeyboard: isAwaitingSystemKeyboardPresentation
                    )

                    let _ = terminalSizeSettler.updatePending(
                        size: {
                            updateTerminalViewportLiveSize(
                                liveTerminalViewportSize,
                                context: viewportTraceContext,
                                reconcileStoredSize: true
                            )
                        },
                        keyboardArea: { model.updateKeyboardViewport(keyboardViewportRequest) }
                    )

                    ZStack(alignment: .topLeading) {
                        GhosttyCompositeViewportView(
                            surfaceLookup: model.terminalManagedSurfaceLookup,
                            projection: screenProjection.viewport,
                            canvasSize: terminalViewportSize,
                            slidesTallerGrid: model.slidesTallerGrid,
                            onScrollBack: handleScrollBack,
                            onLiveRowsOffer: model.offersLatestOutput ? { isLiveRowsOffered = $0 } : nil,
                            onEarlierOutputChange: { shownEarlierOutput = $0 },
                            hidesEarlierOutput: Self.showsTopNotice(screenProjection.statusOverlay),
                            pasteIntoSurface: holdMenuPaste,
                            terminalTheme: presentation.terminalTheme,
                            trackpadDriver: trackpadDriver,
                            onSurfaceTap: handleSurfaceTap,
                            onPreviewSelection: onPreviewSelection,
                            onWindowSwipe: handleWindowSwipe,
                            sendKeyEventToSurface: { event, surfaceID in
                                // The terminal trackpad steers the cursor, so a draft is finished first.
                                guard keyboardResponderHandoff.resolveTerminalComposition(
                                    for: .finish(preservingModifiers: true)
                                ) != .refused else { return false }
                                return model.sendKeyEvent(event, to: surfaceID).isAccepted
                            },
                            isMouseCaptured: { surfaceID in
                                model.isMouseCaptured(for: surfaceID)
                            },
                            submitMouseButton: { surfaceID, event in
                                model.sendMouseButton(to: surfaceID, event)
                            },
                            submitMousePosition: { surfaceID, position, mods in
                                model.sendMousePosition(to: surfaceID, position, mods: mods)
                            },
                            submitMouseScroll: { surfaceID, event in
                                model.sendMouseScroll(to: surfaceID, event)
                            },
                            selectionSource: GhosttyTerminalSelectionSource(
                                readText: { surfaceID, reportResult in
                                    await model.selectedText(in: surfaceID, reportResult: reportResult)
                                },
                                completeLink: { surfaceID, point, selected in
                                    await model.completeLinkSelection(in: surfaceID, at: point, selected: selected)
                                }
                            )
                        )
                            .frame(
                                width: terminalAreaSize.width,
                                height: terminalAreaSize.height,
                                alignment: .topLeading
                            )
                            .background(presentation.terminalTheme.terminalSurfaceBackground)

                        GhosttyTerminalResponderRepresentable(
                            isEnabled: terminalResponderFocusPolicy.isResponderEnabled,
                            wantsFirstResponder: terminalResponderFocusPolicy.wantsFirstResponder,
                            activationToken: inputCoordinator.terminalActivationToken,
                            responderHandoff: keyboardResponderHandoff,
                            trackpadDriver: trackpadDriver,
                            keyboardAppearance: presentation.terminalTheme.terminalKeyboardAppearance,
                            inputSurface: {
                                model.focusedInputSurfaceID.flatMap {
                                    model.terminalManagedSurfaceLookup.managedSurface(for: $0)
                                }
                            },
                            sendText: { sendTerminalText($0) },
                            sendFinishedText: { sendTerminalText($0, appliesModifiers: false) },
                            sendPaste: sendTerminalPaste,
                            sendKeyEvent: { sendTerminalKeyEvent($0) },
                            // Moving the cursor isn't the next key: an armed modifier waits for the key that is, as
                            // the iOS keyboard keeps a tapped Shift through the same drag.
                            sendCursorKeyEvent: { sendTerminalKeyEvent($0, appliesModifiers: false) },
                            isModifierArmed: { !terminalInputController.armedModifiers.isEmpty },
                            onFirstResponderChange: { isTerminalResponderFirstResponder = $0 }
                        )
                        .frame(
                            width: terminalViewportSize.width,
                            height: terminalViewportSize.height,
                            alignment: .topLeading
                        )
                        .opacity(0.01)
                        .allowsHitTesting(false)

                        GhosttyTerminalScreenAccessibilityMarker(loadEarlierOutput: model.loadFocusedPaneEarlierOutput)
                            .frame(
                                width: terminalViewportSize.width,
                                height: terminalViewportSize.height,
                                alignment: .topLeading
                            )
                            .allowsHitTesting(false)

                        GhosttyTerminalInputReadyAccessibilityMarker(
                            isReady: TerminalReadinessProjector.uiTestInputReady(readiness)
                        )
                        .frame(width: 1, height: 1, alignment: .topLeading)
                        .allowsHitTesting(false)

#if DEBUG
                        if GhosttySurfaceScreenPerfProbe.isEnabled {
                            GhosttySurfaceScreenBodyEvalMarker(
                                value: GhosttySurfaceScreenPerfProbe.markerValue
                            )
                            .frame(width: 1, height: 1, alignment: .topLeading)
                            .allowsHitTesting(false)

                            GhosttyKeyboardContinuityAccessibilityMarker(
                                owner: inputCoordinator.keyboardOwner,
                                isTerminalFirstResponder: isTerminalResponderFirstResponder,
                                keyboardWillHideCount: uiTestKeyboardWillHideCount,
                                liveViewportSize: liveTerminalViewportSize,
                                effectiveViewportSize: terminalViewportSize,
                                bottomChromeHeight: bottomChromeHeight,
                                screenSafeAreaBottom: screenProxy.safeAreaInsets.bottom,
                                isKeyboardTransitionActive: terminalViewportCoordinator.isKeyboardTransitionActive,
                                isAwaitingSystemKeyboard: isAwaitingSystemKeyboardPresentation
                            )
                            .frame(width: 1, height: 1, alignment: .topLeading)
                            .allowsHitTesting(false)
                        }
#endif
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .overlay(alignment: .top) {
                        earlierOutputLayer(givesWay: Self.showsTopNotice(screenProjection.statusOverlay))
                    }
                    .overlay {
                        GhosttySurfaceStatusOverlay(
                            projection: screenProjection.statusOverlay,
                            loadingTitle: presentation.loadingTitle,
                            sessionName: presentation.sessionName,
                            serverName: presentation.serverName,
                            onReconnect: onReconnect,
                            onCloseSession: onCloseSession,
                            onRestartSession: onRestartSession,
                            onUpdateCredentials: onUpdateCredentials,
                            onEditServer: onEditServer,
                            onCancel: onShowLibrary,
                            onTrustHostKey: onTrustHostKey
                        )
                    }
                    .overlay {
                        GhosttyKeyboardCursorTrackpadStick(feedback: trackpadDriver.feedback)
                    }
                    .onAppear {
                        traceTerminalViewportSnapshot(
                            event: "viewport.appear",
                            liveSize: liveTerminalViewportSize,
                            effectiveSize: terminalViewportSize,
                            context: viewportTraceContext
                        )
                        if isTerminalInputCovered {
                            updateTerminalCoverPresentation(
                                isCovered: true,
                                liveSize: liveTerminalViewportSize
                            )
                        }
                        updateTerminalViewportLiveSize(
                            liveTerminalViewportSize,
                            context: viewportTraceContext
                        )
                    }
                    .onChange(of: keyboardViewportRequest, initial: true) { _, request in
                        let isSizeChanging = terminalSizeSettler.isSettling
                            || liveTerminalViewportSize != terminalViewportCoordinator.latestLiveSize
                        guard controlsPlacement.settlesSize, isSizeChanging else {
                            return model.updateKeyboardViewport(request)
                        }
                        terminalSizeSettler.settleKeyboardArea { model.updateKeyboardViewport(request) }
                    }
                    .onChange(of: liveTerminalViewportSize) { _, newValue in
                        settleTerminalViewportLiveSize(
                            newValue,
                            context: viewportTraceContext
                        )
                        finishTerminalCoverRestorationIfSettled(liveSize: newValue)
                    }
                    .onChange(of: isTerminalInputCovered) { _, isCovered in
                        updateTerminalCoverPresentation(
                            isCovered: isCovered,
                            liveSize: liveTerminalViewportSize
                        )
                    }
                    .onChange(of: isTerminalResponderFirstResponder) { _, _ in
                        finishTerminalCoverRestorationIfSettled(
                            liveSize: liveTerminalViewportSize
                        )
                    }
                    .onChange(of: inputCoordinator.isSoftwareKeyboardVisible) { _, _ in
                        finishTerminalCoverRestorationIfSettled(
                            liveSize: liveTerminalViewportSize
                        )
                    }
                    .onChange(of: displayScale) { _, _ in
                        // A size still settling is measured at the new display's scale.
                        guard terminalSizeSettler.isSettling else { return }
                        settleTerminalViewportLiveSize(
                            liveTerminalViewportSize,
                            context: viewportTraceContext
                        )
                    }
                    .onChange(of: scenePhase) { _, newPhase in
                        guard newPhase == .active else { return }
                        settleTerminalViewportLiveSize(
                            liveTerminalViewportSize,
                            context: viewportTraceContext,
                            reconcileStoredSize: true
                        )
                    }
                    .onChange(of: selectionSheet?.id) { _, newValue in
                        traceTerminalViewportSnapshot(
                            event: "selectionSheet.changed",
                            liveSize: liveTerminalViewportSize,
                            effectiveSize: terminalViewportSize,
                            context: viewportTraceContext,
                            extra: ["isPresented": "\(newValue != nil)"]
                        )
                        updateSelectionSheetViewportHold(
                            isPresented: newValue != nil,
                            liveSize: liveTerminalViewportSize
                        )
                    }
                }
            }
            .overlay(alignment: .bottom) {
                shortcutPaletteLayer()
            }
            .overlay(alignment: .bottom) {
                bottomFloatingLayer()
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                Color.clear
                    .frame(height: bottomChromeHeight)
                    .overlay(alignment: .bottom) {
                        Group {
                            if !showsBottomChrome {
                                EmptyView()
                            } else if isFindPresented {
                                TerminalFindBar(query: $findQuery, wantsKeyboard: $findWantsKeyboard,
                                    presentation: model.paneFindPresentation ?? TerminalFindPresentation(),
                                    onQuery: model.updateFind, onNavigate: model.navigateFind, onClose: closeFind)
                                    .frame(height: GhosttyKeyboardChromeSizing.baselineHeight)
                            } else {
                                GhosttyKeyboardChrome(
                                    keyboardMode: renderedKeyboardMode,
                                    isEnabled: interactionProjection.isInputAvailable,
                                    isNavigationEnabled: interactionProjection.isNavigationAvailable,
                                    isInteractionLocked: composer.isSubmitting,
                                    isCompact: chrome.isCompact,
                                    armedModifiers: terminalInputController.armedModifiers,
                                    toolbarKeys: presentation.toolbarKeys,
                                    toolbarKeyPage: $toolbarKeyPage,
                                    isOnScreen: isSelected && !isTerminalCovered,
                                    topLevelNoun: model.topLevelNoun,
                                    selectedWindowIndex: interactionProjection.selectedWindowIndex,
                                    windowCount: interactionProjection.windowCount,
                                    paneCount: interactionProjection.paneCount,
                                    isNavigationHeldByPopup: screenProjection.viewport.popup != nil,
                                    isComposerPresented: isActiveComposerPresented,
                                    onShowSessions: onShowSessions,
                                    onShowLibrary: onShowLibrary,
                                    waitingAgentStatus: waitingAgentStatus,
                                    onShowWindows: {
                                        showWindows()
                                    },
                                    onShowPanes: showPanes,
                                    onOpenComposer: openComposer,
                                    onToggleKeyboard: toggleKeyboardChrome,
                                    onToggleModifier: toggleModifier,
                                    onShowShortcuts: showShortcutPalette,
                                    sendKey: performToolbarKey,
                                    sendText: performToolbarText,
                                    composerContent: { selectedComposerBar() },
                                    allowsTerminalKeys: !isReadingAfterFind
                                )
                            }
                        }
                        .padding(.horizontal, chrome.surfaceHorizontalPadding)
                        .padding(.top, GhosttyPhoneChromeLayout.topPadding)
                        .padding(.bottom, chrome.bottomPadding)
                        .frame(maxWidth: .infinity, alignment: .bottom)
                        .background {
                            GeometryReader { chromeProxy in
                                Color.clear.preference(
                                    key: GhosttyRenderedBottomChromeHeightPreferenceKey.self,
                                    value: chromeProxy.size.height
                                )
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .bottom)
                    .offset(y: -toolbarLift(chrome: chrome, cell: screenProjection.viewport.cellMetrics))
            }
            .overlay {
                terminalRail(
                    insets: screenProxy.safeAreaInsets,
                    interaction: interactionProjection,
                    isHeldByPopup: screenProjection.viewport.popup != nil
                )
            }
            .onPreferenceChange(GhosttyRenderedBottomChromeHeightPreferenceKey.self) { renderedHeight in
                // Without the toolbar there is no height to keep: the composer takes its own when it opens.
                guard showsBottomChrome else { return }
                let previousHeight = bottomChromeReservation.settledHeight
                guard bottomChromeReservation.observe(
                    renderedHeight: renderedHeight,
                    isTransient: isComposerChromeHeightTransient
                ) else { return }
                GhosttyRuntimeTrace.tmuxViewport(
                    "viewport.bottomChrome old=\(previousHeight.traceLabel) new=\(bottomChromeReservation.settledHeight.traceLabel) rendered=\(renderedHeight.traceLabel) keyboardMode=\(inputCoordinator.keyboardMode.traceLabel) renderedMode=\(renderedKeyboardMode.traceLabel) softwareKeyboardVisible=\(inputCoordinator.isSoftwareKeyboardVisible) overlap=\(softwareKeyboardOverlapHeight.traceLabel)"
                )
            }
            .onChange(of: presentation.toolbarKeys) { _, toolbarKeys in
                terminalInputController.reconcileToolbarKeys(toolbarKeys)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) {
                guard shouldHandleTerminalKeyboardNotification else { return }
                GhosttyRuntimeTrace.perf("kbd.willChangeFrame")
                updateKeyboardVisibility(with: $0)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { notification in
                guard shouldHandleTerminalKeyboardNotification else { return }
#if DEBUG
                if GhosttySurfaceScreenPerfProbe.isEnabled {
                    uiTestKeyboardWillHideCount += 1
                }
#endif
                GhosttyRuntimeTrace.perf("kbd.willHide")
                updateKeyboardVisibility(with: notification)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
                guard shouldHandleTerminalKeyboardNotification else { return }
                GhosttyRuntimeTrace.perf("kbd.didShow")
                completeKeyboardDidShow()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in
                guard shouldHandleTerminalKeyboardNotification else { return }
                GhosttyRuntimeTrace.perf("kbd.didHide")
                completeKeyboardDidHide()
            }
            .sheet(item: selectionSheetBinding, onDismiss: {
                if isFindPresented { findWantsKeyboard = true }
            }) { sheet in
                // An iPhone Duo's inner display shows a sheet narrower and shorter than the screen.
                GeometryReader { sheetProxy in
                    let windowLayout = PanePreviewLayout.windowMetrics(
                        availableSize: CGSize(width: sheetProxy.size.width, height: screenProxy.size.height)
                    )
                    // The bar says it needs less than it takes in a floating sheet on iOS 27.
                    let navigationBarHeight = max(
                        TerminalSelectionSheetLayout.nativeNavigationBarHeight(width: sheetProxy.size.width),
                        selectionSheetBarHeight
                    )
                    let windowProjection: GhosttyWindowSelectionSheetRenderProjection? = if case .windows = sheet {
                        model.windowSelectionSheetRenderProjection(group: shownWindowGroupID)
                    } else {
                        nil
                    }
                    let headerHeight = windowProjection?.grouping == nil
                        ? TerminalSelectionSheetLayout.contextHeight
                        : TerminalSelectionSheetLayout.groupPickerHeight
                    let hasActions = selectionSheetHasActions(sheet)
                    let maximumContentHeight = TerminalSelectionSheetLayout.maximumContentHeight(
                        availableHeight: screenProxy.size.height,
                        navigationBarHeight: navigationBarHeight,
                        headerHeight: headerHeight,
                        hasActions: hasActions
                    )
                    let paneTopologySize = PaneTopologyLayout.size(
                        availableWidth: TerminalSelectionSheetLayout.contentWidth(
                            availableWidth: sheetProxy.size.width
                        ),
                        maximumHeight: maximumContentHeight
                    )
                    let contentHeight = selectionSheetContentHeight(
                        for: sheet,
                        windowProjection: windowProjection,
                        windowLayout: windowLayout,
                        paneTopologySize: paneTopologySize,
                        maximumContentHeight: maximumContentHeight
                    )
                    // What fits the sheet as it is. Its height is asked for with `contentHeight`, which doesn't depend on
                    // that, so the two can't shrink each other.
                    let fittedContentHeight = min(contentHeight, TerminalSelectionSheetLayout.maximumContentHeight(
                        availableHeight: sheetProxy.size.height,
                        navigationBarHeight: navigationBarHeight,
                        headerHeight: headerHeight,
                        hasActions: hasActions
                    ))
                    let gridPresentation = selectionSheetGridPresentation(
                        sheet,
                        windowProjection: windowProjection,
                        windowLayout: windowLayout,
                        contentHeight: contentHeight
                    )
                    selectionSheetContent(
                        sheet,
                        windowProjection: windowProjection,
                        windowLayout: windowLayout,
                        paneTopologySize: CGSize(
                            width: paneTopologySize.width,
                            height: min(paneTopologySize.height, fittedContentHeight)
                        ),
                        contentHeight: fittedContentHeight,
                        hasActions: hasActions
                    )
                        .presentationDetents(
                            selectionSheetDetents(
                                fitted: .height(TerminalSelectionSheetLayout.sheetHeight(
                                    contentHeight: contentHeight,
                                    navigationBarHeight: navigationBarHeight,
                                    headerHeight: headerHeight,
                                    hasActions: hasActions
                                )),
                                gridPresentation: gridPresentation
                            )
                        )
                        // A sheet that can be pulled taller grows before its grid scrolls.
                        .presentationContentInteraction(gridPresentation == .fitted ? .scrolls : .automatic)
                        .presentationDragIndicator(gridPresentation == .fitted ? .hidden : .visible)
                        .environment(\.selectionSheetBarHeight, $selectionSheetBarHeight)
                        .remuxSheetPresentationBackground()
                        .ghosttyTerminalChromePresentation(presentation.terminalTheme.terminalChromeColorScheme)
                }
            }
            .ghosttyCloseQuestionAlert(selectionSheet == nil ? askedCloseQuestion : nil)
            .sheet(isPresented: $isShortcutsSettingsPresented) {
                ShortcutsSettingsSheet(store: shortcutStore)
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
                    .remuxSheetPresentationBackground()
                    .ghosttyTerminalChromePresentation(presentation.terminalTheme.terminalChromeColorScheme)
            }
            .sheet(item: $shortcutEditorRequest) { request in
                ShortcutEditorSheet(request: request) { shortcut, favorite in
                    shortcutStore.update {
                        $0.upsertShortcut(shortcut)
                        if favorite {
                            $0.setFavorite(true, shortcutID: shortcut.id)
                        }
                    }
                }
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .remuxSheetPresentationBackground()
                .ghosttyTerminalChromePresentation(presentation.terminalTheme.terminalChromeColorScheme)
            }
            .sheet(item: $attachmentPreviewRequest) { request in
                GhosttyAttachmentPreviewSheet(
                    attachments: composerAttachmentsBinding,
                    initiallySelectedAttachmentID: request.attachmentID,
                    onRemove: removePendingAttachment
                )
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
                .remuxSheetPresentationBackground()
                .ghosttyTerminalChromePresentation(presentation.terminalTheme.terminalChromeColorScheme)
            }
            .fullScreenCover(isPresented: $isAttachmentCameraPresented) {
                GhosttyAttachmentCameraPicker(onFinish: handleAttachmentCameraCapture)
                    .ignoresSafeArea()
            }
            .photosPicker(
                isPresented: $isAttachmentPhotosPickerPresented,
                selection: $attachmentPhotoSelections,
                maxSelectionCount: Self.maxAttachmentPhotoSelectionCount,
                selectionBehavior: .ordered,
                matching: .images
            )
            .fileImporter(
                isPresented: $isAttachmentFileImporterPresented,
                allowedContentTypes: [.item],
                allowsMultipleSelection: true,
                onCompletion: handleAttachmentFileSelection
            )
            .onChange(of: paneSelectionSheetTopologyProjection) { _, projection in
                guard projection.shouldDismissSheet else { return }
                dismissSelectionSheet()
            }
            .onChange(of: screenProjection.viewport.popup?.id) { _, popupID in
                // The Tabs and Panes sheets act on the tab a popup holds.
                guard popupID != nil, selectionSheet != nil else { return }
                dismissSelectionSheet()
            }
            .onChange(of: attachmentPhotoSelections) { _, items in
                guard !items.isEmpty else { return }
                attachmentPhotoSelections = []
                handleAttachmentPhotoSelection(items)
            }
            .onChange(of: composer.attachments) { _, attachments in
                guard isSelected else { return }
                composer.clearStatusMessage()
                if attachments.isEmpty {
                    attachmentPreviewRequest = nil
                }
            }
            .onChange(of: interactionProjection.selectedActiveLeafID) { _, activeLeafID in
                handleActiveLeafChange(activeLeafID)
            }
            .onReceive(composerUpdates) { _ in
                composerRevision &+= 1
#if DEBUG
                GhosttySurfaceScreenPerfProbe.beginComposerUpdatePassIfNeeded()
#endif
            }
            .onChange(of: interactionProjection.isInputAvailable) { _, isInputAvailable in
                handleTerminalCoverInputAvailabilityChange(isInputAvailable)
            }
            .onChange(of: inputCoordinator.keyboardMode) { _, mode in
                if mode == .hidden, terminalCoverPhase.isRestoringKeyboard {
                    cancelTerminalCoverKeyboardRestoration(reason: "keyboardHidden")
                }
            }
            .onChange(of: keyboardHolder) { _, holder in
                guard holder != .none else { return }
                // Taking the keyboard ends any scroll still in motion, as a touch ends a fling: a fling left going
                // would carry the pane on under the keyboard, undo its return to the live rows, and lower the
                // keyboard again with its steps back.
                stopScrollingShownSurfaces()
                // The terminal's keyboard is for typing, which returns the pane to its live rows anyway: go there as
                // it opens or the composer hands it over, so the line being typed on comes up above it. The
                // composer's keyboard leaves the pane as it is.
                if holder == .terminal { model.returnFocusedPaneToLiveRows() }
            }
            .onChange(of: model.paneFindPresentation == nil) { _, ended in
                if ended, isFindPresented { closeFind() }
            }
            .onChange(of: isSelected) { _, selected in
                if !selected, isFindPresented { closeFind() }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background, isFindPresented { closeFind() }
            }
            .onDisappear { if isFindPresented { closeFind() } }
            .onChange(of: model.commandFailureEvent) { _, event in
                handleCommandFailureEvent(event)
            }
#if DEBUG
            // A method, not the closure's own body: written out here, it made this chain more than the type checker
            // can solve in time.
            .task { await openPanesAfterWarmupIfAsked() }
#endif
        }
        .onAppear {
            GhosttyRuntimeTrace.flowEvent(
                sessionOpenFlowID,
                event: "ui.terminalScreen.appear",
                fields: [
                    "session": presentation.sessionName,
                    "workspaceID": presentation.workspaceID.uuidString,
                ]
            )
            handleScenePhaseChange(scenePhase)
        }
        .onChange(of: scenePhase) { _, newPhase in
            handleScenePhaseChange(newPhase)
        }
        .onChange(of: isSelected) { _, selected in
            handleTerminalCoverSelectionChange(selected)
        }
    }

#if DEBUG
    /// For a run started with `--open-panes-after-warmup`: opens the Panes sheet once the terminal has panes.
    private func openPanesAfterWarmupIfAsked() async {
        guard CommandLine.arguments.contains("--open-panes-after-warmup") else { return }
        for _ in 0..<60 {
            if model.terminalInteractionProjection.paneCount > 0 {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                showPanes()
                return
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }
#endif

    /// At the very bottom of the screen the toolbar sits in the middle of the room under the terminal's last whole row,
    /// so what no row fills isn't all above it.
    private func toolbarLift(chrome: GhosttyPhoneChromeLayout, cell: GhosttyTerminalCellDisplayMetrics?) -> CGFloat {
        guard controlsPlacement.usesBottomEdge, !controlsPlacement.usesRail, !isActiveComposerPresented, !isFindPresented,
              !inputCoordinator.isSoftwareKeyboardVisible, let cell
        else { return 0 }
        return chrome.heightUnderLastRow(cellPixelHeight: cell.pixelHeight, scale: cell.contentScale) / 2
    }

    @ViewBuilder
    private func terminalRail(
        insets: EdgeInsets,
        interaction: GhosttyTerminalInteractionProjection,
        isHeldByPopup: Bool
    ) -> some View {
        if #available(iOS 27.1, *), let edge = controlsPlacement.railEdge {
            GhosttyTerminalRail(
                edge: edge,
                inset: edge == .leading ? insets.leading : insets.trailing,
                status: GhosttyKeyboardChromeStatus(
                    topLevelNoun: model.topLevelNoun,
                    selectedWindowIndex: interaction.selectedWindowIndex,
                    windowCount: interaction.windowCount,
                    paneCount: interaction.paneCount
                ),
                navigation: GhosttyKeyboardChromeNavigation(
                    isEnabled: interaction.isNavigationAvailable && !composer.isSubmitting,
                    isHeldByPopup: isHeldByPopup,
                    windowCount: interaction.windowCount,
                    paneCount: interaction.paneCount
                ),
                keyboardMode: inputCoordinator.keyboardMode,
                keyboardOwner: inputCoordinator.keyboardOwner,
                isInputEnabled: interaction.isInputAvailable,
                areKeysEnabled: interaction.isInputAvailable && !composer.isSubmitting
                    && !isReadingAfterFind && !isFindPresented,
                isInteractionLocked: composer.isSubmitting,
                toolbarKeys: presentation.toolbarKeys,
                armedModifiers: terminalInputController.armedModifiers,
                waitingAgentStatus: waitingAgentStatus,
                onShowSessions: onShowSessions,
                onShowWindows: { showWindows() },
                onShowPanes: showPanes,
                onShowLibrary: onShowLibrary,
                onOpenComposer: openComposer,
                onToggleKeyboard: toggleKeyboardChrome,
                onShowShortcuts: showShortcutPalette,
                onToggleModifier: toggleModifier,
                sendKey: performToolbarKey,
                sendText: performToolbarText
            )
        }
    }

    private var shouldHandleTerminalKeyboardNotification: Bool {
        isSelected
            && !isShortcutsSettingsPresented
            && shortcutEditorRequest == nil
            && attachmentPreviewRequest == nil
    }

    private var isAttachmentInputOwnerPresented: Bool {
        GhosttyAttachmentInputOwnerProjection(
            isCameraPresented: isAttachmentCameraPresented,
            isPhotosPickerPresented: isAttachmentPhotosPickerPresented,
            isFileImporterPresented: isAttachmentFileImporterPresented,
            isPreviewPresented: attachmentPreviewRequest != nil
        ).isTransientInputOwnerPresented
    }

    /// Something presented over the terminal: the app's sheets and previews, or this screen's own Tabs and
    /// Panes sheet. Under any of them the terminal gives up the keyboard, and it gets it back when the last
    /// one goes (`terminalCoverPhase`). UIKit only hides the keyboard of a responder under a sheet, and
    /// anything in the sheet that reloads input views, as a menu's list does, would bring it back over the
    /// sheet; with a menu open there, UIKit's keyboard and the sheet's layout then never settle.
    private var isTerminalInputCovered: Bool {
        isTerminalCovered || selectionSheet != nil
    }

    /// Whether the terminal can't be read: something is presented over it, the Tabs or Panes sheet included, which
    /// in portrait leaves only its top rows, or a picker, an attachment's preview or the shortcut settings are.
    private var isTerminalHidden: Bool {
        isTerminalInputCovered
            || isAttachmentInputOwnerPresented
            || isShortcutsSettingsPresented
            || shortcutEditorRequest != nil
    }

    private var isTransientInputOwnerPresented: Bool {
        isAttachmentInputOwnerPresented
            || isShortcutsSettingsPresented
            || shortcutEditorRequest != nil
            || terminalCoverPhase.ownsTerminalInput
            || isFindPresented || isReadingAfterFind
    }

    private var selectionSheetBinding: Binding<GhosttySurfaceSelectionSheet?> {
        Binding(
            get: { selectionSheet },
            set: { applySelectionSheetPresentation($0) }
        )
    }

    @ViewBuilder
    private func selectedComposerBar() -> some View {
        if isSelected {
            GhosttyComposeBar(
                composer: composer,
                canSubmit: isTerminalInputAvailable,
                wantsKeyboardFocus: GhosttyComposerResponderFocusPolicy(
                    keyboardMode: inputCoordinator.keyboardMode,
                    keyboardOwner: inputCoordinator.keyboardOwner,
                    isTransientInputOwnerPresented: isTransientInputOwnerPresented
                ).wantsFirstResponder,
                isSoftwareKeyboardVisible: inputCoordinator.keyboardMode == .system
                    && inputCoordinator.keyboardOwner == .composer
                    && softwareKeyboardOverlapHeight > 0,
                isKeyboardDismissalActive: terminalViewportCoordinator.isKeyboardTransitionActive
                    && terminalViewportCoordinator.keyboardTransitionTarget == .hidden,
                keyboardActivationToken: inputCoordinator.composerActivationToken,
                keyboardResponderHandoff: keyboardResponderHandoff,
                onKeyboardFocusRequest: handleComposerKeyboardFocusRequest,
                onKeyboardResponderAttached: handleComposerKeyboardResponderAttached,
                onDismissKeyboard: dismissComposerKeyboard,
                onClose: closeComposer,
                onTakePhoto: attachmentCameraAction,
                onChoosePhotos: openAttachmentPhotosPicker,
                onChooseFiles: openAttachmentFilePicker,
                onOpenAttachment: showPendingAttachmentPreview,
                onRetryAttachment: retryPendingAttachment,
                onRemoveAttachment: removePendingAttachment,
                onPasteAttachment: handleComposerAttachmentPaste,
                onStartDictation: startComposerDictation,
                onCancelDictation: cancelComposerDictation,
                onFinishDictation: finishComposerDictation,
                onSend: submitComposer
            )
        }
    }

    private var isTerminalInputAvailable: Bool {
        model.terminalInteractionProjection.isInputAvailable && !isFindPresented && !isReadingAfterFind
    }

    private var isTerminalViewportFrozen: Bool {
        terminalViewportCoordinator.isFrozen
    }

    private var pendingAttachmentInteractionProjection: GhosttyPendingAttachmentInteractionProjection {
        GhosttyPendingAttachmentInteractionProjection(
            hasPreviewableAttachments: composer.attachments.contains(where: \.isPreviewable),
            isTransferInProgress: composer.isSubmitting
        )
    }

    private func showSystemKeyboard() {
        GhosttyRuntimeTrace.flowEventIfActive("terminal.input", event: "ui.showSystemKeyboard")
        let isInputAvailable = isTerminalInputAvailable
        guard isInputAvailable else { return }

        performKeyboardChromeStateChange {
            if inputCoordinator.keyboardMode == .hidden {
                let projection = GhosttyKeyboardToggleProjection(
                    keyboardMode: inputCoordinator.keyboardMode,
                    isInputAvailable: isInputAvailable
                )
                if let request = keyboardViewportTransitionCoordinator.transitionRequest(
                    forToggle: projection
                ) {
                    _ = beginKeyboardViewportTransition(request)
                }
            }
            inputCoordinator.showSystemKeyboard(isInputAvailable: isInputAvailable)
        }
    }

    private func handleSurfaceTap(
        _ surfaceID: UUID,
        shouldShowKeyboard: Bool
    ) {
        if isFindPresented {
            if surfaceID != findSurfaceID { closeFind(); _ = model.focusPane(surfaceID) }
            else { findWantsKeyboard = false }
            return
        }
        if isReadingAfterFind { _ = model.focusPane(surfaceID); return }
        if surfaceID == model.terminalScreenPresentationProjection.viewport.popup?.id {
            handlePopupTap()
            return
        }
        GhosttyRuntimeTrace.flowBegin(
            "terminal.input",
            event: "ui.tap.surface",
            fields: [
                "surface": ghosttyDiagnosticShortID(surfaceID),
                "workspaceID": presentation.workspaceID.uuidString,
            ]
        )
        guard model.focusPane(surfaceID).isHandled else {
            GhosttyRuntimeTrace.flowEndIfActive(
                "terminal.input",
                event: "ui.tap.surface.rejected",
                fields: ["surface": ghosttyDiagnosticShortID(surfaceID)]
            )
            return
        }
        let isInputAvailable = isTerminalInputAvailable
        if !isActiveComposerPresented {
            if shouldShowKeyboard {
                showSystemKeyboard()
            } else {
                refocusSystemKeyboardIfActive()
            }
        }
        GhosttyRuntimeTrace.flowEvent(
            "terminal.input",
            event: "ui.tap.surface.end",
            fields: [
                "activated": "\(isInputAvailable)",
                "keyboard_requested": "\(shouldShowKeyboard)",
            ]
        )
    }

    /// A tap on the popup brings up the keyboard, as a tap on a pane does; the popup takes the input.
    private func handlePopupTap() {
        guard !isActiveComposerPresented else { return }
        showSystemKeyboard()
    }

    private func handleWindowSwipe(_ direction: GhosttyRuntimeSelectionDirection) {
        let traceStartedAt = GhosttyRuntimeTrace.flowTraceEnabled ? GhosttyRuntimeTrace.nowNanos() : nil
        let didFocus = model.focusAdjacentTopLevel(direction).isHandled
        if let traceStartedAt {
            GhosttyRuntimeTrace.flowEventIfActive(
                "tmux.windowSwipe",
                event: "ui.swipe.modelReturned",
                fields: [
                    "direction": "\(direction)",
                    "focused": "\(didFocus)",
                    "elapsed_ms": GhosttyRuntimeTrace.elapsedMilliseconds(from: traceStartedAt),
                ]
            )
        }
        if !didFocus, traceStartedAt != nil {
            GhosttyRuntimeTrace.flowEndIfActive(
                "tmux.windowSwipe",
                event: "ui.swipe.rejected",
                fields: ["direction": "\(direction)"]
            )
        }
        inputCoordinator.handleSelectionChange(isInputAvailable: isTerminalInputAvailable)
    }

    private func toggleKeyboardChrome() {
        if isReadingAfterFind { isReadingAfterFind = false; model.resumeFindInput() }
        let isInputAvailable = isTerminalInputAvailable
        GhosttyRuntimeTrace.flowBegin(
            "terminal.input",
            event: "ui.tap.keyboardToggle",
            fields: [
                "inputAvailable": "\(isInputAvailable)",
                "mode": "\(inputCoordinator.keyboardMode)",
                "workspaceID": presentation.workspaceID.uuidString,
            ]
        )
        let projection = GhosttyKeyboardToggleProjection(
            keyboardMode: inputCoordinator.keyboardMode,
            isInputAvailable: isInputAvailable
        )
        GhosttyRuntimeTrace.perf(
            "kbd.toggleKeyboard from=\(projection.previousMode.traceLabel) to=\(projection.expectedMode.traceLabel) inputAvailable=\(projection.isInputAvailable) startsSystemTransition=\(projection.startsSystemKeyboardTransition)"
        )

        performKeyboardChromeStateChange {
            keyboardViewportTransitionCoordinator.performKeyboardToggleTransition(
                projection: projection,
                beginTransition: { request in
                    _ = beginKeyboardViewportTransition(request)
                },
                applyKeyboardToggle: {
                    inputCoordinator.toggleKeyboard(
                        owner: .terminal,
                        isOwnerAvailable: projection.isInputAvailable
                    )
                    return inputCoordinator.keyboardMode
                },
                completeTransition: completeKeyboardViewportTransition
            )
        }
    }

    private func openComposer() {
        guard !isFindPresented, !composer.isSubmitting else { return }
        if isReadingAfterFind { isReadingAfterFind = false; model.resumeFindInput() }
        withAnimation(GhosttyKeyboardChromeAnimation.composerTransition) {
            composer.open()
        }
    }

    private func closeComposer() {
        if inputCoordinator.keyboardMode == .system,
           inputCoordinator.keyboardOwner == .composer {
            if isTerminalInputAvailable,
               keyboardResponderHandoff.transfer(to: .terminal) {
                inputCoordinator.transferKeyboardOwnerIfActive(
                    to: .terminal,
                    isOwnerAvailable: true
                )
            } else {
                GhosttyRuntimeTrace.perf(
                    "composer.toggle close fallback=dismissKeyboard terminalResponderUnavailable"
                )
                dismissComposerKeyboard()
            }
        }

        withAnimation(GhosttyKeyboardChromeAnimation.composerTransition) {
            composer.close()
        }
    }

    private func handleComposerKeyboardResponderAttached() {
        guard isActiveComposerPresented,
              inputCoordinator.keyboardMode == .system,
              inputCoordinator.keyboardOwner == .terminal else { return }
        guard keyboardResponderHandoff.transfer(to: .composer) else {
            GhosttyRuntimeTrace.perf(
                "composer.toggle open handoff deferred composerResponderUnavailable"
            )
            return
        }
        if inputCoordinator.keyboardOwner != .composer {
            inputCoordinator.transferKeyboardOwnerIfActive(
                to: .composer,
                isOwnerAvailable: true
            )
        }
    }

    private func startComposerDictation() {
        composer.startDictation()
    }

    private func cancelComposerDictation() {
        composer.cancelDictation()
    }

    private func finishComposerDictation() {
        composer.finishDictation()
    }

    private func handleComposerKeyboardFocusRequest() {
        guard isActiveComposerPresented else { return }
        guard inputCoordinator.keyboardMode != .system
                || inputCoordinator.keyboardOwner != .composer else { return }
        showComposerKeyboard()
    }

    /// The input the system keyboard is up for, none while it is down.
    private var keyboardHolder: GhosttyKeyboardOwner {
        inputCoordinator.keyboardMode == .system ? inputCoordinator.keyboardOwner : .none
    }

    private func stopScrollingShownSurfaces() {
        let viewport = model.terminalScreenPresentationProjection.viewport
        for id in viewport.panes.map(\.id) + [viewport.popup?.id].compactMap({ $0 }) {
            model.terminalManagedSurfaceLookup.managedSurface(for: id)?.stopScrolling()
        }
    }

    private func dismissComposerKeyboard() {
        guard isActiveComposerPresented, inputCoordinator.keyboardOwner == .composer else { return }
        dismissSystemKeyboard()
    }

    /// Scrolling back is reading, so the software keyboard steps aside, as it does in other iOS apps: into a pane's
    /// history, or through a program's own scrolling, as an agent's transcript, a pager or an editor scrolls on the
    /// alternate screen. With a hardware keyboard connected the input stays: what shows of the system keyboard then is
    /// at most its shortcut bar, and lowering it would stop the hardware keyboard's typing reaching the terminal.
    private func handleScrollBack() {
        guard inputCoordinator.isSoftwareKeyboardVisible, GCKeyboard.coalesced == nil else { return }
        dismissSystemKeyboard()
    }

    /// Lowers the system keyboard for whichever input holds it, as its own key would.
    private func dismissSystemKeyboard() {
        guard inputCoordinator.keyboardMode == .system else { return }

        let projection = GhosttyKeyboardToggleProjection(
            keyboardMode: inputCoordinator.keyboardMode,
            isInputAvailable: true
        )
        performKeyboardChromeStateChange {
            keyboardViewportTransitionCoordinator.performKeyboardToggleTransition(
                projection: projection,
                beginTransition: { request in
                    _ = beginKeyboardViewportTransition(request)
                },
                applyKeyboardToggle: {
                    inputCoordinator.dismissKeyboard()
                    return inputCoordinator.keyboardMode
                },
                completeTransition: completeKeyboardViewportTransition
            )
        }
    }

    private func showComposerKeyboard() {
        performKeyboardChromeStateChange {
            if inputCoordinator.keyboardMode == .hidden {
                let projection = GhosttyKeyboardToggleProjection(
                    keyboardMode: inputCoordinator.keyboardMode,
                    isInputAvailable: true
                )
                if let request = keyboardViewportTransitionCoordinator.transitionRequest(
                    forToggle: projection
                ) {
                    _ = beginKeyboardViewportTransition(request)
                }
            }
            inputCoordinator.showSystemKeyboard(
                owner: .composer,
                isOwnerAvailable: true
            )
        }
    }

    private func refocusSystemKeyboardIfActive() {
        inputCoordinator.refocusSystemKeyboardIfActive(isInputAvailable: isTerminalInputAvailable)
    }

    private func handleScenePhaseChange(_ phase: ScenePhase) {
        if phase == .background {
            keyboardResponderHandoff.resolveTerminalComposition(for: .cancel)
        }
        if terminalCoverPhase.isRestoringKeyboard {
            guard phase == .active else { return }
            resumeTerminalCoverKeyboardRestorationIfPossible()
            return
        }

        guard !terminalCoverPhase.ownsTerminalInput else { return }
        let projection = GhosttySurfaceScreenLifecycleProjection(
            scenePhase: phase,
            isSelected: isSelected
        )

        guard projection.shouldRefocusSystemKeyboard else { return }
        bringTerminalKeyboardBackIfActive()
    }

    /// Asks for the terminal's keyboard again where it may have gone away under the focused terminal, as after an
    /// unexpected hide or a return to the app. Focus alone doesn't show it then, so while the terminal holds the
    /// keyboard and keeps its focus, including through a pane that is still getting ready, the keyboard is presented
    /// again too.
    private func bringTerminalKeyboardBackIfActive() {
        refocusSystemKeyboardIfActive()
        guard inputCoordinator.keyboardMode == .system, inputCoordinator.keyboardOwner == .terminal,
              TerminalReadinessProjector.isKeyboardFocusAvailable(model.terminalScreenPresentationProjection.readiness)
        else { return }
        keyboardResponderHandoff.presentTerminalKeyboardAgain()
    }

    private func updateTerminalCoverPresentation(
        isCovered: Bool,
        liveSize: CGSize
    ) {
        if isCovered {
            guard !terminalCoverPhase.ownsTerminalInput else { return }
            let effect = terminalViewportCoordinator.setCoveredPresentation(
                true,
                liveSize: liveSize
            )
            let restoreKeyboard = inputCoordinator.keyboardMode == .system
                && inputCoordinator.isSoftwareKeyboardVisible
            terminalCoverPhase = .covered(restoreKeyboard: restoreKeyboard)
            if case .hold(let effectiveSize) = effect {
                GhosttyRuntimeTrace.perf(
                    "viewport.freeze begin reason=coveredPresentation effective=\(effectiveSize.traceLabel) live=\(liveSize.traceLabel) holdReasons=\(terminalViewportCoordinator.holdReasonTraceLabel)"
                )
            }
            return
        }

        guard case .covered(let restoreKeyboard) = terminalCoverPhase else { return }
        guard restoreKeyboard else {
            finishTerminalCoverPresentation(
                liveSize: liveSize,
                releaseKind: "coveredPresentationHiddenKeyboard"
            )
            return
        }
        guard isSelected, isTerminalInputAvailable else {
            finishTerminalCoverPresentation(
                liveSize: liveSize,
                releaseKind: "coveredPresentationCancelled"
            )
            return
        }

        terminalCoverPhase = .restoringKeyboard
        if finishTerminalCoverRestorationIfSettled(liveSize: liveSize) {
            return
        }
        resumeTerminalCoverKeyboardRestorationIfPossible()
    }

    @discardableResult
    private func finishTerminalCoverRestorationIfSettled(liveSize: CGSize) -> Bool {
        guard terminalCoverPhase.isRestoringKeyboard,
              !isTerminalInputCovered,
              scenePhase == .active,
              isSelected,
              isTerminalInputAvailable,
              inputCoordinator.keyboardMode == .system,
              isTerminalResponderFirstResponder,
              inputCoordinator.isSoftwareKeyboardVisible else {
            return false
        }

        let normalizedLiveSize = GhosttyTerminalViewportCoordinator.normalized(liveSize)
        let heldSize = terminalViewportCoordinator.effectiveSize(liveSize: liveSize)
        guard normalizedLiveSize == heldSize else { return false }

        finishTerminalCoverPresentation(
            liveSize: liveSize,
            releaseKind: "coveredPresentationAlreadySettled"
        )
        return true
    }

    private func resumeTerminalCoverKeyboardRestorationIfPossible() {
        guard terminalCoverPhase.isRestoringKeyboard,
              !isTerminalInputCovered,
              scenePhase == .active,
              isSelected,
              isTerminalInputAvailable else {
            return
        }

        bringTerminalKeyboardBackIfActive()
    }

    private func handleTerminalCoverSelectionChange(_ selected: Bool) {
        if selected, scenePhase == .active {
            model.reclaimActiveTmuxViewport()
        }
        guard terminalCoverPhase.isRestoringKeyboard else { return }
        guard selected else {
            cancelTerminalCoverKeyboardRestoration(reason: "selection")
            return
        }
        resumeTerminalCoverKeyboardRestorationIfPossible()
    }

    private func handleTerminalCoverInputAvailabilityChange(_ isInputAvailable: Bool) {
        if !isInputAvailable {
            composer.clearStatusMessage()
        }
        guard terminalCoverPhase.isRestoringKeyboard else { return }
        guard isInputAvailable else {
            cancelTerminalCoverKeyboardRestoration(reason: "inputUnavailable")
            return
        }
        resumeTerminalCoverKeyboardRestorationIfPossible()
    }

    private func cancelTerminalCoverKeyboardRestoration(reason: String) {
        finishTerminalCoverPresentation(
            liveSize: terminalViewportCoordinator.latestLiveSize,
            releaseKind: "coveredPresentationCancel.\(reason)"
        )
    }

    private func applyTopologyInputRefocusEffect(
        _ effect: GhosttyTopologyActionInputRefocusCoordinator.Effect
    ) -> GhosttyTopologyActionInputRefocusCoordinator.EffectApplicationFeedback {
        switch effect {
        case .requestRefocus:
            _ = terminalViewportCoordinator.requestTopologyRefocus(
                liveSize: terminalViewportCoordinator.latestLiveSize
            )
            let didStartKeyboardTransition = beginKeyboardViewportTransition(
                GhosttyKeyboardViewportTransitionRequest(
                    target: .shown,
                    allowsTargetOverride: true
                )
            )
            if didStartKeyboardTransition {
                return .refocusKeyboardTransitionStarted
            }
            return .none

        case .dismissSelectionSheet:
            dismissSelectionSheet()
            return .none

        case .cancelRefocus(let ownsKeyboardTransition):
            cancelTopologyInputRefocus(ownsKeyboardTransition: ownsKeyboardTransition)
            return .none

        case .completeRefocus:
            completeTopologyInputRefocus()
            return .none
        }
    }

    private func cancelTopologyInputRefocus(ownsKeyboardTransition: Bool) {
        let effect = terminalViewportCoordinator.cancelTopologyRefocus(
            liveSize: terminalViewportCoordinator.latestLiveSize
        )
        guard case .release(let previousEffectiveSize) = effect else { return }
        if ownsKeyboardTransition, terminalViewportCoordinator.isKeyboardTransitionActive {
            completeKeyboardViewportTransition()
        }
        completeTerminalViewportHoldRelease(
            previousEffectiveSize: previousEffectiveSize,
            releaseKind: "topologyCancel"
        )
    }

    @discardableResult
    private func performTopologyActionInteraction(
        _ actionEffect: GhosttyTopologyActionInteractionEffect,
        action: () -> GhosttyTerminalActionOutcome
    ) -> GhosttyTerminalActionOutcome {
        topologyActionInputRefocusCoordinator.perform(
            actionEffect: actionEffect,
            activeLeafID: model.terminalInteractionProjection.selectedActiveLeafID,
            keyboardMode: inputCoordinator.keyboardMode,
            keyboardOwner: inputCoordinator.keyboardOwner,
            apply: applyTopologyInputRefocusEffect,
            action: action
        )
    }

    private func handleActiveLeafChange(_ activeLeafID: UUID?) {
        guard let effect = topologyActionInputRefocusCoordinator.consumeActiveLeafChange(to: activeLeafID) else {
            return
        }

        _ = applyTopologyInputRefocusEffect(effect)
    }

    private func completeTopologyInputRefocus() {
        GhosttyRuntimeTrace.flowEvent(
            "terminal.input",
            event: "ui.topologySelectionRefocus",
            fields: terminalInputTraceFields()
        )
        inputCoordinator.handleSelectionChange(isInputAvailable: isTerminalInputAvailable)
        let effect = terminalViewportCoordinator.completeTopologyRefocus(
            liveSize: terminalViewportCoordinator.latestLiveSize,
            releasePolicy: .preserveCurrentEffective
        )
        guard case .release(let previousEffectiveSize) = effect else { return }
        completeTerminalViewportHoldRelease(
            previousEffectiveSize: previousEffectiveSize,
            releaseKind: "topologyRefocus"
        )
    }

    private func handleCommandFailureEvent(_ event: GhosttyTerminalCommandFailureEvent?) {
        guard let event else { return }
        guard let effect = topologyActionInputRefocusCoordinator.cancelForCommandFailure() else { return }

        GhosttyRuntimeTrace.perf(
            "topology.refocus cancel reason=tmuxCommandFailure token=\(event.token)"
        )
        _ = applyTopologyInputRefocusEffect(effect)
    }

    @ViewBuilder
    private func shortcutPaletteLayer() -> some View {
        if isShortcutPalettePresented {
            ZStack(alignment: .bottom) {
                Color.clear
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(.easeOut(duration: 0.18)) { isShortcutPalettePresented = false }
                    }

                ShortcutPalette(
                    store: shortcutStore,
                    executeShortcut: executeShortcut,
                    onAddShortcut: {
                        isShortcutPalettePresented = false
                        guard let defaultCollection = shortcutStore.snapshot.defaultShortcutCollectionID else {
                            isShortcutsSettingsPresented = true
                            return
                        }
                        shortcutEditorRequest = .new(
                            defaultCollection: defaultCollection,
                            favoriteOnSave: true,
                            snapshot: shortcutStore.snapshot
                        )
                    },
                    onEditShortcut: {
                        isShortcutPalettePresented = false
                        shortcutEditorRequest = .edit($0, snapshot: shortcutStore.snapshot)
                    },
                    onOpenSettings: {
                        isShortcutPalettePresented = false
                        isShortcutsSettingsPresented = true
                    }
                )
                .padding(.horizontal, 18)
                .padding(.bottom, 8)
            }
            // Grows out of the bottom leading corner, where the first key sits, as an iOS menu grows out of the
            // button touched.
            .transition(.scale(scale: 0.6, anchor: .bottomLeading).combined(with: .opacity))
        }
    }

    /// What floats above the toolbar over the terminal: an attachment's notice, else "Latest Output".
    private func bottomFloatingLayer() -> some View {
        ZStack(alignment: .bottom) {
            latestOutputLayer()
            attachmentNoticeLayer()
        }
    }

    /// "Latest Output", while the reader scrolls a pane's own history back down toward its live rows, as the
    /// session's model offers it; tapping it scrolls there. It fades as it comes and goes, at once under Reduce Motion.
    private func latestOutputLayer() -> some View {
        let isShown = isLiveRowsOffered && attachmentNotice == nil
        return ZStack {
            if isShown {
                GhosttyLatestOutputButton {
                    model.scrollFocusedPaneToLiveRows(animated: !reduceMotion)
                }
                // 12 pt above the toolbar's area.
                .padding(.bottom, 12)
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: isShown)
    }

    /// Over the top of the focused pane's history while its oldest row is on screen, as "Latest Output" is over the
    /// bottom: the system's spinner in its glass circle while older output is on its way, the circle asking for it again
    /// after a load failed. It gives way to the status overlay's notice at the screen's top, and fades as it comes and
    /// goes, at once under Reduce Motion.
    private func earlierOutputLayer(givesWay: Bool) -> some View {
        let shown = givesWay ? nil : shownEarlierOutput
        return ZStack {
            if let shown {
                GhosttyEarlierOutputButton(state: shown) { model.loadFocusedPaneEarlierOutput?() }
                    // 12 pt under the top of the terminal's area.
                    .padding(.top, 12)
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: shown != nil)
    }

    /// Whether the status overlay shows its notice at the screen's top, where the control over a pane's history shows a
    /// load: the control gives way to it, as "Latest Output" gives way to an attachment's notice.
    private static func showsTopNotice(_ overlay: GhosttyTerminalStatusOverlayProjection) -> Bool {
        switch overlay {
        case .commandFailure, .notice: true
        default: false
        }
    }

    @ViewBuilder
    private func attachmentNoticeLayer() -> some View {
        if let attachmentNotice {
            GhosttyAttachmentNoticeBanner(notice: attachmentNotice)
                .padding(.horizontal, 18)
                .padding(.bottom, 8)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .zIndex(3)
        }
    }

    private func removePendingAttachment(_ id: GhosttyPendingAttachment.ID) {
        _ = withAnimation(.easeOut(duration: 0.14)) {
            composer.removeAttachment(id)
        }
    }

    private func showPendingAttachmentPreview(_ attachmentID: GhosttyPendingAttachment.ID) {
        guard pendingAttachmentInteractionProjection.canOpenPreview,
              composer.attachments.contains(where: {
                  $0.id == attachmentID && $0.isPreviewable
              }) else {
            return
        }

        attachmentPreviewRequest = AttachmentPreviewRequest(attachmentID: attachmentID)
    }

    private func retryPendingAttachment(_ attachmentID: GhosttyPendingAttachment.ID) {
        composer.retryAttachment(attachmentID)
    }

    private var attachmentCameraAction: (() -> Void)? {
        guard GhosttyAttachmentCameraPicker.isCameraAvailable else { return nil }
        return openAttachmentCamera
    }

    private func openAttachmentCamera() {
        Task { @MainActor in
            // Asked here so a refusal gets an explanation; the camera would otherwise open on a black screen.
            guard await AVCaptureDevice.requestAccess(for: .video) else {
                presentAttachmentNotice("Camera access is off. Turn it on in Settings.")
                return
            }
            isAttachmentCameraPresented = true
        }
    }

    private func handleAttachmentCameraCapture(_ image: UIImage?) {
        isAttachmentCameraPresented = false
        guard let image else { return }

        withAnimation(.easeOut(duration: 0.16)) {
            composer.addCapturedPhoto(image, preparing: attachmentTransferServiceFactory())
            attachmentNotice = nil
        }
    }

    private func openAttachmentPhotosPicker() {
        isAttachmentPhotosPickerPresented = true
    }

    private func openAttachmentFilePicker() {
        isAttachmentFileImporterPresented = true
    }

    private func handleAttachmentPhotoSelection(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else {
            presentAttachmentNotice("Couldn’t add the photos.")
            return
        }

        withAnimation(.easeOut(duration: 0.16)) {
            guard composer.addPhotoSelections(items, preparing: attachmentTransferServiceFactory()) else {
                presentAttachmentNotice("Couldn’t add the photos.")
                return
            }
            attachmentNotice = nil
        }
    }

    private func handleAttachmentFileSelection(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard !urls.isEmpty else {
                presentAttachmentNotice("Couldn’t add the file.")
                return
            }

            Task {
                do {
                    let didAdd = try await composer.addSecurityScopedFiles(
                        urls,
                        preparing: attachmentTransferServiceFactory()
                    )
                    await MainActor.run {
                        guard didAdd else {
                            presentAttachmentNotice("Couldn’t add the file.")
                            return
                        }

                        withAnimation(.easeOut(duration: 0.16)) {
                            attachmentNotice = nil
                        }
                    }
                } catch {
                    await MainActor.run {
                        presentAttachmentNotice("Couldn’t add the file.")
                    }
                }
            }
        case .failure(let error):
            let nsError = error as NSError
            guard !(nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError) else {
                return
            }
            presentAttachmentNotice("Couldn’t add the file.")
        }
    }

    private func handleComposerAttachmentPaste() -> Bool {
        let pasteboard = UIPasteboard.general

        if pasteboard.hasImages {
            guard let image = GhosttyAttachmentPasteboardSnapshot.currentImage(pasteboard) else {
                presentAttachmentNotice("Couldn’t paste the image.")
                return false
            }
            withAnimation(.easeOut(duration: 0.16)) {
                composer.addPastedImage(image, preparing: attachmentTransferServiceFactory())
                attachmentNotice = nil
            }
            return true
        }

        if let url = pasteboard.url, url.isFileURL {
            stagePastedFile(url)
            return true
        }

        return false
    }

    private func stagePastedFile(_ url: URL) {
        withAnimation(.easeOut(duration: 0.16)) {
            composer.addPastedFile(url, preparing: attachmentTransferServiceFactory())
            attachmentNotice = nil
        }
    }

    private func presentAttachmentNotice(_ message: String) {
        let notice = GhosttyAttachmentNotice(message: message)
        withAnimation(.easeOut(duration: 0.16)) {
            attachmentNotice = notice
        }

        Task { @MainActor in
            do {
                try await Task.sleep(for: .seconds(3))
            } catch {
                return
            }

            guard attachmentNotice?.id == notice.id else { return }
            withAnimation(.easeOut(duration: 0.18)) {
                attachmentNotice = nil
            }
        }
    }

    private func showShortcutPalette() {
        terminalInputController.clearModifiers()
        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) { isShortcutPalettePresented = true }
    }

    private func executeShortcut(_ shortcut: Shortcut) {
        // A shortcut's sequence follows what was typed, so a draft is finished once before it.
        guard keyboardResponderHandoff.resolveTerminalComposition(
            for: .finish(preservingModifiers: true)
        ) != .refused else { return }
        Task { @MainActor in
            let executor = ShortcutExecutor(
                sendText: { sendTerminalText($0) },
                sendKey: { sendTerminalKeyEvent($0) }
            )
            if await executor.execute(shortcut) {
                isShortcutPalettePresented = false
            }
        }
    }

    private func toggleModifier(_ modifier: ShortcutModifiers) {
        // A modifier arms for what comes next, so a draft typed before it is finished first.
        let arms = !terminalInputController.armedModifiers.contains(modifier)
        if arms,
           keyboardResponderHandoff.resolveTerminalComposition(
               for: .finish(preservingModifiers: true)
           ) == .refused {
            return
        }
        terminalInputController.toggleModifier(modifier)
        // Control and Alt usually go with a letter, so they bring up the keyboard. Shift doesn't: the
        // keyboard has its own Shift for letters, so a toolbar Shift is for a toolbar key or Return.
        if arms, modifier != .shift, inputCoordinator.keyboardMode == .hidden {
            showSystemKeyboard()
        }
    }

    /// A toolbar key settles the keyboard's draft first: Return confirms it and Escape cancels it,
    /// either without reaching the terminal; Backspace and Delete do nothing while it is open; any
    /// other key finishes it, keeping the armed modifiers for the key itself. Without a draft the key goes
    /// to the terminal.
    private func performToolbarKey(_ event: GhosttySurfaceKeyEvent) -> Bool {
        let (action, consumesDraft): (GhosttyTerminalCompositionAction, Bool) = switch event.keyCode {
        case .enter: (.finish(preservingModifiers: false), true)
        case .escape: (.cancel, true)
        case .backspace, .delete: (.delete, true)
        default: (.finish(preservingModifiers: true), false)
        }
        switch keyboardResponderHandoff.resolveTerminalComposition(for: action) {
        case .refused:
            return false
        case .noDraft:
            return sendTerminalKeyEvent(event)
        case .canceled:
            // The modifiers were armed for the draft that is gone, not for whatever comes next.
            terminalInputController.clearModifiers()
        case .finished, .kept:
            break
        }
        return consumesDraft || sendTerminalKeyEvent(event)
    }

    /// A toolbar key that types: a draft being composed is finished first, keeping armed modifiers for the key, which
    /// then goes as typed text with its own modifiers.
    private func performToolbarText(_ text: String, holding modifiers: ShortcutModifiers) -> Bool {
        switch keyboardResponderHandoff.resolveTerminalComposition(for: .finish(preservingModifiers: true)) {
        case .refused:
            return false
        case .canceled:
            terminalInputController.clearModifiers()
        case .noDraft, .finished, .kept:
            break
        }
        return sendTerminalText(text, holding: modifiers)
    }

    private func showWindows() {
        guard !composer.isSubmitting, model.terminalScreenPresentationProjection.viewport.popup == nil else { return }
        model.claimActiveTmuxViewportIfNeeded()
        guard let projection = model.windowSheetPresentationProjection() else { return }
        GhosttyRuntimeTrace.flowEventIfActive("tmux.newWindow", event: "ui.showWindows")
        shownWindowGroupID = nil
        applySelectionSheetPresentation(
            .windows(model.makePanePreviewSession(leafIDs: projection.previewLeafIDs))
        )
    }

    private func dismissSelectionSheet() {
        applySelectionSheetPresentation(nil)
    }

    private func applySelectionSheetPresentation(_ newValue: GhosttySurfaceSelectionSheet?) {
        if selectionSheet != nil, newValue == nil {
            cancelSelectionSheetPreviewSession(selectionSheet)
        }

        selectionSheet = newValue
    }

    private func cancelSelectionSheetPreviewSession(_ sheet: GhosttySurfaceSelectionSheet?) {
        switch sheet {
        case .windows(let session):
            session?.cancelAll()
        case .panes, .none:
            break
        }
    }

    private func showPanes() {
        guard !composer.isSubmitting, model.terminalScreenPresentationProjection.viewport.popup == nil else { return }
        model.claimActiveTmuxViewportIfNeeded()
        guard let projection = model.selectedPaneSheetPresentationProjection() else { return }
        GhosttyRuntimeTrace.flowEventIfActive("tmux.splitPane", event: "ui.showPanes")

        applySelectionSheetPresentation(
            .panes(topLevelID: projection.topLevelID)
        )
        model.refreshPaneMetadata(inTopLevel: projection.topLevelID)
    }

    private func updateSelectionSheetViewportHold(
        isPresented: Bool,
        liveSize: CGSize
    ) {
        let effect = terminalViewportCoordinator.setSheetPresented(isPresented, liveSize: liveSize)
        switch effect {
        case .hold(let effectiveSize):
            GhosttyRuntimeTrace.perf(
                "viewport.freeze begin reason=sheet effective=\(effectiveSize.traceLabel) live=\(liveSize.traceLabel) holdReasons=\(terminalViewportCoordinator.holdReasonTraceLabel)"
            )
        case .release(let previousEffectiveSize):
            completeTerminalViewportHoldRelease(
                previousEffectiveSize: previousEffectiveSize,
                releaseKind: "sheet"
            )
        }
    }

    private func sendTerminalText(
        _ text: String,
        holding: ShortcutModifiers = [],
        appliesModifiers: Bool = true
    ) -> Bool {
        guard !isFindPresented, !isReadingAfterFind else { return false }
        if appliesModifiers, let returnKey = terminalInputController.armedReturnKeyEvent(for: text) {
            return sendTerminalKeyEvent(returnKey)
        }
        return submitTerminalText(
            terminalInputController.receiveText(text, holding: holding, appliesModifiers: appliesModifiers)
        )
    }

    private func submitTerminalText(_ outbound: String) -> Bool {
        guard !isFindPresented, !isReadingAfterFind else { return false }
        let start = GhosttyRuntimeTrace.nowNanos()
        let submittedAt = GhosttyRuntimeTrace.latencyEnabled ? start : nil
        if let submittedAt {
            GhosttyRuntimeTrace.registerLatencyMarkers(
                in: outbound,
                label: "typed-input",
                submittedAt: submittedAt
            )
        }
        GhosttyRuntimeTrace.flowEventIfActive(
            "terminal.input",
            event: "ui.sendTerminalText.begin",
            fields: terminalInputTraceFields(
                extra: ["bytes": "\(outbound.lengthOfBytes(using: .utf8))"]
            ),
            at: submittedAt
        )
        stopScrolling(surfaceID: model.focusedInputSurfaceID)
        let result = model.sendInputToFocusedSurface(outbound)
        GhosttyRuntimeTrace.perf(
            "input.sendText bytes=\(outbound.lengthOfBytes(using: .utf8)) result=\(result) accepted=\(result.isAccepted) elapsed_ms=\(GhosttyRuntimeTrace.elapsedMilliseconds(from: start))"
        )
        GhosttyRuntimeTrace.flowEventIfActive(
            "terminal.input",
            event: "ui.sendTerminalText.end",
            fields: terminalInputTraceFields(extra: [
                "accepted": "\(result.isAccepted)",
                "result": result.description,
            ])
        )
        if !result.isAccepted {
            GhosttyRuntimeTrace.flowEventIfActive(
                "terminal.input",
                event: "ui.sendTerminalText.rejected",
                fields: terminalInputTraceFields(extra: ["result": result.description])
            )
        }
        return result.isAccepted
    }

    private func sendTerminalPaste(_ text: String) -> Bool {
        guard !isFindPresented, !isReadingAfterFind else { return false }
        terminalInputController.receivePaste()
        stopScrolling(surfaceID: model.focusedInputSurfaceID)
        return model.sendPasteToFocusedSurface(text).isAccepted
    }

    /// Paste from the menu a hold shows, into the pane or popup that was held; nil while the terminal takes no input.
    private var holdMenuPaste: ((String, UUID) -> Void)? {
        guard isTerminalInputAvailable else { return nil }
        return { text, surfaceID in
            guard isTerminalInputAvailable,
                  keyboardResponderHandoff.resolveTerminalComposition(for: .cancel) != .refused
            else { return }
            terminalInputController.receivePaste()
            stopScrolling(surfaceID: surfaceID)
            model.sendPaste(text, to: surfaceID)
        }
    }

    /// The message goes where it was written, captured now: the popup over the tab when one is shown, which
    /// takes the tab's input, else the selected pane.
    private func submitComposer() {
        let interaction = model.terminalInteractionProjection
        guard isTerminalInputAvailable,
              let surfaceID = model.terminalScreenPresentationProjection.viewport.popup?.id ?? interaction.selectedActiveLeafID else {
            composer.statusMessage = "Couldn’t send. Message kept."
            return
        }

        attachmentPreviewRequest = nil
        attachmentNotice = nil
        let selectedWindowName = model.windowSelectionSheetRenderProjection(group: nil)
            .windows.first(where: \.isSelected)?.displayName
        composer.submit(
            to: GhosttyComposerSubmissionDestination(
                workspaceID: presentation.workspaceID,
                surfaceID: surfaceID,
                destinationLabel: GhosttyComposerSubmissionDestination.label(
                    sessionName: presentation.sessionName,
                    windowName: selectedWindowName
                ),
                makeAttachmentTransferService: attachmentTransferServiceFactory,
                prepareTerminalInput: {
                    terminalInputController.clearModifiers()
                    scrollComposerDestinationToBottom(surfaceID)
                },
                sendPaste: { text in
                    await sendTerminalPaste(text, to: surfaceID)
                },
                sendEnter: {
                    await sendComposerEnter(to: surfaceID)
                }
            )
        )
    }

    private func sendTerminalPaste(_ text: String, to surfaceID: UUID) async -> Bool {
        terminalInputController.receivePaste()
        return await model.sendPasteAwaitingCommandCompletion(text, to: surfaceID)
    }

    private func sendComposerEnter(to surfaceID: UUID) async -> Bool {
        let keyCode = GhosttySurfaceKeyEvent.KeyCode.enter
        let start = GhosttyRuntimeTrace.nowNanos()
        let pressDelivered = await model.sendKeyEventAwaitingCommandCompletion(
            GhosttySurfaceKeyEvent(action: .press, keyCode: keyCode),
            to: surfaceID
        )
        guard pressDelivered else {
            GhosttyRuntimeTrace.perf(
                "composer.sendEnter delivered=false elapsed_ms=\(GhosttyRuntimeTrace.elapsedMilliseconds(from: start))"
            )
            return false
        }

        _ = model.sendKeyEvent(
            GhosttySurfaceKeyEvent(action: .release, keyCode: keyCode),
            to: surfaceID
        )
        GhosttyRuntimeTrace.perf(
            "composer.sendEnter delivered=true elapsed_ms=\(GhosttyRuntimeTrace.elapsedMilliseconds(from: start))"
        )
        return true
    }

    private func scrollComposerDestinationToBottom(_ surfaceID: UUID) {
        stopScrolling(surfaceID: surfaceID)
        model.terminalManagedSurfaceLookup.managedSurface(for: surfaceID)?.scrollViewportToBottom()
    }

    /// Input to the terminal is a new intent, as a touch is: it ends a scroll of its pane still in motion, which
    /// would otherwise carry the pane back into history after the input returned it to its live rows.
    private func stopScrolling(surfaceID: UUID?) {
        surfaceID.flatMap { model.terminalManagedSurfaceLookup.managedSurface(for: $0) }?.stopScrolling()
    }

    private func sendTerminalKeyEvent(_ event: GhosttySurfaceKeyEvent, appliesModifiers: Bool = true) -> Bool {
        guard !isFindPresented, !isReadingAfterFind else { return false }
        let outbound = terminalInputController.receiveKeyEvent(event, appliesModifiers: appliesModifiers)
        let start = GhosttyRuntimeTrace.nowNanos()
        stopScrolling(surfaceID: model.focusedInputSurfaceID)
        let result = model.sendKeyEventToFocusedSurface(outbound)
        GhosttyRuntimeTrace.perf(
            "input.sendKey result=\(result) accepted=\(result.isAccepted) elapsed_ms=\(GhosttyRuntimeTrace.elapsedMilliseconds(from: start))"
        )
        return result.isAccepted
    }

    private func updateKeyboardVisibility(with notification: Notification) {
        let frameEnd = (notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?
            .cgRectValue
            ?? CGRect(
                x: 0,
                y: UIScreen.main.bounds.maxY,
                width: UIScreen.main.bounds.width,
                height: 0
            )

        let projection = GhosttyKeyboardVisibilityProjection(
            frameEnd: frameEnd,
            screenBounds: UIScreen.main.bounds,
            animationDuration: (notification.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? NSNumber)?
                .doubleValue,
            keyboardMode: inputCoordinator.keyboardMode,
            isDismissSystemKeyboardRequested: inputCoordinator.isDismissSystemKeyboardRequested
        )
        GhosttyRuntimeTrace.flowEventIfActive(
            "terminal.input",
            event: "ui.keyboard.notification",
            fields: [
                "name": notification.name.rawValue,
                "visible": "\(projection.isVisible)",
                "height": "\(Int(frameEnd.height))",
                "beginTransition": "\(projection.shouldBeginViewportTransition)",
            ]
        )
        // UIKit also posts these with the keyboard where it already rests, for one many times a second while a menu
        // is open. Such a notification changes nothing; acting on it would redraw the screen, and with a menu open
        // the redraw makes UIKit post again.
        if projection.isVisible,
           projection.overlapHeight == softwareKeyboardOverlapHeight,
           !terminalViewportCoordinator.isKeyboardTransitionActive,
           !isAwaitingSystemKeyboardPresentation {
            var updatedCoordinator = inputCoordinator
            updatedCoordinator.updateSoftwareKeyboardVisibility(
                true,
                isInputCovered: isTerminalInputCovered || isFindPresented || isReadingAfterFind
            )
            if updatedCoordinator == inputCoordinator {
                GhosttyRuntimeTrace.perf("kbd.visibility unchanged overlap=\(projection.overlapHeight)")
                return
            }
        }
        GhosttyRuntimeTrace.perf(
            "kbd.visibility visible=\(projection.isVisible) overlap=\(projection.overlapHeight) duration_ms=\(String(format: "%.3f", projection.animationDuration * 1000)) fallback_ms=\(String(format: "%.3f", projection.fallbackDelay * 1000)) beginTransition=\(projection.shouldBeginViewportTransition) awaitingSystem=\(isAwaitingSystemKeyboardPresentation) frame=\(Int(frameEnd.origin.x)),\(Int(frameEnd.origin.y)),\(Int(frameEnd.width)),\(Int(frameEnd.height))"
        )

        performKeyboardChromeStateChange {
            if let request = projection.transitionRequest {
                beginKeyboardViewportTransition(request)
            } else {
                GhosttyRuntimeTrace.perf(
                    "kbd.visibility skipTransition target=\(projection.transitionTarget.traceLabel) mode=\(inputCoordinator.keyboardMode.traceLabel) awaitingSystem=\(isAwaitingSystemKeyboardPresentation)"
                )
            }

            if softwareKeyboardOverlapHeight != projection.overlapHeight {
                softwareKeyboardOverlapHeight = projection.overlapHeight
            }
            if projection.overlapHeight > 0, lastSoftwareKeyboardOverlapHeight != projection.overlapHeight {
                lastSoftwareKeyboardOverlapHeight = projection.overlapHeight
            }
            keyboardViewportTransitionCoordinator.observeKeyboardVisibility(isVisible: projection.isVisible)

            var updatedCoordinator = inputCoordinator
            updatedCoordinator.updateSoftwareKeyboardVisibility(
                projection.isVisible,
                isInputCovered: isTerminalInputCovered || isFindPresented || isReadingAfterFind
            )
            if updatedCoordinator != inputCoordinator {
                inputCoordinator = updatedCoordinator
            }
        }
    }

    /// Applies a new size, once the display change it may be a step of is over (`settlesSize`).
    private func settleTerminalViewportLiveSize(
        _ size: CGSize,
        context: GhosttyTerminalViewportTraceLayoutContext,
        reconcileStoredSize: Bool = false
    ) {
        guard controlsPlacement.settlesSize else {
            return updateTerminalViewportLiveSize(size, context: context, reconcileStoredSize: reconcileStoredSize)
        }
        terminalSizeSettler.settleSize {
            updateTerminalViewportLiveSize(size, context: context, reconcileStoredSize: reconcileStoredSize)
        }
    }

    private func updateTerminalViewportLiveSize(
        _ size: CGSize,
        context: GhosttyTerminalViewportTraceLayoutContext,
        reconcileStoredSize: Bool = false
    ) {
        let observation: GhosttyTerminalViewportLiveSizeObservation
        if reconcileStoredSize {
            observation = terminalViewportCoordinator.reconcileLiveSize(size)
        } else {
            observation = terminalViewportCoordinator.observeLiveSize(size)
        }

        if observation.didChangeLiveSize || reconcileStoredSize {
            GhosttyRuntimeTrace.perf(
                "viewport.\(reconcileStoredSize ? "reconcile" : "live") size=\(observation.liveSize.traceLabel) previous=\(observation.previousLiveSize.traceLabel) frozen=\(observation.wasFrozen) holdReasons=\(terminalViewportCoordinator.holdReasonTraceLabel) transitionActive=\(terminalViewportCoordinator.isKeyboardTransitionActive) transitionTarget=\(terminalViewportCoordinator.keyboardTransitionTarget.traceLabel) awaitingSystem=\(isAwaitingSystemKeyboardPresentation)"
            )
            traceTerminalViewportSnapshot(
                event: reconcileStoredSize ? "viewport.reconcile" : "viewport.live",
                liveSize: observation.liveSize,
                effectiveSize: observation.effectiveSize,
                context: context,
                extra: [
                    "previousLive": observation.previousLiveSize.traceLabel,
                    "previousEffective": observation.previousEffectiveSize.traceLabel,
                ]
            )
        }
        guard observation.didApplyStableSize else { return }

        GhosttyRuntimeTrace.perf(
            "viewport.\(reconcileStoredSize ? "reconcile" : "live") applied size=\(observation.liveSize.traceLabel)"
        )
        model.prepareInitialViewport(
            size: observation.effectiveSize,
            scale: displayScale,
            claimActiveViewport: isSelected && scenePhase == .active
        )
    }

    private func finishTerminalCoverPresentation(
        liveSize: CGSize,
        releaseKind: String
    ) {
        let effect = terminalViewportCoordinator.setCoveredPresentation(false, liveSize: liveSize)
        terminalCoverPhase = .visible
        guard case .release(let previousEffectiveSize) = effect else { return }
        completeTerminalViewportHoldRelease(
            previousEffectiveSize: previousEffectiveSize,
            releaseKind: releaseKind
        )
    }

    private func traceTerminalViewportSnapshot(
        event: String,
        liveSize: CGSize,
        effectiveSize: CGSize,
        context: GhosttyTerminalViewportTraceLayoutContext,
        extra: [String: String] = [:]
    ) {
        guard GhosttyRuntimeTrace.tmuxViewportEnabled else { return }

        var fields = context.traceFields()
        fields["live"] = liveSize.traceLabel
        fields["effective"] = effectiveSize.traceLabel
        for (key, value) in extra {
            fields[key] = value
        }
        GhosttyRuntimeTrace.tmuxViewport(
            "viewport.snapshot event=\(event) \(GhosttyRuntimeTrace.formatTraceFields(fields))"
        )
    }

    @discardableResult
    private func beginKeyboardViewportTransition(
        _ request: GhosttyKeyboardViewportTransitionRequest
    ) -> Bool {
        let result = keyboardViewportTransitionCoordinator.beginTransition(
            request,
            viewportCoordinator: &terminalViewportCoordinator,
            liveSize: terminalViewportCoordinator.latestLiveSize
        )
        if !result.didStart {
            GhosttyRuntimeTrace.perf(
                "kbd.transition alreadyActive target=\(terminalViewportCoordinator.keyboardTransitionTarget.traceLabel) fallback_ms=\(String(format: "%.3f", request.fallbackDelay * 1000)) holdReasons=\(terminalViewportCoordinator.holdReasonTraceLabel)"
            )
            scheduleKeyboardViewportTransitionFallback(
                token: result.fallbackToken,
                after: result.fallbackDelay
            )
            return false
        }

        GhosttyRuntimeTrace.perf(
            "kbd.transition begin target=\(request.target.traceLabel) live=\(terminalViewportCoordinator.latestLiveSize.traceLabel) holdReasons=\(terminalViewportCoordinator.holdReasonTraceLabel)"
        )
        scheduleKeyboardViewportTransitionFallback(
            token: result.fallbackToken,
            after: result.fallbackDelay
        )
        return true
    }

    private func completeKeyboardDidShow() {
        GhosttyRuntimeTrace.flowEventIfActive("terminal.input", event: "ui.keyboard.didShow")
        performKeyboardChromeStateChange {
            let projection = keyboardViewportCompletionProjection(for: .shown)
            switch projection.action {
            case .complete:
                keyboardViewportTransitionCoordinator.clearAwaitingSystemKeyboardPresentation()
                completeKeyboardViewportTransition()
                finishTerminalCoverRestorationIfSettled(
                    liveSize: terminalViewportCoordinator.latestLiveSize
                )

            case .ignoreTargetMismatch:
                GhosttyRuntimeTrace.perf(
                    "kbd.transition ignoreDidShow target=\(terminalViewportCoordinator.keyboardTransitionTarget.traceLabel)"
                )

            case .ignorePolicy, .recoverUnexpectedHide:
                assertionFailure("didShow completion projection returned hidden-keyboard action")
                GhosttyRuntimeTrace.perf(
                    "kbd.transition ignoreDidShow target=\(terminalViewportCoordinator.keyboardTransitionTarget.traceLabel)"
                )
            }
        }
    }

    private func completeKeyboardDidHide() {
        GhosttyRuntimeTrace.flowEventIfActive("terminal.input", event: "ui.keyboard.didHide")
        performKeyboardChromeStateChange {
            let projection = keyboardViewportCompletionProjection(for: .hidden)
            switch projection.action {
            case .complete:
                keyboardViewportTransitionCoordinator.clearAwaitingSystemKeyboardPresentation()
                completeKeyboardViewportTransition()

            case .ignoreTargetMismatch:
                GhosttyRuntimeTrace.perf(
                    "kbd.transition ignoreDidHide target=\(terminalViewportCoordinator.keyboardTransitionTarget.traceLabel)"
                )

            case .ignorePolicy:
                GhosttyRuntimeTrace.perf(
                    "kbd.transition ignoreDidHideByPolicy mode=\(inputCoordinator.keyboardMode.traceLabel) awaitingSystem=\(isAwaitingSystemKeyboardPresentation)"
                )

            case .recoverUnexpectedHide:
                GhosttyRuntimeTrace.perf(
                    "kbd.transition ignoreDidHideByPolicy mode=\(inputCoordinator.keyboardMode.traceLabel) awaitingSystem=\(isAwaitingSystemKeyboardPresentation)"
                )
                recoverSystemKeyboardAfterUnexpectedHide()
            }
        }
    }

    private func completeKeyboardViewportTransition() {
        guard keyboardViewportTransitionCoordinator.completeTransition(
            viewportCoordinator: &terminalViewportCoordinator,
            liveSize: terminalViewportCoordinator.latestLiveSize
        ) != nil else {
            traceViewportFreezeHoldIfNeeded()
            return
        }

        traceKeyboardViewportTransitionCompletion()
    }

    private func completeKeyboardViewportTransitionFromFallback(token: UInt64) {
        guard let completion = keyboardViewportTransitionCoordinator.completeTransitionFromFallback(
            token: token,
            viewportCoordinator: &terminalViewportCoordinator,
            liveSize: terminalViewportCoordinator.latestLiveSize
        ) else {
            return
        }

        GhosttyRuntimeTrace.perf(
            "kbd.transition fallbackComplete target=\(completion.target.traceLabel)"
        )
        traceKeyboardViewportTransitionCompletion()
    }

    private func scheduleKeyboardViewportTransitionFallback(token: UInt64, after delay: TimeInterval) {
        let nanoseconds = UInt64(max(0, delay) * 1_000_000_000)
        GhosttyRuntimeTrace.perf(
            "kbd.transition scheduleFallback token=\(token) delay_ms=\(String(format: "%.3f", max(0, delay) * 1000))"
        )

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: nanoseconds)
            completeKeyboardViewportTransitionFromFallback(token: token)
        }
    }

    private func traceKeyboardViewportTransitionCompletion() {
        GhosttyRuntimeTrace.perf(
            "kbd.transition complete live=\(terminalViewportCoordinator.latestLiveSize.traceLabel) holdReasons=\(terminalViewportCoordinator.holdReasonTraceLabel)"
        )
        traceViewportFreezeHoldIfNeeded()
    }

    private func keyboardViewportCompletionProjection(
        for eventTarget: GhosttyKeyboardViewportTransitionTarget
    ) -> GhosttyKeyboardViewportCompletionProjection {
        GhosttyKeyboardViewportCompletionProjection(
            eventTarget: eventTarget,
            activeTransitionTarget: terminalViewportCoordinator.keyboardTransitionTarget,
            keyboardMode: inputCoordinator.keyboardMode,
            isDismissSystemKeyboardRequested: inputCoordinator.isDismissSystemKeyboardRequested,
            isInputAvailable: isTerminalInputAvailable,
            isSelectionSheetPresented: selectionSheet != nil,
            isTransientInputOwnerPresented: isTransientInputOwnerPresented,
            isAwaitingSystemKeyboardPresentation: isAwaitingSystemKeyboardPresentation,
            isSceneActive: scenePhase == .active
        )
    }

    private func recoverSystemKeyboardAfterUnexpectedHide() {
        let request = keyboardViewportTransitionCoordinator.prepareUnexpectedHideRecovery()
        beginKeyboardViewportTransition(request)
        bringTerminalKeyboardBackIfActive()
        GhosttyRuntimeTrace.perf(
            "kbd.transition recoverUnexpectedHide mode=\(inputCoordinator.keyboardMode.traceLabel) token=\(inputCoordinator.terminalActivationToken)"
        )
    }

    private func traceViewportFreezeHoldIfNeeded() {
        guard terminalViewportCoordinator.isFrozen else { return }
        GhosttyRuntimeTrace.perf(
            "viewport.freeze hold reason=\(terminalViewportCoordinator.holdReasonTraceLabel) target=\(terminalViewportCoordinator.keyboardTransitionTarget.traceLabel)"
        )
    }

    private func completeTerminalViewportHoldRelease(
        previousEffectiveSize: CGSize,
        releaseKind: String
    ) {
        guard !terminalViewportCoordinator.isFrozen else {
            traceViewportFreezeHoldIfNeeded()
            return
        }

        let nextEffectiveSize = terminalViewportCoordinator.effectiveSize(
            liveSize: terminalViewportCoordinator.latestLiveSize
        )
        if nextEffectiveSize != previousEffectiveSize {
            model.prepareInitialViewport(
                size: nextEffectiveSize,
                scale: displayScale,
                claimActiveViewport: isSelected && scenePhase == .active
            )
        }
        GhosttyRuntimeTrace.perf(
            "viewport.freeze release kind=\(releaseKind) live=\(terminalViewportCoordinator.latestLiveSize.traceLabel) previousEffective=\(previousEffectiveSize.traceLabel) nextEffective=\(nextEffectiveSize.traceLabel)"
        )
    }

    private func performKeyboardChromeStateChange(_ changes: () -> Void) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction, changes)
    }

    private var sessionOpenFlowID: String {
        "session.open.\(presentation.workspaceID.uuidString)"
    }

    private func terminalInputTraceFields(extra: [String: String] = [:]) -> [String: String] {
        let interactionProjection = model.terminalInteractionProjection
        var fields = [
            "activeLeaf": ghosttyDiagnosticShortID(interactionProjection.selectedActiveLeafID),
            "inputAvailable": "\(interactionProjection.isInputAvailable)",
            "keyboardMode": "\(inputCoordinator.keyboardMode)",
            "state": model.stateTraceLabel,
            "topLevels": "\(interactionProjection.windowCount)",
            "workspaceID": presentation.workspaceID.uuidString,
        ]
        for (key, value) in extra {
            fields[key] = value
        }
        return fields
    }

    private func createTopLevelFromSelectionSheet() {
        GhosttyRuntimeTrace.flowBegin(
            "tmux.newWindow",
            event: "ui.tap.newWindow",
            fields: [
                "topLevelsBefore": "\(model.terminalInteractionProjection.windowCount)",
                "workspaceID": presentation.workspaceID.uuidString,
            ]
        )
        let effect = model.createTopLevelInteractionEffect()
        performTopologyActionInteraction(effect) {
            model.createTopLevel(inGroup: shownWindowGroupID)
        }
    }

    private func createTopLevelGroupFromSelectionSheet() {
        let effect = model.createTopLevelInteractionEffect()
        performTopologyActionInteraction(effect) {
            model.createTopLevelGroup(from: shownWindowGroupID)
        }
    }

    private func selectTopLevelFromSelectionSheet(_ id: UUID) {
        guard model.focusTopLevel(id).isHandled else { return }
        dismissSelectionSheet()
        refocusSystemKeyboardIfActive()
    }

    private func closeTopLevelFromSelectionSheet(_ id: UUID) {
        let effect = model.closeTopLevelInteractionEffect(id)
        performTopologyActionInteraction(effect) {
            model.closeTopLevel(id)
        }
    }

    private func splitFocusedPaneFromSelectionSheet(
        topLevelID: UUID,
        direction: ghostty_action_split_direction_e,
        event: String
    ) {
        GhosttyRuntimeTrace.flowBegin(
            "tmux.splitPane",
            event: event,
            fields: [
                "panesBefore": "\(model.paneCount(topLevelID: topLevelID))",
                "workspaceID": presentation.workspaceID.uuidString,
            ]
        )
        let effect = model.splitFocusedPaneInteractionEffect()
        performTopologyActionInteraction(effect) {
            model.splitFocusedPane(direction)
        }
    }

    private var findPaneAction: ((UUID) -> Void)? {
        guard model.canFindInPane else { return nil }
        return { id in beginFind(id) }
    }

    private var createTopLevelAction: (() -> Void)? {
        guard model.canCreateTopLevel else { return nil }
        return { createTopLevelFromSelectionSheet() }
    }

    private func splitPaneAction(
        topLevelID: UUID,
        direction: ghostty_action_split_direction_e,
        event: String
    ) -> (() -> Void)? {
        guard model.canSplitPane else { return nil }
        return { splitFocusedPaneFromSelectionSheet(topLevelID: topLevelID, direction: direction, event: event) }
    }

    private var zoomPaneAction: ((Bool) -> Void)? {
        guard model.canZoomPane else { return nil }
        return { zoomed in setFocusedPaneZoomedFromSelectionSheet(zoomed) }
    }

    private var closeTopLevelAction: ((UUID) -> Void)? {
        guard model.canCloseTopLevel else { return nil }
        return { id in closeTopLevelFromSelectionSheet(id) }
    }

    private func closePaneAction(topLevelID: UUID) -> ((UUID) -> Void)? {
        guard model.canClosePane else { return nil }
        return { id in closePaneFromSelectionSheet(id, topLevelID: topLevelID) }
    }

    private func beginFind(_ surfaceID: UUID) {
        guard !composer.isSubmitting, model.beginFind(in: surfaceID) else { return }
        isReadingAfterFind = true
        isFindPresented = true; findSurfaceID = surfaceID
        findQuery = ""; findWantsKeyboard = false
        terminalInputController.clearModifiers()
        inputCoordinator.dismissKeyboard()
        if let effect = topologyActionInputRefocusCoordinator.cancelForCommandFailure() {
            _ = applyTopologyInputRefocusEffect(effect)
        }
        if terminalCoverPhase.ownsTerminalInput { terminalCoverPhase = .covered(restoreKeyboard: false) }
        dismissSelectionSheet()
    }

    private func closeFind() {
        findWantsKeyboard = false; isFindPresented = false; findSurfaceID = nil
        isReadingAfterFind = true
        inputCoordinator.dismissKeyboard()
        model.endFind()
    }

    private func selectPaneFromSelectionSheet(_ id: UUID) {
        GhosttyRuntimeTrace.flowBegin(
            GhosttyRuntimeTrace.paneSwitchFlow,
            event: "ui.tap.pane",
            fields: [
                "target_uuid": id.uuidString,
                "wall_ns": "\(GhosttyRuntimeTrace.wallNanos())",
                "workspace_id": presentation.workspaceID.uuidString,
            ]
        )
        guard model.focusPane(id).isHandled else {
            GhosttyRuntimeTrace.flowEndIfActive(
                GhosttyRuntimeTrace.paneSwitchFlow,
                event: "ui.select.rejected",
                fields: ["target_uuid": id.uuidString]
            )
            return
        }
        GhosttyRuntimeTrace.flowEventIfActive(
            GhosttyRuntimeTrace.paneSwitchFlow,
            event: "ui.select.queued",
            fields: ["target_uuid": id.uuidString]
        )
        dismissSelectionSheet()
        refocusSystemKeyboardIfActive()
    }

    private func closePaneFromSelectionSheet(_ id: UUID, topLevelID: UUID) {
        let effect = model.closePaneInteractionEffect(id, inTopLevel: topLevelID)
        performTopologyActionInteraction(effect) {
            model.closePane(id)
        }
    }

    private func setFocusedPaneZoomedFromSelectionSheet(_ zoomed: Bool) {
        _ = model.setFocusedPaneZoomed(zoomed)
    }

    /// A sheet listing one group's windows is as tall as the largest group needs, so it keeps its height
    /// as the group changes.
    private func selectionSheetContentHeight(
        for sheet: GhosttySurfaceSelectionSheet,
        windowProjection: GhosttyWindowSelectionSheetRenderProjection?,
        windowLayout: PanePreviewLayout.Metrics,
        paneTopologySize: CGSize,
        maximumContentHeight: CGFloat
    ) -> CGFloat {
        switch sheet {
        case .windows(let session):
            let count = windowProjection.map { $0.grouping?.largestWindowCount ?? $0.windows.count } ?? 0
            guard session != nil else {
                return GhosttyWindowRowList.idealHeight(rowCount: count, maximumContentHeight: maximumContentHeight)
            }
            return PanePreviewLayout.gridIdealHeight(
                itemCount: count,
                metrics: windowLayout,
                maximumContentHeight: maximumContentHeight
            )
        case .panes:
            return paneTopologySize.height
        }
    }

    /// How the sheet opens: only a grid of windows taller than its fitted height opens another way.
    private func selectionSheetGridPresentation(
        _ sheet: GhosttySurfaceSelectionSheet,
        windowProjection: GhosttyWindowSelectionSheetRenderProjection?,
        windowLayout: PanePreviewLayout.Metrics,
        contentHeight: CGFloat
    ) -> PanePreviewLayout.GridPresentation {
        guard case .windows(let session) = sheet, session != nil, let windowProjection else { return .fitted }
        return PanePreviewLayout.gridPresentation(
            itemCount: windowProjection.windows.count,
            currentIndex: windowProjection.windows.firstIndex(where: \.isSelected),
            metrics: windowLayout,
            fittedHeight: contentHeight
        )
    }

    private func selectionSheetDetents(
        fitted: PresentationDetent,
        gridPresentation: PanePreviewLayout.GridPresentation
    ) -> Set<PresentationDetent> {
        switch gridPresentation {
        case .fitted: [fitted]
        case .fittedOrFull: [fitted, .large]
        case .full: [.large]
        }
    }

    /// Whether the sheet has its row of actions: the Tabs sheet of a session that makes no tabs has none, nor the Panes
    /// sheet of one that neither splits nor zooms.
    private func selectionSheetHasActions(_ sheet: GhosttySurfaceSelectionSheet) -> Bool {
        switch sheet {
        case .windows: model.canCreateTopLevel
        case .panes: model.canSplitPane || model.canZoomPane
        }
    }

    @ViewBuilder
    private func selectionSheetContent(
        _ sheet: GhosttySurfaceSelectionSheet,
        windowProjection: GhosttyWindowSelectionSheetRenderProjection?,
        windowLayout: PanePreviewLayout.Metrics,
        paneTopologySize: CGSize,
        contentHeight: CGFloat,
        hasActions: Bool
    ) -> some View {
        switch sheet {
        case .windows(let session):
            if let windowProjection {
                GhosttyWindowSelectionSheet(
                    session: session,
                    projection: windowProjection,
                    topLevelNoun: model.topLevelNoun,
                    sessionName: presentation.sessionName,
                    terminalBackground: Color(uiColor: presentation.terminalTheme.terminalBackgroundUIColor),
                    terminalSeparator: Color(uiColor: presentation.terminalTheme.terminalCompositeSeparatorUIColor),
                    layout: windowLayout,
                    contentHeight: contentHeight,
                    commandFailureMessage: selectionSheetCommandFailureMessage,
                    askedCloseQuestion: askedCloseQuestion,
                    hasActions: hasActions,
                    onCreateWindow: createTopLevelAction,
                    onSelect: selectTopLevelFromSelectionSheet,
                    onRemoveWindow: closeTopLevelAction,
                    onRenameWindow: { id, name in model.renameTopLevel(id, to: name) },
                    onShowGroup: { shownWindowGroupID = $0 },
                    onCreateGroup: createTopLevelGroupFromSelectionSheet
                )
            }

        case .panes(let topLevelID):
            GhosttyPaneSelectionSheet(
                projection: model.paneSelectionSheetRenderProjection(topLevelID: topLevelID),
                topologySize: paneTopologySize,
                commandFailureMessage: selectionSheetCommandFailureMessage,
                askedCloseQuestion: askedCloseQuestion,
                hasActions: hasActions,
                onSplitPane: splitPaneAction(
                    topLevelID: topLevelID,
                    direction: GHOSTTY_SPLIT_DIRECTION_RIGHT,
                    event: "ui.tap.splitPane"
                ),
                onStackPane: splitPaneAction(
                    topLevelID: topLevelID,
                    direction: GHOSTTY_SPLIT_DIRECTION_DOWN,
                    event: "ui.tap.stackPane"
                ),
                onSetZoomed: zoomPaneAction,
                onSelect: selectPaneFromSelectionSheet,
                onRemovePane: closePaneAction(topLevelID: topLevelID),
                onRenamePane: { id, name in model.renamePane(id, to: name) },
                onFindPane: findPaneAction
            )
        }
    }

    /// The close the backend's server asked about: the open selection sheet asks it, else the screen.
    private var askedCloseQuestion: GhosttyCloseQuestion? {
        model.askedCloseConfirmation.map {
            GhosttyCloseQuestion(
                confirmation: $0,
                confirmIdentifier: "terminal.close.asked.confirm",
                answer: model.answerAskedCloseConfirmation(agreed:)
            )
        }
    }

    private var selectionSheetCommandFailureMessage: String? {
        guard case .commandFailure(let message) = model
            .terminalScreenPresentationProjection.statusOverlay
        else { return nil }
        return message
    }
}

/// The terminal as one accessibility element. While the focused pane's history offers older output, its action loads
/// it, as a person's scroll to the top does: VoiceOver's actions, Switch Control's menu, Full Keyboard Access and Voice
/// Control offer an element's actions, where a scroll to the top may be out of reach.
private struct GhosttyTerminalScreenAccessibilityMarker: View {
    let loadEarlierOutput: (() -> Void)?

    var body: some View {
        Color.clear
            .accessibilityElement()
            .accessibilityLabel("Terminal")
            .accessibilityIdentifier("terminal.screen")
            .accessibilityActions {
                if let loadEarlierOutput {
                    Button("Load Earlier Output", action: loadEarlierOutput)
                }
            }
    }
}

private struct GhosttyTerminalInputReadyAccessibilityMarker: View {
    let isReady: Bool

    @ViewBuilder
    var body: some View {
        if isReady {
            Color.clear
                .accessibilityElement()
                .accessibilityLabel("Terminal input ready")
                .accessibilityIdentifier("terminal.input.ready")
        }
    }
}

#if DEBUG
/// DEBUG probe, on under REMUX_UI_TESTING or REMUX_TRACE_COMPOSER_PERF:
/// counts body evaluations of the selected terminal screen and the
/// main-thread time of each composer-driven update pass, from invalidation to
/// the end of that run-loop iteration.
@MainActor
enum GhosttySurfaceScreenPerfProbe {
    static let isEnabled = ProcessInfo.processInfo.environment["REMUX_UI_TESTING"] == "1" ||
        ProcessInfo.processInfo.environment["REMUX_TRACE_COMPOSER_PERF"] == "1"

    private(set) static var bodyEvalCount: UInt64 = 0
    private(set) static var barEvalCount: UInt64 = 0
    private(set) static var updatePassCount: UInt64 = 0
    private(set) static var updatePassTotalNanos: UInt64 = 0
    private static var pendingPass: (startedAt: UInt64, evalsAtStart: UInt64)?

    static func recordBodyEval() {
        guard isEnabled else { return }
        bodyEvalCount &+= 1
    }

    static func recordBarEval() {
        guard isEnabled else { return }
        barEvalCount &+= 1
    }

    static func beginComposerUpdatePassIfNeeded() {
        guard isEnabled, pendingPass == nil else { return }
        pendingPass = (GhosttyRuntimeTrace.nowNanos(), bodyEvalCount)
        DispatchQueue.main.async {
            finishComposerUpdatePass()
        }
    }

    private static func finishComposerUpdatePass() {
        guard let pass = pendingPass else { return }
        pendingPass = nil
        let elapsedNanos = GhosttyRuntimeTrace.nowNanos() - pass.startedAt
        updatePassCount &+= 1
        updatePassTotalNanos &+= elapsedNanos
        GhosttyRuntimeTrace.perf(
            "composer.updatePass evals=\(bodyEvalCount - pass.evalsAtStart) elapsed_ms=\(GhosttyRuntimeTrace.elapsedMilliseconds(from: pass.startedAt))"
        )
    }

    static var markerValue: String {
        let totalMs = Double(updatePassTotalNanos) / 1_000_000
        return "evals=\(bodyEvalCount);barEvals=\(barEvalCount);"
            + "passes=\(updatePassCount);"
            + "passMs=\(String(format: "%.3f", totalMs))"
    }
}

private struct GhosttySurfaceScreenBodyEvalMarker: View {
    let value: String

    var body: some View {
        Color.clear
            .accessibilityElement()
            .accessibilityLabel("Body eval probe")
            .accessibilityValue(value)
            .accessibilityIdentifier("terminal.perf.bodyEvals")
    }
}

private struct GhosttyKeyboardContinuityAccessibilityMarker: View {
    let owner: GhosttyKeyboardOwner
    let isTerminalFirstResponder: Bool
    let keyboardWillHideCount: Int
    let liveViewportSize: CGSize
    let effectiveViewportSize: CGSize
    let bottomChromeHeight: CGFloat
    let screenSafeAreaBottom: CGFloat
    let isKeyboardTransitionActive: Bool
    let isAwaitingSystemKeyboard: Bool

    private var ownerLabel: String {
        switch owner {
        case .none: "none"
        case .terminal: "terminal"
        case .composer: "composer"
        }
    }

    var body: some View {
        Color.clear
            .accessibilityElement()
            .accessibilityLabel("Keyboard continuity")
            .accessibilityValue(
                "owner=\(ownerLabel);firstResponder=\(isTerminalFirstResponder);willHide=\(keyboardWillHideCount);"
                    + "liveViewport=\(liveViewportSize.traceLabel);"
                    + "effectiveViewport=\(effectiveViewportSize.traceLabel);"
                    + "bottomChrome=\(bottomChromeHeight.traceLabel);"
                    + "safeAreaBottom=\(screenSafeAreaBottom.traceLabel);"
                    + "transitionActive=\(isKeyboardTransitionActive);"
                    + "awaitingSystemKeyboard=\(isAwaitingSystemKeyboard)"
            )
            .accessibilityIdentifier("terminal.keyboard.continuity")
    }
}
#endif

private struct GhosttyRenderedBottomChromeHeightPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

enum GhosttyViewportSizing {
    static func normalizedHeight(_ height: CGFloat) -> CGFloat {
        guard height.isFinite, height > 0 else { return 0 }
        return ceil(height)
    }
}

private extension Optional where Wrapped == GhosttySurfaceSelectionSheet {
    var traceLabel: String {
        switch self {
        case .some(.windows):
            return "windows"
        case .some(.panes):
            return "panes"
        case .none:
            return "none"
        }
    }
}

private extension GhosttyKeyboardChromeMode {
    var traceLabel: String {
        switch self {
        case .hidden:
            return "hidden"
        case .system:
            return "system"
        }
    }
}

private extension CGSize {
    var traceLabel: String {
        "\(width.traceLabel)x\(height.traceLabel)"
    }
}

private extension CGFloat {
    var traceLabel: String {
        guard isFinite else { return "\(self)" }
        return String(format: "%.1f", Double(self))
    }
}

struct GhosttyTerminalViewportTraceLayoutContext: Equatable {
    let screenSize: CGSize
    let safeAreaInsets: EdgeInsets
    let keyboardMode: GhosttyKeyboardChromeMode
    let renderedKeyboardMode: GhosttyKeyboardChromeMode
    let bottomChromeHeight: CGFloat
    let softwareKeyboardOverlapHeight: CGFloat
    let lastSoftwareKeyboardOverlapHeight: CGFloat
    let selectionSheetKind: String
    let isViewportFrozen: Bool
    let transitionActive: Bool
    let transitionTarget: GhosttyKeyboardViewportTransitionTarget?
    let awaitingSystemKeyboard: Bool

    init(
        screenSize: CGSize,
        safeAreaInsets: EdgeInsets,
        keyboardMode: GhosttyKeyboardChromeMode,
        renderedKeyboardMode: GhosttyKeyboardChromeMode,
        bottomChromeHeight: CGFloat,
        softwareKeyboardOverlapHeight: CGFloat,
        lastSoftwareKeyboardOverlapHeight: CGFloat,
        selectionSheet: GhosttySurfaceSelectionSheet?,
        isViewportFrozen: Bool,
        transitionActive: Bool,
        transitionTarget: GhosttyKeyboardViewportTransitionTarget?,
        awaitingSystemKeyboard: Bool
    ) {
        self.screenSize = screenSize
        self.safeAreaInsets = safeAreaInsets
        self.keyboardMode = keyboardMode
        self.renderedKeyboardMode = renderedKeyboardMode
        self.bottomChromeHeight = bottomChromeHeight
        self.softwareKeyboardOverlapHeight = softwareKeyboardOverlapHeight
        self.lastSoftwareKeyboardOverlapHeight = lastSoftwareKeyboardOverlapHeight
        self.selectionSheetKind = selectionSheet.traceLabel
        self.isViewportFrozen = isViewportFrozen
        self.transitionActive = transitionActive
        self.transitionTarget = transitionTarget
        self.awaitingSystemKeyboard = awaitingSystemKeyboard
    }

    func traceFields() -> [String: String] {
        [
            "screen": screenSize.traceLabel,
            "safeTop": safeAreaInsets.top.traceLabel,
            "safeBottom": safeAreaInsets.bottom.traceLabel,
            "keyboardMode": keyboardMode.traceLabel,
            "renderedMode": renderedKeyboardMode.traceLabel,
            "bottomChrome": bottomChromeHeight.traceLabel,
            "keyboardOverlap": softwareKeyboardOverlapHeight.traceLabel,
            "lastKeyboardOverlap": lastSoftwareKeyboardOverlapHeight.traceLabel,
            "sheet": selectionSheetKind,
            "frozen": "\(isViewportFrozen)",
            "transitionActive": "\(transitionActive)",
            "transitionTarget": transitionTarget.traceLabel,
            "awaitingSystem": "\(awaitingSystemKeyboard)",
        ]
    }
}

struct GhosttyPhoneChromeLayout: Equatable {
    let screenSize: CGSize
    /// The controls are in a rail beside the terminal, not in a toolbar under it.
    var usesRail = false

    var isLandscape: Bool {
        screenSize.width > screenSize.height
    }

    var isCompact: Bool {
        isLandscape || screenSize.width < 420
    }

    var surfaceHorizontalPadding: CGFloat {
        isCompact ? 8 : 12
    }

    static let topPadding: CGFloat = 4

    var bottomPadding: CGFloat {
        isCompact ? 2 : 4
    }

    /// The bottom chrome's height with only the toolbar (or the find bar, as tall) in it: the space the terminal
    /// leaves for it. The composer and the keyboard cover more of the terminal instead.
    var restingBottomChromeHeight: CGFloat {
        usesRail ? 0 : toolbarHeight
    }

    var toolbarHeight: CGFloat {
        GhosttyKeyboardChromeSizing.baselineHeight + Self.topPadding + bottomPadding
    }

    /// The terminal's area in a screen of this size, as if no keyboard were up: all of it above the toolbar.
    var terminalSize: CGSize {
        GhosttyTerminalViewportCoordinator.normalized(
            CGSize(width: screenSize.width, height: screenSize.height - restingBottomChromeHeight)
        )
    }

    /// The part of the terminal's height that no whole row of cells fills.
    func heightUnderLastRow(cellPixelHeight: UInt32, scale: Double) -> CGFloat {
        guard cellPixelHeight > 0, scale.isFinite, scale > 0 else { return 0 }
        let pixels = (terminalSize.height * scale).rounded()
        return pixels.truncatingRemainder(dividingBy: CGFloat(cellPixelHeight)) / scale
    }
}

private enum GhosttyTerminalContainerSizePreferenceKey: PreferenceKey {
    static let defaultValue = CGSize.zero

    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        value = nextValue()
    }
}

struct GhosttySoftwareKeyboardVisibility {
    static func isVisible(
        frameEnd: CGRect,
        screenBounds: CGRect
    ) -> Bool {
        visibleOverlapHeight(frameEnd: frameEnd, screenBounds: screenBounds) > 0
    }

    static func visibleOverlapHeight(
        frameEnd: CGRect,
        screenBounds: CGRect
    ) -> CGFloat {
        guard frameEnd.width > 0, frameEnd.height > 0 else { return 0 }
        guard frameEnd.minY < screenBounds.maxY - 1 else { return 0 }

        let overlap = frameEnd.intersection(screenBounds)
        guard !overlap.isNull, overlap.height.isFinite, overlap.height > 0 else {
            return 0
        }
        return overlap.height
    }
}

extension TerminalTheme {
    var terminalSurfaceBackground: Color {
        Color(uiColor: terminalBackgroundUIColor)
    }

    var terminalChromeColorScheme: ColorScheme {
        isLight ? .light : .dark
    }

    var terminalKeyboardAppearance: UIKeyboardAppearance {
        switch terminalChromeColorScheme {
        case .light:
            .light
        case .dark:
            .dark
        @unknown default:
            .default
        }
    }
}

struct GhosttySurfaceScreenLifecycleProjection: Equatable {
    let scenePhase: ScenePhase
    let isSelected: Bool
    let shouldRefocusSystemKeyboard: Bool

    init(scenePhase: ScenePhase, isSelected: Bool) {
        self.scenePhase = scenePhase
        self.isSelected = isSelected
        switch scenePhase {
        case .active:
            self.shouldRefocusSystemKeyboard = isSelected
        case .inactive:
            self.shouldRefocusSystemKeyboard = false
        case .background:
            self.shouldRefocusSystemKeyboard = false
        @unknown default:
            self.shouldRefocusSystemKeyboard = false
        }
    }
}
