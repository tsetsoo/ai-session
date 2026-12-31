#if os(iOS)
import AISessionCore
import XCTest
@testable import AISessionRemote

@MainActor
final class VoiceNewsTests: XCTestCase {
    private var time: TimeInterval = 0
    private var spoken: [String] = []
    private var speaking = false
    private var readingElse = false
    private var taken = false
    private lazy var news = VoiceNews(now: { [unowned self] in time })

    private var room: VoiceNews.Room {
        .init(speak: { self.spoken.append($0); self.speaking = true }, isSpeaking: { self.speaking },
              isReadingElse: { self.readingElse }, isTaken: { self.taken })
    }

    private func pass(_ seconds: Int = 1, hotel state: ChatNews.State, scope: ChatNews.Scope = .all) {
        for _ in 0..<seconds {
            time += 1
            news.step([.init(chat: VoiceChat(id: "hotel", todoID: "t", title: "Hotel", tool: "claude"), state: state)], scope: scope, in: room)
        }
    }

    func testItTellsOnceWhenItIsQuiet() {
        pass(hotel: .working)
        taken = true
        pass(10, hotel: .done)
        XCTAssertEqual(spoken, [], "the user is talking")
        taken = false
        pass(hotel: .done)
        XCTAssertEqual(spoken, [], "a moment of quiet first")
        pass(3, hotel: .done)
        XCTAssertEqual(spoken, ["Hotel is done."])
        speaking = false
        pass(10, hotel: .done)
        XCTAssertEqual(spoken.count, 1)
    }

    func testAReplyReadInsteadPutsItOff() {
        pass(hotel: .working)
        pass(5, hotel: .done)
        XCTAssertEqual(spoken.count, 1)
        speaking = false
        readingElse = true
        pass(5, hotel: .done)
        XCTAssertEqual(spoken.count, 1)
        readingElse = false
        pass(4, hotel: .done)
        XCTAssertEqual(spoken, ["Hotel is done.", "Hotel is done."])
    }

    func testAskingTellsItAll() {
        pass(hotel: .working)
        taken = true
        pass(5, hotel: .question)
        let entry = ChatNews.Entry(chat: VoiceChat(id: "hotel", todoID: "t", title: "Hotel", tool: "claude"), state: .question)
        XCTAssertEqual(news.answer([entry]), "Hotel has a question. Open it to answer.")
        taken = false
        pass(5, hotel: .question)
        XCTAssertEqual(spoken, [], "it isn't told again")
        XCTAssertEqual(news.answer(nil), "I can’t reach the todo server, so I don’t know.")
    }
}
#endif
