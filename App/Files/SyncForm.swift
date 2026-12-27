import AppKit
import HostdeckCore
import SwiftUI

/// The upper part of the window for synchronizing folders: which way, which folders, and what to delete and to skip.
struct SyncForm: View {
    let setup: SyncSetup
    @State private var isTypingServerFolder = false

    var body: some View {
        directionPicker
        HStack(spacing: 12) {
            if setup.direction == .toServer { mac } else { server }
            Image(systemName: "arrow.right")
                .font(.title3)
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            if setup.direction == .toServer { server } else { mac }
        }
        HStack(spacing: 16) {
            deletes.layoutPriority(1)
            Spacer(minLength: 0)
            skip
        }
    }

    private var directionPicker: some View {
        Picker("Direction", selection: Binding(get: { setup.direction }, set: { setup.choose(direction: $0) })) {
            Text("Upload to Server").tag(SyncDirection.toServer)
            Text("Download to Mac").tag(SyncDirection.toMac)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .frame(maxWidth: .infinity)
    }

    // MARK: The folders

    private var mac: some View {
        SyncFolderBox(title: String(localized: "This Mac"), path: setup.mac.map(Self.text)) {
            Button("Choose…", action: chooseOnMac)
                .accessibilityLabel("Choose the folder on this Mac")
        }
    }

    private var server: some View {
        SyncFolderBox(title: setup.serverName, path: setup.server) {
            Button("Choose…") { isTypingServerFolder = true }
                .accessibilityLabel("Choose the folder on the server")
                .popover(isPresented: $isTypingServerFolder, arrowEdge: .bottom) {
                    SyncServerFolder(setup: setup) { isTypingServerFolder = false }
                }
        }
    }

    private static func text(_ url: URL) -> String {
        let path = (url.path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    private func chooseOnMac() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = setup.mac
        panel.prompt = String(localized: "Choose")
        panel.message = String(localized: "Choose the folder on this Mac")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        setup.choose(mac: url)
    }

    // MARK: What to delete and to skip

    private var deletes: some View {
        let isUpload = setup.direction == .toServer
        return Toggle(
            isUpload ? String(localized: "Delete files that are only on the server")
                : String(localized: "Move files that are only on this Mac to the Trash"),
            isOn: Binding(get: { setup.draft?.deletes ?? false }, set: { setup.setDeletes($0) }))
            .toggleStyle(.checkbox)
            .disabled(!setup.canChoose)
            .help(isUpload
                ? String(localized: "Files are deleted last, and only if every chosen file was uploaded.")
                : String(localized: "Files are moved to the Trash last, and only if every chosen file was downloaded. A folder that still holds a .DS_Store file stays."))
    }

    private var skip: some View {
        HStack(spacing: 8) {
            Text("Skip")
                .fixedSize()
                .accessibilityHidden(true)
            TextField("Skip", text: Binding(get: { setup.skip }, set: { setup.type(skip: $0) }), prompt: Text(verbatim: ""))
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .frame(minWidth: 120, idealWidth: 200, maxWidth: 200)
                .help("Names of files and folders, separated by commas. * stands for any characters, ? for one.")
                .onSubmit {
                    // Return also presses the button of the window, which is off until the new text is compared.
                    if setup.isOutdated { setup.compareNow() } else { setup.run() }
                }
        }
    }
}

/// "This Mac, ~/Sites/shop" with a button to choose another folder.
private struct SyncFolderBox<Choose: View>: View {
    let title: String
    /// nil: not chosen yet.
    let path: String?
    @ViewBuilder let choose: Choose

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "folder.fill")
                .font(.title3)
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: title)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(title)
                if let path {
                    let name = DisplayedName.text(for: path)
                    Text(verbatim: name)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(name)
                } else {
                    Text("Not Chosen").foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            choose
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .separatorColor)) }
    }
}

/// The folder of the server is typed, as in "Go to Folder…".
private struct SyncServerFolder: View {
    let setup: SyncSetup
    let close: () -> Void
    @State private var text: String
    @FocusState private var isFocused: Bool

    init(setup: SyncSetup, close: @escaping () -> Void) {
        self.setup = setup
        self.close = close
        _text = State(initialValue: setup.server)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("/var/www", text: $text)
                .textFieldStyle(.roundedBorder)
                .font(.body.monospaced())
                .focused($isFocused)
                .accessibilityLabel("Folder on the server")
                .onSubmit(choose)
            Text("A full path, ~/…, or a path relative to the current folder.")
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", action: close)
                    .keyboardShortcut(.cancelAction)
                Button("Choose", action: choose)
                    .keyboardShortcut(.defaultAction)
                    .disabled(setup.serverFolder(typed: text) == nil)
            }
        }
        .padding(16)
        .frame(width: 380)
        .onAppear { isFocused = true }
    }

    private func choose() {
        guard let folder = setup.serverFolder(typed: text) else { return }
        close()
        setup.choose(server: folder)
    }
}
