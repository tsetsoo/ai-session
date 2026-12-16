import Foundation

public enum FocusSize: String, Codable, CaseIterable, Identifiable, Sendable {
    case small, medium, big

    public var id: String { rawValue }
    public var title: String { rawValue.capitalized }

    public var points: Int {
        switch self {
        case .small: 3
        case .medium: 4
        case .big: 6
        }
    }
}

public struct FocusEntry: Codable, Equatable, Identifiable, Sendable {
    public var todoId: String
    public var outcome: String
    public var size: FocusSize
    public var nextAction: String
    public var done: Bool
    public var deferred: Bool
    public var id: String { todoId }

    public init(todoId: String, outcome: String = "", size: FocusSize = .medium, nextAction: String = "", done: Bool = false, deferred: Bool = false) {
        self.todoId = todoId
        self.outcome = outcome
        self.size = size
        self.nextAction = nextAction
        self.done = done
        self.deferred = deferred
    }
}

public struct FocusPlan: Codable, Equatable, Sendable {
    public static let target = 24
    public static let maximum = 36

    public let day: String
    public var revision: Int
    public var entries: [FocusEntry]
    public var mainTodoId: String?
    public var activeTodoId: String?
    public var closed: Bool
    public var scoped: Bool?

    public var canManageDay: Bool { scoped != true }
    public var points: Int { entries.filter { !$0.deferred }.reduce(0) { $0 + $1.size.points } }
    public var active: FocusEntry? { entries.first { $0.todoId == activeTodoId } }

    public static func day(_ date: Date = .now) -> String {
        TodayTime.formatter("yyyy-MM-dd").string(from: date)
    }

    public static func date(forDay day: String) -> Date? {
        TodayTime.formatter("yyyy-MM-dd").date(from: day)
    }

    public static func nextDay(after date: Date) -> Date {
        TodayTime.calendar.dateInterval(of: .day, for: date)?.end ?? date.addingTimeInterval(60)
    }
}

public struct FocusPlanResponse: Decodable, Equatable, Sendable {
    public var plan: FocusPlan
    public var candidates: [FocusEntry]
}
