import AppKit
import HostdeckCore

/// The app's main menu as the search palette sees it: its performable items, read afresh each
/// time (titles, shortcuts and enabled state as the menu has them now, in the UI language), and
/// performing one of them as a click in the menu would.
@MainActor
enum MainMenuReader {
    /// The enabled, visible items with an action, depth-first in menu order. Left out: the
    /// system's own lists (Services, the window list in Window, the Help search field), the
    /// Connections menu and the Snippets submenu (the palette has its own groups for tabs and
    /// snippets) and "Search Everywhere…" itself.
    static func commands() -> [MenuCommand] {
        guard let mainMenu = NSApp.mainMenu else { return [] }
        mainMenu.update()
        let roots = nodes(in: mainMenu, at: [])
        let searchEverywhere = String(localized: "Search Everywhere…")
        var excluded: Set<[String]> = [
            [String(localized: "Connections")],
            [String(localized: "Terminal"), String(localized: "Snippets")],
        ]
        // The File menu's title comes from the system, so its item is found by where it is.
        for root in roots where root.children.contains(where: { $0.title == searchEverywhere }) {
            excluded.insert([root.title, searchEverywhere])
        }
        return MenuCommands.flatten(roots, excluding: excluded)
    }

    /// Performs the item on the next main-queue turn (after the palette is gone), if the menu
    /// still has it at the same place and it is still enabled.
    static func perform(_ command: MenuCommand) {
        DispatchQueue.main.async {
            guard let place = locate(command.indexPath) else { return }
            let item = place.menu.items[place.index]
            guard title(of: item) == command.path.last, item.isEnabled, !item.isHidden else { return }
            place.menu.performActionForItem(at: place.index)
        }
    }

    // MARK: Reading

    private static func nodes(in menu: NSMenu, at indexPath: [Int]) -> [MenuNode] {
        menu.items.enumerated().compactMap { index, item in
            guard !isSkipped(item, in: menu) else { return nil }
            return node(item, at: indexPath + [index])
        }
    }

    private static func node(_ item: NSMenuItem, at indexPath: [Int]) -> MenuNode {
        var children: [MenuNode] = []
        if let submenu = item.submenu {
            submenu.update()
            children = nodes(in: submenu, at: indexPath)
        }
        return MenuNode(
            title: title(of: item), shortcut: shortcut(of: item), isEnabled: item.isEnabled,
            isHidden: item.isHidden, isSeparator: item.isSeparatorItem,
            hasAction: item.submenu == nil && item.action != nil, children: children, indexPath: indexPath)
    }

    /// The system's lists and controls, and the Option-key variants of other items (they would
    /// show up twice).
    private static func isSkipped(_ item: NSMenuItem, in menu: NSMenu) -> Bool {
        if let submenu = item.submenu, submenu === NSApp.servicesMenu { return true }
        if menu === NSApp.windowsMenu, item.action == #selector(NSWindow.makeKeyAndOrderFront(_:)) { return true }
        return item.view != nil || item.isAlternate
    }

    /// A top-level item shows its submenu's title in the menu bar.
    private static func title(of item: NSMenuItem) -> String {
        item.title.isEmpty ? item.submenu?.title ?? "" : item.title
    }

    private static func shortcut(of item: NSMenuItem) -> String? {
        let key = item.keyEquivalent
        let modifiers = item.keyEquivalentModifierMask
        // An upper-case key equivalent implies Shift.
        let impliedShift = key.count == 1 && key != key.lowercased()
        let text = MenuCommands.shortcutText(
            key: key, command: modifiers.contains(.command), option: modifiers.contains(.option),
            shift: modifiers.contains(.shift) || impliedShift, control: modifiers.contains(.control))
        return text.isEmpty ? nil : text
    }

    // MARK: Performing

    /// Each menu on the way is brought up to date before its items are looked at: by its delegate
    /// too, as before the menu opens. An item that was off only because the palette was shown
    /// ("Filter Files") is on by now, and SwiftUI may not have told the menu yet.
    private static func locate(_ indexPath: [Int]) -> (menu: NSMenu, index: Int)? {
        guard var menu = NSApp.mainMenu, let last = indexPath.last else { return nil }
        refresh(menu)
        for index in indexPath.dropLast() {
            guard menu.items.indices.contains(index), let submenu = menu.items[index].submenu else { return nil }
            menu = submenu
            refresh(menu)
        }
        guard menu.items.indices.contains(last) else { return nil }
        return (menu, last)
    }

    private static func refresh(_ menu: NSMenu) {
        menu.delegate?.menuNeedsUpdate?(menu)
        menu.update()
    }
}
