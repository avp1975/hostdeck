import HostdeckCore
import SwiftUI

/// One node of the saved-servers tree, with its children for a folder. Folder expansion is
/// stored in the catalog; rows can be dragged onto folders (into) or servers (before).
struct ServerNodeRows: View {
    let node: ServerNode
    /// Top-level folders get a little room above them so the groups read apart.
    var isTopLevel = false
    @Environment(AppModel.self) private var model

    var body: some View {
        switch node {
        case .server(let server):
            ServerRow(server: server)
                .padding(.vertical, 2)
                .tag(ConnectRow.node(server.id))
                .id(server.id)
                .modifier(TreeDragAndDrop(node: node))
        case .folder(let folder, let children):
            DisclosureGroup(isExpanded: expansion(folder)) {
                ForEach(children) { child in
                    ServerNodeRows(node: child)
                }
            } label: {
                FolderRow(folder: folder)
                    .fontWeight(.medium)
                    .padding(.vertical, 2)
                    .tag(ConnectRow.node(folder.id))
                    .id(folder.id)
                    .modifier(TreeDragAndDrop(node: node))
            }
            .padding(.top, isTopLevel ? 6 : 0)
        }
    }

    private func expansion(_ folder: Folder) -> Binding<Bool> {
        Binding(
            get: { folder.isExpanded },
            set: { model.setExpanded(folder.id, $0) })
    }
}

/// Drags carry the node id as text; dropping moves the node with `ServerTree.move`.
private struct TreeDragAndDrop: ViewModifier {
    let node: ServerNode
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        if model.canEditCatalog {
            content
                .draggable(node.id.uuidString)
                .dropDestination(for: String.self) { items, _ in
                    guard let id = items.first.flatMap(UUID.init(uuidString:)) else { return false }
                    model.move(id, onto: node)
                    return true
                }
        } else {
            content
        }
    }
}
