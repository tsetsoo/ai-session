import AISessionCore
import SwiftUI

/// The main workspaces in the Mac and iPad sidebar.
enum AppMode: String, CaseIterable, Identifiable {
    case sessions, automation, today
    var id: String { rawValue }
    var title: String {
        switch self {
        case .sessions: "Sessions"
        case .automation: "Automation"
        case .today: "Today"
        }
    }
}

/// Today mode's sidebar.
enum TodayItem: String, CaseIterable, Identifiable, Hashable {
    case today, todaysTodos, reminders, people, weekly, settings
    var id: String { rawValue }
    var title: String {
        switch self {
        case .today: "Today"
        case .todaysTodos: "Today's Todos"
        case .reminders: "Reminders"
        case .people: "People & Dates"
        case .weekly: "Weekly"
        case .settings: "Today Settings"
        }
    }
    var systemImage: String {
        switch self {
        case .today: "sun.max"
        case .todaysTodos: "checklist"
        case .reminders: "bell"
        case .people: "person.2"
        case .weekly: "calendar.badge.checkmark"
        case .settings: "gearshape"
        }
    }
}

/// Automation's sidebar.
enum AutomationItem: String, CaseIterable, Identifiable, Hashable {
    case jobs, ideas, watchers, activity
    var id: String { rawValue }

    var title: String {
        switch self {
        case .jobs: "Jobs"
        case .ideas: "Ideas"
        case .watchers: "Watchers"
        case .activity: "Activity"
        }
    }

    var systemImage: String {
        switch self {
        case .jobs: "clock.arrow.circlepath"
        case .ideas: "lightbulb"
        case .watchers: "exclamationmark.triangle"
        case .activity: "list.bullet.rectangle"
        }
    }
}

/// What the big pane shows under Jobs.
enum JobsPaneTarget: Hashable {
    case limits
    case job(String)
    case new
    case edit(String)
    /// A new job from a job plugin (`JobTemplate.id`).
    case template(String)

    /// The list row this target highlights.
    var listSelection: String? {
        switch self {
        case .limits: "limits"
        case let .job(id), let .edit(id): id
        case .new, .template: nil
        }
    }
}

/// What the big pane shows under Ideas.
enum IdeasPaneTarget: Hashable {
    case idea(String)
    case new
    case shape
}

/// A small coloured label for a run's state.
struct RunStateChip: View {
    let state: String
    var detail: String?

    var body: some View {
        Text(detail.map { "\(state) · \($0)" } ?? state)
            .font(.caption2.weight(.medium))
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }

    private var color: Color {
        switch state {
        case "done": DS.success
        case "failed", "missed": DS.destructive
        case "waiting", "running", "due": DS.attention
        default: .secondary
        }
    }
}

/// The workspace destinations stay visible above the current sidebar list.
struct WorkspaceNavigation: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 3) {
            if !model.store.todayAccessDenied {
                destination(.today, icon: "sun.max", shortcut: "3")
            }
            destination(.sessions, icon: "bubble.left.and.text.bubble.right", shortcut: "1",
                        count: Set(model.board.needsYou.map(\.todoId)).count)
            destination(.automation, icon: "bolt.horizontal.circle", shortcut: "2")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Workspaces")
    }

    private func destination(_ mode: AppMode, icon: String, shortcut: KeyEquivalent, count: Int = 0) -> some View {
        let selected = model.appMode == mode
        return Button {
            if mode == .today { model.openToday() }
            else { model.appMode = mode }
        } label: {
            HStack(spacing: 8) {
                Label(mode.title, systemImage: icon)
                Spacer(minLength: 4)
                if count > 0 {
                    Text(count, format: .number)
                        .font(.caption.monospacedDigit())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(.quaternary, in: Capsule())
                        .accessibilityLabel("\(count) need attention")
                }
            }
            .font(.callout.weight(selected ? .semibold : .regular))
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .foregroundStyle(selected ? DS.accent : .primary)
            .background {
                if selected { RoundedRectangle(cornerRadius: 6).fill(DS.accent.opacity(0.13)) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(shortcut, modifiers: [.control, .command])
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
