import AppKit
import HostdeckCore
import SwiftUI

/// The search palette over the main window: a field over grouped results (servers, tabs, recent
/// folders, snippets and menu commands), the window dimmed around it. ↑/↓ choose a row, ↩ opens
/// it, ⌥↩ in a new tab, Esc closes; a click beside the panel closes it too.
struct PaletteView: View {
    let input: PaletteInput
    @Environment(AppModel.self) private var model
    @State private var query = ""
    @State private var selection: String?
    @State private var resultsHeight: CGFloat = 0

    private static let width: CGFloat = 680
    private static let top: CGFloat = 96
    /// Space kept below the panel: with `top`, the panel never comes closer than 160 pt to the
    /// window's height.
    private static let bottom: CGFloat = 64

    private var sections: [PaletteSection] { Palette.results(for: query, in: input) }

    var body: some View {
        let sections = sections
        ZStack(alignment: .top) {
            Color.black.opacity(0.15)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { model.hidePalette() }
                .accessibilityHidden(true)
            panel(sections)
                .frame(maxWidth: Self.width)
                .padding(.horizontal, 20)
                .padding(.top, Self.top)
                .padding(.bottom, Self.bottom)
        }
        .onAppear { selection = Self.selectable(in: sections).first?.id }
        .onChange(of: query) {
            model.palettePassword.dropIfTargetChanged(query: query)
            selection = Self.selectable(in: self.sections).first?.id
        }
    }

    private func panel(_ sections: [PaletteSection]) -> some View {
        VStack(spacing: 0) {
            SearchField(
                text: $query, placeholder: String(localized: "Search Everywhere"),
                onMove: { move($0, in: sections) },
                onSubmit: { option in
                    if let item = Self.selectable(in: sections).first(where: { $0.id == selection }) {
                        choose(item, newTab: option)
                    }
                },
                onCancel: { model.hidePalette() },
                sanitize: { model.palettePassword.sanitize($0) },
                isProminent: true)
                .padding(12)
            Divider()
            results(sections)
            Divider()
            footer(sections)
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.separator))
        .shadow(color: .black.opacity(0.25), radius: 24, y: 8)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityLabel("Search Everywhere")
    }

    // MARK: Results

    @ViewBuilder
    private func results(_ sections: [PaletteSection]) -> some View {
        if sections.isEmpty {
            Text(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                 ? String(localized: "Type a server name, a folder, a snippet or a menu command — or user@host to connect")
                 : String(localized: "Nothing found"))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(24)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(sections) { section in
                            Text(section.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 10)
                                .padding(.top, 10)
                                .padding(.bottom, 4)
                                .accessibilityAddTraits(.isHeader)
                            ForEach(section.items) { item in
                                row(item, section: section)
                                    .id(item.id)
                            }
                        }
                    }
                    .padding(6)
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { resultsHeight = $0 }
                }
                // As tall as the rows, up to what the window leaves; then they scroll.
                .frame(maxHeight: resultsHeight)
                .onChange(of: selection) {
                    guard let selection else { return }
                    proxy.scrollTo(selection)
                }
            }
        }
    }

    private func row(_ item: PaletteItem, section: PaletteSection) -> some View {
        let isSelected = item.id == selection && item.action != nil
        let secondary: AnyShapeStyle = isSelected ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.secondary)
        let title = Self.title(of: item)
        return HStack(spacing: 8) {
            if let state = item.tabState {
                SessionStatusIcon(state: state)
                    .accessibilityHidden(true)
            }
            Text(Self.highlighted(title, item.titleRanges))
                .foregroundStyle(item.action == nil ? secondary : isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                .lineLimit(1)
                .layoutPriority(1)
            if !item.detail.isEmpty {
                Text(Self.highlighted(item.detail, item.detailRanges))
                    .font(item.isMonospacedDetail ? .callout.monospaced() : .callout)
                    .foregroundStyle(secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 12)
            if !item.trailing.isEmpty {
                Text(verbatim: item.trailing)
                    .font(.callout)
                    .foregroundStyle(secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(isSelected ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .onTapGesture {
            guard item.action != nil else { return }
            choose(item, newTab: NSEvent.modifierFlags.contains(.option))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: [title, item.detail, section.title].filter { !$0.isEmpty }.joined(separator: ", ")))
        .accessibilityAddTraits(Self.traits(of: item, selected: isSelected))
        .accessibilityAction { if item.action != nil { choose(item, newTab: false) } }
    }

    private func footer(_ sections: [PaletteSection]) -> some View {
        HStack {
            Text("↑↓ choose · ↩ open · ⌥↩ new tab · esc close")
            Spacer(minLength: 12)
            Text("\(sections.reduce(0) { $0 + $1.items.count }) results")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
    }

    // MARK: Choosing

    private func move(_ delta: Int, in sections: [PaletteSection]) {
        let ids = Self.selectable(in: sections).map(\.id)
        guard !ids.isEmpty else { return }
        let current = selection.flatMap { ids.firstIndex(of: $0) }
        let next = current.map { min(max($0 + delta, 0), ids.count - 1) } ?? (delta > 0 ? 0 : ids.count - 1)
        selection = ids[next]
    }

    private func choose(_ item: PaletteItem, newTab: Bool) {
        guard let action = item.action else { return }
        model.perform(action, newTab: newTab)
    }

    /// The rows that can be chosen, in display order across the groups.
    private static func selectable(in sections: [PaletteSection]) -> [PaletteItem] {
        sections.flatMap(\.items).filter { $0.action != nil }
    }

    /// A snippet without a name is shown as the snippet list shows it.
    private static func title(of item: PaletteItem) -> String {
        guard item.title.isEmpty, case .runSnippet? = item.action else { return item.title }
        return String(localized: "Untitled Snippet")
    }

    private static func traits(of item: PaletteItem, selected: Bool) -> AccessibilityTraits {
        guard item.action != nil else { return [] }
        return selected ? [.isButton, .isSelected] : .isButton
    }

    /// `text` with the characters at `ranges` (character offsets) in bold, in the text's own font.
    private static func highlighted(_ text: String, _ ranges: [Range<Int>]) -> AttributedString {
        var result = AttributedString(text)
        let count = text.count
        for range in ranges {
            let lower = min(max(range.lowerBound, 0), count), upper = min(max(range.upperBound, lower), count)
            guard lower < upper else { continue }
            let start = result.characters.index(result.startIndex, offsetBy: lower)
            let end = result.characters.index(start, offsetBy: upper - lower)
            result[start..<end].inlinePresentationIntent = .stronglyEmphasized
        }
        return result
    }
}
