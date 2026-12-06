import Foundation

/// Herdr's desktop's layout document on a core, `herdr-app`: the spaces a person arranged, each with its tabs, each tab
/// a tree of panes (app `mirror.rs` `Document`, `layout.rs` `Node`).
///
/// Remux reads only the fields it draws from. Each must have the type the desktop's own types give it, and a node the
/// type, children and content its `Node` needs. A field the desktop gives a default may be absent but not null, as
/// serde reads it there, so a document written wrong fails to read and the last one read stays.
///
/// It keeps the document as core holds it too, which Remux edits and writes back: what Remux doesn't change goes back
/// as it came.
struct HerdrCoreLayoutDocument: Equatable, Sendable {
    static let name = "herdr-app"

    struct Space: Decodable, Equatable, Sendable {
        let id: String
        let name: String
        /// The folder the space was made for.
        let folder: String
        let tabs: [Tab]

        private enum CodingKeys: String, CodingKey {
            case id, name, folder, tabs
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id, absent: "")
            name = try container.decode(String.self, forKey: .name, absent: "")
            folder = try container.decode(String.self, forKey: .folder, absent: "")
            tabs = try container.decode([Tab].self, forKey: .tabs, absent: [])
        }
    }

    struct Tab: Decodable, Equatable, Sendable {
        let id: String
        let name: String
        let root: Node

        private enum CodingKeys: String, CodingKey {
            case id, name, root
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id, absent: "")
            name = try container.decode(String.self, forKey: .name, absent: "")
            // A tab without a tree has an empty row, as the desktop gives it (`mirror.rs` `empty_root`).
            root = try container.decode(Node.self, forKey: .root, absent: Node(id: "", kind: .row([])))
        }
    }

    /// A node of a tab's tree: a block, or a row, column or stack of nodes (`layout.rs` `Node`, `Kind`).
    struct Node: Decodable, Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            /// A block showing the terminal with this address.
            case terminal(String)
            /// A block showing something else: a mod, a tab's terminals, or an agent (`layout.rs` `Content`).
            case other
            /// Children side by side.
            case row([Node])
            /// Children one above the other.
            case column([Node])
            /// Children one at a time: the one whose id is `active`, else the first.
            case stack([Node], active: String?)
        }

        /// Its share of its row or column (`layout.rs` `Size`).
        enum Size: Decodable, Equatable, Sendable {
            /// So many pixels of the desktop's window.
            case pixels(Double)
            /// A share weighed against its neighbours'.
            case weight(Double)

            private enum CodingKeys: String, CodingKey {
                case px, weight
            }

            /// The first shape that reads, as the desktop's untagged `Size` is read.
            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                if let pixels = try? container.decode(Double.self, forKey: .px) {
                    self = .pixels(pixels)
                } else {
                    self = .weight(try container.decode(Double.self, forKey: .weight))
                }
            }
        }

        /// A block floating over a node, snapped to one of its edges (`layout.rs` `Float`). Remux reads what it shows,
        /// not where it sits.
        struct Float: Decodable, Equatable, Sendable {
            let id: String
            /// A terminal's block, or another's: `.terminal` or `.other`.
            let kind: Kind
            /// The desktop doesn't draw it.
            let isHidden: Bool

            init(id: String, kind: Kind, isHidden: Bool = false) {
                self.id = id
                self.kind = kind
                self.isHidden = isHidden
            }

            private enum CodingKeys: String, CodingKey {
                case id, content, hidden
            }

            /// As the desktop's: an id and content are required.
            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                id = try container.decode(String.self, forKey: .id)
                kind = try container.decode(Content.self, forKey: .content).kind
                isHidden = try container.decode(Bool.self, forKey: .hidden, absent: false)
            }
        }

        let id: String
        let kind: Kind
        /// Nil for a node without one.
        let size: Size?
        /// The desktop doesn't draw it.
        let isHidden: Bool
        /// Blocks floating over it (`layout.rs` `Node::floating`).
        let floating: [Float]
        /// The name a person gave it, which the desktop's pane rename sets (app `window.rs` `pane.rename`); nil for none.
        let title: String?

        init(id: String, kind: Kind, size: Size? = nil, isHidden: Bool = false, floating: [Float] = [], title: String? = nil) {
            self.id = id
            self.kind = kind
            self.size = size
            self.isHidden = isHidden
            self.floating = floating
            self.title = title
        }

        /// The name a person gave the block of `address` in this tree, if any.
        func title(of address: String) -> String? {
            switch kind {
            case .terminal(let shown): shown == address ? title : nil
            case .other: nil
            case .row(let children), .column(let children), .stack(let children, _):
                children.lazy.compactMap { $0.title(of: address) }.first
            }
        }

        /// The id of the first block of the tree showing `address`, floating ones not, as the desktop finds a
        /// terminal's pane (`model.rs` `pane_of`); nil for none, and for a block without an id.
        func pane(of address: String) -> String? {
            switch kind {
            case .terminal(let shown): shown == address && !id.isEmpty ? id : nil
            case .other: nil
            case .row(let children), .column(let children), .stack(let children, _):
                children.lazy.compactMap { $0.pane(of: address) }.first
            }
        }

        /// The terminals of its blocks in tree order, hidden ones included and floating ones not, as the desktop
        /// lists a tree's terminals (`layout.rs` `Node::terminals`, whose `walk` follows children only).
        var terminals: [String] {
            switch kind {
            case .terminal(let address): [address]
            case .other: []
            case .row(let children), .column(let children), .stack(let children, _): children.flatMap(\.terminals)
            }
        }

        /// The terminals of the blocks floating over it and over every node under it, in tree order.
        var floatingTerminals: [String] {
            let own = floating.compactMap { float -> String? in
                if case .terminal(let address) = float.kind { address } else { nil }
            }
            switch kind {
            case .terminal, .other: return own
            case .row(let children), .column(let children), .stack(let children, _):
                return own + children.flatMap(\.floatingTerminals)
            }
        }

        private enum CodingKeys: String, CodingKey {
            case id, type, content, children, active, size, hidden, floating, title
        }

        /// A node of a type the desktop doesn't know, a container without children, or a block whose content is none
        /// of the desktop's doesn't read, as there.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id, absent: "")
            size = try container.decodeIfPresent(Size.self, forKey: .size)
            isHidden = try container.decode(Bool.self, forKey: .hidden, absent: false)
            floating = try container.decode([Float].self, forKey: .floating, absent: [])
            title = try container.decodeIfPresent(String.self, forKey: .title)
            switch try container.decode(String.self, forKey: .type) {
            case "block": kind = try container.decode(Content.self, forKey: .content).kind
            case "row": kind = .row(try container.decode([Node].self, forKey: .children))
            case "column": kind = .column(try container.decode([Node].self, forKey: .children))
            case "stack":
                kind = .stack(
                    try container.decode([Node].self, forKey: .children),
                    active: try container.decodeIfPresent(String.self, forKey: .active)
                )
            case let type:
                throw DecodingError.dataCorruptedError(forKey: .type, in: container, debugDescription: "No node is a \(type).")
            }
        }

        /// What a block shows: the first of the desktop's untagged `Content` shapes that reads.
        private struct Content: Decodable {
            let kind: Kind

            private enum CodingKeys: String, CodingKey {
                case terminal, mod, tab, context, agent
            }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                if let address = try? container.decode(String.self, forKey: .terminal) {
                    kind = .terminal(address)
                } else if [CodingKeys.mod, .tab, .context, .agent].contains(where: { (try? container.decode(String.self, forKey: $0)) != nil }) {
                    kind = .other
                } else {
                    throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "No block shows this."))
                }
            }
        }
    }

    /// Core's version of the document: 0 while it was never written, and one more with each write.
    let version: UInt64
    /// The document as core holds it, all of it; null for none.
    let value: HerdrCoreJSON
    let spaces: [Space]

    private struct Value: Decodable {
        let spaces: [Space]

        private enum CodingKeys: String, CodingKey {
            case spaces
        }

        init(from decoder: Decoder) throws {
            spaces = try decoder.container(keyedBy: CodingKeys.self).decode([Space].self, forKey: .spaces, absent: [])
        }
    }

    /// The document `doc.get` answered with, `{value, version}`. A null or absent value is an empty document, as the
    /// desktop reads it (app `mirror_sync.rs` `read`).
    init(result: HerdrCoreJSON) throws {
        guard let version = result["version"]?.unsignedInteger else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "The layout has no version."))
        }
        try self.init(value: result["value"] ?? .null, version: version)
    }

    /// `value` as core's document at `version`, read as the desktop reads it.
    init(value: HerdrCoreJSON, version: UInt64) throws {
        self.init(version: version, value: value, spaces: value == .null ? [] : try JSONDecoder().decode(Value.self, from: Data(value.bytes)).spaces)
    }

    private init(version: UInt64, value: HerdrCoreJSON, spaces: [Space]) {
        self.version = version
        self.value = value
        self.spaces = spaces
    }

    /// The same document at `version`, as core numbers it once written.
    func at(_ version: UInt64) -> HerdrCoreLayoutDocument {
        HerdrCoreLayoutDocument(version: version, value: value, spaces: spaces)
    }

    // MARK: - Editing

    /// A change Remux makes to the layout, by id, as the desktop's own command makes it.
    enum Edit: Equatable, Sendable {
        /// A space's name, as the desktop's `space.rename` sets it (app `window.rs`): trimmed, and empty for the
        /// automatic one, its folder's name.
        case renameSpace(id: String, name: String)
        /// A tab's name, as the desktop's `tab.rename` sets it: trimmed, and empty for the automatic one, its number.
        case renameTab(id: String, name: String)
        /// A space and its tabs, as the desktop's `space.close` takes them out (app `model.rs` `remove_space`).
        case removeSpace(id: String)
        /// A tab, as the desktop's `tab.close` takes it out (`remove_tab`). Its space stays: Remux closes a space
        /// as a space, when the tab is the last the desktop would show in it (`HerdrCoreClosePlan`).
        case removeTab(id: String)
        /// The first block showing `terminal`, as the desktop's `pane.close` takes a pane out (`model.rs`
        /// `remove_pane`, `layout.rs` `Node::remove`): its share goes to the neighbour it was split from, a row or
        /// column left with one child gives way to it, and a tab left with no pane goes too. Its space stays, as
        /// for a tab.
        case removePane(terminal: String)
        /// As `removePane`, and a space left with no tab goes too, as the desktop takes out the pane of a terminal that
        /// ended (app `window.rs` `check_closed`, `model.rs` `remove_pane`, `remove_tab`): what a failed start made
        /// goes whole, a space no one asked to close included.
        case removeEndedPane(terminal: String)
        /// `terminal`, started already, put where the desktop's command that starts one puts its terminal
        /// (`Place`), in a block of its own: `pane`, or the one a tree shows it in already, as a desktop that adopted
        /// it first made for it (app `window.rs` `adopt_layout`), which moves there.
        case place(terminal: String, pane: String, in: Place)

        enum Place: Equatable, Sendable {
            /// A new tab `id` of space `space`, named `name` trimmed: after tab `after` while the space has it, else
            /// last, as the desktop's `tab.new` adds one after the tab it shows (`model.rs` `insert_tab`). Its tree is
            /// a row of the tab's id holding the block (`Tab::new`).
            case tab(id: String, name: String, space: String, after: String?)
            /// Beside pane `pane`, as the desktop's `pane.split` puts a new pane (`layout.rs` `Node::split`): after it
            /// in its row or column when that runs along `axis`, the two halving its share; else in a new row or
            /// column `container`, which takes the pane's place and size.
            case split(pane: String, axis: Axis, container: String)
            /// A new space `id` after the others, named `name` trimmed, made for `folder`, with one unnamed tab `tab`,
            /// as the desktop's `space.new` adds one (`model.rs` `insert_space`).
            case space(id: String, name: String, folder: String, tab: String)
        }

        /// The way a split runs: a row puts the new pane on the right, a column below (`layout.rs` `Axis`).
        enum Axis: String, Equatable, Sendable {
            case row
            case column
        }

        /// It puts a terminal that runs already, so it is written in the layout core holds then, whatever was read
        /// since it was made, and again after each conflict (`HerdrCoreLive`): dropped, the terminal would stay
        /// where its labels place it.
        var places: Bool {
            if case .place = self { true } else { false }
        }
    }

    /// The document's own JSON with `edit` made and everything else as it was; nil when what `edit` names isn't in the
    /// document. A rename changes a name alone, so nothing under a tab's root moves, and one to the name the place has
    /// changes nothing.
    func applying(_ edit: Edit) -> HerdrCoreJSON? {
        // A document never written has no spaces (`mirror.rs` `Document`, `#[serde(default)]`): only a new space goes in.
        guard case .array(var spaces) = value["spaces"] ?? .array([]) else { return nil }
        let named = Self.named
        func rename(_ place: inout HerdrCoreJSON, _ name: String) {
            let name = HerdrCoreJSON.string(Self.trimmed(name))
            if (place["name"] ?? .string("")) != name { place.set("name", to: name) }
        }
        /// The first tab that matches in the spaces' order, as the desktop finds a tab (`model.rs` `tab_mut`).
        func tab(where matches: (HerdrCoreJSON) -> Bool) -> (space: Int, tab: Int)? {
            for index in spaces.indices {
                if case .array(let tabs)? = spaces[index]["tabs"], let tab = tabs.firstIndex(where: matches) { return (index, tab) }
            }
            return nil
        }
        func changeTabs(of space: Int, _ change: (inout [HerdrCoreJSON]) -> Void) {
            guard case .array(var tabs)? = spaces[space]["tabs"] else { return }
            change(&tabs)
            spaces[space].set("tabs", to: .array(tabs))
        }
        switch edit {
        case .renameSpace(let id, let name):
            guard let index = spaces.firstIndex(where: named(id)) else { return nil }
            rename(&spaces[index], name)
        case .renameTab(let id, let name):
            guard let found = tab(where: named(id)) else { return nil }
            changeTabs(of: found.space) { rename(&$0[found.tab], name) }
        case .removeSpace(let id):
            guard let index = spaces.firstIndex(where: named(id)) else { return nil }
            spaces.remove(at: index)
        case .removeTab(let id):
            guard let found = tab(where: named(id)) else { return nil }
            changeTabs(of: found.space) { $0.remove(at: found.tab) }
        case .removePane(let terminal), .removeEndedPane(let terminal):
            // The pane's id, then the first tab holding a node of that id, as `pane_of` and `tab_of` find them.
            let roots = spaces.lazy.compactMap { space -> [HerdrCoreJSON]? in
                guard case .array(let tabs)? = space["tabs"] else { return nil }
                return tabs.compactMap { $0["root"] }
            }.joined()
            guard let pane = roots.lazy.flatMap({ $0.walk().filter { $0.blockTerminal == terminal } }).first?.nodeID,
                  !pane.isEmpty,
                  let found = tab(where: { $0["root"]?.walk().contains { $0.nodeID == pane } == true }),
                  case .array(let tabs)? = spaces[found.space]["tabs"],
                  var root = tabs[found.tab]["root"], root.removeNode(pane)
            else { return nil }
            root.collapse()
            changeTabs(of: found.space) { tabs in
                if root.walk().contains(where: \.isPane) {
                    tabs[found.tab].set("root", to: root)
                } else {
                    tabs.remove(at: found.tab)
                }
            }
            if case .removeEndedPane = edit, case .array(let tabs)? = spaces[found.space]["tabs"], tabs.isEmpty {
                spaces.remove(at: found.space)
            }
        case .place(let terminal, let pane, let place):
            guard Self.put(terminal, pane: pane, in: place, spaces: &spaces) else { return nil }
        }
        var edited = value == .null ? HerdrCoreJSON.object([]) : value
        edited.set("spaces", to: .array(spaces))
        return edited
    }

    /// Whether a space or tab is `id`: an id or a name left out is the empty one the desktop reads there (`mirror.rs`,
    /// `#[serde(default)]`).
    private static func named(_ id: String) -> (HerdrCoreJSON) -> Bool {
        { ($0["id"] ?? .string("")) == .string(id) }
    }

    /// `Edit.place`: false when the place isn't there to put the terminal in, or is another's, or the terminal's block
    /// can't be taken out of where it is.
    ///
    /// A desktop that adopted the terminal before this went in (app `window.rs` `adopt_layout`) put it where its labels
    /// say: a tab or space of the ids made for it, as it found them, or beside the tab's last pane. That place may have
    /// changed since in the desktop's hands. What is where it was meant already stays as it is; a tab or space made
    /// for it moves or takes its name as it is, whole; a block moves alone.
    private static func put(_ terminal: String, pane: String, in place: Edit.Place, spaces: inout [HerdrCoreJSON]) -> Bool {
        func tabsOf(_ space: Int) -> [HerdrCoreJSON] {
            if case .array(let tabs)? = spaces[space]["tabs"] { tabs } else { [] }
        }
        func showing(_ tab: HerdrCoreJSON) -> Bool {
            tab["root"]?.walk().contains { $0.blockTerminal == terminal } == true
        }
        func newTab(_ id: String, holding block: HerdrCoreJSON) -> HerdrCoreJSON {
            .object([
                .init(key: "id", value: .string(id)),
                .init(key: "name", value: .string("")),
                .init(key: "root", value: .object([
                    .init(key: "id", value: .string(id)),
                    .init(key: "type", value: .string("row")),
                    .init(key: "children", value: .array([block])),
                ])),
            ])
        }
        /// The terminal's block, taken out of where it shows, or a new one; nil when it shows where it can't be taken
        /// out, as a terminal shows in one block. Moved, it takes the size of its new place, as the desktop's
        /// `move_pane` moves a pane.
        func movingBlock() -> HerdrCoreJSON? {
            var block = takeOut(terminal, from: &spaces) ?? .object([
                .init(key: "id", value: .string(pane)),
                .init(key: "type", value: .string("block")),
                .init(key: "content", value: .object([.init(key: "terminal", value: .string(terminal))])),
            ])
            guard !spaces.indices.contains(where: { tabsOf($0).contains(where: showing) }) else { return nil }
            block.remove("size")
            return block
        }
        /// A name given, on a tab or space made for the terminal before: an empty one leaves the name it has.
        func give(_ given: String, to place: inout HerdrCoreJSON) {
            let name = trimmed(given)
            if !name.isEmpty, (place["name"] ?? .string("")) != .string(name) { place.set("name", to: .string(name)) }
        }
        switch place {
        case .tab(let id, let name, let space, let after):
            guard let into = spaces.firstIndex(where: named(space)) else { return false }
            var moved: HerdrCoreJSON
            let from = spaces.indices.first { tabsOf($0).contains(where: named(id)) }
            if let from, let index = tabsOf(from).firstIndex(where: named(id)) {
                // The tab made for the terminal: only it, as it is.
                var tabs = tabsOf(from)
                guard showing(tabs[index]) else { return false }
                moved = tabs.remove(at: index)
                spaces[from].set("tabs", to: .array(tabs))
                give(name, to: &moved)
            } else {
                guard let block = movingBlock() else { return false }
                moved = newTab(id, holding: block)
                moved.set("name", to: .string(trimmed(name)))
            }
            var tabs = tabsOf(into)
            let at = after.flatMap { after in tabs.firstIndex(where: named(after)) }.map { $0 + 1 } ?? tabs.endIndex
            tabs.insert(moved, at: at)
            spaces[into].set("tabs", to: .array(tabs))
        case .split(let target, let axis, let container):
            if spaces.indices.contains(where: { space in
                tabsOf(space).contains { $0["root"]?.walk().contains { $0.holds(target, then: terminal, along: axis.rawValue) } == true }
            }) { return true }
            guard let block = movingBlock(),
                  // The first tab holding the pane, as the desktop finds it (`model.rs` `tab_of`).
                  let space = spaces.indices.first(where: { space in
                      tabsOf(space).contains { $0["root"]?.walk().contains { $0.nodeID == target } == true }
                  })
            else { return false }
            var tabs = tabsOf(space)
            guard let index = tabs.firstIndex(where: { $0["root"]?.walk().contains { $0.nodeID == target } == true }),
                  var root = tabs[index]["root"], root.split(target, along: axis.rawValue, with: block, container: container)
            else { return false }
            tabs[index].set("root", to: root)
            spaces[space].set("tabs", to: .array(tabs))
        case .space(let id, let name, let folder, let tab):
            if let index = spaces.firstIndex(where: named(id)) {
                // The space made for the terminal: named, and otherwise as it is.
                guard tabsOf(index).contains(where: showing) else { return false }
                give(name, to: &spaces[index])
                return true
            }
            guard let block = movingBlock() else { return false }
            spaces.append(.object([
                .init(key: "id", value: .string(id)),
                .init(key: "name", value: .string(trimmed(name))),
                .init(key: "folder", value: .string(folder)),
                .init(key: "tabs", value: .array([newTab(tab, holding: block)])),
            ]))
        }
        return true
    }

    /// Takes the first block of the trees that shows `terminal` out of its tab, as the desktop's `pane.close` takes a
    /// pane out (`model.rs` `remove_pane`, `layout.rs` `Node::remove`), and returns it: its share goes back to its
    /// neighbour, and a row or column it leaves empty or with one child is tidied as `collapse` tidies it; the rest of
    /// the tree stays as it is (`takeNodeOut`). A tab left with no pane goes; its space stays. Nil when no tree shows
    /// it, or it is a tab's root, which the desktop can't take out either.
    private static func takeOut(_ terminal: String, from spaces: inout [HerdrCoreJSON]) -> HerdrCoreJSON? {
        for space in spaces.indices {
            guard case .array(var tabs)? = spaces[space]["tabs"] else { continue }
            for index in tabs.indices {
                guard var root = tabs[index]["root"], let block = root.walk().first(where: { $0.blockTerminal == terminal })
                else { continue }
                guard root.takeNodeOut(block.nodeID) else { return nil }
                if root.walk().contains(where: \.isPane) {
                    tabs[index].set("root", to: root)
                } else {
                    tabs.remove(at: index)
                }
                spaces[space].set("tabs", to: .array(tabs))
                return block
            }
        }
        return nil
    }

    /// A new id for a place in the layout, as the desktop makes one (`model.rs` `fresh_id`): `prefix`, `tb` for a tab,
    /// and 32 random hex digits.
    static func freshID(_ prefix: String) -> String {
        prefix + String(format: "%016llx%016llx", UInt64.random(in: .min ... .max), UInt64.random(in: .min ... .max))
    }

    /// Without the white space at either end, as Rust's `str::trim` takes it off.
    static func trimmed(_ name: String) -> String {
        let scalars = name.unicodeScalars
        guard let first = scalars.firstIndex(where: { !$0.properties.isWhitespace }),
              let last = scalars.lastIndex(where: { !$0.properties.isWhitespace })
        else { return "" }
        return String(scalars[first...last])
    }

    /// Writes `value` as the connected core's document at `version`, the one its edit was read at, behind everything
    /// queued before it: core refuses it with `conflict` once the document is at another version (core `api/doc.rs`
    /// `doc_set`).
    static func write(_ value: HerdrCoreJSON, at version: UInt64, on connection: HerdrCoreConnection) async throws -> HerdrCoreCall<Written> {
        let params = HerdrCoreJSON.object([
            .init(key: "name", value: .string(name)),
            .init(key: "value", value: value),
            .init(key: "version", value: .number(String(version))),
        ])
        return try await connection.call("doc.set", json: params, returning: Written.self)
    }

    /// `doc.set`'s result: the document's version now.
    struct Written: Decodable, Sendable {
        let version: UInt64
    }

    // MARK: - Reading

    /// A read of the connected core's own document, asked behind everything queued before it.
    struct Read: Sendable {
        fileprivate let call: HerdrCoreCall<Answer>

        /// Throws only what ended the connection, or `CancellationError`; why the document couldn't be read is the
        /// result's.
        var result: Result<HerdrCoreLayoutDocument, HerdrCoreDocumentFailure> {
            get async throws {
                do {
                    return try await call.value.document
                } catch let refusal as HerdrCoreCallError {
                    return .failure(.refused(refusal))
                } catch is HerdrCoreNoReply {
                    return .failure(.noReply)
                }
            }
        }
    }

    /// Asks for the connected core's own document now, without waiting for the answer.
    static func read(on connection: HerdrCoreConnection) async throws -> Read {
        Read(call: try await connection.call("doc.get", Params(name: name), returning: Answer.self))
    }

    /// `doc.get`'s result, holding why the document in it doesn't read, which a call whose result doesn't decode
    /// leaves out. It is read from the reply as core wrote it (`HerdrCoreRPC.reply`), so the document's own JSON comes
    /// with it.
    fileprivate struct Answer: Decodable, Sendable {
        let document: Result<HerdrCoreLayoutDocument, HerdrCoreDocumentFailure>

        init(from decoder: Decoder) {
            do {
                let reply = try HerdrCoreJSON(parsing: decoder.userInfo[HerdrCoreRPC.reply] as? [UInt8] ?? [])
                document = .success(try HerdrCoreLayoutDocument(result: reply["result"] ?? .null))
            } catch {
                document = .failure(.unreadable(String(describing: error)))
            }
        }
    }

    private struct Params: Encodable, Sendable {
        let name: String
    }
}

/// Why the layout document couldn't be read. The terminals go on without it.
enum HerdrCoreDocumentFailure: Error, Equatable, LocalizedError {
    /// The reply, or the document in it, doesn't read.
    case unreadable(String)
    case refused(HerdrCoreCallError)
    /// Core didn't answer in time.
    case noReply

    var errorDescription: String? {
        switch self {
        case .unreadable(let detail): "Remux couldn't read this machine's Herdr layout: \(detail)"
        case .refused(let error): "Herdr core wouldn't give this machine's layout: \(error.message)"
        case .noReply: "Herdr core didn't send this machine's layout in time."
        }
    }
}

/// A node of a tab's tree as the document holds it, which a close edits in place (app `layout.rs` `Node`). Only a
/// document that reads is edited, so each node has the shape `HerdrCoreLayoutDocument.Node` reads.
extension HerdrCoreJSON {
    var nodeID: String {
        if case .string(let id)? = self["id"] { id } else { "" }
    }

    /// A row's, column's or stack's children; nil for a block.
    var nodeChildren: [HerdrCoreJSON]? {
        guard self["type"] != .string("block"), case .array(let children)? = self["children"] else { return nil }
        return children
    }

    /// The terminal a block shows; nil for anything else. A terminal's content is read before a mod's, as the
    /// desktop's untagged `Content` is.
    var blockTerminal: String? {
        guard self["type"] == .string("block"), case .string(let address)? = self["content"]?["terminal"] else { return nil }
        return address
    }

    /// A pane, as the desktop counts a tab's panes: a terminal's block, or a mod's (`layout.rs` `is_pane`).
    var isPane: Bool {
        guard self["type"] == .string("block") else { return false }
        if blockTerminal != nil { return true }
        if case .string? = self["content"]?["mod"] { return true }
        return false
    }

    /// Whether the desktop's `pane.close` closes it (`layout.rs` `closable`, true unless set).
    var isClosable: Bool {
        self["closable"] != .bool(false)
    }

    /// It and every node under it, depth first, without the blocks floating over them (`layout.rs` `walk`).
    func walk() -> [HerdrCoreJSON] {
        [self] + (nodeChildren ?? []).flatMap { $0.walk() }
    }

    /// Takes out the first node of that id: among its own children first, then among theirs, as `remove_inner`
    /// does. A row's or column's child gives its share to the neighbour before it, else the one after; a stack whose
    /// active child goes shows the one that slides into its place, else its last. Whether one went.
    mutating func removeNode(_ id: String) -> Bool {
        guard var children = nodeChildren else { return false }
        guard let index = children.firstIndex(where: { $0.nodeID == id }) else {
            for index in children.indices {
                if children[index].removeNode(id) {
                    set("children", to: .array(children))
                    return true
                }
            }
            return false
        }
        let removed = children.remove(at: index)
        if isRowOrColumn, let gone = removed.weight {
            let neighbour = max(index - 1, 0)
            if children.indices.contains(neighbour), let weight = children[neighbour].weight {
                children[neighbour].set("size", to: .object([Member(key: "weight", value: .number(Self.text(weight + gone)))]))
            }
        }
        if self["type"] == .string("stack"), self["active"] == .string(id) {
            if let next = children.indices.contains(index) ? children[index] : children.last {
                set("active", to: .string(next.nodeID))
            } else {
                remove("active")
            }
        }
        set("children", to: .array(children))
        return true
    }

    /// Tidies what removals leave, as `layout.rs` `collapse` does: a row or column emptied goes, and one left with one
    /// child gives way to it, which takes its size. A stack's children stay, each tidied inside; the node itself stays.
    mutating func collapse() {
        guard var children = nodeChildren else { return }
        for index in children.indices { children[index].collapse() }
        if self["type"] != .string("stack") {
            children.removeAll { $0.isRowOrColumn && $0.nodeChildren?.isEmpty == true }
            for index in children.indices {
                guard children[index].isRowOrColumn, let only = children[index].nodeChildren, only.count == 1 else { continue }
                var child = only[0]
                if let size = children[index]["size"], size != .null { child.set("size", to: size) } else { child.remove("size") }
                children[index] = child
            }
        }
        set("children", to: .array(children))
    }

    private var isRowOrColumn: Bool {
        self["type"] == .string("row") || self["type"] == .string("column")
    }

    /// Takes out the first node of that id, as `removeNode` does, and tidies only the rows and columns it leaves on its
    /// way up, as `collapse` tidies them: one left empty goes, one left with one child gives way to it, which takes
    /// its size. One that carries more than its id, children and size stays, as a tidy would drop the rest; every
    /// other node of the tree stays as it is. Whether one went.
    mutating func takeNodeOut(_ id: String) -> Bool {
        guard var children = nodeChildren else { return false }
        if children.contains(where: { $0.nodeID == id }) { return removeNode(id) }
        guard let index = children.firstIndex(where: { $0.walk().contains { $0.nodeID == id } }),
              children[index].takeNodeOut(id)
        else { return false }
        // A stack's children are its tabs, which stay however few panes they hold.
        if self["type"] != .string("stack"), children[index].isPlainRowOrColumn, let left = children[index].nodeChildren {
            if left.isEmpty {
                children.remove(at: index)
            } else if left.count == 1 {
                var only = left[0]
                if let size = children[index]["size"], size != .null { only.set("size", to: size) } else { only.remove("size") }
                children[index] = only
            }
        }
        set("children", to: .array(children))
        return true
    }

    private var isPlainRowOrColumn: Bool {
        guard isRowOrColumn, case .object(let members) = self else { return false }
        return members.allSatisfy { ["id", "type", "children", "size"].contains($0.key) }
    }

    /// Whether this is an `axis` node (`row` or `column`) with the block showing `terminal` right after node `target`:
    /// where the desktop's `pane.split` of `target` along `axis` puts a new pane, in the target's parent or in a
    /// container that took its place.
    func holds(_ target: String, then terminal: String, along axis: String) -> Bool {
        guard self["type"] == .string(axis), let children = nodeChildren,
              let index = children.firstIndex(where: { $0.nodeID == target }), children.indices.contains(index + 1)
        else { return false }
        return children[index + 1].blockTerminal == terminal
    }

    /// The share `remove_inner` gives back or takes: its weight, 1 for a node without a size, nil for one sized in
    /// pixels, which neither gives nor takes (`layout.rs` `Size`, read as px first).
    private var weight: Float? {
        guard let size = self["size"], size != .null else { return 1 }
        if case .number? = size["px"] { return nil }
        guard case .number(let text)? = size["weight"] else { return nil }
        return Float(text)
    }

    /// A weight as the desktop writes one: its `f32`, widened to the `f64` that serde_json's `Value` holds and
    /// written shortest.
    private static func text(_ weight: Float) -> String {
        String(Double(weight))
    }
}

extension HerdrCoreJSON {
    /// Puts `new` beside node `target` of this tree, as `layout.rs` `Node::split` does: after it in its parent when
    /// that runs along `axis` (`row` or `column`), the target's share halved between the two, a target sized in pixels
    /// keeping its size and the new one taking half of 1; else, in the target's place, a new `axis` node `container`
    /// holding the target and `new`, which takes the target's size. Whether the target was found and split.
    mutating func split(_ target: String, along axis: String, with new: HerdrCoreJSON, container: String) -> Bool {
        if nodeID == target {
            wrap(along: axis, with: new, container: container)
            return true
        }
        guard var children = nodeChildren else { return false }
        if let index = children.firstIndex(where: { $0.nodeID == target }) {
            if self["type"] == .string(axis) {
                let share = (children[index].weight ?? 1) / 2
                let half = HerdrCoreJSON.object([Member(key: "weight", value: .number(Self.text(share)))])
                if children[index].weight != nil { children[index].set("size", to: half) }
                var new = new
                new.set("size", to: half)
                children.insert(new, at: index + 1)
            } else {
                children[index].wrap(along: axis, with: new, container: container)
            }
        } else {
            guard let index = children.indices.first(where: { children[$0].walk().contains { $0.nodeID == target } }),
                  children[index].split(target, along: axis, with: new, container: container)
            else { return false }
        }
        set("children", to: .array(children))
        return true
    }

    /// This node, in a new `axis` node `container` that takes its place and size, beside `new`. Options, which only a
    /// tree's root carries and the desktop reads there alone (`layout.rs` `Node` deserialize), go with the place to the
    /// container, so the tree stays one the desktop reads.
    private mutating func wrap(along axis: String, with new: HerdrCoreJSON, container: String) {
        var old = self
        let size = old["size"] ?? .null
        let options = old["options"] ?? .null
        old.remove("size")
        old.remove("options")
        var wrapper = HerdrCoreJSON.object([
            Member(key: "id", value: .string(container)),
            Member(key: "type", value: .string(axis)),
            Member(key: "children", value: .array([old, new])),
        ])
        if size != .null { wrapper.set("size", to: size) }
        if options != .null { wrapper.set("options", to: options) }
        self = wrapper
    }
}

private extension KeyedDecodingContainer {
    /// A field the desktop gives a default: absent, it takes `fallback`; null doesn't read (serde `#[serde(default)]`).
    func decode<T: Decodable>(_ type: T.Type, forKey key: Key, absent fallback: @autoclosure () -> T) throws -> T {
        contains(key) ? try decode(type, forKey: key) : fallback()
    }
}
