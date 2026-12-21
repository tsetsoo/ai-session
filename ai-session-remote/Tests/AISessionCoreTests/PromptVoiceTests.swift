import XCTest
@testable import AISessionCore

final class PromptVoiceTests: XCTestCase {
    private func prompt(_ screen: String) throws -> TerminalPrompt {
        try XCTUnwrap(TerminalPrompt.parse(screen: screen.components(separatedBy: "\n")))
    }

    func testReadsTheQuestionWhatItIsAboutAndNumberedOptions() throws {
        let spoken = PromptVoice.spoken(try prompt(TerminalPromptFixtures.claudeBash))
        let lines = spoken.components(separatedBy: "\n")
        XCTAssertEqual(lines.first, "Do you want to proceed?")
        XCTAssertEqual(lines[1], "Bash command. Create empty file made-by-test.txt. touch made-by-test.txt.")
        XCTAssertEqual(lines[2], "1: Yes.")
        XCTAssertEqual(lines[3], "2: Yes, and always allow access to promptlab from this project.", "a long path is said by its last part")
        XCTAssertEqual(lines[5], "4: No.")
        XCTAssertEqual(lines.last, "Say yes, no, or a number.")
        XCTAssertEqual(PromptVoice.spoken(try prompt(TerminalPromptFixtures.claudeQuestion)).components(separatedBy: "\n").last,
                       "Say a number.")
    }

    func testTheCommandIsReadAndNoiseLeftOut() throws {
        XCTAssertEqual(PromptVoice.about(try prompt(TerminalPromptFixtures.codexCommand).detail),
                       "Reason: Allow creating codex-made.txt in the current directory? Command: touch codex-made.txt.")
        XCTAssertEqual(PromptVoice.about(try prompt(TerminalPromptFixtures.claudeEdit).detail), "Edit file. a.txt.")
        XCTAssertEqual(PromptVoice.about(try prompt(TerminalPromptFixtures.codexPatch).detail), "Description: Apply proposed file edits.")
    }

    func testYesNoAndNumbersPickOptions() throws {
        let bash = try prompt(TerminalPromptFixtures.claudeBash)
        XCTAssertEqual(PromptVoice.answer("Yes.", to: bash), .option(0, text: nil))
        XCTAssertEqual(PromptVoice.answer("Yeah, go ahead", to: bash), .option(0, text: nil))
        XCTAssertEqual(PromptVoice.answer("No", to: bash), .option(3, text: nil))
        XCTAssertEqual(PromptVoice.answer("Option two.", to: bash), .option(1, text: nil))
        XCTAssertEqual(PromptVoice.answer("option to", to: bash), .option(1, text: nil))
        XCTAssertEqual(PromptVoice.answer("The third one", to: bash), .option(2, text: nil))
        XCTAssertEqual(PromptVoice.answer("4", to: bash), .option(3, text: nil))
        XCTAssertEqual(PromptVoice.answer("Option 9", to: bash), .unknown)
        XCTAssertEqual(PromptVoice.answer("Yes, and switch to auto mode", to: bash), .option(2, text: nil))
        XCTAssertEqual(PromptVoice.answer("What were the options?", to: bash), .repeatQuestion)
        XCTAssertEqual(PromptVoice.answer("Banana", to: bash), .unknown)
        XCTAssertEqual(PromptVoice.answer("to", to: bash), .unknown)
    }

    func testNoWithWordsAnswersAnOptionThatTakesThem() throws {
        let codex = try prompt(TerminalPromptFixtures.codexCommand)
        XCTAssertEqual(PromptVoice.answer("Yes", to: codex), .option(0, text: nil))
        XCTAssertEqual(PromptVoice.answer("No, use pnpm instead.", to: codex), .option(2, text: "use pnpm instead"))
        XCTAssertEqual(PromptVoice.answer("No.", to: codex), .option(2, text: nil))
        // Claude's plain "No" leaves Claude asking what to do instead: the words answer that.
        XCTAssertEqual(PromptVoice.answer("No, use pnpm", to: try prompt(TerminalPromptFixtures.claudeBash)), .option(3, text: "use pnpm"))
    }

    func testAQuestionTakesALabelOrTypedWords() throws {
        let question = try prompt(TerminalPromptFixtures.claudeQuestion)
        XCTAssertEqual(PromptVoice.answer("Green.", to: question), .option(1, text: nil))
        XCTAssertEqual(PromptVoice.answer("Purple with stripes", to: question), .option(3, text: "Purple with stripes"))
        XCTAssertEqual(PromptVoice.answer("Wait.", to: question), .unknown)
        XCTAssertEqual(PromptVoice.answer("Cancel", to: question), .unknown)
    }
}
