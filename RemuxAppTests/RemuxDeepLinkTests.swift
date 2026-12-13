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

    func testKeepsTheSpacesAroundASessionName() throws {
        let link = try XCTUnwrap(RemuxDeepLink(url: url("remux://open?host=mac&session=%20ops%20")))
        XCTAssertEqual(link.locator.name, " ops ")
    }

    func testKeepsDotsInHerdrNamesButNotTmuxTargets() throws {
        let herdr = try XCTUnwrap(RemuxDeepLink(url: url("remux://open?host=mac&session=v1.2&backend=herdr")))
        XCTAssertEqual(herdr.locator, SessionLocator(backend: .herdr, name: "v1.2"))
        XCTAssertNil(RemuxDeepLink(url: url("remux://open?host=mac&session=ops%3A1")))
        XCTAssertNil(RemuxDeepLink(url: url("remux://open?host=mac&session=ops.1")))
    }

    func testRejectsLinksMissingWhatTheyNeedOrNamingSomethingElse() {
        for text in [
            "remux://open?session=ops",
            "remux://open?host=mac",
            "remux://open?host=mac&session=",
            "remux://open?host=mac&session=%20%20",
            "remux://open?host=mac&session=ops%0A",
            "remux://open?host=mac&session=o%09ps&backend=herdr",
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

    func testMatchesTheSavedNameWhenNoAddressDoes() {
        let mac = SavedServer(displayName: "carbon", host: "carbon.tail.test", username: "me", identityID: UUID())
        let named = SavedServer(displayName: "box.tail.test", host: "10.0.0.2", username: "me", identityID: UUID())
        let box = SavedServer(displayName: "Box", host: "box.tail.test", username: "me", identityID: UUID())
        let twins = [
            SavedServer(displayName: "twin", host: "a.tail.test", username: "me", identityID: UUID()),
            SavedServer(displayName: "Twin", host: "b.tail.test", username: "me", identityID: UUID()),
        ]

        XCTAssertEqual(link(host: "Carbon").server(in: [mac, box]), mac)
        XCTAssertEqual(link(host: "box.tail.test").server(in: [named, box]), box, "an address wins over a name")
        XCTAssertNil(link(host: "twin").server(in: twins), "two servers saved under one name is ambiguous")
        XCTAssertNil(link(host: "carbon", user: "root").server(in: [mac]))
    }

    private func link(host: String, user: String? = nil, port: Int? = nil) -> RemuxDeepLink {
        RemuxDeepLink(host: host, port: port, username: user, locator: SessionLocator(backend: .tmux, name: "ops"))
    }

    private func url(_ text: String) -> URL {
        URL(string: text)!
    }
}
