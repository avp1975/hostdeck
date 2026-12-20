import AppKit
import HostdeckCore
import SwiftUI

/// The questions a server asks while signing in: a one-time code, a password, a choice of how to
/// confirm. Only the title, the server line and the notes are Hostdeck's own words; the message and
/// the prompts are the server's, so they are plain text (no links, no markup) inside this frame.
/// The answers live in this view only and go with it; `MainView` gives each prompt a new one, so
/// the fields of the next question start empty.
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
        // Before that, as the window opens: otherwise a message that scrolls, the first thing Tab
        // reaches, would have the keyboard until then, and the first keys typed would be lost.
        .defaultFocus($focused, 0)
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

    /// Everything the server sent, at most as tall as keeps the window about 540 pt high.
    @ViewBuilder
    private var serverPart: some View {
        if question.prompts.count == 1 {
            onePrompt
        } else {
            severalPrompts
        }
    }

    private static let maxServerPartHeight: CGFloat = 360

    /// One prompt: everything above the question itself goes into the box, so it is plain whose
    /// words they are. The box gives way when the window would get too tall, and nothing around it
    /// scrolls: the field is always in sight.
    private var onePrompt: some View {
        let parts = PasswordPrompt.split(question.prompts[0].text)
        let message = [question.message, parts.above].filter { !$0.isEmpty }.joined(separator: "\n\n")
        return VStack(alignment: .leading, spacing: 14) {
            if !message.isEmpty {
                messageBox {
                    ServerTextView(text: message, label: Self.messageTitle)
                        .frame(maxHeight: 220)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                ServerTextView(text: parts.question, label: Self.messageTitle, isFieldLabel: true)
                    .frame(maxHeight: 160)
                    .fixedSize(horizontal: false, vertical: true)
                field(0)
            }
        }
        .frame(maxHeight: Self.maxServerPartHeight)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// Several prompts: each has its whole text above its field. When they do not fit, the message
    /// and the prompts scroll together, and the box then does not scroll: never one in the other.
    private var severalPrompts: some View {
        ViewThatFits(in: .vertical) {
            promptList {
                ServerTextView(text: question.message, label: Self.messageTitle)
                    .frame(maxHeight: 120)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    promptList { ServerText(text: question.message) }
                }
                .contentMargins(Self.focusRing, for: .scrollContent)
                // Tab does not scroll by itself, nor does typing. This also brings the first field
                // into sight when the window opens.
                .onChange(of: focused) {
                    if let focused { proxy.scrollTo(focused) }
                }
                .onChange(of: answers) {
                    if let focused { proxy.scrollTo(focused) }
                }
            }
            .overlay(alignment: .top) { Divider() }
            .overlay(alignment: .bottom) { Divider() }
            .padding(-Self.focusRing)
            .scrollIndicatorsFlash(onAppear: true)
        }
        .frame(maxHeight: Self.maxServerPartHeight)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// Room for the fields' focus ring, which a scroll view would cut off at its edges.
    private static let focusRing: CGFloat = 4

    private func promptList(@ViewBuilder message: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if !question.message.isEmpty { messageBox(content: message) }
            ForEach(question.prompts.indices, id: \.self) { index in
                VStack(alignment: .leading, spacing: 6) {
                    promptText(question.prompts[index].text)
                    field(index)
                        .id(index)
                }
            }
        }
    }

    private static let messageTitle = String(localized: "Message from the server")

    private func messageBox(@ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(Self.messageTitle)
                .foregroundStyle(.secondary)
            GroupBox {
                content()
                    .padding(4)
            }
        }
    }

    /// VoiceOver reads the lines above the question here and the question itself as the field's
    /// label, so nothing is read twice.
    private func promptText(_ text: String) -> some View {
        let above = PasswordPrompt.split(text).above
        return ServerText(text: text)
            .accessibilityRepresentation {
                if !above.isEmpty { Text(verbatim: above) }
            }
    }

    private func field(_ index: Int) -> some View {
        let prompt = question.prompts[index]
        let label = PasswordPrompt.split(prompt.text).question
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
