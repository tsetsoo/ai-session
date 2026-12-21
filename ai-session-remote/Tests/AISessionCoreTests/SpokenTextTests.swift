import XCTest
@testable import AISessionCore

final class SpokenTextTests: XCTestCase {
    func testMarkdownIsReadAsProseAndCodeIsNamedNotRead() {
        let text = "## Done\nThe **fix** is in `status.py`.\n```swift\nlet a = 1\n```\n- one\n- two"
        XCTAssertEqual(SpokenText.make(text), "Done\nThe fix is in status dot py.\n\nCode block.\n\none\ntwo")
    }

    func testInlineCodeIsSaidTheWayAPersonWould() {
        XCTAssertEqual(SpokenText.make("Edit `ReadAloud.swift` and `~/.ai-remote/bin`."),
                       "Edit Read Aloud dot swift and ~ slash dot ai-remote slash bin.")
        XCTAssertEqual(SpokenText.make("Run `/theme` with `max_tokens` on `v1.2`."),
                       "Run slash theme with max tokens on v1.2.")
        XCTAssertEqual(SpokenText.make("A plain e.g. stays."), "A plain e.g. stays.")
    }

    func testPartsPauseLongerBetweenParagraphs() {
        let parts = SpokenText.parts(SpokenText.make("## Done\nAll good.\n\nNext step.\n```\nx\n```"))
        XCTAssertEqual(parts, [
            SpokenPart(text: "Done", pause: SpokenText.linePause),
            SpokenPart(text: "All good.", pause: SpokenText.paragraphPause),
            SpokenPart(text: "Next step.", pause: SpokenText.paragraphPause),
            SpokenPart(text: "Code block.", pause: 0),
        ])
        XCTAssertEqual(SpokenText.parts("  \n"), [])
    }

    func testTableRowsAreReadAsSentences() {
        let text = "| Mac | State |\n|---|---|\n| fabrikam | idle |"
        XCTAssertEqual(SpokenText.make(text), "Mac, State.\nfabrikam, idle.")
    }

    func testLanguageIsDetectedPerMessage() {
        XCTAssertEqual(SpokenText.language(of: "The status service is running on all three Macs now."), "en")
        XCTAssertEqual(SpokenText.language(of: "Услугата за статус работи на всички три компютъра."), "bg")
    }

    func testTooLittleTextHasNoLanguage() {
        XCTAssertNil(SpokenText.language(of: "ok"))
        XCTAssertNil(SpokenText.language(of: "```\nx\n```"))
    }
    func testBriefReadsTheOpeningAndKeepsTheRestForReadMore() {
        let reply = "Fixed the flaky test.\n\nThe cause was a race in `status.py`.\n```\nx\n```\nThen I ran the suite."
        let brief = SpokenText.brief(reply)
        XCTAssertEqual(brief.text, "Fixed the flaky test.\n\nThe cause was a race in status dot py.")
        XCTAssertEqual(brief.rest, "Code block.\n\nThen I ran the suite.")
        XCTAssertEqual(SpokenText.brief("Done.").rest, nil)
    }

    func testBriefStopsAtTheWordLimitBetweenParagraphs() {
        let brief = SpokenText.brief("one two three.\n\nfour five six.\n\nseven eight.", words: 6)
        XCTAssertEqual(brief.text, "one two three.\n\nfour five six.")
        XCTAssertEqual(brief.rest, "seven eight.")
    }

    func testBriefCutsOneLongParagraphAfterASentence() {
        let brief = SpokenText.brief("One two three. Four five six. Seven eight nine. Ten eleven.", words: 4)
        XCTAssertEqual(brief.text, "One two three. Four five six.")
        XCTAssertEqual(brief.rest, "Seven eight nine. Ten eleven.")
    }
}
