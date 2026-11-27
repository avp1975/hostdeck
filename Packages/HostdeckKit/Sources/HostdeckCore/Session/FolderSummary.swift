import Foundation

/// The file panel's status text: how many items the folder shows, or how many are selected
/// (with their total size when every one is a file of known size).
public struct FolderSummary: Equatable, Sendable {
    public let itemCount: Int
    public let selectedCount: Int
    /// The sum of the selected files' sizes; nil when nothing is selected or any selected item
    /// is not a plain file or has no known size.
    public let totalSize: UInt64?
    public let showHidden: Bool

    /// `visible` is what the table shows (hidden items only while `showHidden`).
    public init(visible: [RemoteItem], selected: [RemoteItem], showHidden: Bool) {
        itemCount = visible.count
        selectedCount = selected.count
        self.showHidden = showHidden
        var total: UInt64? = selected.isEmpty ? nil : 0
        for item in selected {
            guard case .file = item.kind, let size = item.size, let sum = total else { total = nil; break }
            total = sum.addingReportingOverflow(size).partialValue
        }
        totalSize = total
    }

    /// "12 items", "2 of 12 selected · 3 MB", each followed by " · hidden files shown" while
    /// hidden files are shown. `sizeText` formats a byte count in the UI language.
    public func text(sizeText: (Int64) -> String) -> String {
        var parts: [String]
        if selectedCount == 0 {
            parts = [loc("\(itemCount) items")]
        } else {
            parts = [loc("\(selectedCount) of \(itemCount) selected")]
            if let totalSize { parts.append(sizeText(Int64(clamping: totalSize))) }
        }
        if showHidden { parts.append(loc("hidden files shown")) }
        return parts.joined(separator: " · ")
    }
}
