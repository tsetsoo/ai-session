import Foundation

/// The line an agent ends its reply with for Voice Mode to read, and the note that asks for it.
/// The note goes out with each message sent by voice; the chat shows neither.
public enum SpokenSummary {
    static let mark = "🔊"
    private static let noteStart = "(Voice Mode: "
    static let note = noteStart + "end your reply with one last line starting with \"\(mark) \", at most 30 words, "
        + "for me to hear: the outcome and anything you need from me. "
        + "Plain speech in my language, no code, paths or markdown.)"

    /// The agents that were tested to follow the note.
    public static func isSupported(tool: String) -> Bool { ["claude", "codex"].contains(tool) }

    /// `message` with the note. Unchanged when it is the agent's own command ("/compact", "!ls"),
    /// which would take the note as its argument.
    public static func asking(_ message: String) -> String {
        guard let first = message.first(where: { !$0.isWhitespace }), first != "/", first != "!" else { return message }
        return message + "\n\n" + note
    }

    /// A user message without the note, also one an app version with other wording added.
    static func withoutNote(_ message: String) -> String {
        guard message.contains(noteStart), let start = message.range(of: "\n\n" + noteStart, options: .backwards) else { return message }
        let tail = message[start.upperBound...]
        guard tail.contains(mark), tail.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(")"), !tail.contains("\n\n") else { return message }
        return String(message[..<start.lowerBound])
    }

    /// A reply without its spoken line, and that line. A reply that is nothing but the line keeps
    /// its words as the text. The line counts only at the very end and outside a code block.
    static func split(_ reply: String) -> (text: String, spoken: String?) {
        guard let end = reply.lastIndex(where: { !$0.isWhitespace }) else { return (reply, nil) }
        let start = reply[...end].lastIndex(where: \.isNewline).map(reply.index(after:)) ?? reply.startIndex
        let line = reply[start...end].trimmingCharacters(in: .whitespaces)
        guard line.hasPrefix(mark) else { return (reply, nil) }
        let words = line.dropFirst(mark.count).trimmingCharacters(in: .whitespaces)
        guard !words.isEmpty, case .text? = ChatMarkdown.blocks(reply).last else { return (reply, nil) }
        let body = reply[..<start]
        guard let bodyEnd = body.lastIndex(where: { !$0.isWhitespace }) else { return (words, words) }
        return (String(body[...bodyEnd]), words)
    }

    /// What Voice Mode reads for a reply: its spoken line, with the reply itself on "read more".
    /// Without one, the start of the reply.
    public static func brief(_ reply: ConversationMessage) -> SpokenBrief {
        guard let spoken = reply.spoken else { return SpokenText.brief(reply.text) }
        let line = SpokenText.brief(spoken)
        let body = reply.text == spoken ? nil : SpokenText.make(reply.text)
        let rest = [line.rest, body].compactMap { $0 }
        return SpokenBrief(text: line.text, rest: rest.isEmpty ? nil : rest.joined(separator: "\n\n"))
    }
}
