import Foundation

/// An agent's question, answered by voice: what Voice Mode reads out, and which option a
/// spoken answer picks.
public enum PromptVoice {
    public enum Answer: Equatable, Sendable {
        /// The option, and the words to send with it ("No, use pnpm"): typed into the option when
        /// it takes words, otherwise into the agent's input once the menu has closed.
        case option(Int, text: String?)
        /// "Repeat", "what were the options": read the question again.
        case repeatQuestion
        case unknown
    }

    /// The question, the first line of what it is about, the options by number and how to answer.
    public static func spoken(_ prompt: TerminalPrompt) -> String {
        var lines = [sentence(prompt.question)]
        if let about = about(prompt.detail) { lines.append(about) }
        for (index, option) in prompt.options.enumerated() {
            lines.append("\(index + 1): \(sentence(clip(shortPaths(label(option)), words: 12)))")
        }
        lines.append(hasYesAndNo(prompt) ? "Say yes, no, or a number." : "Say a number.")
        return lines.joined(separator: "\n")
    }

    /// What the question is about, so nothing is approved unheard: the kind ("Bash command"),
    /// what it does and the command itself, up to three lines. Environment lines, diff lines
    /// and bare (wrapped) paths are left out.
    static func about(_ detail: String?) -> String? {
        var said: [String] = []
        for raw in (detail ?? "").split(separator: "\n") {
            var line = raw.trimmingCharacters(in: .whitespaces)
            let barePath = !line.contains(" ") && line.contains("/")
            if line.isEmpty || barePath || line.hasPrefix("Environment:") || line == "Destination:"
                || line.range(of: #"^\d+ [+-]"#, options: .regularExpression) != nil { continue }
            if line.hasPrefix("$ ") { line = "Command: " + line.dropFirst(2) }
            said.append(sentence(clip(shortPaths(line), words: 20)))
            if said.count == 3 { break }
        }
        return said.isEmpty ? nil : said.joined(separator: " ")
    }

    /// The option's label without a trailing key hint such as "(esc)".
    public static func label(_ option: TerminalPrompt.Option) -> String {
        option.label.replacingOccurrences(of: #"\s*\([^()]{1,15}\)$"#, with: "", options: .regularExpression)
    }

    public static func answer(_ phrase: String, to prompt: TerminalPrompt) -> Answer {
        let words = normalized(phrase)
        guard !words.isEmpty else { return .unknown }
        let said = words.joined(separator: " ")
        let labels = prompt.options.map { normalized(label($0)).joined(separator: " ") }

        if repeats.contains(said) { return .repeatQuestion }
        if let number = number(in: words), prompt.options.indices.contains(number) { return .option(number, text: nil) }
        if let exact = labels.firstIndex(of: said) { return .option(exact, text: nil) }

        if yesWords.contains(words[0]), words.dropFirst().allSatisfy(filler.contains),
           let yes = labels.firstIndex(where: { $0 == "yes" }) ?? labels.firstIndex(where: { $0.hasPrefix("yes") }) {
            return .option(yes, text: nil)
        }
        if noWords.contains(words[0]), let no = labels.firstIndex(where: { $0 == "no" || $0.hasPrefix("no ") }) {
            let rest = words.dropFirst().allSatisfy(filler.contains) ? nil : text(after: words[0], in: phrase)
            // Claude's plain "No" also leaves the agent asking what to do instead: the words go there.
            return .option(no, text: rest)
        }
        if words.count >= 2 {
            let matching = labels.indices.filter { labels[$0].hasPrefix(said) }
            if matching.count == 1 { return .option(matching[0], text: nil) }
        }
        // "Wait", "cancel", "never mind": not an answer to type in.
        if let typed = prompt.options.firstIndex(where: \.typesInPlace), !words.allSatisfy(control.contains) {
            return .option(typed, text: phrase.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return .unknown
    }

    // MARK: - Words

    private static let yesWords: Set<String> = ["yes", "yeah", "yep", "yup", "sure", "ok", "okay", "approve", "approved", "proceed", "allow"]
    private static let noWords: Set<String> = ["no", "nope", "nah", "deny", "reject", "don't"]
    private static let filler: Set<String> = ["please", "thanks", "thank", "you", "go", "ahead", "do", "it", "that's", "fine", "sure", "yes", "no", "okay", "ok"]
    private static let control: Set<String> = [
        "stop", "wait", "skip", "enough", "pause", "quiet", "shush", "cancel", "never", "mind", "hold", "on",
        "read", "more", "um", "uh", "hmm", "a", "second", "sec", "okay", "ok", "please",
    ]
    private static let repeats: Set<String> = [
        "repeat", "repeat that", "repeat it", "say again", "say that again", "again", "read it again",
        "read again", "what", "what are the options", "what were the options", "options",
    ]
    private static let ordinals = [
        "one": 1, "two": 2, "to": 2, "too": 2, "three": 3, "four": 4, "for": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9,
        "first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5, "sixth": 6, "seventh": 7, "eighth": 8, "ninth": 9,
    ]

    /// "2", "option two", "number 2", "the second one", "choose three": the option's index.
    private static func number(in words: [String]) -> Int? {
        let lead: Set<String> = ["option", "number", "choice", "the", "choose", "pick", "select", "go", "with"]
        let tail: Set<String> = ["one", "option", "please"]
        var rest = words[...]
        while let first = rest.first, lead.contains(first), rest.count > 1 { rest = rest.dropFirst() }
        guard let first = rest.first else { return nil }
        let value = Int(first) ?? ordinals[first]
        // "one" alone is a number; after a number, "one" is "the second one".
        guard let value, rest.dropFirst().allSatisfy(tail.contains) else { return nil }
        // "to" and "for" only count as numbers when introduced: "option to", not "to".
        if ["to", "too", "for"].contains(first), rest.startIndex == words.startIndex { return nil }
        return value - 1
    }

    private static func normalized(_ text: String) -> [String] {
        text.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .split { !($0.isLetter || $0.isNumber || $0 == "'") }
            .map(String.init)
    }

    /// What follows the first word, as said: "No, use pnpm instead." → "use pnpm instead."
    private static func text(after word: String, in phrase: String) -> String? {
        let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = trimmed.range(of: word, options: [.caseInsensitive, .anchored]) else { return nil }
        let rest = trimmed[range.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: ",.;:!- ").union(.whitespaces))
        return rest.isEmpty ? nil : rest
    }

    private static func hasYesAndNo(_ prompt: TerminalPrompt) -> Bool {
        let labels = prompt.options.map { normalized(label($0)).first ?? "" }
        return labels.contains("yes") && labels.contains("no")
    }

    private static func sentence(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard let last = trimmed.last, !".?!:".contains(last) else { return trimmed }
        return trimmed + "."
    }

    /// A long path said as its last part: "/private/tmp/…/promptlab" → "promptlab".
    private static func shortPaths(_ text: String) -> String {
        text.split(separator: " ", omittingEmptySubsequences: false).map { word in
            guard word.count > 20, word.contains("/"),
                  let last = word.split(separator: "/").last(where: { !$0.isEmpty }) else { return String(word) }
            return String(last)
        }.joined(separator: " ")
    }

    private static func clip(_ text: String, words limit: Int) -> String {
        let words = text.split(separator: " ")
        return words.count <= limit ? text : words.prefix(limit).joined(separator: " ") + "…"
    }
}
