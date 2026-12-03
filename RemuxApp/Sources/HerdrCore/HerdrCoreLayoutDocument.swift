import Foundation

/// Herdr's desktop's layout document on a core, `herdr-app`: the spaces a person arranged, each with its tabs, each tab
/// a tree of panes (app `mirror.rs` `Document`, `layout.rs` `Node`).
///
/// Remux reads only the fields it draws from. Each must have the type the desktop's own types give it, and a node the
/// type, children and content its `Node` needs; null reads as absent where the desktop has a default.
struct HerdrCoreLayoutDocument: Decodable, Equatable, Sendable {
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
            id = try container.decodeIfPresent(String.self, forKey: .id) ?? ""
            name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
            folder = try container.decodeIfPresent(String.self, forKey: .folder) ?? ""
            tabs = try container.decodeIfPresent([Tab].self, forKey: .tabs) ?? []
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
            id = try container.decodeIfPresent(String.self, forKey: .id) ?? ""
            name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
            // A tab without a tree has an empty row, as the desktop gives it (`mirror.rs` `empty_root`).
            root = try container.decodeIfPresent(Node.self, forKey: .root) ?? Node(id: "", kind: .row([]))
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

        let id: String
        let kind: Kind
        /// Nil for a node without one.
        let size: Size?
        /// The desktop doesn't draw it.
        let isHidden: Bool

        init(id: String, kind: Kind, size: Size? = nil, isHidden: Bool = false) {
            self.id = id
            self.kind = kind
            self.size = size
            self.isHidden = isHidden
        }

        private enum CodingKeys: String, CodingKey {
            case id, type, content, children, active, size, hidden
        }

        /// A node of a type the desktop doesn't know, a container without children, or a block whose content is none
        /// of the desktop's doesn't read, as there.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decodeIfPresent(String.self, forKey: .id) ?? ""
            size = try container.decodeIfPresent(Size.self, forKey: .size)
            isHidden = try container.decodeIfPresent(Bool.self, forKey: .hidden) ?? false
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
    let spaces: [Space]

    private enum CodingKeys: String, CodingKey {
        case value, version
    }

    private struct Value: Decodable {
        let spaces: [Space]

        private enum CodingKeys: String, CodingKey {
            case spaces
        }

        init(from decoder: Decoder) throws {
            spaces = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent([Space].self, forKey: .spaces) ?? []
        }
    }

    /// The document `doc.get` answered with, `{value, version}`. A null or absent value is an empty document, as the
    /// desktop reads it (app `mirror_sync.rs` `read`).
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(UInt64.self, forKey: .version)
        spaces = try container.decodeIfPresent(Value.self, forKey: .value)?.spaces ?? []
    }

    /// Reads the connected core's own document. Throws only what ended the connection, or `CancellationError`; why the
    /// document couldn't be read is the result's.
    static func read(on connection: HerdrCoreConnection) async throws -> Result<HerdrCoreLayoutDocument, HerdrCoreDocumentFailure> {
        do {
            return try await connection.call("doc.get", Params(name: name), returning: Answer.self).value.document
        } catch let refusal as HerdrCoreCallError {
            return .failure(.refused(refusal))
        } catch is HerdrCoreNoReply {
            return .failure(.noReply)
        }
    }

    /// `doc.get`'s result, holding why the document in it doesn't read, which a call whose result doesn't decode
    /// leaves out.
    private struct Answer: Decodable, Sendable {
        let document: Result<HerdrCoreLayoutDocument, HerdrCoreDocumentFailure>

        init(from decoder: Decoder) {
            do {
                document = .success(try HerdrCoreLayoutDocument(from: decoder))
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
