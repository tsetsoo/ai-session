import XCTest
@testable import AISessionCore

final class ChatNewsTests: XCTestCase {
    private func entry(_ id: String, _ state: ChatNews.State, stamp: String? = nil, current: Bool = false) -> ChatNews.Entry {
        .init(chat: VoiceChat(id: id, todoID: id, title: id.capitalized, tool: "claude", isCurrent: current), state: state, stamp: stamp)
    }

    /// Each step a second apart, then what is told once it has settled.
    private func told(_ steps: [[ChatNews.Entry]], scope: ChatNews.Scope = .all, following: [String] = []) -> String {
        var news = ChatNews()
        following.forEach { news.follow($0) }
        for (index, step) in steps.enumerated() { news.update(step, scope: scope, now: Double(index)) }
        return ChatNews.spoken(news.take(now: Double(steps.count) + 10))
    }

    func testFinishingAndAsking() {
        XCTAssertEqual(told([[entry("hotel", .working)], [entry("hotel", .done)]]), "Hotel is done.")
        XCTAssertEqual(told([[entry("hotel", .working)], [entry("hotel", .question)]]), "Hotel has a question. Open it to answer.")
        XCTAssertEqual(told([[entry("hotel", .question)], [entry("hotel", .done)]]), "Hotel is done.")
    }

    func testOldNewsIsNotTold() {
        XCTAssertEqual(told([[entry("hotel", .done), entry("billing", .question)]]), "", "as it was when Voice Mode started")
        XCTAssertEqual(told([[], [entry("hotel", .done)]]), "", "a chat that only now appeared")
        XCTAssertEqual(told([[entry("hotel", .other)], [entry("hotel", .done)]]), "", "marked unread")
        var news = ChatNews()
        news.update([entry("hotel", .working)], scope: .all, now: 0)
        news.restart()
        news.update([entry("hotel", .done)], scope: .all, now: 1)
        XCTAssertEqual(news.take(now: 10), [])
    }

    func testWhatChangedMeanwhileIsDropped() {
        XCTAssertEqual(told([[entry("hotel", .working)], [entry("hotel", .done)], [entry("hotel", .working)]]), "", "it only paused")
        XCTAssertEqual(told([[entry("hotel", .working)], [entry("hotel", .question)], [entry("hotel", .working)]]), "", "answered elsewhere")
        XCTAssertEqual(told([[entry("hotel", .working)], [entry("hotel", .done)], []]), "", "closed")
        XCTAssertEqual(told([[entry("hotel", .working)], [entry("hotel", .done)], [entry("hotel", .done, current: true)]]), "", "opened")
    }

    func testTheChatOnScreenSpeaksForItself() {
        XCTAssertEqual(told([[entry("hotel", .working, current: true)], [entry("hotel", .done, current: true)]]), "")
    }

    func testScope() {
        let steps = [[entry("hotel", .working), entry("billing", .working)], [entry("hotel", .done), entry("billing", .done)]]
        XCTAssertEqual(told(steps, scope: .followed, following: ["billing"]), "Billing is done.")
        XCTAssertEqual(told(steps, scope: .followed), "")
        XCTAssertEqual(told(steps, scope: .none, following: ["billing"]), "")
        XCTAssertEqual(told(steps, scope: .all), "2 chats are done: Hotel and Billing.")
    }

    func testAQuickTaskWhoseWorkWasNeverSeen() {
        var news = ChatNews()
        news.update([entry("hotel", .done, stamp: "1")], scope: .followed, now: 0)
        XCTAssertTrue(news.follow("hotel"))
        news.update([entry("hotel", .done, stamp: "1")], scope: .followed, now: 1)
        XCTAssertEqual(news.take(now: 10), [], "it hasn't started")
        news.update([entry("hotel", .done, stamp: "2")], scope: .followed, now: 11)
        XCTAssertEqual(ChatNews.spoken(news.take(now: 20)), "Hotel is done.")
        news.update([entry("hotel", .done, stamp: "3")], scope: .followed, now: 21)
        XCTAssertEqual(news.take(now: 30), [], "told once per message")
        XCTAssertFalse(news.follow("hotel"))
        news.unfollow("hotel")
        news.update([entry("hotel", .done, stamp: "4")], scope: .followed, now: 31)
        XCTAssertEqual(news.take(now: 40), [], "the message didn't get there")
    }

    func testItWaitsForItToSettleAndTellsOnce() {
        var news = ChatNews()
        news.update([entry("hotel", .working)], scope: .all, now: 0)
        news.update([entry("hotel", .done)], scope: .all, now: 5)
        XCTAssertEqual(news.take(now: 6), [])
        let items = news.take(now: 7)
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(news.take(now: 20), [])
        news.putBack(items)
        news.update([entry("hotel", .done)], scope: .all, now: 21)
        XCTAssertEqual(news.take(now: 21), items, "something else was read instead")
        news.putBack(items)
        news.update([entry("hotel", .working)], scope: .all, now: 22)
        XCTAssertEqual(news.take(now: 30), [])
    }

    func testOverview() {
        let names = ["ant", "bee", "cat", "dog", "elk"]
        XCTAssertEqual(ChatNews.overview([entry("hotel", .question), entry("billing", .done), entry("here", .done, current: true)]),
                       "Hotel has a question. Open it to answer. Billing is done.")
        XCTAssertEqual(ChatNews.overview(names.map { entry($0, .done) }), "5 chats are done: Ant, Bee, Cat and 2 more.")
        XCTAssertEqual(ChatNews.overview(names.prefix(4).map { entry($0, .question) }), "4 chats have a question: Ant, Bee, Cat and Dog.")
        XCTAssertEqual(ChatNews.overview([entry("hotel", .working), entry("old", .other)]), "No other chat needs you. One is still working.")
        XCTAssertEqual(ChatNews.overview([entry("here", .question, current: true)]), "No other chat needs you.")
    }

    func testAsking() {
        for phrase in ["Which chats need me?", "Okay, which chats need me right now?", "Do any chats need me"] {
            XCTAssertTrue(ChatNews.isAsked(phrase), phrase)
        }
        for phrase in ["Which chats need me to log in again?", "Find out which chats need me", "Which tests are done?", "Which chats", ""] {
            XCTAssertFalse(ChatNews.isAsked(phrase), phrase)
        }
        XCTAssertTrue(ChatNews.isAsked("the tests pass which chats need me", over: "All the tests pass now."))
        XCTAssertFalse(ChatNews.isAsked("ask bob which chats need me", over: "All the tests pass now."))
    }
}
