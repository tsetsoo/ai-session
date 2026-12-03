import Foundation

// Mirrors `crates/todo-shared/src/lib.rs` in todo-app. JSON keys are snake_case on the wire;
// `TodoHubClient` converts them with `.convertFromSnakeCase` / `.convertToSnakeCase`.

public enum TodoImportance: String, Codable, CaseIterable, Sendable {
    case low, medium, high, critical
}

public enum ConversationStatus: String, Codable, CaseIterable, Sendable {
    case busy, waiting, idle, unknown, closed
}

public struct Todo: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var completed: Bool
    public var onHold: Bool
    public var waiting: Bool
    public var importance: TodoImportance
    public var dueDate: String?
    public var dailyDate: String?
    public var carriedFrom: String?
    public var createdAt: String
    public var updatedAt: String
    public var completedAt: String?
    /// Absent when the todo has no conversation.
    public var conversationStatus: ConversationStatus?
    /// Absent when the todo has no project (and from servers before projects existed).
    public var projectId: String?
    /// Created by this scheduler job (a scheduled todo).
    public var scheduledJobId: String?
    /// The run that created it.
    public var scheduledRunId: String?

    public init(
        id: String,
        title: String,
        completed: Bool = false,
        importance: TodoImportance = .medium,
        dueDate: String? = nil,
        dailyDate: String? = nil,
        carriedFrom: String? = nil,
        createdAt: String = "",
        updatedAt: String = "",
        completedAt: String? = nil,
        conversationStatus: ConversationStatus? = nil,
        projectId: String? = nil,
        onHold: Bool = false,
        waiting: Bool = false
    ) {
        self.id = id
        self.title = title
        self.completed = completed
        self.onHold = onHold
        self.waiting = waiting
        self.importance = importance
        self.dueDate = dueDate
        self.dailyDate = dailyDate
        self.carriedFrom = carriedFrom
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.completedAt = completedAt
        self.conversationStatus = conversationStatus
        self.projectId = projectId
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, completed, onHold, waiting, importance, dueDate, dailyDate, carriedFrom
        case createdAt, updatedAt, completedAt, conversationStatus, projectId, scheduledJobId, scheduledRunId
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        completed = try c.decode(Bool.self, forKey: .completed)
        // Older hubs and cached snapshots may omit these fields.
        onHold = try c.decodeIfPresent(Bool.self, forKey: .onHold) ?? false
        waiting = try c.decodeIfPresent(Bool.self, forKey: .waiting) ?? false
        importance = try c.decode(TodoImportance.self, forKey: .importance)
        dueDate = try c.decodeIfPresent(String.self, forKey: .dueDate)
        dailyDate = try c.decodeIfPresent(String.self, forKey: .dailyDate)
        carriedFrom = try c.decodeIfPresent(String.self, forKey: .carriedFrom)
        createdAt = try c.decode(String.self, forKey: .createdAt)
        updatedAt = try c.decode(String.self, forKey: .updatedAt)
        completedAt = try c.decodeIfPresent(String.self, forKey: .completedAt)
        conversationStatus = try c.decodeIfPresent(ConversationStatus.self, forKey: .conversationStatus)
        projectId = try c.decodeIfPresent(String.self, forKey: .projectId)
        scheduledJobId = try c.decodeIfPresent(String.self, forKey: .scheduledJobId)
        scheduledRunId = try c.decodeIfPresent(String.self, forKey: .scheduledRunId)
    }
}

public struct Computer: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String
    /// Tailscale name or IP.
    public var hostname: String
    public var port: Int
    public var username: String
    public var createdAt: String
    public var updatedAt: String
    /// MCP servers new conversations on this computer start with. `nil` = not managed, `[]` = none.
    public var mcpDefault: [String]?
    /// The agent tools (claude, codex, cursor) its runner reported installed; nil: not reported.
    public var tools: [String]?

    public init(id: String, name: String, hostname: String, port: Int = 22, username: String,
                createdAt: String = "", updatedAt: String = "", mcpDefault: [String]? = nil, tools: [String]? = nil) {
        self.id = id
        self.name = name
        self.hostname = hostname
        self.port = port
        self.username = username
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.mcpDefault = mcpDefault
        self.tools = tools
    }
}

public struct Conversation: Codable, Equatable, Sendable {
    /// Stable id. Empty when decoded from a server that still keys a conversation by todo id.
    public var id: String
    public var todoId: String
    public var computer: Computer
    public var cwd: String
    /// `claude`, `codex` (or `cursor` later).
    public var tool: String
    public var tmuxName: String
    /// The tool's own conversation id (`claude --resume <id>`, `codex resume <id>`).
    public var sessionId: String
    public var status: ConversationStatus
    public var statusMessage: String?
    public var statusUpdatedAt: String?
    public var statusRevision: Int
    public var hasPromptIdentity: Bool
    public var reviewed: Bool
    public var createdAt: String
    /// The project of the conversation's session (absent when none, and from older servers).
    public var projectId: String?
    /// Name given when this conversation was duplicated. Absent on the original.
    public var label: String?
    /// The MCP servers this conversation was started with. `nil` = not managed (or an older
    /// hub), `[]` = managed with none.
    public var mcpServers: [String]?
    /// The last turn stopped on a usage limit (the status is then `idle`). `nil` otherwise,
    /// and from hubs that predate pauses.
    public var paused: LimitPause?
    /// The project folder this conversation's own git worktree is made from; `cwd` is then the
    /// worktree, which `ai-todo-open --worktree` makes on the first open. `nil`: `cwd` is used as is.
    public var worktreeSource: String?
    /// The worktree's branch, with `worktreeSource`.
    public var branch: String?
    /// The pull/merge request of the conversation's branch, as its computer last found it.
    public var pullRequest: PullRequestLink?
    /// The tool's model, when one was chosen.
    public var model: String?
    /// The commit this conversation's worktree started from, when it was added from another.
    public var worktreeBase: String?
    /// The conversation the user continued with on its todo.
    public var main: Bool
    /// The work it delegated (subagents, spawned agents) as its computer's status hooks last
    /// saw it. `nil` when none was reported, and from older hubs.
    public var workers: [WorkerStatus]?

    /// What `ai-todo-open --worktree` needs, when the conversation has its own worktree.
    public var worktree: (folder: String, branch: String)? {
        guard let worktreeSource, !worktreeSource.isEmpty, let branch, !branch.isEmpty else { return nil }
        return (worktreeSource, branch)
    }
    /// Resume on its own once a session (5-hour) limit resets. Off by default and from older hubs.
    public var resumeOnReset: Bool
    /// Why the hub switched `resumeOnReset` off: `cap` (3 automatic resumes in 24 hours).
    public var resumeOffReason: String?

    /// Row identity. A conversation from a hub that omits `id` is still the only one on its todo.
    public var listKey: String { id.isEmpty ? todoId : id }

    public init(
        id: String = "",
        todoId: String,
        computer: Computer,
        cwd: String,
        tool: String,
        tmuxName: String,
        sessionId: String,
        status: ConversationStatus,
        statusMessage: String? = nil,
        statusUpdatedAt: String? = nil,
        createdAt: String = "",
        projectId: String? = nil,
        label: String? = nil,
        mcpServers: [String]? = nil,
        statusRevision: Int = 0,
        hasPromptIdentity: Bool = false,
        reviewed: Bool = false,
        paused: LimitPause? = nil,
        worktreeSource: String? = nil,
        branch: String? = nil,
        resumeOnReset: Bool = false,
        resumeOffReason: String? = nil,
        pullRequest: PullRequestLink? = nil,
        model: String? = nil,
        worktreeBase: String? = nil,
        main: Bool = false,
        workers: [WorkerStatus]? = nil
    ) {
        self.id = id
        self.todoId = todoId
        self.computer = computer
        self.cwd = cwd
        self.tool = tool
        self.tmuxName = tmuxName
        self.sessionId = sessionId
        self.status = status
        self.statusMessage = statusMessage
        self.statusUpdatedAt = statusUpdatedAt
        self.createdAt = createdAt
        self.projectId = projectId
        self.label = label
        self.mcpServers = mcpServers
        self.statusRevision = statusRevision
        self.hasPromptIdentity = hasPromptIdentity
        self.reviewed = reviewed
        self.paused = paused
        self.worktreeSource = worktreeSource
        self.branch = branch
        self.resumeOnReset = resumeOnReset
        self.resumeOffReason = resumeOffReason
        self.pullRequest = pullRequest
        self.model = model
        self.worktreeBase = worktreeBase
        self.main = main
        self.workers = workers
    }

    // Keys are written in camelCase; the hub client's decoder converts snake_case to these.
    private enum CodingKeys: String, CodingKey {
        case id, todoId, computer, cwd, tool, tmuxName, sessionId, claudeSessionId
        case status, statusMessage, statusUpdatedAt, createdAt, projectId, label, mcpServers, hasPromptIdentity
        case statusRevision, reviewed, paused, worktreeSource, branch, resumeOnReset, resumeOffReason
        case pullRequest, model, worktreeBase, main, workers
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        todoId = try c.decode(String.self, forKey: .todoId)
        computer = try c.decode(Computer.self, forKey: .computer)
        cwd = try c.decode(String.self, forKey: .cwd)
        tool = try c.decodeIfPresent(String.self, forKey: .tool) ?? "claude"
        tmuxName = try c.decode(String.self, forKey: .tmuxName)
        if let id = try c.decodeIfPresent(String.self, forKey: .sessionId) {
            sessionId = id
        } else if let legacy = try c.decodeIfPresent(String.self, forKey: .claudeSessionId) {
            sessionId = legacy
        } else {
            sessionId = ""
        }
        status = try c.decode(ConversationStatus.self, forKey: .status)
        statusMessage = try c.decodeIfPresent(String.self, forKey: .statusMessage)
        statusUpdatedAt = try c.decodeIfPresent(String.self, forKey: .statusUpdatedAt)
        statusRevision = try c.decodeIfPresent(Int.self, forKey: .statusRevision) ?? 0
        hasPromptIdentity = try c.decodeIfPresent(Bool.self, forKey: .hasPromptIdentity) ?? false
        reviewed = try c.decodeIfPresent(Bool.self, forKey: .reviewed) ?? false
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
        projectId = try c.decodeIfPresent(String.self, forKey: .projectId)
        label = try c.decodeIfPresent(String.self, forKey: .label)
        mcpServers = try c.decodeIfPresent([String].self, forKey: .mcpServers)
        // A pause this app can't read is shown as finished, never as a failed list.
        paused = (try? c.decodeIfPresent(LimitPause.self, forKey: .paused)) ?? nil
        worktreeSource = try c.decodeIfPresent(String.self, forKey: .worktreeSource)
        branch = try c.decodeIfPresent(String.self, forKey: .branch)
        resumeOnReset = (try? c.decodeIfPresent(Bool.self, forKey: .resumeOnReset)) ?? false
        resumeOffReason = try? c.decodeIfPresent(String.self, forKey: .resumeOffReason)
        pullRequest = (try? c.decodeIfPresent(PullRequestLink.self, forKey: .pullRequest)) ?? nil
        model = try c.decodeIfPresent(String.self, forKey: .model)
        worktreeBase = try c.decodeIfPresent(String.self, forKey: .worktreeBase)
        main = try c.decodeIfPresent(Bool.self, forKey: .main) ?? false
        // A worker list this app can't read is left out, never a failed list.
        workers = (try? c.decodeIfPresent([WorkerStatus].self, forKey: .workers)) ?? nil
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(todoId, forKey: .todoId)
        try c.encode(computer, forKey: .computer)
        try c.encode(cwd, forKey: .cwd)
        try c.encode(tool, forKey: .tool)
        try c.encode(tmuxName, forKey: .tmuxName)
        try c.encode(sessionId, forKey: .sessionId)
        try c.encode(status, forKey: .status)
        try c.encodeIfPresent(statusMessage, forKey: .statusMessage)
        try c.encodeIfPresent(statusUpdatedAt, forKey: .statusUpdatedAt)
        try c.encode(statusRevision, forKey: .statusRevision)
        try c.encode(hasPromptIdentity, forKey: .hasPromptIdentity)
        try c.encode(reviewed, forKey: .reviewed)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encodeIfPresent(projectId, forKey: .projectId)
        try c.encodeIfPresent(label, forKey: .label)
        try c.encodeIfPresent(mcpServers, forKey: .mcpServers)
        try c.encodeIfPresent(paused, forKey: .paused)
        try c.encodeIfPresent(worktreeSource, forKey: .worktreeSource)
        try c.encodeIfPresent(branch, forKey: .branch)
        if resumeOnReset { try c.encode(resumeOnReset, forKey: .resumeOnReset) }
        try c.encodeIfPresent(resumeOffReason, forKey: .resumeOffReason)
        try c.encodeIfPresent(pullRequest, forKey: .pullRequest)
        try c.encodeIfPresent(model, forKey: .model)
        try c.encodeIfPresent(worktreeBase, forKey: .worktreeBase)
        if main { try c.encode(main, forKey: .main) }
        try c.encodeIfPresent(workers, forKey: .workers)
    }

    /// The hub turned resuming off after 3 automatic resumes in a day.
    public var resumeStoppedByCap: Bool { !resumeOnReset && resumeOffReason == "cap" }

    /// Only Codex is resumed by the computer after a session limit: Claude continues on its
    /// own (its autoContinueAtUsageLimit), and Cursor reports no limits.
    public var canAutoResumeAfterLimit: Bool { tool == "codex" }
}

/// One delegated worker as the computer's status hooks see it: the id
/// `ai-todo-transcript --subagents` lists, whether it runs, and whether it waits on you.
public struct WorkerStatus: Codable, Equatable, Sendable {
    public var id: String
    /// `working` or `done`. A worker silent inside one long tool call is still `working`.
    public var state: String
    /// It waits on an approval or a question of its own.
    public var needsYou: Bool
    /// What it waits on ("Claude needs approval"), with `needsYou`.
    public var message: String?

    public init(id: String, state: String, needsYou: Bool = false, message: String? = nil) {
        self.id = id
        self.state = state
        self.needsYou = needsYou
        self.message = message
    }

    private enum CodingKeys: String, CodingKey { case id, state, needsYou, message }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        state = try c.decodeIfPresent(String.self, forKey: .state) ?? "working"
        needsYou = try c.decodeIfPresent(Bool.self, forKey: .needsYou) ?? false
        message = try c.decodeIfPresent(String.self, forKey: .message)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(state, forKey: .state)
        if needsYou { try c.encode(needsYou, forKey: .needsYou) }
        try c.encodeIfPresent(message, forKey: .message)
    }

    public var isWorking: Bool { state != "done" }
}

/// A conversation's pull request (GitHub) or merge request (GitLab).
public struct PullRequestLink: Codable, Equatable, Sendable {
    public var url: String
    /// `open`, `merged` or `closed`.
    public var state: String

    public init(url: String, state: String) {
        self.url = url
        self.state = state
    }

    public var link: URL? { SafeLink.webURL(url) }

    /// GitLab calls them merge requests.
    public var isMergeRequest: Bool { url.contains("/-/merge_requests/") }

    /// The number at the end of the link (`.../pull/123`, `.../merge_requests/45`).
    public var number: Int? {
        let last = url.split(separator: "?").first?.split(separator: "#").first?
            .split(separator: "/").last
        return last.flatMap { Int($0) }
    }

    /// "PR #123 · merged", "MR !45 · open".
    public var title: String {
        let kind = isMergeRequest ? "MR" : "PR"
        let ref = number.map { (isMergeRequest ? " !" : " #") + String($0) } ?? ""
        return "\(kind)\(ref) · \(state)"
    }
}

/// A conversation stopped by a subscription or API usage limit.
public struct LimitPause: Codable, Equatable, Sendable {
    /// `session` (the 5-hour window), `weekly`, or `limit` (no window known).
    public var kind: String
    /// When the limit resets (RFC 3339), if known.
    public var resetsAt: String?
    /// When the computer plans to resume it (a session limit with the toggle on).
    public var resumeAt: String?
    /// The limit has reset and a one-tap Resume is offered (weekly or unknown limits).
    public var offer: Bool

    public init(kind: String, resetsAt: String? = nil, resumeAt: String? = nil, offer: Bool = false) {
        self.kind = kind
        self.resetsAt = resetsAt
        self.resumeAt = resumeAt
        self.offer = offer
    }

    private enum CodingKeys: String, CodingKey { case kind, resetsAt, resumeAt, offer }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decode(String.self, forKey: .kind)
        resetsAt = try c.decodeIfPresent(String.self, forKey: .resetsAt)
        resumeAt = try? c.decodeIfPresent(String.self, forKey: .resumeAt)
        offer = (try? c.decodeIfPresent(Bool.self, forKey: .offer)) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(kind, forKey: .kind)
        try c.encodeIfPresent(resetsAt, forKey: .resetsAt)
        try c.encodeIfPresent(resumeAt, forKey: .resumeAt)
        if offer { try c.encode(offer, forKey: .offer) }
    }

    public var resetDate: Date? { resetsAt.flatMap { HubDates.date(from: $0) } }
    public var resumeDate: Date? { resumeAt.flatMap { HubDates.date(from: $0) } }

    /// "Session limit", "Weekly limit", "Usage limit".
    public var title: String {
        switch kind {
        case "session": "Session limit"
        case "weekly": "Weekly limit"
        default: "Usage limit"
        }
    }
}

/// `POST /api/todos/{id}/conversation/link`: attach an existing conversation to a todo.
public struct LinkConversationRequest: Encodable, Sendable {
    public var computerId: String
    public var tool: String
    public var sessionId: String
    public var cwd: String

    public init(computerId: String, tool: String, sessionId: String, cwd: String) {
        self.computerId = computerId
        self.tool = tool
        self.sessionId = sessionId
        self.cwd = cwd
    }
}

/// `POST /api/todos/from-conversation`: create a todo already linked to a conversation.
public struct TodoFromConversationRequest: Encodable, Sendable {
    public var title: String
    public var projectId: String
    public var computerId: String
    public var tool: String
    public var sessionId: String
    public var cwd: String

    public init(
        title: String, projectId: String, computerId: String,
        tool: String, sessionId: String, cwd: String
    ) {
        self.title = title
        self.projectId = projectId
        self.computerId = computerId
        self.tool = tool
        self.sessionId = sessionId
        self.cwd = cwd
    }
}

public struct TodoWithConversation: Decodable, Equatable, Sendable {
    public var todo: Todo
    public var conversation: Conversation
}

/// One conversation found on a computer by `ai-todo-sessions list --json`.
/// Shared formatters for `RemoteConversation.updatedDate`, which list rows call while rendering.
/// ISO8601DateFormatter is thread-safe.
private enum RemoteConversationDates {
    static let plain = ISO8601DateFormatter()
    static let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
}

public struct RemoteConversation: Codable, Hashable, Identifiable, Sendable {
    public var tool: String
    public var sessionId: String
    /// `$HOME` already replaced by `~`.
    public var cwd: String
    /// First real user prompt, ≤120 chars.
    public var title: String
    /// ISO 8601 UTC, e.g. `2026-10-16T14:53:02Z`.
    public var updatedAt: String
    public var prompts: Int
    /// A live process is using this conversation right now.
    public var running: Bool
    /// The tmux session whose pane runs it, if any.
    public var tmuxSession: String?

    public var id: String { "\(tool)/\(sessionId)" }

    public init(tool: String, sessionId: String, cwd: String, title: String, updatedAt: String,
                prompts: Int, running: Bool = false, tmuxSession: String? = nil) {
        self.tool = tool
        self.sessionId = sessionId
        self.cwd = cwd
        self.title = title
        self.updatedAt = updatedAt
        self.prompts = prompts
        self.running = running
        self.tmuxSession = tmuxSession
    }

    public var updatedDate: Date? {
        RemoteConversationDates.plain.date(from: updatedAt) ?? RemoteConversationDates.fractional.date(from: updatedAt)
    }

    /// Decodes the script's JSON array (snake_case keys).
    public static func decodeList(_ data: Data) throws -> [RemoteConversation] {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode([RemoteConversation].self, from: data)
    }
}

public struct CreateTodoRequest: Encodable, Sendable {
    public var title: String
    public var projectId: String
    public var importance: TodoImportance?

    public init(title: String, projectId: String, importance: TodoImportance? = nil) {
        self.title = title
        self.projectId = projectId
        self.importance = importance
    }

    private enum CodingKeys: String, CodingKey {
        case title, projectId, importance
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(title, forKey: .title)
        try c.encode(projectId, forKey: .projectId)
        try c.encodeIfPresent(importance, forKey: .importance)
    }
}

/// Partial update; `nil` fields are omitted from the request body.
public struct UpdateTodoRequest: Encodable, Sendable {
    public var title: String?
    public var completed: Bool?
    public var onHold: Bool?
    public var waiting: Bool?
    public var importance: TodoImportance?
    /// `nil`: project unchanged (key absent). `.clear` sends `"project_id": null`.
    public var projectId: ProjectChange?

    public init(title: String? = nil, completed: Bool? = nil,
                importance: TodoImportance? = nil, projectId: ProjectChange? = nil, onHold: Bool? = nil, waiting: Bool? = nil) {
        self.title = title
        self.completed = completed
        self.onHold = onHold
        self.waiting = waiting
        self.importance = importance
        self.projectId = projectId
    }

    private enum CodingKeys: String, CodingKey {
        case title, completed, importance, projectId, onHold, waiting
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(completed, forKey: .completed)
        try c.encodeIfPresent(onHold, forKey: .onHold)
        try c.encodeIfPresent(waiting, forKey: .waiting)
        try c.encodeIfPresent(importance, forKey: .importance)
        try c.encodeChange(projectId, forKey: .projectId)
    }
}

public struct CreateComputerRequest: Encodable, Sendable {
    public var name: String
    public var hostname: String
    public var port: Int?
    public var username: String

    public init(name: String, hostname: String, port: Int? = nil, username: String) {
        self.name = name
        self.hostname = hostname
        self.port = port
        self.username = username
    }
}

/// The answer to `POST /api/todos/{id}/conversation`: the conversation, and whether this
/// open created it (nil from an older hub).
public struct OpenedConversation: Decodable, Sendable {
    public var conversation: Conversation
    public var created: Bool?

    private enum CodingKeys: String, CodingKey { case created }

    public init(from decoder: Decoder) throws {
        conversation = try Conversation(from: decoder)
        created = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(Bool.self, forKey: .created)
    }
}

public struct OpenConversationRequest: Encodable, Sendable {
    public var tool: String
    /// Omitted when `nil` (not managed).
    public var mcpServers: [String]?
    /// This app passes `--worktree` to `ai-todo-open`, so the hub may give a new conversation
    /// its own worktree.
    public var worktrees = true
    /// The first agent's model. Omitted when `nil`.
    public var model: String?
    /// The commit its own worktree starts from (one base for all of a start's agents).
    public var baseSha: String?
    /// How many agents this start opens; the hub refuses several without worktrees.
    public var agents: Int?

    public init(tool: String, mcpServers: [String]? = nil, model: String? = nil, baseSha: String? = nil, agents: Int? = nil) {
        self.tool = tool
        self.mcpServers = mcpServers
        self.model = model
        self.baseSha = baseSha
        self.agents = agents
    }
}

/// `PATCH /api/computers/{id}`. `nil` leaves the default unchanged.
public struct UpdateComputerRequest: Encodable, Sendable {
    public var mcpDefault: MCPDefaultChange?

    public init(mcpDefault: MCPDefaultChange? = nil) {
        self.mcpDefault = mcpDefault
    }

    private enum CodingKeys: String, CodingKey { case mcpDefault }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeMCPDefault(mcpDefault, forKey: .mcpDefault)
    }
}

/// `PUT /api/conversations/{id}/mcp`. The hub requires the key, so `nil` encodes an explicit `null`.
/// `PUT /api/conversations/{id}/resume`.
public struct SetConversationResumeRequest: Encodable, Sendable {
    public var resumeOnReset: Bool

    public init(resumeOnReset: Bool) {
        self.resumeOnReset = resumeOnReset
    }
}

public struct SetConversationServersRequest: Encodable, Sendable {
    public var mcpServers: [String]?

    public init(mcpServers: [String]?) {
        self.mcpServers = mcpServers
    }

    private enum CodingKeys: String, CodingKey { case mcpServers }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if let mcpServers { try c.encode(mcpServers, forKey: .mcpServers) } else { try c.encodeNil(forKey: .mcpServers) }
    }
}

public struct DuplicateConversationRequest: Encodable, Sendable {
    public var sourceId: String
    public var tool: String
    public var label: String
    /// Add agent: a worktree of its own. Omitted (shares, as Duplicate) when false.
    public var ownWorktree: Bool?
    public var model: String?
    /// The commit the new worktree starts from.
    public var baseSha: String?

    public init(sourceId: String, tool: String, label: String, ownWorktree: Bool = false, model: String? = nil, baseSha: String? = nil) {
        self.sourceId = sourceId
        self.tool = tool
        self.label = label
        self.ownWorktree = ownWorktree ? true : nil
        self.model = model
        self.baseSha = baseSha
    }
}

public struct SetConversationSessionRequest: Encodable, Sendable {
    public var sessionId: String
    public var expectedSessionId: String?

    public init(sessionId: String, expectedSessionId: String? = nil) {
        self.sessionId = sessionId
        self.expectedSessionId = expectedSessionId
    }
}

/// One session a conversation has been linked to (`GET /api/conversations/{id}/sessions`).
/// /clear and /new start a new session in the same window and the todo follows it; the
/// earlier ones stay in the tool's history and can be switched back to.
public struct ConversationSession: Decodable, Identifiable, Equatable, Sendable {
    public var sessionId: String
    public var title: String?
    public var firstActivity: String?
    public var lastActivity: String?
    /// The session the conversation is linked to now.
    public var current: Bool

    public var id: String { sessionId }

    public init(sessionId: String, title: String? = nil, firstActivity: String? = nil,
                lastActivity: String? = nil, current: Bool = false) {
        self.sessionId = sessionId
        self.title = title
        self.firstActivity = firstActivity
        self.lastActivity = lastActivity
        self.current = current
    }

    private enum CodingKeys: String, CodingKey {
        case sessionId, title, firstActivity, lastActivity, current
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try container.decode(String.self, forKey: .sessionId)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        firstActivity = try container.decodeIfPresent(String.self, forKey: .firstActivity)
        lastActivity = try container.decodeIfPresent(String.self, forKey: .lastActivity)
        current = try container.decodeIfPresent(Bool.self, forKey: .current) ?? false
    }
}

/// Which todos `GET /api/todos` returns. Default (`nil`) hides todos archived over a day ago.
public enum TodoListFilter: String, Sendable {
    case all
    case archived
}

// MARK: Push notifications

public enum PushPlatform: String, Codable, Sendable {
    case ios, macos
}

/// `PUT /api/push/devices`.
public struct PushDeviceRegistration: Encodable, Sendable {
    /// APNs device token, hex
    public var token: String
    public var platform: PushPlatform
    public var environment: ApsEnvironment
    public var bundleId: String
    public var appVersion: String
    public var deviceName: String?
    /// The app skin's push sound (a bundled `.caf`); nil asks for the system default.
    public var sound: String?

    public init(token: String, platform: PushPlatform, environment: ApsEnvironment, bundleId: String, appVersion: String, deviceName: String? = nil, sound: String? = nil) {
        self.token = token
        self.platform = platform
        self.environment = environment
        self.bundleId = bundleId
        self.appVersion = appVersion
        self.deviceName = deviceName
        self.sound = sound
    }
}

/// A registered device; the server never returns the full token.
public struct PushDevice: Decodable, Equatable, Sendable {
    public var tokenPrefix: String
    public var platform: PushPlatform
    public var environment: ApsEnvironment
    public var bundleId: String
    public var appVersion: String
    public var deviceName: String?
    public var lastSentAt: String?
    public var lastError: String?
    /// Absent from hubs before v43.
    public var sound: String?
}

public struct QuietHours: Codable, Equatable, Sendable {
    /// `HH:MM`
    public var start: String
    /// `HH:MM`; earlier than `start` means the window crosses midnight
    public var end: String
    /// IANA timezone
    public var tz: String

    public init(start: String, end: String, tz: String) {
        self.start = start
        self.end = end
        self.tz = tz
    }
}

/// `GET`/`PUT /api/push/settings`. The server ignores `mutedTodoIds` on PUT (todo mutes have
/// their own endpoint).
public struct PushSettings: Codable, Equatable, Sendable {
    public var notifyWaiting: Bool
    /// Push when a busy run of at least this many minutes goes idle; `nil` = never
    public var doneAfterMinutes: Int?
    public var graceSeconds: Int
    public var quietHours: QuietHours?
    public var mutedProjectIds: [String]
    public var mutedTodoIds: [String]

    public init(
        notifyWaiting: Bool = true,
        doneAfterMinutes: Int? = nil,
        graceSeconds: Int = 20,
        quietHours: QuietHours? = nil,
        mutedProjectIds: [String] = [],
        mutedTodoIds: [String] = []
    ) {
        self.notifyWaiting = notifyWaiting
        self.doneAfterMinutes = doneAfterMinutes
        self.graceSeconds = graceSeconds
        self.quietHours = quietHours
        self.mutedProjectIds = mutedProjectIds
        self.mutedTodoIds = mutedTodoIds
    }
}

/// `GET /api/push/status`.
public struct PushServerStatus: Decodable, Equatable, Sendable {
    public var configured: Bool
    public var lastError: String?
    public var lastSentAt: String?
    public var devices: Int

    public init(configured: Bool, lastError: String?, lastSentAt: String?, devices: Int) {
        self.configured = configured
        self.lastError = lastError
        self.lastSentAt = lastSentAt
        self.devices = devices
    }
}

public struct PushTestResult: Decodable, Equatable, Sendable {
    public var tokenPrefix: String
    public var ok: Bool
    public var reason: String?

    public init(tokenPrefix: String, ok: Bool, reason: String?) {
        self.tokenPrefix = tokenPrefix
        self.ok = ok
        self.reason = reason
    }
}

/// `POST /api/push/presence`. `todo_id` is always sent, `null` to clear.
struct PresenceBody: Encodable {
    var clientId: String
    var todoId: String?

    enum CodingKeys: String, CodingKey { case clientId, todoId }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(clientId, forKey: .clientId)
        try c.encode(todoId, forKey: .todoId)
    }
}

public enum TodoWorkStatus: CaseIterable, Hashable, Sendable {
    case active, waiting, onHold

    public var label: String {
        switch self {
        case .active: "Active"
        case .waiting: "Waiting"
        case .onHold: "On hold"
        }
    }

    public var systemImage: String {
        switch self {
        case .active: "play.circle"
        case .waiting: "clock"
        case .onHold: "pause.circle"
        }
    }
}

extension Todo {
    public var workStatus: TodoWorkStatus {
        if onHold { return .onHold }
        if waiting { return .waiting }
        return .active
    }
}
