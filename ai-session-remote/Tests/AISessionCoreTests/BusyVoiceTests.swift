import XCTest
@testable import AISessionCore

final class BusyVoiceTests: XCTestCase {
    func testTellSendsTheWordsAfterTheLeadIn() {
        XCTAssertEqual(BusyVoice.command("Tell it to skip the slow tests."), .tell("Skip the slow tests."))
        XCTAssertEqual(BusyVoice.command("Okay, tell the agent that the port is 8080"), .tell("The port is 8080"))
        XCTAssertEqual(BusyVoice.command("tell Claude use pnpm, not npm"), .tell("Use pnpm, not npm"))
        XCTAssertEqual(BusyVoice.command("Tell it to stop the agent from deleting tests"), .tell("Stop the agent from deleting tests"))
        XCTAssertNil(BusyVoice.command("Tell it"))
        XCTAssertNil(BusyVoice.command("Tell it to"))
    }

    func testStopNeedsTheWholePhrase() {
        for phrase in ["Stop the agent.", "stop Claude", "Okay, stop the agent now please", "Cancel the task", "Tell it to stop."] {
            XCTAssertEqual(BusyVoice.command(phrase), .stopAgent, phrase)
        }
        for phrase in ["Stop", "Stop it", "Stop the agent from deleting tests", "Don't stop the agent", "We should stop the agent"] {
            XCTAssertNil(BusyVoice.command(phrase), phrase)
        }
    }

    func testProgress() {
        XCTAssertEqual(BusyVoice.command("What’s it doing?"), .progress)
        XCTAssertEqual(BusyVoice.command("what is the agent doing right now"), .progress)
    }

    func testTalkInTheRoomIsIgnored() {
        for phrase in Self.talk {
            XCTAssertNil(BusyVoice.command(phrase), phrase)
            XCTAssertNil(BusyVoice.command(in: phrase, over: Self.reading), "over a reading: \(phrase)")
            XCTAssertNil(BusyVoice.command(in: "running tests " + phrase, over: Self.reading), "after its echo: \(phrase)")
        }
    }

    private static let reading = "Running tests. 12 steps so far."
    private static let talk = [
            "Did you see the game last night?", "I'll tell him to call you", "Yes", "No, not that one", "Send message",
            "Can you stop at the shop", "And then I told it to her", "What are you doing", "Let's cancel the booking",
            "Tell me about it", "Tell them it is ready", "The agent said the flat is gone", "It stopped working again",
            "Continue", "Read more", "Two coffees please", "So you tell it to people and they laugh",
        "Don't stop the agent", "We should stop the agent", "I told him you should tell it to your mother",
    ]

    func testACommandOverAReadingIsFoundAfterItsEcho() {
        let reading = "Running tests. 12 steps so far."
        XCTAssertEqual(BusyVoice.command(in: "Running tests 12 steps tell it to skip the slow ones", over: reading), .tell("Skip the slow ones"))
        XCTAssertEqual(BusyVoice.command(in: "running tests stop the agent", over: reading), .stopAgent)
        XCTAssertEqual(BusyVoice.command(in: "running tests twelve steps stop voice mode", over: reading), .stopVoiceMode)
        XCTAssertEqual(BusyVoice.command(in: "editing chat composer swift stop the agent", over: "Editing ChatComposer.swift."), .stopAgent)
        XCTAssertNil(BusyVoice.command(in: "running tests twelve steps so far", over: reading))
    }

    func testAReadingNeverMakesACommandItself() {
        XCTAssertNil(BusyVoice.command(in: "stop the agent", over: "It finished. The agent is idle."), "\"stop\" plus the reading's echo")
        XCTAssertNil(BusyVoice.command(in: "tell it to retry", over: "You can tell it to retry."))
    }

    func testWorkingIsReadFromTheScreen() {
        XCTAssertTrue(AgentInterruption.isWorking(["❯ ", "  ⏵⏵ auto mode on · esc to interrupt", ""]))
        XCTAssertTrue(AgentInterruption.isWorking(["• Working (3s • esc to interrupt) · 1 background", "› Ask Codex to do anything"]))
        XCTAssertFalse(AgentInterruption.isWorking(["  ⎿  Interrupted · What should Claude do instead?", "❯ ", "  ⏵⏵ auto mode on"]))
        XCTAssertFalse(AgentInterruption.isWorking(["esc to interrupt"] + Array(repeating: "later output", count: 12)))
    }

    func testAMenuIsNotTypedInto() {
        XCTAssertTrue(AgentInterruption.mayShowMenu(["Do it?", "❯ 1. Yes", "  2. No"]))
        XCTAssertTrue(AgentInterruption.mayShowMenu(["❯ No, exit", "  Yes", "enter to confirm · esc to cancel"]))
        XCTAssertFalse(AgentInterruption.mayShowMenu(["❯ ", "  ⏵⏵ auto mode on"]))
        XCTAssertFalse(AgentInterruption.mayShowMenu(["› Ask Codex to do anything", "  ? for shortcuts"]))
        XCTAssertFalse(AgentInterruption.mayShowMenu(["❯ ", "  ⏵⏵ auto mode on · esc to interrupt"]))
    }

    func testStoppedOnceTheScreenStaysQuiet() {
        var plain = AgentInterruption(queuedMessage: false)
        XCTAssertEqual(plain.update(working: true, elapsed: 0.3), .wait)
        XCTAssertEqual(plain.update(working: false, elapsed: 0.6), .wait)
        XCTAssertEqual(plain.update(working: false, elapsed: 2.7), .stopped)

        var stubborn = AgentInterruption(queuedMessage: false)
        XCTAssertEqual(stubborn.update(working: true, elapsed: 5), .wait)
        XCTAssertEqual(stubborn.update(working: true, elapsed: 10), .stillWorking)
    }

    func testAMessageNotPickedUpTakesOneMoreEscape() {
        var seen = AgentInterruption(queuedMessage: true)
        XCTAssertEqual(seen.update(working: false, elapsed: 0.3), .wait)
        XCTAssertEqual(seen.update(working: true, elapsed: 0.9), .escapeAgain)
        XCTAssertEqual(seen.update(working: true, elapsed: 1.2), .wait, "never a third")
        XCTAssertEqual(seen.update(working: false, elapsed: 1.5), .wait)
        XCTAssertEqual(seen.update(working: false, elapsed: 3.6), .stopped)

        var unseen = AgentInterruption(queuedMessage: true)
        XCTAssertEqual(unseen.update(working: true, elapsed: 1), .wait)
        XCTAssertEqual(unseen.update(working: true, elapsed: 2), .escapeAgain)
    }
}
