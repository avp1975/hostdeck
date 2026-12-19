import HostdeckCore
import SwiftUI

/// The line over the file list: the shown folder as clickable crumbs, the server (the root folder)
/// first. While another folder loads, its crumb is grey: an ancestor of the shown folder is greyed
/// in place, a subfolder is appended in grey, and any other folder is appended as "→ name".
struct PathBar: View {
    let serverName: String
    let path: String
    let loadingPath: String?
    let open: (String) -> Void

    static let height: CGFloat = 28
    /// Crumbs shown at most, however wide the window is.
    private static let limit = 12

    private struct Crumb: Identifiable {
        let name: String
        let path: String
        let pending: Bool
        var id: String { path }
    }

    var body: some View {
        let crumbs = self.crumbs
        // As many crumbs as fit: the middle ones go into a "…" menu first, then the names are cut.
        ViewThatFits(in: .horizontal) {
            ForEach(Array((3...max(3, min(crumbs.count, Self.limit))).reversed()), id: \.self) { limit in
                row(crumbs, limit: limit)
                    .fixedSize()
            }
            row(crumbs, limit: 3)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .frame(height: Self.height)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Path"))
    }

    private func row(_ crumbs: [Crumb], limit: Int) -> some View {
        HStack(spacing: 5) {
            if crumbs.count > limit {
                crumb(crumbs[0])
                separator
                Menu("…") {
                    ForEach(crumbs[1..<(crumbs.count - limit + 2)]) { crumb in
                        Button(FileBrowserController.displayName(crumb.name)) { open(crumb.path) }
                    }
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                ForEach(crumbs.suffix(limit - 2)) { crumb in
                    separator
                    self.crumb(crumb)
                }
            } else {
                ForEach(crumbs) { crumb in
                    if crumb.path != "/" { separator }
                    self.crumb(crumb)
                }
            }
            if let other = otherTarget {
                Image(systemName: "arrow.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
                Text(other == "/" ? serverName : FileBrowserController.displayName(RemotePath.components(other).last?.name ?? other))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(other)
            }
        }
    }

    private var separator: some View {
        Image(systemName: "chevron.right")
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .accessibilityHidden(true)
    }

    private func crumb(_ crumb: Crumb) -> some View {
        let isRoot = crumb.path == "/"
        return Button { open(crumb.path) } label: {
            HStack(spacing: 4) {
                if isRoot {
                    Image(systemName: "server.rack")
                        .foregroundStyle(.secondary)
                } else {
                    Image(nsImage: Self.folderIcon)
                }
                Text(isRoot ? serverName : FileBrowserController.displayName(crumb.name))
                    .fontWeight(crumb.path == path ? .semibold : .regular)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(crumb.pending ? .secondary : .primary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(crumb.path)
    }

    /// The folder icon of the file list, smaller.
    private static let folderIcon: NSImage = {
        let icon = NSWorkspace.shared.icon(for: .folder).copy() as? NSImage ?? NSImage()
        icon.size = NSSize(width: 14, height: 14)
        return icon
    }()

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
