import SwiftUI
import UIKit
import XCTest
@testable import Remux

/// Resizing the production screen must preserve the live session and its compose draft.
@MainActor
final class GhosttySurfaceScreenResizeTests: XCTestCase {
    func testRegularWidthResizingPreservesSessionAndComposerDraft() async throws {
        let server = SavedServer(displayName: "Test Host", host: "host.example.test", username: "tester")
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "main")
        let target = SessionTarget(server: server, workspace: workspace,
            sshAuth: .password(username: server.username, password: "test",
                identityID: server.identityID, displayLabel: server.displayName))
        let transport = ResizeTestTmuxTransport()
        var updates: [TerminalRuntimeStateUpdate] = []
        let model = TmuxScreenModel(target: target, sessionInstanceID: UUID(),
            transportFactory: { _ in transport }, onRuntimeStateChange: { updates.append($0) })
        let composer = GhosttyComposerModel()
        composer.isPresented = true
        composer.draft = "Keep this draft\nwhen the screen resizes"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let screen = GhosttySurfaceScreen(
            model: model.terminalScreenAdapter,
            presentation: GhosttySurfaceScreenPresentation(workspaceID: workspace.id,
                sessionName: workspace.sessionName, serverName: server.displayName,
                terminalTheme: .remuxDark, toolbarKeys: .default, loadingTitle: "Opening Session"),
            isSelected: true, composer: composer,
            shortcutStore: ShortcutStore(repository: FileBackedShortcutRepository(rootURL: root)),
            attachmentTransferServiceFactory: { FailingComposerAttachmentTransferService() },
            onReconnect: {}, onCloseSession: {}, onRestartSession: {}, onShowSessions: {},
            onShowLibrary: {}, onUpdateCredentials: {}, onEditServer: {}, onTrustHostKey: {}
        )
        .readsTerminalControlsPlacement()
        .environment(\.horizontalSizeClass, .regular)
        .environment(\.scenePhase, .active)
        let host = UIHostingController(rootView: screen)
        host.safeAreaRegions = []
        let portrait = CGSize(width: 720, height: 1000)
        let landscape = CGSize(width: 1000, height: 720)
        let window = UIWindow(frame: CGRect(origin: .zero, size: portrait))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        model.setSelected(true)
        model.handleAppLifecyclePhase(.active)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            try? FileManager.default.removeItem(at: root)
            Task { await model.stop() }
        }

        try await waitUntil("the terminal did not become ready", in: host) {
            model.session?.state == .ready && self.runtimeState(model) == .connected
        }
        try await waitUntil("the compose draft was not displayed", in: host) {
            self.textViews(in: host.view).contains { $0.text == composer.draft }
        }
        let draft = composer.draft
        let initialSize = try XCTUnwrap(model.carriedClientSize)
        updates.removeAll()

        for size in [landscape, portrait] {
            window.frame = CGRect(origin: .zero, size: size)
            host.view.frame = window.bounds
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            try await waitUntil("the terminal did not resize to \(size)", in: host) {
                guard let clientSize = model.carriedClientSize else { return false }
                return size == landscape
                    ? clientSize.cols > initialSize.cols
                    : clientSize.cols == initialSize.cols
            }
            try await waitUntil("the terminal or compose draft did not recover after resizing", in: host) {
                self.runtimeState(model) == .connected
                    && self.textViews(in: host.view).contains { $0.text == draft }
            }
            XCTAssertEqual(model.session?.state, .ready)
            XCTAssertFalse(model.isDisconnected)
            XCTAssertTrue(composer.isPresented)
            XCTAssertEqual(composer.draft, draft)
            XCTAssertFalse(updates.contains { $0.state.disconnectedReason != nil },
                "resizing must not disconnect the session, even temporarily")
        }

        // Unfolding the phone passes through sizes the terminal never has at rest: only the last one is sent.
        let sentBefore = await transport.clientSizes.count
        for size in [CGSize(width: 720, height: 600), CGSize(width: 1000, height: 480), landscape] {
            window.frame = CGRect(origin: .zero, size: size)
            host.view.frame = window.bounds
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
        }
        try await waitUntil("the terminal did not resize after the display changed", in: host) {
            (model.carriedClientSize?.cols ?? 0) > initialSize.cols
        }
        try await Task.sleep(for: .milliseconds(500))
        let sent = await transport.clientSizes.dropFirst(sentBefore)
        XCTAssertEqual(sent.count, 1, "sizes sent while the display changed: \(sent)")
        await model.stop()
    }

    private func runtimeState(_ model: TmuxScreenModel) -> TerminalRuntimeState {
        TerminalReadinessProjector.runtimeState(model.terminalScreenAdapter.terminalScreenPresentationProjection.readiness)
    }

    private func textViews(in view: UIView) -> [UITextView] {
        (view as? UITextView).map { [$0] } ?? view.subviews.flatMap { textViews(in: $0) }
    }

    private func waitUntil(_ message: String, in host: UIViewController, condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            host.view.layoutIfNeeded()
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail(message)
        throw TestTimeout()
    }

    private struct TestTimeout: Error {}
}

/// Answers commands as they arrive, so additional startup queries cannot shift the pane's reply.
private actor ResizeTestTmuxTransport: TmuxControlTransport {
    nonisolated let receivedBytes: AsyncThrowingStream<Data, Error>
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private var partialLine = ""
    private var nextCommand = 2
    private(set) var clientSizes: [String] = []

    init() {
        (receivedBytes, continuation) = AsyncThrowingStream.makeStream()
    }

    func start(initialViewport: TmuxControlViewport?) async throws {
        continuation.yield(Data("%begin 1 1 0\n%end 1 1 0\n%session-changed $42 main\n".utf8))
    }

    func send(_ data: Data) async throws {
        if TmuxControlClientExit.isRequested(in: data) {
            continuation.finish()
            return
        }
        partialLine += String(decoding: data, as: UTF8.self)
        while let newline = partialLine.firstIndex(of: "\n") {
            let line = String(partialLine[..<newline])
            partialLine = String(partialLine[partialLine.index(after: newline)...])
            for command in line.components(separatedBy: " ; ") {
                let number = nextCommand
                nextCommand += 1
                if command.hasPrefix("refresh-client"), command.contains("-C") { clientSizes.append(command) }
                let body: String
                if command.contains("#{version}") {
                    body = "3.1\n"
                } else if command.hasPrefix("list-windows"), command.contains("#{session_id}") {
                    body = "$42 @0 1 %0 83 44 b7dd,83x44,0,0,0 b7dd,83x44,0,0,0 window-0\n"
                } else if command.hasPrefix("list-windows") {
                    body = "@0 0 \n"
                } else if command.hasPrefix("list-panes"), command.contains("#{cursor_flag}") {
                    body = "%0;83;44;0;0;off;0;0;1;;;;0;1;4294967295;4294967295;0;1;0;0;0;0;0;0;0;0;0;0;43;8,16;VT10x;zsh;/home/test\n"
                } else if command.hasPrefix("list-panes") {
                    body = "%0;83;44;0;0;0;0;b7dd,83x44,0,0,0;\n"
                } else {
                    body = ""
                }
                continuation.yield(Data("%begin \(number) \(number) 1\n\(body)%end \(number) \(number) 1\n".utf8))
            }
        }
    }

    func close(disposition: TmuxControlTransportCloseDisposition) async {
        continuation.finish()
    }
}
