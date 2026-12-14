// OWNER: App workstream (W7). Kinema has single-key shortcuts as Premiere does (Space, I, O, M, J, K, L, the
// tools). AppKit offers every key press to the menu bar before the focused view, so while a text field is
// being typed in, plain keys go straight to it instead (pattern from Spectra's TypingKeys). It also tracks K
// held down, so J and L step frames while K is held.
import AppKit

@MainActor
enum TypingKeys {
    private static var monitor: Any?
    /// Told when K goes down or up (outside text fields).
    static var onKHeld: ((Bool) -> Void)?

    static func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { event in handle(event) }
    }

    /// Delivers a plain key press to the text field being typed in (returning nil so menus never see it);
    /// anything else passes through unchanged.
    static func handle(_ event: NSEvent) -> NSEvent? {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let window = event.window ?? NSApp.keyWindow
        let typing = window?.firstResponder.map(isTextInput) ?? false
        if event.keyCode == 40, !typing, mods.isDisjoint(with: [.command, .control, .option]) {
            if event.type == .keyDown, !event.isARepeat { onKHeld?(true) } else if event.type == .keyUp { onKHeld?(false) }
        }
        guard event.type == .keyDown, mods.isDisjoint(with: [.command, .control]), typing, let responder = window?.firstResponder else { return event }
        responder.keyDown(with: event)
        return nil
    }

    static func isTextInput(_ responder: NSResponder) -> Bool {
        if let text = responder as? NSTextView { return text.isEditable }
        if let field = responder as? NSTextField { return field.isEditable }
        return false
    }
}
