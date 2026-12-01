import AISessionCore
import XCTest
@testable import AISessionRemote

@MainActor
final class PhoneShellTests: XCTestCase {
    // MARK: Conversations filter

    func testConversationsDefaultToFirstPopulatedStatus() {
        XCTAssertEqual(ConversationListView.Filter.initial(counts: [2, 1, 3, 6]), .needsYou)
        XCTAssertEqual(ConversationListView.Filter.initial(counts: [0, 1, 3, 4]), .review)
        XCTAssertEqual(ConversationListView.Filter.initial(counts: [0, 0, 3, 3]), .working)
        XCTAssertEqual(ConversationListView.Filter.initial(counts: [0, 0, 0, 1]), .all)
        XCTAssertEqual(ConversationListView.Filter.initial(counts: [0, 0, 0, 0]), .review)
    }

    // MARK: Quick-add

    func testDictationGoesAfterTypedText() {
        XCTAssertEqual(QuickAdd.text(typed: "", dictated: "call Santé"), "call Santé")
        XCTAssertEqual(QuickAdd.text(typed: "Todo:", dictated: "call Santé"), "Todo: call Santé")
        XCTAssertEqual(QuickAdd.text(typed: "Todo: ", dictated: "call Santé"), "Todo: call Santé")
        XCTAssertEqual(QuickAdd.text(typed: "Todo:", dictated: ""), "Todo:")
    }
}
