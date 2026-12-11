import XCTest
@testable import Remux

final class SessionRowActionsTests: XCTestCase {
    private let serverID = UUID()

    private func row(_ backend: SessionBackend = .tmux, isRecent: Bool = false, editsForm: Bool = true) -> SessionRow {
        SessionRow(
            session: RemoteSessionIdentity(serverID: serverID, locator: SessionLocator(backend: backend, name: "s")),
            saved: nil,
            isRecent: isRecent,
            editsForm: editsForm
        )
    }

    private func actions(
        _ backend: SessionBackend = .tmux,
        name: String = "s",
        open: Bool = false,
        saved: Bool = false,
        listed: Bool = false,
        reachable: Bool = true,
        renamesSpace: Bool = false,
        isRecent: Bool = false,
        editsForm: Bool = true
    ) -> SessionRowActions {
        SessionRowActions(
            SessionRowActions.Session(
                backend: backend,
                name: name,
                isOpen: open,
                isSaved: saved || open,
                isListed: listed,
                canReachComputer: reachable,
                renamesSpace: renamesSpace
            ),
            in: row(backend, isRecent: isRecent, editsForm: editsForm)
        )
    }

    /// Open on this phone: Disconnect; known on the computer: Delete; a phone's record that can't be deleted: Remove.
    func testEachStateOffersItsActions() {
        XCTAssertEqual(
            actions(open: true, listed: true),
            SessionRowActions(disconnects: true, edit: .edit, deletes: true)
        )
        XCTAssertEqual(actions(saved: true, listed: true), SessionRowActions(edit: .edit, deletes: true))
        XCTAssertEqual(actions(listed: true), SessionRowActions(deletes: true))
        // Saved, and its computer hasn't listed it (yet, or any more): only the phone's record can go.
        XCTAssertEqual(actions(saved: true), SessionRowActions(edit: .edit, removes: true))
        // Open, whatever the last list said: it is there.
        XCTAssertEqual(actions(open: true), SessionRowActions(disconnects: true, edit: .edit, deletes: true))
    }

    /// Recent is the phone's history: Remove, never Delete, even for a session its computer lists.
    func testRecentOffersRemoveNotDelete() {
        XCTAssertEqual(
            actions(saved: true, listed: true, isRecent: true),
            SessionRowActions(edit: .edit, removes: true)
        )
    }

    /// A computer that can't be reached can't end anything: the row offers Remove where it would offer Delete.
    func testUnreachableComputerOffersRemoveInDeletesPlace() {
        XCTAssertEqual(
            actions(saved: true, listed: true, reachable: false),
            SessionRowActions(edit: .edit, removes: true)
        )
        XCTAssertEqual(
            actions(open: true, listed: true, reachable: false),
            SessionRowActions(disconnects: true, edit: .edit, removes: true)
        )
        // Listed before, never saved: nothing to remove, and nothing to delete while it can't be reached.
        XCTAssertTrue(actions(listed: true, reachable: false).isEmpty)
    }

    /// Herdr refuses to delete its default session, so it is never offered Delete; a record of it can be removed.
    func testHerdrDefaultSessionIsNeverDeleted() {
        XCTAssertEqual(
            actions(.herdr, name: "default", open: true, listed: true),
            SessionRowActions(disconnects: true, edit: .edit, removes: true)
        )
        XCTAssertTrue(actions(.herdr, name: "default", listed: true).isEmpty)
        XCTAssertEqual(actions(.herdr, name: "notes", listed: true), SessionRowActions(deletes: true))
        // tmux has no default session; one called "default" ends as any other.
        XCTAssertEqual(actions(.tmux, name: "default", listed: true), SessionRowActions(deletes: true))
    }

    /// Edit opens a tmux or Herdr session's form where the list can show it; a Herdr core session has no form, and
    /// renames its space instead, while it can.
    func testEditAndRename() {
        XCTAssertEqual(actions(saved: true, listed: true, editsForm: false), SessionRowActions(deletes: true))
        XCTAssertEqual(actions(.herdrCore, saved: true, listed: true), SessionRowActions(deletes: true))
        XCTAssertEqual(
            actions(.herdrCore, open: true, listed: true, renamesSpace: true),
            SessionRowActions(disconnects: true, edit: .rename, deletes: true)
        )
        XCTAssertEqual(
            actions(.herdrCore, open: true, listed: true, renamesSpace: true, editsForm: false).edit,
            .rename
        )
    }

    /// A full swipe takes only what changes nothing on the computer and nothing the phone can't get back.
    func testFullSwipeTakesOnlyDisconnectOrEdit() {
        XCTAssertTrue(actions(open: true, listed: true).allowsFullSwipe)
        XCTAssertTrue(actions(saved: true, listed: true).allowsFullSwipe)
        XCTAssertFalse(actions(listed: true).allowsFullSwipe)
        XCTAssertFalse(actions(saved: true, isRecent: true, editsForm: false).allowsFullSwipe)
        XCTAssertFalse(actions(.herdrCore, open: false, saved: true, listed: true).allowsFullSwipe)
        XCTAssertFalse(
            actions(.herdrCore, open: false, saved: true, listed: true, renamesSpace: true).allowsFullSwipe
        )
    }

    // MARK: - The question

    func testQuestionsSayWhatEnds() {
        let session = RemoteSessionIdentity(serverID: serverID, locator: SessionLocator(backend: .tmux, name: "build"))
        let running = SessionDeleteQuestion(session: session, name: "build", serverName: "Mac mini", ending: .running)
        XCTAssertEqual(running.confirmation, GhosttyCloseConfirmation(
            title: "Delete Session?",
            message: "“build” will end on Mac mini, and the programs in it will stop.",
            action: "Delete Session",
            deletesSession: true
        ))
        let stopped = SessionDeleteQuestion(session: session, name: "notes", serverName: "Mac mini", ending: .stopped)
        XCTAssertEqual(
            stopped.confirmation.message,
            "“notes” will be deleted from Mac mini. It's stopped, so no programs are running in it."
        )
        XCTAssertEqual(SessionDeletePrompt.question(stopped).title, "Delete Session?")
    }

    // MARK: - Ending on the computer

    func testTmuxIsAskedToKillTheSessionByItsExactName() {
        let command = RemoteSessionEnd.command(
            for: SessionLocator(backend: .tmux, name: "api's $(x)"),
            executable: "/opt/homebrew/bin/tmux"
        )
        XCTAssertTrue(command.contains(#"exec "$resolved" kill-session -t "=$session""#), command)
        XCTAssertTrue(command.contains(#"session=$(printf %b "$2")"#), command)
        XCTAssertTrue(command.contains(RemoteShellArgument.octalEncoded("api's $(x)")), command)
        XCTAssertFalse(command.contains("api's"), command)
    }

    func testHerdrIsAskedToStopThenDeleteTheSession() throws {
        let command = RemoteSessionEnd.command(for: SessionLocator(backend: .herdr, name: "notes"), executable: "herdr")
        let stop = try XCTUnwrap(command.range(of: #""$resolved" session stop "$session" --json > /dev/null 2>&1"#))
        let delete = try XCTUnwrap(command.range(of: #"exec "$resolved" session delete "$session" --json"#))
        XCTAssertLessThan(stop.lowerBound, delete.lowerBound)
    }

    /// Herdr's refusal is its JSON error's message; tmux's is its own line.
    func testARefusalIsSaidInTheProgramsWords() {
        let marker = RemoteProgramCommand.readyMarker
        let herdr = RemuxSSHExecResult(
            exitStatus: 1,
            stdout: Data(),
            stderr: Data("""
            \(marker)
            {"error":{"code":"session_delete_failed","message":"deleting the default session is not supported"}}

            """.utf8)
        )
        XCTAssertThrowsError(try RemoteSessionEnd.check(herdr, backend: .herdr)) { error in
            XCTAssertEqual(
                error as? RemoteSessionEndError,
                .refused("deleting the default session is not supported")
            )
        }
        let tmux = RemuxSSHExecResult(
            exitStatus: 1,
            stdout: Data(),
            stderr: Data("\(marker)\ncan't find session: build\n".utf8)
        )
        XCTAssertThrowsError(try RemoteSessionEnd.check(tmux, backend: .tmux)) { error in
            XCTAssertEqual(error as? RemoteSessionEndError, .refused("can't find session: build"))
        }
        XCTAssertNoThrow(try RemoteSessionEnd.check(
            RemuxSSHExecResult(exitStatus: 0, stdout: Data(), stderr: Data()), backend: .tmux
        ))
    }

    func testAMissingProgramIsSaid() {
        let result = RemuxSSHExecResult(
            exitStatus: 127,
            stdout: Data(),
            stderr: Data("\(RemoteProgramCommand.notFoundMarker)\n".utf8)
        )
        XCTAssertThrowsError(try RemoteSessionEnd.check(result, backend: .herdr)) { error in
            XCTAssertEqual(error as? RemoteSessionEndError, .program("Herdr wasn't found on this server."))
        }
    }
}
