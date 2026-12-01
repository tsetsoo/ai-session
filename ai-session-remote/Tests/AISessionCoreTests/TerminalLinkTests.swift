import Foundation
import XCTest
@testable import AISessionCore

final class TerminalLinkTests: XCTestCase {
    func testAbsolutePathIsAFileTarget() throws {
        let path = "/Users/tsvetelinpantev/programming/sigma-revenue/rosslyn-period-pricing.html"
        guard case .file(let url) = try XCTUnwrap(TerminalLink.target(for: path)) else {
            return XCTFail("expected a file target")
        }
        XCTAssertTrue(url.isFileURL)
        XCTAssertEqual(url.path, path)
    }

    func testPathCharactersAreLiteralRatherThanURLSyntax() throws {
        let path = "/tmp/price reports/café #1?100%20.html"
        guard case .file(let url) = try XCTUnwrap(TerminalLink.target(for: path)) else {
            return XCTFail("expected a file target")
        }
        XCTAssertEqual(url.path, path)
        XCTAssertNil(url.query)
        XCTAssertNil(url.fragment)
    }

    func testHomePathIsExpanded() throws {
        guard case .file(let url) = try XCTUnwrap(TerminalLink.target(for: "~/a")) else {
            return XCTFail("expected a file target")
        }
        XCTAssertEqual(url.path, FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("a").path)
    }

    func testWebLinksAreWebTargets() throws {
        let target = try XCTUnwrap(TerminalLink.target(for: "https://x.io"))
        XCTAssertEqual(target, .web(URL(string: "https://x.io")!))
    }

    func testOtherSchemesAndRelativePathsAreRefused() {
        for link in ["smb://h/s", "vnc://h", "file:///x.command", "mailto:a@b.c", "",
                     "report.html", "./report.html", "../report.html"] {
            XCTAssertNil(TerminalLink.target(for: link), link)
        }
    }
}
