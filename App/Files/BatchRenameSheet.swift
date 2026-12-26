import HostdeckCore
import SwiftUI

/// "Rename 5 Items…": how to rename, the names that gives (changing while one types), then the count while it runs and,
/// if some items were not renamed, which and why. Closes by itself when all were.
struct BatchRenameSheet: View {
    let form: BatchRenameForm
    let close: () -> Void
    @FocusState private var focus: Field?

    private enum Field { case find, replacement, addedText, numberedName, start, digits }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let summary = form.summary {
                result(summary)
            } else {
                Text("Rename \(form.count) items")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Group {
                    modePicker
                    fields
                }
                .disabled(form.isRenaming)
                RenameTable(form: form)
                footer
            }
        }
        .padding(20)
        .frame(width: 580)
        .onAppear { focus = firstField }
        .onChange(of: form.currentPlace, initial: true) { form.update() }
        .onChange(of: form.isDone) {
            if form.isDone { close() }
        }
        // A rename that runs is ended with "Stop", so that what it has done is always told.
        .interactiveDismissDisabled(form.isRenaming)
        .onDisappear { form.stop() }
    }

    // MARK: How to rename

    private var modePicker: some View {
        Picker("How to rename", selection: Binding(get: { form.draft.input.mode }, set: { choose($0) })) {
            Text("Replace Text").tag(RenameInput.Mode.replace)
            Text("Add Text").tag(RenameInput.Mode.add)
            Text("Number").tag(RenameInput.Mode.number)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .frame(maxWidth: .infinity)
    }

    /// The cursor goes from a field that disappears into the first one of the new way. When the keyboard is on the
    /// segmented control itself, it stays there, so that the arrow keys go on.
    private func choose(_ mode: RenameInput.Mode) {
        guard mode != form.draft.input.mode else { return }
        let wasTyping = focus != nil
        form.draft.input.mode = mode
        // The new field is not there before the update.
        if wasTyping { DispatchQueue.main.async { focus = firstField } }
    }

    private var firstField: Field {
        switch form.draft.input.mode {
        case .replace: .find
        case .add: .addedText
        case .number: .numberedName
        }
    }

    private var fields: some View {
        HStack(spacing: 16) {
            switch form.draft.input.mode {
            case .replace:
                field(String(localized: "Find"), \.find, .find)
                field(String(localized: "Replace with"), \.replacement, .replacement)
            case .add:
                field(String(localized: "Text"), \.addedText, .addedText)
                Picker("Position", selection: input(\.position)) {
                    Text("Before Name").tag(RenameRule.Position.before)
                    Text("After Name").tag(RenameRule.Position.after)
                }
                .labelsHidden()
                .fixedSize()
            case .number:
                field(String(localized: "Name"), \.numberedName, .numberedName)
                field(String(localized: "Start at"), \.start, .start, width: 80)
                field(String(localized: "Digits"), \.digits, .digits, width: 48)
            }
        }
        .frame(height: 24)
    }

    private func field(_ label: String, _ text: WritableKeyPath<RenameInput, String>, _ field: Field,
                       width: CGFloat? = nil) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .fixedSize()
                .accessibilityHidden(true)
            TextField(label, text: input(text), prompt: Text(verbatim: ""))
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .frame(width: width)
                .focused($focus, equals: field)
                .onSubmit(form.rename)
        }
    }

    private func input<Value>(_ value: WritableKeyPath<RenameInput, Value>) -> Binding<Value> {
        Binding(get: { form.draft.input[keyPath: value] }, set: { form.draft.input[keyPath: value] = $0 })
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if form.isRenaming {
                ProgressView().controlSize(.small)
                Text(form.isStopping
                     ? String(localized: "Stopping…")
                     : String(localized: "Renaming \(form.finished) of \(form.draft.plan.changedCount)…"))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                Button("Stop", action: form.stop)
                    .keyboardShortcut(.cancelAction)
                    .disabled(form.isStopping)
            } else {
                Text(form.draft.status)
                    .font(.callout)
                    .foregroundStyle(form.draft.isBlocked ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Cancel", action: close)
                    .keyboardShortcut(.cancelAction)
                Button("Rename", action: form.rename)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!form.draft.canRename)
            }
        }
    }

    // MARK: Afterwards

    @ViewBuilder
    private func result(_ summary: RenameSummary) -> some View {
        Text(summary.title)
            .font(.headline)
            .accessibilityAddTraits(.isHeader)
            .onAppear {
                let texts = [summary.title, summary.ending, summary.failuresTitle].filter { !$0.isEmpty }
                AccessibilityNotification.Announcement(texts.joined(separator: "\n")).post()
            }
        if !summary.ending.isEmpty {
            Text(summary.ending)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        if !summary.failures.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(summary.failuresTitle)
                    .foregroundStyle(.secondary)
                List(summary.failures.indices, id: \.self) { index in
                    let failure = summary.failures[index], name = DisplayedName.text(for: failure.name)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: name)
                            .fontWeight(.semibold)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(name)
                        Text(verbatim: failure.message)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .textSelection(.enabled)
                }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
                .frame(height: summary.failures.count > 2 ? 230 : 120)
            }
        }
        HStack {
            Spacer()
            Button("OK", action: close)
                .keyboardShortcut(.defaultAction)
                // A button has one key: Esc is on another one that nobody sees.
                .background {
                    Button("", action: close)
                        .keyboardShortcut(.cancelAction)
                        .opacity(0)
                        .accessibilityHidden(true)
                }
        }
    }
}

/// Old and new names side by side. It reads nothing that changes while one types: only the cells in sight do, and are
/// drawn again, not the whole table.
private struct RenameTable: View {
    let form: BatchRenameForm
    @State private var selection: BatchRenameForm.Line.ID?

    var body: some View {
        // The selection is for the arrow keys only.
        Table(form.lines, selection: $selection) {
            TableColumn("Name") { line in
                RenameCell(form: form, line: line, isNew: false)
            }
            TableColumn("New Name") { line in
                RenameCell(form: form, line: line, isNew: true)
            }
        }
        .tableStyle(.bordered(alternatesRowBackgrounds: true))
        .frame(height: 230)
    }
}

/// One name in the list. A name that changes is heavier, one that stays is grey, and one that cannot be given is red
/// with the reason under it.
private struct RenameCell: View {
    let form: BatchRenameForm
    let line: BatchRenameForm.Line
    let isNew: Bool
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        let row = form.draft.plan.rows[line.id]
        let name = DisplayedName.text(for: isNew ? row.newName : row.item.name)
        let note = isNew ? form.draft.note(for: row) : nil
        let stays = isNew && !row.changes
        VStack(alignment: .leading, spacing: 1) {
            if !name.isEmpty {
                Text(verbatim: name)
                    .fontWeight(isNew && row.changes ? .semibold : nil)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(name)
                    .accessibilityLabel(stays ? "\(name), \(String(localized: "Unchanged"))" : name)
            }
            if let note {
                Text(verbatim: note)
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .foregroundStyle(style(hasNote: note != nil, stays: stays))
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    /// Red is not readable on the colour of a selected row.
    private func style(hasNote: Bool, stays: Bool) -> AnyShapeStyle {
        if hasNote { return prominence == .increased ? AnyShapeStyle(.primary) : AnyShapeStyle(.red) }
        return stays ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary)
    }
}

/// The state of the window for renaming several items, and the rename itself.
@MainActor @Observable
final class BatchRenameForm {
    /// The place of an item in `draft.plan.rows`, which always has the same items in the same order.
    struct Line: Identifiable {
        let id: Int
    }

    let count: Int
    let lines: [Line]
    var draft: RenameDraft
    private(set) var isRenaming = false
    private(set) var isStopping = false
    /// Items done so far, whatever became of them.
    private(set) var finished = 0
    /// Not all of them were renamed.
    private(set) var summary: RenameSummary?
    /// All were renamed: the window closes.
    private(set) var isDone = false

    @ObservationIgnored private let place: @MainActor () -> RenameDraft.Place
    @ObservationIgnored private let run: @MainActor (RenamePlan, @escaping @MainActor (Int) -> Void) async -> RenameResult
    @ObservationIgnored private var running: Task<Void, Never>?

    /// `place`: the tab as it is now. `run` renames, until the task it is called in is cancelled.
    init(items: [RemoteItem], place: @escaping @MainActor () -> RenameDraft.Place,
         run: @escaping @MainActor (RenamePlan, @escaping @MainActor (Int) -> Void) async -> RenameResult) {
        count = items.count
        lines = items.indices.map(Line.init)
        draft = RenameDraft(items: items, place: place())
        self.place = place
        self.run = run
    }

    var currentPlace: RenameDraft.Place { place() }

    /// The tab has changed. The names of a rename that runs stay as they are.
    func update() {
        guard !isRenaming, summary == nil, !isDone else { return }
        draft.update(place())
    }

    func rename() {
        guard !isRenaming, summary == nil, !isDone else { return }
        // The list may have changed since the last update of the view.
        update()
        guard draft.canRename else { return }
        let plan = draft.plan, run = run
        finished = 0
        isRenaming = true
        running = Task {
            let result = await run(plan) { self.finished = $0 }
            running = nil
            // What was just renamed is not in the folder under its old name: `draft` is of no use from here on.
            if let summary = RenameSummary(plan: plan, result: result) { self.summary = summary } else { isDone = true }
            isRenaming = false
        }
    }

    /// The item under way is finished first.
    func stop() {
        guard let running, !isStopping else { return }
        isStopping = true
        running.cancel()
    }
}
