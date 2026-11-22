import AppKit
import HostdeckCore
import SwiftUI
import UniformTypeIdentifiers

/// The info of a file that has no preview (a binary, an archive, a file over 20 MB): name,
/// type, size, date, permissions and owner, and "Open With…".
struct FileInfoView: View {
    let item: RemoteItem
    /// Why there is no preview, if that is not obvious from the type.
    let note: String?
    /// "Open With…"; nil hides the button.
    let openWith: (@MainActor () -> Void)?

    static let tooLargeNote = String(localized: "The file is larger than 20 MB — the built-in preview is unavailable.")

    var body: some View {
        VStack(spacing: 14) {
            Image(nsImage: FileTableView.Style.icon(for: item))
                .resizable()
                .frame(width: 64, height: 64)
            Text(FileBrowserController.displayName(item.name))
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 6) {
                row("Type", typeName)
                row("Size", item.size.map { Self.sizeText(Int64(clamping: $0)) } ?? "—")
                row("Modified", item.modified.map(FileTableView.Style.dateFormatter.string(from:)) ?? "—")
                row("Permissions", item.permissions.map { "\($0.symbolic) (\($0.octalString))" } ?? "—")
                row("Owner", ownerText)
            }
            .font(.callout)
            if let note {
                Text(note)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            if let openWith {
                Button("Open With…", action: openWith)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func row(_ title: LocalizedStringKey, _ value: String) -> some View {
        GridRow {
            Text(title)
                .foregroundStyle(.secondary)
                .gridColumnAlignment(.trailing)
            Text(value)
                .textSelection(.enabled)
        }
    }

    private var typeName: String {
        switch item.kind {
        case .other: return String(localized: "Special File")
        case .symlink(target: nil): return String(localized: "Broken Link")
        default:
            let ext = (item.name as NSString).pathExtension
            let type = ext.isEmpty ? nil : UTType(filenameExtension: ext)
            return type?.localizedDescription ?? String(localized: "Document")
        }
    }

    private var ownerText: String {
        let text = FileTableView.Coordinator.ownerText(item)
        return text.isEmpty ? "—" : text
    }

    /// "12 KB (12,345 bytes)"; under 1 KB just "70 bytes". The system formatter pluralizes.
    static func sizeText(_ bytes: Int64) -> String {
        FileTableView.Style.sizeText(bytes, exact: true)
    }
}
