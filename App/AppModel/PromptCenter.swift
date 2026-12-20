import Foundation
import HostdeckCore
import Observation

/// Queues the password/passphrase questions, those a server asks while signing in, the host-key,
/// certificate and file-conflict ones, and those about files open in other apps (a server change,
/// edits not uploaded yet), and shows them one at a time.
///
/// Every question suspends its caller until the sheet answers it. If the caller's task is
/// cancelled (the tab was closed), the question is withdrawn: its sheet disappears and the
/// caller resumes with "cancel". Each continuation is resumed exactly once. A transfer's
/// conflict question is withdrawn the same way when its job is cancelled (the engine cancels
/// the asking task), e.g. by ✕ in the transfer list or by closing the tab.
@MainActor @Observable
final class PromptCenter {
    enum Kind {
        case secret(SecretRequest, canRemember: Bool)
        /// What `server` itself asks while signing in: a one-time code, a password, a confirmation.
        case question(ServerQuestion, server: Server)
        case hostKey(server: Server, check: HostKeyCheck, key: HostKey)
        /// "Trust the server's certificate?" for an FTPS server's certificate the system does not trust.
        case certificate(server: Server, check: CertificateCheck, certificate: ServerCertificate)
        /// "A file named “name” already exists…" from a transfer of `server`'s tab.
        case conflict(ConflictQuestion, server: Server)
        /// "The file on the server changed after it was opened." for a file open in another app.
        case serverChanged(ServerChangeQuestion, server: Server)
        /// "Changes to “name” have not been uploaded yet" before its tab closes (or quitting).
        /// `connected: false`: the tab has no connection, so "Upload and Close" is off.
        case unuploadedEdits(name: String, server: Server, connected: Bool)
    }

    /// The answer to `.unuploadedEdits`.
    enum UnuploadedEditsChoice {
        case upload, discard, cancel
    }

    enum Answer {
        case secret(value: String, remember: Bool)
        /// One per prompt of the question, in their order.
        case answers([String])
        case trust
        case conflict(ConflictDecision, applyToAll: Bool)
        case overwrite
        case uploadEdits
        case discardEdits
        case cancel
    }

    struct Prompt: Identifiable {
        let id: UUID
        let kind: Kind
    }

    /// The question on screen; nil when none.
    private(set) var current: Prompt?
    /// Questions waiting behind `current`.
    private(set) var waiting: [Prompt] = []

    @ObservationIgnored private var continuations: [UUID: CheckedContinuation<Answer, Never>] = [:]

    /// `canRemember: false` hides "Save in Keychain" (the answer's `remember` is false).
    func askSecret(_ request: SecretRequest, canRemember: Bool) async -> SessionManager.SecretAnswer? {
        switch await present(.secret(request, canRemember: canRemember)) {
        case .secret(let value, let remember): (value, remember)
        default: nil
        }
    }

    /// nil = "Cancel" (or the question was withdrawn: the tab closed or the server gave up).
    func askQuestion(_ question: ServerQuestion, server: Server) async -> [String]? {
        if case .answers(let answers) = await present(.question(question, server: server)) { return answers }
        return nil
    }

    func decideHostKey(for server: Server, check: HostKeyCheck, key: HostKey) async -> Bool {
        if case .trust = await present(.hostKey(server: server, check: check, key: key)) { return true }
        return false
    }

    /// true = "Trust"; false = "Cancel" (or the question was withdrawn).
    func decideCertificate(for server: Server, check: CertificateCheck, certificate: ServerCertificate) async -> Bool {
        if case .trust = await present(.certificate(server: server, check: check, certificate: certificate)) {
            return true
        }
        return false
    }

    /// nil = "Cancel Transfer" (or the question was withdrawn): the engine cancels the job.
    func askConflict(_ question: ConflictQuestion, server: Server) async -> ConflictAnswer? {
        if case .conflict(let decision, let applyToAll) = await present(.conflict(question, server: server)) {
            return (decision, applyToAll)
        }
        return nil
    }

    /// true = "Overwrite"; false = "Cancel" (or the question was withdrawn).
    func askOverwrite(_ question: ServerChangeQuestion, server: Server) async -> Bool {
        if case .overwrite = await present(.serverChanged(question, server: server)) { return true }
        return false
    }

    /// "Upload and Close" / "Close Without Uploading" / "Cancel" (also when withdrawn).
    func askUnuploadedEdits(name: String, server: Server, connected: Bool) async -> UnuploadedEditsChoice {
        switch await present(.unuploadedEdits(name: name, server: server, connected: connected)) {
        case .uploadEdits: .upload
        case .discardEdits: .discard
        default: .cancel
        }
    }

    /// Called by the sheet. Unknown or already answered ids are ignored.
    func answer(_ id: UUID, _ answer: Answer) {
        guard let continuation = continuations.removeValue(forKey: id) else { return }
        waiting.removeAll { $0.id == id }
        if current?.id == id { current = nil }
        continuation.resume(returning: answer)
        advance()
    }

    private func present(_ kind: Kind) async -> Answer {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: .cancel)
                    return
                }
                continuations[id] = continuation
                waiting.append(Prompt(id: id, kind: kind))
                advance()
            }
        } onCancel: {
            // Runs after the continuation is registered: both hop through the main actor in order.
            Task { @MainActor [weak self] in self?.answer(id, .cancel) }
        }
    }

    private func advance() {
        guard current == nil, !waiting.isEmpty else { return }
        current = waiting.removeFirst()
    }
}

extension PromptCenter.Prompt {
    var server: Server {
        switch kind {
        case .secret(let request, _): request.server
        case .question(_, let server): server
        case .hostKey(let server, _, _): server
        case .certificate(let server, _, _): server
        case .conflict(_, let server): server
        case .serverChanged(_, let server): server
        case .unuploadedEdits(_, let server, _): server
        }
    }
}

extension SecretRequest {
    var server: Server {
        switch self {
        case .password(let server, _), .passphrase(let server, _, _): server
        }
    }
}
