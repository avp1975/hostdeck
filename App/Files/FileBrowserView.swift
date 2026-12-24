import HostdeckCore
import SwiftUI

/// One tab's file panel: the remote folder as a table, path crumbs with the name filter beside
/// them, navigation in the toolbar, and the delete confirmation. Everything it shows belongs to
/// `session.path`; a folder still loading only appears greyed in the crumbs, next to a spinner.
struct FileBrowserView: View {
    let session: Session
    @Environment(AppModel.self) private var model

    var body: some View {
        let browser = model.browser(for: session)
        let shown = session.visibleItems
        VStack(spacing: 0) {
            PathBar(
                serverName: session.server.displayName, path: session.path, loadingPath: session.loadingPath,
                filter: FileFilterField(browser: browser)
            ) { path in
                browser.open(path)
            }
            Divider()
            FileTableView(
                browser: browser,
                token: FileListToken(browser),
                selection: browser.selectedIDs,
                pendingEdit: browser.pendingEdit,
                cutPaths: browser.cutPaths)
                .overlay {
                    if shown.isEmpty, !session.path.isEmpty {
                        Group {
                            if session.isFiltering, session.unfilteredCount > 0 {
                                Text("No matching files")
                            } else {
                                Text("Folder is empty")
                            }
                        }
                        .foregroundStyle(.secondary)
                        .allowsHitTesting(false)
                    }
                }
            Divider()
            statusLine(browser, shown: shown)
        }
            // A good moment to see whether files cut here are still on the pasteboard.
            .onChange(of: session.listingGeneration) { model.clipboard.refresh() }
            .toolbar { toolbar(browser) }
            .background(DeleteConfirmation(browser: browser, isPending: browser.pendingDelete != nil))
    }

    /// "12 items", "3 of 48 items" while a filter is on, or "2 of 12 selected · 3 MB";
    /// " · hidden files shown" while they are shown. While files cut on this server wait to be
    /// pasted, how to do that.
    private func statusLine(_ browser: FileBrowserController, shown: [RemoteItem]) -> some View {
        let summary = FolderSummary(
            visible: shown,
            selected: browser.selectedItems,
            showHidden: session.showHidden,
            total: session.isFiltering ? session.unfilteredCount : nil)
        let text = model.clipboard.waitingCutCount(on: session.server).map { count in
            String(localized: "\(count) items cut, press ⌘V in another folder to move them")
        }
        return Text(text ?? summary.text { FileTableView.Style.sizeText($0) })
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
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
