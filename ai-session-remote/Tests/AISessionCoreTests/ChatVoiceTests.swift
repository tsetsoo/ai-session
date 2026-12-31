import XCTest
@testable import AISessionCore

final class ChatVoiceTests: XCTestCase {
    private let chats = [
        VoiceChat(id: "sync", todoID: "t1", title: "Hotel sync retries", project: "contoso", tool: "claude"),
        VoiceChat(id: "sync-codex", todoID: "t1", title: "Hotel sync retries", label: "second try", project: "contoso", tool: "codex", isMain: false),
        VoiceChat(id: "prices", todoID: "t2", title: "Hotel prices", project: "contoso", tool: "claude"),
        VoiceChat(id: "billing", todoID: "t3", title: "Fix billing totals", project: "fabrikam", tool: "codex"),
        VoiceChat(id: "shop", todoID: "t4", title: "WebShop search is slow", tool: "claude"),
        VoiceChat(id: "cafe", todoID: "t5", title: "Café menu import", tool: "claude", isCurrent: true),
    ]

    private func target(_ phrase: String) -> ChatVoice.Match? {
        ChatVoice.command(phrase).map { ChatVoice.find($0.name, among: chats) }
    }

    func testTheCommand() {
        let command = ChatVoice.command("Okay, tell the hotel sync chat to run the tests, then push.")
        XCTAssertEqual(command?.name, "hotel sync")
        XCTAssertEqual(command?.message, "Run the tests, then push.")
        XCTAssertEqual(command?.isExplicit, true)
        XCTAssertEqual(ChatVoice.command("tell billing chat that the port is 8080")?.message, "The port is 8080")
        XCTAssertEqual(ChatVoice.command("Tell the billing chat, use pnpm")?.isExplicit, true)
        XCTAssertEqual(ChatVoice.command("Tell the billing chat the port is 8080")?.isExplicit, false)
        XCTAssertEqual(ChatVoice.command("Tell the billing chat to stop.")?.isStop, true)
        XCTAssertEqual(ChatVoice.command("Tell the billing chat to stop the old server")?.isStop, false)
        for phrase in ["Tell the hotel chat", "Tell the hotel chat to", "Tell the chat to run"] {
            XCTAssertNil(ChatVoice.command(phrase), phrase)
        }
    }

    func testOneChatFits() {
        let expected = [
            "tell the billing chat to continue": "billing",
            "tell the fabrikam chat to continue": "billing",
            "Tell the billing totals chat to continue": "billing",
            "tell the hotel sync chat to continue": "sync",
            "tell the retries chat to continue": "sync",
            "tell the hotel codex chat to continue": "sync-codex",
            "tell the second try chat to continue": "sync-codex",
            "tell the hotel prices chat to continue": "prices",
            "tell the web shop chat to continue": "shop",
            "tell the webshop chat to continue": "shop",
            "tell the cafe chat to continue": "cafe",
        ]
        for (phrase, id) in expected {
            guard case let .one(chat)? = target(phrase) else { XCTFail(phrase); continue }
            XCTAssertEqual(chat.id, id, phrase)
        }
    }

    func testItNeverGuesses() {
        for phrase in ["tell the hotel chat to continue", "tell the contoso chat to continue", "tell the claude chat to continue"] {
            guard case .several? = target(phrase) else { XCTFail(phrase); continue }
        }
        for phrase in ["tell the hotels chat to continue", "tell the bill chat to continue", "tell the hotel billing chat to continue",
                       "tell the sink chat to continue", "tell the support chat to continue"] {
            XCTAssertEqual(target(phrase), ChatVoice.Match.none, phrase)
        }
    }

    func testOrdinaryMessagesStayHere() {
        for phrase in ["Tell the user to log in again", "Tell it to run the tests", "The hotel chat is broken", "Open the hotel chat",
                       "Tell me what the hotel chat is doing", "Tell them in the hotel chat to wait", "Tell the user when the chat is ready",
                       "Add a chat to the hotel page", "I would tell the hotel chat to stop", "Tell the users about the new chat window",
                       "Run the hotel sync tests", "Tell the agent how the chat works"] {
            XCTAssertNil(ChatVoice.command(phrase), phrase)
        }
        let about = ChatVoice.command("Tell the user chat history is gone")
        XCTAssertEqual(about?.isExplicit, false)
        XCTAssertEqual(about.map { ChatVoice.find($0.name, among: chats) }, ChatVoice.Match.none)
    }

    func testChoosing() {
        let two = chats.filter { ["sync", "prices"].contains($0.id) }
        for (answer, id) in ["Hotel prices": "prices", "prices.": "prices", "the second one": "prices", "Two": "prices",
                             "the first": "sync", "sync": "sync", "the hotel sync chat please": "sync"] {
            XCTAssertEqual(ChatVoice.choice(answer, from: two)?.id, id, answer)
        }
        for answer in ["hotel", "third", "billing", "yes", ""] { XCTAssertNil(ChatVoice.choice(answer, from: two), answer) }
        // A title that is the start of another one can still be chosen.
        let nested = [VoiceChat(id: "a", todoID: "a", title: "Hotel", tool: "claude"), two[1]]
        XCTAssertEqual(ChatVoice.choice("Hotel", from: nested)?.id, "a")
    }

    func testOverAReading() {
        let reading = "Sync is done. The tests pass."
        XCTAssertEqual(ChatVoice.command(in: "sync is done tell the billing chat to continue", over: reading)?.name, "billing")
        XCTAssertNil(ChatVoice.command(in: "so anyway tell the billing chat to continue", over: reading))
        XCTAssertNil(ChatVoice.command(in: "tell the billing chat to continue", over: "You can tell the billing chat to continue."))
    }

    func testCancelling() {
        for phrase in ["Stop", "wait, no", "Cancel that.", "No", "don't send it", "Never mind", "okay stop"] {
            XCTAssertTrue(ChatVoice.cancels(phrase), phrase)
        }
        for phrase in ["and then push", "yes", "There is no hurry"] { XCTAssertFalse(ChatVoice.cancels(phrase), phrase) }
    }

    func testNames() {
        XCTAssertEqual(chats[0].spokenName, "Hotel sync retries")
        XCTAssertEqual(chats[1].spokenName, "Hotel sync retries, second try")
        XCTAssertEqual(ChatVoice.hints(for: chats).filter { $0 == "contoso" }.count, 1)
    }

    func testTheCarefulSend() {
        XCTAssertTrue(TmuxCommandBuilder.reviewSend(tmuxName: "a", message: "hi", unlessQuestion: true).contains("--unless-question"))
        XCTAssertFalse(TmuxCommandBuilder.reviewSend(tmuxName: "a", message: "hi").contains("--unless-question"))
    }
}
