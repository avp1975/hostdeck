import HostdeckCore
import HostdeckEditor
import SwiftUI

/// Settings → Snippets: the snippet library. A list (+, −, drag to reorder) and, for the
/// selected snippet, its name, command, servers and "Run immediately". Every change is saved at
/// once (`SnippetStore`). While `snippets.json` could not be read, nothing can be edited, so the
/// file is never overwritten.
struct SnippetsSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var selection: Snippet.ID?
    /// Snippets switched to "Chosen Servers" before any server was ticked (until then they are
    /// still offered on every server).
    @State private var choosingServers: Set<Snippet.ID> = []

    private var store: SnippetStore { model.snippetStore }
    private static let editorHeight: CGFloat = 420

    private enum ServerScope: Hashable {
        case all, chosen
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if store.loadFailed {
                Label("snippets.json could not be read, so snippets cannot be edited. The file was not changed.",
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding([.horizontal, .top], 20)
            }
            library
                .padding([.horizontal, .top], 20)
            if let snippet = binding(for: selection) {
                editor(snippet)
                    .id(snippet.wrappedValue.id)
            } else {
                Text(store.snippets.isEmpty ? "Add a snippet with +." : "Select a snippet to edit it.")
                    .foregroundStyle(.secondary)
                    // As tall as the editor, so the window keeps its size.
                    .frame(maxWidth: .infinity, minHeight: Self.editorHeight)
            }
        }
        .onAppear {
            if selection == nil { selection = store.snippets.first?.id }
        }
    }

    // MARK: List

    private var library: some View {
        VStack(spacing: 0) {
            List(selection: $selection) {
                ForEach(store.snippets) { snippet in
                    Text(verbatim: snippet.name.isEmpty ? String(localized: "Untitled Snippet") : snippet.name)
                        .lineLimit(1)
                        .tag(snippet.id)
                }
                .onMove { store.snippets.move(fromOffsets: $0, toOffset: $1) }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: false))
            .frame(height: 130)
            HStack(spacing: 0) {
                Button(action: add) {
                    Image(systemName: "plus")
                        .frame(width: 24, height: 20)
                }
                .help(String(localized: "Add Snippet"))
                .accessibilityLabel(Text("Add Snippet"))
                Divider()
                    .frame(height: 16)
                Button(action: remove) {
                    Image(systemName: "minus")
                        .frame(width: 24, height: 20)
                }
                .disabled(selection == nil)
                .help(String(localized: "Remove Snippet"))
                .accessibilityLabel(Text("Remove Snippet"))
                Spacer()
            }
            .buttonStyle(.borderless)
            .padding(.top, 4)
        }
        .disabled(store.loadFailed)
    }

    private func add() {
        let snippet = Snippet(name: String(localized: "New Snippet"), command: "")
        let index = selection.flatMap { id in store.snippets.firstIndex { $0.id == id } }.map { $0 + 1 }
            ?? store.snippets.count
        store.snippets.insert(snippet, at: index)
        selection = snippet.id
    }

    private func remove() {
        guard let id = selection, let index = store.snippets.firstIndex(where: { $0.id == id }) else { return }
        store.snippets.remove(at: index)
        choosingServers.remove(id)
        let remaining = store.snippets
        selection = remaining.isEmpty ? nil : remaining[min(index, remaining.count - 1)].id
    }

    /// The selected snippet, read and written in the store.
    private func binding(for id: Snippet.ID?) -> Binding<Snippet>? {
        guard let id, let current = store.snippets.first(where: { $0.id == id }) else { return nil }
        return Binding(
            get: { store.snippets.first { $0.id == id } ?? current },
            set: { new in
                guard let index = store.snippets.firstIndex(where: { $0.id == id }),
                      store.snippets[index] != new else { return }
                store.snippets[index] = new
            })
    }

    // MARK: Editor

    private func editor(_ snippet: Binding<Snippet>) -> some View {
        Form {
            Section {
                TextField("Name", text: snippet.name)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Command")
                    // No automatic quotes, dashes or corrections: the text goes to a shell.
                    CodeEditor(text: snippet.command, language: .shell)
                        .frame(height: 84)
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.separator))
                }
            } footer: {
                Text("{folder} is the terminal's folder, {selection} the selected files (quoted). {?Name} asks for a value each time. {{ and }} give braces.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            serversSection(snippet)
            Section {
                Toggle("Run immediately", isOn: snippet.runImmediately)
            } footer: {
                Text("Return is pressed only when the shell waits at its prompt with nothing typed; otherwise the command is only inserted.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .frame(height: Self.editorHeight)
        .disabled(store.loadFailed)
    }

    @ViewBuilder
    private func serversSection(_ snippet: Binding<Snippet>) -> some View {
        let id = snippet.wrappedValue.id
        let scope = Binding<ServerScope>(
            get: { snippet.wrappedValue.serverIDs.isEmpty && !choosingServers.contains(id) ? .all : .chosen },
            set: { new in
                switch new {
                case .all:
                    choosingServers.remove(id)
                    snippet.wrappedValue.serverIDs = []
                case .chosen:
                    choosingServers.insert(id)
                }
            })
        // Only SFTP servers: an FTP tab has no terminal.
        let servers = model.tree.allServers().filter { $0.server.proto.supportsTerminal }
        Section {
            Picker("Servers", selection: scope) {
                Text("All Servers").tag(ServerScope.all)
                Text("Chosen Servers").tag(ServerScope.chosen)
            }
            if scope.wrappedValue == .chosen {
                if servers.isEmpty {
                    Text("There are no saved SFTP servers.")
                        .foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(servers, id: \.server.id) { entry in
                                Toggle(isOn: chosen(entry.server.id, in: snippet)) {
                                    serverLabel(entry.server, path: entry.path)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: min(CGFloat(servers.count) * 24, 120))
                }
            }
        } footer: {
            if scope.wrappedValue == .chosen, snippet.wrappedValue.serverIDs.isEmpty {
                Text("No server is ticked yet: the snippet is offered on every server.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func serverLabel(_ server: Server, path: [String]) -> some View {
        HStack(spacing: 4) {
            Text(verbatim: server.displayName)
            if !path.isEmpty {
                Text(verbatim: path.joined(separator: " › "))
                    .foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
    }

    private func chosen(_ serverID: UUID, in snippet: Binding<Snippet>) -> Binding<Bool> {
        Binding(
            get: { snippet.wrappedValue.serverIDs.contains(serverID) },
            set: { on in
                if on {
                    if !snippet.wrappedValue.serverIDs.contains(serverID) { snippet.wrappedValue.serverIDs.append(serverID) }
                } else {
                    snippet.wrappedValue.serverIDs.removeAll { $0 == serverID }
                    // Unticking the last one keeps "Chosen Servers" until "All Servers" is picked.
                    if snippet.wrappedValue.serverIDs.isEmpty { choosingServers.insert(snippet.wrappedValue.id) }
                }
            })
    }
}
