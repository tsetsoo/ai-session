import Foundation

/// What Voice Mode lets the user hear while the agent works: a tick when a step arrives, and
/// now and then a sentence saying what it is doing, or that nothing has happened for a while.
/// One value per stretch of work; `update` is called about once a second.
public struct VoiceProgress: Sendable {
    public enum Event: Equatable, Sendable {
        case step
        case say(String)
    }

    /// Short work needs no commentary.
    public static let firstReport: TimeInterval = 20
    public static let gap: TimeInterval = 45
    private static let settling: TimeInterval = 10
    /// With nothing new the reports get rarer, up to this far apart.
    public static let longestGap: TimeInterval = 300

    private var nextReport = Self.firstReport
    private var currentGap = Self.gap
    private var started = false
    private var lastStep: String?
    private var lastStepAt: TimeInterval = 0
    private var reportedStep: String?
    /// The user message the work started from: one sent mid-task doesn't start the count again.
    private var turnStart: String?

    public init() {}

    /// `entries` is the transcript, nil when it can't be loaded; `elapsed` is the time since the
    /// work started. Steps that were there at the first call make no sound.
    public mutating func update(entries: [ConversationMessage]?, elapsed: TimeInterval) -> Event? {
        guard let entries else {
            guard elapsed >= nextReport else { return nil }
            scheduleNext(after: elapsed, news: false)
            return .say("It’s still working, but I can’t load what it’s doing.")
        }
        let steps = steps(in: entries, elapsed: elapsed)
        var isNew = false
        if let last = steps.last, last.id != lastStep {
            isNew = started
            lastStep = last.id
            lastStepAt = elapsed
        }
        started = true
        guard elapsed >= nextReport else { return isNew ? .step : nil }

        let news = lastStep != reportedStep
        reportedStep = lastStep
        scheduleNext(after: elapsed, news: news)
        guard let last = steps.last else {
            return .say("No steps yet, \(Self.spoken(elapsed)) in.")
        }
        let doing = Self.doing(last)
        if news {
            return .say(Self.report(doing, steps: steps.count))
        }
        return .say("Nothing new for \(Self.spoken(elapsed - lastStepAt)). The last step was \(doing.prefix(1).lowercased() + doing.dropFirst()).")
    }

    /// Asked for ("What is it doing?"): the answer now, whatever was said before.
    public mutating func answer(entries: [ConversationMessage]?, elapsed: TimeInterval) -> String {
        guard let entries else { return "It’s still working, but I can’t load what it’s doing." }
        let steps = steps(in: entries, elapsed: elapsed)
        lastStep = steps.last?.id ?? lastStep
        reportedStep = lastStep
        started = true
        scheduleNext(after: elapsed, news: true)
        guard let last = steps.last else { return "No steps yet, \(Self.spoken(elapsed)) in." }
        return Self.report(Self.doing(last), steps: steps.count)
    }

    private static func report(_ doing: String, steps: Int) -> String {
        steps == 1 ? "\(doing)." : "\(doing). \(steps) steps so far."
    }

    private mutating func scheduleNext(after elapsed: TimeInterval, news: Bool) {
        currentGap = news ? Self.gap : min(currentGap * 2, Self.longestGap)
        nextReport = elapsed + currentGap
    }

    /// The steps since the user message the work started from. Harness records stored as user
    /// turns don't count.
    private mutating func steps(in entries: [ConversationMessage], elapsed: TimeInterval) -> [ConversationMessage] {
        var start = entries.lastIndex { $0.id == turnStart }
        // At first, the message that started the work may still be on its way here.
        if start == nil || elapsed < Self.settling {
            start = entries.lastIndex { $0.role == .user && $0.visibleInChat != nil }
            turnStart = start.map { entries[$0].id }
        }
        return entries[(start.map { $0 + 1 } ?? 0)...].filter { $0.role == .activity }
    }

    /// "Editing ChatComposer.swift", "Running tests". Commands and patterns aren't read out:
    /// they make no sense by ear.
    static func doing(_ step: ConversationMessage) -> String {
        if Delegation.isStartingCall(step) { return "Handing work to another agent" }
        let file = step.target?.split(separator: "/").last.map(String.init)
        switch step.kind ?? .other {
        case .read: return "Reading \(file ?? "a file")"
        case .edit: return "Editing \(file ?? "a file")"
        case .search: return "Searching"
        case .run: return running(step.target ?? "")
        case .other: return "Using a tool"
        }
    }

    private static let commands: [(pattern: String, spoken: String)] = [
        (#"\b(swift|cargo|npm|pnpm|yarn|bun|go|make|gradlew?|mvn|dotnet)( run)? test\b|\b(pytest|jest|vitest)\b|\bxcodebuild\b.*\btest\b"#, "Running tests"),
        (#"\b(swift|cargo|npm|pnpm|yarn|bun|go|make|gradlew?|dotnet|docker)( run)? build\b|\bxcodebuild\b"#, "Building"),
        (#"\bgit push\b"#, "Pushing to git"),
        (#"\bgit commit\b"#, "Committing"),
    ]

    private static func running(_ command: String) -> String {
        commands.first { command.range(of: $0.pattern, options: .regularExpression) != nil }?.spoken ?? "Running a command"
    }

    static func spoken(_ time: TimeInterval) -> String {
        let seconds = max(1, Int(time))
        if seconds < 60 { return seconds == 1 ? "1 second" : "\(seconds) seconds" }
        let minutes = Int((time / 60).rounded())
        return minutes == 1 ? "1 minute" : "\(minutes) minutes"
    }
}
