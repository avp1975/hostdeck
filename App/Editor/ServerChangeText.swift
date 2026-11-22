import Foundation
import HostdeckCore

/// "The file on the server changed after it was opened.": the text of the question asked before writing
/// over a file that changed on the server, for the built-in editor (a sheet on its window) and
/// for a file open in another app (a question in the main window).
@MainActor
enum ServerChangeText {
    static let title = String(localized: "The file on the server changed after it was opened.")

    /// The current and the at-open (or last saved) size and date, and what overwriting does.
    /// `mayBeOwnInterruptedWrite`: our previous write was cut off, which may be the change.
    static func details(current: RemoteItem, opened: RemoteFileSnapshot?, mayBeOwnInterruptedWrite: Bool) -> String {
        var text = [
            String(localized: "Now on the server: \(describe(size: current.size, modified: current.modified))."),
            String(localized: "When opened: \(describe(size: opened?.size, modified: opened?.modified))."),
            String(localized: "If you overwrite it, the changes on the server will be lost."),
        ].joined(separator: "\n")
        if mayBeOwnInterruptedWrite {
            text += "\n\n" + String(localized: "The previous save was interrupted — it may be what changed the file on the server, leaving it partly written.")
        }
        return text
    }

    /// "1.2 KB, Nov 20, 2026, 2:05 PM".
    static func describe(size: UInt64?, modified: Date?) -> String {
        let style = FileTableView.Style.self
        let sizeText = size.map { style.sizeText(Int64(clamping: $0)) } ?? String(localized: "size unknown")
        let dateText = modified.map(style.dateFormatter.string(from:)) ?? String(localized: "date unknown")
        return "\(sizeText), \(dateText)"
    }
}

/// The server-change question for a file open in another app, queued in the main window.
struct ServerChangeQuestion {
    /// The file's name as shown.
    let name: String
    let details: String
}
