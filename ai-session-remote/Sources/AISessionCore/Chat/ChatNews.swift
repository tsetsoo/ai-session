import Foundation

/// What Voice Mode tells about chats that aren't on screen: which one finished and which one has
/// a question. It compares states itself rather than using the notifications' arrivals, which
/// leave out whatever happened while the hub was out of reach.
public struct ChatNews: Sendable {
    public enum State: Equatable, Sendable {
        case working, question
        /// Finished, and not looked at yet.
        case done
        case other

        public init(_ status: ConversationDisplayStatus) {
            switch status {
            case .working: self = .working
            case .needsYou: self = .question
            case .idle: self = .done
            default: self = .other
            }
        }
    }

    public struct Entry: Equatable, Sendable {
        public let chat: VoiceChat
        public let state: State
        /// When the hub last heard of its status.
        public let stamp: String?

        public init(chat: VoiceChat, state: State, stamp: String? = nil) {
            self.chat = chat
            self.state = state
            self.stamp = stamp
        }
    }

    public enum Scope: String, CaseIterable, Sendable {
        /// Chats that were sent something by voice.
        case followed
        case all, none
    }

    public struct Item: Equatable, Sendable {
        public let chat: VoiceChat
        public let state: State
        let since: TimeInterval
    }

    /// An agent may stop for a moment between two steps, and chats that finish together are told
    /// together.
    static let settling: TimeInterval = 2

    private var last: [String: Entry]?
    private var followed: Set<String> = []
    /// Sent something while not working, with its stamp then: it may be done again before
    /// "working" is ever seen.
    private var awaited: [String: String] = [:]
    private var waiting: [Item] = []

    public init() {}

    /// Voice Mode starts: what happened before is old news. The followed chats stay.
    public mutating func restart() {
        last = nil
        waiting = []
        awaited = [:]
    }

    /// A message goes there by voice. True when it wasn't followed yet.
    @discardableResult
    public mutating func follow(_ id: String) -> Bool {
        if let entry = last?[id], entry.state != .working, let stamp = entry.stamp { awaited[id] = stamp }
        return followed.insert(id).inserted
    }

    /// The message didn't get there.
    public mutating func unfollow(_ id: String) {
        followed.remove(id)
        awaited[id] = nil
    }

    /// `now`: seconds on any steady clock.
    public mutating func update(_ entries: [Entry], scope: Scope, now: TimeInterval) {
        let current = Dictionary(entries.map { ($0.chat.id, $0) }, uniquingKeysWith: { first, _ in first })
        defer { last = current }
        // Gone, working again, answered, or on screen by now.
        waiting.removeAll { item in
            guard let entry = current[item.chat.id] else { return true }
            return entry.state != item.state || entry.chat.isCurrent
        }
        guard let last else { return }
        for entry in entries {
            let id = entry.chat.id
            let before = last[id]?.state
            var isNews = false
            switch entry.state {
            case .question:
                isNews = before != nil && before != .question
            case .done:
                isNews = before == .working || before == .question || awaited[id].map { $0 != entry.stamp } ?? false
            case .working, .other:
                break
            }
            if entry.state == .working || isNews { awaited[id] = nil }
            guard isNews, !entry.chat.isCurrent, scope == .all || (scope == .followed && followed.contains(id)) else { continue }
            waiting.removeAll { $0.chat.id == id }
            waiting.append(Item(chat: entry.chat, state: entry.state, since: now))
        }
    }

    /// What to say now; nothing while the newest may still change.
    public mutating func take(now: TimeInterval) -> [Item] {
        guard let newest = waiting.map(\.since).max(), now - newest >= Self.settling else { return [] }
        defer { waiting = [] }
        return waiting
    }

    /// Something else was read instead. Dropped at the next update when it no longer holds.
    public mutating func putBack(_ items: [Item]) {
        waiting = items.filter { item in !waiting.contains { $0.chat.id == item.chat.id } } + waiting
    }

    /// Everything was just told, on request.
    public mutating func clear() { waiting = [] }

    // MARK: - Words

    /// "Hotel sync is done." A question can only be answered in its chat, and a "yes" said now
    /// would go to the chat on screen, hence "Open it".
    public static func spoken(_ items: [Item]) -> String {
        let questions = items.filter { $0.state == .question }.map(\.chat.spokenName)
        let done = items.filter { $0.state == .done }.map(\.chat.spokenName)
        var sentences: [String] = []
        if questions.count == 1 {
            sentences.append("\(questions[0]) has a question. Open it to answer.")
        } else if questions.count > 1 {
            sentences.append("\(questions.count) chats have a question: \(list(questions)).")
        }
        if done.count == 1 {
            sentences.append("\(done[0]) is done.")
        } else if done.count > 1 {
            sentences.append("\(done.count) chats are done: \(list(done)).")
        }
        return sentences.joined(separator: " ")
    }

    /// The answer to "Which chats need me?", about every chat but the one on screen.
    public static func overview(_ entries: [Entry]) -> String {
        let others = entries.filter { !$0.chat.isCurrent }
        let items = others.filter { $0.state == .question || $0.state == .done }.map { Item(chat: $0.chat, state: $0.state, since: 0) }
        if !items.isEmpty { return spoken(items) }
        let working = others.filter { $0.state == .working }.count
        return "No other chat needs you." + (working == 0 ? "" : working == 1 ? " One is still working." : " \(working) are still working.")
    }

    private static func list(_ names: [String]) -> String {
        let shown = names.count > 4 ? names.prefix(3) + ["\(names.count - 3) more"] : names[...]
        return shown.dropLast().joined(separator: ", ") + " and " + (shown.last ?? "")
    }

    // MARK: - The question

    private static let questions: Set<String> = Set(
        ["which chats need me", "which chat needs me", "what chats need me", "do any chats need me", "does any chat need me",
         "which other chats need me", "do any other chats need me", "which chats are done", "which chats are finished",
         "which chats have a question", "which chats have questions", "which chats are waiting", "which chats are waiting for me"]
    )
    private static let closing: Set<String> = ["please", "now", "right"]

    /// "Which chats need me?", and nothing else in the phrase. `reading`: what was being read
    /// meanwhile, whose echo may come first.
    public static func isAsked(_ heard: String, over reading: String? = nil) -> Bool {
        guard let reading else { return parse(BusyVoice.words(in: heard)[...]) != nil }
        return BusyVoice.afterEcho(in: heard, of: reading, parse) != nil
    }

    private static func parse(_ phrase: ArraySlice<BusyVoice.Word>) -> Bool? {
        var rest = phrase.drop { BusyVoice.opening.contains($0.word) }
        while let last = rest.last, closing.contains(last.word) { rest = rest.dropLast() }
        return questions.contains(rest.map(\.word).joined(separator: " ")) ? true : nil
    }
}
