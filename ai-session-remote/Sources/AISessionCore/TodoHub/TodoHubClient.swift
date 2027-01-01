import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum TodoHubError: Error, Equatable, Sendable {
    case invalidBaseURL
    /// 401: missing or wrong API token.
    case unauthorized
    /// 404 with the server's message (e.g. "Todo has no conversation").
    case notFound(String)
    /// 409 with the server's message (e.g. "Section I has no computer assigned").
    case conflict(String)
    case badRequest(String)
    case server(status: Int, message: String)
    /// The hub could not be reached (offline, DNS, Tailscale down, timeout).
    case unreachable(String)
    case decoding(String)
    /// The server has no such endpoint (an older todo-server).
    case unsupported

    public var userMessage: String {
        switch self {
        case .invalidBaseURL: "The todo server URL is invalid."
        case .unauthorized: "The todo server rejected the API token."
        case let .notFound(message), let .conflict(message), let .badRequest(message): message
        case let .server(status, message): "Server error \(status): \(message)"
        case let .unreachable(message): "Could not reach the todo server: \(message)"
        case let .decoding(message): "Unexpected response from the todo server: \(message)"
        case .unsupported: "The todo server is too old for this feature."
        }
    }
}

/// HTTP client for the todo-app server (`/api`). The server only stores data; SSH to the
/// computers happens elsewhere in the app.
public struct TodoHubClient: Sendable {
    public let baseURL: URL
    public let token: String?
    private let session: URLSession

    /// - Parameter baseURL: server root, e.g. `http://192.0.2.10:8080` (no `/api`).
    public init(baseURL: URL, token: String?, session: URLSession = .shared) {
        self.baseURL = baseURL
        let trimmed = token?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.token = (trimmed?.isEmpty ?? true) ? nil : trimmed
        self.session = session
    }

    /// Parses user input like `100.1.2.3:8080` or `http://pi:8080/` into a base URL.
    public static func baseURL(from input: String) -> URL? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") { text = "http://" + text }
        while text.hasSuffix("/") { text.removeLast() }
        if text.hasSuffix("/api") { text.removeLast(4) }
        guard let url = URL(string: text), url.host != nil,
              url.scheme == "http" || url.scheme == "https"
        else { return nil }
        return url
    }

    // MARK: Health

    /// Unauthenticated liveness check.
    public func health() async throws {
        _ = try await send("GET", "/api/health", authorized: false)
    }

    // MARK: Todos

    public func listTodos(
        filter: TodoListFilter? = nil,
        projectId: String? = nil
    ) async throws -> [Todo] {
        var query: [URLQueryItem] = []
        if let filter { query.append(URLQueryItem(name: "show", value: filter.rawValue)) }
        if let projectId { query.append(URLQueryItem(name: "project_id", value: projectId)) }
        return try await decode([Todo].self, send("GET", "/api/todos", query: query))
    }

    public func createTodo(_ request: CreateTodoRequest) async throws -> Todo {
        try await decode(Todo.self, send("POST", "/api/todos", body: request))
    }

    public func updateTodo(id: String, _ request: UpdateTodoRequest) async throws -> Todo {
        try await decode(Todo.self, send("PATCH", "/api/todos/\(escape(id))", body: request))
    }

    public func toggleTodo(id: String) async throws -> Todo {
        try await decode(Todo.self, send("POST", "/api/todos/\(escape(id))/toggle"))
    }

    public func deleteTodo(id: String) async throws {
        _ = try await send("DELETE", "/api/todos/\(escape(id))")
    }

    // MARK: Computers and section mapping

    public func listComputers() async throws -> [Computer] {
        try await decode([Computer].self, send("GET", "/api/computers"))
    }

    /// The computer's last doctor report as the hub keeps it (`report` nil before its first).
    /// An older hub (no such route) throws `.notFound`.
    public func computerHealth(id: String) async throws -> ComputerHealthSnapshot {
        try await decode(ComputerHealthSnapshot.self, send("GET", "/api/computers/\(escape(id))/health"))
    }

    public func createComputer(_ request: CreateComputerRequest) async throws -> Computer {
        try await decode(Computer.self, send("POST", "/api/computers", body: request))
    }

    public func updateComputer(id: String, _ request: UpdateComputerRequest) async throws -> Computer {
        try await decode(Computer.self, send("PATCH", "/api/computers/\(escape(id))", body: request))
    }

    public func deleteComputer(id: String) async throws {
        _ = try await send("DELETE", "/api/computers/\(escape(id))")
    }

    // MARK: Conversations

    public func listConversations() async throws -> [Conversation] {
        try await decode([Conversation].self, send("GET", "/api/conversations"))
    }

    public func conversations(forTodo id: String) async throws -> [Conversation] {
        try await decode([Conversation].self, send("GET", "/api/todos/\(escape(id))/conversations"))
    }

    public func duplicateConversation(
        todoId: String, sourceId: String, tool: String, label: String,
        ownWorktree: Bool = false, model: String? = nil, baseSha: String? = nil
    ) async throws -> Conversation {
        try await decode(
            Conversation.self,
            send(
                "POST", "/api/todos/\(escape(todoId))/conversations",
                body: DuplicateConversationRequest(
                    sourceId: sourceId, tool: tool, label: label, ownWorktree: ownWorktree, model: model, baseSha: baseSha
                )
            )
        )
    }

    /// "Continue with this": the conversation becomes its todo's main one and the others are
    /// closed (kept, reopenable). Returns the ones that were closed.
    public func continueWith(conversationId: String) async throws -> [Conversation] {
        try await decode([Conversation].self, send("POST", "/api/conversations/\(escape(conversationId))/continue"))
    }

    /// Opens a closed conversation again.
    public func reopenConversation(id: String) async throws -> Conversation {
        try await decode(Conversation.self, send("POST", "/api/conversations/\(escape(id))/reopen"))
    }

    /// Returns `nil` when the todo has no conversation yet.
    public func conversation(todoId: String) async throws -> Conversation? {
        do {
            return try await decode(Conversation.self, send("GET", "/api/todos/\(escape(todoId))/conversation"))
        } catch TodoHubError.notFound {
            return nil
        }
    }

    /// Get-or-create for the chosen tool. Throws `.conflict` when the todo's section has no computer.
    /// `mcpServers` is the selection the conversation starts with (`nil` = not managed).
    public func openConversation(
        todoId: String, tool: String, mcpServers: [String]? = nil,
        model: String? = nil, baseSha: String? = nil, agents: Int? = nil
    ) async throws -> Conversation {
        try await openedConversation(
            todoId: todoId, tool: tool, mcpServers: mcpServers, model: model, baseSha: baseSha, agents: agents
        ).conversation
    }

    /// The open with the hub's word on whether it created the conversation.
    public func openedConversation(
        todoId: String, tool: String, mcpServers: [String]? = nil,
        model: String? = nil, baseSha: String? = nil, agents: Int? = nil
    ) async throws -> OpenedConversation {
        try await decode(
            OpenedConversation.self,
            send("POST", "/api/todos/\(escape(todoId))/conversation", body: OpenConversationRequest(
                tool: tool, mcpServers: mcpServers, model: model, baseSha: baseSha, agents: agents
            ))
        )
    }

    /// Records the MCP servers a conversation runs with. `nil` clears the selection (not managed).
    public func setConversationServers(id: String, _ names: [String]?) async throws -> Conversation {
        try await decode(
            Conversation.self,
            send("PUT", "/api/conversations/\(escape(id))/mcp", body: SetConversationServersRequest(mcpServers: names))
        )
    }

    /// Switches resuming after a session limit on or off for one conversation.
    public func setConversationResume(id: String, on: Bool) async throws -> Conversation {
        try await decode(
            Conversation.self,
            send("PUT", "/api/conversations/\(escape(id))/resume", body: SetConversationResumeRequest(resumeOnReset: on))
        )
    }

    /// Stores the id a new Codex or Cursor conversation reported.
    public func setConversationSession(todoId: String, sessionId: String, expectedSessionId: String? = nil) async throws -> Conversation {
        try await decode(
            Conversation.self,
            send("PUT", "/api/todos/\(escape(todoId))/conversation/session", body: SetConversationSessionRequest(sessionId: sessionId, expectedSessionId: expectedSessionId))
        )
    }

    public func setConversationSession(id: String, sessionId: String, expectedSessionId: String? = nil) async throws -> Conversation {
        try await decode(
            Conversation.self,
            send("PUT", "/api/conversations/\(escape(id))/session", body: SetConversationSessionRequest(sessionId: sessionId, expectedSessionId: expectedSessionId))
        )
    }

    /// Every session the conversation has been linked to, the current one first.
    public func conversationSessions(id: String) async throws -> [ConversationSession] {
        try await decode([ConversationSession].self, send("GET", "/api/conversations/\(escape(id))/sessions"))
    }

    public struct ApproveConversationResponse: Decodable, Sendable {
        public let id: String?
        public let todoId: String?
        public let status: String
        public let key: String
    }

    public struct ApproveRequest: Encodable, Sendable {
        public let key: String?
        public let text: String?
        public init(key: String? = nil, text: String? = nil) {
            self.key = key
            self.text = text
        }
    }

    /// Enqueue an approval for a conversation by conversation ID.
    public func approveConversation(id: String, key: String? = nil, text: String? = nil) async throws -> ApproveConversationResponse {
        try await decode(ApproveConversationResponse.self, send("POST", "/api/conversations/\(escape(id))/approve", body: ApproveRequest(key: key, text: text)))
    }

    public func decidePermission(id: String, statusRevision: Int, reject: Bool) async throws {
        struct Decision: Encodable {
            let statusRevision: Int
            let reject: Bool
        }
        _ = try await send("POST", "/api/conversations/\(escape(id))/permission-decision",
                           body: Decision(statusRevision: statusRevision, reject: reject))
    }

    public func registerLiveActivity(id: String, conversationId: String, token: String, environment: ApsEnvironment) async throws {
        struct Registration: Encodable {
            let conversationId: String
            let token: String
            let environment: ApsEnvironment
        }
        _ = try await send("PUT", "/api/push/live-activities/\(escape(id))",
                           body: Registration(conversationId: conversationId, token: token, environment: environment))
    }

    public func unregisterLiveActivity(id: String) async throws {
        _ = try await send("DELETE", "/api/push/live-activities/\(escape(id))")
    }

    /// Enqueue an approval for the waiting conversation of a todo.
    public func approveTodo(id: String, key: String? = nil, text: String? = nil) async throws -> ApproveConversationResponse {
        try await decode(ApproveConversationResponse.self, send("POST", "/api/todos/\(escape(id))/approve", body: ApproveRequest(key: key, text: text)))
    }

    /// Marks the conversation closed. Kill the tmux session on the computer first.
    public func closeConversation(id: String) async throws -> Conversation {
        try await decode(Conversation.self, send("POST", "/api/conversations/\(escape(id))/close"))
    }

    public func guardedHandoffStatus(id: String) async throws -> GuardedHandoffStatus? {
        try await decode(GuardedHandoffStatus?.self, send("GET", "/api/conversations/\(escape(id))/guarded-handoff"))
    }

    public func approveGuardedHandoff(id: String, message: String, statusRevision: Int) async throws -> Conversation {
        struct Approval: Encodable {
            let message: String
            let statusRevision: Int
        }
        return try await decode(Conversation.self, send("POST", "/api/conversations/\(escape(id))/guarded-handoff",
                                                       body: Approval(message: message, statusRevision: statusRevision)))
    }

    public func reviewConversation(id: String, statusRevision: Int) async throws -> Conversation {
        struct Review: Encodable { let statusRevision: Int }
        return try await decode(Conversation.self, send("POST", "/api/conversations/\(escape(id))/review",
                                                      body: Review(statusRevision: statusRevision)))
    }

    /// Forgets the todo's conversation on the hub (the next open starts a new one). Delete the
    /// conversation on the computer first if it should go away there too.
    public func deleteConversation(todoId: String) async throws {
        _ = try await send("DELETE", "/api/todos/\(escape(todoId))/conversation")
    }

    public func deleteConversation(id: String) async throws {
        _ = try await send("DELETE", "/api/conversations/\(escape(id))")
    }

    /// Links an existing conversation to a todo. Throws `.conflict` when the todo already has
    /// one (pass `replace: true` to swap it) or the conversation belongs to another todo.
    public func linkConversation(
        todoId: String,
        _ request: LinkConversationRequest,
        replace: Bool = false
    ) async throws -> Conversation {
        let query = replace ? [URLQueryItem(name: "replace", value: "true")] : []
        return try await decode(
            Conversation.self,
            send("POST", "/api/todos/\(escape(todoId))/conversation/link", query: query, body: request)
        )
    }

    /// Creates a todo that is already linked to an existing conversation.
    public func createTodoFromConversation(_ request: TodoFromConversationRequest) async throws -> TodoWithConversation {
        try await decode(TodoWithConversation.self, send("POST", "/api/todos/from-conversation", body: request))
    }

    // MARK: Push notifications

    /// Registers (or refreshes) this device's APNs token. Throws `.unsupported` on a server
    /// without push support.
    public func registerPushDevice(_ registration: PushDeviceRegistration) async throws -> PushDevice {
        do {
            return try await decode(PushDevice.self, send("PUT", "/api/push/devices", body: registration))
        } catch TodoHubError.notFound {
            throw TodoHubError.unsupported
        } catch TodoHubError.badRequest where registration.sound != nil {
            // A hub that doesn't know this sound (older than the app): register without one, so
            // the device still gets pushes, with the default sound.
            var plain = registration
            plain.sound = nil
            return try await registerPushDevice(plain)
        }
    }

    /// Unregisters a token; an unknown token is already gone. The token goes in the body:
    /// the server logs request paths.
    public func unregisterPushDevice(token: String) async throws {
        do {
            _ = try await send("POST", "/api/push/devices/unregister", body: ["token": token])
        } catch TodoHubError.notFound {}
    }

    public func pushStatus() async throws -> PushServerStatus {
        try await decode(PushServerStatus.self, send("GET", "/api/push/status"))
    }

    public func pushSettings() async throws -> PushSettings {
        try await decode(PushSettings.self, send("GET", "/api/push/settings"))
    }

    public func savePushSettings(_ settings: PushSettings) async throws -> PushSettings {
        try await decode(PushSettings.self, send("PUT", "/api/push/settings", body: settings))
    }

    public func setTodoPushMuted(todoId: String, _ muted: Bool) async throws {
        _ = try await send(muted ? "PUT" : "DELETE", "/api/todos/\(escape(todoId))/push-mute")
    }

    /// "This client is showing `todoId`'s conversation" (`nil`: none).
    public func reportPresence(clientId: String, todoId: String?) async throws {
        _ = try await send("POST", "/api/push/presence", body: PresenceBody(clientId: clientId, todoId: todoId))
    }

    /// Sends a test notification to every registered device. `.conflict` when the server has
    /// no APNs key configured.
    public func sendTestPush() async throws -> [PushTestResult] {
        try await decode([PushTestResult].self, send("POST", "/api/push/test"))
    }

    // MARK: Projects

    /// Ordered by name, with counts (open todos, sessions, memories, last activity).
    public func listProjects() async throws -> [Project] {
        try await decode([Project].self, send("GET", "/api/projects"))
    }

    public func project(id: String) async throws -> Project {
        try await decode(Project.self, send("GET", "/api/projects/\(escape(id))"))
    }

    /// Throws `.conflict` with the server's message for a duplicate or nested folder.
    public func createProject(_ request: CreateProjectRequest) async throws -> Project {
        try await decode(Project.self, send("POST", "/api/projects", body: request))
    }

    public func updateProject(id: String, _ request: UpdateProjectRequest) async throws -> Project {
        try await decode(Project.self, send("PATCH", "/api/projects/\(escape(id))", body: request))
    }

    /// Todos lose the project, sessions are re-matched; nothing else is deleted.
    public func deleteProject(id: String) async throws {
        _ = try await send("DELETE", "/api/projects/\(escape(id))")
    }

    public func projectSuggestions() async throws -> [ProjectSuggestion] {
        try await decode([ProjectSuggestion].self, send("GET", "/api/projects/suggestions"))
    }

    // MARK: Sessions and stats

    /// Newest first. `since` filters on last activity.
    public func listSessions(
        projectId: String? = nil,
        computerId: String? = nil,
        since: String? = nil,
        limit: Int? = nil
    ) async throws -> [HubSession] {
        var query: [URLQueryItem] = []
        if let projectId { query.append(URLQueryItem(name: "project_id", value: projectId)) }
        if let computerId { query.append(URLQueryItem(name: "computer_id", value: computerId)) }
        if let since { query.append(URLQueryItem(name: "since", value: since)) }
        if let limit { query.append(URLQueryItem(name: "limit", value: String(limit))) }
        return try await decode([HubSession].self, send("GET", "/api/sessions", query: query))
    }

    /// Overrides the session's project (`nil` = no project). Its memories move with it.
    /// Throws `.conflict` when the project is on another computer.
    public func setSessionProject(tool: String, sessionId: String, projectId: String?) async throws {
        _ = try await send("PUT", sessionProjectPath(tool: tool, sessionId: sessionId),
                           body: SetSessionProjectRequest.project(projectId))
    }

    /// Clears the override and matches the session to a project by folder again.
    public func setSessionProjectAuto(tool: String, sessionId: String) async throws {
        _ = try await send("PUT", sessionProjectPath(tool: tool, sessionId: sessionId),
                           body: SetSessionProjectRequest.auto)
    }

    private func sessionProjectPath(tool: String, sessionId: String) -> String {
        "/api/sessions/\(escape(tool))/\(escape(sessionId))/project"
    }

    /// `weekStart` must be a Monday (`YYYY-MM-DD`); `nil` = this week on the server.
    public func weeklyStats(weekStart: String? = nil, projectId: String? = nil) async throws -> WeeklyStats {
        var query: [URLQueryItem] = []
        if let weekStart { query.append(URLQueryItem(name: "week_start", value: weekStart)) }
        if let projectId { query.append(URLQueryItem(name: "project_id", value: projectId)) }
        return try await decode(WeeklyStats.self, send("GET", "/api/stats/weekly", query: query))
    }

    /// What used the most of a week (`weekStart` a Monday; `nil` = this week), `limit` rows per list.
    public func heaviest(weekStart: String? = nil, limit: Int? = nil) async throws -> HeavyUsage {
        var query: [URLQueryItem] = []
        if let weekStart { query.append(URLQueryItem(name: "week_start", value: weekStart)) }
        if let limit { query.append(URLQueryItem(name: "limit", value: String(limit))) }
        return try await decode(HeavyUsage.self, send("GET", "/api/stats/heaviest", query: query))
    }

    /// A todo's conversations: own usage, their workers', by model. 404 for an unknown todo.
    public func todoUsage(todoId: String) async throws -> TodoUsage {
        try await decode(TodoUsage.self, send("GET", "/api/todos/\(escape(todoId))/usage"))
    }

    /// A job's usage over all runs, and its newest `runs` runs one by one.
    public func jobUsage(jobId: String, runs: Int? = nil) async throws -> JobUsage {
        let query = runs.map { [URLQueryItem(name: "runs", value: String($0))] } ?? []
        return try await decode(JobUsage.self, send("GET", "/api/jobs/\(escape(jobId))/usage", query: query))
    }

    // MARK: Memories

    /// Pinned first, then newest.
    public func listMemories(_ query: MemoryQuery = MemoryQuery()) async throws -> [Memory] {
        try await decode([Memory].self, send("GET", "/api/memories", query: query.queryItems))
    }

    public func createMemory(_ request: CreateMemoryRequest) async throws -> Memory {
        try await decode(Memory.self, send("POST", "/api/memories", body: request))
    }

    /// Throws `.conflict` when edited text clashes with another memory of the same session.
    public func updateMemory(id: String, _ request: UpdateMemoryRequest) async throws -> Memory {
        try await decode(Memory.self, send("PATCH", "/api/memories/\(escape(id))", body: request))
    }

    /// Permanent. Archive instead to keep a memory from being extracted again.
    public func deleteMemory(id: String) async throws {
        _ = try await send("DELETE", "/api/memories/\(escape(id))")
    }

    // MARK: Scheduler jobs

    public func listJobs() async throws -> [SchedulerJob] {
        try await decode([SchedulerJob].self, send("GET", "/api/jobs"))
    }

    public func createJob(_ request: CreateJobRequest) async throws -> SchedulerJob {
        try await decode(SchedulerJob.self, send("POST", "/api/jobs", body: request))
    }

    public func updateJob(id: String, _ request: UpdateJobRequest) async throws -> SchedulerJob {
        try await decode(SchedulerJob.self, send("PATCH", "/api/jobs/\(escape(id))", body: request))
    }

    public func deleteJob(id: String) async throws {
        _ = try await send("DELETE", "/api/jobs/\(escape(id))")
    }

    /// "Run now": a due run, also for a disabled job.
    public func runJob(id: String) async throws -> JobRun {
        try await decode(JobRun.self, send("POST", "/api/jobs/\(escape(id))/run"))
    }

    /// Newest first.
    public func jobRuns(id: String, limit: Int = 20) async throws -> [JobRun] {
        try await decode([JobRun].self, send("GET", "/api/jobs/\(escape(id))/runs",
                                             query: [URLQueryItem(name: "limit", value: String(limit))]))
    }

    public func schedulerSettings() async throws -> SchedulerSettings {
        try await decode(SchedulerSettings.self, send("GET", "/api/scheduler/settings"))
    }

    public func updateSchedulerSettings(_ settings: SchedulerSettings) async throws -> SchedulerSettings {
        try await decode(SchedulerSettings.self, send("PUT", "/api/scheduler/settings", body: settings))
    }

    // MARK: Daily updates

    /// A project's daily updates, newest first; `before` pages back (`YYYY-MM-DD`).
    public func projectUpdates(projectId: String, before: String? = nil, limit: Int = 14) async throws -> [ProjectUpdate] {
        var query = [URLQueryItem(name: "limit", value: String(limit))]
        if let before { query.insert(URLQueryItem(name: "before", value: before), at: 0) }
        return try await decode([ProjectUpdate].self, send("GET", "/api/projects/\(escape(projectId))/updates", query: query))
    }

    /// The conversation summaries a day's update was written from, oldest first.
    public func updateSummaries(projectId: String, day: String) async throws -> [UpdateSummary] {
        try await decode([UpdateSummary].self, send("GET", "/api/projects/\(escape(projectId))/updates/\(escape(day))/summaries"))
    }

    /// Asks the project's computer to write that day's update again.
    public func rewriteUpdate(projectId: String, day: String) async throws {
        _ = try await send("POST", "/api/projects/\(escape(projectId))/updates/\(escape(day))/rewrite")
    }

    // MARK: Weekly recap

    /// Finished weeks, newest first; `before` pages back (a week's Monday, `YYYY-MM-DD`).
    public func weeklyRecaps(before: String? = nil, limit: Int = 4) async throws -> [WeeklyRecap] {
        var query = [URLQueryItem(name: "limit", value: String(limit))]
        if let before { query.insert(URLQueryItem(name: "before", value: before), at: 0) }
        return try await decode([WeeklyRecap].self, send("GET", "/api/weekly", query: query))
    }

    /// Asks the project's computer to write that week's section again.
    public func rewriteWeekly(projectId: String, week: String) async throws {
        _ = try await send("POST", "/api/projects/\(escape(projectId))/weekly/\(escape(week))/rewrite")
    }

    // MARK: Ideas

    /// Starred first, then by status, then newest. Pending (agent-proposed) ones only with `pending`.
    /// `projectId` nil: every project's ideas.
    public func listIdeas(projectId: String?, pending: Bool = false) async throws -> [Idea] {
        var query: [URLQueryItem] = []
        if let projectId { query.append(URLQueryItem(name: "project_id", value: projectId)) }
        if pending { query.append(URLQueryItem(name: "pending", value: "true")) }
        return try await decode([Idea].self, send("GET", "/api/ideas", query: query))
    }

    public func createIdea(_ request: CreateIdeaRequest) async throws -> Idea {
        try await decode(Idea.self, send("POST", "/api/ideas", body: request))
    }

    public func updateIdea(id: String, _ request: UpdateIdeaRequest) async throws -> Idea {
        try await decode(Idea.self, send("PATCH", "/api/ideas/\(escape(id))", body: request))
    }

    public func deleteIdea(id: String) async throws {
        _ = try await send("DELETE", "/api/ideas/\(escape(id))")
    }

    /// A todo in the idea's project; returns its id.
    public func ideaToTodo(id: String) async throws -> String {
        try await decode(IdeaTodoResponse.self, send("POST", "/api/ideas/\(escape(id))/todo")).todoId
    }

    /// Research this idea now with these agents. An older hub ignores them and answers one run.
    public func researchIdea(id: String, request: ResearchRequest) async throws -> ResearchOutcome {
        let data = try await send("POST", "/api/ideas/\(escape(id))/research", body: request)
        if let start = try? Self.makeDecoder().decode(ResearchStart.self, from: data) {
            return .group(start)
        }
        return .legacy(try decode(JobRun.self, data))
    }

    /// Retry a failed research attempt: a new run in its group.
    public func retryRun(id: String, confirmedUnsent: Bool = false) async throws -> JobRun {
        let query = confirmedUnsent ? [URLQueryItem(name: "confirmed_unsent", value: "true")] : []
        return try await decode(JobRun.self, send("POST", "/api/runs/\(escape(id))/retry", query: query))
    }

    public func searchWatchInvestigations(_ query: String) async throws -> [WatchInvestigationMatch] {
        try await decode([WatchInvestigationMatch].self,
                         send("GET", "/api/watch/investigations/search", query: [.init(name: "q", value: query)]))
    }

    /// Watcher issues: `open` (open or resolving) or `recent` (cleared in the last 7 days).
    public func listWatchIssues(state: String) async throws -> [WatchIssue] {
        try await decode([WatchIssue].self, send("GET", "/api/watch/issues", query: [URLQueryItem(name: "state", value: state)]))
    }

    /// Resolve at the source (Sentry); the watcher's computer does it on its next tick.
    public func resolveWatchIssue(id: String) async throws {
        _ = try await send("POST", "/api/watch/issues/\(escape(id))/resolve")
    }

    /// The watchers installed on a computer, as its runner last reported them.
    public func listWatchers(computerId: String) async throws -> [WatcherInfo] {
        try await decode([WatcherInfo].self, send("GET", "/api/computers/\(escape(computerId))/watchers"))
    }

    /// Hand a needs-you or can't-fix issue to a new conversation.
    public func retryWatchIssue(id: String) async throws {
        _ = try await send("POST", "/api/watch/issues/\(escape(id))/retry")
    }

    /// Ready-made job plugins the computers reported.
    public func listJobTemplates() async throws -> [JobTemplate] {
        try await decode([JobTemplate].self, send("GET", "/api/job-templates", query: [.init(name: "include_watchers", value: "true")]))
    }

    // --- Today -------------------------------------------------------------------------

    public func listReminders() async throws -> [Reminder] {
        try await decode([Reminder].self, send("GET", "/api/reminders"))
    }

    public func createReminder(_ body: ReminderRequestBody) async throws -> Reminder {
        try await decode(Reminder.self, send("POST", "/api/reminders", body: body))
    }

    public func updateReminder(id: String, _ body: ReminderRequestBody) async throws -> Reminder {
        try await decode(Reminder.self, send("PATCH", "/api/reminders/\(escape(id))", body: body))
    }

    public func deleteReminder(id: String) async throws {
        _ = try await send("DELETE", "/api/reminders/\(escape(id))")
    }

    public func doneReminder(id: String) async throws -> Reminder {
        try await decode(Reminder.self, send("POST", "/api/reminders/\(escape(id))/done"))
    }

    /// `until`: Sofia wall time, `YYYY-MM-DD HH:MM`.
    public func snoozeReminder(id: String, until: String) async throws -> Reminder {
        try await decode(Reminder.self, send("POST", "/api/reminders/\(escape(id))/snooze", body: SnoozeBody(until: until)))
    }

    public func applyReminderAction(_ action: ReminderPush.Action, to push: ReminderPush) async throws {
        struct Body: Encodable {
            let action: ReminderPush.Action
            let pushedAt: String
        }
        _ = try await send("POST", "/api/reminders/\(escape(push.id))/notification-action",
                           body: Body(action: action, pushedAt: push.pushedAt))
    }

    public func listPeople() async throws -> [Person] {
        try await decode([Person].self, send("GET", "/api/people"))
    }

    public func createPerson(_ body: PersonRequestBody) async throws -> Person {
        try await decode(Person.self, send("POST", "/api/people", body: body))
    }

    public func updatePerson(id: String, _ body: PersonRequestBody) async throws -> Person {
        try await decode(Person.self, send("PATCH", "/api/people/\(escape(id))", body: body))
    }

    public func deletePerson(id: String) async throws {
        _ = try await send("DELETE", "/api/people/\(escape(id))")
    }

    /// The briefing, live.
    public func today() async throws -> Briefing {
        try await decode(Briefing.self, send("GET", "/api/today"))
    }

    public func focusPlanDays() async throws -> [String] {
        try await decode([String].self, send("GET", "/api/today/focus"))
    }

    public func focusPlan(day: String) async throws -> FocusPlanResponse {
        do {
            return try await decode(FocusPlanResponse.self, send("GET", "/api/today/focus/\(escape(day))"))
        } catch TodoHubError.notFound {
            throw TodoHubError.unsupported
        }
    }

    public func saveFocusPlan(_ plan: FocusPlan, day: String) async throws -> FocusPlan {
        try await decode(FocusPlan.self, send("PUT", "/api/today/focus/\(escape(day))", body: plan))
    }

    public func todaySettings() async throws -> TodaySettings {
        try await decode(TodaySettings.self, send("GET", "/api/today/settings"))
    }

    public func updateTodaySettings(_ update: TodaySettingsUpdate) async throws -> TodaySettings {
        try await decode(TodaySettings.self, send("PUT", "/api/today/settings", body: update))
    }

    /// "Add with an agent": a short conversation on the cheap model; returns its queued run.
    public func startAssistant(text: String, kind: String?) async throws -> JobRun {
        try await decode(JobRun.self, send("POST", "/api/today/assistant", body: AssistantRequestBody(text: text, kind: kind)))
    }

    /// The newest runs across all jobs.
    public func recentRuns(limit: Int = 50) async throws -> [RecentRun] {
        try await decode([RecentRun].self, send("GET", "/api/runs", query: [URLQueryItem(name: "limit", value: String(limit))]))
    }

    /// Starts a conversation that helps shape an idea from `hint`; it appears in Needs you.
    public func shapeIdea(projectId: String, hint: String) async throws -> JobRun {
        try await decode(JobRun.self, send("POST", "/api/ideas/shape", body: ShapeIdeaRequest(projectId: projectId, hint: hint)))
    }

    // MARK: Reviews

    /// One conversation's reviewer runs and review items.
    public func reviewRecord(conversationId: String) async throws -> HubReviewRecord {
        try await decode(HubReviewRecord.self, send("GET", "/api/reviews", query: [URLQueryItem(name: "conversation_id", value: conversationId)]))
    }

    /// Every conversation with review items or runs, at a glance.
    public func reviewSummaries() async throws -> [ReviewSummary] {
        try await decode([ReviewSummary].self, send("GET", "/api/reviews/summary"))
    }

    /// Writes whole rows by id and deletes others, all or nothing.
    public func reviewBatch(_ request: ReviewBatchRequest) async throws {
        _ = try await send("POST", "/api/reviews/batch", body: request)
    }

    public func updateReviewItem(id: String, _ request: UpdateReviewItemRequest) async throws -> HubReviewItem {
        try await decode(HubReviewItem.self, send("PATCH", "/api/review-items/\(escape(id))", body: request))
    }

    // MARK: Steps

    /// A todo's steps; nil when it has none.
    public func chain(todoId: String) async throws -> TodoChain? {
        do {
            return try await decode(TodoChain.self, send("GET", chainPath(todoId)))
        } catch TodoHubError.notFound {
            return nil
        }
    }

    /// Replaces the steps that haven't started.
    public func saveChain(todoId: String, _ request: SaveChainRequest) async throws -> TodoChain {
        do {
            return try await decode(TodoChain.self, send("PUT", chainPath(todoId), body: request))
        } catch let TodoHubError.notFound(message) where message == HTTPURLResponse.localizedString(forStatusCode: 404) {
            throw TodoHubError.unsupported // no such route: this hub's own 404s say what is missing
        }
    }

    public func actOnChain(todoId: String, _ action: ChainAction) async throws -> TodoChain {
        try await decode(TodoChain.self, send("POST", chainPath(todoId) + "/" + action.rawValue))
    }

    /// Removes the steps; their chats, worktree and branch stay.
    public func deleteChain(todoId: String) async throws {
        _ = try await send("DELETE", chainPath(todoId))
    }

    private func chainPath(_ todoId: String) -> String { "/api/todos/\(escape(todoId))/chain" }

    // MARK: Transport

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }

    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return encoder
    }

    private func escape(_ segment: String) -> String {
        segment.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? segment
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do {
            return try Self.makeDecoder().decode(type, from: data)
        } catch {
            throw TodoHubError.decoding(String(describing: error))
        }
    }

    private struct NoBody: Encodable {}

    private func send(
        _ method: String,
        _ path: String,
        query: [URLQueryItem] = [],
        authorized: Bool = true
    ) async throws -> Data {
        try await send(method, path, query: query, body: Optional<NoBody>.none, authorized: authorized)
    }

    private func send<Body: Encodable>(
        _ method: String,
        _ path: String,
        query: [URLQueryItem] = [],
        body: Body?,
        authorized: Bool = true
    ) async throws -> Data {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw TodoHubError.invalidBaseURL
        }
        components.percentEncodedPath = components.percentEncodedPath + path
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw TodoHubError.invalidBaseURL }

        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if authorized, let token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try Self.makeEncoder().encode(body)
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw TodoHubError.unreachable(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw TodoHubError.unreachable("No HTTP response")
        }
        guard !(200..<300).contains(http.statusCode) else { return data }

        let message = (try? JSONDecoder().decode([String: String].self, from: data))?["error"]
            ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
        switch http.statusCode {
        case 401: throw TodoHubError.unauthorized
        case 400: throw TodoHubError.badRequest(message)
        case 404: throw TodoHubError.notFound(message)
        case 409: throw TodoHubError.conflict(message)
        default: throw TodoHubError.server(status: http.statusCode, message: message)
        }
    }
}
