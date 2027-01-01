#if os(iOS)
import AISessionCore
import Foundation

/// Tells about the other chats in Voice Mode, once nothing is being read or said. One for the
/// app: it goes on when Voice Mode moves to another chat.
@MainActor
final class VoiceNews {
    static let shared = VoiceNews()

    /// The composer's side.
    struct Room {
        var speak: (String) -> Void
        /// The news is being read.
        var isSpeaking: () -> Bool
        /// Anything else is.
        var isReadingElse: () -> Bool
        /// The user talks, types or has a question to answer, or a message is on its way.
        var isTaken: () -> Bool
    }

    private var news = ChatNews()
    private var saying: [ChatNews.Item] = []
    private var quietSince: TimeInterval?
    private let now: () -> TimeInterval
    /// Quiet for this long first: a reply may be about to be read, or the user about to speak.
    private static let quiet: TimeInterval = 1.5

    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) { self.now = now }

    func restart() {
        news.restart()
        saying = []
        quietSince = nil
    }

    @discardableResult
    func follow(_ id: String) -> Bool { news.follow(id) }
    func unfollow(_ id: String) { news.unfollow(id) }

    /// "Which chats need me?" Nil entries: the hub can't be reached.
    func answer(_ entries: [ChatNews.Entry]?) -> String {
        guard let entries else { return "I can’t reach the todo server, so I don’t know." }
        news.clear()
        saying = []
        return ChatNews.overview(entries)
    }

    /// About once a second while Voice Mode is on.
    func step(_ entries: [ChatNews.Entry]?, scope: ChatNews.Scope, in room: Room) {
        let time = now()
        if !saying.isEmpty, !room.isSpeaking() {
            // A reply took its place. Cut short by the user, it was heard.
            if room.isReadingElse() { news.putBack(saying) }
            saying = []
        }
        if let entries { news.update(entries, scope: scope, now: time) }
        guard !room.isSpeaking(), !room.isReadingElse(), !room.isTaken() else {
            quietSince = nil
            return
        }
        let since = quietSince ?? time
        quietSince = since
        guard time - since >= Self.quiet else { return }
        saying = news.take(now: time)
        if !saying.isEmpty { room.speak(ChatNews.spoken(saying)) }
    }
}
#endif
