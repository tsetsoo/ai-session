import Foundation

/// The job form's fields as a value: built from a job, turned back into a request, and
/// compared to tell whether leaving the form would drop changes.
public struct JobDraft: Equatable, Sendable {
    public enum Kind: String, CaseIterable, Identifiable, Sendable {
        case conversation = "Conversation", research = "Research ideas", push = "Push", todo = "Todo", watch = "Watch"
        public var id: String { rawValue }
    }

    public var name = ""
    public var usesCron = true
    public var cron = "0 9 * * *"
    public var kind = Kind.conversation
    public var projectId = ""
    public var computerId = ""
    public var tool = "claude"
    public var prompt = ""
    public var priority = JobPriority.background
    public var waits = true
    public var ownThresholds = false
    public var fiveHour = 60
    public var weekly = 80
    public var title = ""
    public var pushBody = ""
    public var maxRuns = 4
    /// Watch: the watcher's file name in ~/.ai-remote/watchers.
    public var watcher = "sentry"
    /// Watch: the debugging conversations' tool; "" = push only.
    public var debugTool = "claude"
    /// A conversation's model (from a job template); nil: the tool's default.
    public var model: String?
    /// The template's title, while the name is still the one made from it.
    public var templateTitle: String?
    public var watcherTemplateRunbook: String?
    public var watcherTemplateDescription: String?
    /// A watch job's usual schedule.
    public static let watchCron = "*/10 * * * *"
    /// A kind this app can't edit (a newer hub).
    public var unsupportedKind: String?

    public init() {}

    public init(job: SchedulerJob) {
        name = job.name
        maxRuns = job.maxRunsPerDay
        switch job.trigger {
        case let .cron(expr): usesCron = true; cron = expr
        case .manual: usesCron = false
        }
        switch job.action {
        case let .conversation(a), let .research(a):
            if case .research = job.action { kind = .research } else { kind = .conversation }
            projectId = a.projectId
            computerId = a.computerId ?? ""
            tool = a.tool
            model = a.model
            prompt = a.prompt
            priority = a.priority
            switch a.limit {
            case .always: waits = false
            case let .wait(five, week):
                waits = true
                ownThresholds = five != nil || week != nil
                fiveHour = five ?? 60
                weekly = week ?? 80
            }
        case let .push(t, b):
            kind = .push; title = t; pushBody = b
        case let .todo(t, p):
            kind = .todo; title = t; projectId = p ?? ""
        case let .watch(w):
            kind = .watch; projectId = w.projectId; computerId = w.computerId; watcher = w.watcher
            debugTool = w.debugTool ?? ""; prompt = w.prompt
        case let .unsupported(k):
            unsupportedKind = k
        }
    }

    public func isDirty(comparedTo original: JobDraft) -> Bool {
        self != original
    }

    public var canSave: Bool {
        guard unsupportedKind == nil, !name.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        if usesCron && cron.trimmingCharacters(in: .whitespaces).isEmpty { return false }
        switch kind {
        case .conversation: return !projectId.isEmpty && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .research: return !projectId.isEmpty
        case .push: return !title.trimmingCharacters(in: .whitespaces).isEmpty
        case .todo: return !projectId.isEmpty && !title.trimmingCharacters(in: .whitespaces).isEmpty
        case .watch: return !projectId.isEmpty && !computerId.isEmpty && !watcher.trimmingCharacters(in: .whitespaces).isEmpty
        }
    }

    public var trigger: JobTrigger {
        usesCron ? .cron(cron.trimmingCharacters(in: .whitespaces)) : .manual
    }

    private var conversation: ConversationJobAction {
        ConversationJobAction(
            projectId: projectId, computerId: computerId.isEmpty ? nil : computerId, tool: tool, folder: nil,
            prompt: prompt, priority: priority,
            limit: waits ? .wait(fiveHour: ownThresholds ? fiveHour : nil, weekly: ownThresholds ? weekly : nil) : .always,
            model: kind == .conversation ? model : nil
        )
    }

    public var action: JobAction {
        switch kind {
        case .conversation: .conversation(conversation)
        case .research: .research(conversation)
        case .push: .push(title: title, body: pushBody)
        case .todo: .todo(title: title, projectId: projectId.isEmpty ? nil : projectId)
        case .watch: .watch(WatchJobAction(projectId: projectId, computerId: computerId,
                                           watcher: watcher.trimmingCharacters(in: .whitespaces),
                                           debugTool: debugTool.isEmpty ? nil : debugTool, prompt: prompt))
        }
    }

    public var createRequest: CreateJobRequest {
        CreateJobRequest(name: name, trigger: trigger, action: action, maxRunsPerDay: maxRuns)
    }

    public var updateRequest: UpdateJobRequest {
        UpdateJobRequest(name: name, trigger: trigger, action: action, maxRunsPerDay: maxRuns)
    }
}

public extension JobDraft {
    /// A job form filled from a job plugin. `projects`: (id, name, computer), for the manifest's default
    /// project; `choose` leaves it for the user.
    init(template: JobTemplate, projects: [(id: String, name: String, computerId: String?)]) {
        self.init()
        let title = template.title.isEmpty ? template.name : template.title
        templateTitle = title
        name = title
        kind = .conversation
        usesCron = true
        cron = template.cron
        tool = template.tool == "codex" ? "codex" : "claude"
        model = template.model
        prompt = template.prompt
        priority = template.priority == "urgent" ? .urgent : .background
        waits = template.limit != "always"
        if let watcher = template.watcher {
            kind = .watch
            self.watcher = watcher
            debugTool = template.tool
            computerId = template.computerId ?? ""
            watcherTemplateRunbook = template.runbook
            watcherTemplateDescription = template.description
            return
        }
        if template.project == "choose" {
            // The chosen project's own computer, not whichever Mac reported the template.
            computerId = ""
        } else {
            computerId = template.computerId ?? ""
            if let project = projects.first(where: { $0.name == template.project && $0.computerId.map(template.isOffered(forProjectOn:)) != false }) {
                projectId = project.id
                name = "\(title) · \(project.name)"
            }
        }
    }

    /// Picks the project; a name still made from the template follows it ("Weekly upkeep · app").
    mutating func chooseProject(_ id: String, name projectName: String) {
        projectId = id
        guard let title = templateTitle, name == title || name.hasPrefix(title + " · ") else { return }
        name = "\(title) · \(projectName)"
    }

    /// A new job's form with its project already chosen, so taking it as the "original" leaves
    /// an untouched form clean.
    static func new(defaultProjectID: String?) -> JobDraft {
        var draft = JobDraft()
        draft.projectId = defaultProjectID ?? ""
        return draft
    }
}
