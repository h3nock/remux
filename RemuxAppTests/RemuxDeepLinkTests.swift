import XCTest
@testable import Remux

final class RemuxDeepLinkTests: XCTestCase {
    func testParsesHostSessionAndOptionalNarrowing() throws {
        let link = try XCTUnwrap(RemuxDeepLink(url: url(
            "remux://open?host=build.example.test&user=builder&port=2222&session=ops&backend=herdr"
        )))
        XCTAssertEqual(link, RemuxDeepLink(
            host: "build.example.test",
            port: 2222,
            username: "builder",
            locator: SessionLocator(backend: .herdr, name: "ops")
        ))
    }

    func testDefaultsToTmuxAndKeepsSessionNameAsSent() throws {
        let link = try XCTUnwrap(RemuxDeepLink(url: url("remux://open?host=mac&session=mission%20control")))
        XCTAssertEqual(link.locator, SessionLocator(backend: .tmux, name: "mission control"))
        XCTAssertNil(link.username)
        XCTAssertNil(link.port)
    }

    func testRejectsLinksMissingWhatTheyNeedOrNamingSomethingElse() {
        for text in [
            "remux://open?session=ops",
            "remux://open?host=mac",
            "remux://open?host=mac&session=",
            "remux://connect?host=mac&session=ops",
            "https://open?host=mac&session=ops",
            "remux://open?host=mac&session=ops&backend=screen",
            "remux://open?host=mac&session=ops&port=0",
            "remux://open?host=mac&session=ops&port=ssh",
        ] {
            XCTAssertNil(RemuxDeepLink(url: url(text)), text)
        }
    }

    func testMatchesOnlyOneSavedServer() {
        let mac = SavedServer(displayName: "Mac", host: "mac.tail.test", username: "me", identityID: UUID())
        let macRoot = SavedServer(displayName: "Mac root", host: "mac.tail.test", username: "root", identityID: UUID())
        let other = SavedServer(displayName: "Box", host: "box.tail.test", username: "me", identityID: UUID())
        let servers = [mac, macRoot, other]

        XCTAssertNil(link(host: "MAC.tail.test").server(in: servers), "two accounts on one host is ambiguous")
        XCTAssertEqual(link(host: "MAC.tail.test", user: "me").server(in: servers), mac)
        XCTAssertEqual(link(host: "box.tail.test").server(in: servers), other)
        XCTAssertNil(link(host: "box.tail.test", port: 2222).server(in: servers))
        XCTAssertNil(link(host: "unknown.tail.test").server(in: servers), "a link never reaches an unsaved server")
    }

    private func link(host: String, user: String? = nil, port: Int? = nil) -> RemuxDeepLink {
        RemuxDeepLink(host: host, port: port, username: user, locator: SessionLocator(backend: .tmux, name: "ops"))
    }

    private func url(_ text: String) -> URL {
        URL(string: text)!
    }
}
