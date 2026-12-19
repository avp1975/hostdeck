import AppKit
import HostdeckCore
import HostdeckSSH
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
    @State private var method: SignInMethod
    @State private var keyPath: String
    /// The agent key to sign in with (its blob); nil = the agent's first key.
    @State private var agentKey: Data?
    @State private var agentKeys: [SSHAgentKey] = []
    /// Why the agent's keys could not be listed; saving is still allowed.
    @State private var agentProblem: String?
    /// The chosen jump server. A saved id that is no longer a candidate shows as "None" and is
    /// dropped on save (`jumpSelection`).
    @State private var jump: UUID?
    @State private var password = ""
    @State private var initialPath: String
    @State private var nameEncoding: NameEncoding
    @State private var parent: UUID?
    /// The port forward rules (saved for SFTP only).
    @State private var forwards: [ForwardDraft]
    /// "More Options" is open: from the start when the server has any of them set.
    @State private var showsMore: Bool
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
        switch server.auth {
        case .password:
            _method = State(initialValue: .password)
            _keyPath = State(initialValue: "")
        case .keyFile(let path):
            _method = State(initialValue: .keyFile)
            _keyPath = State(initialValue: path)
        case .agent(let key):
            _method = State(initialValue: .agent)
            _keyPath = State(initialValue: "")
            _agentKey = State(initialValue: key)
        }
        _jump = State(initialValue: server.jumpServerID)
        _initialPath = State(initialValue: server.initialPath ?? "")
        _nameEncoding = State(initialValue: server.nameEncoding ?? .auto)
        _parent = State(initialValue: request.parent)
        _forwards = State(initialValue: server.portForwards.map(ForwardDraft.init))
        _showsMore = State(initialValue: !(server.initialPath ?? "").isEmpty || server.jumpServerID != nil
            || (server.nameEncoding ?? .auto) != .auto || !server.portForwards.isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(request.isNew ? String(localized: "New Server") : String(localized: "Edit Server"))
                .font(.headline)
                .padding([.horizontal, .top], 20)
            Form {
                protocolSection
                addressSection
                signInSection
                nameSection
                moreOptions
            }
            // The look of the Settings window; the sheet's own background shows through, so the
            // title and the buttons sit on the same surface as the sections.
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            // The form is as tall as its content (the sheet's natural size) until that no longer
            // fits on the screen, say with many port forwards: then it scrolls, and Cancel/Save
            // stay visible under it.
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: Self.maxFormHeight)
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
        // A grouped form needs 500 points: narrower, it is clipped at both sides.
        .frame(width: 500)
        .onAppear { hostFocused = true }
        .task(id: logsInWithAgent) { if logsInWithAgent { await loadAgentKeys() } }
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

    // MARK: Sections

    @ViewBuilder
    private var protocolSection: some View {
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
                    .formFooter()
            }
        }
    }

    @ViewBuilder
    private var addressSection: some View {
        Section {
            TextField("Host", text: $host, prompt: Text("example.com"))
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
            TextField("Port", value: $port, format: .number.grouping(.never))
            TextField("User", text: $user, prompt: Text("Required"))
        } footer: {
            if hostNeedsHint {
                Text("Enter only a host name or an IP address.")
                    .formFooter(warning: true)
            }
        }
    }

    @ViewBuilder
    private var signInSection: some View {
        Section {
            if proto.supportsKeyAuth {
                Picker("Sign-in method", selection: $method) {
                    Text("Password").tag(SignInMethod.password)
                    Text("Key File").tag(SignInMethod.keyFile)
                    Text("SSH Agent").tag(SignInMethod.agent)
                }
                .pickerStyle(.segmented)
            }
            if logsInWithAgent {
                AgentKeyPicker(selection: $agentKey, keys: agentKeys)
            } else if logsInWithKeyFile {
                LabeledContent("Key file") {
                    HStack {
                        TextField("Key file", text: $keyPath, prompt: Text("~/.ssh/id_ed25519"))
                            .labelsHidden()
                        Button("Choose…", action: chooseKeyFile)
                    }
                }
            } else {
                SecureField("Password", text: $password, prompt: Text(passwordPrompt))
            }
        } footer: {
            if logsInWithAgent {
                VStack(alignment: .leading, spacing: 4) {
                    if let agentProblem { Text(agentProblem).formFooter(warning: true) }
                    if let agentSecretNotice { Text(agentSecretNotice).formFooter() }
                }
            } else {
                Text(authFooter)
                    .formFooter()
            }
        }
    }

    @ViewBuilder
    private var nameSection: some View {
        Section {
            TextField("Name", text: $name, prompt: Text(namePrompt))
                .onChange(of: name) { old, new in
                    // Names are free text: only a paste (more than one character at once) is
                    // taken for an address, typed text never is.
                    if TextInsertion.inserted(from: old, to: new).count > 1 { recognizePastedName(new) }
                }
            Picker("Group", selection: $parent) {
                Text("No group").tag(UUID?.none)
                ForEach(model.tree.allFolders(), id: \.folder.id) { item in
                    Text(item.path.joined(separator: " ▸ ")).tag(Optional(item.folder.id))
                }
            }
        } footer: {
            if nameNeedsHint {
                Text("Remove the password from the name.")
                    .formFooter(warning: true)
            }
        }
    }

    /// What most servers do not need, behind "More Options".
    @ViewBuilder
    private var moreOptions: some View {
        Section {
            if showsMore {
                TextField("Start folder", text: $initialPath, prompt: Text("Home folder"))
                if proto.supportsKeyAuth {
                    Picker("Jump server", selection: jumpSelection) {
                        Text("None").tag(UUID?.none)
                        ForEach(jumpCandidates) { server in
                            Text(server.displayName).tag(Optional(server.id))
                        }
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
        } header: {
            moreOptionsButton
        } footer: {
            if showsMore {
                if proto.supportsKeyAuth, jumpSelection.wrappedValue != nil {
                    Text("Hostdeck connects to this server through the jump server.")
                        .formFooter()
                }
            } else if proto.supportsTerminal, let problem = ForwardDraft.problem(forwards.map(\.rule)) {
                // It keeps the form from being saved: said here while its rows are hidden.
                Text(problem)
                    .formFooter(warning: true)
            }
        }
        if showsMore, proto.supportsTerminal {
            PortForwardsSection(drafts: $forwards)
        }
    }

    /// Opens and closes the settings most servers do not need.
    private var moreOptionsButton: some View {
        Button { showsMore.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .rotationEffect(.degrees(showsMore ? 90 : 0))
                    .accessibilityHidden(true)
                Text("More Options")
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(showsMore ? Text("Expanded") : Text("Collapsed"))
    }

    // MARK: Values

    /// The screen's height without the window's toolbar, the sheet's title and its buttons.
    private static var maxFormHeight: CGFloat {
        max(320, (NSScreen.main?.visibleFrame.height ?? 800) - 220)
    }

    private func trimmed(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private enum SignInMethod: Hashable {
        case password, keyFile, agent
    }

    /// FTP and FTPS always log in with a password; the key choice is kept for switching back.
    private var logsInWithKeyFile: Bool { method == .keyFile && proto.supportsKeyAuth }
    private var logsInWithAgent: Bool { method == .agent && proto.supportsKeyAuth }

    private var jumpCandidates: [Server] {
        JumpChain.candidates(for: request.server, among: model.tree.allServers().map(\.server))
    }

    /// A saved id that is not a candidate (its server deleted, now FTP, or now leading back here)
    /// shows as "None", and "None" is what is saved.
    private var jumpSelection: Binding<UUID?> {
        Binding(
            get: { jumpCandidates.contains { $0.id == jump } ? jump : nil },
            set: { jump = $0 })
    }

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
            && (!logsInWithKeyFile || !trimmed(keyPath).isEmpty)
            && (!proto.supportsTerminal || ForwardDraft.problem(forwards.map(\.rule)) == nil)
    }

    private var edited: Server {
        Server(
            id: request.server.id,
            name: trimmed(name),
            proto: proto,
            host: trimmed(host),
            port: port,
            user: trimmed(user),
            auth: editedAuth,
            initialPath: trimmed(initialPath).isEmpty ? nil : trimmed(initialPath),
            nameEncoding: editedNameEncoding,
            jumpServerID: proto.supportsKeyAuth ? jumpSelection.wrappedValue : nil,
            // Forwards ride on the SSH connection: FTP and FTPS keep none.
            portForwards: proto.supportsTerminal ? forwards.compactMap(\.rule) : [])
    }

    private var editedAuth: AuthKind {
        if logsInWithKeyFile { return .keyFile(path: trimmed(keyPath)) }
        if logsInWithAgent { return .agent(publicKey: agentKey) }
        return .password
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

    /// Switching to the agent from a method with a saved secret: that secret is deleted on save.
    private var agentSecretNotice: String? {
        guard dropsStoredSecret else { return nil }
        switch request.server.auth {
        case .keyFile: return String(localized: "The sign-in method changed: the saved key passphrase will be deleted.")
        case .password: return String(localized: "The sign-in method changed: the saved password will be deleted.")
        case .agent: return nil
        }
    }

    /// What an empty "Password" means.
    private var passwordPrompt: String {
        request.isNew || dropsStoredSecret ? String(localized: "Ask when connecting") : String(localized: "Unchanged")
    }

    private var authFooter: String {
        if logsInWithKeyFile {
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
            ? String(localized: "The password is stored in Keychain.")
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
        if let path = address.path {
            initialPath = path
            showsMore = true
        }
        if let secret = address.password {
            password = secret
            method = .password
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
        switch model.saveServer(edited, parent: parent, password: logsInWithKeyFile || logsInWithAgent ? "" : password, request: request) {
        case .saved:
            model.sheet = nil
        case .savedWithoutPassword(let text):
            warning = text
        case .failed(let text):
            error = text
        }
    }

    /// Lists the keys of the agent chosen in Settings, off the main thread (the agent may wait for
    /// an unlock). A failure is shown under the picker; saving stays possible.
    private func loadAgentKeys() async {
        let choice = model.preferences.sshAgent
        let result: Result<[SSHAgentKey], RemoteError> = await Task.detached { () -> Result<[SSHAgentKey], RemoteError> in
            let socket = choice.socketPath(
                home: NSHomeDirectory(), environment: ProcessInfo.processInfo.environment,
                launchctlSocket: AppModel.launchdAgentSocket)
            guard let socket else { return .failure(choice.missingSocketError) }
            do throws(RemoteError) { return .success(try SSHAgentClient(socketPath: socket).identities()) } catch { return .failure(error) }
        }.value
        // The blocking call cannot be cancelled: an answer that arrives after the method was changed
        // (or the sheet closed) is dropped, so it never overwrites a newer listing.
        guard !Task.isCancelled, logsInWithAgent else { return }
        switch result {
        case .success(let keys):
            agentKeys = keys
            agentProblem = nil
        case .failure(let error):
            agentKeys = []
            agentProblem = error.userMessage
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

private extension Text {
    /// A section footer of the grouped form: small, aligned with the sections' leading edge.
    func formFooter(warning: Bool = false) -> some View {
        font(.caption)
            .foregroundStyle(warning ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
