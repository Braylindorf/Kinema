// OWNER: App workstream (W7). The chrome every panel shares: the title row with tabs, icon buttons, the
// native search field, and section headers. Calm neutral surfaces; the focused panel's title reads in the
// foreground colour with an accent underline, the others recede.
import AppKit
import SwiftUI

/// A panel's title row: tabs or a title on the left, the panel's few controls on the right.
struct PanelHeader<Leading: View, Trailing: View>: View {
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: Theme.space2) {
            leading
            Spacer(minLength: Theme.space2)
            trailing
        }
        .padding(.horizontal, Theme.space2)
        .frame(height: Theme.panelHeaderHeight)
        .background(Theme.surface)
        .overlay(alignment: .bottom) { HLine() }
    }
}

/// A tab in a panel header. The selected tab reads in the foreground colour; the panel with keyboard
/// focus underlines it in the accent colour.
struct PanelTab: View {
    var title: String
    var isSelected: Bool
    var isFocused: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(Theme.textHeading)
                .foregroundStyle(isSelected ? Theme.fg : Theme.muted)
                .padding(.horizontal, Theme.space2)
                .frame(height: Theme.panelHeaderHeight)
                .overlay(alignment: .bottom) {
                    Rectangle()
                        .fill(isSelected ? (isFocused ? Theme.accent : Theme.lineStrong) : .clear)
                        .frame(height: 2)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// A panel's title when it has no tabs: the panel name, then what it shows, quieter.
struct PanelTitle: View {
    var title: String
    var detail: String?
    var isFocused: Bool

    var body: some View {
        HStack(spacing: Theme.space2) {
            Text(title)
                .font(Theme.textHeading)
                .foregroundStyle(isFocused ? Theme.fg : Theme.muted)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(isFocused ? Theme.accent : .clear).frame(height: 2).offset(y: Theme.space2 + 1)
                }
            if let detail, !detail.isEmpty {
                Text(detail).font(Theme.textBody).foregroundStyle(Theme.muted).lineLimit(1).truncationMode(.middle)
            }
        }
        .padding(.leading, Theme.space2)
    }
}

/// An icon-only button with its tooltip (and its accessibility label) saying what it does.
struct IconButton: View {
    var symbol: String
    var help: String
    var isSelected = false
    var size: CGFloat = Theme.hitMin
    var disabledReason: String? = nil
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: Theme.iconMedium, weight: .regular))
        }
        .buttonStyle(KinemaIconButtonStyle(isSelected: isSelected, size: size))
        .help(disabledReason ?? help)
        .disabled(disabledReason != nil)
        .accessibilityLabel(help)
    }
}

/// The system search field (it brings its own clear button, recents and focus ring).
struct SearchField: NSViewRepresentable {
    @Binding var text: String
    var prompt: String
    /// Bumping this number moves keyboard focus into the field.
    var focusRequest = 0

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = prompt
        field.controlSize = .regular
        field.font = Theme.nsBodyFont
        field.sendsSearchStringImmediately = true
        field.delegate = context.coordinator
        field.setAccessibilityLabel(prompt)
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        if field.stringValue != text { field.stringValue = text }
        if context.coordinator.lastFocusRequest != focusRequest {
            context.coordinator.lastFocusRequest = focusRequest
            DispatchQueue.main.async { field.window?.makeFirstResponder(field) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text, focusRequest: focusRequest) }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var text: Binding<String>
        var lastFocusRequest: Int
        init(text: Binding<String>, focusRequest: Int) {
            self.text = text
            lastFocusRequest = focusRequest
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            text.wrappedValue = field.stringValue
        }
    }
}

/// A collapsible section's header row: chevron, title, then trailing controls.
struct SectionHeader<Trailing: View>: View {
    var title: String
    @Binding var isExpanded: Bool
    var isDimmed = false
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: Theme.space1) {
            Button {
                withAnimation(Theme.ease(Theme.dur1)) { isExpanded.toggle() }
            } label: {
                HStack(spacing: Theme.space1) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .foregroundStyle(Theme.muted)
                        .frame(width: Theme.space4)
                    Text(title)
                        .font(Theme.textHeading)
                        .foregroundStyle(isDimmed ? Theme.muted : Theme.fg)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(title), \(isExpanded ? "expanded" : "collapsed")")
            trailing
        }
        .padding(.horizontal, Theme.space2)
        .frame(height: Theme.rowHeight)
    }
}

/// A quiet empty state: what to do, and the shortcut that does it.
struct EmptyState: View {
    var symbol: String
    var title: String
    var detail: String

    var body: some View {
        VStack(spacing: Theme.space2) {
            Image(systemName: symbol).font(.system(size: 22, weight: .light)).foregroundStyle(Theme.muted)
            Text(title).font(Theme.textHeading).foregroundStyle(Theme.fg)
            Text(detail).font(Theme.textBody).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
        }
        .padding(Theme.space5)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
