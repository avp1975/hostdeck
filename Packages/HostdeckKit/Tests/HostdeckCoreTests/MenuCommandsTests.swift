import Foundation
import Testing
@testable import HostdeckCore

@Suite(.english) struct MenuCommandsTests {
    private func item(_ title: String, _ index: Int, shortcut: String? = nil, enabled: Bool = true,
                      hidden: Bool = false, action: Bool = true) -> MenuNode {
        MenuNode(title: title, shortcut: shortcut, isEnabled: enabled, isHidden: hidden, isSeparator: false,
                 hasAction: action, children: [], indexPath: [index])
    }

    private func menu(_ title: String, _ index: Int, _ children: [MenuNode]) -> MenuNode {
        MenuNode(title: title, shortcut: nil, isEnabled: true, isHidden: false, isSeparator: false,
                 hasAction: false, children: children, indexPath: [index])
    }

    private var separator: MenuNode {
        MenuNode(title: "", shortcut: nil, isEnabled: true, isHidden: false, isSeparator: true,
                 hasAction: false, children: [], indexPath: [9, 9])
    }

    @Test func submenuItemsGetPath() {
        let tree = [menu("File", 1, [item("New Server…", 0, shortcut: "⇧⌘N")])]
        let commands = MenuCommands.flatten(tree, excluding: [])
        #expect(commands == [MenuCommand(path: ["File", "New Server…"], shortcut: "⇧⌘N", indexPath: [0])])
        #expect(commands.first?.title == "File › New Server…")
        #expect(commands.first?.id == [0])
    }

    @Test func skipsSeparatorsHiddenDisabledAndActionless() {
        let tree = [menu("File", 1, [
            separator,
            item("Hidden", 1, hidden: true),
            item("Disabled", 2, enabled: false),
            item("Actionless", 3, action: false),
            item("Open", 4),
        ])]
        let commands = MenuCommands.flatten(tree, excluding: [])
        #expect(commands.map(\.path) == [["File", "Open"]])
    }

    @Test func excludedPathDropsSubtree() {
        let tree = [menu("Terminal", 1, [
            menu("Snippets", 0, [item("Deploy", 0), item("Restart", 1)]),
            item("Clear", 1),
        ])]
        let commands = MenuCommands.flatten(tree, excluding: [["Terminal", "Snippets"]])
        #expect(commands.map(\.path) == [["Terminal", "Clear"]])
    }

    @Test func nestedSubmenuPathIncludesEveryTitle() {
        let tree = [menu("Terminal", 1, [menu("Snippets", 0, [item("Deploy", 0)])])]
        #expect(MenuCommands.flatten(tree, excluding: []).map(\.path) == [["Terminal", "Snippets", "Deploy"]])
    }

    @Test func excludedItem() {
        let tree = [menu("File", 1, [item("Search Everywhere…", 0), item("Open", 1)])]
        let commands = MenuCommands.flatten(tree, excluding: [["File", "Search Everywhere…"]])
        #expect(commands.map(\.path) == [["File", "Open"]])
    }

    @Test func keepsMenuOrder() {
        let tree = [
            menu("File", 1, [item("B", 0), item("A", 1)]),
            menu("Edit", 2, [item("C", 0)]),
        ]
        #expect(MenuCommands.flatten(tree, excluding: []).map(\.path.last) == ["B", "A", "C"])
    }

    @Test func shortcutTextOrder() {
        #expect(MenuCommands.shortcutText(key: "n", command: true, option: false, shift: true, control: false) == "⇧⌘N")
        #expect(MenuCommands.shortcutText(key: ",", command: true, option: false, shift: false, control: false) == "⌘,")
        #expect(MenuCommands.shortcutText(key: "\r", command: true, option: false, shift: true, control: false) == "⇧⌘↩")
        #expect(MenuCommands.shortcutText(key: "a", command: true, option: true, shift: true, control: true) == "⌃⌥⇧⌘A")
    }

    @Test func shortcutTextSpecialKeys() {
        func text(_ key: String) -> String {
            MenuCommands.shortcutText(key: key, command: true, option: false, shift: false, control: false)
        }
        #expect(text("\u{1B}") == "⌘⎋")
        #expect(text("\t") == "⌘⇥")
        #expect(text("\u{7F}") == "⌘⌫")
        #expect(text("\u{8}") == "⌘⌫")
        #expect(text("\u{F700}") == "⌘↑")
        #expect(text("\u{F701}") == "⌘↓")
        #expect(text("\u{F702}") == "⌘←")
        #expect(text("\u{F703}") == "⌘→")
        #expect(text(" ") == "⌘Space")
    }

    @Test func emptyKeyMeansNoShortcut() {
        #expect(MenuCommands.shortcutText(key: "", command: true, option: false, shift: false, control: false) == "")
    }
}
