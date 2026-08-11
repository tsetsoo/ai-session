import XCTest
import Foundation
@testable import AISessionCore

final class TmuxListParserTests: XCTestCase {
    func testParseSplitsAIAndOther() {
        let output = """
        ai/claude/globex-revenue: 1 windows (created …)
        ai/codex/overnight: 1 windows (created …)
        random: 1 windows (created …)
        """
        let result = TmuxListParser.parse(listSessionsOutput: output)
        XCTAssertEqual(result.ai.map(\.tmuxName), ["ai/claude/globex-revenue", "ai/codex/overnight"])
        XCTAssertEqual(result.other.map(\.tmuxName), ["random"])
        XCTAssertTrue(result.ai.allSatisfy(\.isAIManaged))
        XCTAssertTrue(result.other.allSatisfy { !$0.isAIManaged })
    }

    func testParseFormatNamesOnly() {
        let output = "ai/claude/globex-revenue\nai/codex/overnight\nrandom\n"
        let result = TmuxListParser.parse(listSessionsOutput: output)
        XCTAssertEqual(result.ai.map(\.tmuxName), ["ai/claude/globex-revenue", "ai/codex/overnight"])
        XCTAssertEqual(result.other.map(\.tmuxName), ["random"])
    }

    func testParseAIFields() throws {
        let result = TmuxListParser.parse(listSessionsOutput: "ai/claude/globex-revenue\n")
        let session = try XCTUnwrap(result.ai.first)
        XCTAssertEqual(session.tool, .claude)
        XCTAssertEqual(session.slug, "globex-revenue")
        XCTAssertNil(session.cwd)
        XCTAssertTrue(session.isAIManaged)
    }

    func testParseOtherFields() throws {
        let result = TmuxListParser.parse(listSessionsOutput: "random\n")
        let session = try XCTUnwrap(result.other.first)
        XCTAssertNil(session.tool)
        XCTAssertEqual(session.slug, "random")
        XCTAssertFalse(session.isAIManaged)
    }

    func testParseEmptyOutput() {
        let result = TmuxListParser.parse(listSessionsOutput: "")
        XCTAssertTrue(result.ai.isEmpty)
        XCTAssertTrue(result.other.isEmpty)
    }

    func testParseActivityAndStatus() throws {
        let now = Date(timeIntervalSince1970: 1_000)
        let output = "ai/claude/recent\t970\t1\nai/codex/old\t900\t0\nrandom\t\t0\n"
        let result = TmuxListParser.parse(listSessionsOutput: output, now: now)
        XCTAssertEqual(result.ai[0].status, .busy)
        XCTAssertEqual(result.ai[0].lastActivityAt, Date(timeIntervalSince1970: 970))
        XCTAssertEqual(result.ai[1].status, .idle)
        XCTAssertEqual(result.other[0].status, .unknown)
    }

    func testParseAgentStatuses() {
        let output = """
        ---ai__claude__demo.json---
        {"status":"waiting"}
        ---ai__codex__other.json---
        {"status":"busy"}
        """
        XCTAssertEqual(
            TmuxListParser.parseAgentStatuses(output: output),
            ["ai/claude/demo": .waiting, "ai/codex/other": .busy]
        )
    }
}
