import Foundation
import HostdeckCore

/// Read-only lookups the connect screen and the editor need on top of `ServerTree`.
extension ServerTree {
    func node(_ id: UUID) -> ServerNode? {
        func find(_ nodes: [ServerNode]) -> ServerNode? {
            for node in nodes {
                if node.id == id { return node }
                if case .folder(_, let children) = node, let hit = find(children) { return hit }
            }
            return nil
        }
        return find(roots)
    }

    func folder(_ id: UUID) -> Folder? {
        if case .folder(let folder, _)? = node(id) { return folder }
        return nil
    }

    /// The folder that contains `id`; nil for root items and unknown ids.
    func parentID(of id: UUID) -> UUID? {
        func walk(_ nodes: [ServerNode], parent: UUID?) -> UUID?? {
            for node in nodes {
                if node.id == id { return .some(parent) }
                if case .folder(let folder, let children) = node, let hit = walk(children, parent: folder.id) {
                    return hit
                }
            }
            return nil
        }
        return walk(roots, parent: nil) ?? nil
    }

    /// Direct children of a folder, or the roots for nil.
    func children(of parent: UUID?) -> [ServerNode] {
        guard let parent else { return roots }
        if case .folder(_, let children)? = node(parent) { return children }
        return []
    }

    /// Every folder, depth first, with its full path of names (including its own).
    func allFolders() -> [(folder: Folder, path: [String])] {
        var result: [(folder: Folder, path: [String])] = []
        func walk(_ nodes: [ServerNode], prefix: [String]) {
            for node in nodes {
                guard case .folder(let folder, let children) = node else { continue }
                let path = prefix + [folder.name]
                result.append((folder, path))
                walk(children, prefix: path)
            }
        }
        walk(roots, prefix: [])
        return result
    }

    /// Ids of the rows the tree shows, top to bottom (children of collapsed folders skipped).
    func visibleIDs() -> [UUID] {
        var result: [UUID] = []
        func walk(_ nodes: [ServerNode]) {
            for node in nodes {
                result.append(node.id)
                if case .folder(let folder, let children) = node, folder.isExpanded { walk(children) }
            }
        }
        walk(roots)
        return result
    }
}
