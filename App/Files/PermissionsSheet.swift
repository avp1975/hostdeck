import AppKit
import HostdeckCore
import SwiftUI

extension RemoteItem {
    var isSymbolicLink: Bool {
        if case .symlink = kind { true } else { false }
    }
}

/// "Permissions…" (⌘I) for the selected items: rwx checkboxes for owner, group and others
/// (mixed while the items disagree; only the bits touched change) and the octal value, which
/// sets the whole mode of every item (three digits keep each item's setuid/setgid/sticky bits).
/// On SFTP tabs whose account can run commands: owner and group. With folders selected: the
/// same for everything inside them. A refusal for lack of permission offers sudo.
struct PermissionsSheet: View {
    let request: PermissionsRequest
    @Environment(AppModel.self) private var model
    @State private var form: PermissionsForm

    private static let whos: [(Permissions.Who, String)] = [(.owner, String(localized: "Owner")), (.group, String(localized: "Group")), (.others, String(localized: "Others"))]
    private static let bits: [(Permissions.Bit, String)] = [(.read, String(localized: "Read")), (.write, String(localized: "Write")), (.execute, String(localized: "Execute"))]

    init(request: PermissionsRequest) {
        self.request = request
        _form = State(initialValue: PermissionsForm(session: request.session, items: request.items))
    }

    /// What the octal field says for a single item with mode `original`, or nil if it is not
    /// 3–4 octal digits. Three digits keep the original setuid/setgid/sticky bits.
    static func parse(_ text: String, keepingSpecialBitsOf original: Permissions) -> Permissions? {
        let digits = text.trimmingCharacters(in: .whitespaces)
        guard let typed = Permissions(octal: digits) else { return nil }
        // Three digits say nothing about setuid/setgid/sticky: keep the original ones.
        return digits.count == 3 ? Permissions(mode: (original.mode & 0o7000) | typed.mode) : typed
    }

    /// "3 items (2 files, 1 folder)"; "2 files" or "1 folder" when there is one kind only.
    static func summary(files: Int, folders: Int) -> String {
        let filesText = String(localized: "\(files) files")
        let foldersText = String(localized: "\(folders) folders")
        if folders == 0 { return filesText }
        if files == 0 { return foldersText }
        let itemsText = String(localized: "\(files + folders) items")
        return String(localized: "\(itemsText) (\(filesText), \(foldersText))")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if case .finished(let failures) = form.phase {
                result(failures)
            } else {
                editor
            }
            footer
        }
        .padding(20)
        .frame(width: 440)
        .alert(
            String(localized: "Not permitted for \(form.user). Run with sudo?"),
            isPresented: Binding(get: { form.phase == .confirmingSudo }, set: { _ in })
        ) {
            Button("Cancel", role: .cancel) { form.declineSudo() }
            Button("Run with sudo") { form.runWithSudo(password: nil) }
        } message: {
            Text("The whole change is made again with sudo. If sudo asks for a password, it is kept only until this tab disconnects.")
        }
        .sheet(item: Binding(
            get: { form.passwordPrompt },
            set: { if $0 == nil, form.passwordPrompt != nil { form.answerPassword(nil) } })
        ) { prompt in
            SudoPasswordSheet(user: form.user, host: form.session.server.host, retry: prompt.retry) { password in
                form.answerPassword(password)
            }
        }
        .onChange(of: form.isFinished) {
            if form.isFinished { close() }
        }
        .onDisappear { form.cancelRunning() }
    }

    // MARK: Parts

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Permissions")
                .font(.headline)
            if form.items.count == 1 {
                Text(FileBrowserController.displayName(form.items[0].name))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(form.items[0].path)
            } else {
                Text(Self.summary(files: form.fileCount, folders: form.folderCount))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 14) {
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
                GridRow {
                    Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                    ForEach(Self.bits, id: \.1) { _, title in
                        Text(title).foregroundStyle(.secondary)
                    }
                }
                ForEach(Self.whos, id: \.1) { who, title in
                    GridRow {
                        Text(title)
                        ForEach(Self.bits, id: \.1) { bit, bitTitle in
                            TriStateCheckbox(state: form.edit.state(who, bit), label: "\(title), \(bitTitle)") { on in
                                form.setBit(who, bit, on: on)
                            }
                            .fixedSize()
                            .gridColumnAlignment(.center)
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text("Octal:")
                    TextField("0755", text: Binding(get: { form.octalText }, set: { form.typeOctal($0) }))
                        .textFieldStyle(.roundedBorder)
                        .font(.body.monospaced())
                        .frame(width: 64)
                        .onSubmit(form.apply)
                    if let preview = form.preview {
                        Text(preview.symbolic)
                            .font(.body.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
                if form.octalIsInvalid {
                    note("Enter 3 or 4 octal digits (0–7).", error: true)
                } else if form.keepsSpecialBits {
                    note("Special bits (setuid, setgid, sticky) are preserved.")
                }
            }

            if form.ownerApplies {
                if form.session.canChangeOwner {
                    ownerFields
                } else {
                    note("This account cannot run commands on the server, so the owner and group cannot be changed.")
                }
            }

            if form.folderCount > 0 {
                recursion
            }

            if form.skipsLinks {
                note("Symbolic links in the selection are left unchanged.")
            }

            if let message = form.message {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .disabled(form.phase != .editing)
    }

    private var ownerFields: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Owner:")
                nameField(\.owner, label: String(localized: "Owner"))
                Text("Group:")
                    .padding(.leading, 8)
                nameField(\.group, label: String(localized: "Group"))
            }
            if form.owner.isInvalid || form.group.isInvalid {
                note("Enter a user or group name: letters, digits, _ . -", error: true)
            } else if form.recursive, form.folderCount > 0, form.keepsPrefilledName {
                note("Type the owner or group to apply it inside folders.")
            }
        }
    }

    private func nameField(_ field: ReferenceWritableKeyPath<PermissionsForm, PermissionsForm.NameField>,
                           label: String) -> some View {
        let value = form[keyPath: field]
        let prompt = value.mixed ? String(localized: "Mixed") : String(localized: "Unchanged")
        return TextField(label, text: Binding(get: { form[keyPath: field].text }, set: { form[keyPath: field].type($0) }),
                         prompt: Text(prompt))
            .textFieldStyle(.roundedBorder)
            .labelsHidden()
            .frame(width: 120)
            .onSubmit(form.apply)
    }

    private var recursion: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Apply to everything inside folders", isOn: Binding(get: { form.recursive }, set: { form.recursive = $0 }))
                .toggleStyle(.checkbox)
            if form.recursive {
                HStack(spacing: 8) {
                    let files = String(localized: "Files:"), folders = String(localized: "Folders:")
                    Text(files)
                    innerField(\.innerFileText, label: files)
                    Text(folders)
                        .padding(.leading, 8)
                    innerField(\.innerFolderText, label: folders)
                }
                .padding(.leading, 20)
                Group {
                    if form.innerIsInvalid {
                        note("Enter 3 or 4 octal digits (0–7).", error: true)
                    } else {
                        note("Empty fields leave what is inside unchanged. Symbolic links are skipped.")
                    }
                }
                .padding(.leading, 20)
            }
        }
    }

    private func innerField(_ field: ReferenceWritableKeyPath<PermissionsForm, String>, label: String) -> some View {
        TextField(label, text: Binding(get: { form[keyPath: field] }, set: { form[keyPath: field] = $0 }),
                  prompt: Text("Unchanged"))
            .textFieldStyle(.roundedBorder)
            .font(.body.monospaced())
            .labelsHidden()
            .frame(width: 90)
            .onSubmit(form.apply)
    }

    private func result(_ failures: [AttributeFailure]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Some items were not changed:")
            List(failures.indices, id: \.self) { index in
                VStack(alignment: .leading, spacing: 2) {
                    Text(failures[index].path)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(failures[index].path)
                    Text(failures[index].reason.userMessage)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .textSelection(.enabled)
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
            .frame(height: 180)
            if form.changedOthers(besides: failures) {
                Text("The other items were changed.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            switch form.phase {
            case .applying:
                ProgressView().controlSize(.small)
                Text(form.done > 0 ? String(localized: "Items done: \(form.done)") : String(localized: "Applying…"))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            case .applyingWithSudo:
                ProgressView().controlSize(.small)
                Text("Running with sudo…")
                    .foregroundStyle(.secondary)
            default:
                EmptyView()
            }
            Spacer()
            if case .finished = form.phase {
                Button("Done") { close() }
                    .keyboardShortcut(.defaultAction)
            } else {
                Button("Cancel") {
                    if form.isRunning { form.cancelRunning() } else { close() }
                }
                .keyboardShortcut(.cancelAction)
                Button("Apply", action: form.apply)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!form.canApply)
            }
        }
    }

    private func note(_ text: LocalizedStringKey, error: Bool = false) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(error ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func close() {
        if case .permissions(let shown)? = model.sheet, shown.id == request.id { model.sheet = nil }
    }
}

/// The state of the permissions window and the apply flow: a plain run as the signed-in user,
/// then (on a refusal for lack of permission) the sudo question, the password sheet and the run
/// with sudo.
@MainActor @Observable
final class PermissionsForm {
    enum Phase: Equatable {
        case editing
        /// The plain run (`Session.changeAttributes`) is going on.
        case applying
        /// The server refused for lack of permission: "Run with sudo?" is shown.
        case confirmingSudo
        /// The sudo password sheet is shown.
        case askingPassword
        case applyingWithSudo
        /// Done, except for these items.
        case finished([AttributeFailure])
    }

    struct PasswordPrompt: Identifiable {
        let id = UUID()
        /// The password just given was wrong.
        let retry: Bool
    }

    /// Owner or group: prefilled when all items agree. Only a field the user edited changes
    /// anything; an unchanged value is sent again only for a recursive change (for the items
    /// inside), so a plain chown never clears setuid/setgid for nothing.
    struct NameField {
        let initial: String
        /// The items disagree (the field starts empty, with "Mixed").
        let mixed: Bool
        private(set) var text: String
        private(set) var edited = false

        init(_ values: [String?]) {
            let distinct = Set(values)
            initial = distinct.count == 1 ? (distinct.first ?? nil) ?? "" : ""
            mixed = distinct.count > 1
            text = initial
        }

        var trimmed: String { text.trimmingCharacters(in: .whitespaces) }
        var isInvalid: Bool { edited && !trimmed.isEmpty && !OwnerName.isValid(trimmed) }

        mutating func type(_ value: String) {
            guard value != text else { return }
            text = value
            edited = true
        }

        func value(recursive: Bool) -> String? {
            guard edited, !trimmed.isEmpty, trimmed != initial || recursive else { return nil }
            return trimmed
        }
    }

    let session: Session
    /// The selected items without symbolic links (they are never changed).
    let items: [RemoteItem]
    let skipsLinks: Bool
    let fileCount: Int
    let folderCount: Int
    private(set) var edit: PermissionsEdit
    private(set) var octalText: String
    var owner: NameField
    var group: NameField
    var recursive = false
    var innerFileText = ""
    var innerFolderText = ""

    private(set) var phase: Phase = .editing
    /// Items done so far by the plain run.
    private(set) var done = 0
    /// Why the last attempt did not finish (shown in red).
    private(set) var message: String?
    private(set) var passwordPrompt: PasswordPrompt?
    /// Everything was done: the window closes.
    private(set) var isFinished = false
    @ObservationIgnored private var running: Task<Void, Never>?
    /// The change being applied, kept for the run with sudo.
    @ObservationIgnored private var pending: AttributeChange?

    init(session: Session, items: [RemoteItem]) {
        self.session = session
        let targets = items.filter { !$0.isSymbolicLink }
        self.items = targets
        skipsLinks = targets.count < items.count
        folderCount = targets.count { $0.kind == .directory }
        fileCount = targets.count - folderCount
        let edit = PermissionsEdit(originals: targets.map(\.permissions))
        self.edit = edit
        octalText = edit.commonOctalString ?? ""
        owner = NameField(targets.map(\.owner))
        group = NameField(targets.map(\.group))
    }

    var user: String { session.server.user }
    var isRunning: Bool { phase == .applying || phase == .applyingWithSudo }

    /// A prefilled owner or group is left as it was: it changes nothing, also not inside folders.
    var keepsPrefilledName: Bool {
        (!owner.initial.isEmpty && !owner.edited) || (!group.initial.isEmpty && !group.edited)
    }

    /// Whether some selected item is not among `failures`, so the other items were changed. When
    /// every selected item failed, nothing is claimed (not even for what is inside folders).
    func changedOthers(besides failures: [AttributeFailure]) -> Bool {
        let failed = Set(failures.map { ExactText($0.path) })
        return items.contains { !failed.contains(ExactText($0.path)) }
    }

    /// Owner and group exist on SFTP tabs only (FTP has no way to change them).
    var ownerApplies: Bool { session.server.proto.supportsTerminal }

    private var trimmedOctal: String { octalText.trimmingCharacters(in: .whitespaces) }
    var octalIsInvalid: Bool { !trimmedOctal.isEmpty && Permissions(octal: trimmedOctal) == nil }

    /// The mode the octal field stands for, as rwx.
    var preview: Permissions? {
        if items.count == 1, let original = items[0].permissions {
            return PermissionsSheet.parse(trimmedOctal, keepingSpecialBitsOf: original)
        }
        return Permissions(octal: trimmedOctal)
    }

    /// Some item has setuid/setgid/sticky and nothing typed replaces them.
    var keepsSpecialBits: Bool {
        guard edit.octalText?.count != 4 else { return false }
        return items.contains { ($0.permissions?.mode ?? 0) & 0o7000 != 0 }
    }

    private func innerMode(_ text: String) -> Permissions? {
        Permissions(octal: text.trimmingCharacters(in: .whitespaces))
    }

    private func innerTextIsInvalid(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return !trimmed.isEmpty && Permissions(octal: trimmed) == nil
    }

    var innerIsInvalid: Bool {
        recursive && (innerTextIsInvalid(innerFileText) || innerTextIsInvalid(innerFolderText))
    }

    var canApply: Bool {
        phase == .editing && !items.isEmpty && !octalIsInvalid && !innerIsInvalid
            && !(ownerApplies && session.canChangeOwner && (owner.isInvalid || group.isInvalid))
    }

    // MARK: Editing

    func setBit(_ who: Permissions.Who, _ bit: Permissions.Bit, on: Bool) {
        if var typed = edit.octal, let text = edit.octalText {
            // A typed octal value stays the whole mode: the click changes that value.
            typed[who, bit] = on
            let digits = text.count == 3 ? Self.threeDigits(typed) : typed.octalString
            edit.setOctalText(digits)
            octalText = digits
        } else {
            edit.set(who, bit, on: on)
            octalText = commonResultOctal ?? ""
        }
    }

    func typeOctal(_ text: String) {
        octalText = text
        edit.setOctalText(text.trimmingCharacters(in: .whitespaces))
    }

    /// The mode every item would get, as four digits; nil when they would differ or a mode is
    /// unknown.
    private var commonResultOctal: String? {
        guard !items.isEmpty, items.allSatisfy({ $0.permissions != nil }) else { return nil }
        let results = Set(items.map { edit.applied(to: $0.permissions ?? Permissions(mode: 0)).octalString })
        return results.count == 1 ? results.first : nil
    }

    private static func threeDigits(_ permissions: Permissions) -> String {
        let text = String(permissions.mode & 0o777, radix: 8)
        return String(repeating: "0", count: max(0, 3 - text.count)) + text
    }

    // MARK: Applying

    private func makeChange() -> AttributeChange {
        let recursive = recursive && folderCount > 0
        let owns = ownerApplies && session.canChangeOwner
        return AttributeChange(
            permissions: edit.isChanged ? edit : nil,
            owner: owns ? owner.value(recursive: recursive) : nil,
            group: owns ? group.value(recursive: recursive) : nil,
            recursive: recursive,
            innerFileMode: recursive ? innerMode(innerFileText) : nil,
            innerFolderMode: recursive ? innerMode(innerFolderText) : nil)
    }

    /// The plain run, as the signed-in user.
    func apply() {
        guard canApply else { return }
        let change = makeChange()
        pending = change
        message = nil
        done = 0
        phase = .applying
        let session = session, items = items
        let progress: @Sendable (Int) -> Void = { count in
            Task { @MainActor in self.noteProgress(count) }
        }
        running = Task {
            do throws(RemoteError) {
                switch try await session.changeAttributes(items, change, progress: progress) {
                case .done: isFinished = true
                case .needsSudo: phase = .confirmingSudo
                case .partial(let failures): phase = .finished(failures)
                }
            } catch {
                stop(error)
            }
            running = nil
        }
    }

    private func noteProgress(_ count: Int) {
        guard phase == .applying else { return }
        done = max(done, count)
    }

    /// "Cancel" in the sudo question.
    func declineSudo() {
        guard phase == .confirmingSudo else { return }
        stop(message: Self.refusedMessage(user))
    }

    /// "Run with sudo": first without a password (sudo may not need one, or the session
    /// remembers it), then with the one typed in the password sheet.
    func runWithSudo(password: String?) {
        guard let change = pending, phase == .confirmingSudo || phase == .askingPassword else { return }
        message = nil
        phase = .applyingWithSudo
        let session = session, items = items
        running = Task {
            do throws(RemoteError) {
                switch try await session.changeAttributesWithSudo(items, change, password: password) {
                case .done: isFinished = true
                case .partial(let failures): phase = .finished(failures)
                case .passwordRequired: askPassword(retry: false)
                case .wrongPassword: askPassword(retry: true)
                case .notPermitted: stop(message: String(localized: "\(user) may not use sudo on this server."))
                case .noShell:
                    stop(message: String(localized: "This account cannot run commands on the server, so sudo cannot be used."))
                case .needsTerminal:
                    stop(message: String(localized: "sudo on this server requires a terminal (requiretty). Make the change in the terminal instead."))
                case .failed(let detail): stop(message: String(localized: "The change with sudo failed: \(detail)"))
                }
            } catch {
                stop(error)
            }
            running = nil
        }
    }

    private func askPassword(retry: Bool) {
        phase = .askingPassword
        passwordPrompt = PasswordPrompt(retry: retry)
    }

    /// The password sheet closed: with a password, the run with sudo goes on; nil is "Cancel".
    func answerPassword(_ password: String?) {
        guard passwordPrompt != nil else { return }
        passwordPrompt = nil
        if let password, !password.isEmpty {
            runWithSudo(password: password)
        } else {
            stop(message: Self.refusedMessage(user))
        }
    }

    /// "Cancel" while applying (also when the window goes away). What is done stays done; a
    /// command already sent may still finish on the server.
    func cancelRunning() {
        running?.cancel()
    }

    private func stop(_ error: RemoteError) {
        stop(message: error == .cancelled
            ? String(localized: "Cancelled. Items already changed stay changed, and a command already sent to the server may still finish there.")
            : error.userMessage)
    }

    private func stop(message: String) {
        phase = .editing
        self.message = message
    }

    private static func refusedMessage(_ user: String) -> String {
        String(localized: "Not changed with sudo. The server refused the change for \(user); items changed before the refusal stay changed.")
    }
}

/// A checkbox that can show the mixed state ("—"). A click makes a mixed or off box on, and
/// an on box off.
private struct TriStateCheckbox: NSViewRepresentable {
    let state: BitState
    let label: String
    let action: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(checkboxWithTitle: "", target: context.coordinator, action: #selector(Coordinator.clicked(_:)))
        button.allowsMixedState = true
        button.imagePosition = .imageOnly
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.parent = self
        button.state = state.controlState
        button.isEnabled = context.environment.isEnabled
        button.setAccessibilityLabel(label)
    }

    @MainActor final class Coordinator: NSObject {
        var parent: TriStateCheckbox

        init(_ parent: TriStateCheckbox) { self.parent = parent }

        @objc func clicked(_ button: NSButton) {
            // NSButton cycles on → off → mixed by itself; the next state is decided here.
            let on = parent.state != .on
            button.state = on ? .on : .off
            parent.action(on)
        }
    }
}

private extension BitState {
    var controlState: NSControl.StateValue {
        switch self {
        case .on: .on
        case .off: .off
        case .mixed: .mixed
        }
    }
}
