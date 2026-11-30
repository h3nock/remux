/// The wait for a full-screen program to redraw after the software keyboard changes its rows (slide-then-swap),
/// shared by tmux and Herdr. While it waits, the picture on screen keeps its rows and the new state stays off
/// screen; it says when the new state may show. It keeps no timer: its owner arms one for `due`.
///
/// The wait begins when the rows are asked. Until the program's state leaves the rows on screen, that state is
/// the old size and shows live, so a size that is never applied leaves the slide live. Once it has left them, every
/// state is held until the program has redrawn at the rows asked last; a size asked before and overtaken (the short
/// state when the keyboard closes before its open applied) never shows. The program has redrawn when a unit of
/// drawing it marks complete (tmux: a synchronized-output block; Herdr: an even content revision) is newer than the
/// one it had at the new size, or when it has drawn and then been quiet for `quiet` outside a unit: the quiet counts
/// from its drawing, not from a notice of the size applying, because tmux holds a pane's resize signal back for a
/// while after another. At `limit` after the first ask the newest state shows, applied or not, and the rows stay as
/// asked.
struct TerminalRedrawWait: Equatable {
    enum Verdict: Equatable {
        /// The state is the old size: show it as it comes.
        case live
        /// Keep the picture on screen.
        case hold
        /// The wait is over: show the newest state.
        case show
    }

    static let limit: Duration = .seconds(1)
    static let quiet: Duration = .milliseconds(60)

    /// The rows of the picture on screen.
    let shownRows: UInt16
    /// The rows asked last.
    private(set) var targetRows: UInt16
    private let deadline: ContinuousClock.Instant
    /// A state at other rows than `shownRows` has come since the first ask.
    private var leftShown = false
    /// A state at `targetRows` has come since it was asked.
    private var landed = false
    /// The program's drawing when it had the new size: its first progress after landing.
    private var baseline: UInt64?
    private var quietDeadline: ContinuousClock.Instant?

    init(shownRows: UInt16, targetRows: UInt16, askedAt: ContinuousClock.Instant) {
        self.shownRows = shownRows
        self.targetRows = targetRows
        deadline = askedAt + Self.limit
    }

    /// Newer rows are asked while the picture is held; the limit still counts from the first ask.
    mutating func retarget(_ rows: UInt16) {
        guard rows != targetRows else { return }
        targetRows = rows
        landed = false
        baseline = nil
        quietDeadline = nil
    }

    /// The program's state now has `rows`; `drawn` when the state carries its picture at them (a Herdr frame), not only
    /// a notice of the size (a tmux layout). State at other rows than those asked last, as a size overtaken by a newer
    /// one still arriving, isn't the state asked for, and nothing it drew counts.
    mutating func rowsChanged(to rows: UInt16, drawn: Bool = false, at now: ContinuousClock.Instant) -> Verdict {
        if rows != shownRows { leftShown = true }
        if rows != targetRows {
            landed = false
            baseline = nil
            quietDeadline = nil
        } else if leftShown, !landed {
            landed = true
            if drawn { quietDeadline = now + Self.quiet }
        }
        return verdict(at: now)
    }

    /// The program drew: `revision` counts its completed units of drawing, and `busy` says one is under way.
    mutating func progressed(revision: UInt64, busy: Bool, at now: ContinuousClock.Instant) -> Verdict {
        if landed {
            if let baseline {
                if !busy, revision > baseline { return .show }
                quietDeadline = busy ? nil : now + Self.quiet
            } else {
                baseline = revision
            }
        }
        return verdict(at: now)
    }

    func verdict(at now: ContinuousClock.Instant) -> Verdict {
        if now >= deadline { return .show }
        if landed, let quietDeadline, now >= quietDeadline { return .show }
        return leftShown ? .hold : .live
    }

    /// When `verdict(at:)` next changes on its own.
    var due: ContinuousClock.Instant {
        guard landed, let quietDeadline else { return deadline }
        return min(deadline, quietDeadline)
    }
}
