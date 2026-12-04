import Foundation
import XCTest
@testable import Remux

/// The desktop's layout document read from `doc.get`'s result: the fields Remux draws from.
final class HerdrCoreLayoutDocumentTests: XCTestCase {
    private typealias Node = HerdrCoreLayoutDocument.Node

    /// The desktop's own test document, whose `color` and `floating` a newer build added (app `mirror.rs`
    /// `unknown_space_and_tab_fields_survive_a_read_and_write`).
    static let desktopDocument = #"{"spaces":[{"id":"s","name":"work","folder":"/w","color":"teal","tabs":[{"id":"t","name":"","root":{"id":"t","type":"row","children":[{"id":"p","type":"block","content":{"terminal":"t1"}}]},"floating":[{"pane":{"id":"q","type":"block","content":{"terminal":"t2"}},"rect":[0.2,0.2,0.6,0.6]}]}]}]}"#

    func testReadsTheDesktopsDocument() throws {
        let document = try Self.read(#"{"value":\#(Self.desktopDocument),"version":7}"#)
        XCTAssertEqual(document.version, 7)
        XCTAssertEqual(document.spaces.count, 1)
        let space = try XCTUnwrap(document.spaces.first)
        XCTAssertEqual([space.id, space.name, space.folder], ["s", "work", "/w"])
        let tab = try XCTUnwrap(space.tabs.first)
        XCTAssertEqual([tab.id, tab.name], ["t", ""])
        XCTAssertEqual(tab.root, Node(id: "t", kind: .row([Node(id: "p", kind: .terminal("t1"))])))
    }

    /// As the desktop's `shared_fields_can_be_omitted`: a space's name and folder, a tab's name and tree, and the
    /// spaces themselves may be left out.
    func testSharedFieldsCanBeOmitted() throws {
        let document = try Self.read(#"{"value":{"spaces":[{"id":"s","tabs":[{"id":"t"}]}]},"version":1}"#)
        let space = try XCTUnwrap(document.spaces.first)
        XCTAssertEqual([space.name, space.folder, space.tabs.first?.name], ["", "", ""])
        XCTAssertEqual(space.tabs.first?.root, Node(id: "", kind: .row([])))
        XCTAssertEqual(try Self.read(#"{"value":{},"version":1}"#).spaces, [])
    }

    /// A field the desktop defaults may be left out but not null: serde doesn't read null there, so the desktop keeps the
    /// layout it had rather than take an empty one.
    func testANullWhereTheDesktopHasADefaultDoesntRead() {
        for value in [
            #"{"spaces":null}"#,
            #"{"spaces":[{"id":null}]}"#,
            #"{"spaces":[{"tabs":[{"root":null}]}]}"#,
            #"{"spaces":[{"tabs":[{"root":{"type":"row","children":[],"hidden":null}}]}]}"#,
        ] {
            XCTAssertThrowsError(try Self.read(#"{"value":\#(value),"version":2}"#), value)
        }
    }

    /// A document never written, or deleted, is empty, as is a result without a value, as the desktop reads both.
    func testANullValueIsAnEmptyDocument() throws {
        for (version, result) in [(0, #"{"value":null,"version":0}"#), (4, #"{"value":null,"version":4}"#), (4, #"{"version":4}"#)] {
            let document = try Self.read(result)
            XCTAssertEqual(document.spaces, [], result)
            XCTAssertEqual(document.version, UInt64(version), result)
        }
    }

    func testReadsEveryNodeTheDesktopHas() throws {
        let tree = #"""
        {"id":"r","type":"column","children":[
          {"id":"a","type":"block","content":{"terminal":"t1"},"size":{"px":240.5}},
          {"id":"b","type":"stack","active":"d","size":{"weight":2},"children":[
            {"id":"c","type":"block","content":{"mod":"board","props":{"x":1}}},
            {"id":"d","type":"block","content":{"agent":"t4"},"hidden":true},
            {"id":"e","type":"block","content":{"tab":"t"}},
            {"id":"f","type":"block","content":{"context":"t"}}]},
          {"id":"g","type":"row","children":[],"title":"later"}]}
        """#
        let root = try JSONDecoder().decode(Node.self, from: Data(tree.utf8))
        XCTAssertEqual(root, Node(id: "r", kind: .column([
            Node(id: "a", kind: .terminal("t1"), size: .pixels(240.5)),
            Node(id: "b", kind: .stack([
                Node(id: "c", kind: .other),
                Node(id: "d", kind: .other, isHidden: true),
                Node(id: "e", kind: .other),
                Node(id: "f", kind: .other),
            ], active: "d"), size: .weight(2)),
            Node(id: "g", kind: .row([]), title: "later"),
        ])))
    }

    /// Blocks floating over a node, as the desktop's `floats_round_trip` writes one, with every field a `Float` has
    /// (app `layout.rs` `Float`): their terminals are the tab's, after the tree's, and not in the tree's own list,
    /// which the desktop's `terminals` walks by children only.
    func testReadsTheBlocksFloatingOverANode() throws {
        let tree = #"""
        {"id":"r","type":"row","children":[
          {"id":"a","type":"block","content":{"terminal":"t1"},
           "floating":[{"id":"f2","content":{"terminal":"t3"},"edge":"bottom","align":"end","peek":24,"hidden":true}]}],
         "floating":[{"id":"team","content":{"mod":"team"},"edge":"left"},{"id":"f1","content":{"terminal":"t2"}}]}
        """#
        let root = try JSONDecoder().decode(Node.self, from: Data(tree.utf8))
        XCTAssertEqual(root, Node(
            id: "r",
            kind: .row([Node(id: "a", kind: .terminal("t1"), floating: [Node.Float(id: "f2", kind: .terminal("t3"), isHidden: true)])]),
            floating: [Node.Float(id: "team", kind: .other), Node.Float(id: "f1", kind: .terminal("t2"))]
        ))
        XCTAssertEqual(root.terminals, ["t1"])
        XCTAssertEqual(root.floatingTerminals, ["t2", "t3"])
    }

    /// A floating block is read as the desktop's `Float`: without an id or content, or with content none of the
    /// desktop's, it doesn't read, and nor does the layout.
    func testAFloatingBlockTheDesktopCantReadIsUnreadable() {
        for floating in [
            #"[{"content":{"terminal":"t1"}}]"#,
            #"[{"id":"f"}]"#,
            #"[{"id":"f","content":{"browser":"x"}}]"#,
            #"null"#,
        ] {
            let result = #"{"value":{"spaces":[{"tabs":[{"root":{"type":"row","children":[],"floating":\#(floating)}}]}]},"version":1}"#
            XCTAssertThrowsError(try Self.read(result), floating)
        }
    }

    /// What the desktop's types can't read, Remux doesn't take for a layout.
    func testWhatTheDesktopCantReadIsUnreadable() {
        let unreadable = [
            #"{"value":{"spaces":[{"tabs":[{"root":{"type":"grid","children":[]}}]}]},"version":1}"#,
            #"{"value":{"spaces":[{"tabs":[{"root":{"id":"r","children":[]}}]}]},"version":1}"#,
            #"{"value":{"spaces":[{"tabs":[{"root":{"type":"row"}}]}]},"version":1}"#,
            #"{"value":{"spaces":[{"tabs":[{"root":{"type":"block","content":{"browser":"x"}}}]}]},"version":1}"#,
            #"{"value":{"spaces":[{"tabs":[{"root":{"type":"block"}}]}]},"version":1}"#,
            #"{"value":{"spaces":[{"tabs":[{"root":{"type":"row","children":[],"size":{}}}]}]},"version":1}"#,
            #"{"value":{"spaces":[{"name":5}]},"version":1}"#,
            #"{"value":5,"version":1}"#,
            #"{"value":{"spaces":[]}}"#,
        ]
        for result in unreadable {
            XCTAssertThrowsError(try Self.read(result), result)
        }
    }

    /// A pane's name is its block's `title`, which the desktop's pane rename sets (app `window.rs` `pane.rename`); a
    /// null one is none.
    func testAPanesNameIsItsBlocksTitle() throws {
        let document = try Self.read(#"""
        {"value":{"spaces":[{"id":"s","tabs":[{"id":"t","root":{"id":"r","type":"row","children":[
          {"id":"p1","type":"block","content":{"terminal":"t1"},"title":"server"},
          {"id":"p2","type":"block","content":{"terminal":"t2"},"title":null}]}}]}]},"version":1}
        """#)
        let root = try XCTUnwrap(document.spaces.first?.tabs.first?.root)
        XCTAssertEqual(root.title(of: "t1"), "server")
        XCTAssertNil(root.title(of: "t2"))
        XCTAssertNil(root.title(of: "t3"))
    }

    private static func read(_ result: String) throws -> HerdrCoreLayoutDocument {
        try JSONDecoder().decode(HerdrCoreLayoutDocument.self, from: Data(result.utf8))
    }
}
