import Foundation

/// A `remux://open` link to a session on a saved server, as another app or a notification sends it:
///
///     remux://open?host=build.example.test&user=builder&session=ops
///
/// `host` (the server's address, or the name it was saved under) and `session` are required; `user`, `port`
/// and `backend` (`tmux`, the default, or `herdr`) narrow the match. A link names a server and carries no
/// credentials, so it reaches only a server this phone already saved: it never adds one or connects anywhere new.
struct RemuxDeepLink: Equatable, Sendable {
    static let scheme = "remux"

    let host: String
    let port: Int?
    let username: String?
    let locator: SessionLocator

    init(host: String, port: Int? = nil, username: String? = nil, locator: SessionLocator) {
        self.host = host
        self.port = port
        self.username = username
        self.locator = locator
    }

    init?(url: URL) {
        guard url.scheme?.lowercased() == Self.scheme,
              url.host()?.lowercased() == "open",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else {
            return nil
        }
        func value(_ name: String) -> String? {
            guard let value = items.first(where: { $0.name == name })?.value?
                .trimmingCharacters(in: .whitespaces), !value.isEmpty else {
                return nil
            }
            return value
        }

        // The session name is read as sent: discovery keeps a name's surrounding spaces, and so does the match.
        // Control characters are refused, since the remote shell drops a trailing newline from the name it attaches.
        guard let host = value("host"),
              let session = items.first(where: { $0.name == "session" })?.value,
              !session.trimmingCharacters(in: .whitespaces).isEmpty,
              !session.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            return nil
        }
        let backend: SessionBackend
        if let name = value("backend") {
            guard let named = SessionBackend(rawValue: name.lowercased()) else { return nil }
            backend = named
        } else {
            backend = .tmux
        }
        // tmux reads `:` and `.` in a target as a window and a pane, even after `=`, and never puts them in a
        // session's name, so a tmux link carrying them would move the desktop client to another window.
        if backend == .tmux, session.contains(where: { $0 == ":" || $0 == "." }) { return nil }
        var port: Int?
        if let text = value("port") {
            guard let number = Int(text), (1...65535).contains(number) else { return nil }
            port = number
        }

        self.init(
            host: host,
            port: port,
            username: value("user"),
            locator: SessionLocator(backend: backend, name: session)
        )
    }

    /// The one saved server the link names, or nil when none or several match: an ambiguous link opens
    /// nothing rather than guess. `host` is matched against each server's address, then, when no address
    /// matches, against the name it was saved under, as the server list shows it.
    func server(in servers: [SavedServer]) -> SavedServer? {
        let narrowed = servers.filter { server in
            (port.map { $0 == server.port } ?? true)
                && (username.map { $0 == server.username } ?? true)
        }
        for key in [\SavedServer.host, \SavedServer.displayName] {
            let matches = narrowed.filter { $0[keyPath: key].caseInsensitiveCompare(host) == .orderedSame }
            if !matches.isEmpty {
                return matches.count == 1 ? matches[0] : nil
            }
        }
        return nil
    }
}
