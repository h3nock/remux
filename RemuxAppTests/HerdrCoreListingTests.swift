import Foundation
import XCTest
@testable import Remux

/// A core's spaces as the desktop arranges them, from its layout and its terminals' labels, and the terminals in none.
final class HerdrCoreListingTests: XCTestCase {
    private typealias Listing = HerdrCoreListing

    /// Spaces and tabs come from the layout in its order, two with the same name kept apart by their ids, one with
    /// no tabs kept; a tab holds its tree's live terminals, then its floating blocks'. A finished terminal isn't
    /// listed, and one the layout places isn't listed again under the computer.
    func testSpacesAndTabsComeFromTheLayout() throws {
        let layout = #"""
        {"spaces":[
          {"id":"s1","name":"work","tabs":[{"id":"a","root":{"id":"r","type":"row","children":[
            {"id":"p1","type":"block","content":{"terminal":"t1"}},
            {"id":"p2","type":"block","content":{"terminal":"t3"}}]}}]},
          {"id":"s2","name":"work","tabs":[{"id":"b","root":{"id":"q","type":"row","children":[
            {"id":"p3","type":"block","content":{"mod":"board"},"floating":[{"id":"f","content":{"terminal":"t2"},"edge":"bottom"}]}]}}]},
          {"id":"s3","name":"empty","tabs":[]}]}
        """#
        let listing = try Self.listing(
            [Self.record("t1"), Self.record("t2"), Self.record("t3", state: "finished")],
            layout: layout
        )
        XCTAssertEqual(listing.core, "c0re")
        XCTAssertEqual(listing.spaces, [
            Listing.Space(id: "s1", name: "work", automaticName: "/", tabs: [Listing.Tab(id: "a", terminals: ["t1"])]),
            Listing.Space(id: "s2", name: "work", automaticName: "~", tabs: [Listing.Tab(id: "b", terminals: ["t2"], panes: [])]),
            Listing.Space(id: "s3", name: "empty", automaticName: "~", tabs: []),
        ])
        XCTAssertEqual(listing.terminals, [])
        XCTAssertEqual(listing.sessions.map(\.core), [
            HerdrCoreSessionID(core: "c0re", place: .space("s1")),
            HerdrCoreSessionID(core: "c0re", place: .space("s2")),
            HerdrCoreSessionID(core: "c0re", place: .space("s3")),
        ])
        XCTAssertEqual(listing.sessions.map(\.name), ["work", "work", "empty"])
    }

    /// A live terminal the layout doesn't place goes where its labels say, as the desktop adopts it, in address
    /// order: into its tab, a new tab for none, or a new space, unnamed and so called after its folder. One with
    /// no space label, or an empty one, is listed under the computer.
    /// A tab's panes, whose agents are its agents and its dot's, are its tree's terminals and those placed by their
    /// labels: one only in a floating block is a tile and no pane; one the desktop adopted into a pane while its
    /// floating block stays (app `window.rs` `adopt_layouts`; `layout.rs` split keeps the old block) is a pane, and
    /// one tile.
    func testATabsPanesAreItsTreesAndThoseItsLabelsPlace() throws {
        let layout = #"""
        {"spaces":[{"id":"s1","name":"work","tabs":[{"id":"a","root":{"id":"r","type":"row","children":[
          {"id":"p1","type":"block","content":{"terminal":"t1"},"floating":[
            {"id":"f1","content":{"terminal":"t2"},"edge":"right"},{"id":"f2","content":{"terminal":"t3"},"edge":"left"}]},
          {"id":"p2","type":"block","content":{"terminal":"t2"}}]}}]}]}
        """#
        let listing = try Self.listing(
            [Self.record("t1"), Self.record("t2"), Self.record("t3"), Self.record("t4", labels: ["herdr.space": "s1", "herdr.tab": "a"])],
            layout: layout
        )
        XCTAssertEqual(listing.spaces.first?.tabs, [Listing.Tab(id: "a", terminals: ["t1", "t2", "t3", "t4"], panes: ["t1", "t2", "t4"])])
    }

    func testATerminalTheLayoutDoesntPlaceGoesWhereItsLabelsSay() throws {
        let layout = #"{"spaces":[{"id":"s1","name":"work","tabs":[{"id":"a","root":{"id":"p1","type":"block","content":{"terminal":"t1"}}}]}]}"#
        let listing = try Self.listing([
            Self.record("t1"),
            Self.record("t4", labels: ["herdr.space": "s1", "herdr.tab": "a"]),
            Self.record("t5", labels: ["herdr.space": "s1", "herdr.tab": ""]),
            Self.record("t6", cwd: "/home/u", labels: ["herdr.space": "s9", "herdr.tab": "x"], foreground: #"{"name":"node","cwd":"/home/u/api/"}"#),
            Self.record("t10", labels: ["herdr.space": "s9", "herdr.tab": "x"]),
            Self.record("t7", title: "\u{2733} Fix the tests"),
            Self.record("t8", labels: ["herdr.space": ""], foreground: #"{"name":"vim","cwd":"/"}"#),
        ], layout: layout)
        XCTAssertEqual(listing.spaces, [
            Listing.Space(id: "s1", name: "work", automaticName: "/", tabs: [
                Listing.Tab(id: "a", terminals: ["t1", "t4"]),
                Listing.Tab(id: nil, terminals: ["t5"]),
            ]),
            // t10 sorts before t6, so the space is made for it, in the folder it started in.
            Listing.Space(id: "s9", name: "/", automaticName: "/", tabs: [Listing.Tab(id: "x", terminals: ["t10", "t6"])]),
        ])
        XCTAssertEqual(listing.terminals, [
            Listing.Terminal(address: "t7", name: "Fix the tests"),
            Listing.Terminal(address: "t8", name: "vim"),
        ])
    }

    /// A space shows the terminal it showed last while that is still in it, else the first of its first tab that has a
    /// live one; a terminal session shows its own terminal while it lives; a gone space or terminal shows none.
    func testTheTerminalASessionShows() throws {
        let layout = #"""
        {"spaces":[
          {"id":"s1","name":"work","tabs":[
            {"id":"a","root":{"id":"p0","type":"block","content":{"terminal":"t9"}}},
            {"id":"b","root":{"id":"r","type":"row","children":[
              {"id":"p1","type":"block","content":{"terminal":"t1"}},
              {"id":"p2","type":"block","content":{"terminal":"t2"}}]}}]},
          {"id":"s2","name":"other","tabs":[{"id":"c","root":{"id":"p3","type":"block","content":{"terminal":"t3"}}}]},
          {"id":"s3","name":"empty","tabs":[]}]}
        """#
        let listing = try Self.listing(
            [Self.record("t1"), Self.record("t2"), Self.record("t3"), Self.record("t7"), Self.record("t9", state: "finished")],
            layout: layout
        )
        XCTAssertEqual(listing.terminal(at: .space("s1"), lastShown: nil), "t1", "the first tab's terminal has finished")
        XCTAssertEqual(listing.terminal(at: .space("s1"), lastShown: "t2"), "t2")
        XCTAssertEqual(listing.terminal(at: .space("s1"), lastShown: "t3"), "t1", "t3 is in another space")
        XCTAssertEqual(listing.terminal(at: .space("s1"), lastShown: "t9"), "t1", "t9 has finished")
        XCTAssertNil(listing.terminal(at: .space("s3"), lastShown: nil))
        XCTAssertNil(listing.terminal(at: .space("gone"), lastShown: nil))
        XCTAssertEqual(listing.terminal(at: .terminal("t7"), lastShown: nil), "t7")
        XCTAssertEqual(listing.terminal(at: .terminal("t2"), lastShown: nil), "t2")
        XCTAssertNil(listing.terminal(at: .terminal("t9"), lastShown: nil))
    }

    /// With no layout, or one that doesn't read, the labels alone group the terminals, so none is hidden.
    func testWithoutALayoutTheLabelsGroupTheTerminals() throws {
        let terminals = [
            Self.record("t1", labels: ["herdr.space": "s1", "herdr.tab": "a"], foreground: #"{"name":"sh","cwd":"/srv/site"}"#),
            Self.record("t2", labels: ["herdr.space": "s1", "herdr.tab": "a"]),
            Self.record("t3"),
        ]
        for failure in [nil, HerdrCoreDocumentFailure.unreadable("No node is a grid.")] {
            let listing = Listing(core: "c0re", live: HerdrCoreLive.State(
                terminals: try Self.terminals(terminals),
                document: nil,
                documentFailure: failure
            ), home: nil)
            XCTAssertEqual(listing.spaces, [Listing.Space(id: "s1", name: "site", automaticName: "site", tabs: [Listing.Tab(id: "a", terminals: ["t1", "t2"])])])
            XCTAssertEqual(listing.terminals.map(\.address), ["t3"])
        }
    }

    /// Only what runs on the saved computer is listed. A machine core added is another computer, which a person
    /// saves by their own choice: its terminals are left out, whatever they're labelled and wherever this core's
    /// layout names them.
    func testAnotherMachinesTerminalsAreLeftOut() throws {
        let layout = #"{"spaces":[{"id":"s1","name":"work","tabs":[{"id":"a","root":{"id":"p1","type":"block","content":{"terminal":"rohan/t1"}}}]}]}"#
        let listing = try Self.listing([
            Self.record("rohan/t1", labels: ["herdr.space": "s1"]),
            Self.record("rohan/t2", name: "deploy", labels: ["herdr.space": "s7"]),
            Self.record("t3"),
        ], layout: layout)
        XCTAssertEqual(listing.spaces, [Listing.Space(id: "s1", name: "work", automaticName: "~", tabs: [Listing.Tab(id: "a", terminals: [])])])
        XCTAssertEqual(listing.terminals.map(\.address), ["t3"])
        XCTAssertNil(listing.terminal(at: .terminal("rohan/t2"), lastShown: nil))
    }

    /// An unnamed space is called after its first terminal's folder, else its own, as the desktop calls it.
    func testAnUnnamedSpaceIsCalledAfterItsFolder() throws {
        let layout = #"""
        {"spaces":[
          {"id":"s1","name":"","folder":"/w","tabs":[{"id":"a","root":{"id":"p1","type":"block","content":{"terminal":"t1"}}}]},
          {"id":"s2","name":"","folder":"/srv/docs/","tabs":[]},
          {"id":"s3","name":"","tabs":[]},
          {"id":"s4","name":"","folder":"/w","tabs":[{"id":"b","root":{"id":"p2","type":"block","content":{"terminal":"t9"}}}]}]}
        """#
        let listing = try Self.listing(
            [Self.record("t1", cwd: "/w", foreground: #"{"name":"zsh","cwd":"/Users/me/code/remux"}"#)],
            layout: layout
        )
        XCTAssertEqual(listing.spaces.map(\.name), ["remux", "docs", "~", "w"])
    }

    /// The desktop's own cases (app `model.rs`, its `folder_name` test); a home folder core hasn't said yet is no
    /// folder's.
    func testAFolderIsNamedByItsLastPart() {
        XCTAssertEqual(Listing.folderName("/home/can", home: "/home/can"), "~")
        XCTAssertEqual(Listing.folderName("/home/can/", home: "/home/can"), "~")
        XCTAssertEqual(Listing.folderName("/Users/can/Projects/herdr", home: "/Users/can"), "herdr")
        XCTAssertEqual(Listing.folderName("/", home: "/home/can"), "/")
        XCTAssertEqual(Listing.folderName("", home: "/home/can"), "~")
        XCTAssertEqual(Listing.folderName(#"C:\Users\can\src\api"#, home: #"C:\Users\can"#), "api")
        XCTAssertEqual(Listing.folderName(#"\\?\C:\Users\can\src\api\"#, home: #"C:\Users\can"#), "api")
        XCTAssertEqual(Listing.folderName("C:/Users/can/src/web", home: #"C:\Users\can"#), "web")
        XCTAssertEqual(Listing.folderName("/home/can", home: nil), "can")
        XCTAssertEqual(Listing.folderName("", home: nil), "~")
    }

    /// New Session shows where a core session starts as a shell prompt writes the folder: from `~` under the home
    /// folder, whole elsewhere and while the home folder isn't known.
    func testAFolderIsShownFromHome() {
        XCTAssertEqual(Listing.shownFolder("/home/lab/src/api", home: "/home/lab"), "~/src/api")
        XCTAssertEqual(Listing.shownFolder("/home/lab/src/api/", home: "/home/lab/"), "~/src/api")
        XCTAssertEqual(Listing.shownFolder("/home/lab", home: "/home/lab"), "~")
        XCTAssertEqual(Listing.shownFolder("/home/labx/api", home: "/home/lab"), "/home/labx/api", "a sibling isn't under it")
        XCTAssertEqual(Listing.shownFolder("/srv/api", home: "/home/lab"), "/srv/api")
        XCTAssertEqual(Listing.shownFolder("/home/lab/api", home: nil), "/home/lab/api")
        XCTAssertEqual(Listing.shownFolder("/srv/api", home: "/"), "/srv/api", "a home of / abbreviates nothing")
    }

    /// The desktop's own cases (app `terminal.rs`, `a_titles_spinner_is_not_part_of_it` and
    /// `a_spinner_after_a_short_prefix_is_not_part_of_it`).
    func testATitleIsShownWithoutItsSpinner() {
        let cases: [(String, String)] = [
            ("\u{2733} Fix the tests", "Fix the tests"),
            ("\u{280b} working", "working"),
            ("\u{25d0} \u{2733}  two of them", "two of them"),
            ("~/Projects/herdr", "~/Projects/herdr"),
            ("\u{03c0} - pi", "\u{03c0} - pi"),
            ("\u{2733}", "\u{2733}"),
            ("\u{2713} build", "\u{2713} build"),
            ("\u{2717} build", "\u{2717} build"),
            ("\u{03c0} \u{2839} fix the tests", "\u{03c0} fix the tests"),
            ("\u{03c0} \u{2827} fix the tests", "\u{03c0} fix the tests"),
            ("\u{03c0} \u{2839}", "\u{03c0}"),
            ("\u{2839} fix the tests", "fix the tests"),
            ("repo \u{00b7} branch", "repo \u{00b7} branch"),
            ("\u{03c0} \u{00b7} task", "\u{03c0} \u{00b7} task"),
            ("herdr \u{2839} task", "herdr \u{2839} task"),
            ("\u{2839}", "\u{2839}"),
            ("\u{2839} \u{2838}", "\u{2839} \u{2838}"),
        ]
        for (title, shown) in cases {
            XCTAssertEqual(Listing.shownTitle(title), shown, title)
        }
    }

    /// A sub-agent with neither a pane nor a space label, the desktop's hidden child, isn't listed, nor is a session
    /// for it found; one its labels put in a space, and one the layout places, are in their spaces as any terminal is.
    /// A terminal in no space that nothing started is listed as before.
    func testASubAgentWithNoPlaceIsntListed() throws {
        let layout = #"{"spaces":[{"id":"s1","name":"work","tabs":[{"id":"a","root":{"id":"p1","type":"block","content":{"terminal":"t2"}}}]}]}"#
        let listing = try Self.listing([
            Self.record("t1", labels: ["herdr.space": "s1", "herdr.tab": "a"]),
            Self.record("t2", parent: "t1"),
            Self.record("t3", parent: "t1", labels: ["herdr.space": "s1", "herdr.tab": "a"]),
            Self.record("t4", name: "helper", parent: "t1"),
            Self.record("t5", name: "helper", parent: "t1", labels: ["herdr.space": ""]),
            Self.record("t6", name: "loose"),
            Self.record("t7", name: "loose", parent: ""),
        ], layout: layout)
        XCTAssertEqual(listing.spaces.map { $0.tabs.map(\.terminals) }, [[["t2", "t1", "t3"]]])
        XCTAssertEqual(listing.terminals.map(\.address), ["t6", "t7"])
        XCTAssertEqual(listing.sessions.map(\.core), [
            HerdrCoreSessionID(core: "c0re", place: .space("s1")),
            HerdrCoreSessionID(core: "c0re", place: .terminal("t6")),
            HerdrCoreSessionID(core: "c0re", place: .terminal("t7")),
        ])
        XCTAssertNil(listing.terminal(at: .terminal("t4"), lastShown: nil))
    }

    // MARK: - Helpers

    private static func listing(_ records: [String], layout: String, home: String? = nil) throws -> Listing {
        let document = try HerdrCoreLayoutDocumentTests.read(#"{"value":\#(layout),"version":1}"#)
        return Listing(core: "c0re", live: HerdrCoreLive.State(terminals: try terminals(records), document: document), home: home)
    }

    private static func terminals(_ records: [String]) throws -> HerdrCoreTerminals {
        let snapshot = #"{"seq":1,"terminals":[\#(records.joined(separator: ","))]}"#
        return HerdrCoreTerminals(try JSONDecoder().decode(HerdrCoreTerminalSnapshot.self, from: Data(snapshot.utf8)))
    }

    private static func record(
        _ address: String,
        state: String = "live",
        name: String? = nil,
        cwd: String = "/",
        title: String = "",
        parent: String? = nil,
        labels: [String: String] = [:],
        foreground: String? = nil
    ) -> String {
        var fields: [String: Any] = ["address": address, "state": state, "cwd": cwd, "title": title, "labels": labels]
        if let name { fields["name"] = name }
        if let parent { fields["parent"] = parent }
        var json = String(decoding: try! JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]), as: UTF8.self)
        if let foreground {
            json.removeLast()
            json += #","foreground":\#(foreground)}"#
        }
        return json
    }
}
