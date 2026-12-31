import Foundation

/// What can be said in Voice Mode while the agent works. The microphone is open for minutes
/// then, so only these phrases count; everything else is talk in the room and is ignored.
public enum BusyVoice {
    public enum Command: Equatable, Sendable {
        /// "Tell it to skip the slow tests": the words after the lead-in, for the agent.
        case tell(String)
        /// "Stop the agent". "Stop" alone only silences what is being read.
        case stopAgent
        /// "What is it doing?"
        case progress
        case stopVoiceMode
    }

    /// Recognizers write "Claude" as "Cloud" now and then.
    private static let agents = ["the agent", "claude", "codex", "cloud"]
    private static let stopPhrases: Set<String> = Set(
        ["stop", "interrupt", "cancel"].flatMap { verb in (agents + ["the task"]).map { "\(verb) \($0)" } }
    )
    private static let progressPhrases: Set<String> = [
        "what is it doing", "what's it doing", "what is the agent doing", "what's the agent doing",
        "what is claude doing", "what's claude doing", "what is codex doing", "what's codex doing",
    ]
    private static let leads: [[String]] = (["it"] + agents).map { ["tell"] + $0.split(separator: " ").map(String.init) }
    static let opening: Set<String> = ["ok", "okay", "hey", "please", "and", "also", "um", "uh"]
    private static let closing: Set<String> = ["please", "now", "right"]
    /// "Tell it to stop" is not a message.
    static let stopWords: Set<String> = ["stop", "stop working", "stop it", "stop that", "cancel"]

    /// A phrase heard with nothing being read: it has to start with the command.
    public static func command(_ phrase: String) -> Command? {
        parse(words(in: phrase)[...], of: phrase)
    }

    /// A phrase heard over a reading: the reading's echo may come before the command. Anything
    /// else before it means the command is part of a longer sentence ("don't stop the agent"),
    /// and one made with words the reading said itself doesn't count.
    public static func command(in heard: String, over reading: String) -> Command? {
        let said = " " + words(in: reading).map(\.word).joined(separator: " ") + " "
        guard let command = afterEcho(in: heard, of: reading, { parse($0, of: heard) }) else { return nil }
        switch command {
        case .tell:
            if leads.contains(where: { said.contains(" " + $0.joined(separator: " ") + " ") }) { return nil }
        case .stopAgent:
            // "Stop", then the reading's own "… the agent …", is not "stop the agent".
            if (agents + ["the task"]).contains(where: { said.contains(" \($0) ") }) { return nil }
        case .progress, .stopVoiceMode:
            break
        }
        return command
    }

    /// The first command `parse` finds in `heard` with nothing before it but the reading's echo.
    static func afterEcho<Found>(in heard: String, of reading: String, _ parse: (ArraySlice<Word>) -> Found?) -> Found? {
        let all = words(in: heard)
        // "ChatComposer.swift" is heard as "chat composer swift".
        let echo = Set((words(in: reading) + words(in: spacedNames(reading))).map(\.word))
        for start in all.indices {
            if let found = parse(all[start...]) { return found }
            let word = all[start].word
            guard echo.contains(word) || numbers.contains(word) || word.allSatisfy(\.isNumber) else { return nil }
        }
        return nil
    }

    /// Numbers may be heard as words where the reading has digits.
    private static let numbers: Set<String> = [
        "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve", "thirteen",
        "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen", "twenty", "thirty", "forty", "fifty",
        "sixty", "seventy", "eighty", "ninety", "hundred",
    ]

    static func spacedNames(_ text: String) -> String {
        text.replacingOccurrences(of: "([a-z0-9])([A-Z])", with: "$1 $2", options: .regularExpression)
    }

    typealias Word = (word: String, range: Range<String.Index>)

    private static func parse(_ phrase: ArraySlice<Word>, of text: String) -> Command? {
        var rest = phrase.drop { opening.contains($0.word) }
        if let lead = leads.first(where: { lead in rest.prefix(lead.count).map(\.word) == lead }) {
            rest = rest.dropFirst(lead.count)
            if rest.first?.word == "to" || rest.first?.word == "that" { rest = rest.dropFirst() }
            guard let first = rest.first else { return nil }
            if stopWords.contains(joined(rest)) { return .stopAgent }
            let message = text[first.range.lowerBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            return .tell(message.prefix(1).uppercased() + message.dropFirst())
        }
        let said = joined(rest)
        if stopPhrases.contains(said) { return .stopAgent }
        if said == "stop voice mode" { return .stopVoiceMode }
        return progressPhrases.contains(said) ? .progress : nil
    }

    private static func joined(_ words: ArraySlice<Word>) -> String {
        var words = words
        while let last = words.last, closing.contains(last.word) { words = words.dropLast() }
        return words.map(\.word).joined(separator: " ")
    }

    static func words(in text: String) -> [Word] {
        var result: [Word] = []
        var start: String.Index?
        func close(at end: String.Index) {
            if let begin = start {
                result.append((text[begin..<end].lowercased().replacingOccurrences(of: "’", with: "'"), begin..<end))
            }
            start = nil
        }
        for index in text.indices {
            let character = text[index]
            if character.isLetter || character.isNumber || character == "'" || character == "’" {
                if start == nil { start = index }
            } else {
                close(at: index)
            }
        }
        close(at: text.endIndex)
        return result
    }
}

/// Following an Escape sent to a working agent, from what its screen shows. Claude and Codex
/// both show "esc to interrupt" while they work, sooner than the hub's status changes.
public struct AgentInterruption: Sendable {
    public enum Step: Equatable, Sendable {
        case wait, escapeAgain, stopped, stillWorking
    }

    /// The screen has to stay quiet this long to count as stopped.
    static let settled: TimeInterval = 2
    static let patience: TimeInterval = 10

    /// Claude has a message it hasn't picked up: an Escape stops it, and it starts again at once
    /// on that message, so it takes a second one. Never more: Escape twice at an idle Claude
    /// opens its history.
    private var secondEscape: Bool
    private var quietSince: TimeInterval?

    public init(queuedMessage: Bool) { secondEscape = queuedMessage }

    public static func isWorking(_ screen: [String]) -> Bool {
        screen.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.suffix(12)
            .contains { $0.localizedCaseInsensitiveContains("esc to interrupt") }
    }

    /// A menu may be up: Return would choose its highlighted line. For a question the app can't
    /// read, before the hub knows about it.
    public static func mayShowMenu(_ screen: [String]) -> Bool {
        guard !isWorking(screen) else { return false }
        return screen.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.suffix(12).contains { line in
            line.range(of: #"^\W*[❯›]\s*\d+[.)]\s"#, options: .regularExpression) != nil
                || line.range(of: #"(?i)\b(enter|esc|escape) to (confirm|select|cancel|submit)"#, options: .regularExpression) != nil
        }
    }

    /// Called every so often with the time since the first Escape.
    public mutating func update(working: Bool, elapsed: TimeInterval) -> Step {
        if working {
            // Started again, or so quickly that the pause in between wasn't seen.
            if secondEscape, quietSince != nil || elapsed >= Self.settled {
                secondEscape = false
                quietSince = nil
                return .escapeAgain
            }
            quietSince = nil
            return elapsed >= Self.patience ? .stillWorking : .wait
        }
        let since = quietSince ?? elapsed
        quietSince = since
        return elapsed - since >= Self.settled ? .stopped : .wait
    }
}
