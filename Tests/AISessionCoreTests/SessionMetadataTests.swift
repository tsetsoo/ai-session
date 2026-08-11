import XCTest
@testable import AISessionCore

final class SessionMetadataTests: XCTestCase {
    func testFilenameReplacesSlashes() {
        XCTAssertEqual(
            SessionMetadataStore.filename(for: "ai/claude/globex-revenue"),
            "ai__claude__globex-revenue.json"
        )
    }

    func testRoundTripJSON() throws {
        let meta = SessionMetadata(
            tool: .cursor,
            cwd: "~/programming/notes-app",
            title: "portfolio",
            startedAt: Date(timeIntervalSince1970: 1_700_000_000.123),
            cli: ["agent"]
        )
        let data = try meta.jsonData()
        let decoded = try SessionMetadata.from(jsonData: data)
        XCTAssertEqual(decoded, meta)
    }
}
