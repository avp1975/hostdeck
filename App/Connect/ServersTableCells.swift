import AppKit

/// Cell views of the servers table (`ServersTable`).
@MainActor enum ServersTableCells {
    @MainActor enum Style {
        static let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        static let groupFont = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        static let headerFont = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)

        static func symbol(_ name: String, _ description: String? = nil, size: CGFloat = 13) -> NSImage? {
            NSImage(systemSymbolName: name, accessibilityDescription: description)?
                .withSymbolConfiguration(.init(pointSize: size, weight: .regular))
        }

        static let server = symbol("server.rack")
        static let folder = symbol("folder")
        static let quick = symbol("arrow.right.circle")
        static let needsUser = symbol("person.crop.circle.badge.questionmark")
        static let connectedDot = symbol("circle.fill", String(localized: "Connected"), size: 7)
    }

    /// The "Name" cell: a green dot for a server with an open tab, the icon, the name and, for a
    /// search result, its group path in grey. The dot has its own slot, so names line up.
    final class NameCell: NSTableCellView {
        let dot = NSImageView()
        let detail = ServersTableCells.label()
        private var iconTint: NSColor?

        init() {
            super.init(frame: .zero)
            let icon = NSImageView()
            icon.imageScaling = .scaleProportionallyDown
            // Decoration: the row's text says what it is.
            icon.setAccessibilityElement(false)
            let field = ServersTableCells.label()
            // The name keeps its width; a group path after it is cut first.
            field.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
            field.setContentHuggingPriority(.defaultHigh, for: .horizontal)
            dot.image = Style.connectedDot
            dot.contentTintColor = .systemGreen
            dot.toolTip = String(localized: "Connected")
            detail.textColor = .secondaryLabelColor
            for view in [dot, icon, field, detail] {
                view.translatesAutoresizingMaskIntoConstraints = false
                addSubview(view)
            }
            imageView = icon
            textField = field
            NSLayoutConstraint.activate([
                dot.leadingAnchor.constraint(equalTo: leadingAnchor),
                dot.widthAnchor.constraint(equalToConstant: 10),
                dot.centerYAnchor.constraint(equalTo: centerYAnchor),
                icon.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 2),
                icon.centerYAnchor.constraint(equalTo: centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 18),
                icon.heightAnchor.constraint(equalToConstant: 16),
                field.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 5),
                field.centerYAnchor.constraint(equalTo: centerYAnchor),
                detail.leadingAnchor.constraint(equalTo: field.trailingAnchor, constant: 8),
                detail.centerYAnchor.constraint(equalTo: centerYAnchor),
                detail.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -2),
                field.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -2),
            ])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not used") }

        func configure(
            icon: NSImage?, tint: NSColor?, name: String, font: NSFont? = nil,
            nameColor: NSColor = .labelColor, detail: String? = nil, isConnected: Bool = false
        ) {
            imageView?.image = icon
            iconTint = tint
            applyTint()
            textField?.stringValue = name
            textField?.font = font ?? Style.font
            textField?.textColor = nameColor
            self.detail.stringValue = detail ?? ""
            self.detail.isHidden = detail == nil
            dot.isHidden = !isConnected
            toolTip = nil
            textField?.setAccessibilityLabel(nil)
        }

        /// A tinted icon turns white on a selected (blue) row, like the text next to it.
        override var backgroundStyle: NSView.BackgroundStyle {
            didSet { applyTint() }
        }

        private func applyTint() {
            imageView?.contentTintColor = backgroundStyle == .emphasized ? nil : iconTint
        }
    }

    /// A one-line text cell for the other columns.
    final class TextCell: NSTableCellView {
        init() {
            super.init(frame: .zero)
            let field = ServersTableCells.label()
            field.translatesAutoresizingMaskIntoConstraints = false
            addSubview(field)
            textField = field
            NSLayoutConstraint.activate([
                field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
                field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
                field.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not used") }

        func configure(_ text: String, color: NSColor = .labelColor) {
            textField?.stringValue = text
            textField?.textColor = color
            textField?.font = Style.font
        }
    }

    /// A section header ("Recent", "All Servers") across the whole row.
    final class HeaderCell: NSTableCellView {
        init() {
            super.init(frame: .zero)
            let field = ServersTableCells.label()
            field.font = Style.headerFont
            field.textColor = .secondaryLabelColor
            field.translatesAutoresizingMaskIntoConstraints = false
            addSubview(field)
            textField = field
            NSLayoutConstraint.activate([
                field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
                field.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
                field.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            ])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not used") }
    }

    static func label() -> NSTextField {
        let field = NSTextField(labelWithString: "")
        field.font = Style.font
        field.lineBreakMode = .byTruncatingTail
        field.cell?.usesSingleLineMode = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return field
    }
}
