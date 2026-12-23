import HostdeckCore
import SwiftUI

/// "Edits Not Uploaded": each edit of an earlier run that did not reach its server, to upload,
/// look at or move to the Trash. Esc is "Later" and changes nothing. Closes by itself with the
/// last edit.
struct LeftoverEditsSheet: View {
    @Environment(AppModel.self) private var model
    @State private var selection: LeftoverEdit.ID?
    @State private var pendingTrash: LeftoverEdit?
    @State private var error: TrashError?
    @FocusState private var listFocused: Bool

    private struct TrashError {
        let title: String
        let message: String
    }

    private var edits: [LeftoverEdit] { model.leftoverEdits.edits }
    private var selected: LeftoverEdit? { edits.first { $0.id == selection } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Edits Not Uploaded")
                .font(.headline)
            Text("These files were edited in other apps, but the edits did not reach the server.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            List(edits, selection: $selection) { edit in
                LeftoverEditRow(
                    edit: edit, origin: model.leftoverOrigin(edit), note: model.uploadUnavailableReason(edit))
            }
            .listStyle(.bordered(alternatesRowBackgrounds: false))
            .frame(height: 240)
            .focused($listFocused)
            HStack {
                Button("Move to Trash…") { pendingTrash = selected }
                    .disabled(selected.map { model.leftoverUploads[$0.id] != nil } ?? true)
                Button("Show in Finder") { if let selected { model.showLeftoverInFinder(selected) } }
                    .disabled(selected == nil)
                Spacer()
                Button("Later") { model.closeLeftoverEdits() }
                    .keyboardShortcut(.cancelAction)
                Button("Upload") { if let selected { model.uploadLeftover(selected) } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(selected.map { model.uploadUnavailableReason($0) != nil } ?? true)
            }
        }
        .padding(20)
        .frame(width: 600)
        .onAppear {
            selection = edits.first?.id
            listFocused = true
            if edits.isEmpty { model.closeLeftoverEdits() }
        }
        .onChange(of: edits.map(\.id)) { old, new in listChanged(from: old, to: new) }
        .confirmationDialog(
            trashTitle,
            isPresented: Binding(get: { pendingTrash != nil }, set: { if !$0 { pendingTrash = nil } }),
            titleVisibility: .visible,
            presenting: pendingTrash
        ) { edit in
            Button("Move to Trash", role: .destructive) { moveToTrash(edit) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The file on the server stays as it is.")
        }
        .alert(
            error?.title ?? "",
            isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } }),
            presenting: error
        ) { _ in
            Button("OK") {}
        } message: { error in
            Text(error.message)
        }
    }

    private var trashTitle: String {
        guard let pendingTrash else { return "" }
        return String(localized: "Move the edit of “\(FileBrowserController.displayName(pendingTrash.name))” to the Trash?")
    }

    /// One main-queue hop: the last edit closes the sheet, and an error shows an alert, neither
    /// of which may come while the question is still being dismissed.
    private func moveToTrash(_ edit: LeftoverEdit) {
        DispatchQueue.main.async {
            guard let message = model.moveLeftoverToTrash(edit) else { return }
            let name = FileBrowserController.displayName(edit.name)
            error = TrashError(title: String(localized: "Could not move the edit of “\(name)” to the Trash"), message: message)
        }
    }

    /// An edit left the list (moved to the Trash, or its upload ended): the next one is selected.
    private func listChanged(from old: [LeftoverEdit.ID], to new: [LeftoverEdit.ID]) {
        if let pendingTrash, !new.contains(pendingTrash.id) { self.pendingTrash = nil }
        guard !new.isEmpty else {
            model.closeLeftoverEdits()
            return
        }
        if let selection, new.contains(selection) { return }
        let index = selection.flatMap { old.firstIndex(of: $0) } ?? 0
        selection = new[min(index, new.count - 1)]
    }
}

private struct LeftoverEditRow: View {
    let edit: LeftoverEdit
    /// "server — path"; nil: not known (`note` says so).
    let origin: String?
    /// Why it cannot be uploaded.
    let note: String?

    private var name: String { FileBrowserController.displayName(edit.name) }
    private var time: String {
        edit.edited.map(FileTableView.Style.dateFormatter.string(from:)) ?? String(localized: "date unknown")
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: FileTableView.Style.icon(for: RemoteItem(path: edit.name, name: edit.name, kind: .file)))
                .resizable()
                .frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(verbatim: name)
                        .truncationMode(.middle)
                        .help(name)
                    Spacer(minLength: 0)
                    Text(verbatim: time)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .layoutPriority(1)
                }
                .lineLimit(1)
                if let origin {
                    Text(verbatim: origin)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(origin)
                }
                if let note {
                    Text(verbatim: note)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: [name, origin, time, note].compactMap { $0 }.joined(separator: ", ")))
    }
}

/// Above the servers while there are edits an earlier run did not upload.
struct LeftoverEditsStrip: View {
    let count: Int
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.badge.clock")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("Edits to \(count) files were not uploaded to the server")
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("Show…") { model.showLeftoverEdits() }
                .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }
}
