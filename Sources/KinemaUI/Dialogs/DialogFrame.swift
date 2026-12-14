// OWNER: App workstream (W7). The frame every sheet shares: a title, the content, and Cancel / the primary
// action at the bottom right (Return and Escape do what they say). A primary action that can't run is flat
// and says why.
import SwiftUI

struct DialogFrame<Content: View>: View {
    var title: String
    var primary: String
    var disabledReason: String? = nil
    var width: CGFloat = 420
    var onCancel: () -> Void
    var onPrimary: () -> Void
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space4) {
            Text(title).font(Theme.textTitle).foregroundStyle(Theme.fg)
            content
            HStack(spacing: Theme.space2) {
                if let disabledReason {
                    Text(disabledReason).font(Theme.textLabel).foregroundStyle(Theme.muted).lineLimit(2)
                }
                Spacer()
                Button("Cancel", action: onCancel)
                    .buttonStyle(KinemaButtonStyle(.secondary))
                    .keyboardShortcut(.cancelAction)
                Button(primary, action: onPrimary)
                    .buttonStyle(KinemaButtonStyle(.primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(because: disabledReason)
            }
        }
        .padding(Theme.space5)
        .frame(width: width)
        .background(Theme.surface)
    }
}

/// A label and its control in a dialog form.
struct FormRow<Content: View>: View {
    var label: String
    var labelWidth: CGFloat = 110
    @ViewBuilder var content: Content

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.space3) {
            Text(label).font(Theme.textBody).foregroundStyle(Theme.muted).frame(width: labelWidth, alignment: .trailing)
            content
            Spacer(minLength: 0)
        }
    }
}

/// A quiet heading inside a dialog.
struct FormSection<Content: View>: View {
    var title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.space2) {
            Text(title).font(Theme.textHeading).foregroundStyle(Theme.fg)
            content
        }
    }
}
