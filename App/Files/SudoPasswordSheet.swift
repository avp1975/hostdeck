import HostdeckCore
import SwiftUI

/// Asks for the sudo password of `user@host`, in the style of the login password prompt.
/// The value goes straight to the caller: the session keeps it in memory only, and forgets
/// it when the tab disconnects.
struct SudoPasswordSheet: View {
    let user: String
    let host: String
    /// The previous password was not accepted.
    let retry: Bool
    /// The password, or nil for "Cancel".
    let onAnswer: (String?) -> Void

    @State private var value = ""
    @FocusState private var fieldFocused: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: "key.fill")
                .font(.system(size: 30))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 10) {
                Text("sudo password for \(user)@\(host)")
                    .font(.headline)
                Text("Kept only in memory until this tab disconnects.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if retry {
                    Text("Wrong password")
                        .foregroundStyle(.red)
                }
                SecureField("Password", text: $value)
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .focused($fieldFocused)
                    .onSubmit(submit)
                HStack {
                    Spacer()
                    Button("Cancel") { answer(nil) }
                        .keyboardShortcut(.cancelAction)
                    Button("Run with sudo", action: submit)
                        .keyboardShortcut(.defaultAction)
                        .disabled(value.isEmpty)
                }
                .padding(.top, 6)
            }
        }
        .padding(20)
        .frame(width: 420)
        .interactiveDismissDisabled()
        .onAppear { fieldFocused = true }
    }

    private func submit() {
        guard !value.isEmpty else { return }
        answer(value)
    }

    private func answer(_ password: String?) {
        // Not kept in this view once handed over.
        value = ""
        onAnswer(password)
    }
}
