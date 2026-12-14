import Foundation

/// What a person closes from the phone.
enum HerdrCoreCloseTarget: Hashable, Sendable {
    /// A space, as the desktop's `space.close` closes it.
    case space(String)
    /// A tab, as the desktop's `tab.close`: the first of that id, else, for one the labels of a terminal with no tab
    /// label made, or a terminal's own session, the one holding `holding`.
    case tab(id: String?, holding: String)
    /// The pane showing a terminal, as the desktop's `pane.close`. A terminal in no space, a session of its own that
    /// the desktop doesn't show, ends with the helpers it started that nothing shows, as the desktop's `terminal.kill`
    /// command ends one (app `window.rs` `kill_tree`).
    case pane(String)
}

/// Why a close isn't made.
enum HerdrCoreCloseRefusal: Error, Equatable, Sendable {
    /// Before 0.1.13 a sub-agent outlives its parent unless it was started to die with it, and the desktop ends the
    /// hidden ones itself (app `window.rs` `kill_targets`, `hc.rs` `legacy_child_lifetime`), which Remux doesn't.
    case needsNewerCore(version: String)
    /// The layout hasn't been read, or its latest read failed, so what a close takes can't be worked out.
    case layoutUnavailable
    /// The desktop doesn't close it: a block the layout makes unclosable (`layout.rs` `closable`), or one floating
    /// over the tab, which isn't one of its panes.
    case notClosable
    case anotherMachine
    /// It's gone already.
    case gone
    /// The link isn't connected and listed, so nothing was sent.
    case disconnected

    /// What the screen says; nil where it says something else already.
    var message: String? {
        switch self {
        case .needsNewerCore(let version):
            "Closing from Remux needs Herdr Core \(HerdrCoreHello.closingVersion) or newer. This computer has \(version)."
        case .layoutUnavailable: "Remux can't close anything while this computer's Herdr layout can't be read."
        case .notClosable: "This pane can't be closed."
        case .anotherMachine: "This would close a terminal on another computer."
        case .disconnected: "Nothing was closed: not connected to Herdr Core."
        case .gone: nil
        }
    }
}

/// What closing a target does, worked out as Herdr's desktop works it out from the same layout and terminals (app
/// `window.rs` `pane.close`, `tab.close`, `space.close`, `close_terminals`): the part of the layout that goes, the
/// terminals asked to end, and every program that ends with them.
///
/// The desktop acts on its own model of the layout: the stored one, less the panes whose program exited or was
/// killed, which it takes out (`check_closed`), and with the terminals labelled into a space placed (`reconcile`,
/// `adopt`). A plan counts the same panes: the stored blocks it keeps, and the terminals `HerdrCoreListing` places by
/// their labels. A pane that is its tab's last closes its tab, and a tab that is its space's last closes its space.
///
/// The terminals asked to end are those of the trees that go, as the desktop's `addresses` lists them, floating
/// blocks' left out, and those placed by their labels there, which the desktop would have in its trees. From core
/// 0.1.13, core ends each sub-agent started without `--outlive-parent` when its parent ends, wherever it is shown
/// (core `notes.rs` `Orphaned`), so the desktop asks for no more (`kill_targets` walks only an older core's); those
/// count among what ends.
struct HerdrCoreClosePlan: Equatable, Sendable {
    enum Scope: Equatable, Sendable {
        /// A space, named as the desktop names it, with the tabs the desktop would show in it.
        case space(name: String, tabs: Int)
        /// A tab: its name, empty for the automatic one, and its number in its space.
        case tab(name: String, number: Int)
        case pane
        /// A terminal in no space, by the name its session has.
        case terminal(name: String)

        /// How much of the layout it takes.
        fileprivate var reach: Int {
            switch self {
            case .pane, .terminal: 0
            case .tab: 1
            case .space: 2
            }
        }
    }

    /// What the person asked to close.
    let target: HerdrCoreCloseTarget
    /// What closes: the target, or the tab or space it is the last of.
    let scope: Scope
    /// The layout's change; nil when the layout doesn't hold what closes, as a terminal its labels placed.
    let edit: HerdrCoreLayoutDocument.Edit?
    /// The terminals asked to end, in the desktop's order.
    let kills: [String]
    /// Every program that ends: those, and the sub-agents core ends with them.
    let ends: Set<String>
    /// The tabs that leave the layout with it, by id, those with no program in them included.
    let tabs: Set<String>
    /// The session it takes off: the space it closes, or the terminal in no space it ends; nil for a tab or a pane.
    let place: HerdrCoreSessionID.Place?

    var unconfirmedMessage: String {
        ends.count == 1
            ? "Herdr Core didn’t confirm that the program ended."
            : "Herdr Core didn’t confirm that every program ended."
    }

    /// Whether this plan, worked out again once the person agreed to `asked`, does no more than they agreed to: it
    /// ends no other program, and takes no more of the layout: no other tab, as one added to a space since, nor a
    /// tab or space for a pane or tab that is now its last.
    func isCovered(by asked: HerdrCoreClosePlan) -> Bool {
        (place == nil || place == asked.place) && scope.reach <= asked.scope.reach
            && ends.isSubset(of: asked.ends) && tabs.isSubset(of: asked.tabs)
    }

    /// What closing `target` does now, in `state`: its terminals and layout as one connection holds them. `home`, core's
    /// home folder when known, names a space there as the listing names it (`HerdrCoreListing`).
    init(_ target: HerdrCoreCloseTarget, in state: HerdrCoreLive.State, home: String? = nil) throws(HerdrCoreCloseRefusal) {
        guard state.documentFailure == nil, let document = state.document else { throw .layoutUnavailable }
        let model = Model(state: state, document: document, home: home)
        let part: Model.Part
        switch target {
        case .space(let id):
            guard let space = model.listing.spaces.firstIndex(where: { $0.id == id }) else { throw .gone }
            part = model.space(space)
        case .tab(let id, let holding):
            let found = model.listing.spaces.indices.lazy.compactMap { space in
                model.listing.spaces[space].tabs.firstIndex { tab in
                    id.map { tab.id == $0 } ?? (tab.id == nil && tab.terminals.contains(holding))
                }.map { (space, $0) }
            }.first
            if let (space, tab) = found {
                part = model.tab(tab, in: space)
            } else {
                guard id == nil else { throw .gone }
                part = try model.loose(holding)
            }
        case .pane(let address):
            if let (space, tab) = model.position(of: address) {
                part = try model.pane(address, in: tab, of: space)
            } else {
                part = try model.loose(address)
            }
        }
        self.target = target
        scope = part.scope
        edit = part.edit
        kills = part.kills
        ends = model.ending(kills)
        tabs = part.tabs
        place = part.place
        guard !ends.contains(where: { $0.contains("/") }) else { throw .anotherMachine }
    }

    /// The layout as the desktop would hold it, for working a plan out.
    private struct Model {
        /// A tab's terminals and panes.
        struct Tab {
            /// The live terminals of its tree, in tree order: what the desktop asks to end with it.
            var tree: [String] = []
            /// The live terminals its labels placed there.
            var labelled: [String] = []
            /// The live terminals of its floating blocks.
            var floating: Set<String> = []
            /// Its tree's pane blocks, and how many of them the desktop keeps.
            var blocks = 0
            var kept = 0
            /// Whether the layout holds it.
            var isStored = false

            /// Its panes, as the desktop counts them in its model.
            var panes: Int { kept + labelled.count }

            /// The desktop has it: it has a pane, or never had one, as a tab only loses its last pane's.
            var isShown: Bool { panes > 0 || blocks == 0 }
        }

        let state: HerdrCoreLive.State
        let document: HerdrCoreLayoutDocument
        let listing: HerdrCoreListing
        /// By the listing's spaces, then their tabs.
        let tabs: [[Tab]]
        /// The stored tabs' trees as the document holds them, by its spaces, then their tabs.
        let roots: [[HerdrCoreJSON]]
        /// The terminals the stored trees show, which have a pane in the desktop's model.
        let inPanes: Set<String>

        init(state: HerdrCoreLive.State, document: HerdrCoreLayoutDocument, home: String?) {
            self.state = state
            self.document = document
            listing = HerdrCoreListing(core: "", live: state, home: home)
            let isLive = { (address: String) in state.terminals[address]?.isLive == true && !state.closing.contains(address) }
            // A block whose program exited or was killed, or one core doesn't know, is taken out by the desktop
            // (`check_closed`); one a kept terminal waits in stays.
            let keeps = { (address: String) -> Bool in
                guard let record = state.terminals[address], !state.closing.contains(address) else { return false }
                return record.isLive || !["exited", "killed"].contains(record.reason ?? "")
            }
            let roots: [[HerdrCoreJSON]] = {
                guard case .array(let spaces)? = document.value["spaces"] else { return [] }
                return spaces.map { space in
                    guard case .array(let tabs)? = space["tabs"] else { return [] }
                    return tabs.map { $0["root"] ?? .null }
                }
            }()
            self.roots = roots
            tabs = listing.spaces.enumerated().map { spaceIndex, space in
                space.tabs.enumerated().map { tabIndex, listed in
                    var tab = Tab()
                    if spaceIndex < document.spaces.count, tabIndex < document.spaces[spaceIndex].tabs.count {
                        let root = document.spaces[spaceIndex].tabs[tabIndex].root
                        let tree = Set(root.terminals)
                        tab.isStored = true
                        tab.tree = Self.unique(root.terminals.filter(isLive))
                        tab.floating = Set(root.floatingTerminals.filter(isLive))
                        tab.labelled = listed.terminals.filter { !tree.contains($0) && !tab.floating.contains($0) }
                        let blocks = roots[spaceIndex][tabIndex].walk().filter(\.isPane)
                        tab.blocks = blocks.count
                        tab.kept = blocks.filter { $0.blockTerminal.map(keeps) ?? true }.count
                    } else {
                        tab.labelled = listed.terminals
                    }
                    return tab
                }
            }
            inPanes = Set(document.spaces.flatMap(\.tabs).flatMap(\.root.terminals))
        }

        /// The first tab showing `address` in a pane: in its tree, or placed there by its labels.
        func position(of address: String) -> (space: Int, tab: Int)? {
            for (space, tabs) in tabs.enumerated() {
                for (index, tab) in tabs.enumerated() where tab.tree.contains(address) || tab.labelled.contains(address) {
                    return (space, index)
                }
            }
            // On a floating block only.
            for (space, tabs) in tabs.enumerated() {
                if let index = tabs.firstIndex(where: { $0.floating.contains(address) }) { return (space, index) }
            }
            return nil
        }

        typealias Part = (
            scope: Scope, edit: HerdrCoreLayoutDocument.Edit?, kills: [String], tabs: Set<String>, place: HerdrCoreSessionID.Place?
        )

        func space(_ space: Int) -> Part {
            let listed = listing.spaces[space]
            let kills = Self.unique(tabs[space].flatMap { $0.tree + $0.labelled })
            let edit = space < document.spaces.count ? HerdrCoreLayoutDocument.Edit.removeSpace(id: listed.id) : nil
            let gone = Set(listed.tabs.compactMap(\.id))
            return (.space(name: listed.name, tabs: tabs[space].filter(\.isShown).count), edit, kills, gone, .space(listed.id))
        }

        func tab(_ index: Int, in space: Int) -> Part {
            let shown = tabs[space].indices.filter { $0 == index || tabs[space][$0].isShown }
            guard shown.count > 1 else { return self.space(space) }
            let tab = tabs[space][index]
            let listed = listing.spaces[space].tabs[index]
            let edit = tab.isStored ? listed.id.map(HerdrCoreLayoutDocument.Edit.removeTab(id:)) : nil
            return (.tab(name: listed.name, number: index + 1), edit, Self.unique(tab.tree + tab.labelled), Set([listed.id].compactMap { $0 }), nil)
        }

        func pane(_ address: String, in index: Int, of space: Int) throws(HerdrCoreCloseRefusal) -> Part {
            let tab = tabs[space][index]
            if tab.tree.contains(address) {
                let block = roots[space][index].walk().first { $0.blockTerminal == address }
                guard block?.isClosable != false else { throw .notClosable }
            } else if !tab.labelled.contains(address) {
                throw .notClosable
            }
            guard tab.panes > 1 else { return self.tab(index, in: space) }
            let edit: HerdrCoreLayoutDocument.Edit? = tab.tree.contains(address)
                ? .removePane(terminal: address, keepingTab: !tab.labelled.isEmpty) : nil
            return (.pane, edit, [address], [], nil)
        }

        /// A terminal in no space, listed as a session of its own.
        func loose(_ address: String) throws(HerdrCoreCloseRefusal) -> Part {
            guard let terminal = listing.terminals.first(where: { $0.address == address }) else { throw .gone }
            return (.terminal(name: terminal.name), nil, helpers(of: address), [], .terminal(address))
        }

        /// `address`, and the live terminals it started that have neither a pane nor a space label, and theirs, as
        /// the desktop's `kill_targets` follows them for an explicit `terminal.kill`. Only this computer's: one on a
        /// machine core added has its pane, if any, in that machine's layout, which Remux doesn't read, so it is left
        /// running, where the desktop, which reads it, ends one with no pane there.
        func helpers(of address: String) -> [String] {
            var doomed = [address]
            var index = 0
            while index < doomed.count {
                let parent = doomed[index]
                index += 1
                for terminal in state.terminals.live where terminal.parent == parent
                    && !terminal.address.contains("/")
                    && !doomed.contains(terminal.address)
                    && !state.closing.contains(terminal.address)
                    && !inPanes.contains(terminal.address)
                    && (terminal.labels["herdr.space"] ?? "").isEmpty {
                    doomed.append(terminal.address)
                }
            }
            return doomed
        }

        /// `kills`, and the live sub-agents core ends when their parent among them ends, and theirs.
        func ending(_ kills: [String]) -> Set<String> {
            var ends = Set(kills)
            var grew = true
            while grew {
                grew = false
                for terminal in state.terminals.live where terminal.dieWithParent
                    && terminal.parent.map(ends.contains) == true
                    && !ends.contains(terminal.address)
                    && !state.closing.contains(terminal.address) {
                    ends.insert(terminal.address)
                    grew = true
                }
            }
            return ends
        }

        private static func unique(_ addresses: [String]) -> [String] {
            var seen = Set<String>()
            return addresses.filter { seen.insert($0).inserted }
        }
    }
}

/// What came of a close the person agreed to.
enum HerdrCoreCloseOutcome: Equatable, Sendable {
    /// The layout holds the plan carried out, the one worked out again, and each of its terminals was asked to end once;
    /// those core refused to end, with why, and whether any program's end is still unconfirmed.
    case closed(HerdrCoreClosePlan, refused: [String: HerdrCoreCallError], unconfirmed: Bool = false)
    /// Worked out again, it now ends more, or takes more of the layout, than the person agreed to: nothing changed.
    case grown(HerdrCoreClosePlan)
    case refused(HerdrCoreCloseRefusal)
    /// The layout didn't take it, so nothing was ended.
    case notWritten(HerdrCoreLayoutWrite)
    /// The connection ended once it was asked, before core answered: nothing is claimed, and the next connection's
    /// listing says what came of it.
    case ended
}

/// A close as the person is asked it: the plan, and its question.
struct HerdrCoreCloseQuestion: Equatable, Sendable {
    let plan: HerdrCoreClosePlan
    /// For a pane's close, the pane as its tile names it.
    var pane: String? = nil

    /// The question, in the shape of every close's: the title names what closes, the message says only what happens,
    /// with how many programs end, which can be more than the screen shows, and the button is the verb. A space is a
    /// session, as Remux calls what runs under a computer of every kind, and closing it, or a terminal in no space, is a
    /// session's Delete (`SessionDeleteQuestion`).
    var confirmation: GhosttyCloseConfirmation {
        let programs = plan.ends.count
        switch plan.scope {
        case .space(let name, let tabs):
            let closing = tabs == 1 ? "Its tab will close" : "Its \(tabs) tabs will close"
            let ending = switch programs {
            case 0: ""
            case 1: ", and the program in it will end"
            default: ", and \(programs) programs will end"
            }
            return GhosttyCloseConfirmation(title: "Delete “\(name)”?", message: closing + ending + ".", action: "Delete")
        case .tab(let name, let number):
            return GhosttyCloseConfirmation(
                title: name.isEmpty ? "Close Tab \(number)?" : "Close “\(name)”?",
                message: Self.ending(programs),
                action: "Close"
            )
        case .pane:
            return GhosttyCloseConfirmation(
                title: pane.map { "Close “\($0)”?" } ?? "Close Pane?",
                message: Self.ending(programs),
                action: "Close"
            )
        case .terminal(let name):
            let started = switch programs - 1 {
            case ...0: ""
            case 1: ", with the program it started"
            case let others: ", with the \(others) programs it started"
            }
            return GhosttyCloseConfirmation(
                title: "Delete “\(name)”?",
                message: "This session will end\(started).",
                action: "Delete"
            )
        }
    }

    /// A tab's or pane's programs that end with it; nothing to say when none do.
    private static func ending(_ programs: Int) -> String {
        switch programs {
        case 0: ""
        case 1: "The program in it will end."
        default: "\(programs) programs will end."
        }
    }
}
