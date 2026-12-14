import SwiftUI

/// A session as one of its rows shows it, in any list: where it runs, and the phone's record of it when there is one.
struct SessionRow: Hashable {
    let session: RemoteSessionIdentity
    /// The phone's record of the session; nil for one its computer lists that was never opened here.
    var saved: SavedWorkspace.ID?
    /// The row is in a Recent list, the phone's history, which a session leaves with nothing else changed.
    var isRecent = false
    /// The row offers a tmux or Herdr session's form, as the rows of Home's Recent and of a computer's page do; Home's
    /// Active rows and the Sessions sheet's don't.
    var editsForm = true
}

/// What a session's row offers, from the session's state alone, so a session has the same actions in every list and
/// each word means one thing:
/// - Disconnect: the phone lets go of a session open on it; the session keeps running.
/// - Delete: the session ends on its computer, after a question. Offered while it is known to be there (open on the
///   phone, or listed by its computer) and the computer can be reached; never in a Recent list, nor for Herdr's default
///   session, which `herdr session delete` refuses ("deleting the default session is not supported").
/// - Remove: the phone's record goes, and nothing changes on the computer. Offered in a Recent list, and for a recorded
///   session while its computer can't be reached.
/// - Edit, a tmux or Herdr session's form, where the list can show it; Rename, a Herdr core session's space, while the
///   session is open and connected and its space can be renamed.
struct SessionRowActions: Equatable {
    enum Edit: Equatable {
        case edit
        case rename
    }

    var disconnects = false
    var edit: Edit?
    var removes = false
    var deletes = false

    /// A full swipe takes the action at the edge, the first one declared: only Disconnect or Edit, which change nothing
    /// on the computer and nothing the phone can't get back. Never Delete or Remove.
    var allowsFullSwipe: Bool {
        disconnects || edit == .edit
    }
}

extension SessionRowActions {
    init(row: SessionRow, isOpen: Bool, isListed: Bool, canReachComputer: Bool, renamesSpace: Bool) {
        let locator = row.session.locator
        let isSaved = row.saved != nil || isOpen
        disconnects = isOpen
        if locator.backend == .herdrCore {
            edit = renamesSpace ? .rename : nil
        } else if isSaved, row.editsForm {
            edit = .edit
        }
        deletes = !row.isRecent && (isOpen || isListed) && canReachComputer
            && !(locator.backend == .herdr && locator.name == SessionBackend.herdr.defaultSessionName)
        removes = isSaved && (row.isRecent || !canReachComputer)
    }
}

enum SessionRowAction: Equatable {
    case disconnect
    case edit
    case rename
    case remove
    case delete
}

extension View {
    /// The row's actions as swipe buttons, in the same order and look in every list: Disconnect at the edge, then Edit
    /// or Rename, then Remove, and Delete innermost. Each is a word, so one session's buttons have one shape
    /// everywhere. Delete is red without the destructive role, which would have the list take the row out on the tap,
    /// before the person has answered its question. The others are the system's gray: untinted, a swipe button is a
    /// light gray in light mode that its white word hardly shows on.
    func sessionRowActions(_ actions: SessionRowActions, perform: @escaping (SessionRowAction) -> Void) -> some View {
        swipeActions(edge: .trailing, allowsFullSwipe: actions.allowsFullSwipe) {
            if actions.disconnects {
                Button("Disconnect") { perform(.disconnect) }
                    .tint(Color(.systemGray))
                    .accessibilityIdentifier("session.disconnect")
            }
            switch actions.edit {
            case .edit?:
                Button("Edit") { perform(.edit) }
                    .tint(.accentColor)
                    .accessibilityIdentifier("session.edit")
            case .rename?:
                Button("Rename") { perform(.rename) }
                    .tint(Color(.systemGray))
                    .accessibilityIdentifier("session.rename")
            case nil:
                EmptyView()
            }
            if actions.removes {
                Button("Remove") { perform(.remove) }
                    .tint(Color(.systemGray))
                    .accessibilityIdentifier("session.remove")
            }
            if actions.deletes {
                Button("Delete") { perform(.delete) }
                    .tint(.red)
                    .accessibilityIdentifier("session.delete")
            }
        }
    }
}

/// A row's long-press menu: Rename and Delete, as its swipe offers them, with Delete last.
struct SessionRowMenu: View {
    let actions: SessionRowActions
    let perform: (SessionRowAction) -> Void

    var body: some View {
        if actions.edit == .rename {
            Button {
                perform(.rename)
            } label: {
                Label("Rename", systemImage: "pencil")
            }
            .accessibilityIdentifier("session.menu.rename")
        }
        if actions.deletes {
            Button(role: .destructive) {
                perform(.delete)
            } label: {
                Label("Delete", systemImage: "trash")
            }
            .accessibilityIdentifier("session.menu.delete")
        }
    }
}

/// What Delete asks before it ends a session on its computer, in the shape of every close's question: the title names
/// the session, the message says only what happens, and the button is the verb.
struct SessionDeleteQuestion: Equatable {
    enum Ending: Equatable {
        /// tmux and Herdr TUI identify a session by name.
        case named(SavedServer)
        /// A Herdr core session's close, as core's plan has it, in its own built sentence.
        case core(HerdrCoreCloseQuestion)
    }

    let session: RemoteSessionIdentity
    let name: String
    let ending: Ending

    var confirmation: GhosttyCloseConfirmation {
        switch ending {
        case .core(let question):
            question.confirmation
        case .named(let server):
            GhosttyCloseConfirmation(
                title: "Delete “\(name)”?",
                message: "This will permanently delete the session from \(server.displayName).",
                action: "Delete"
            )
        }
    }
}

/// Why a Delete or a Remove didn't happen, for the person to read.
struct SessionDeleteFailure: Equatable {
    let title: String
    let message: String
}

/// What Delete has to say: its question, or why it didn't end the session.
enum SessionDeletePrompt: Equatable {
    case question(SessionDeleteQuestion)
    case failure(SessionDeleteFailure)

    var alert: GhosttyCloseAlert {
        switch self {
        case .question(let question):
            GhosttyCloseAlert(question.confirmation, confirmIdentifier: "session.delete.confirm")
        case .failure(let failure):
            GhosttyCloseAlert(title: failure.title, message: failure.message, action: nil, confirmIdentifier: "")
        }
    }
}

extension View {
    /// Delete's prompt from a list, Home, a computer's page and the Sessions sheet, in the alert every close is asked
    /// with (`ghosttyCloseAlert`). Only the place in front shows it (`isActive`).
    func sessionDeleteAlert(
        _ prompt: SessionDeletePrompt?,
        isActive: Bool,
        answer: @escaping (Bool) -> Void
    ) -> some View {
        ghosttyCloseAlert(isActive ? prompt?.alert : nil, answer: answer)
    }
}
