import AppKit
import HostdeckCore
import SwiftUI
import UniformTypeIdentifiers

/// "A file named “name” already exists…" during a transfer. The safe answer is the default: ↩ is
/// "Skip", Esc "Cancel Transfer"; "Replace", which overwrites, has no key and is missing where
/// a folder is involved.
/// `onAnswer(nil)` cancels the whole job.
struct ConflictPrompt: View {
    let question: ConflictQuestion
    /// The tab's server: the question may come from a tab that is not shown.
    let server: Server
    let queued: Int
    let onAnswer: (ConflictAnswer?) -> Void

    @State private var applyToAll = false

    private var title: String {
        let name = FileBrowserController.displayName(question.name)
        if !question.canReplace { return String(localized: "An item named “\(name)” already exists in the folder") }
        return question.direction == .upload
            ? String(localized: "A file named “\(name)” already exists on the server")
            : String(localized: "A file named “\(name)” already exists in the folder")
    }

    private var icon: NSImage {
        if !question.canReplace { return NSWorkspace.shared.icon(for: .folder) }
        let ext = (question.name as NSString).pathExtension
        let type = ext.isEmpty ? UTType.data : (UTType(filenameExtension: ext) ?? .data)
        return NSWorkspace.shared.icon(for: type)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            Image(nsImage: icon)
                .resizable()
                .frame(width: 48, height: 48)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 10) {
                Text(title)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(question.jobTitle)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .help(question.jobTitle)
                    Text("“\(server.displayName)” — \(server.address)")
                        .font(.caption)
                }
                .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Existing: \(Self.describe(question.existingSize, question.existingModified))")
                    Text("New: \(Self.describe(question.incomingSize, question.incomingModified))")
                }
                .monospacedDigit()
                if question.remaining > 0 {
                    Toggle("Apply to all (\(question.remaining) more)", isOn: $applyToAll)
                }
                if queued > 0 {
                    Text("More requests in the queue: \(queued)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Button("Cancel Transfer") { onAnswer(nil) }
                        .keyboardShortcut(.cancelAction)
                    Spacer()
                    if question.canReplace {
                        Button("Replace") { answer(.replace) }
                    }
                    Button("Keep Both") { answer(.keepBoth) }
                    Button("Skip") { answer(.skip) }
                        .keyboardShortcut(.defaultAction)
                }
                .padding(.top, 6)
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    private func answer(_ decision: ConflictDecision) {
        onAnswer((decision, question.remaining > 0 && applyToAll))
    }

    /// "12 KB, Nov 3, 2026, 10:14 AM"; what the listing did not give is left out.
    @MainActor static func describe(_ size: UInt64?, _ modified: Date?) -> String {
        let parts = [size.map(TransferFormat.bytes), modified.map(TransferFormat.date)].compactMap { $0 }
        return parts.isEmpty ? String(localized: "no information") : parts.joined(separator: ", ")
    }
}
