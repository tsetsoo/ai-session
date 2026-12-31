import Foundation

/// A running chat as Voice Mode knows it: what it can be called by, and what it is called back.
public struct VoiceChat: Equatable, Identifiable, Sendable {
    public let id: String
    public let todoID: String
    public let title: String
    public let label: String?
    public let project: String?
    public let tool: String
    /// The one its todo opens: meant when a name fits several chats of one todo.
    public let isMain: Bool
    /// The chat on screen.
    public let isCurrent: Bool

    public init(id: String, todoID: String, title: String, label: String? = nil, project: String? = nil,
                tool: String, isMain: Bool = true, isCurrent: Bool = false) {
        self.id = id
        self.todoID = todoID
        self.title = title
        self.label = label
        self.project = project
        self.tool = tool
        self.isMain = isMain
        self.isCurrent = isCurrent
    }

    /// Said before a message goes there: the start of the todo's title, and which of its chats
    /// when it isn't the main one.
    public var spokenName: String {
        let words = title.split(whereSeparator: \.isWhitespace)
        let short = words.prefix(6).joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: ".,:;!?-–— "))
        if isMain { return short }
        return "\(short), \(label ?? tool.capitalized)"
    }
}

/// "Tell the hotel chat to run the tests": a message for a chat that isn't on screen. The word
/// "chat" is required; without it the words are for the chat on screen.
public enum ChatVoice {
    public struct Command: Equatable, Sendable {
        public let name: String
        public let message: String
        /// "To", "that" or a comma followed the word "chat". Without one the words may be about
        /// a chat ("tell the user chat history is gone"), so an unknown name isn't an error.
        public let isExplicit: Bool
        /// "Tell the hotel chat to stop": it takes messages, not an interruption.
        public let isStop: Bool
    }

    public enum Match: Equatable, Sendable {
        case one(VoiceChat), several([VoiceChat]), none
    }

    private static let articles: Set<String> = ["the", "my", "our"]
    /// Words that make it a sentence about something else.
    private static let notInNames: Set<String> = [
        "it", "them", "him", "her", "me", "us", "you", "to", "that", "if", "when", "what", "who", "how", "why", "in", "about",
    ]
    private static let longestName = 7

    // MARK: - The command

    public static func command(_ phrase: String) -> Command? {
        parse(BusyVoice.words(in: phrase)[...], of: phrase)
    }

    /// Heard over a reading, whose echo may come first. Nil when the reading says it itself.
    public static func command(in heard: String, over reading: String) -> Command? {
        let read = BusyVoice.words(in: reading).map(\.word)
        if read.contains("tell"), read.contains("chat") { return nil }
        return BusyVoice.afterEcho(in: heard, of: reading) { parse($0, of: heard) }
    }

    private static func parse(_ phrase: ArraySlice<BusyVoice.Word>, of text: String) -> Command? {
        var rest = phrase.drop { BusyVoice.opening.contains($0.word) }
        guard rest.first?.word == "tell" else { return nil }
        rest = rest.dropFirst()
        if let first = rest.first, articles.contains(first.word) { rest = rest.dropFirst() }
        guard let chat = rest.prefix(longestName + 1).firstIndex(where: { $0.word == "chat" }), chat > rest.startIndex else { return nil }
        let name = rest[..<chat]
        guard !name.contains(where: { notInNames.contains($0.word) }) else { return nil }
        let spoken = rest[chat].range
        rest = rest[(chat + 1)...]
        guard let next = rest.first else { return nil }
        let linked = next.word == "to" || next.word == "that"
        if linked { rest = rest.dropFirst() }
        guard let first = rest.first else { return nil }
        let punctuated = text[spoken.upperBound..<next.range.lowerBound].contains { ",:;.".contains($0) }
        let message = text[first.range.lowerBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        let bare = message.trimmingCharacters(in: CharacterSet(charactersIn: ".!? ")).lowercased()
        return Command(
            name: String(text[name.first!.range.lowerBound..<name.last!.range.upperBound]),
            message: message.prefix(1).uppercased() + message.dropFirst(),
            isExplicit: linked || punctuated, isStop: BusyVoice.stopWords.contains(bare)
        )
    }

    // MARK: - Finding the chat

    /// The chats whose todo title, label, project and agent have every word of `name`. Whole words
    /// only: a near miss is no match, since a wrong guess reaches the wrong agent.
    public static func find(_ name: String, among chats: [VoiceChat]) -> Match {
        let wanted = nameWords(name)
        guard !wanted.isEmpty else { return .none }
        let fitting = chats.filter { covers(vocabulary(of: $0), wanted) }
        var found: [VoiceChat] = []
        for chat in fitting {
            let siblings = fitting.filter { $0.todoID == chat.todoID }
            // Of one todo's chats, its main one; without it among them, they are told apart.
            if siblings.count > 1, siblings.contains(where: \.isMain), !chat.isMain { continue }
            found.append(chat)
        }
        switch found.count {
        case 0: return .none
        case 1: return .one(found[0])
        default: return .several(found)
        }
    }

    /// The answer to "Hotel sync, or Hotel prices?": its place, its full title, or words only
    /// one of them has.
    public static func choice(_ answer: String, from chats: [VoiceChat]) -> VoiceChat? {
        let words = nameWords(answer).filter { $0 != "chat" && $0 != "please" }
        let place = words.count == 2 && words[1] == "one" ? words[0] : words.count == 1 ? words[0] : ""
        if let index = places[place] {
            // "Two" may be in a title as well.
            if case let .one(chat) = find(place, among: chats) { return chat }
            return chats.indices.contains(index) ? chats[index] : nil
        }
        let titled = chats.filter { nameWords($0.title) == words || nameWords($0.spokenName) == words }
        if titled.count == 1 { return titled[0] }
        if case let .one(chat) = find(words.joined(separator: " "), among: chats) { return chat }
        return nil
    }

    /// "Stop", "wait, no", "cancel that": said before a message has gone out.
    public static func cancels(_ phrase: String) -> Bool {
        let words = BusyVoice.words(in: phrase).map(\.word)
        let leading = words.drop { BusyVoice.opening.contains($0) }.first
        return leading == "no" || leading == "never" || words.contains { ["stop", "cancel", "wait", "don't", "nevermind"].contains($0) }
    }

    /// What the recognizer should expect to hear.
    public static func hints(for chats: [VoiceChat]) -> [String] {
        var seen = Set<String>()
        return chats.flatMap { [$0.title, $0.project, $0.label].compactMap { $0 } }
            .filter { !$0.isEmpty && $0.count <= 80 && seen.insert($0.lowercased()).inserted }
            .prefix(100).map { $0 }
    }

    // MARK: - Words

    private static let places = ["first": 0, "one": 0, "1": 0, "second": 1, "two": 1, "2": 1, "third": 2, "three": 2, "3": 2]

    private static func fold(_ word: String) -> String {
        var word = word.folding(options: .diacriticInsensitive, locale: nil)
        if word.hasSuffix("'s") { word.removeLast(2) }
        return word
    }

    private static func nameWords(_ text: String) -> [String] {
        BusyVoice.words(in: text).map { fold($0.word) }.filter { !articles.contains($0) && !$0.isEmpty }
    }

    /// Its words, also as the recognizer may write them: "webShop" as two, "web shop" as one.
    private static func vocabulary(of chat: VoiceChat) -> Set<String> {
        var words: Set<String> = [chat.tool]
        // Recognizers write "Claude" as "Cloud" now and then.
        if chat.tool == "claude" { words.insert("cloud") }
        for text in [chat.title, chat.label, chat.project].compactMap({ $0 }) {
            for form in [nameWords(text), nameWords(BusyVoice.spacedNames(text))] {
                words.formUnion(form)
                words.formUnion(zip(form, form.dropFirst()).map { $0 + $1 })
            }
        }
        return words
    }

    private static func covers(_ vocabulary: Set<String>, _ wanted: [String]) -> Bool {
        var index = 0
        while index < wanted.count {
            if vocabulary.contains(wanted[index]) {
                index += 1
            } else if index + 1 < wanted.count, vocabulary.contains(wanted[index] + wanted[index + 1]) {
                index += 2
            } else {
                return false
            }
        }
        return true
    }
}
