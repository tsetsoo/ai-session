#if os(macOS)
import AppKit

/// Whether the app can restart by itself now without anyone losing something: nobody is using
/// the Mac, and no window holds text or a form that only exists on screen. Conversations and
/// shells run in tmux, so they don't count.
@MainActor
enum RestartSafety {
    /// Why not to restart now, for the log; nil when it is safe.
    static func reasonToWait(idleFor needed: TimeInterval, idle: TimeInterval = secondsSinceInput,
                             windows: [NSWindow]? = nil) -> String? {
        if idle < needed { return "the Mac is in use" }
        if NSApp.modalWindow != nil { return "a dialog is open" }
        let open = (windows ?? NSApp.windows).filter { $0.isVisible || $0.isMiniaturized }
        if open.contains(where: { $0.attachedSheet != nil }) { return "a sheet is open" }
        // Only the main window comes back where it was.
        if open.filter({ $0.canBecomeMain }).count > 1 { return "another window is open" }
        if open.contains(where: { $0.contentView.map(holdsText) ?? false }) { return "there is unsent text" }
        return nil
    }

    /// Since the last key press, click or pointer move, in any app.
    nonisolated static var secondsSinceInput: TimeInterval {
        // ~0 is kCGAnyInputEventType, which Swift doesn't import.
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    private static func holdsText(_ view: NSView) -> Bool {
        if let field = view as? NSTextField, field.isEditable, !field.stringValue.isEmpty { return true }
        if let text = view as? NSTextView, text.isEditable, !text.string.isEmpty { return true }
        return view.subviews.contains(where: holdsText)
    }
}
#endif
