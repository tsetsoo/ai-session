import Foundation

/// A todo's steps: one agent each, run in order in one shared worktree.
public struct TodoChain: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var todoId: String
    public var computerId: String
    /// `draft`, `running`, `done` or `cancelled`.
    public var state: String
    public var cwd: String?
    public var branch: String?
    public var steps: [ChainStep]

    public init(id: String, todoId: String, computerId: String, state: String = "draft",
                cwd: String? = nil, branch: String? = nil, steps: [ChainStep]) {
        self.id = id
        self.todoId = todoId
        self.computerId = computerId
        self.state = state
        self.cwd = cwd
        self.branch = branch
        self.steps = steps
    }
}

public struct ChainStep: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    /// 1 for the first step.
    public var position: Int
    public var tool: String
    public var model: String?
    public var effort: String?
    public var prompt: String
    /// `pending`, `queued`, `running`, `blocked`, `stopped`, `failed`, `done` or `skipped`.
    public var state: String
    /// What the agent handed to the next step.
    public var note: String?
    /// Why it is blocked, stopped or failed.
    public var reason: String?
    public var conversationId: String?

    public init(id: String, position: Int, tool: String, model: String? = nil, effort: String? = nil, prompt: String,
                state: String = "pending", note: String? = nil, reason: String? = nil, conversationId: String? = nil) {
        self.id = id
        self.position = position
        self.tool = tool
        self.model = model
        self.effort = effort
        self.prompt = prompt
        self.state = state
        self.note = note
        self.reason = reason
        self.conversationId = conversationId
    }

    public var isPending: Bool { state == "pending" }
    public var isOver: Bool { state == "done" || state == "skipped" }
    /// The chain waits here until the user answers in its chat, continues or skips.
    public var needsYou: Bool { ["blocked", "stopped", "failed"].contains(state) }

    public var stateText: String {
        switch state {
        case "pending": "Not started"
        case "queued": "Waiting to start"
        case "running": "Running"
        case "blocked": "Blocked"
        case "stopped": "Stopped"
        case "failed": "Couldn't start"
        case "done": "Done"
        case "skipped": "Skipped"
        default: state.capitalized
        }
    }
}

public enum ChainAction: String, Sendable {
    case start, `continue`, skip, cancel
}

extension TodoChain {
    public var isRunning: Bool { state == "running" }
    /// The first step that isn't over.
    public var current: ChainStep? { steps.first { !$0.isOver } }
    /// The step the chain waits at for the user.
    public var waiting: ChainStep? { isRunning ? current.flatMap { $0.needsYou ? $0 : nil } : nil }
    public var canStart: Bool { !isRunning && current != nil }
    /// Steps that can't be edited any more.
    public var begun: [ChainStep] { steps.filter { !$0.isPending } }
    /// The worktree exists, so the computer can't change.
    public var hasStarted: Bool { cwd != nil || !begun.isEmpty }

    /// One line on where the steps are.
    public var summary: String {
        let count = steps.count == 1 ? "1 step" : "\(steps.count) steps"
        guard let current else {
            let skipped = steps.filter { $0.state == "skipped" }.count
            return skipped == 0 ? "\(count) done" : "\(count) over, \(skipped) skipped"
        }
        let place = "Step \(current.position) of \(steps.count)"
        if isRunning {
            if current.needsYou { return "\(place) needs you" }
            if current.state == "queued" { return "\(place) is waiting to start" }
            return "\(place) is running · \(ResearchAgents.toolName(current.tool))"
        }
        if state == "cancelled" { return "Cancelled at step \(current.position) of \(steps.count)" }
        return hasStarted ? "\(place) hasn't started" : "\(count), not started"
    }
}

/// `PUT /api/todos/{id}/chain`: the steps that haven't started, in order.
public struct SaveChainRequest: Encodable, Equatable, Sendable {
    public struct Step: Encodable, Equatable, Sendable {
        public var id: String?
        public var tool: String
        public var model: String?
        public var effort: String?
        public var prompt: String
    }

    public var computerId: String?
    public var steps: [Step]

    public init(computerId: String?, steps: [Step]) {
        self.computerId = computerId
        self.steps = steps
    }
}

/// A step being written or edited.
public struct ChainStepRow: Equatable, Identifiable, Sendable {
    public var id: UUID
    /// The hub's id; nil for a step it doesn't have yet.
    public var stepId: String?
    public var tool: String
    public var model: String
    public var effort: String
    public var prompt: String

    public init(id: UUID = UUID(), stepId: String? = nil, tool: String, model: String = "", effort: String = "", prompt: String = "") {
        self.id = id
        self.stepId = stepId
        self.tool = tool
        self.model = model
        self.effort = effort
        self.prompt = prompt
    }
}

/// The steps that haven't started, while they are edited. The chain can move on meanwhile.
public struct ChainDraft: Equatable, Sendable {
    public static let maxSteps = 10
    public static let maxPrompt = 8000
    public static let tools = ["claude", "codex"]

    public var rows: [ChainStepRow]
    /// The hub's pending steps the rows were made from.
    private var base: [ChainStep]

    /// A todo without steps starts with one empty row.
    public init(chain: TodoChain?, offered: [String] = ChainDraft.tools) {
        base = chain?.steps.filter(\.isPending) ?? []
        rows = base.map(Self.row)
        if chain == nil { rows = [ChainStepRow(tool: offered.first ?? "claude")] }
    }

    private static func row(_ step: ChainStep) -> ChainStepRow {
        ChainStepRow(stepId: step.id, tool: step.tool, model: step.model ?? "", effort: step.effort ?? "", prompt: step.prompt)
    }

    private static func spec(_ row: ChainStepRow) -> SaveChainRequest.Step {
        let model = row.model.trimmingCharacters(in: .whitespaces)
        return .init(id: row.stepId, tool: row.tool, model: model.isEmpty ? nil : model,
                     effort: row.effort.isEmpty ? nil : row.effort,
                     prompt: row.prompt.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    public var steps: [SaveChainRequest.Step] { rows.map(Self.spec) }
    /// Something the hub doesn't have. An untouched empty first row isn't.
    public var isDirty: Bool {
        if base.isEmpty, rows.allSatisfy({ $0.stepId == nil && Self.spec($0).prompt.isEmpty }) { return false }
        return steps != base.map { Self.spec(Self.row($0)) }
    }

    /// Takes the hub's newer steps. Edits stay, except on steps that started meanwhile.
    public mutating func update(from chain: TodoChain?) {
        let pending = chain?.steps.filter(\.isPending) ?? []
        guard pending != base else { return }
        guard isDirty else {
            if chain != nil { self = ChainDraft(chain: chain) }
            return
        }
        let waiting = Set(pending.map(\.id))
        let begun = Set(chain?.begun.map(\.id) ?? [])
        let known = Set(base.map(\.id))
        rows.removeAll { $0.stepId.map(begun.contains) ?? false }
        // Removed on another device: the edited copy becomes a new step.
        for index in rows.indices where rows[index].stepId.map({ !waiting.contains($0) }) ?? false {
            rows[index].stepId = nil
        }
        rows += pending.filter { !known.contains($0.id) }.map(Self.row)
        base = pending
    }

    /// After saving, when the hub's copy is the one to edit.
    public mutating func reset(to chain: TodoChain) { self = ChainDraft(chain: chain) }

    public func canAdd(begun: Int) -> Bool { rows.count + begun < Self.maxSteps }

    /// The other agent than the step before, so a review isn't done by the one that wrote it.
    public mutating func add(offered: [String], after previous: String? = nil) {
        let last = rows.last?.tool ?? previous
        rows.append(ChainStepRow(tool: offered.first { $0 != last } ?? offered.first ?? last ?? "claude"))
    }

    public mutating func move(_ id: UUID, by offset: Int) {
        guard let index = rows.firstIndex(where: { $0.id == id }), rows.indices.contains(index + offset) else { return }
        rows.swapAt(index, index + offset)
    }

    /// Why these steps can't be saved, or nil. `begun` is how many come before them.
    public func problem(offered: [String], begun: Int) -> String? {
        for (index, row) in rows.enumerated() {
            let step = "Step \(begun + index + 1)"
            let prompt = Self.spec(row).prompt
            if prompt.isEmpty { return "\(step) needs a prompt." }
            // The hub counts Unicode scalars.
            if prompt.unicodeScalars.count > Self.maxPrompt { return "\(step)'s prompt is longer than \(Self.maxPrompt) characters." }
            if !ResearchAgents.isValidModel(row.model) { return "\(step) needs a valid model." }
            if !offered.contains(row.tool) { return "\(step): \(ResearchAgents.toolName(row.tool)) isn't installed on this computer." }
        }
        return nil
    }
}
