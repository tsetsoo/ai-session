import XCTest
@testable import AISessionCore

final class VoiceProgressTests: XCTestCase {
    private let user = ConversationMessage(id: "1.0", role: .user, text: "Fix it")

    private func step(_ id: String, _ kind: ActivityKind = .edit, _ target: String? = "/repo/App/Composer.swift", name: String? = nil) -> ConversationMessage {
        ConversationMessage(id: id, role: .activity, text: "", kind: kind, target: target, name: name)
    }

    func testTicksForNewStepsOnly() {
        var progress = VoiceProgress()
        XCTAssertNil(progress.update(entries: [user, step("2.0")], elapsed: 0), "already there when it started")
        XCTAssertNil(progress.update(entries: [user, step("2.0")], elapsed: 1))
        XCTAssertEqual(progress.update(entries: [user, step("2.0"), step("3.0")], elapsed: 2), .step)
        XCTAssertNil(progress.update(entries: [user, step("2.0"), step("3.0")], elapsed: 3))
    }

    func testSaysWhatItIsDoingThenThatNothingIsNew() {
        var progress = VoiceProgress()
        let entries = [user, step("2.0"), step("3.0", .run, "cd app && swift test")]
        XCTAssertNil(progress.update(entries: entries, elapsed: 0))
        XCTAssertEqual(progress.update(entries: entries, elapsed: 20), .say("Running tests. 2 steps so far."))
        XCTAssertNil(progress.update(entries: entries, elapsed: 64))
        XCTAssertEqual(progress.update(entries: entries, elapsed: 65), .say("Nothing new for 1 minute. The last step was running tests."))
        XCTAssertNil(progress.update(entries: entries, elapsed: 154), "reports get rarer while nothing happens")
        XCTAssertEqual(progress.update(entries: entries, elapsed: 155), .say("Nothing new for 3 minutes. The last step was running tests."))
        XCTAssertEqual(progress.update(entries: entries + [step("4.0")], elapsed: 156), .step)
    }

    func testNoStepsAndNoTranscript() {
        var progress = VoiceProgress()
        XCTAssertEqual(progress.update(entries: [step("0.0"), user], elapsed: 20), .say("No steps yet, 20 seconds in."),
                       "the last turn's steps don't count")
        var unreadable = VoiceProgress()
        XCTAssertNil(unreadable.update(entries: nil, elapsed: 5))
        XCTAssertEqual(unreadable.update(entries: nil, elapsed: 20), .say("It’s still working, but I can’t load what it’s doing."))
        XCTAssertNil(unreadable.update(entries: nil, elapsed: 21))
    }

    func testAMessageSentMidTaskDoesNotStartTheCountAgain() {
        var progress = VoiceProgress()
        let before = [user, step("2.0")]
        XCTAssertNil(progress.update(entries: before, elapsed: 0))
        XCTAssertNil(progress.update(entries: before, elapsed: 12))
        let told = before + [ConversationMessage(id: "3.0", role: .user, text: "Skip the slow tests")]
        XCTAssertEqual(progress.answer(entries: told, elapsed: 13), "Editing Composer.swift.", "still on the step from before")
        let more = told + [step("4.0")]
        XCTAssertEqual(progress.update(entries: more, elapsed: 14), .step)
        XCTAssertEqual(progress.answer(entries: more, elapsed: 15), "Editing Composer.swift. 2 steps so far.")
        XCTAssertNil(progress.update(entries: more, elapsed: 20), "just told")
    }

    func testTheLastTurnsStepsDoNotCountWhenItsMessageArrivesLate() {
        var progress = VoiceProgress()
        let old = [user, step("2.0"), step("3.0")]
        XCTAssertNil(progress.update(entries: old, elapsed: 0))
        let new = old + [ConversationMessage(id: "4.0", role: .user, text: "Next"), step("5.0")]
        XCTAssertEqual(progress.update(entries: new, elapsed: 2), .step)
        XCTAssertEqual(progress.answer(entries: new, elapsed: 3), "Editing Composer.swift.")
    }

    func testStepsAsSpoken() {
        XCTAssertEqual(VoiceProgress.doing(step("1", .read, "/a/b/Notes.md")), "Reading Notes.md")
        XCTAssertEqual(VoiceProgress.doing(step("1", .search, #"func \w+"#)), "Searching")
        XCTAssertEqual(VoiceProgress.doing(step("1", .run, "npm run build")), "Building")
        XCTAssertEqual(VoiceProgress.doing(step("1", .run, "cat tests/build.log")), "Running a command")
        XCTAssertEqual(VoiceProgress.doing(step("1", .other, "Explore", name: "Agent")), "Handing work to another agent")
    }
}
