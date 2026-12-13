import Foundation
import XCTest
@testable import Remux

/// The words for each problem, in each place that says it.
final class BackendProblemTests: XCTestCase {
    func testNothingFoundOnAutomatic() {
        let problem = BackendProblem(.notFound, path: nil)
        XCTAssertEqual(problem, .notFound)
        XCTAssertEqual(problem.pathNote(for: .tmux), "Remux couldn't find tmux on this server.")
        XCTAssertEqual(
            problem.message(for: .herdr),
            "Remux couldn't find Herdr on this server. Install it, or set its path in Edit Server."
        )
        XCTAssertNil(problem.detail)
        XCTAssertTrue(problem.isFixedByPath)
    }

    func testNothingThatCanRunAtThePathSet() {
        let problem = BackendProblem(.notFound, path: "/opt/tools/tmux")
        XCTAssertEqual(problem, .notAtPath("/opt/tools/tmux"))
        XCTAssertEqual(problem.pathNote(for: .tmux), "Remux can't run tmux from this path.")
        XCTAssertEqual(
            problem.message(for: .tmux),
            "Remux can't run tmux from /opt/tools/tmux. Check the path in Edit Server."
        )
        XCTAssertTrue(problem.isFixedByPath)
    }

    func testAProgramTheServerCannotStart() {
        let message = "sh: 1: exec: /opt/tools/tmux: Exec format error"
        let atPath = BackendProblem(.couldNotStart(message), path: "/opt/tools/tmux")
        XCTAssertEqual(atPath.pathNote(for: .tmux), "Running it failed:")
        XCTAssertEqual(atPath.detail, message)
        XCTAssertEqual(atPath.message(for: .tmux), "Running /opt/tools/tmux failed.")
        XCTAssertEqual(BackendProblem(.couldNotStart(message), path: nil).message(for: .tmux), "Running tmux failed.")
        XCTAssertTrue(atPath.isFixedByPath)
    }

    /// The program ran and reported an error: its path isn't the cause, so there is no "Check path".
    func testAProgramThatRanAndFailed() {
        let problem = BackendProblem(.failed("protocol version mismatch (client 8, server 7)"), path: nil)
        XCTAssertEqual(problem.pathNote(for: .tmux), "Running it failed:")
        XCTAssertEqual(problem.message(for: .tmux), "Running tmux failed.")
        XCTAssertEqual(problem.detail, "protocol version mismatch (client 8, server 7)")
        XCTAssertFalse(problem.isFixedByPath)

        let silent = BackendProblem(.failed(""), path: nil)
        XCTAssertNil(silent.detail)
        XCTAssertEqual(silent.pathNote(for: .tmux), "Running it failed.")
    }

    func testAnOldHerdr() {
        let problem = BackendProblem.unsupportedVersion("0.9.2")
        XCTAssertEqual(problem.pathNote(for: .herdr), "Herdr 0.9.2 is installed. Remux needs 0.9.3 or later.")
        XCTAssertEqual(
            problem.message(for: .herdr),
            "Herdr 0.9.2 on this server is too old. Remux needs 0.9.3 or later."
        )
        XCTAssertFalse(problem.isFixedByPath)
    }

    /// Ubuntu 20.04's tmux, as it reports its version.
    func testAnOldTmux() {
        let reason = BackendProblem.unsupportedVersion("3.0a").disconnectReason(for: .tmux)
        XCTAssertEqual(reason, TerminalDisconnectReason(
            kind: .backendUnavailable(.tmux),
            message: "tmux 3.0a on this server is too old. Remux needs 3.1 or later."
        ))
        XCTAssertFalse(reason.allowsAutomaticReconnect)
    }

    /// Anything Edit Server or an update fixes leaves the backend unavailable, which doesn't reconnect on its
    /// own; a program that ran and failed is a session that ended.
    func testOnTheSessionsScreen() {
        let unavailable = BackendProblem(.couldNotStart("sh: 1: exec: /opt/tools/herdr: Permission denied"), path: nil)
            .disconnectReason(for: .herdr)
        XCTAssertEqual(unavailable, TerminalDisconnectReason(
            kind: .backendUnavailable(.herdr),
            message: "Running Herdr failed.",
            detail: "sh: 1: exec: /opt/tools/herdr: Permission denied"
        ))
        XCTAssertFalse(unavailable.allowsAutomaticReconnect)

        let ended = BackendProblem(.failed("lost server"), path: nil).disconnectReason(for: .tmux)
        XCTAssertEqual(ended, TerminalDisconnectReason(
            kind: .remoteExit,
            message: "Running tmux failed.",
            detail: "lost server"
        ))
    }

    func testDiscoveryErrorsThatAreTheProgramsAreProblems() {
        XCTAssertEqual(
            BackendProblem(discoveryError: RemoteProgramFailure.notFound, path: "/opt/herdr"),
            .notAtPath("/opt/herdr")
        )
        XCTAssertEqual(
            BackendProblem(
                discoveryError: HerdrSessionDiscoveryError.unsupportedVersion(HerdrVersion(major: 0, minor: 9, patch: 0)),
                path: nil
            ),
            .unsupportedVersion("0.9.0")
        )
        XCTAssertNil(BackendProblem(discoveryError: HerdrSessionDiscoveryError.incompleteOutput, path: nil))
        XCTAssertNil(BackendProblem(
            discoveryError: TmuxSessionDiscoveryError.remoteExit(status: 1, stderr: "This account is currently not available.\n"),
            path: nil
        ))
    }
}
