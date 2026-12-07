import Foundation

/// One core's spaces as Herdr's desktop arranges them, each with its tabs and its live terminals, and the live
/// terminals in no space.
///
/// The desktop's layout document gives the spaces and tabs, with the terminals in each tab's tree and in its floating
/// blocks. A live terminal the layout doesn't place goes where its labels say, as the desktop adopts it (app
/// `window.rs` `reconcile`, `adopt`): into its tab, a new tab, or a new space. With no layout, or one that doesn't
/// read, the labels alone group the terminals, where the desktop shows nothing until it reads one. A terminal with no
/// space label, which the desktop doesn't show, is listed under the computer, unless another terminal started it: such
/// a sub-agent, with neither a pane nor a space label, is what the desktop calls a hidden child, which works for its
/// parent and ends with it (app `window.rs` `kill_targets`; `SKILL.md`: workers without a label or a pane stay hidden),
/// and isn't listed.
///
/// Only what runs on this computer is listed. A machine core added is another computer, which a person saves in
/// Remux by their own choice; its terminals, which core passes along in the same list, are left out.
struct HerdrCoreListing: Equatable, Sendable {
    struct Space: Equatable, Sendable {
        let id: String
        /// As the desktop calls it (`model.rs` `space_name`).
        let name: String
        /// What the desktop calls it without a name of its own: its first terminal's folder.
        let automaticName: String
        let tabs: [Tab]
    }

    struct Tab: Equatable, Sendable {
        /// Nil for one made for a terminal labelled with a space and no tab, which the desktop gives a fresh id.
        let id: String?
        /// The layout's name for it; empty for none, and for a tab made for a terminal by its labels.
        var name: String
        /// Live terminals, each a tile in the tab's Panes sheet: the tree's, in its order, then those only in its
        /// floating blocks, then the ones placed by their labels.
        var terminals: [String]
        /// Those of `terminals` in a pane: the tree's, and the ones placed by their labels, as the desktop adopts those
        /// into panes. Only these are agents: the desktop lists, alerts for and counts in its dots only a terminal in a
        /// pane (app `window.rs` `agents`, `model.rs` `alert_for`, `space_json`), which one in a floating block can be
        /// too once the desktop adopts it.
        var panes: [String]

        /// `panes` nil: all of `terminals`.
        init(id: String?, name: String = "", terminals: [String], panes: [String]? = nil) {
            self.id = id
            self.name = name
            self.terminals = terminals
            self.panes = panes ?? terminals
        }
    }

    /// A live terminal in no space that no other terminal started.
    struct Terminal: Equatable, Sendable {
        let address: String
        let name: String
    }

    /// The core's id, from its hello.
    let core: String
    let spaces: [Space]
    let terminals: [Terminal]

    /// `home`: the home folder of core's computer, which names a space there `~`, as the desktop names it; nil while
    /// unknown (`HerdrCoreLink.home`).
    init(core: String, live state: HerdrCoreLive.State, home: String?) {
        self.core = core
        // Addresses on a machine core added have its name before a slash (core `remote.rs`). A terminal this
        // connection asked to end is gone already, as the desktop doesn't place one it closes (app `window.rs`
        // `closing_terminals`).
        let live = state.terminals.live.filter { !$0.address.contains("/") && !state.closing.contains($0.address) }
        let records = Dictionary(live.map { ($0.address, $0) }, uniquingKeysWith: { first, _ in first })
        func isLive(_ address: String) -> Bool { records[address] != nil }

        var spaces = (state.document?.spaces ?? []).map { space in
            Building(
                id: space.id,
                name: space.name,
                folder: space.folder,
                tabs: space.tabs.map { tab in
                    let panes = tab.root.terminals.filter(isLive)
                    let floating = tab.root.floatingTerminals.filter { isLive($0) && !panes.contains($0) }
                    return Tab(id: tab.id, name: tab.name, terminals: panes + floating, panes: panes)
                },
                // The desktop names an unnamed space after the first terminal of its trees (`space_name`).
                first: space.tabs.lazy.flatMap(\.root.terminals).first
            )
        }
        let placed = Set((state.document?.spaces ?? []).flatMap(\.tabs).flatMap { $0.root.terminals + $0.root.floatingTerminals })

        // In the desktop's order of adoption: by address (`reconcile`, `orphans.sort()`).
        for terminal in live.filter({ !placed.contains($0.address) }).sorted(by: { $0.address < $1.address }) {
            guard let space = terminal.label(HerdrCoreLabel.space) else { continue }
            let tab = terminal.label(HerdrCoreLabel.tab)
            guard let index = spaces.firstIndex(where: { $0.id == space }) else {
                // Made unnamed, for the folder its terminal is in.
                spaces.append(Building(
                    id: space,
                    name: "",
                    folder: terminal.folder,
                    tabs: [Tab(id: tab, terminals: [terminal.address])],
                    first: terminal.address
                ))
                continue
            }
            if let tab, let tabIndex = spaces[index].tabs.firstIndex(where: { $0.id == tab }) {
                spaces[index].tabs[tabIndex].terminals.append(terminal.address)
                spaces[index].tabs[tabIndex].panes.append(terminal.address)
            } else {
                spaces[index].tabs.append(Tab(id: tab, terminals: [terminal.address]))
            }
            if spaces[index].first == nil { spaces[index].first = terminal.address }
        }
        self.spaces = spaces.map { space in
            let automatic = Self.folderName(space.first.flatMap { records[$0]?.folder } ?? space.folder, home: home)
            return Space(id: space.id, name: space.name.isEmpty ? automatic : space.name, automaticName: automatic, tabs: space.tabs)
        }
        terminals = live
            .filter { !placed.contains($0.address) && $0.label(HerdrCoreLabel.space) == nil && ($0.parent ?? "").isEmpty }
            .map { Terminal(address: $0.address, name: $0.shownName) }
    }

    /// The terminal a session shows: a terminal session's own while it is live; for a space, the one it showed last
    /// while that is still in the space, else the first of the first tab that has a live one. Nil when there is none.
    func terminal(at place: HerdrCoreSessionID.Place, lastShown: String?) -> String? {
        switch place {
        case .terminal(let address):
            let isLive = terminals.contains { $0.address == address }
                || spaces.contains { $0.tabs.contains { $0.terminals.contains(address) } }
            return isLive ? address : nil
        case .space(let id):
            guard let space = spaces.first(where: { $0.id == id }) else { return nil }
            if let lastShown, space.tabs.contains(where: { $0.terminals.contains(lastShown) }) { return lastShown }
            return space.tabs.lazy.compactMap(\.terminals.first).first
        }
    }

    /// A space while its terminals are placed.
    private struct Building {
        let id: String
        let name: String
        let folder: String
        var tabs: [Tab]
        /// The terminal its name comes from when it has none.
        var first: String?
    }

    /// A folder as a name: its last part, `~` for none and for the home folder (app `model.rs` `folder_name`), when
    /// `home` is known.
    static func folderName(_ path: String, home: String?) -> String {
        func isSeparator(_ character: Character) -> Bool { character == "/" || character == "\\" }
        func trimmed(_ path: String) -> Substring {
            var path = Substring(path)
            while path.last.map(isSeparator) == true { path.removeLast() }
            return path
        }
        if path.isEmpty || home.map({ trimmed($0) == trimmed(path) }) == true { return "~" }
        return path.split(whereSeparator: isSeparator).last.map(String.init) ?? String(path.prefix(1))
    }

    /// A folder as a shell prompt writes it: under the home folder, when `home` is known, from `~`.
    static func shownFolder(_ path: String, home: String?) -> String {
        func trimmed(_ path: String) -> String {
            var path = path
            while path.count > 1, path.hasSuffix("/") { path.removeLast() }
            return path
        }
        let path = trimmed(path)
        guard let home = home.map(trimmed), home.count > 1 else { return path }
        if path == home { return "~" }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    /// A title as the desktop shows it, without the spinner an agent animates in front of it, so it doesn't change
    /// with every frame (app `terminal.rs` `shown_title`).
    static func shownTitle(_ title: String) -> String {
        func isSpinner(_ scalar: Unicode.Scalar) -> Bool {
            switch scalar.value {
            case 0x2800...0x28FF, 0x00B7, 0x2722, 0x2733, 0x2736, 0x273B, 0x273D, 0x25D0...0x25D3: true
            default: false
            }
        }
        func isBraille(_ word: Substring) -> Bool {
            !word.isEmpty && word.unicodeScalars.allSatisfy { (0x2800...0x28FF).contains($0.value) }
        }
        let scalars = title.unicodeScalars
        let restStart = scalars.firstIndex { !isSpinner($0) && !$0.properties.isWhitespace } ?? scalars.endIndex
        let lead = scalars[..<restStart]
        if restStart != scalars.endIndex, lead.contains(where: isSpinner), lead.last?.properties.isWhitespace == true {
            return String(scalars[restStart...])
        }
        let words = title.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        if words.count >= 2, !words[0].isEmpty, words[0].unicodeScalars.count <= 3, !isBraille(words[0]), isBraille(words[1]) {
            let rest = words.count > 2 ? words[2].drop(while: \.isWhitespace) : ""
            return rest.isEmpty ? String(words[0]) : "\(words[0]) \(rest)"
        }
        return title
    }
}

extension HerdrCoreTerminal {
    /// Where it is now: what runs there, else where it started (app `window.rs` `adopt`, `track_folders`).
    var folder: String {
        foreground.flatMap { $0.cwd.isEmpty ? nil : $0.cwd } ?? cwd
    }

    /// A label's value; an empty one is no label, as the desktop reads them (app `window.rs` `reconcile`).
    func label(_ key: String) -> String? {
        labels[key].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Its program's exit code when it failed to start as the desktop tells it (app `window.rs` `launch_failure`): it
    /// exited with an error within 2 s of core making it.
    var failedStartCode: Int32? {
        guard reason == "exited", let exitCode, exitCode != 0, let created, let finished,
              (0...2).contains(finished.timeIntervalSince(created))
        else { return nil }
        return exitCode
    }
}

private extension HerdrCoreTerminal {
    /// Its name, else its title as shown, else what runs in it, else its address.
    var shownName: String {
        [name ?? "", HerdrCoreListing.shownTitle(title), foreground?.name ?? ""].first { !$0.isEmpty } ?? address
    }
}
