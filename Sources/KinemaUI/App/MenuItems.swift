// OWNER: App workstream (A1). The app's one way to make a context-menu item that runs a closure (the
// timeline's and the project panel's menus both use it).
import AppKit

/// A menu item that runs a closure (its target, kept alive by the item, holds the closure).
@MainActor
func menuItem(_ title: String, key: String = "", modifiers: NSEvent.ModifierFlags = [], enabled: Bool = true, state: Bool = false,
              _ handler: @escaping () -> Void) -> NSMenuItem {
    let action = MenuAction(handler)
    let item = NSMenuItem(title: title, action: #selector(MenuAction.run), keyEquivalent: key)
    item.keyEquivalentModifierMask = modifiers
    item.target = action
    item.representedObject = action
    item.isEnabled = enabled
    item.state = state ? .on : .off
    return item
}

@MainActor
final class MenuAction: NSObject {
    private let handler: () -> Void
    init(_ handler: @escaping () -> Void) { self.handler = handler }
    @objc func run() { handler() }
}
