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
    }

    /// The document's own JSON with `edit` made and everything else as it was; nil when what `edit` names isn't in the
    /// document. A rename changes a name alone, so nothing under a tab's root moves, and one to the name the place has
    /// changes nothing.
    func applying(_ edit: Edit) -> HerdrCoreJSON? {
        guard case .array(var spaces)? = value["spaces"] else { return nil }
        // An id or a name left out is the empty one the desktop reads there (`mirror.rs`, `#[serde(default)]`).
        func named(_ id: String) -> (HerdrCoreJSON) -> Bool {
            { ($0["id"] ?? .string("")) == .string(id) }
        }
        func rename(_ place: inout HerdrCoreJSON, _ name: String) {
            let name = HerdrCoreJSON.string(Self.trimmed(name))
            if (place["name"] ?? .string("")) != name { place.set("name", to: name) }
        }
        switch edit {
        case .renameSpace(let id, let name):
            guard let index = spaces.firstIndex(where: named(id)) else { return nil }
            rename(&spaces[index], name)
        case .renameTab(let id, let name):
            // The first tab of that id in the spaces' order, as the desktop finds it (`model.rs` `tab_mut`).
            let found = spaces.indices.lazy.compactMap { index -> (Int, [HerdrCoreJSON], Int)? in
                guard case .array(let tabs)? = spaces[index]["tabs"], let tab = tabs.firstIndex(where: named(id)) else { return nil }
                return (index, tabs, tab)
            }.first
            guard var (space, tabs, tab) = found else { return nil }
            rename(&tabs[tab], name)
            spaces[space].set("tabs", to: .array(tabs))
        }
        var edited = value
        edited.set("spaces", to: .array(spaces))
        return edited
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

private extension KeyedDecodingContainer {
    /// A field the desktop gives a default: absent, it takes `fallback`; null doesn't read (serde `#[serde(default)]`).
    func decode<T: Decodable>(_ type: T.Type, forKey key: Key, absent fallback: @autoclosure () -> T) throws -> T {
        contains(key) ? try decode(type, forKey: key) : fallback()
    }
}
