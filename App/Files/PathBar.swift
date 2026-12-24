import HostdeckCore
import SwiftUI

/// The line over the file list: the shown folder as clickable crumbs, the server (the root folder)
/// first. While another folder loads, its crumb is grey: an ancestor of the shown folder is greyed
/// in place, a subfolder is appended in grey, and any other folder is appended as "→ name".
/// The name filter stands at its right end.
struct PathBar: View {
    let serverName: String
    let path: String
    let loadingPath: String?
    let filter: FileFilterField
    let open: (String) -> Void

    static let height: CGFloat = 28
    /// Crumbs shown at most, however wide the window is.
    private static let limit = 12

    private struct Crumb: Identifiable {
        let name: String
        let path: String
        let pending: Bool
        var id: ExactText { ExactText(path) }
    }

    var body: some View {
        let crumbs = self.crumbs
        PathLineLayout {
            // As many crumbs as fit: the middle ones go into a "…" menu first, then the names are cut.
            ViewThatFits(in: .horizontal) {
                ForEach(Array((3...max(3, min(crumbs.count, Self.limit))).reversed()), id: \.self) { limit in
                    row(crumbs, limit: limit)
                        .fixedSize()
                }
                row(crumbs, limit: 3)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text("Path"))
            filter
            // Never seen: tells the layout how wide the shortest path is with its names whole.
            row(crumbs, limit: 3)
                .fixedSize()
                .hidden()
        }
        .padding(.horizontal, 12)
        .frame(height: Self.height)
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

/// The path on the left, the filter field on the right. In a narrow window the path folds its
/// middle into "…" first; then the field gives way, down to its least width; only then are the
/// names cut. (With stacks the field would keep its width and leave no letter of the names.)
private struct PathLineLayout: Layout {
    private static let spacing: CGFloat = 12
    private static let fieldWidth: ClosedRange<CGFloat> = 110...180

    /// The widths of the path and the field in a line of `width`.
    private func widths(in width: CGFloat, _ subviews: Subviews) -> (path: CGFloat, field: CGFloat) {
        let wholeNames = subviews[2].sizeThatFits(.unspecified).width
        let room = width - Self.spacing
        let field = min(max(room - wholeNames, Self.fieldWidth.lowerBound), Self.fieldWidth.upperBound)
        return (max(room - field, 0), field)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        // Never less than the line can be squeezed to: the window's columns are sized by it.
        let least = subviews[0].sizeThatFits(.zero).width + Self.spacing + Self.fieldWidth.lowerBound
        let width = proposal.width.map { max($0, least) }
            ?? subviews[0].sizeThatFits(.unspecified).width + Self.spacing + Self.fieldWidth.upperBound
        let widths = widths(in: width, subviews)
        let height = max(
            subviews[0].sizeThatFits(ProposedViewSize(width: widths.path, height: nil)).height,
            subviews[1].sizeThatFits(ProposedViewSize(width: widths.field, height: nil)).height)
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let widths = widths(in: bounds.width, subviews)
        subviews[0].place(
            at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading,
            proposal: ProposedViewSize(width: widths.path, height: bounds.height))
        subviews[1].place(
            at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing,
            proposal: ProposedViewSize(width: widths.field, height: nil))
        subviews[2].place(at: bounds.origin, proposal: .unspecified)
    }
}

/// The field at the right end of the path line that narrows the list to the names with its text.
/// The text is the session's own (`Session.nameFilter`), so each tab has one. ↓ and ↩ go to the
/// first row; Esc clears the text, and in the empty field goes back to the table.
struct FileFilterField: View {
    let browser: FileBrowserController

    var body: some View {
        @Bindable var session = browser.session
        SearchField(
            text: $session.nameFilter,
            placeholder: String(localized: "Filter"),
            onMake: { browser.filterField = $0 },
            focusesOnAppear: { browser.takeFilterFocusOnAppear() },
            onMove: { if $0 > 0 { browser.focusFirstRow() } },
            onSubmit: { _ in browser.focusFirstRow() },
            onCancel: { browser.focusTable() },
            onFocusChange: { browser.filterHasKeyboard = $0 },
            keepsFileKeys: true,
            controlSize: .small)
            // SwiftUI gives the AppKit control the size of its own environment.
            .controlSize(.small)
            .help("Show only names with this text; * and ? work as a mask (⌘F)")
            .accessibilityLabel(Text("Filter files by name"))
    }
}
