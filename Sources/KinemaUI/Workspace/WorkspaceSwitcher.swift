// OWNER: App workstream (W7). The workspace presets in the toolbar: Editing, Color, Audio, Effects. The
// chosen one reads in the foreground colour on a tinted pill; the others recede.
import SwiftUI

struct WorkspaceSwitcher: View {
    @Bindable var state: WorkspaceState
    var choose: (WorkspacePreset) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(WorkspacePreset.allCases.enumerated()), id: \.element) { index, preset in
                Button { choose(preset) } label: {
                    Text(preset.title)
                        .font(Theme.textButton)
                        .foregroundStyle(state.preset == preset ? Theme.fg : Theme.muted)
                        .padding(.horizontal, Theme.space3)
                        .frame(height: 24)
                        .background(Capsule().fill(state.preset == preset ? Theme.pressedTint : .clear))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("\(preset.title) workspace (⌥⇧\(index + 1))")
                .accessibilityAddTraits(state.preset == preset ? .isSelected : [])
            }
        }
        .padding(2)
        .background(Capsule().strokeBorder(Theme.line, lineWidth: 1))
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Workspace")
    }
}
