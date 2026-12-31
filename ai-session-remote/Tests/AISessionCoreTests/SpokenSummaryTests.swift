import Foundation
import XCTest
@testable import AISessionCore

final class SpokenSummaryTests: XCTestCase {
    private func decode(_ role: String, _ text: String) throws -> ConversationMessage {
        let data = try JSONSerialization.data(withJSONObject: [["id": "1.0", "role": role, "text": text]])
        return try XCTUnwrap(ConversationMessage.decodeList(data).first)
    }

    func testTheNoteIsTakenOffAgain() throws {
        for message in ["Run the tests", "Два реда\n\nтекст (със скоби)", "  spaces stay  "] {
            let sent = SpokenSummary.asking(message)
            XCTAssertTrue(sent.hasPrefix(message + "\n\n(Voice Mode: "))
            XCTAssertEqual(try decode("user", sent).text, message)
            // An agent may log the message with other whitespace at the end.
            XCTAssertEqual(try decode("user", sent + "\n").text, message)
        }
    }

    func testAgentCommandsGetNoNote() {
        for command in ["/compact", " /model opus", "!ls", "", "  "] {
            XCTAssertEqual(SpokenSummary.asking(command), command)
        }
    }

    func testOrdinaryUserTextIsKept() throws {
        for text in [
            "What does (Voice Mode: 🔊 x) mean?",
            "Explain this:\n\n(Voice Mode: a setting)",
            "Explain this:\n\n(Voice Mode: 🔊 a line)\n\nand this",
            "Reply\n🔊 not an agent",
        ] {
            XCTAssertEqual(try decode("user", text).text, text)
        }
    }

    func testTheSpokenLineLeavesTheReply() throws {
        let reply = try decode("assistant", "Fixed `add`.\n\n- one\n- two\n\n🔊 I fixed the bug. Shall I commit it?\n")
        XCTAssertEqual(reply.text, "Fixed `add`.\n\n- one\n- two")
        XCTAssertEqual(reply.spoken, "I fixed the bug. Shall I commit it?")
        XCTAssertEqual(try decode("assistant", "Готово.\n🔊 Поправих грешката.").spoken, "Поправих грешката.")
    }

    func testAReplyThatIsOnlyTheLineKeepsItsWords() throws {
        let reply = try decode("assistant", "🔊 No.")
        XCTAssertEqual(reply.text, "No.")
        XCTAssertEqual(SpokenSummary.brief(reply), SpokenBrief(text: "No.", rest: nil))
    }

    func testOtherRepliesAreVerbatim() throws {
        for text in [
            "Done.  \n\n",
            "🔊 First line.\n\nThen more.",
            "Code:\n```\n🔊 x\n```",
            "Unclosed:\n```\n🔊 x",
            "Nothing said.\n🔊 ",
            "The 🔊 icon",
            "",
        ] {
            let reply = try decode("assistant", text)
            XCTAssertEqual(reply.text, text)
            XCTAssertNil(reply.spoken)
        }
    }

    func testReadMoreIsTheReplyFromTheStart() throws {
        let reply = try decode("assistant", "Fixed it in `status.py`.\n\nAll pass.\n\n🔊 It is fixed.")
        XCTAssertEqual(SpokenSummary.brief(reply), SpokenBrief(text: "It is fixed.", rest: "Fixed it in status dot py.\n\nAll pass."))
        let plain = try decode("assistant", "Fixed it.")
        XCTAssertEqual(SpokenSummary.brief(plain), SpokenBrief(text: "Fixed it.", rest: nil))
    }

    func testATooLongLineIsCutLikeAReply() throws {
        let line = Array(repeating: "Nine words are in this one sentence right here.", count: 12).joined(separator: " ")
        let brief = SpokenSummary.brief(try decode("assistant", "Body.\n\n🔊 " + line))
        XCTAssertLessThan(SpokenText.wordCount(brief.text), 75)
        XCTAssertTrue(try XCTUnwrap(brief.rest).hasSuffix("\n\nBody."))
    }

    func testAVoiceMessageConfirmsItsSend() throws {
        let entry = try decode("user", SpokenSummary.asking("Run the tests"))
        let other = PendingSend(text: "Something else", afterCount: 0)
        let send = PendingSend(text: "Run the tests", afterCount: 0)
        // Matched by its words, not merely as the oldest one waiting.
        XCTAssertEqual(ChatTimeline.unconfirmed([other, send], in: [entry]).map(\.id), [other.id])
    }
}
