import Foundation
import XCTest
@testable import AISessionCore

final class TerminalLinkTests: XCTestCase {
    func testAbsolutePathIsAFileTarget() throws {
        let path = "/Users/<user>/programming/globex-revenue/quarterly-pricing.html"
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

    func testLocalFileHyperlinksAreFileTargets() {
        for link in ["file:///tmp/a%20b.md", "file://localhost/tmp/a%20b.md"] {
            XCTAssertEqual(TerminalLink.target(for: link), .file(URL(fileURLWithPath: "/tmp/a b.md")), link)
        }
    }

    func testLineSuffixIsDroppedUnlessTheFileHasThatName() {
        for link in ["/r/a.swift:12", "/r/a.swift:12:3", "file:///r/a.swift:12"] {
            XCTAssertEqual(TerminalLink.target(for: link, fileExists: { _ in false }),
                           .file(URL(fileURLWithPath: "/r/a.swift")), link)
        }
        XCTAssertEqual(TerminalLink.target(for: "/r/a:12", fileExists: { $0 == "/r/a:12" }),
                       .file(URL(fileURLWithPath: "/r/a:12")))
    }

    func testDisguisedTargetsAreRefused() {
        for link in ["https://x.io/\u{202E}gpj", "/tmp/a\nb", "file:///tmp/a%0Ab"] {
            XCTAssertNil(TerminalLink.target(for: link), link)
        }
    }

    func testOtherSchemesAndRelativePathsAreRefused() {
        for link in ["smb://h/s", "vnc://h", "file://h/x", "mailto:a@b.c", "",
                     "report.html", "./report.html", "../report.html"] {
            XCTAssertNil(TerminalLink.target(for: link), link)
        }
    }
}
