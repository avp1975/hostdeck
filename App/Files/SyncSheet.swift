import HostdeckCore
import SwiftUI

/// "Synchronize Folders…": two folders, what differs between them and what is to be done about it. Closes by itself
/// when a synchronization starts, which then goes on in the transfer list, and when its tab is gone.
struct SyncSheet: View {
    let setup: SyncSetup
    let close: () -> Void
    @State private var sheet = SheetWindow()
    @State private var hasTyped = false
    @FocusState private var isTableFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Synchronize Folders")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            SyncForm(setup: setup)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            footer
        }
        .padding(20)
        .frame(minWidth: 700, idealWidth: 800, maxWidth: .infinity, minHeight: 480, idealHeight: 560, maxHeight: .infinity)
        .presentationSizing(.fitted)
        .background(ResizableSheet(sheet: sheet))
        .background(DestructiveConfirmation(
            question: setup.question.map { .init(title: $0.title, message: $0.message, action: $0.action) },
            answer: setup.answer))
        .onAppear { setup.begin() }
        .onChange(of: setup.place, initial: true) { setup.update() }
        .onChange(of: setup.isOver) {
            if setup.isOver { close() }
        }
        .onChange(of: setup.skip) { hasTyped = true }
        .onChange(of: setup.phase) {
            announce()
            focusTable()
        }
        .onDisappear { setup.close() }
    }

    /// The keyboard goes to the first list, and to later ones when it is nowhere else. Typing is never interrupted.
    private func focusTable() {
        guard setup.phase == .compared, setup.comparisonNumber == 1 && !hasTyped || sheet.hasNoFocus else { return }
        // The table is not there before the update.
        DispatchQueue.main.async { isTableFocused = true }
    }

    // MARK: The middle

    @ViewBuilder
    private var content: some View {
        switch setup.phase {
        case .noFolder:
            SyncBox { Text("Choose the folder on this Mac").foregroundStyle(.secondary) }
        case .busy:
            SyncBox {
                ProgressView().controlSize(.small)
                Text("These folders are being synchronized now. They are compared when that is over.")
                    .foregroundStyle(.secondary)
            }
        case .comparing:
            SyncBox {
                ProgressView().controlSize(.small)
                Text("Compared folders: \(setup.foldersRead)")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Button("Stop", action: setup.stop)
            }
        case .failed(let message):
            SyncBox {
                Text(verbatim: message)
                    .textSelection(.enabled)
                Button("Compare Again", action: setup.compareAgain)
                    .disabled(!setup.canCompareAgain)
            }
        case .compared:
            if let draft = setup.draft {
                VStack(alignment: .leading, spacing: 10) {
                    if !draft.notices.isEmpty { SyncNotices(notices: draft.notices) }
                    if let (title, message) = draft.emptyText {
                        SyncBox {
                            Text(verbatim: title).fontWeight(.semibold)
                            Text(verbatim: message).foregroundStyle(.secondary)
                        }
                    } else {
                        SyncTable(setup: setup)
                            .focused($isTableFocused)
                            // Another comparison has other rows: neither the selection nor the place in the list holds.
                            .id(setup.comparisonNumber)
                            .disabled(setup.isOutdated)
                    }
                }
            }
        }
    }

    /// For VoiceOver: a comparison may take a while.
    private func announce() {
        let text: String? = switch setup.phase {
        case .compared: setup.draft.map { draft in draft.emptyText.map { "\($0.title). \($0.message)" } ?? draft.status }
        case .failed(let message): message
        case .noFolder, .busy, .comparing: nil
        }
        if let text { AccessibilityNotification.Announcement(text).post() }
    }

    // MARK: The bottom line

    private var footer: some View {
        HStack(spacing: 8) {
            status
                .font(.callout)
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("Cancel", action: close)
                .keyboardShortcut(.cancelAction)
            Button(setup.draft?.actionTitle ?? emptyActionTitle, action: setup.run)
                .keyboardShortcut(.defaultAction)
                .disabled(!setup.canRun)
        }
    }

    private var emptyActionTitle: String {
        setup.direction == .toServer ? String(localized: "Upload") : String(localized: "Download")
    }

    private var status: Text {
        if let obstacle = setup.obstacle { return Text(verbatim: obstacle).foregroundStyle(.red) }
        let parts = setup.draft?.statusParts ?? []
        return parts.enumerated().reduce(Text(verbatim: "")) { text, part in
            let separator = Text(verbatim: part.offset == 0 ? "" : " · ").foregroundStyle(.secondary)
            return text + separator + Text(verbatim: part.element.text)
                .foregroundStyle(part.element.isDeletion ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
        }
    }
}

/// What is said in place of the list, in the same frame.
private struct SyncBox<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 8) { content }
            .multilineTextAlignment(.center)
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .controlBackgroundColor))
            .border(Color(nsColor: .separatorColor))
    }
}

/// What to know about the comparison. Many notices, or long lists of names in them, scroll: the list of files keeps
/// its place.
private struct SyncNotices: View {
    let notices: [SyncDraft.Notice]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(notices) { SyncNoticeRow(notice: $0) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 96)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct SyncNoticeRow: View {
    let notice: SyncDraft.Notice

    private static let limit = 200

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: notice.id == .cannotDelete ? "exclamationmark.triangle" : "info.circle")
                .foregroundStyle(notice.id == .cannotDelete ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                .accessibilityHidden(true)
            if notice.details.isEmpty {
                text
            } else {
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(notice.details.prefix(Self.limit).enumerated()), id: \.offset) { _, detail in
                            Text(verbatim: DisplayedName.text(for: detail))
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if notice.details.count > Self.limit { Text("and \(notice.details.count - Self.limit) more") }
                    }
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    text
                }
            }
        }
        .font(.callout)
    }

    private var text: some View {
        Text(verbatim: notice.text).fixedSize(horizontal: false, vertical: true)
    }
}

/// The differences. It reads nothing that changes with what is chosen: only the cells in sight do, and are drawn again,
/// not the whole table.
private struct SyncTable: View {
    let setup: SyncSetup
    /// For the arrow keys, and for Space.
    @State private var selection: SyncSetup.Line.ID?

    var body: some View {
        Table(setup.lines, selection: $selection) {
            // The title is only read out: VoiceOver takes it from the text, and a label of its own does not get there.
            TableColumn(Text("Chosen").foregroundStyle(.clear)) { SyncCheckbox(setup: setup, id: $0.id) }
                .width(20)
            TableColumn("File") { SyncCell(setup: setup, id: $0.id, content: .name) }
                .width(min: 140, ideal: 220)
            TableColumn("On This Mac") { SyncCell(setup: setup, id: $0.id, content: .mac) }
                .width(min: 110, ideal: 160)
            TableColumn("On the Server") { SyncCell(setup: setup, id: $0.id, content: .server) }
                .width(min: 110, ideal: 160)
            TableColumn("What Happens") { SyncCell(setup: setup, id: $0.id, content: .outcome) }
                .width(min: 130, ideal: 200)
        }
        .tableStyle(.bordered(alternatesRowBackgrounds: true))
        .onKeyPress(.space) {
            guard let selection else { return .ignored }
            setup.toggle(selection)
            return .handled
        }
    }
}

private struct SyncCheckbox: View {
    let setup: SyncSetup
    let id: SyncSetup.Line.ID

    var body: some View {
        if let draft = setup.draft, let entry = setup.entry(id) {
            Toggle("", isOn: Binding(get: { draft.chosen.contains(id) }, set: { setup.setChosen(id, $0) }))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .disabled(!draft.canChoose(entry) || !setup.canChoose)
                .accessibilityLabel(SyncCell.name(of: entry))
        }
    }
}

private struct SyncCell: View {
    enum Content { case name, mac, server, outcome }

    let setup: SyncSetup
    let id: SyncSetup.Line.ID
    let content: Content
    @Environment(\.backgroundProminence) private var prominence

    static func name(of entry: SyncEntry) -> String {
        DisplayedName.text(for: entry.relative.joined(separator: "/"))
    }

    var body: some View {
        if let entry = setup.entry(id) {
            switch content {
            case .name: line(Self.name(of: entry))
            case .mac: details(of: entry.mac, isFolder: entry.isFolder && setup.direction == .toServer)
            case .server: details(of: entry.server, isFolder: entry.isFolder && setup.direction == .toMac)
            case .outcome: outcome(of: entry)
            }
        }
    }

    private func line(_ text: String) -> some View {
        Text(verbatim: text)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(text)
    }

    /// "31 KB, Dec 21, 6:18 PM", and the whole date as a help tag.
    private func details(of file: SyncFile?, isFolder: Bool) -> some View {
        let empty = isFolder ? String(localized: "Folder") : "—"
        let size = file.map { TransferFormat.bytes($0.size) } ?? empty
        func text(_ date: (Date) -> String) -> String { [size, file?.modified.map(date)].compactMap(\.self).joined(separator: ", ") }
        return Text(verbatim: text(TransferFormat.time))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .help(text(FileTableView.Style.dateFormatter.string))
    }

    @ViewBuilder
    private func outcome(of entry: SyncEntry) -> some View {
        let text = setup.draft?.outcome(of: entry) ?? ""
        HStack(spacing: 4) {
            if entry.action == .newerAtDestination { Image(systemName: "exclamationmark.triangle") }
            Text(verbatim: text)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .foregroundStyle(style(entry.action))
        .help(text)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "\(Self.name(of: entry)): \(text)"))
    }

    /// Colours are not readable on that of a selected row.
    private func style(_ action: SyncAction) -> AnyShapeStyle {
        guard prominence != .increased else { return AnyShapeStyle(.primary) }
        return switch action {
        case .newerAtDestination: AnyShapeStyle(Color.warningText)
        case .delete: AnyShapeStyle(.red)
        case .blocked: AnyShapeStyle(.secondary)
        case .add, .replace: AnyShapeStyle(.primary)
        }
    }
}

/// The window of the sheet, once it has one.
@MainActor private final class SheetWindow {
    weak var window: NSWindow?

    /// The keys that are typed go to nobody.
    var hasNoFocus: Bool { window.map { $0.firstResponder == nil || $0.firstResponder === $0 } ?? false }
}

/// Lets the person drag the edges of the sheet that this is in.
private struct ResizableSheet: NSViewRepresentable {
    let sheet: SheetWindow

    final class ReaderView: NSView {
        var sheet: SheetWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            sheet?.window = window
            // SwiftUI sets up the window after this.
            DispatchQueue.main.async { [weak self] in self?.window?.styleMask.insert(.resizable) }
        }
    }

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.sheet = sheet
        return view
    }

    func updateNSView(_ view: ReaderView, context: Context) {}
}
