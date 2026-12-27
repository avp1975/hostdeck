import SwiftUI

/// What the window's single sheet shows.
enum MainSheet: Identifiable {
    case local(LocalSheet)
    case prompt(PromptCenter.Prompt)

    var id: UUID {
        switch self {
        case .local(let sheet): sheet.id
        case .prompt(let prompt): prompt.id
        }
    }
}

struct MainSheetContent: View {
    let sheet: MainSheet
    @Environment(AppModel.self) private var model

    var body: some View {
        switch sheet {
        case .local(.editor(let request)):
            ServerEditorSheet(request: request)
        case .local(.folderName(let request)):
            FolderNameSheet(request: request)
        case .local(.permissions(let request)):
            PermissionsSheet(request: request)
        case .local(.batchRename(let request)):
            BatchRenameSheet(form: request.form) {
                if model.sheet?.id == request.id { model.sheet = nil }
            }
        case .local(.sync(let request)):
            SyncSheet(setup: request.setup) {
                if model.sheet?.id == request.id { model.sheet = nil }
            }
        case .local(.goToFolder(let request)):
            GoToFolderSheet(request: request)
        case .local(.snippetQuestions(let request)):
            SnippetQuestionsSheet(request: request)
        case .local(.leftoverEdits):
            LeftoverEditsSheet()
        case .prompt(let prompt):
            promptView(prompt)
        }
    }

    @ViewBuilder
    private func promptView(_ prompt: PromptCenter.Prompt) -> some View {
        let queued = model.prompts.waiting.count
        switch prompt.kind {
        case .secret(let request, let canRemember):
            SecretPrompt(request: request, canRemember: canRemember, queued: queued) { answer in
                model.prompts.answer(prompt.id, answer.map { .secret(value: $0.value, remember: $0.remember) } ?? .cancel)
            }
            .interactiveDismissDisabled()
        case .question(let question, let server):
            VerificationPrompt(question: question, server: server, queued: queued) { answers in
                model.prompts.answer(prompt.id, answers.map { .answers($0) } ?? .cancel)
            }
            .interactiveDismissDisabled()
        case .hostKey(let server, let check, _):
            HostKeyPrompt(server: server, check: check, queued: queued) { trusted in
                model.prompts.answer(prompt.id, trusted ? .trust : .cancel)
            }
            .interactiveDismissDisabled()
        case .certificate(let server, let check, let certificate):
            CertificatePrompt(server: server, check: check, certificate: certificate, queued: queued) { trusted in
                model.prompts.answer(prompt.id, trusted ? .trust : .cancel)
            }
            .interactiveDismissDisabled()
        case .conflict(let question, let server):
            ConflictPrompt(question: question, server: server, queued: queued) { answer in
                model.prompts.answer(prompt.id, answer.map { .conflict($0.decision, applyToAll: $0.applyToAll) } ?? .cancel)
            }
            .interactiveDismissDisabled()
        case .serverChanged(let question, let server):
            ServerChangedPrompt(question: question, server: server, queued: queued) { overwrite in
                model.prompts.answer(prompt.id, overwrite ? .overwrite : .cancel)
            }
            .interactiveDismissDisabled()
        case .unuploadedEdits(let name, let server, let connected):
            UnuploadedEditsPrompt(name: name, server: server, connected: connected, queued: queued) { choice in
                let answer: PromptCenter.Answer = switch choice {
                case .upload: .uploadEdits
                case .discard: .discardEdits
                case .cancel: .cancel
                }
                model.prompts.answer(prompt.id, answer)
            }
            .interactiveDismissDisabled()
        }
    }
}
