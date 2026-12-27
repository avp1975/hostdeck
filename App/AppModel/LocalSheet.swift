import Foundation
import HostdeckCore

/// Opens `ServerEditorSheet`.
struct EditorRequest: Identifiable {
    let id = UUID()
    var server: Server
    var parent: UUID?
    /// true: added to the catalog on save; false: replaces the saved server with the same id.
    var isNew: Bool
    /// Opened from a session's error screen: after saving, that tab is replaced by a new one
    /// with the edited server (a `Session` keeps the server it was opened with).
    var replacingSession: UUID?
}

/// Opens `FolderNameSheet`.
struct FolderNameRequest: Identifiable {
    enum Mode {
        case create(parent: UUID?)
        case rename(folderID: UUID, currentName: String)
    }

    let id = UUID()
    let mode: Mode
}

/// Opens `PermissionsSheet` for the selected items (absolute paths, so the sheet does not
/// depend on the folder shown while it is open).
struct PermissionsRequest: Identifiable {
    let id = UUID()
    let session: Session
    let items: [RemoteItem]
}

/// Opens `BatchRenameSheet` for the selected items.
struct BatchRenameRequest: Identifiable {
    let id = UUID()
    let form: BatchRenameForm
}

/// Opens `SyncSheet` ("Synchronize Folders…").
struct SyncRequest: Identifiable {
    let id = UUID()
    let setup: SyncSetup
}

/// Opens `GoToFolderSheet` ("Go to Folder…").
struct GoToFolderRequest: Identifiable {
    let id = UUID()
    let session: Session
}

/// Opens `SnippetQuestionsSheet`: the values of a snippet's `{?Name}` placeholders, asked
/// before it goes to the terminal. The folder and the selection were taken when it was chosen.
struct SnippetQuestionsRequest: Identifiable {
    let id = UUID()
    let session: Session
    let snippet: Snippet
    /// Each name once, in the order of first use.
    let questions: [String]
    let context: AppModel.SnippetContext
}

/// Opens `LeftoverEditsSheet`.
struct LeftoverEditsRequest: Identifiable {
    let id = UUID()
}

/// Sheets the user opens. A pending prompt waits until such a sheet is closed.
enum LocalSheet: Identifiable {
    case editor(EditorRequest)
    case folderName(FolderNameRequest)
    case permissions(PermissionsRequest)
    case batchRename(BatchRenameRequest)
    case sync(SyncRequest)
    case goToFolder(GoToFolderRequest)
    case snippetQuestions(SnippetQuestionsRequest)
    case leftoverEdits(LeftoverEditsRequest)

    var id: UUID {
        switch self {
        case .editor(let request): request.id
        case .folderName(let request): request.id
        case .permissions(let request): request.id
        case .batchRename(let request): request.id
        case .sync(let request): request.id
        case .goToFolder(let request): request.id
        case .snippetQuestions(let request): request.id
        case .leftoverEdits(let request): request.id
        }
    }
}
