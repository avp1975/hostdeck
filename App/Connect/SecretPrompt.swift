import Foundation
import HostdeckCore
import SwiftUI

/// Asks for a password or a key passphrase. The value is handed to the session manager,
/// which saves it to Keychain (only if "Save" is on) after a successful login.
/// A quick-connect server is not saved anywhere, so it gets no "Save" checkbox.
struct SecretPrompt: View {
    let request: SecretRequest
    let canRemember: Bool
    let queued: Int
    let onAnswer: (SessionManager.SecretAnswer?) -> Void

    @State private var value = ""
    @State private var remember = true
    @FocusState private var fieldFocused: Bool

    init(
        request: SecretRequest, canRemember: Bool, queued: Int,
        onAnswer: @escaping (SessionManager.SecretAnswer?) -> Void
    ) {
        self.request = request
        self.canRemember = canRemember
        self.queued = queued
        self.onAnswer = onAnswer
    }

    private var server: Server { request.server }

    private var title: String {
        switch request {
        case .password(let server, _):
            String(localized: "Password for \(server.user)@\(server.host)")
        case .passphrase(_, let keyPath, _):
            String(localized: "Passphrase for key \((keyPath as NSString).abbreviatingWithTildeInPath)")
        }
    }

    private var retryText: String? {
        switch request {
        case .password(_, let retry): retry ? String(localized: "Wrong password") : nil
        case .passphrase(_, _, let retry): retry ? String(localized: "Wrong passphrase") : nil
        }
    }

    private var fieldLabel: String {
        if case .password = request { String(localized: "Password") } else { String(localized: "Passphrase") }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: "key.fill")
                .font(.system(size: 30))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 10) {
                Text(title)
                    .font(.headline)
                Text("“\(server.displayName)” — \(server.identity)")
                    .foregroundStyle(.secondary)
                if let retryText {
                    Text(retryText)
                        .foregroundStyle(.red)
                }
                SecureField(fieldLabel, text: $value)
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .focused($fieldFocused)
                if canRemember {
                    Toggle("Save in Keychain", isOn: $remember)
                }
                if queued > 0 {
                    Text("More requests in the queue: \(queued)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Spacer()
                    Button("Cancel") { onAnswer(nil) }
                        .keyboardShortcut(.cancelAction)
                    Button("Connect") { onAnswer((value, canRemember && remember)) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(value.isEmpty)
                }
                .padding(.top, 6)
            }
        }
        .padding(20)
        .frame(width: 440)
        // Not in `onAppear`: when this prompt takes over the sheet of the one before it, the old
        // field still holds the focus then and takes it away again as it goes.
        .task { fieldFocused = true }
    }
}
