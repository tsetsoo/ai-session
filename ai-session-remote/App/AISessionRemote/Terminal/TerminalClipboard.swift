import Foundation

/// Text from an OSC 52 clipboard write.
///
/// SwiftTerm base64-decodes the sequence and passes the raw bytes here. A payload that is
/// not UTF-8 is rejected so it cannot clear the local pasteboard. Whether the write is
/// applied is `accepts`: a program in the pane must not rewrite the clipboard on its own.
enum TerminalClipboard {
    /// How long after the user's last key, click, scroll or touch a copy is still theirs.
    /// tmux answers a copy-mode selection within milliseconds.
    static let inputWindow: TimeInterval = 2
    static let maxBytes = 100_000

    static func pasteboardText(from content: Data) -> String? {
        String(data: content, encoding: .utf8)
    }

    /// An empty write is refused too: a program can no longer clear the clipboard.
    static func accepts(text: String, isFrontmost: Bool, secondsSinceUserInput: TimeInterval?) -> Bool {
        guard isFrontmost, let seconds = secondsSinceUserInput, seconds <= inputWindow else { return false }
        return !text.isEmpty && text.utf8.count <= maxBytes
    }

    /// Drops control characters except newline and tab, so a copied line can't carry escape
    /// sequences or a carriage return into whatever it is pasted into.
    static func sanitized(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter {
            $0 == "\n" || $0 == "\t" || ($0.value >= 0x20 && $0.value != 0x7f)
        }))
    }
}
