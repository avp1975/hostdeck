import HostdeckCore
import SwiftUI

/// The snippet list over the terminal header (its Snippets button, or "Choose Snippet…" in the
/// Terminal menu): a search over names and commands, ↑/↓ to move, Return to choose, Esc to
/// close, and "Edit Snippets…" (Settings → Snippets) at the bottom. Snippets bound to this
/// server come first.
struct SnippetPicker: View {
    let session: Session
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings
    @State private var query = ""
    @State private var selection: Snippet.ID?

    private var offered: [Snippet] { model.offeredSnippets(in: session) }
    private var matches: [Snippet] { Self.filter(offered, query) }

    /// Snippets whose name or command contains every word of `query` (case and diacritics
    /// ignored), in their order.
    static func filter(_ snippets: [Snippet], _ query: String) -> [Snippet] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return snippets }
        return snippets.filter { snippet in
            words.allSatisfy { snippet.name.localizedStandardContains($0) || snippet.command.localizedStandardContains($0) }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            SearchField(
                text: $query, placeholder: String(localized: "Search Snippets"),
                onMove: moveSelection, onSubmit: { _ in choose(selection) }, onCancel: close,
                // The files stay selected behind the list.
                keepsFileKeys: true)
                .padding(10)
            Divider()
            List(matches, selection: $selection) { snippet in
                row(snippet)
                    .tag(snippet.id)
            }
            .contextMenu(forSelectionType: Snippet.ID.self, menu: { _ in }, primaryAction: { ids in choose(ids.first) })
            .overlay {
                if matches.isEmpty {
                    Text(offered.isEmpty ? String(localized: "No snippets yet") : String(localized: "Nothing found"))
                        .foregroundStyle(.secondary)
                }
            }
            Divider()
            HStack {
                Button("Edit Snippets…", action: editSnippets)
                    .buttonStyle(.link)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .frame(width: 360, height: 300)
        .onAppear { selection = matches.first?.id }
        .onChange(of: query) { selection = matches.first?.id }
    }

    private func row(_ snippet: Snippet) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: snippet.name.isEmpty ? String(localized: "Untitled Snippet") : snippet.name)
                    .lineLimit(1)
                Text(verbatim: Self.firstLine(of: snippet.command))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer()
            if !snippet.serverIDs.isEmpty {
                // Offered here, so this server is among the ones it is bound to.
                Text(snippet.serverIDs.count == 1
                     ? String(localized: "\(session.server.displayName) only") : session.server.displayName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .help(snippet.command)
    }

    /// The command's first line, with "…" when more lines follow.
    private static func firstLine(of command: String) -> String {
        let lines = command.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard let first = lines.first else { return "" }
        return lines.count > 1 ? first + " …" : String(first)
    }

    private func moveSelection(_ delta: Int) {
        let ids = matches.map(\.id)
        guard !ids.isEmpty else { return }
        let current = selection.flatMap { ids.firstIndex(of: $0) }
        let next = current.map { min(max($0 + delta, 0), ids.count - 1) } ?? 0
        selection = ids[next]
    }

    private func choose(_ id: Snippet.ID?) {
        guard let id, let snippet = matches.first(where: { $0.id == id }) else { return }
        close()
        // After the list has closed: a questions sheet or an alert may follow.
        let model = model, session = session
        DispatchQueue.main.async { model.runSnippet(snippet, in: session) }
    }

    private func editSnippets() {
        close()
        model.settingsTab = .snippets
        openSettings()
    }

    private func close() {
        if model.snippetPickerSessionID == session.id { model.snippetPickerSessionID = nil }
    }
}
