import XCTest
@testable import AISessionRemote

final class TerminalClipboardTests: XCTestCase {
    func testUTF8PayloadBecomesPasteboardText() {
        let url = "https://claude.ai/oauth/authorize?code=abc"
        XCTAssertEqual(TerminalClipboard.pasteboardText(from: Data(url.utf8)), url)
    }

    func testEmptyPayloadIsAClear() {
        XCTAssertEqual(TerminalClipboard.pasteboardText(from: Data()), "")
    }

    func testInvalidUTF8DoesNotReplaceThePasteboard() {
        XCTAssertNil(TerminalClipboard.pasteboardText(from: Data([0xFF, 0xFE])))
    }

    func testBackgroundTerminalIsRefused() {
        XCTAssertFalse(TerminalClipboard.accepts(text: "abc", isFrontmost: false, secondsSinceUserInput: 0.5))
    }

    func testNoRecentInputIsRefused() {
        XCTAssertFalse(TerminalClipboard.accepts(text: "abc", isFrontmost: true, secondsSinceUserInput: nil))
        XCTAssertFalse(TerminalClipboard.accepts(text: "abc", isFrontmost: true, secondsSinceUserInput: 3))
    }

    func testEmptyTextIsRefused() {
        XCTAssertFalse(TerminalClipboard.accepts(text: "", isFrontmost: true, secondsSinceUserInput: 0.5))
    }

    func testOversizedTextIsRefused() {
        let big = String(repeating: "a", count: 100_001)
        XCTAssertFalse(TerminalClipboard.accepts(text: big, isFrontmost: true, secondsSinceUserInput: 0.5))
        let limit = String(repeating: "a", count: 100_000)
        XCTAssertTrue(TerminalClipboard.accepts(text: limit, isFrontmost: true, secondsSinceUserInput: 0.5))
    }

    func testFrontmostRecentInputIsAccepted() {
        XCTAssertTrue(TerminalClipboard.accepts(text: "abc", isFrontmost: true, secondsSinceUserInput: 0.5))
        XCTAssertTrue(TerminalClipboard.accepts(text: "abc", isFrontmost: true, secondsSinceUserInput: 2))
    }

    func testSanitizedDropsControlCharacters() {
        XCTAssertEqual(TerminalClipboard.sanitized("a\u{1b}[31mb\rc"), "a[31mbc")
        XCTAssertEqual(TerminalClipboard.sanitized("a\nb\tc\u{7f}"), "a\nb\tc")
    }
}
