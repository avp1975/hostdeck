import HostdeckCore
import SwiftUI

/// What a server said while signing in that no question window shows (`Session.serverMessage`),
/// under a line that tells whose words these are. Bounded in height; a longer text scrolls, and
/// the bounds cut a line in half, which shows that there is more.
struct ServerMessageView: View {
    let message: ServerMessage
    /// In the banner over the files: no box and about three lines.
    var isCompact = false

    private var title: String {
        if let name = message.jumpServer {
            String(localized: "Message from the jump server “\(name)”")
        } else {
            String(localized: "Message from the server")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: isCompact ? 2 : 6) {
            Text(title)
                .foregroundStyle(.secondary)
            if isCompact {
                text.frame(maxHeight: 56)
            } else {
                GroupBox {
                    text
                        .frame(maxHeight: 120)
                        .padding(4)
                }
                .frame(maxWidth: 440)
            }
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var text: some View {
        ServerTextView(text: message.text, label: title)
            .foregroundStyle(.primary)
    }
}

/// Text a server sent, as plain selectable text: no links, no markup. As tall as the text while
/// that fits, else it scrolls. Only then it is a Tab stop and takes the arrow keys, Page Up,
/// Page Down, Home and End, so that all of it can be read without a mouse or trackpad.
struct ServerTextView: View {
    let text: String
    /// What VoiceOver calls the scrolling text.
    let label: String
    /// A field's accessibility label says the same text, so VoiceOver skips it here. Not while it
    /// scrolls: it is a Tab stop then, and one that says nothing would leave a person lost.
    var isFieldLabel = false

    var body: some View {
        ViewThatFits(in: .vertical) {
            ServerText(text: text)
                .accessibilityHidden(isFieldLabel)
            ScrollingServerText(text: text, label: label)
        }
    }
}

struct ServerText: View {
    let text: String

    var body: some View {
        Text(verbatim: text)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ScrollingServerText: View {
    let text: String
    let label: String

    @State private var position = ScrollPosition(edge: .top)
    @State private var extent = Extent(offset: 0, visible: 0)
    @FocusState private var isFocused: Bool

    private struct Extent: Equatable {
        var offset: CGFloat
        var visible: CGFloat
    }

    private static let line: CGFloat = 16

    var body: some View {
        ScrollView {
            ServerText(text: text)
        }
        .scrollPosition($position)
        .onScrollGeometryChange(for: Extent.self) { geometry in
            Extent(offset: geometry.contentOffset.y, visible: geometry.containerSize.height)
        } action: { _, new in
            extent = new
        }
        .scrollIndicatorsFlash(onAppear: true)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: label))
        // `.edit`: a Tab stop also without "Keyboard navigation" in System Settings, like any
        // scrolling text.
        .focusable(interactions: .edit)
        .focused($isFocused)
        // Drawn here, around the box the text is in rather than tight around the text.
        .focusEffectDisabled()
        .overlay {
            if isFocused {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: 3)
                    .padding(-8)
                    .allowsHitTesting(false)
            }
        }
        .onKeyPress(keys: [.upArrow, .downArrow, .pageUp, .pageDown, .home, .end], phases: [.down, .repeat]) { press in
            switch press.key {
            case .upArrow: scroll(by: -Self.line)
            case .downArrow: scroll(by: Self.line)
            // A line of the last page stays in sight, to read on from.
            case .pageUp: scroll(by: Self.line - extent.visible)
            case .pageDown: scroll(by: extent.visible - Self.line)
            case .home: position.scrollTo(edge: .top)
            default: position.scrollTo(edge: .bottom)
            }
            return .handled
        }
    }

    private func scroll(by distance: CGFloat) {
        position.scrollTo(y: max(0, extent.offset + distance))
    }
}
