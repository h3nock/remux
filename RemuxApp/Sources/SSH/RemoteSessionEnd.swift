import Foundation

/// Why a tmux or Herdr session wasn't ended on its server, in the words of the program that refused.
enum RemoteSessionEndError: Error, Equatable, LocalizedError {
    /// tmux or Herdr ran and said no.
    case refused(String)
    /// The program isn't there, or the server's startup files failed before it ran.
    case program(String)

    var errorDescription: String? {
        switch self {
        case .refused(let message), .program(let message): message
        }
    }
}

/// Ends a tmux or Herdr TUI session on its server, as the person's Delete asks, in one exec on the server's SSH
/// connection: tmux kills the session; Herdr stops it and deletes it, as its own client does it with `herdr session
/// stop` and `herdr session delete` (Herdr `cli.rs` `session_stop`, `session_delete`; there is no other client of them).
enum RemoteSessionEnd {
    /// The command for `session`, a tmux or Herdr session by its name, through `executable`. tmux's `=` prevents
    /// prefix matching. Delete excludes names starting with `$` before asking for confirmation. Herdr's stop comes first, whatever the
    /// phone last knew of the session: it refuses a session that isn't running, which is then deleted all the same,
    /// and one it couldn't stop is still running, which its delete refuses, so the delete's answer is the outcome.
    static func command(for session: SessionLocator, executable: String) -> String {
        let end: [String] = switch session.backend {
        case .tmux:
            [#"exec "$resolved" kill-session -t "=$session""#]
        case .herdr:
            [
                #""$resolved" session stop "$session" --json > /dev/null 2>&1"#,
                #"exec "$resolved" session delete "$session" --json"#,
            ]
        case .herdrCore:
            preconditionFailure("A Herdr core session ends through its computer's link (HerdrCoreLink.close).")
        }
        return RemoteProgramCommand.command(
            program: executable,
            arguments: [session.name],
            body: ["LC_ALL=C", "export LC_ALL", #"session=$(printf %b "$2")"#] + end
        )
    }

    /// Whether the run ended the session; throws what kept it from that.
    static func check(_ result: RemuxSSHExecResult, backend: SessionBackend) throws {
        guard result.exitStatus != 0 else { return }
        let stderr = String(decoding: result.stderr, as: UTF8.self)
        switch RemoteProgramFailure(exitStatus: result.exitStatus, stderr: stderr) {
        case .failed(let message)?:
            throw RemoteSessionEndError.refused(Self.words(message, backend: backend))
        case .notFound?:
            throw RemoteSessionEndError.program("\(backend.displayName) wasn't found on this server.")
        case .couldNotStart(let message)?:
            throw RemoteSessionEndError.program(message)
        case nil:
            let detail = RemoteProgramCommand.startupMessage(in: stderr)
            throw RemoteSessionEndError.program(
                detail ?? "The command on this server exited with status \(result.exitStatus)."
            )
        }
    }

    /// Herdr answers `--json` with `{"error":{"code":…,"message":…}}`, whose message is its words; tmux says its own.
    private static func words(_ message: String, backend: SessionBackend) -> String {
        guard backend == .herdr,
              let error = try? JSONDecoder().decode(HerdrError.self, from: Data(message.utf8))
        else { return message }
        return error.error.message
    }

    private struct HerdrError: Decodable {
        struct Body: Decodable {
            let message: String
        }

        let error: Body
    }
}
