import Foundation

/// A Claude or Codex question read off the terminal screen: a numbered menu with one option
/// marked by the cursor (❯ or ›) under a question, and an Esc hint at the bottom
/// (below the menu, or on its last option in older Claude's boxed prompt).
/// Fixtures in `TerminalPromptFixtures` are real captures; parse nothing they don't justify.
public struct TerminalPrompt: Equatable, Sendable {
    public struct Option: Equatable, Sendable {
        public let label: String
        /// The indented line under an option (Claude's question descriptions).
        public let detail: String?
        /// Choosing it asks for words: "Type something", "No, and tell Codex what to do differently".
        public let needsText: Bool
        /// Claude's "Type something" takes the words while it is highlighted, before Enter.
        /// Other text options are chosen first and then ask for the words in the input box.
        public var typesInPlace: Bool { needsText && label.lowercased().hasPrefix("type something") }
    }

    public let question: String
    /// What the question is about: the command, file or diff summary above it.
    public let detail: String?
    public let options: [Option]
    /// The option the cursor is on now.
    public let selected: Int
    /// Tells two prompts apart, so an answer is only sent to the prompt it was meant for. The
    /// detail is in it: Claude asks "Do you want to proceed?" with the same options for every command.
    public var signature: String {
        ([question, detail ?? ""] + options.flatMap { [$0.label, $0.detail ?? ""] }).joined(separator: "\n")
    }

    /// The keys that choose option `index`: its number, which both tools act on at once and
    /// which is only text if the menu has already closed. Past 9 options, and with `enter` false
    /// (just highlighting it, for "Type something"), arrows from the current option instead.
    public func keys(toChoose index: Int, tool: String, enter: Bool = true) -> [UInt8] {
        if enter, index < 9 { return Array(String(index + 1).utf8) }
        let key: TerminalKey = index > selected ? .down : .up
        let moves = Array(repeating: key.bytes(tool: tool), count: abs(index - selected)).flatMap { $0 }
        return moves + (enter ? TerminalKey.enter.bytes(tool: tool) : [])
    }

    public static func parse(screen: [String]) -> TerminalPrompt? {
        // Ordinary terminal output is common. Check only the bottom rows until we see a menu.
        guard let hint = screen.lastIndex(where: {
            let line = clean($0)
            return !line.isEmpty && !isRule(line)
        }) else { return nil }
        let last = clean(screen[hint])
        let footer: Int
        let approvalLabels: Bool
        if last.hasSuffix("(esc)"), optionLine(last) != nil {
            footer = hint + 1
            approvalLabels = true
        } else {
            // At narrow widths, footer text itself can take up several rows.
            let tailStart = max(0, hint - 2)
            let tail = screen[tailStart...hint].map {
                clean($0).trimmingCharacters(in: .whitespaces).lowercased()
            }
            guard let start = tail.indices.first(where: { start in
                let text = tail[start...].joined(separator: " ")
                return text == "press enter to confirm or esc to cancel" || isFooter(text)
            }) else { return nil }
            footer = tailStart + start
            approvalLabels = !tail[start...].joined(separator: " ").contains("enter to select")
        }
        let lines = screen.map(clean)

        // Up from the hint to option 1: only options, their indented continuations, blanks and rules.
        var first: Int?
        var row = footer - 1
        while row >= 0 {
            let line = lines[row]
            if line.isEmpty || isRule(line) {
                row -= 1
                continue
            }
            if let option = optionLine(line) {
                if option.number == 1 { first = row; break }
            } else if indent(line) < 4 {
                return nil
            }
            row -= 1
        }
        guard let first else { return nil }

        let width = lines.map(\.count).max() ?? 0
        var parsed: [(number: Int, cursor: Bool, label: String, detail: String?, lastLine: String)] = []
        for line in lines[first..<footer] where !line.isEmpty && !isRule(line) {
            if let option = optionLine(line) {
                parsed.append((option.number, option.cursor, option.text, nil, line))
            } else if var last = parsed.popLast() {
                let text = line.trimmingCharacters(in: .whitespaces)
                if last.detail == nil, approvalLabels || reachesEdge(last.lastLine, width: width) {
                    // Approval choices wrap by word, sometimes well before the edge.
                    let joiner = last.label.hasSuffix("-") || last.label.hasSuffix("/") ? "" : " "
                    last.label += joiner + text
                } else {
                    last.detail = last.detail.map { $0 + " " + text } ?? text
                }
                last.lastLine = line
                parsed.append(last)
            }
        }
        guard parsed.count >= 2, parsed.map(\.number) == Array(1...parsed.count) else { return nil }
        let cursors = parsed.indices.filter { parsed[$0].cursor }
        guard cursors.count == 1 else { return nil }

        // The question block sits above the options, up to a rule, two blank lines or a transcript line.
        var block: [(text: String, atEdge: Bool)] = []
        row = first - 1
        while row >= 0, lines[row].isEmpty { row -= 1 }
        var blanks = 0
        while row >= 0 {
            let line = lines[row]
            if line.isEmpty {
                blanks += 1
                if blanks == 2 { break }
            } else {
                blanks = 0
                if isSolidRule(line) || startsTranscriptLine(line) { break }
                if !isRule(line) {
                    block.insert((line.trimmingCharacters(in: .whitespaces), reachesEdge(line, width: width)), at: 0)
                }
            }
            row -= 1
        }
        guard let questionIndex = block.firstIndex(where: {
            $0.text.hasPrefix("Would you like to ") || $0.text.hasPrefix("Do you want to ")
        }) ?? block.firstIndex(where: { $0.text.hasSuffix("?") }) else { return nil }
        var questionEnd = questionIndex
        if !block[questionIndex].text.hasSuffix("?") {
            guard let end = block.indices.dropFirst(questionIndex + 1).prefix(2).first(where: {
                block[$0].text.hasSuffix("?")
            }) else { return nil }
            questionEnd = end
        }
        // The tip, and the lines it wrapped onto at a narrow width, are not about this question.
        // A tip that merely ends near the edge is followed by a new sentence (the command's
        // description starts with a capital), which stays.
        var tip = Set<Int>()
        for index in block.indices where block[index].text.hasPrefix("Tip:") {
            var line = index
            tip.insert(line)
            while block[line].atEdge, line + 1 < block.count, line + 1 != questionIndex,
                  block[line + 1].text.first?.isUppercase != true {
                line += 1
                tip.insert(line)
            }
        }
        let detailLines = block.enumerated()
            .filter { !(questionIndex...questionEnd).contains($0.offset) && !tip.contains($0.offset) }
            .map(\.element.text)

        return TerminalPrompt(
            question: block[questionIndex...questionEnd].map(\.text).joined(separator: " "),
            detail: detailLines.isEmpty ? nil : detailLines.joined(separator: "\n"),
            options: parsed.map { Option(label: stripHint($0.label), detail: $0.detail, needsText: needsText(stripHint($0.label))) },
            selected: cursors[0]
        )
    }

    private static let footerHints: Set<String> = ["esc to cancel", "tab to amend", "enter to select", "↑/↓ to navigate"]

    /// Claude's key hints under a menu. Their order differs between its versions.
    private static func isFooter(_ text: String) -> Bool {
        let hints = text.components(separatedBy: " · ").map { $0.trimmingCharacters(in: .whitespaces) }
        guard hints.contains("esc to cancel"), let first = hints.first, footerHints.contains(first) else { return false }
        return hints.contains("enter to select") || hints.allSatisfy(footerHints.contains)
    }

    private static func clean(_ line: String) -> String {
        var line = line
        for box in ["│", "╭", "╮", "╰", "╯", "┌", "┐", "└", "┘"] { line = line.replacingOccurrences(of: box, with: " ") }
        while line.last?.isWhitespace == true { line.removeLast() }
        return line
    }

    /// Whether a line ran to (nearly) the pane's edge, so the line under it may continue it.
    /// `width` is the screen's longest line: Claude's full-width rules make that the pane's width.
    private static func reachesEdge(_ line: String, width: Int) -> Bool { line.count >= width - 4 }

    private static func indent(_ line: String) -> Int { line.prefix { $0 == " " }.count }

    private static func isRule(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return !trimmed.isEmpty && trimmed.allSatisfy { "─╌━═".contains($0) }
    }

    private static func isSolidRule(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return !trimmed.isEmpty && trimmed.allSatisfy { $0 == "─" }
    }

    private static func startsTranscriptLine(_ line: String) -> Bool {
        guard let first = line.trimmingCharacters(in: .whitespaces).first else { return false }
        return "•⏺✻⎿❯›■✗".contains(first)
    }

    private static let optionPattern = try! NSRegularExpression(pattern: #"^\s*([❯›>])?\s*(\d+)\.\s+(.*)$"#)

    private static func optionLine(_ line: String) -> (number: Int, cursor: Bool, text: String)? {
        let range = NSRange(line.startIndex..., in: line)
        guard let match = optionPattern.firstMatch(in: line, range: range),
              let numberRange = Range(match.range(at: 2), in: line),
              let textRange = Range(match.range(at: 3), in: line),
              let number = Int(line[numberRange])
        else { return nil }
        return (number, match.range(at: 1).location != NSNotFound, String(line[textRange]))
    }

    /// Drops a trailing shortcut hint such as "(esc)", "(y)" or "(shift+tab)".
    private static func stripHint(_ label: String) -> String {
        label.replacingOccurrences(of: #"\s*\((esc|[a-z]|shift\+tab)\)$"#, with: "", options: .regularExpression)
    }

    private static func needsText(_ label: String) -> Bool {
        let lower = label.lowercased()
        return lower.contains("what to do differently") || lower.hasPrefix("type something") || lower == "other"
    }
}
