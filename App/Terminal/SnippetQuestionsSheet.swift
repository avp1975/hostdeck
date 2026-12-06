import HostdeckCore
import SwiftUI

/// The values of a snippet's `{?Name}` placeholders: one field per name, in the order of first
/// use. Return sends the snippet to the terminal. Values go in as typed (no quoting); one with a
/// line break or another control character is refused when the snippet is filled in.
struct SnippetQuestionsSheet: View {
    let request: SnippetQuestionsRequest
    @Environment(AppModel.self) private var model
    @State private var answers: [String]
    @FocusState private var focused: Int?

    init(request: SnippetQuestionsRequest) {
        self.request = request
        _answers = State(initialValue: Array(repeating: "", count: request.questions.count))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: request.snippet.name.isEmpty ? String(localized: "Untitled Snippet") : request.snippet.name)
                .font(.headline)
            Form {
                ForEach(Array(request.questions.enumerated()), id: \.offset) { index, name in
                    TextField(text: $answers[index]) {
                        Text(verbatim: name)
                    }
                    .focused($focused, equals: index)
                    .onSubmit(send)
                }
            }
            Text("Values are inserted as typed: add quotes where the command needs them.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { close() }
                    .keyboardShortcut(.cancelAction)
                Button(request.snippet.runImmediately ? String(localized: "Run") : String(localized: "Insert"), action: send)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear { focused = 0 }
    }

    private func send() {
        // Return in a field also triggers the default button: only the first one sends.
        guard isShown else { return }
        let values = Dictionary(
            zip(request.questions, answers).map { ($0, $1) }, uniquingKeysWith: { first, _ in first })
        close()
        // After the sheet has gone, so the terminal keeps the focus it is given.
        let model = model, request = request
        DispatchQueue.main.async {
            model.sendSnippet(request.snippet, in: request.session, context: request.context, answers: values)
        }
    }

    private var isShown: Bool {
        if case .snippetQuestions(let shown)? = model.sheet { shown.id == request.id } else { false }
    }

    private func close() {
        if isShown { model.sheet = nil }
    }
}
