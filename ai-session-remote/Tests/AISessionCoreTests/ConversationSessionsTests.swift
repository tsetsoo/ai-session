@testable import AISessionCore
import XCTest

/// Earlier Threads: the sessions a conversation has had (`GET /api/conversations/{id}/sessions`).
final class ConversationSessionsTests: XCTestCase {
    func testSessionsDecode() throws {
        let json = #"[{"session_id":"01a238f3-e72e","last_activity":"2026-12-02T10:00:00Z","current":true},{"session_id":"01a2330a","title":"Best theme","first_activity":"2026-12-01T09:00:00Z","current":false},{"session_id":"old"}]"#
        let sessions = try TodoHubClient.makeDecoder().decode([ConversationSession].self, from: Data(json.utf8))
        XCTAssertEqual(sessions.map(\.id), ["01a238f3-e72e", "01a2330a", "old"])
        XCTAssertEqual(sessions.map(\.current), [true, false, false])
        XCTAssertEqual(sessions[1].title, "Best theme")
        XCTAssertNil(sessions[0].title)
        XCTAssertEqual(sessions[0].lastActivity, "2026-12-02T10:00:00Z")
        XCTAssertNotNil(HubDates.date(from: sessions[1].firstActivity!))
    }
}
