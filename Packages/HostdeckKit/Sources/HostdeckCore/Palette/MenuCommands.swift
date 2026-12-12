import Foundation

/// A menu or menu item in a neutral form, read from the real main menu by the app.
public struct MenuNode: Sendable {
    public var title: String
    public var shortcut: String?
    public var isEnabled: Bool
    public var isHidden: Bool
    public var isSeparator: Bool
    public var hasAction: Bool
    public var children: [MenuNode]
    /// Position in the real menu, used to perform the item.
    public var indexPath: [Int]

    public init(title: String, shortcut: String? = nil, isEnabled: Bool = true, isHidden: Bool = false,
                isSeparator: Bool = false, hasAction: Bool = true, children: [MenuNode] = [],
                indexPath: [Int]) {
        self.title = title
        self.shortcut = shortcut
        self.isEnabled = isEnabled
        self.isHidden = isHidden
        self.isSeparator = isSeparator
        self.hasAction = hasAction
        self.children = children
        self.indexPath = indexPath
    }
}

/// A performable menu item with the titles leading to it.
public struct MenuCommand: Equatable, Sendable, Identifiable {
    public var path: [String]
    public var shortcut: String?
    public var indexPath: [Int]

    public init(path: [String], shortcut: String?, indexPath: [Int]) {
        self.path = path
        self.shortcut = shortcut
        self.indexPath = indexPath
    }

    public var id: [Int] { indexPath }
    public var title: String { path.joined(separator: " › ") }
}

public enum MenuCommands {
    /// Performable items of the menus, depth-first in menu order. A submenu contributes its items, not itself.
    /// A title path in `excluded` drops that item, or everything under that submenu.
    public static func flatten(_ roots: [MenuNode], excluding excluded: Set<[String]>) -> [MenuCommand] {
        var result: [MenuCommand] = []
        func visit(_ node: MenuNode, parents: [String]) {
            guard !node.isSeparator, !node.isHidden, node.isEnabled else { return }
            let path = parents + [node.title]
            guard !excluded.contains(path) else { return }
            if node.children.isEmpty {
                guard node.hasAction else { return }
                result.append(MenuCommand(path: path, shortcut: node.shortcut, indexPath: node.indexPath))
            } else {
                for child in node.children { visit(child, parents: path) }
            }
        }
        for root in roots { visit(root, parents: []) }
        return result
    }

    /// A shortcut as shown in menus: modifiers in the order ⌃⌥⇧⌘, then the key. Empty when there is no key.
    public static func shortcutText(key: String, command: Bool, option: Bool, shift: Bool, control: Bool) -> String {
        guard !key.isEmpty else { return "" }
        let special: [String: String] = [
            "\u{1B}": "⎋", "\r": "↩", "\t": "⇥", "\u{7F}": "⌫", "\u{8}": "⌫",
            "\u{F700}": "↑", "\u{F701}": "↓", "\u{F702}": "←", "\u{F703}": "→", " ": "Space",
        ]
        var text = ""
        if control { text += "⌃" }
        if option { text += "⌥" }
        if shift { text += "⇧" }
        if command { text += "⌘" }
        return text + (special[key] ?? key.uppercased())
    }
}
