import HostdeckCore
import SwiftUI

/// One tab's file panel: the remote folder as a table, path crumbs and navigation in the
/// toolbar, and the delete confirmation. Everything it shows belongs to `session.path`;
/// a folder still loading only appears greyed in the crumbs, next to a spinner.
struct FileBrowserView: View {
    let session: Session
    @Environment(AppModel.self) private var model

    var body: some View {
        let browser = model.browser(for: session)
        VStack(spacing: 0) {
            FileTableView(
                browser: browser,
                token: FileListToken(browser),
                selection: browser.selectedIDs,
                pendingEdit: browser.pendingEdit)
                .overlay {
                    if isEmpty {
                        Text("Folder is empty")
                            .foregroundStyle(.secondary)
                            .allowsHitTesting(false)
                    }
                }
            Divider()
            statusLine(browser)
        }
            .toolbar { toolbar(browser) }
            .background(DeleteConfirmation(browser: browser, isPending: browser.pendingDelete != nil))
    }

    /// "12 items", or "2 of 12 selected · 3 MB"; " · hidden files shown" while they are shown.
    private func statusLine(_ browser: FileBrowserController) -> some View {
        let summary = FolderSummary(
            visible: session.items.filter { session.showHidden || !$0.isHidden },
            selected: browser.selectedItems,
            showHidden: session.showHidden)
        return Text(summary.text { FileTableView.Style.sizeText($0) })
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
    }

    /// Cheap: stops at the first visible item.
    private var isEmpty: Bool {
        !session.path.isEmpty && !session.items.contains { session.showHidden || !$0.isHidden }
    }

    @ToolbarContentBuilder
    private func toolbar(_ browser: FileBrowserController) -> some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button { browser.goBack() } label: { Label("Back", systemImage: "chevron.left") }
                .help("Back (⌘[)")
                .disabled(!browser.canGoBack)
            Button { browser.goForward() } label: { Label("Forward", systemImage: "chevron.right") }
                .help("Forward (⌘])")
                .disabled(!browser.canGoForward)
            Button { browser.goUp() } label: { Label("Enclosing Folder", systemImage: "chevron.up") }
                .help("Enclosing Folder (⌘↑)")
                .disabled(!browser.canGoUp)
        }
        ToolbarItem(placement: .principal) {
            PathCrumbs(path: session.path, loadingPath: session.loadingPath) { path in
                browser.open(path)
            }
        }
        if browser.showsTransfers {
            ToolbarItem(placement: .primaryAction) {
                TransfersButton(browser: browser)
            }
        }
        if browser.showsForwards {
            ToolbarItem(placement: .primaryAction) {
                ForwardsIndicator(browser: browser)
            }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button { browser.chooseAndUpload() } label: { Label("Upload…", systemImage: "arrow.up.doc") }
                .help("Upload files and folders to this folder (⇧⌘U)")
                .disabled(!browser.canUpload)
            Button { browser.chooseFolderAndDownload() } label: { Label("Download To…", systemImage: "arrow.down.doc") }
                .help("Download the selection to a folder on this Mac (⇧⌘D)")
                .disabled(!browser.canDownload)
            Button { browser.newFolder() } label: { Label("New Folder", systemImage: "folder.badge.plus") }
                .help("New Folder (⇧⌘N)")
                .disabled(!browser.canOperate)
            Button { browser.newFile() } label: { Label("New File", systemImage: "doc.badge.plus") }
                .help("New File (⌥⌘N)")
                .disabled(!browser.canOperate)
            Button { browser.refresh() } label: {
                Label {
                    Text("Refresh")
                } icon: {
                    if session.loadingPath == nil {
                        Image(systemName: "arrow.clockwise")
                    } else {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
            }
                .help(session.loadingPath.map { String(localized: "Loading \($0)") } ?? String(localized: "Refresh (⌘R)"))
                .disabled(!browser.canOperate)
            Toggle(isOn: terminalShown) { Label("Terminal", systemImage: "apple.terminal") }
                .toggleStyle(.button)
                .help(model.terminalUnavailableReason ?? String(localized: "Show or hide the terminal (⌃`)"))
                .disabled(model.terminalSession == nil)
        }
    }

    private var terminalShown: Binding<Bool> {
        Binding(
            get: { session.terminalVisible && session.server.proto.supportsTerminal },
            set: { if $0 != (session.terminalVisible && session.server.proto.supportsTerminal) { model.toggleTerminal() } })
    }

    /// "Delete “name”?" for one item, "Delete N items?" for several (plural variations in the catalog).
    static func deleteTitle(_ items: [RemoteItem]) -> String {
        if items.count == 1 {
            return String(localized: "Delete “\(FileBrowserController.displayName(items[0].name))”?")
        }
        return String(localized: "Delete \(items.count) items?")
    }
}

/// The shown folder as clickable crumbs. While another folder loads, its crumb is grey: an
/// ancestor of the shown folder is greyed in place, a subfolder is appended in grey, and any
/// other folder is appended as "→ name".
struct PathCrumbs: View {
    let path: String
    let loadingPath: String?
    let open: (String) -> Void

    /// More crumbs than this collapse the middle ones into a "…" menu.
    private static let limit = 6

    private struct Crumb: Identifiable {
        let name: String
        let path: String
        let pending: Bool
        var id: String { path }
    }

    var body: some View {
        let crumbs = self.crumbs
        HStack(spacing: 3) {
            if crumbs.count > Self.limit {
                crumb(crumbs[0])
                separator
                Menu("…") {
                    ForEach(crumbs[1..<(crumbs.count - Self.limit + 2)]) { crumb in
                        Button(FileBrowserController.displayName(crumb.name)) { open(crumb.path) }
                    }
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                ForEach(crumbs.suffix(Self.limit - 2)) { crumb in
                    separator
                    self.crumb(crumb)
                }
            } else {
                ForEach(Array(crumbs.enumerated()), id: \.element.id) { index, crumb in
                    if index > 0 { separator }
                    self.crumb(crumb)
                }
            }
            if let other = otherTarget {
                Image(systemName: "arrow.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Text(FileBrowserController.displayName(other == "/" ? "/" : other.split(separator: "/").last.map(String.init) ?? other))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(other)
            }
        }
        .fixedSize()
    }

    private var separator: some View {
        Image(systemName: "chevron.right")
            .font(.caption2)
            .foregroundStyle(.tertiary)
    }

    private func crumb(_ crumb: Crumb) -> some View {
        Button { open(crumb.path) } label: {
            Text(FileBrowserController.displayName(crumb.name))
                .lineLimit(1)
                .foregroundStyle(crumb.pending ? .secondary : .primary)
        }
        .buttonStyle(.borderless)
        .help(crumb.path)
    }

    private var crumbs: [Crumb] {
        guard !path.isEmpty else { return [] }
        let shown = RemotePath.components(path)
        var result = shown.map { Crumb(name: $0.name, path: $0.path, pending: $0.path == loadingPath) }
        if let loadingPath, isDescendant(loadingPath, of: path) {
            result += RemotePath.components(loadingPath).dropFirst(shown.count)
                .map { Crumb(name: $0.name, path: $0.path, pending: true) }
        }
        return result
    }

    /// A loading folder that is neither on the shown path nor below it.
    private var otherTarget: String? {
        guard let loadingPath, !path.isEmpty, loadingPath != path,
              !isDescendant(loadingPath, of: path), !isDescendant(path, of: loadingPath) else { return nil }
        return loadingPath
    }

    private func isDescendant(_ child: String, of parent: String) -> Bool {
        child != parent && child.hasPrefix(parent == "/" ? "/" : parent + "/")
    }
}
