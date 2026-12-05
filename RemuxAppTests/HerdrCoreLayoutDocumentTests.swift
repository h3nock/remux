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

    // MARK: - Editing

    /// A layout as core gives it back, its keys sorted, with what Remux doesn't model: a space's colour, a floating
    /// block over a tab and one over a block, a block's size as a float and its title, a row's corners, a tab root's
    /// options, a tab's zoom, a top-level view, and a space and a tab without a name.
    static let stored = ##"{"spaces":[{"color":"teal","folder":"/w","id":"s","name":"work","tabs":[{"floating":[{"pane":{"content":{"terminal":"t2"},"id":"q","type":"block"},"rect":[0.2,0.2,0.6,0.6]}],"id":"t","name":"","root":{"children":[{"content":{"terminal":"t1"},"id":"p","size":{"weight":1.0},"title":"café","type":"block"},{"content":{"mod":"board"},"floating":[{"content":{"terminal":"t3"},"edge":"bottom","id":"f"}],"id":"m","type":"block"}],"corners":{"outside":"#000","radii":[4.0,4.0,0.0,0.0]},"id":"t","options":{"zebra":{"default":true,"future_field":42,"kind":"switch","label":"Zebra"}},"type":"row"},"zoom":null},{"id":"u","root":{"children":[],"id":"u","type":"column"}}]},{"folder":"/x","id":"s2","tabs":[]}],"view":{"focus":"s","ratio":0.5}}"##

    /// A rename changes that name and nothing else: everything Remux doesn't model, each number as written, and the
    /// members' order come back as core gave them.
    func testARenameChangesTheNameAlone() throws {
        let document = try Self.read(#"{"value":\#(Self.stored),"version":7}"#)
        XCTAssertEqual(try Self.text(document.applying(.renameTab(id: "t", name: "build"))),
                       Self.stored.replacingOccurrences(of: #""id":"t","name":"""#, with: #""id":"t","name":"build""#))
        XCTAssertEqual(try Self.text(document.applying(.renameSpace(id: "s", name: "mine"))),
                       Self.stored.replacingOccurrences(of: #""name":"work""#, with: #""name":"mine""#))
        // A name left out is added after the fields there.
        XCTAssertEqual(try Self.text(document.applying(.renameSpace(id: "s2", name: "logs"))),
                       Self.stored.replacingOccurrences(of: #""id":"s2","tabs":[]}"#, with: #""id":"s2","tabs":[],"name":"logs"}"#))
        XCTAssertEqual(try Self.text(document.applying(.renameTab(id: "u", name: "x"))),
                       Self.stored.replacingOccurrences(of: #""type":"column"}}"#, with: #""type":"column"},"name":"x"}"#))

        let edited = try HerdrCoreLayoutDocument(value: try XCTUnwrap(document.applying(.renameTab(id: "t", name: "build"))), version: 7)
        XCTAssertEqual(edited.spaces.first?.tabs.map(\.name), ["build", ""])
        XCTAssertEqual(edited.spaces.first?.tabs.first?.root, document.spaces.first?.tabs.first?.root)
    }

    /// The order a document's own writer gave its members stays, sorted or not.
    func testARenameKeepsTheMembersOrder() throws {
        let document = try Self.read(#"{"value":{"spaces":[{"tabs":[],"name":"a","id":"s"}],"b":1,"a":2.50},"version":1}"#)
        XCTAssertEqual(try Self.text(document.applying(.renameSpace(id: "s", name: "z"))),
                       #"{"spaces":[{"tabs":[],"name":"z","id":"s"}],"b":1,"a":2.50}"#)
    }

    /// Trimmed as the desktop's `space.rename` and `tab.rename` trim, so an empty name gives the automatic one back.
    func testANameIsTrimmedAsTheDesktopTrimsIt() throws {
        let document = try Self.read(#"{"value":\#(Self.stored),"version":7}"#)
        XCTAssertEqual(try Self.text(document.applying(.renameSpace(id: "s", name: " \n\t\u{3000}"))),
                       Self.stored.replacingOccurrences(of: #""name":"work""#, with: #""name":"""#))
        XCTAssertEqual(HerdrCoreLayoutDocument.trimmed("\u{3000} a  b \u{85}"), "a  b")
        XCTAssertEqual(HerdrCoreLayoutDocument.trimmed("build"), "build")
    }

    /// A rename to the name the desktop reads there already, one left out being empty, leaves the document as it is.
    func testARenameToTheNameAPlaceHasChangesNothing() throws {
        let document = try Self.read(#"{"value":\#(Self.stored),"version":7}"#)
        XCTAssertEqual(try Self.text(document.applying(.renameSpace(id: "s", name: " work"))), Self.stored)
        XCTAssertEqual(try Self.text(document.applying(.renameTab(id: "t", name: ""))), Self.stored)
        XCTAssertEqual(try Self.text(document.applying(.renameSpace(id: "s2", name: " "))), Self.stored, "a name left out")
    }

    /// What the edit names must be in the document, as what it is.
    func testAnEditOfWhatIsntThereIsNone() throws {
        let document = try Self.read(#"{"value":\#(Self.stored),"version":7}"#)
        XCTAssertNil(document.applying(.renameTab(id: "gone", name: "x")))
        XCTAssertNil(document.applying(.renameSpace(id: "t", name: "x")), "a tab's id")
        XCTAssertNil(document.applying(.renameTab(id: "s", name: "x")), "a space's id")
        XCTAssertNil(try Self.read(#"{"value":null,"version":0}"#).applying(.renameSpace(id: "s", name: "x")))
    }

    // MARK: - Placing a terminal

    /// The lab's layout as the Herdr app read it before each of its own commands below (`fixture.py`): space n12a with
    /// tabs a and b, space n12b with tab c, a terminal each.
    static let fixture = ##"{"spaces":[{"folder":"/w","id":"s1","name":"n12a","tabs":[{"id":"a","name":"","root":{"children":[{"content":{"terminal":"t1"},"id":"p-a-sh","type":"block"}],"id":"a","type":"row"}},{"id":"b","name":"","root":{"children":[{"content":{"terminal":"t2"},"id":"p-b-sh","type":"block"}],"id":"b","type":"row"}}]},{"folder":"/w","id":"s2","name":"n12b","tabs":[{"id":"c","name":"","root":{"children":[{"content":{"terminal":"t3"},"id":"p-c-sh","type":"block"}],"id":"c","type":"row"}}]}]}"##

    /// The layouts the Herdr app 0.1.20 stored on a lab core for the same commands from `fixture`, as core stores them
    /// (`baseline.py`, evidence `baseline-*.json`, 5 Dec; the lab's folders written /w and /home/lab): `tab.new`
    /// named " docs " with tab a shown, and with tab b shown; `pane.split` right and down of a's pane, and of the pane
    /// each made; `space.new` named " notes " from the home folder, and unnamed from a's; and what the app made of a
    /// terminal it found labelled into a tab not in its layout, into tab a, and into a space not in its layout.
    static let tabNamed = ##"{"spaces":[{"folder":"/w","id":"s1","name":"n12a","tabs":[{"id":"a","name":"","root":{"children":[{"content":{"terminal":"t1"},"id":"p-a-sh","type":"block"}],"id":"a","type":"row"}},{"id":"tb114f5dea39d83d1d9a6bb859b4504f0b","name":"docs","root":{"children":[{"content":{"terminal":"t4"},"id":"pbca7ae16327474ceda5e82ea0d8bf474","type":"block"}],"id":"tb114f5dea39d83d1d9a6bb859b4504f0b","type":"row"}},{"id":"b","name":"","root":{"children":[{"content":{"terminal":"t2"},"id":"p-b-sh","type":"block"}],"id":"b","type":"row"}}]},{"folder":"/w","id":"s2","name":"n12b","tabs":[{"id":"c","name":"","root":{"children":[{"content":{"terminal":"t3"},"id":"p-c-sh","type":"block"}],"id":"c","type":"row"}}]}]}"##
    static let tabLast = ##"{"spaces":[{"folder":"/w","id":"s1","name":"n12a","tabs":[{"id":"a","name":"","root":{"children":[{"content":{"terminal":"t1"},"id":"p-a-sh","type":"block"}],"id":"a","type":"row"}},{"id":"b","name":"","root":{"children":[{"content":{"terminal":"t2"},"id":"p-b-sh","type":"block"}],"id":"b","type":"row"}},{"id":"tbb16884fc4133d13de51da21a3fa66e59","name":"","root":{"children":[{"content":{"terminal":"t5"},"id":"pb6989199476c5f956346417f192bd661","type":"block"}],"id":"tbb16884fc4133d13de51da21a3fa66e59","type":"row"}}]},{"folder":"/w","id":"s2","name":"n12b","tabs":[{"id":"c","name":"","root":{"children":[{"content":{"terminal":"t3"},"id":"p-c-sh","type":"block"}],"id":"c","type":"row"}}]}]}"##
    static let splitRight = ##"{"spaces":[{"folder":"/w","id":"s1","name":"n12a","tabs":[{"id":"a","name":"","root":{"children":[{"content":{"terminal":"t1"},"id":"p-a-sh","size":{"weight":0.5},"type":"block"},{"content":{"terminal":"t6"},"id":"p9f910cce1e4831773a4bee151b96bb2c","size":{"weight":0.5},"type":"block"}],"id":"a","type":"row"}},{"id":"b","name":"","root":{"children":[{"content":{"terminal":"t2"},"id":"p-b-sh","type":"block"}],"id":"b","type":"row"}}]},{"folder":"/w","id":"s2","name":"n12b","tabs":[{"id":"c","name":"","root":{"children":[{"content":{"terminal":"t3"},"id":"p-c-sh","type":"block"}],"id":"c","type":"row"}}]}]}"##
    static let splitDown = ##"{"spaces":[{"folder":"/w","id":"s1","name":"n12a","tabs":[{"id":"a","name":"","root":{"children":[{"children":[{"content":{"terminal":"t1"},"id":"p-a-sh","type":"block"},{"content":{"terminal":"t7"},"id":"p653528e29b8cc3c18a5fa3c71c197afb","type":"block"}],"id":"s502bbf6c56c349ff9a34568e830f3023","type":"column"}],"id":"a","type":"row"}},{"id":"b","name":"","root":{"children":[{"content":{"terminal":"t2"},"id":"p-b-sh","type":"block"}],"id":"b","type":"row"}}]},{"folder":"/w","id":"s2","name":"n12b","tabs":[{"id":"c","name":"","root":{"children":[{"content":{"terminal":"t3"},"id":"p-c-sh","type":"block"}],"id":"c","type":"row"}}]}]}"##
    static let splitRight2 = ##"{"spaces":[{"folder":"/w","id":"s1","name":"n12a","tabs":[{"id":"a","name":"","root":{"children":[{"content":{"terminal":"t1"},"id":"p-a-sh","size":{"weight":0.5},"type":"block"},{"content":{"terminal":"t8"},"id":"p35fb50128dc735982aa6e62eac2800cd","size":{"weight":0.25},"type":"block"},{"content":{"terminal":"t9"},"id":"p8a1a96dbc3a59b7ecd5652395c149ab7","size":{"weight":0.25},"type":"block"}],"id":"a","type":"row"}},{"id":"b","name":"","root":{"children":[{"content":{"terminal":"t2"},"id":"p-b-sh","type":"block"}],"id":"b","type":"row"}}]},{"folder":"/w","id":"s2","name":"n12b","tabs":[{"id":"c","name":"","root":{"children":[{"content":{"terminal":"t3"},"id":"p-c-sh","type":"block"}],"id":"c","type":"row"}}]}]}"##
    static let splitDown2 = ##"{"spaces":[{"folder":"/w","id":"s1","name":"n12a","tabs":[{"id":"a","name":"","root":{"children":[{"content":{"terminal":"t1"},"id":"p-a-sh","size":{"weight":0.5},"type":"block"},{"children":[{"content":{"terminal":"t10"},"id":"pad45183aefbf10a9bb73952b66ed0779","type":"block"},{"content":{"terminal":"t11"},"id":"p23ea34ad2a5c7d9a240761b79e38b7a4","type":"block"}],"id":"sf1a7e1ee0efd647de146c5f332eb3d2f","size":{"weight":0.5},"type":"column"}],"id":"a","type":"row"}},{"id":"b","name":"","root":{"children":[{"content":{"terminal":"t2"},"id":"p-b-sh","type":"block"}],"id":"b","type":"row"}}]},{"folder":"/w","id":"s2","name":"n12b","tabs":[{"id":"c","name":"","root":{"children":[{"content":{"terminal":"t3"},"id":"p-c-sh","type":"block"}],"id":"c","type":"row"}}]}]}"##
    static let spaceNamed = ##"{"spaces":[{"folder":"/w","id":"s1","name":"n12a","tabs":[{"id":"a","name":"","root":{"children":[{"content":{"terminal":"t1"},"id":"p-a-sh","type":"block"}],"id":"a","type":"row"}},{"id":"b","name":"","root":{"children":[{"content":{"terminal":"t2"},"id":"p-b-sh","type":"block"}],"id":"b","type":"row"}}]},{"folder":"/w","id":"s2","name":"n12b","tabs":[{"id":"c","name":"","root":{"children":[{"content":{"terminal":"t3"},"id":"p-c-sh","type":"block"}],"id":"c","type":"row"}}]},{"folder":"/home/lab","id":"spd5a8cda659424ddbc892e7f4412fc12c","name":"notes","tabs":[{"id":"tb19d5db3d845ed12a900a08cbe743dcad","name":"","root":{"children":[{"content":{"terminal":"t12"},"id":"p22f197a7cad89fb9e46f2019cd6d34af","type":"block"}],"id":"tb19d5db3d845ed12a900a08cbe743dcad","type":"row"}}]}]}"##
    static let spaceUnnamed = ##"{"spaces":[{"folder":"/w","id":"s1","name":"n12a","tabs":[{"id":"a","name":"","root":{"children":[{"content":{"terminal":"t1"},"id":"p-a-sh","type":"block"}],"id":"a","type":"row"}},{"id":"b","name":"","root":{"children":[{"content":{"terminal":"t2"},"id":"p-b-sh","type":"block"}],"id":"b","type":"row"}}]},{"folder":"/w","id":"s2","name":"n12b","tabs":[{"id":"c","name":"","root":{"children":[{"content":{"terminal":"t3"},"id":"p-c-sh","type":"block"}],"id":"c","type":"row"}}]},{"folder":"/w/a","id":"spab768fbfe7ea2440f5d056b957ed8b8d","name":"","tabs":[{"id":"tbc988bcabb9a8a325946b3350c9fecabd","name":"","root":{"children":[{"content":{"terminal":"t14"},"id":"peb12ade353895da954fceebe0ed277f8","type":"block"}],"id":"tbc988bcabb9a8a325946b3350c9fecabd","type":"row"}}]}]}"##
    static let adoptedTab = ##"{"spaces":[{"folder":"/w","id":"s1","name":"n12a","tabs":[{"id":"a","name":"","root":{"children":[{"content":{"terminal":"t1"},"id":"p-a-sh","type":"block"}],"id":"a","type":"row"}},{"id":"b","name":"","root":{"children":[{"content":{"terminal":"t2"},"id":"p-b-sh","type":"block"}],"id":"b","type":"row"}},{"id":"tbnew","name":"","root":{"children":[{"content":{"terminal":"t15"},"id":"adopt:p:t15","type":"block"}],"id":"tbnew","type":"row"}}]},{"folder":"/w","id":"s2","name":"n12b","tabs":[{"id":"c","name":"","root":{"children":[{"content":{"terminal":"t3"},"id":"p-c-sh","type":"block"}],"id":"c","type":"row"}}]}]}"##
    static let adoptedSplit = ##"{"spaces":[{"folder":"/w","id":"s1","name":"n12a","tabs":[{"id":"a","name":"","root":{"children":[{"content":{"terminal":"t1"},"id":"p-a-sh","size":{"weight":0.5},"type":"block"},{"content":{"terminal":"t16"},"id":"adopt:p:t16","size":{"weight":0.5},"type":"block"}],"id":"a","type":"row"}},{"id":"b","name":"","root":{"children":[{"content":{"terminal":"t2"},"id":"p-b-sh","type":"block"}],"id":"b","type":"row"}}]},{"folder":"/w","id":"s2","name":"n12b","tabs":[{"id":"c","name":"","root":{"children":[{"content":{"terminal":"t3"},"id":"p-c-sh","type":"block"}],"id":"c","type":"row"}}]}]}"##
    static let adoptedSpace = ##"{"spaces":[{"folder":"/w","id":"s1","name":"n12a","tabs":[{"id":"a","name":"","root":{"children":[{"content":{"terminal":"t1"},"id":"p-a-sh","type":"block"}],"id":"a","type":"row"}},{"id":"b","name":"","root":{"children":[{"content":{"terminal":"t2"},"id":"p-b-sh","type":"block"}],"id":"b","type":"row"}}]},{"folder":"/w","id":"s2","name":"n12b","tabs":[{"id":"c","name":"","root":{"children":[{"content":{"terminal":"t3"},"id":"p-c-sh","type":"block"}],"id":"c","type":"row"}}]},{"folder":"/w/a","id":"spnew","name":"","tabs":[{"id":"tbnew","name":"","root":{"children":[{"content":{"terminal":"t17"},"id":"adopt:p:t17","type":"block"}],"id":"tbnew","type":"row"}}]}]}"##

    /// New Tab goes after the tab shown, else last, named as given, trimmed, as the desktop's `tab.new` puts its tab.
    func testANewTabIsPlacedAsTheDesktopPlacesIt() throws {
        let document = try Self.read(#"{"value":\#(Self.fixture),"version":3}"#)
        func placed(_ terminal: String, pane: String, tab: String, name: String, after: String?) -> HerdrCoreJSON? {
            document.applying(.place(terminal: terminal, pane: pane, in: .tab(id: tab, name: name, space: "s1", after: after)))
        }
        let named = placed("t4", pane: "pbca7ae16327474ceda5e82ea0d8bf474", tab: "tb114f5dea39d83d1d9a6bb859b4504f0b", name: " docs ", after: "a")
        XCTAssertEqual(named, try Self.json(Self.tabNamed))
        let last = try Self.json(Self.tabLast)
        for after in ["b", nil, "gone"] {
            XCTAssertEqual(placed("t5", pane: "pb6989199476c5f956346417f192bd661", tab: "tbb16884fc4133d13de51da21a3fa66e59", name: "", after: after), last)
        }
    }

    /// A split goes beside the pane as the desktop's `pane.split` puts it: in its row, halving its share, or in a new
    /// column that takes its place; and again beside the pane a split made.
    func testASplitIsPlacedAsTheDesktopPlacesIt() throws {
        let document = try Self.read(#"{"value":\#(Self.fixture),"version":3}"#)
        func split(_ document: HerdrCoreLayoutDocument, _ terminal: String, pane: String, beside target: String, _ axis: HerdrCoreLayoutDocument.Edit.Axis, container: String = "s-unused") throws -> HerdrCoreLayoutDocument {
            let value = try XCTUnwrap(document.applying(.place(terminal: terminal, pane: pane, in: .split(pane: target, axis: axis, container: container))))
            return try HerdrCoreLayoutDocument(value: value, version: document.version)
        }
        let right = try split(document, "t6", pane: "p9f910cce1e4831773a4bee151b96bb2c", beside: "p-a-sh", .row)
        XCTAssertEqual(right.value, try Self.json(Self.splitRight))
        let down = try split(document, "t7", pane: "p653528e29b8cc3c18a5fa3c71c197afb", beside: "p-a-sh", .column, container: "s502bbf6c56c349ff9a34568e830f3023")
        XCTAssertEqual(down.value, try Self.json(Self.splitDown))

        let rightOnce = try split(document, "t8", pane: "p35fb50128dc735982aa6e62eac2800cd", beside: "p-a-sh", .row)
        let rightTwice = try split(rightOnce, "t9", pane: "p8a1a96dbc3a59b7ecd5652395c149ab7", beside: "p35fb50128dc735982aa6e62eac2800cd", .row)
        XCTAssertEqual(rightTwice.value, try Self.json(Self.splitRight2))
        let rightThenDown = try split(
            try split(document, "t10", pane: "pad45183aefbf10a9bb73952b66ed0779", beside: "p-a-sh", .row),
            "t11", pane: "p23ea34ad2a5c7d9a240761b79e38b7a4", beside: "pad45183aefbf10a9bb73952b66ed0779", .column,
            container: "sf1a7e1ee0efd647de146c5f332eb3d2f"
        )
        XCTAssertEqual(rightThenDown.value, try Self.json(Self.splitDown2))
    }

    /// A new space goes after the others, named as given, trimmed, made for its folder, with one unnamed tab, as the
    /// desktop's `space.new` adds one; an empty name is the automatic one, its folder's.
    func testASpaceIsPlacedAsTheDesktopPlacesIt() throws {
        let document = try Self.read(#"{"value":\#(Self.fixture),"version":3}"#)
        let named = document.applying(.place(terminal: "t12", pane: "p22f197a7cad89fb9e46f2019cd6d34af", in: .space(
            id: "spd5a8cda659424ddbc892e7f4412fc12c", name: " notes ", folder: "/home/lab", tab: "tb19d5db3d845ed12a900a08cbe743dcad"
        )))
        XCTAssertEqual(named, try Self.json(Self.spaceNamed))
        let unnamed = document.applying(.place(terminal: "t14", pane: "peb12ade353895da954fceebe0ed277f8", in: .space(
            id: "spab768fbfe7ea2440f5d056b957ed8b8d", name: "", folder: "/w/a", tab: "tbc988bcabb9a8a325946b3350c9fecabd"
        )))
        XCTAssertEqual(unnamed, try Self.json(Self.spaceUnnamed))

        // A document never written gets its first space.
        let empty = try Self.read(#"{"value":null,"version":0}"#)
        let first = try Self.text(empty.applying(.place(terminal: "t1", pane: "p", in: .space(id: "sp", name: "", folder: "/w", tab: "tb"))))
        XCTAssertEqual(first, #"{"spaces":[{"id":"sp","name":"","folder":"/w","tabs":[{"id":"tb","name":"","root":{"id":"tb","type":"row","children":[{"id":"p","type":"block","content":{"terminal":"t1"}}]}}]}]}"#)
        XCTAssertNil(empty.applying(.place(terminal: "t1", pane: "p", in: .tab(id: "tb", name: "", space: "s", after: nil))))
    }

    /// A desktop that adopted the terminal before the phone's layout went in, as it adopts one its labels place where
    /// its layout has nothing (app `window.rs` `adopt_layout`), had it in a tab of its own, beside the label tab's last
    /// pane, or in a space of its own: it moves where it was meant, in the pane the desktop made for it, so the desktop
    /// keeps its view of it, and leaves the layout as the desktop's own command would. The one trace: a pane the
    /// adopted one was split from gets its share back as a weight of 1, where the desktop's own split left none.
    func testATerminalTheDesktopAdoptedFirstMovesWhereItWasMeant() throws {
        let adoptedTab = try Self.read(#"{"value":\#(Self.adoptedTab),"version":4}"#)
        let tab = adoptedTab.applying(.place(terminal: "t15", pane: "p-unused", in: .tab(id: "tbnew", name: "docs", space: "s1", after: "a")))
        XCTAssertEqual(tab, try Self.json(Self.tabNamed
            .replacingOccurrences(of: "tb114f5dea39d83d1d9a6bb859b4504f0b", with: "tbnew")
            .replacingOccurrences(of: "pbca7ae16327474ceda5e82ea0d8bf474", with: "adopt:p:t15")
            .replacingOccurrences(of: #""terminal":"t4""#, with: #""terminal":"t15""#)))
        // Where the desktop put it already, nothing changes.
        XCTAssertEqual(adoptedTab.applying(.place(terminal: "t15", pane: "p-unused", in: .tab(id: "tbnew", name: "", space: "s1", after: "b"))), adoptedTab.value)

        let adoptedSplit = try Self.read(#"{"value":\#(Self.adoptedSplit),"version":4}"#)
        let right = adoptedSplit.applying(.place(terminal: "t16", pane: "p-unused", in: .split(pane: "p-a-sh", axis: .row, container: "s-unused")))
        XCTAssertEqual(right, adoptedSplit.value)
        let down = adoptedSplit.applying(.place(terminal: "t16", pane: "p-unused", in: .split(pane: "p-a-sh", axis: .column, container: "sdown")))
        XCTAssertEqual(down, try Self.json(Self.splitDown
            .replacingOccurrences(of: "p653528e29b8cc3c18a5fa3c71c197afb", with: "adopt:p:t16")
            .replacingOccurrences(of: #""terminal":"t7""#, with: #""terminal":"t16""#)
            .replacingOccurrences(of: #""id":"s502bbf6c56c349ff9a34568e830f3023","type":"column""#, with: #""id":"sdown","size":{"weight":1.0},"type":"column""#)))

        let adoptedSpace = try Self.read(#"{"value":\#(Self.adoptedSpace),"version":4}"#)
        let space = adoptedSpace.applying(.place(terminal: "t17", pane: "p-unused", in: .space(id: "spnew", name: " notes ", folder: "/w/a", tab: "tbnew")))
        XCTAssertEqual(space, try Self.json(Self.adoptedSpace.replacingOccurrences(of: #""id":"spnew","name":"""#, with: #""id":"spnew","name":"notes""#)))
    }

    /// A placement changes only the place it puts the terminal in: everything Remux doesn't model, each number as
    /// written, and the members' order come back as core gave them.
    func testAPlacementChangesOnlyWhereItPutsTheTerminal() throws {
        let document = try Self.read(#"{"value":\#(Self.stored),"version":7}"#)
        let split = try Self.text(document.applying(.place(terminal: "t9", pane: "n", in: .split(pane: "p", axis: .row, container: "x"))))
        XCTAssertEqual(split, Self.stored.replacingOccurrences(
            of: #""id":"p","size":{"weight":1.0},"title":"café","type":"block"}"#,
            with: #""id":"p","size":{"weight":0.5},"title":"café","type":"block"},{"id":"n","type":"block","content":{"terminal":"t9"},"size":{"weight":0.5}}"#
        ))
        let tab = try Self.text(document.applying(.place(terminal: "t9", pane: "n", in: .tab(id: "v", name: "", space: "s", after: "t"))))
        XCTAssertEqual(tab, Self.stored.replacingOccurrences(
            of: #""zoom":null},"#,
            with: #""zoom":null},{"id":"v","name":"","root":{"id":"v","type":"row","children":[{"id":"n","type":"block","content":{"terminal":"t9"}}]}},"#
        ))
    }

    /// A split of a pane sized in pixels keeps its size and gives the new one half of 1, as the desktop's does; one in
    /// a stack, which runs along no axis, goes in a new row in its place.
    func testASplitOfAPaneSizedInPixelsOrInAStack() throws {
        let document = try Self.read(##"{"value":{"spaces":[{"id":"s","tabs":[{"id":"t","root":{"id":"t","type":"row","children":[{"id":"p","type":"block","size":{"px":300},"content":{"terminal":"t1"}},{"id":"k","type":"stack","active":"q","size":{"weight":2.0},"children":[{"id":"q","type":"block","content":{"terminal":"t2"}}]}]}}]}]},"version":1}"##)
        XCTAssertEqual(
            try Self.text(document.applying(.place(terminal: "t9", pane: "n", in: .split(pane: "p", axis: .row, container: "x")))),
            ##"{"spaces":[{"id":"s","tabs":[{"id":"t","root":{"id":"t","type":"row","children":[{"id":"p","type":"block","size":{"px":300},"content":{"terminal":"t1"}},{"id":"n","type":"block","content":{"terminal":"t9"},"size":{"weight":0.5}},{"id":"k","type":"stack","active":"q","size":{"weight":2.0},"children":[{"id":"q","type":"block","content":{"terminal":"t2"}}]}]}}]}]}"##
        )
        XCTAssertEqual(
            try Self.text(document.applying(.place(terminal: "t9", pane: "n", in: .split(pane: "q", axis: .row, container: "x")))),
            ##"{"spaces":[{"id":"s","tabs":[{"id":"t","root":{"id":"t","type":"row","children":[{"id":"p","type":"block","size":{"px":300},"content":{"terminal":"t1"}},{"id":"k","type":"stack","active":"q","size":{"weight":2.0},"children":[{"id":"x","type":"row","children":[{"id":"q","type":"block","content":{"terminal":"t2"}},{"id":"n","type":"block","content":{"terminal":"t9"}}]}]}]}}]}]}"##
        )
    }

    /// Nothing is placed where the place isn't there, or is another's: a space or pane not in the layout, a tab or a
    /// space of that id holding other panes, and a terminal that is a tab's whole tree, which the desktop can't take
    /// out either.
    func testAPlacementWhereThePlaceIsntThereIsNone() throws {
        let document = try Self.read(#"{"value":\#(Self.fixture),"version":3}"#)
        XCTAssertNil(document.applying(.place(terminal: "t9", pane: "n", in: .tab(id: "v", name: "", space: "gone", after: nil))))
        XCTAssertNil(document.applying(.place(terminal: "t9", pane: "n", in: .tab(id: "b", name: "", space: "s1", after: nil))))
        XCTAssertNil(document.applying(.place(terminal: "t9", pane: "n", in: .split(pane: "gone", axis: .row, container: "x"))))
        XCTAssertNil(document.applying(.place(terminal: "t9", pane: "n", in: .space(id: "s2", name: "", folder: "/w", tab: "v"))))

        let whole = try Self.read(##"{"value":{"spaces":[{"id":"s","tabs":[{"id":"t","root":{"id":"p","type":"block","content":{"terminal":"t1"}}}]}]},"version":1}"##)
        XCTAssertNil(whole.applying(.place(terminal: "t1", pane: "n", in: .tab(id: "v", name: "", space: "s", after: nil))))
    }

    /// A tree that is one pane splits as any pane, in a new row or column that takes its place and the options the
    /// root carried, which the desktop reads on the root alone (`layout.rs` `Node` deserialize) and moves to the new
    /// root when it wraps one (app `window.rs` `dock`). A lone pane with a size splits as the desktop's does.
    func testALonePaneSplits() throws {
        let zebra = ##""options":{"zebra":{"default":true,"kind":"switch","label":"Zebra"}}"##
        let p = ##"{"id":"t","root":{"id":"p","type":"block","content":{"terminal":"t1"}}}"##
        let r = ##"{"id":"u","root":{"id":"r","type":"block",\##(zebra),"content":{"terminal":"t2"}}}"##
        let q = ##"{"id":"w","root":{"id":"w","type":"row","children":[{"id":"q","type":"block","size":{"weight":1.0},"content":{"terminal":"t3"}}]}}"##
        let document = try Self.read(##"{"value":{"spaces":[{"id":"s","tabs":[\##(p),\##(r),\##(q)]}]},"version":1}"##)
        func split(_ target: String, _ axis: HerdrCoreLayoutDocument.Edit.Axis) throws -> String {
            try Self.text(document.applying(.place(terminal: "t9", pane: "n", in: .split(pane: target, axis: axis, container: "x"))))
        }
        let n = ##"{"id":"n","type":"block","content":{"terminal":"t9"}}"##
        XCTAssertEqual(try split("p", .column), ##"{"spaces":[{"id":"s","tabs":[{"id":"t","root":{"id":"x","type":"column","children":[{"id":"p","type":"block","content":{"terminal":"t1"}},\##(n)]}},\##(r),\##(q)]}]}"##)
        XCTAssertEqual(try split("r", .row), ##"{"spaces":[{"id":"s","tabs":[\##(p),{"id":"u","root":{"id":"x","type":"row","children":[{"id":"r","type":"block","content":{"terminal":"t2"}},\##(n)],\##(zebra)}},\##(q)]}]}"##)
        XCTAssertEqual(
            try split("q", .row),
            ##"{"spaces":[{"id":"s","tabs":[\##(p),\##(r),{"id":"w","root":{"id":"w","type":"row","children":[{"id":"q","type":"block","size":{"weight":0.5},"content":{"terminal":"t3"}},{"id":"n","type":"block","content":{"terminal":"t9"},"size":{"weight":0.5}}]}}]}]}"##
        )
        XCTAssertEqual(
            try split("q", .column),
            ##"{"spaces":[{"id":"s","tabs":[\##(p),\##(r),{"id":"w","root":{"id":"w","type":"row","children":[{"id":"x","type":"column","children":[{"id":"q","type":"block","content":{"terminal":"t3"}},\##(n)],"size":{"weight":1.0}}]}}]}]}"##
        )
    }

    /// A move changes only what it moves. A pane the desktop adopted where the split puts it already leaves the
    /// document as it is; one moved from beside another pane leaves the rest of the tab as it was, here a column left
    /// with one child that the desktop's own tidy would flatten, dropping the pane floating over it.
    func testAMoveChangesOnlyWhatItMoves() throws {
        let floating = ##""floating":[{"content":{"terminal":"t20"},"edge":"bottom","id":"f"}]"##
        let k = ##"{"id":"k","type":"column",\##(floating),"children":[{"id":"x","type":"block","content":{"terminal":"t21"}}]}"##
        let adopted = try Self.read(##"{"value":{"spaces":[{"id":"s1","tabs":[{"id":"a","root":{"id":"a","type":"row","children":[\##(k),{"id":"p-a-sh","type":"block","size":{"weight":0.5},"content":{"terminal":"t1"}},{"id":"adopt:p:t16","type":"block","size":{"weight":0.5},"content":{"terminal":"t16"}}]}}]}]},"version":4}"##)
        XCTAssertEqual(adopted.applying(.place(terminal: "t16", pane: "p-unused", in: .split(pane: "p-a-sh", axis: .row, container: "s-unused"))), adopted.value)
        XCTAssertEqual(
            try Self.text(adopted.applying(.place(terminal: "t16", pane: "p-unused", in: .split(pane: "p-a-sh", axis: .column, container: "sdown")))),
            ##"{"spaces":[{"id":"s1","tabs":[{"id":"a","root":{"id":"a","type":"row","children":[\##(k),{"id":"sdown","type":"column","children":[{"id":"p-a-sh","type":"block","content":{"terminal":"t1"}},{"id":"adopt:p:t16","type":"block","content":{"terminal":"t16"}}],"size":{"weight":1.0}}]}}]}]}"##
        )

        // Adopted beside the tab's last pane, in a row the desktop made for it inside a column that carries more than
        // its children: the row it leaves gives way to the last pane, as the desktop tidies it; the column stays.
        let beside = try Self.read(##"{"value":{"spaces":[{"id":"s1","tabs":[{"id":"a","root":{"id":"a","type":"row","children":[{"id":"p-a-sh","type":"block","content":{"terminal":"t1"}},{"id":"c","type":"column",\##(floating),"children":[{"id":"adopt:s:t16","type":"row","children":[{"id":"l","type":"block","content":{"terminal":"t2"}},{"id":"adopt:p:t16","type":"block","content":{"terminal":"t16"}}]}]}]}}]}]},"version":4}"##)
        XCTAssertEqual(
            try Self.text(beside.applying(.place(terminal: "t16", pane: "p-unused", in: .split(pane: "p-a-sh", axis: .row, container: "s-unused")))),
            ##"{"spaces":[{"id":"s1","tabs":[{"id":"a","root":{"id":"a","type":"row","children":[{"id":"p-a-sh","type":"block","content":{"terminal":"t1"},"size":{"weight":0.5}},{"id":"adopt:p:t16","type":"block","content":{"terminal":"t16"},"size":{"weight":0.5}},{"id":"c","type":"column",\##(floating),"children":[{"id":"l","type":"block","content":{"terminal":"t2"}}]}]}}]}]}"##
        )
    }

    /// A tab or space the desktop made for the terminal moves, or takes its name, whole, as the desktop has it since:
    /// fields Remux doesn't know, a split the desktop made in it, and the name it gave when the phone gives none.
    func testATabOrSpaceTheDesktopMadeMovesWhole() throws {
        let tab = ##"{"id":"tbnew","name":"logs","pinned":true,"root":{"id":"tbnew","type":"row","children":[{"id":"adopt:p:t15","type":"block","size":{"weight":0.5},"content":{"terminal":"t15"}},{"id":"pz","type":"block","size":{"weight":0.5},"content":{"terminal":"t30"}}]}}"##
        let a = ##"{"id":"a","root":{"id":"a","type":"row","children":[]}}"##
        let b = ##"{"id":"b","root":{"id":"b","type":"row","children":[]}}"##
        let document = try Self.read(##"{"value":{"spaces":[{"id":"s1","tabs":[\##(a),\##(b),\##(tab)]}]},"version":4}"##)
        func moved(_ name: String) throws -> String {
            try Self.text(document.applying(.place(terminal: "t15", pane: "p-unused", in: .tab(id: "tbnew", name: name, space: "s1", after: "a"))))
        }
        XCTAssertEqual(try moved(""), ##"{"spaces":[{"id":"s1","tabs":[\##(a),\##(tab),\##(b)]}]}"##)
        let renamed = tab.replacingOccurrences(of: ##""name":"logs""##, with: ##""name":"docs""##)
        XCTAssertEqual(try moved(" docs "), ##"{"spaces":[{"id":"s1","tabs":[\##(a),\##(renamed),\##(b)]}]}"##)

        let space = ##"{"folder":"/w/a","id":"spnew","name":"","color":"teal","tabs":[\##(tab)]}"##
        let spaced = try Self.read(##"{"value":{"spaces":[{"id":"s1","tabs":[]},\##(space)]},"version":4}"##)
        XCTAssertEqual(spaced.applying(.place(terminal: "t15", pane: "p-unused", in: .space(id: "spnew", name: "", folder: "/w/a", tab: "tbnew"))), spaced.value)
        let named = space.replacingOccurrences(of: ##""name":"""##, with: ##""name":"notes""##)
        XCTAssertEqual(
            try Self.text(spaced.applying(.place(terminal: "t15", pane: "p-unused", in: .space(id: "spnew", name: " notes ", folder: "/w/a", tab: "tbnew")))),
            ##"{"spaces":[{"id":"s1","tabs":[]},\##(named)]}"##
        )
    }

    private static func json(_ text: String) throws -> HerdrCoreJSON {
        try HerdrCoreJSON(parsing: Array(text.utf8))
    }

    private static func text(_ value: HerdrCoreJSON?) throws -> String {
        String(decoding: try XCTUnwrap(value).bytes, as: UTF8.self)
    }

    static func read(_ result: String) throws -> HerdrCoreLayoutDocument {
        try HerdrCoreLayoutDocument(result: HerdrCoreJSON(parsing: Array(result.utf8)))
    }
}
