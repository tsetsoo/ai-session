@testable import AISessionCore
import XCTest

final class WatchTests: XCTestCase {
    static func issueJSON(id: String = "i1", state: String = "open", taken: String? = nil, outcome: String? = nil) -> String {
        func q(_ v: String?) -> String { v.map { "\"\($0)\"" } ?? "null" }
        return """
        {"id":"\(id)","watcher":"sentry","key":"sentry:\(id)","job_id":"w","project_id":"ps","title":"GO-HTTP-9: boom",
         "details":"handler.go","url":"https://s/1","folder":"globex-revenue-backend","state":"\(state)","taken_run_id":\(q(taken)),
         "todo_id":\(q(taken.map { "t-\($0)" })),"outcome":\(q(outcome)),"outcome_note":null,"resolve_error":null,
         "first_seen":"2026-11-03 07:00:00","last_seen":"2026-11-03 08:00:00","cleared_at":null,"updated_at":"x"}
        """
    }

    private func issue(state: String = "open", taken: String? = nil, outcome: String? = nil) throws -> WatchIssue {
        try TodoHubClient.makeDecoder().decode(WatchIssue.self, from: Data(Self.issueJSON(state: state, taken: taken, outcome: outcome).utf8))
    }

    private func client() -> TodoHubClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return TodoHubClient(baseURL: URL(string: "http://pi.tailnet:8080")!, token: "s3cret", session: URLSession(configuration: config))
    }

    override func setUp() {
        super.setUp()
        StubURLProtocol.requests = []
        StubURLProtocol.handler = nil
    }

    func testWatchActionRoundTrips() throws {
        let json = #"{"kind":"watch","project_id":"ps","computer_id":"mac","watcher":"sentry","debug_tool":"claude","prompt":"Be brief."}"#
        let action = try TodoHubClient.makeDecoder().decode(JobAction.self, from: Data(json.utf8))
        guard case let .watch(watch) = action else { return XCTFail("\(action)") }
        XCTAssertEqual(watch, WatchJobAction(projectId: "ps", computerId: "mac", watcher: "sentry", debugTool: "claude", prompt: "Be brief."))
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: TodoHubClient.makeEncoder().encode(action)) as? [String: Any])
        XCTAssertEqual(encoded["kind"] as? String, "watch")
        XCTAssertEqual(encoded["debug_tool"] as? String, "claude")
        XCTAssertEqual(encoded["computer_id"] as? String, "mac")
    }

    func testIssueGroupsFollowStateAndOutcome() throws {
        XCTAssertEqual(try issue().group, .waiting)
        XCTAssertEqual(try issue(taken: "r1").group, .working)
        XCTAssertEqual(try issue(taken: "r1", outcome: "needs_you").group, .needsYou)
        XCTAssertEqual(try issue(taken: "r1", outcome: "cant_fix").group, .cantFix)
        XCTAssertEqual(try issue(taken: "r1", outcome: "fixed").group, .fixed)
        XCTAssertEqual(try issue(state: "resolving", taken: "r1", outcome: "fixed").group, .resolving)
        XCTAssertEqual(try issue(taken: "r1").todoId, "t-r1")
        XCTAssertEqual(WatchIssueGroup.fixed.title, "Fixed on a branch · waiting for your merge")
    }

    func testGroupingDropsEmptyGroupsInOrder() throws {
        let issues = [try issue(taken: "r1", outcome: "fixed"), try issue(), try issue(taken: "r2")]
        let groups = WatchIssueGrouping.grouped(issues)
        XCTAssertEqual(groups.map(\.group), [.waiting, .working, .fixed])
        XCTAssertEqual(groups.map(\.issues.count), [1, 1, 1])
    }

    func testWatchDraftRoundTripsAndNeedsComputer() {
        var draft = JobDraft.new(defaultProjectID: "ps")
        draft.kind = .watch
        draft.name = "Globex Sentry"
        XCTAssertFalse(draft.canSave, "a watch job needs its computer")
        draft.computerId = "mac"
        XCTAssertTrue(draft.canSave)
        XCTAssertEqual(draft.watcher, "sentry")
        XCTAssertEqual(draft.debugTool, "claude")
        guard case let .watch(action) = draft.action else { return XCTFail("\(draft.action)") }
        XCTAssertEqual(action, WatchJobAction(projectId: "ps", computerId: "mac", watcher: "sentry", debugTool: "claude", prompt: ""))
        draft.debugTool = ""
        guard case let .watch(pushOnly) = draft.action else { return XCTFail() }
        XCTAssertNil(pushOnly.debugTool)
        let job = SchedulerJob(id: "w", name: "Globex Sentry", enabled: true, trigger: .cron("*/10 * * * *"), action: draft.action,
                               maxRunsPerDay: 4, createdAt: "x", updatedAt: "x")
        let back = JobDraft(job: job)
        XCTAssertEqual(back.kind, .watch)
        XCTAssertEqual(back.computerId, "mac")
        XCTAssertEqual(back.debugTool, "")
        XCTAssertEqual(JobDraft.watchCron, "*/10 * * * *")
    }

    func testScrapeHealthTemplateRequiresComputerAndProject() throws {
        let json = """
        {"name":"scrape-health-watcher","title":"Scrape health","description":"Checks the report",
         "cron":"*/10 * * * *","tool":"claude","priority":"urgent","limit":"always",
         "project":"choose","prompt":"","watcher":"scrape-health","runbook":"Review evidence","computer_id":"mac"}
        """
        let template = try TodoHubClient.makeDecoder().decode(JobTemplate.self, from: Data(json.utf8))
        var draft = JobDraft(template: template, projects: [])
        XCTAssertFalse(draft.canSave)
        XCTAssertEqual(draft.watcherTemplateRunbook, "Review evidence")
        draft.chooseProject("ps", name: "Sundial")
        XCTAssertFalse(draft.canSave)
        draft.computerId = "mac"
        XCTAssertTrue(draft.canSave)
        XCTAssertEqual(draft.trigger, .cron("*/10 * * * *"))
        guard case let .watch(watch) = draft.createRequest.action else { return XCTFail("Expected a watcher") }
        XCTAssertEqual(watch, WatchJobAction(projectId: "ps", computerId: "mac", watcher: "scrape-health", debugTool: "claude", prompt: ""))
    }

    func testWatcherTemplatesAppearOnceAcrossEligibleComputers() throws {
        let json = """
        {"name":"scrape-health-watcher","title":"Scrape health","description":"Checks the report",
         "cron":"*/10 * * * *","tool":"claude","priority":"urgent","limit":"always",
         "project":"choose","prompt":"","watcher":"scrape-health","runbook":"Review evidence","computer_id":"mac"}
        """
        let first = try TodoHubClient.makeDecoder().decode(JobTemplate.self, from: Data(json.utf8))
        var second = first
        second.computerId = "fabrikam"
        var plugin = first
        plugin.name = "weekly-upkeep"
        plugin.watcher = nil
        var secondPlugin = plugin
        secondPlugin.computerId = second.computerId
        let offered = JobTemplate.offered([first, second, plugin, secondPlugin], projectComputerIds: ["mac", "fabrikam"])
        XCTAssertEqual(offered.map(\.id), [first.id, plugin.id, secondPlugin.id])
        XCTAssertEqual(JobTemplate.offered([first, second, plugin], projectComputerIds: []).map(\.id), [first.id])
    }

    func testIssueDecodesNewFieldsAndOldHub() throws {
        let old = try issue(taken: "r1", outcome: "fixed")
        XCTAssertNil(old.branch)
        XCTAssertNil(old.mergeRequestState)
        XCTAssertEqual(old.commits, [])
        var json = Self.issueJSON(taken: "r1", outcome: "fixed")
        json.removeLast()
        json += #","branch":"scheduled/debug-sentry-x","worktree":"~/.ai-remote/worktrees/p/r1","commits":["5c36409e"],"merge_request_state":"opened","merge_request_message":"https://gitlab.com/example/app/-/merge_requests/123"}"#
        let new = try TodoHubClient.makeDecoder().decode(WatchIssue.self, from: Data(json.utf8))
        XCTAssertEqual(new.branch, "scheduled/debug-sentry-x")
        XCTAssertEqual(new.worktree, "~/.ai-remote/worktrees/p/r1")
        XCTAssertEqual(new.commits, ["5c36409e"])
        XCTAssertEqual(new.mergeRequestState, "opened")
        XCTAssertEqual(new.mergeRequestMessage, "https://gitlab.com/example/app/-/merge_requests/123")
        XCTAssertEqual(new.nextSteps(resolveLabel: nil).first, "Review the fix in GitLab.")
    }

    func testOutcomeTextAndNextStepsPerGroup() throws {
        let fixed = try issue(taken: "r1", outcome: "fixed")
        XCTAssertEqual(fixed.outcomeText, "Fixed by the conversation")
        XCTAssertEqual(fixed.nextSteps(resolveLabel: "Resolve in Sentry"), [
            "Review the fix in the conversation.",
            "Merge the branch and deploy it yourself. Nothing was merged, pushed or deployed.",
            "Then press Resolve in Sentry. If the fix didn't hold, press Try Again.",
        ])
        XCTAssertEqual(fixed.nextSteps(resolveLabel: nil).last, "If the fix didn't hold, press Try Again.",
                       "a watcher that can't resolve gets no Resolve step")
        XCTAssertFalse(try issue(taken: "r1", outcome: "cant_fix").nextSteps(resolveLabel: nil).joined().contains("Resolve"))
        XCTAssertTrue(fixed.canRetry, "a fix that didn't hold can be tried again")
        XCTAssertEqual(try issue(taken: "r1", outcome: "needs_you").nextSteps(resolveLabel: "Resolve").first,
                       "Answer the question in the conversation.")
        XCTAssertEqual(try issue(taken: "r1", outcome: "cant_fix").outcomeText, "Can't be fixed in code")
        XCTAssertEqual(try issue().outcomeText, "Waiting for a conversation")
        XCTAssertEqual(try issue(taken: "r1").outcomeText, "Being worked on")
        XCTAssertEqual(try issue(state: "cleared").outcomeText, "Cleared")
    }

    func testWatcherInfoMissingSettings() throws {
        let json = #"{"name":"sentry","title":"Sentry","description":"d","resolve":true,"resolve_label":"Resolve in Sentry","settings":[{"key":"SENTRY_TOKEN","label":"Token","secret":true,"set":true},{"key":"SENTRY_ORG","label":"Org","secret":false,"set":false},{"key":"SENTRY_API","label":"API","secret":false,"set":false,"optional":true},{"key":"OLD","label":"Old hub","secret":false,"set":true}]}"#
        let info = try TodoHubClient.makeDecoder().decode(WatcherInfo.self, from: Data(json.utf8))
        XCTAssertEqual(info.missingSettings.map(\.key), ["SENTRY_ORG"])
        XCTAssertEqual(info.resolveLabel, "Resolve in Sentry")
    }

    func testClientListsWatchers() async throws {
        StubURLProtocol.handler = { _ in .init(status: 200, body: #"[{"name":"sentry","title":"Sentry","description":"","settings":[],"resolve":false,"resolve_label":null}]"#) }
        let watchers = try await client().listWatchers(computerId: "mac")
        XCTAssertEqual(watchers.map(\.name), ["sentry"])
        XCTAssertEqual(StubURLProtocol.requests.last?.url?.path, "/api/computers/mac/watchers")
    }

    func testClientListsResolvesAndRetriesWatchIssues() async throws {
        StubURLProtocol.handler = { _ in .init(status: 200, body: "[\(Self.issueJSON())]") }
        let issues = try await client().listWatchIssues(state: "recent")
        XCTAssertEqual(issues.first?.key, "sentry:i1")
        let url = try XCTUnwrap(StubURLProtocol.requests.last?.url)
        XCTAssertEqual(url.path, "/api/watch/issues")
        XCTAssertEqual(url.query, "state=recent")
        StubURLProtocol.handler = { _ in .init(status: 200, body: #"{"ok":true}"#) }
        try await client().resolveWatchIssue(id: "i1")
        XCTAssertEqual(StubURLProtocol.requests.last?.url?.path, "/api/watch/issues/i1/resolve")
        XCTAssertEqual(StubURLProtocol.requests.last?.httpMethod, "POST")
        try await client().retryWatchIssue(id: "i1")
        XCTAssertEqual(StubURLProtocol.requests.last?.url?.path, "/api/watch/issues/i1/retry")
    }
}
