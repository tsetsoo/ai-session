@testable import AISessionCore
import XCTest

final class ChainTests: XCTestCase {
    private func step(_ n: Int, _ state: String = "pending", tool: String = "claude") -> ChainStep {
        ChainStep(id: "s\(n)", position: n, tool: tool, prompt: "Do \(n)", state: state)
    }

    private func chain(_ state: String, _ steps: [ChainStep], cwd: String? = nil) -> TodoChain {
        TodoChain(id: "c", todoId: "t", computerId: "mac", state: state, cwd: cwd, steps: steps)
    }

    private func client(_ body: String, status: Int = 200) -> TodoHubClient {
        StubURLProtocol.requests = []
        StubURLProtocol.handler = { _ in .init(status: status, body: body) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return TodoHubClient(baseURL: URL(string: "http://mac:8080")!, token: nil, session: URLSession(configuration: config))
    }

    private static let json = """
    {"id":"c","todo_id":"t","computer_id":"mac","state":"running","cwd":"/w","branch":"steps/c","created_at":"x","updated_at":"x",
     "steps":[{"id":"s1","position":1,"tool":"claude","prompt":"Plan","state":"done","note":"Planned","conversation_id":"k"},
              {"id":"s2","position":2,"tool":"codex","model":"gpt-6.1-sol","prompt":"Review","state":"blocked","reason":"Which branch?"}]}
    """

    func testReadsTheHubsChain() async throws {
        let chain = try await client(Self.json).chain(todoId: "t")
        XCTAssertEqual(chain?.steps.map(\.state), ["done", "blocked"])
        XCTAssertEqual(chain?.waiting?.reason, "Which branch?")
        XCTAssertEqual(chain?.summary, "Step 2 of 2 needs you")
        XCTAssertEqual(StubURLProtocol.requests.last?.url?.path, "/api/todos/t/chain")
    }

    func testATodoWithoutSteps() async throws {
        let chain = try await client(#"{"error":"This todo has no steps"}"#, status: 404).chain(todoId: "t")
        XCTAssertNil(chain)
    }

    func testSavesOnlyTheStepsNotStarted() async throws {
        let client = client(Self.json)
        var draft = ChainDraft(chain: chain("draft", [step(1), step(2)]))
        draft.rows[1].model = " opus "
        draft.add(offered: ChainDraft.tools)
        draft.rows[2].prompt = "New\n"
        _ = try await client.saveChain(todoId: "t", SaveChainRequest(computerId: "mac", steps: draft.steps))
        let request = try XCTUnwrap(StubURLProtocol.requests.last)
        XCTAssertEqual(request.httpMethod, "PUT")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["computer_id"] as? String, "mac")
        let steps = try XCTUnwrap(body["steps"] as? [[String: String]])
        XCTAssertEqual(steps, [
            ["id": "s1", "tool": "claude", "prompt": "Do 1"],
            ["id": "s2", "tool": "claude", "model": "opus", "prompt": "Do 2"],
            ["tool": "codex", "prompt": "New"],
        ])
    }

    func testAnOlderHubSaysItIsTooOld() async {
        do {
            _ = try await client("", status: 404).saveChain(todoId: "t", SaveChainRequest(computerId: nil, steps: []))
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? TodoHubError, .unsupported)
        }
    }

    func testActionsUseTheirOwnRoutes() async throws {
        let client = client(Self.json)
        for action in [ChainAction.start, .continue, .skip, .cancel] {
            _ = try await client.actOnChain(todoId: "t", action)
        }
        XCTAssertEqual(StubURLProtocol.requests.map { $0.url!.lastPathComponent }, ["start", "continue", "skip", "cancel"])
        XCTAssertTrue(StubURLProtocol.requests.allSatisfy { $0.httpMethod == "POST" })
    }

    func testSummaries() {
        XCTAssertEqual(chain("draft", [step(1), step(2)]).summary, "2 steps, not started")
        XCTAssertEqual(chain("draft", [step(1)]).summary, "1 step, not started")
        XCTAssertEqual(chain("running", [step(1, "queued"), step(2)]).summary, "Step 1 of 2 is waiting to start")
        XCTAssertEqual(chain("running", [step(1, "done"), step(2, "running", tool: "codex")]).summary, "Step 2 of 2 is running · Codex")
        XCTAssertEqual(chain("cancelled", [step(1, "done"), step(2)], cwd: "/w").summary, "Cancelled at step 2 of 2")
        XCTAssertEqual(chain("done", [step(1, "done"), step(2, "done")]).summary, "2 steps done")
        XCTAssertEqual(chain("done", [step(1, "done"), step(2, "skipped")]).summary, "2 steps over, 1 skipped")
        // A step added after the others finished.
        XCTAssertEqual(chain("done", [step(1, "done"), step(2)]).summary, "Step 2 of 2 hasn't started")
    }

    func testOnlyARunningChainWaitsForYou() {
        XCTAssertNotNil(chain("running", [step(1, "stopped")]).waiting)
        XCTAssertNil(chain("cancelled", [step(1, "stopped")]).waiting)
        XCTAssertNil(chain("running", [step(1, "running")]).waiting)
        XCTAssertFalse(chain("running", [step(1)]).canStart)
        XCTAssertTrue(chain("cancelled", [step(1)]).canStart)
        XCTAssertFalse(chain("done", [step(1, "done")]).canStart)
    }

    func testANewTodoStartsWithOneEmptyStep() {
        var draft = ChainDraft(chain: nil, offered: ["codex"])
        XCTAssertEqual(draft.rows.map(\.tool), ["codex"])
        XCTAssertFalse(draft.isDirty)
        XCTAssertEqual(draft.problem(offered: ["codex"], begun: 0), "Step 1 needs a prompt.")
        draft.rows[0].prompt = "Go"
        XCTAssertTrue(draft.isDirty)
        XCTAssertNil(draft.problem(offered: ["codex"], begun: 0))
    }

    func testEditingAndUndoingIsNotAChange() {
        var draft = ChainDraft(chain: chain("draft", [step(1), step(2)]))
        XCTAssertFalse(draft.isDirty)
        draft.move(draft.rows[0].id, by: 1)
        XCTAssertEqual(draft.rows.map(\.stepId), ["s2", "s1"])
        XCTAssertTrue(draft.isDirty)
        draft.move(draft.rows[0].id, by: 1)
        XCTAssertFalse(draft.isDirty)
        draft.move(draft.rows[0].id, by: -1)
        XCTAssertFalse(draft.isDirty)
    }

    func testRemovingTheLastWaitingStepIsAChange() {
        var draft = ChainDraft(chain: chain("running", [step(1, "running"), step(2)]))
        draft.rows = []
        XCTAssertTrue(draft.isDirty)
        XCTAssertEqual(draft.steps, [])
    }

    func testUntouchedStepsFollowTheHub() {
        var draft = ChainDraft(chain: chain("running", [step(1, "running"), step(2), step(3)]))
        draft.update(from: chain("running", [step(1, "done"), step(2, "queued"), step(3)]))
        XCTAssertEqual(draft.rows.map(\.stepId), ["s3"])
        XCTAssertFalse(draft.isDirty)
    }

    func testEditsSurviveAStepStarting() {
        var draft = ChainDraft(chain: chain("running", [step(1, "running"), step(2), step(3)]))
        draft.rows[0].prompt = "Too late"
        draft.rows[1].prompt = "Edited"
        draft.update(from: chain("running", [step(1, "done"), step(2, "queued"), step(3)]))
        XCTAssertEqual(draft.rows.map(\.prompt), ["Edited"])
        XCTAssertTrue(draft.isDirty)
    }

    func testEditsSurviveChangesFromAnotherDevice() {
        var draft = ChainDraft(chain: chain("draft", [step(1), step(2)]))
        draft.rows[1].prompt = "Edited"
        draft.update(from: chain("draft", [step(1), step(4)]))
        XCTAssertEqual(draft.rows.map(\.stepId), ["s1", nil, "s4"])
        XCTAssertEqual(draft.rows[1].prompt, "Edited")
    }

    func testAStepRemovedHereStaysRemoved() {
        var draft = ChainDraft(chain: chain("running", [step(1, "queued"), step(2), step(3)]))
        draft.rows.removeLast()
        draft.update(from: chain("running", [step(1, "running"), step(2), step(3)]))
        XCTAssertEqual(draft.rows.map(\.stepId), ["s2"])
    }

    func testAnEmptyNewRowIsReplacedByStepsFromElsewhere() {
        var draft = ChainDraft(chain: nil)
        draft.update(from: chain("draft", [step(1)]))
        XCTAssertEqual(draft.rows.map(\.stepId), ["s1"])
    }

    func testAddedStepsTakeTheOtherAgent() {
        var draft = ChainDraft(chain: chain("running", [step(1, "running")]))
        draft.add(offered: ChainDraft.tools, after: "claude")
        draft.add(offered: ChainDraft.tools)
        draft.add(offered: ["claude"])
        XCTAssertEqual(draft.rows.map(\.tool), ["codex", "claude", "claude"])
        XCTAssertTrue(draft.canAdd(begun: 6))
        XCTAssertFalse(draft.canAdd(begun: 7))
    }

    func testProblemsNameTheStep() {
        var draft = ChainDraft(chain: chain("running", [step(1, "running"), step(2)]))
        draft.rows[0].model = "no spaces allowed"
        XCTAssertEqual(draft.problem(offered: ChainDraft.tools, begun: 1), "Step 2 needs a valid model.")
        draft.rows[0].model = ""
        XCTAssertEqual(draft.problem(offered: ["codex"], begun: 1), "Step 2: Claude isn't installed on this computer.")
        draft.rows[0].prompt = String(repeating: "a", count: 8001)
        XCTAssertEqual(draft.problem(offered: ChainDraft.tools, begun: 1), "Step 2's prompt is longer than 8000 characters.")
    }
}
