import Foundation
import XCTest
@testable import AISessionCore

final class SafeLinkTests: XCTestCase {
    func testWebURLAcceptsHTTPAndHTTPSInAnyCase() {
        XCTAssertEqual(SafeLink.webURL("https://github.com/a/b")?.absoluteString, "https://github.com/a/b")
        XCTAssertNotNil(SafeLink.webURL("HTTP://x.io"))
    }

    func testWebURLRejectsEverythingElse() {
        for text in ["smb://h/s", "file:///x.command", "ssh://h", "javascript:alert(1)",
                     "https://", "/tmp/x", ""] {
            XCTAssertNil(SafeLink.webURL(text), text)
        }
    }

    func testStrippingUnsafeLinksKeepsTextAndWebLinks() throws {
        let parsed = try AttributedString(markdown: "[a](https://x.io) [b](smb://h/s) <vnc://h/x>",
                                          options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        let text = SafeLink.strippingUnsafeLinks(parsed)
        XCTAssertEqual(String(text.characters), String(parsed.characters))
        XCTAssertEqual(text.runs.compactMap(\.link).map(\.absoluteString), ["https://x.io"])
    }

    func testMarkdownKeepsWebLinksAndDropsOthers() {
        let text = SafeLink.markdown("[a](https://x.io) [b](smb://h/s)")
        XCTAssertEqual(String(text.characters), "a b")
        let links = text.runs.compactMap { run in run.link.map { (String(text[run.range].characters), $0) } }
        XCTAssertEqual(links.count, 1)
        XCTAssertEqual(links.first?.0, "a")
        XCTAssertEqual(links.first?.1.absoluteString, "https://x.io")
    }
}
