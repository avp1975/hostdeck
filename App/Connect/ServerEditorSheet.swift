import AppKit
import HostdeckCore
import SwiftUI

/// Create or edit a saved server. The password goes to Keychain only, after the server
/// itself was saved; the JSON never sees it. An address put into "Host" (`ftps://user@host:port/path`)
/// fills the other fields.
struct ServerEditorSheet: View {
    let request: EditorRequest
    @Environment(AppModel.self) private var model

    @State private var name: String
    @State private var proto: ServerProtocol
    @State private var host: String
    @State private var port: Int
    @State private var user: String
    @State private var usesKey: Bool
    @State private var keyPath: String
    @State private var password = ""
    @State private var initialPath: String
    @State private var nameEncoding: NameEncoding
    @State private var parent: UUID?
    @FocusState private var hostFocused: Bool
    @State private var error: String?
    @State private var warning: String?

    init(request: EditorRequest) {
        self.request = request
        let server = request.server
        _name = State(initialValue: server.name)
        _proto = State(initialValue: server.proto)
        _host = State(initialValue: server.host)
        _port = State(initialValue: server.port)
        _user = State(initialValue: server.user)
        if case .keyFile(let path) = server.auth {
            _usesKey = State(initialValue: true)
            _keyPath = State(initialValue: path)
        } else {
            _usesKey = State(initialValue: false)
            _keyPath = State(initialValue: "")
        }
        _initialPath = State(initialValue: server.initialPath ?? "")
        _nameEncoding = State(initialValue: server.nameEncoding ?? .auto)
        _parent = State(initialValue: request.parent)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(request.isNew ? String(localized: "New Server") : String(localized: "Edit Server"))
                .font(.headline)
                .padding([.horizontal, .top], 20)
            Form {
                Section {
                    Picker("Protocol", selection: protocolSelection) {
                        ForEach(ServerProtocol.allCases, id: \.self) { proto in
                            Text(proto.displayName).tag(proto)
                        }
                    }
                    .pickerStyle(.segmented)
                } footer: {
                    if proto == .ftp {
                        Text("The password and files are sent unencrypted. If your host supports FTPS, choose it.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Section {
                    LabeledContent("Host") {
                        HStack {
                            TextField("Host", text: $host, prompt: Text("example.com"))
                                .labelsHidden()
                                .accessibilityLabel("Host")
                                .focused($hostFocused)
                                .onSubmit { recognizeAddress(in: host) }
                                .onChange(of: host) { old, new in
                                    // More than one character put in at once is a paste (also over a
                                    // selection): recognised at once. Typed text waits for Return or leaving
                                    // the field (a half-typed `u@h`).
                                    if TextInsertion.inserted(from: old, to: new).count > 1 { recognizeAddress(in: new) }
                                }
                                .onChange(of: hostFocused) {
                                    if !hostFocused { recognizeAddress(in: host) }
                                }
                            Text(verbatim: ":")
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                            TextField("Port", value: $port, format: .number.grouping(.never))
                                .labelsHidden()
                                .accessibilityLabel("Port")
                                .frame(width: 70)
                        }
                    }
                    if hostNeedsHint {
                        Text("Enter only a host name or an IP address.")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                    TextField("User", text: $user)
                }
                Section {
                    if proto.supportsKeyAuth {
                        Picker("Sign-in method", selection: $usesKey) {
                            Text("Password").tag(false)
                            Text("Key").tag(true)
                        }
                        .pickerStyle(.segmented)
                    }
                    if logsInWithKey {
                        LabeledContent("Key file") {
                            HStack {
                                TextField("Key file", text: $keyPath, prompt: Text("~/.ssh/id_ed25519"))
                                    .labelsHidden()
                                Button("Choose…", action: chooseKeyFile)
                            }
                        }
                    } else {
                        SecureField("Password", text: $password, prompt: Text(request.isNew ? "" : String(localized: "Unchanged")))
                    }
                } footer: {
                    Text(authFooter)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section {
                    TextField("Name", text: $name, prompt: Text(namePrompt))
                        .onChange(of: name) { old, new in
                            // Names are free text: only a paste (more than one character at once) is
                            // taken for an address, typed text never is.
                            if TextInsertion.inserted(from: old, to: new).count > 1 { recognizePastedName(new) }
                        }
                    if nameNeedsHint {
                        Text("Remove the password from the name.")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                    TextField("Start folder", text: $initialPath, prompt: Text("Home folder"))
                    Picker("Group", selection: $parent) {
                        Text("No group").tag(UUID?.none)
                        ForEach(model.tree.allFolders(), id: \.folder.id) { item in
                            Text(item.path.joined(separator: " ▸ ")).tag(Optional(item.folder.id))
                        }
                    }
                    if proto != .sftp {
                        Picker("Name encoding", selection: $nameEncoding) {
                            ForEach(NameEncoding.allCases, id: \.self) { encoding in
                                Text(encoding.displayName).tag(encoding)
                            }
                        }
                    }
                }
            }
            .formStyle(.columns)
            HStack {
                Spacer()
                Button("Cancel") { model.sheet = nil }
                    .keyboardShortcut(.cancelAction)
                Button("Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 480)
        .onAppear { hostFocused = true }
        .alert(
            "Could not save the server",
            isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } }),
            presenting: error
        ) { _ in
            Button("OK") {}
        } message: { text in
            Text(text)
        }
        .alert(
            "The password was not saved",
            isPresented: Binding(get: { warning != nil }, set: { if !$0 { warning = nil } }),
            presenting: warning
        ) { _ in
            Button("OK") { model.sheet = nil }
        } message: { text in
            Text(text)
        }
    }

    // MARK: Values

    private func trimmed(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// FTP and FTPS always log in with a password; the key choice is kept for switching back.
    private var logsInWithKey: Bool { usesKey && proto.supportsKeyAuth }

    /// The protocol picker: the port follows the protocol while it holds the old default.
    private var protocolSelection: Binding<ServerProtocol> {
        Binding(get: { proto }, set: { new in
            port = ServerProtocol.port(afterSwitchingFrom: proto, to: new, current: port)
            proto = new
        })
    }

    /// "Host" holds more than a host: an address that was not recognised (it is never saved as the host).
    private var hostNeedsHint: Bool {
        !trimmed(host).isEmpty && !ServerAddress.isPlainHost(trimmed(host))
    }

    /// "Name" holds an address with a password (typed in, say): it would be saved to servers.json.
    private var nameNeedsHint: Bool { ServerAddress.nameHoldsPassword(name) }

    /// What an empty "Name" is shown as: `user@host` from the current fields, else a plain hint.
    private var namePrompt: String {
        trimmed(user).isEmpty || trimmed(host).isEmpty ? String(localized: "Optional") : "\(trimmed(user))@\(trimmed(host))"
    }

    private var canSave: Bool {
        !nameNeedsHint && ServerAddress.isPlainHost(trimmed(host)) && !trimmed(user).isEmpty && (1...65535).contains(port)
            && (!logsInWithKey || !trimmed(keyPath).isEmpty)
    }

    private var edited: Server {
        Server(
            id: request.server.id,
            name: trimmed(name),
            proto: proto,
            host: trimmed(host),
            port: port,
            user: trimmed(user),
            auth: logsInWithKey ? .keyFile(path: trimmed(keyPath)) : .password,
            initialPath: trimmed(initialPath).isEmpty ? nil : trimmed(initialPath),
            nameEncoding: editedNameEncoding)
    }

    /// None for SFTP. For FTP an untouched "Auto" keeps a missing value missing, so saving an
    /// unchanged card does not count as an edit of the server.
    private var editedNameEncoding: NameEncoding? {
        guard proto != .sftp else { return nil }
        if nameEncoding == .auto, request.server.nameEncoding == nil { return nil }
        return nameEncoding
    }

    /// Saving drops the stored secret when the address, user or login method changes.
    private var dropsStoredSecret: Bool {
        !request.isNew && (edited.identity != request.server.identity || edited.auth != request.server.auth)
    }

    private var authFooter: String {
        if logsInWithKey {
            return String(localized: "If the key is encrypted, its passphrase will be requested when connecting.")
        }
        if dropsStoredSecret, case .keyFile = request.server.auth {
            // Login by key before: the stored secret is the key's passphrase, whatever else changed.
            return String(localized: "The sign-in method changed: the saved key passphrase will be deleted. You can enter a password here or when connecting.")
        }
        if dropsStoredSecret {
            return String(localized: "The address or user changed: the saved password will be deleted. Enter a new one, or it will be requested when connecting.")
        }
        return request.isNew
            ? String(localized: "The password is stored in Keychain. You can leave it empty — it will be requested when connecting.")
            : String(localized: "Leave empty to keep the saved password.")
    }

    // MARK: Actions

    /// An address in "Host" that carries more than a host fills the fields it names: user, host,
    /// port (by the scheme when it has none), protocol, start folder, password (hidden field only).
    /// An address pasted into "Name" is moved the same way and "Name" is cleared; an empty "Name"
    /// stays empty (the list shows `user@host`). An address that does not parse loses its password
    /// (`ftp://u:pa/ss@h` → `ftp://u@h`, then recognised); anything else leaves the field as it is.
    private func recognizeAddress(in text: String, fromName: Bool = false) {
        guard let address = ServerAddress.parse(text) else {
            if let withoutPassword = ServerAddress.removingPassword(from: text) {
                host = withoutPassword
                recognizeAddress(in: withoutPassword)
            }
            return
        }
        guard address.hasMoreThanHost else { return }
        if let newProto = address.proto {
            proto = newProto
            port = address.port ?? newProto.defaultPort
        } else if let newPort = address.port {
            port = newPort
        }
        host = address.host
        if let newUser = address.user { user = newUser }
        if let path = address.path { initialPath = path }
        if let secret = address.password {
            password = secret
            usesKey = false
        }
        // The address pasted into Name has moved to the other fields; an empty Name stays empty
        // (the list then shows `user@host`).
        if fromName { name = "" }
    }

    /// An address pasted into "Name" is recognised as one pasted into "Host"; one that does not parse but
    /// has a password loses it. Any other pasted name stays as it is.
    private func recognizePastedName(_ text: String) {
        switch ServerAddress.pastedName(text) {
        case .address:
            recognizeAddress(in: text, fromName: true)
        case .withoutPassword(let cleaned):
            name = cleaned
            recognizePastedName(cleaned)
        case nil:
            break
        }
    }

    private func save() {
        // Commit the field being edited, so what was typed just before Return is saved.
        NSApp.keyWindow?.makeFirstResponder(nil)
        // Return in "Host" may reach the default button before the field's own submit.
        recognizeAddress(in: host)
        guard canSave else { return }
        switch model.saveServer(edited, parent: parent, password: logsInWithKey ? "" : password, request: request) {
        case .saved:
            model.sheet = nil
        case .savedWithoutPassword(let text):
            warning = text
        case .failed(let text):
            error = text
        }
    }

    /// Opens `~/.ssh` with hidden files visible (keys and the folder start with a dot).
    private func chooseKeyFile() {
        let panel = NSOpenPanel()
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: ".ssh", directoryHint: .isDirectory)
        panel.showsHiddenFiles = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "Choose an SSH private key")
        panel.prompt = String(localized: "Choose")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        keyPath = (url.path as NSString).abbreviatingWithTildeInPath
    }
}
