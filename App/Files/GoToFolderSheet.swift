import HostdeckCore
import SwiftUI

/// "Go to Folder…" (⇧⌘G): an absolute path, `~` / `~/…`, or one relative to the shown folder.
struct GoToFolderSheet: View {
    let request: GoToFolderRequest
    @Environment(AppModel.self) private var model
    @State private var text: String
    @FocusState private var focused: Bool

    init(request: GoToFolderRequest) {
        self.request = request
        _text = State(initialValue: request.session.path)
    }

    private var target: String? {
        RemotePath.resolve(text, relativeTo: request.session.path, home: request.session.homePath)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Go to Folder")
                .font(.headline)
            TextField("/var/www", text: $text)
                .textFieldStyle(.roundedBorder)
                .font(.body.monospaced())
                .focused($focused)
                .onSubmit(go)
            Text("A full path, ~/…, or a path relative to the current folder.")
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { close() }
                    .keyboardShortcut(.cancelAction)
                Button("Go", action: go)
                    .keyboardShortcut(.defaultAction)
                    .disabled(target == nil)
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear { focused = true }
    }

    private func go() {
        guard let target else { return }
        close()
        model.browser(for: request.session).openTyped(target)
    }

    private func close() {
        if case .goToFolder(let shown)? = model.sheet, shown.id == request.id { model.sheet = nil }
    }
}
