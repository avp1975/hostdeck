import AppKit
import HostdeckCore
import SwiftUI

/// The questions a server asks while signing in: a one-time code, a password, a choice of how to
/// confirm. Only the title, the server line and the notes are Hostdeck's own words; the message and
/// the prompts are the server's, so they are plain text (no links, no markup) inside this frame.
/// The answers live in this view only and go with it: whoever shows the next question must give it
/// a new identity (`MainSheetContent` uses the prompt's id), so its fields start empty.
struct VerificationPrompt: View {
    let question: ServerQuestion
    /// The server that asks: the jump server itself when the question comes from one.
    let server: Server
    /// Other questions waiting behind this one.
    let queued: Int
    /// One answer per prompt, in their order; nil = "Cancel".
    let onAnswer: ([String]?) -> Void

    @State private var answers: [String]
    @FocusState private var focused: Int?

    init(
        question: ServerQuestion, server: Server, queued: Int,
        onAnswer: @escaping ([String]?) -> Void
    ) {
        self.question = question
        self.server = server
        self.queued = queued
        self.onAnswer = onAnswer
        _answers = State(initialValue: Array(repeating: "", count: question.prompts.count))
    }

    private var title: String { String(localized: "Verification for \(server.user)@\(server.host)") }

    private var retryText: String? {
        question.isRetry ? String(localized: "The server did not accept the answer. Try again.") : nil
    }

    /// A hidden answer is never empty; a visible one may be (the server may have a default).
    private var canContinue: Bool {
        zip(question.prompts, answers).allSatisfy { $0.isVisible || !$1.isEmpty }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: "lock.shield")
                .font(.system(size: 30))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 10) {
                Text(title)
                    .font(.headline)
                Text("“\(server.displayName)” — \(server.identity)")
                    .foregroundStyle(.secondary)
                if let retryText {
                    Text(retryText)
                        .foregroundStyle(.red)
                }
                serverPart
                Text("The answer is sent to the server and not saved.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if queued > 0 {
                    Text("More requests in the queue: \(queued)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Spacer()
                    Button("Cancel") { onAnswer(nil) }
                        .keyboardShortcut(.cancelAction)
                    Button("Continue") { onAnswer(answers) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canContinue)
                }
                .padding(.top, 6)
            }
        }
        .padding(20)
        .frame(width: 440)
        // Not in `onAppear`: when the next question takes over the sheet of the one before it, the
        // old field still holds the focus then and takes it away again as it goes.
        .task { focused = 0 }
        .onReceive(NotificationCenter.default.publisher(for: NSControl.textDidBeginEditingNotification)) {
            Self.sendAsTyped($0)
        }
    }

    /// Turns off what `autocorrectionDisabled` leaves on in a visible field: completion and the
    /// person's text replacements, which would change an answer behind their back.
    private static func sendAsTyped(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, !(field is NSSecureTextField),
              field.contentType == .oneTimeCode || field.contentType == .password,
              let editor = notification.userInfo?["NSFieldEditor"] as? NSTextView else { return }
        field.isAutomaticTextCompletionEnabled = false
        editor.isAutomaticTextCompletionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
    }

    /// Everything the server sent, at most as tall as keeps the window about 420 pt high. A long
    /// message scrolls in its box, so the fields stay in sight. When that is still too tall, the
    /// message and the prompts scroll together and the box does not: never one inside the other.
    private var serverPart: some View {
        ViewThatFits(in: .vertical) {
            serverText(messageScrolls: true)
            ScrollViewReader { proxy in
                ScrollView {
                    serverText(messageScrolls: false)
                }
                .contentMargins(Self.focusRing, for: .scrollContent)
                // Tab does not scroll by itself. At the bottom, so the prompt above is in sight too.
                .onChange(of: focused) { previous, index in
                    // The window opens at the top: what the server says comes first.
                    if previous != nil, let index { proxy.scrollTo(index, anchor: .bottom) }
                }
                // Nobody types into a field out of sight, as the first one is below a long message.
                .onChange(of: answers) {
                    if let focused { proxy.scrollTo(focused, anchor: .bottom) }
                }
            }
            .overlay(alignment: .top) { Divider() }
            .overlay(alignment: .bottom) { Divider() }
            .padding(-Self.focusRing)
            .scrollIndicatorsFlash(onAppear: true)
        }
        .frame(maxHeight: 240)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// Room for the fields' focus ring, which a scroll view would cut off at its edges.
    private static let focusRing: CGFloat = 4

    private func serverText(messageScrolls: Bool) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if !question.message.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Message from the server")
                        .foregroundStyle(.secondary)
                    GroupBox {
                        if messageScrolls {
                            ViewThatFits(in: .vertical) {
                                message
                                ScrollView { message }
                                    .scrollIndicatorsFlash(onAppear: true)
                            }
                            .frame(maxHeight: 120)
                            .fixedSize(horizontal: false, vertical: true)
                        } else {
                            message
                        }
                    }
                }
            }
            ForEach(question.prompts.indices, id: \.self) { index in
                VStack(alignment: .leading, spacing: 6) {
                    promptText(question.prompts[index].text)
                    field(index)
                        .id(index)
                }
            }
        }
    }

    private var message: some View {
        Text(verbatim: question.message)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
    }

    /// Servers put their notices above the question in the same text. VoiceOver reads those lines
    /// here and the question itself as the field's label, so nothing is read twice.
    @ViewBuilder
    private func promptText(_ text: String) -> some View {
        let above = PasswordPrompt.textAboveQuestion(text)
        if !text.isEmpty {
            Text(verbatim: text)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityRepresentation {
                    if !above.isEmpty { Text(verbatim: above) }
                }
        }
    }

    private func field(_ index: Int) -> some View {
        let prompt = question.prompts[index]
        let lines = prompt.text.split(whereSeparator: \.isNewline)
        let label = lines.last { !$0.allSatisfy(\.isWhitespace) }.map(String.init) ?? title
        // The prompt is right above, so the field shows no placeholder.
        return Group {
            if prompt.isVisible {
                TextField(text: $answers[index]) { Text(verbatim: "") }
                    .autocorrectionDisabled()
                    .writingToolsBehavior(.disabled)
            } else {
                SecureField(text: $answers[index]) { Text(verbatim: "") }
            }
        }
        .textFieldStyle(.roundedBorder)
        .labelsHidden()
        .textContentType(PasswordPrompt.matches(prompt.text) ? .password : .oneTimeCode)
        .focused($focused, equals: index)
        .accessibilityLabel(Text(verbatim: label))
        // Read when the window opens, since the first field has the focus then.
        .accessibilityHint(Text(verbatim: index == 0 ? retryText ?? "" : ""))
        .onSubmit { returnPressed(in: index) }
    }

    /// Return in a field also triggers Continue, the default button. While that is off, Return
    /// goes to the next field, and from the last one to the first hidden field left empty.
    private func returnPressed(in index: Int) {
        guard !canContinue else { return }
        focused = index + 1 < answers.count
            ? index + 1
            : answers.indices.first { !question.prompts[$0].isVisible && answers[$0].isEmpty }
    }
}
