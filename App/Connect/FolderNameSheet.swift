import HostdeckCore
import SwiftUI

/// "New Folder" / "Rename" for a folder of saved servers.
struct FolderNameSheet: View {
    let request: FolderNameRequest
    @Environment(AppModel.self) private var model
    @State private var name: String
    @State private var error: String?

    init(request: FolderNameRequest) {
        self.request = request
        switch request.mode {
        case .create: _name = State(initialValue: String(localized: "New Folder"))
        case .rename(_, let currentName): _name = State(initialValue: currentName)
        }
    }

    private var isCreate: Bool {
        if case .create = request.mode { true } else { false }
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(isCreate ? String(localized: "New Folder") : String(localized: "Rename Folder"))
                .font(.headline)
            TextField("Name", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit(save)
            HStack {
                Spacer()
                Button("Cancel") { model.sheet = nil }
                    .keyboardShortcut(.cancelAction)
                Button(isCreate ? String(localized: "Create") : String(localized: "Rename"), action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmedName.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 340)
        .alert(
            "Could not save the folder",
            isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } }),
            presenting: error
        ) { _ in
            Button("OK") {}
        } message: { text in
            Text(text)
        }
    }

    private func save() {
        let newName = trimmedName
        guard !newName.isEmpty else { return }
        let mode = request.mode
        error = model.tryMutateCatalog { tree in
            switch mode {
            case .create(let parent):
                if let parent {
                    guard tree.folder(parent) != nil else { throw ServerTreeError.notFound }
                    tree.setExpanded(parent, true)
                }
                tree.addFolder(name: newName, parent: parent)
            case .rename(let id, _):
                guard tree.folder(id) != nil else { throw ServerTreeError.notFound }
                tree.rename(folder: id, to: newName)
            }
        }
        if error == nil { model.sheet = nil }
    }
}
