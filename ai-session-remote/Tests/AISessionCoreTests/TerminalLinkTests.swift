import Foundation
import XCTest
@testable import AISessionCore

final class TerminalLinkTests: XCTestCase {
    func testAbsolutePathIsAFileTarget() throws {
        let path = "/Users/<user>/programming/globex-revenue/quarterly-pricing.html"
        guard case .file(let url) = try XCTUnwrap(TerminalLink.target(for: path, fileExists: { _ in true })) else {
            return XCTFail("expected a file target")
        }
        XCTAssertTrue(url.isFileURL)
        XCTAssertEqual(url.path, path)
    }

    func testPathCharactersAreLiteralRatherThanURLSyntax() throws {
        let path = "/tmp/price reports/café #1?100%20.html"
        guard case .file(let url) = try XCTUnwrap(TerminalLink.target(for: path, fileExists: { _ in true })) else {
            return XCTFail("expected a file target")
        }
        XCTAssertEqual(url.path, path)
        XCTAssertNil(url.query)
        XCTAssertNil(url.fragment)
    }

    func testHomePathIsExpanded() throws {
        guard case .file(let url) = try XCTUnwrap(TerminalLink.target(for: "~/a", fileExists: { _ in true })) else {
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
            XCTAssertEqual(TerminalLink.target(for: link, fileExists: { _ in true }),
                           .file(URL(fileURLWithPath: "/tmp/a b.md")), link)
        }
    }

    func testLineSuffixIsDroppedUnlessTheFileHasThatName() {
        for link in ["/r/a.swift:12", "/r/a.swift:12:3", "/r/a.swift:12-20", "file:///r/a.swift:12"] {
            XCTAssertEqual(TerminalLink.target(for: link, fileExists: { $0 == "/r/a.swift" }),
                           .file(URL(fileURLWithPath: "/r/a.swift")), link)
        }
        XCTAssertEqual(TerminalLink.target(for: "/r/a:12", fileExists: { $0 == "/r/a:12" }),
                       .file(URL(fileURLWithPath: "/r/a:12")))
    }

    func testRelativePathsStartInTheConversationFolder() {
        for (link, path) in [("src/a.swift:12", "/w/repo/src/a.swift"), ("./a.md", "/w/repo/a.md"),
                             ("../b/c.md", "/w/b/c.md"), ("../../../../x/y", "/x/y")] {
            XCTAssertEqual(TerminalLink.target(for: link, folder: "/w/repo", fileExists: { $0 == path }),
                           .file(URL(fileURLWithPath: path)), link)
        }
    }

    func testADetectedPathThatRunsIntoTheSentenceStillFindsTheFile() {
        XCTAssertEqual(TerminalLink.target(for: "src/a.swift:3 e.g.", folder: "/w", fileExists: { $0 == "/w/src/a.swift" }),
                       .file(URL(fileURLWithPath: "/w/src/a.swift")))
    }

    func testAPathWithNothingThereIsMissing() {
        XCTAssertEqual(TerminalLink.target(for: "src/a.swift:3", folder: "/w", fileExists: { _ in false }),
                       .missing("/w/src/a.swift"))
    }

    func testPathsOnAnotherComputerAreNeverLookedUpHere() {
        func remote(_ link: String, _ folder: String?) -> TerminalLinkTarget? {
            TerminalLink.target(for: link, folder: folder, isLocal: false, fileExists: { path in
                XCTFail("looked up \(path)")
                return true
            })
        }
        XCTAssertEqual(remote("/r/a.swift:12", nil), .remote("/r/a.swift"))
        XCTAssertEqual(remote("~/a.md", nil), .remote("~/a.md"))
        XCTAssertEqual(remote("src/a.md", "~/repo"), .remote("~/repo/src/a.md"))
        XCTAssertEqual(remote("https://x.io", "~/repo"), .web(URL(string: "https://x.io")!))
    }

    func testAFolderDoesNotLetOtherSchemesThrough() {
        for link in ["smb://h/s", "vnc://h", "file://h/x", "mailto:a@b.c", "x:y/z", "$HOME/a.md", "report", ""] {
            XCTAssertNil(TerminalLink.target(for: link, folder: "/w"), link)
        }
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
