import Foundation

/// What the phone shows of a Herdr core session: the terminal on screen, or the one it goes to, and the order
/// terminals were shown in. It is the phone's own, as each desktop window's focus is its own and not the layout's (app
/// `mirror.rs`: the document holds the tree, a window its view).
///
/// A tab's focused terminal is the one of it shown most recently, else its first, as the desktop's tab keeps
/// `focused` and the panes before it (`model.rs` `Tab::focus`, `focused_pane`). When the shown terminal goes, the
/// screen moves where the desktop's focus moves: to the terminal of its tab shown before it that is still there, else
/// the tab's first (`remove_pane`); and when its tab went with it, to the tab that took its place, else the last
/// (`remove_tab`).
struct HerdrCoreSpaceView {
    struct Tab: Equatable {
        /// The layout's id; nil for one made for a terminal by its labels.
        let id: String?
        /// As the desktop calls it: its name, else its place in the space, from 1 (`model.rs` `tab_name`).
        let name: String
        /// Its live terminals, in the layout's order.
        let terminals: [String]
        /// Those in a pane, the agents among which are the tab's (`HerdrCoreListing.Tab.panes`).
        let panes: [String]

        /// `panes` nil: all of `terminals`.
        init(id: String?, name: String, terminals: [String], panes: [String]? = nil) {
            self.id = id
            self.name = name
            self.terminals = terminals
            self.panes = panes ?? terminals
        }
    }

    /// The session's tabs that hold a terminal, as last followed.
    private(set) var tabs: [Tab] = []
    /// The terminal the screen shows, or goes to; nil when the session has none.
    private(set) var shown: String?
    /// Terminals the screen went to, the most recent first, each still in a tab.
    private var recent: [String] = []
    /// The shown terminal's tab, as last seen: where its neighbour is looked for once it goes.
    private var shownTab: (id: String?, index: Int)?

    /// Takes the session's tabs as they are now. A shown terminal still in them stays; one that went gives way to
    /// its neighbour. The first time, the screen goes to `lastShown` while it is there, else the first terminal.
    mutating func follow(_ tabs: [Tab], lastShown: String?) {
        let kept = tabs.filter { !$0.terminals.isEmpty }
        self.tabs = kept
        recent.removeAll { address in !kept.contains { $0.terminals.contains(address) } }
        if let shown, let index = index(of: shown) {
            shownTab = (self.tabs[index].id, index)
            return
        }
        let next: String?
        if shown == nil {
            next = lastShown.flatMap { index(of: $0) == nil ? nil : $0 } ?? self.tabs.first?.terminals.first
        } else if let gone = shownTab, let id = gone.id, let tab = self.tabs.first(where: { $0.id == id }) {
            next = focused(in: tab)
        } else if let gone = shownTab, let tab = self.tabs.indices.contains(gone.index) ? self.tabs[gone.index] : self.tabs.last {
            next = focused(in: tab)
        } else {
            next = self.tabs.first?.terminals.first
        }
        shown = nil
        shownTab = nil
        if let next { show(next) }
    }

    /// Goes to a terminal of the session's tabs; one not in them is ignored.
    mutating func show(_ address: String) {
        guard let index = index(of: address) else { return }
        shown = address
        shownTab = (tabs[index].id, index)
        recent.removeAll { $0 == address }
        recent.insert(address, at: 0)
    }

    /// The terminal of `tab` shown most recently, else its first.
    func focused(in tab: Tab) -> String? {
        recent.first { tab.terminals.contains($0) } ?? tab.terminals.first
    }

    /// The index of the tab holding `address`.
    func index(of address: String) -> Int? {
        tabs.firstIndex { $0.terminals.contains(address) }
    }
}
