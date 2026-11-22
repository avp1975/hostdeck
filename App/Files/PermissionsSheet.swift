import HostdeckCore
import SwiftUI

/// "Permissions…" (⌘I): rwx checkboxes for owner, group and others plus the octal value,
/// kept in sync both ways. setuid/setgid/sticky bits of the original mode are kept unless
/// four digits are typed.
struct PermissionsSheet: View {
    let request: PermissionsRequest
    @Environment(AppModel.self) private var model
    /// The last valid mode (the checkboxes show it).
    @State private var mode: UInt16
    @State private var octal: String
    @State private var applying = false
    @State private var error: String?

    private static let whos: [(Permissions.Who, String)] = [(.owner, String(localized: "Owner")), (.group, String(localized: "Group")), (.others, String(localized: "Others"))]
    private static let bits: [(Permissions.Bit, String)] = [(.read, String(localized: "Read")), (.write, String(localized: "Write")), (.execute, String(localized: "Execute"))]

    init(request: PermissionsRequest) {
        self.request = request
        let original = request.item.permissions ?? Permissions(mode: 0)
        _mode = State(initialValue: original.mode)
        _octal = State(initialValue: original.octalString)
    }

    private var original: Permissions { request.item.permissions ?? Permissions(mode: 0) }

    /// What the octal field says, or nil if it is not 3–4 octal digits.
    private var parsed: Permissions? { Self.parse(octal, keepingSpecialBitsOf: original) }

    static func parse(_ text: String, keepingSpecialBitsOf original: Permissions) -> Permissions? {
        let digits = text.trimmingCharacters(in: .whitespaces)
        guard let typed = Permissions(octal: digits) else { return nil }
        // Three digits say nothing about setuid/setgid/sticky: keep the original ones.
        return digits.count == 3 ? Permissions(mode: (original.mode & 0o7000) | typed.mode) : typed
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Permissions")
                    .font(.headline)
                Text(FileBrowserController.displayName(request.item.name))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(request.item.path)
            }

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
                            Toggle(bitTitle, isOn: binding(who, bit))
                                .toggleStyle(.checkbox)
                                .labelsHidden()
                                .gridColumnAlignment(.center)
                        }
                    }
                }
            }
            .disabled(applying)

            HStack(spacing: 8) {
                Text("Octal:")
                TextField("0755", text: $octal)
                    .textFieldStyle(.roundedBorder)
                    .font(.body.monospaced())
                    .frame(width: 64)
                    .disabled(applying)
                    .onSubmit(apply)
                Text((parsed ?? Permissions(mode: mode)).symbolic)
                    .font(.body.monospaced())
                    .foregroundStyle(.secondary)
            }
            if parsed == nil {
                Text("Enter 3 or 4 octal digits (0–7).")
                    .font(.callout)
                    .foregroundStyle(.red)
            } else if original.mode & 0o7000 != 0 {
                Text("Special bits (setuid, setgid, sticky) are preserved.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if let error {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            HStack {
                if applying { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { close() }
                    .keyboardShortcut(.cancelAction)
                Button("Apply", action: apply)
                    .keyboardShortcut(.defaultAction)
                    .disabled(parsed == nil || applying)
            }
        }
        .padding(20)
        .frame(width: 380)
        .onChange(of: octal) {
            if let parsed { mode = parsed.mode }
        }
    }

    private func binding(_ who: Permissions.Who, _ bit: Permissions.Bit) -> Binding<Bool> {
        Binding(
            get: { Permissions(mode: mode)[who, bit] },
            set: { on in
                var permissions = Permissions(mode: mode)
                permissions[who, bit] = on
                mode = permissions.mode
                octal = permissions.octalString
            })
    }

    private func apply() {
        guard let permissions = parsed, !applying else { return }
        let session = request.session
        guard session.path == request.folder else {
            error = String(localized: "The shown folder changed — open Permissions… again.")
            return
        }
        applying = true
        error = nil
        Task {
            do throws(RemoteError) {
                try await session.chmod(request.item, permissions)
                close()
            } catch .cancelled {
                applying = false
            } catch {
                applying = false
                self.error = error.userMessage
            }
        }
    }

    private func close() {
        if case .permissions(let shown)? = model.sheet, shown.id == request.id { model.sheet = nil }
    }
}
