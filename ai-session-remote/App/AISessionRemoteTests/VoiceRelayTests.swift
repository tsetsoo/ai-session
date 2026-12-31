#if os(iOS)
import AISessionCore
import XCTest
@testable import AISessionRemote

@MainActor
final class VoiceRelayTests: XCTestCase {
    private let sync = VoiceChat(id: "sync", todoID: "t1", title: "Hotel sync", tool: "claude")
    private let prices = VoiceChat(id: "prices", todoID: "t2", title: "Hotel prices", tool: "codex")
    private let here = VoiceChat(id: "here", todoID: "t3", title: "Billing", tool: "claude", isCurrent: true)

    @MainActor
    private final class Room {
        var spoken: [String] = []
        var kept: [String] = []
        var delivered: [String] = []
        var saidHere: [String] = []
        var arrivals = 0
        var hearing = false
        var listening = true
        var reading = false
        var result = RelayResult.sent
        let relay = VoiceRelay(tick: .milliseconds(5), grace: .milliseconds(300), patience: .seconds(1))

        init() {
            relay.surroundings = .init(
                speak: { self.spoken.append($0) }, isReadingElse: { self.reading }, isHearing: { self.hearing },
                isListening: { self.listening },
                deliver: { chat, message in
                    self.delivered.append("\(chat.id): \(message)")
                    return self.result
                },
                keep: { self.kept.append($0) }, arrived: { self.arrivals += 1 }
            )
        }

        func say(_ phrase: String, among chats: [VoiceChat], confirmed: Bool = true, working: Bool = false) -> Bool {
            if let command = ChatVoice.command(phrase), relay.start(command, among: chats, here: { self.saidHere.append($0) }) { return true }
            return relay.hears(phrase, confirmed: confirmed, working: working, here: { self.saidHere.append($0) })
        }
    }

    private var chats: [VoiceChat] { [sync, prices, here] }

    /// Waits for something that should happen, however busy the machine is.
    private func until(_ what: String, _ happened: () -> Bool) async {
        for _ in 0..<1000 where !happened() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(happened(), what)
    }

    /// Long enough for something that should not happen to have happened.
    private func settle() async { try? await Task.sleep(for: .milliseconds(900)) }

    func testItNamesTheChatThenSends() async {
        let room = Room()
        XCTAssertTrue(room.say("Tell the hotel sync chat to run the tests", among: chats))
        XCTAssertEqual(room.delivered, [], "there is time to stop it")
        await until("reported") { room.spoken.count == 2 }
        XCTAssertEqual(room.delivered, ["sync: Run the tests"])
        XCTAssertEqual(room.spoken, ["Sending to Hotel sync.", "Sent to Hotel sync."])
        XCTAssertEqual(room.arrivals, 1)
    }

    func testStopCancelsEvenUnconfirmed() async {
        let room = Room()
        _ = room.say("Tell the hotel sync chat to run the tests", among: chats)
        XCTAssertTrue(room.say("stop", among: chats, confirmed: false))
        await settle()
        XCTAssertEqual(room.delivered, [])
        XCTAssertEqual(room.spoken, ["Not sent."], "cancelled before the chat was named")
    }

    func testItWaitsWhileSomeoneTalksOrTheMicrophoneIsOff() async {
        let room = Room()
        room.hearing = true
        _ = room.say("Tell the hotel sync chat to run the tests", among: chats)
        await settle()
        XCTAssertEqual(room.delivered, [])
        room.hearing = false
        room.listening = false
        await settle()
        XCTAssertEqual(room.delivered, [], "nobody could have said stop")
        room.listening = true
        await until("sent") { room.delivered.count == 1 }
    }

    func testWithoutAMicrophoneItGivesUp() async {
        let room = Room()
        room.listening = false
        _ = room.say("Tell the hotel sync chat to run the tests", among: chats)
        await until("gave up") { !room.kept.isEmpty }
        XCTAssertEqual(room.delivered, [])
        XCTAssertEqual(room.kept, ["For the Hotel sync chat: Run the tests"])
    }

    func testTheNameIsSaidAgainAfterAnotherReading() async {
        let room = Room()
        _ = room.say("Tell the hotel sync chat to run the tests", among: chats)
        await until("named") { room.spoken.count == 1 }
        room.reading = true
        await settle()
        XCTAssertEqual(room.delivered, [])
        room.reading = false
        await until("sent") { room.delivered.count == 1 }
        XCTAssertEqual(room.spoken.filter { $0 == "Sending to Hotel sync." }.count, 2)
        XCTAssertEqual(room.delivered.count, 1)
    }

    func testTwoThatFitAreAskedAbout() async {
        let room = Room()
        _ = room.say("Tell the hotel chat to run the tests", among: chats)
        await until("asked") { !room.spoken.isEmpty }
        XCTAssertEqual(room.spoken, ["Hotel sync, or Hotel prices. Which one?"])
        XCTAssertTrue(room.say("prices", among: chats))
        await until("sent") { !room.delivered.isEmpty }
        XCTAssertEqual(room.delivered, ["prices: Run the tests"])
    }

    func testNoAnswerSendsNothing() async {
        let room = Room()
        _ = room.say("Tell the hotel chat to run the tests", among: chats)
        await until("gave up") { !room.kept.isEmpty }
        XCTAssertEqual(room.delivered, [])
        XCTAssertEqual(room.kept, ["Run the tests"])
        XCTAssertFalse(room.relay.isPending)
    }

    func testAnUnknownNameSendsNothing() async {
        let room = Room()
        XCTAssertTrue(room.say("Tell the support chat to run the tests", among: chats))
        XCTAssertFalse(room.say("Tell the user chat history is gone", among: chats), "an ordinary message")
        await settle()
        XCTAssertEqual(room.delivered, [])
        XCTAssertEqual(room.kept, ["Run the tests"])
    }

    func testTheChatOnScreenGetsItDirectly() async {
        let room = Room()
        XCTAssertTrue(room.say("Tell the billing chat to run the tests", among: chats))
        await settle()
        XCTAssertEqual(room.saidHere, ["Run the tests"])
        XCTAssertEqual(room.delivered, [])
    }

    func testTheRestOfAMessageJoinsItButRoomTalkDoesnt() async {
        let room = Room()
        _ = room.say("Tell the hotel sync chat to run the tests", among: chats)
        XCTAssertFalse(room.say("did you see the game", among: chats, working: true))
        XCTAssertTrue(room.say("and then push", among: chats))
        await until("sent") { !room.delivered.isEmpty }
        XCTAssertEqual(room.delivered, ["sync: Run the tests and then push"])
    }

    func testANewCommandLetsTheLastOneGo() async {
        let room = Room()
        _ = room.say("Tell the hotel sync chat to run the tests", among: chats)
        _ = room.say("Tell the hotel prices chat to wait for it", among: chats)
        await until("both sent") { room.delivered.count == 2 }
        XCTAssertEqual(room.delivered, ["sync: Run the tests", "prices: Wait for it"])
    }

    func testStopTooLateIsntAMessage() async {
        let room = Room()
        _ = room.say("Tell the hotel sync chat to run the tests", among: chats)
        await until("sent") { !room.delivered.isEmpty }
        XCTAssertTrue(room.say("Stop", among: chats))
        XCTAssertFalse(room.say("Stop", among: chats), "said once")
    }

    func testAFailureKeepsTheWords() async {
        let room = Room()
        room.result = .question
        _ = room.say("Tell the hotel sync chat to run the tests", among: chats)
        await until("reported") { room.spoken.count == 2 }
        XCTAssertEqual(room.kept, ["For the Hotel sync chat: Run the tests"])
        XCTAssertTrue(room.spoken.last?.contains("has a question") == true)
        XCTAssertEqual(room.arrivals, 0)
    }

    func testEndingVoiceModeKeepsTheWords() async {
        let room = Room()
        _ = room.say("Tell the hotel sync chat to run the tests", among: chats)
        room.relay.stop()
        await settle()
        XCTAssertEqual(room.delivered, [])
        XCTAssertEqual(room.kept.count, 1)
    }

    // MARK: - ChatSender

    private func conversation(_ status: ConversationStatus = .idle) -> Conversation {
        Conversation(todoId: "t1", computer: Computer(id: "c", name: "mac", hostname: "100.64.0.1", port: 22, username: "me"),
                     cwd: "/tmp", tool: "claude", tmuxName: "ai-1", sessionId: "s", status: status)
    }

    private func sender(exit code: Int32, shows text: String?) -> ChatSender {
        let old = ConversationMessage(id: "1", role: .user, text: "Run the tests")
        return ChatSender(
            exec: { command in
                XCTAssertTrue(command.contains("--unless-question"))
                return SSHExecResult(exitCode: code, stdout: "", stderr: "")
            },
            transcript: { previous in
                previous.isEmpty ? [old] : [old] + (text.map { [ConversationMessage(id: "2", role: .user, text: $0)] } ?? [])
            },
            interval: .milliseconds(1), tries: 3
        )
    }

    func testSentOnlyOnceTheTranscriptShowsIt() async {
        let sent = await sender(exit: 0, shows: "Run the tests").send("Run the tests", to: conversation())
        XCTAssertEqual(sent, .sent)
        let missing = await sender(exit: 0, shows: nil).send("Run the tests", to: conversation())
        XCTAssertEqual(missing, .unconfirmed, "the same words sent earlier don't count")
    }

    func testRefusals() async {
        for (code, expected) in [(79, .question), (66, .notRunning), (64, .oldHelper(computer: "mac")), (75, .failed)] as [(Int32, RelayResult)] {
            let result = await sender(exit: code, shows: nil).send("hi", to: conversation())
            XCTAssertEqual(result, expected)
        }
        let waiting = await sender(exit: 0, shows: "hi").send("hi", to: conversation(.waiting))
        XCTAssertEqual(waiting, .question)
    }
}
#endif
