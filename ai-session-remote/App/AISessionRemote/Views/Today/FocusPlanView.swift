import AISessionCore
import SwiftUI

struct FocusPlanList<Header: View, Footer: View>: View {
    private enum Sheet: Identifiable {
        case board(day: String)
        case edit(FocusEntry, day: String)
        case wrapUp(FocusPlan)

        var id: String {
            switch self {
            case let .board(day): "\(day)/board"
            case let .edit(entry, day): "\(day)/edit/\(entry.id)"
            case let .wrapUp(plan): "\(plan.day)/wrap-up"
            }
        }
    }

    let store: TodoHubStore
    let onOpenTodo: (String) -> Void
    var onShowTodayTodos: (() -> Void)? = nil
    @ViewBuilder var header: () -> Header
    @ViewBuilder var footer: () -> Footer
    @State private var sheet: Sheet?
    @State private var error: String?
    /// Nil follows today across midnight.
    @State private var pickedDay: String?

    private var day: String { pickedDay ?? FocusPlan.day() }
    private var isToday: Bool { day == FocusPlan.day() }
    private var canEdit: Bool { day >= FocusPlan.day() }

    var body: some View {
        List {
            header()
            focusSection
            footer()
        }
        .skinnedList()
        .task(id: "\(day)/\(store.revision)") {
            await store.loadFocus(day: day)
            try? await store.loadFocusDays()
        }
        #if DEBUG
        // `-uiDemoPlanBoard [days from today]`: the planning board open on that day.
        .onAppear {
            guard DemoFixtures.isEnabled, sheet == nil, let offset = DemoFixtures.value(after: "-uiDemoPlanBoard") else { return }
            sheet = .board(day: FocusPlan.day(day, offsetBy: Int(offset) ?? 0))
        }
        #endif
        .sheet(item: $sheet) { destination in
            switch destination {
            case let .board(day):
                FocusPlanBoard(store: store, day: day)
            case let .edit(entry, day):
                NavigationStack {
                    FocusEntryEditor(store: store, draft: entry, day: day) { sheet = nil }
                }
            case let .wrapUp(plan):
                FocusWrapUp(store: store, plan: plan)
            }
        }
        .alert("Couldn't Update Plan", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    private var focusSection: some View {
        Section {
            FocusDayStrip(day: day, plannedDays: store.plannedFocusDays) { picked in
                pickedDay = picked == FocusPlan.day() ? nil : picked
            }
            if let onShowTodayTodos, isToday {
                Button(action: onShowTodayTodos) { Label("Today's Todos", systemImage: "checklist") }
            }
            if let plan = store.focusPlan(for: day) {
                if !plan.entries.isEmpty || !canEdit {
                    FocusCapacityMeter(points: plan.points, closed: plan.closed, canManageDay: plan.canManageDay)
                }
                if plan.entries.isEmpty {
                    Text(canEdit ? "Nothing planned for this day yet." : "No plan was saved for this day.")
                        .foregroundStyle(.secondary)
                }
                let featured = featuredEntry(in: plan)
                if let featured { row(featured, in: plan, featured: true) }
                ForEach(plan.entries.filter { !$0.deferred && $0.id != featured?.id }) { entry in
                    row(entry, in: plan)
                }
                let deferred = plan.entries.filter(\.deferred)
                if !deferred.isEmpty {
                    DisclosureGroup("Deferred") {
                        ForEach(deferred) { entry in row(entry, in: plan) }
                    }
                }
                if canEdit, plan.closed, plan.canManageDay {
                    Button("Reopen Plan") { change(plan) { $0.closed = false } }
                } else if canEdit, !plan.closed {
                    Button { sheet = .board(day: plan.day) } label: {
                        Label(isToday ? "Plan Today" : "Plan This Day", systemImage: "rectangle.stack.badge.plus")
                            .fontWeight(plan.entries.isEmpty ? .semibold : .regular)
                    }
                    .disabled(store.isOffline)
                    if isToday, plan.canManageDay, !plan.entries.isEmpty {
                        Button("Wrap Up Today") { sheet = .wrapUp(plan) }
                    }
                }
            } else if let problem = store.focusError(for: day) {
                Text(problem).foregroundStyle(.secondary)
                Button("Retry") { Task { await store.loadFocus(day: day) } }
            } else {
                ProgressView()
            }
        }
        .skinnedRows()
    }

    private func featuredEntry(in plan: FocusPlan) -> FocusEntry? {
        guard isToday, !plan.closed else { return nil }
        let available = plan.entries.filter { entry in
            !entry.done && !entry.deferred && store.todos.contains { $0.id == entry.todoId }
        }
        return available.first { $0.id == plan.activeTodoId }
            ?? available.first { $0.id == plan.mainTodoId }
            ?? available.first
    }

    private func row(_ entry: FocusEntry, in plan: FocusPlan, featured: Bool = false) -> some View {
        let todo = store.todos.first { $0.id == entry.todoId }
        return HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 6) {
                if featured {
                    outcomeLabel(entry, title: todo?.title, plan: plan, featured: true)
                    Button {
                        open(entry, in: plan)
                    } label: {
                        Label(plan.activeTodoId == entry.id ? "Resume Session" : "Open Session",
                              systemImage: "arrow.up.right")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                } else {
                    Button {
                        open(entry, in: plan)
                    } label: {
                        outcomeLabel(entry, title: todo?.title, plan: plan, featured: false)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(todo == nil)
                    .accessibilityHint("Opens the conversation")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if canEdit, !plan.closed {
                Menu {
                    Button("Edit Outcome and Next Action") { sheet = .edit(entry, day: plan.day) }
                    if entry.deferred, todo != nil {
                        Button(isToday ? "Bring Back Today" : "Bring Back to Plan") {
                            var returning = entry
                            returning.deferred = false
                            sheet = .edit(returning, day: plan.day)
                        }
                    } else if !entry.done && !entry.deferred {
                        if plan.canManageDay, plan.mainTodoId != entry.todoId {
                            Button("Make Main Outcome") { change(plan) { $0.mainTodoId = entry.todoId } }
                        }
                        if isToday {
                            Button("Mark Outcome Done") {
                                change(plan) { updated in
                                    guard let index = updated.entries.firstIndex(where: { $0.id == entry.id }) else { return }
                                    updated.entries[index].done = true
                                    if updated.activeTodoId == entry.id { updated.activeTodoId = nil }
                                }
                            }
                        }
                        Button(isToday ? "Defer to Tomorrow" : "Defer Outcome") {
                            change(plan) { updated in
                                guard let index = updated.entries.firstIndex(where: { $0.id == entry.id }) else { return }
                                updated.entries[index].deferred = true
                                if updated.activeTodoId == entry.id { updated.activeTodoId = nil }
                                if updated.mainTodoId == entry.id { updated.mainTodoId = nil }
                            }
                        }
                    }
                } label: {
                    Label("Actions", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
        .disabled(store.isSavingFocus)
    }

    private func outcomeLabel(_ entry: FocusEntry, title: String?, plan: FocusPlan, featured: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("\(entry.size.title) · \(entry.size.points) pts")
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
                if let status = rowStatus(entry, plan: plan) {
                    Text(status).foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            Text(entry.outcome)
                .font(featured ? .headline : .callout)
                .fontWeight(plan.mainTodoId == entry.todoId ? .semibold : nil)
            Text(title ?? "Todo unavailable").foregroundStyle(.secondary)
            if !entry.nextAction.isEmpty {
                Text(entry.nextAction).foregroundStyle(.secondary)
            }
        }
        .font(.callout)
    }

    private func open(_ entry: FocusEntry, in plan: FocusPlan) {
        if !isToday || !plan.canManageDay || plan.closed || entry.done || entry.deferred || plan.activeTodoId == entry.id {
            onOpenTodo(entry.id)
        } else {
            change(plan, open: entry.id) { $0.activeTodoId = entry.id }
        }
    }

    private func rowStatus(_ entry: FocusEntry, plan: FocusPlan) -> String? {
        var labels: [String] = []
        if plan.mainTodoId == entry.todoId { labels.append("Main outcome") }
        if plan.activeTodoId == entry.todoId { labels.append("In focus") }
        if entry.done { labels.append("Done") }
        if entry.deferred { labels.append("Deferred") }
        return labels.isEmpty ? nil : labels.joined(separator: " · ")
    }

    private func change(_ plan: FocusPlan, open todoID: String? = nil, _ update: (inout FocusPlan) -> Void) {
        var changed = plan
        update(&changed)
        Task {
            do {
                try await store.saveFocus(changed)
                if let todoID { onOpenTodo(todoID) }
            } catch {
                self.error = focusErrorMessage(error)
            }
        }
    }
}

struct TodayTodosList: View {
    let store: TodoHubStore
    let onOpenTodo: (String) -> Void

    var body: some View {
        FocusPlanList(store: store, onOpenTodo: onOpenTodo,
                      header: { EmptyView() }, footer: { EmptyView() })
            .navigationTitle("Today's Todos")
    }
}

struct FocusEntryEditor: View {
    let store: TodoHubStore
    @State private var draft: FocusEntry
    @State private var original: FocusEntry?
    @State private var day: String
    private let onSave: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var confirmReserve = false
    @State private var error: String?

    init(store: TodoHubStore, draft: FocusEntry, day: String = FocusPlan.day(), onSave: @escaping () -> Void = {}) {
        self.store = store
        _draft = State(initialValue: draft)
        _original = State(initialValue: store.focusPlan(for: day)?.entries.first { $0.id == draft.id })
        _day = State(initialValue: day)
        self.onSave = onSave
    }

    private var proposedPoints: Int {
        let plan = store.focusPlan(for: day)
        let current = plan?.entries.first { $0.id == draft.id && !$0.deferred }
        return (plan?.points ?? 0) - (current?.size.points ?? 0) + (draft.deferred ? 0 : draft.size.points)
    }

    var body: some View {
        Form {
            Text(store.todos.first { $0.id == draft.id }?.title ?? "Todo unavailable")
            Section("Outcome") {
                TextEditor(text: $draft.outcome)
                    .multilineTextAlignment(.leading)
                    .frame(minHeight: 65)
                    .accessibilityLabel("Outcome")
            }
            Section("Size") {
                Picker("Size", selection: $draft.size) {
                    ForEach(FocusSize.allCases) { size in
                        Text("\(size.title) · \(size.points) pts").tag(size)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(draft.done)
            }
            Section("Next Action") {
                TextEditor(text: $draft.nextAction)
                    .multilineTextAlignment(.leading)
                    .frame(minHeight: 45)
                    .accessibilityLabel("Next Action")
            }
            Text(proposedPoints > FocusPlan.maximum
                 ? "Defer or resize a commitment to make room."
                 : "\(proposedPoints) of \(FocusPlan.maximum) points")
                .foregroundStyle(.secondary)
            if let error { Text(error).foregroundStyle(DS.error) }
        }
        .skinnedList()
        .formStyle(.grouped)
        .navigationTitle("Plan Outcome")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    if let plan = store.focusPlan(for: day), proposedPoints > max(plan.points, FocusPlan.target) {
                        confirmReserve = true
                    } else {
                        save()
                    }
                }
                .disabled(store.isSavingFocus || store.isOffline || store.focusPlan(for: day)?.closed != false || day < FocusPlan.day()
                          || proposedPoints > FocusPlan.maximum || draft.outcome.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          || draft.outcome.unicodeScalars.count > 500 || draft.nextAction.unicodeScalars.count > 500)
            }
        }
        .confirmationDialog("Use Reserve Capacity?", isPresented: $confirmReserve, titleVisibility: .visible) {
            Button("Use Reserve") { save() }
        } message: {
            Text("This puts the plan at \(proposedPoints) points.")
        }
        #if os(macOS)
        .frame(minWidth: 450, minHeight: 340)
        #endif
    }

    private func save() {
        guard day >= FocusPlan.day(), var plan = store.focusPlan(for: day), !plan.closed,
              original == plan.entries.first(where: { $0.id == draft.id }) else {
            error = "This outcome changed while you were editing. Close the editor and try again."
            return
        }
        var entry = draft
        entry.outcome = entry.outcome.trimmingCharacters(in: .whitespacesAndNewlines)
        entry.nextAction = entry.nextAction.trimmingCharacters(in: .whitespacesAndNewlines)
        if let index = plan.entries.firstIndex(where: { $0.id == entry.id }) {
            plan.entries[index] = entry
        } else {
            plan.entries.append(entry)
        }
        if plan.canManageDay, plan.mainTodoId == nil, !entry.deferred { plan.mainTodoId = entry.id }
        Task {
            do {
                try await store.saveFocus(plan)
                onSave()
            } catch {
                self.error = focusErrorMessage(error)
            }
        }
    }
}

private struct FocusWrapUp: View {
    let store: TodoHubStore
    @State private var plan: FocusPlan
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?

    init(store: TodoHubStore, plan: FocusPlan) {
        self.store = store
        _plan = State(initialValue: plan)
    }

    var body: some View {
        NavigationStack {
            Form {
                ForEach($plan.entries) { $entry in
                    if !entry.done {
                        Section(entry.outcome) {
                            TextField("Next action when you return", text: $entry.nextAction, axis: .vertical)
                        }
                    }
                }
                if let error { Text(error).foregroundStyle(DS.error) }
            }
            .skinnedList()
            .formStyle(.grouped)
            .navigationTitle("Wrap Up Today")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Close Day", action: closeDay)
                        .disabled(store.isSavingFocus || store.isOffline || plan.entries.contains { $0.nextAction.unicodeScalars.count > 500 })
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 450, minHeight: 340)
        #endif
    }

    private func closeDay() {
        guard plan.day == FocusPlan.day() else {
            error = "The date changed. Open the current plan and try again."
            return
        }
        var closed = plan
        closed.closed = true
        closed.activeTodoId = nil
        Task {
            do {
                try await store.saveFocus(closed)
                dismiss()
            } catch {
                self.error = focusErrorMessage(error)
            }
        }
    }
}

struct ConversationFocusStrip: View {
    let todo: Todo
    let store: TodoHubStore
    let showsTodayButton: Bool
    let onToday: () -> Void
    @State private var editing: FocusEntry?

    var body: some View {
        if let plan = store.focusPlan {
            let canAdd = !todo.completed && !plan.closed
                && !plan.entries.contains(where: { $0.id == todo.id && !$0.deferred })
            if showsTodayButton || plan.active != nil || canAdd {
                strip(plan, canAdd: canAdd)
            }
        }
    }

    private func strip(_ plan: FocusPlan, canAdd: Bool) -> some View {
        HStack(spacing: 10) {
            if showsTodayButton {
                Button(action: onToday) { Label("Today", systemImage: "scope") }
                    .buttonStyle(.borderless)
            }
            if let active = plan.active {
                Text(active.outcome)
                    .font(.callout)
                    .lineLimit(1)
                    .foregroundStyle(active.id == todo.id ? .primary : .secondary)
                    .help(active.outcome)
            }
            Spacer(minLength: 0)
            if canAdd {
                Button {
                    var entry = plan.entries.first { $0.id == todo.id } ?? FocusEntry(todoId: todo.id)
                    entry.deferred = false
                    editing = entry
                } label: {
                    Label("Add to Today", systemImage: "plus.circle").labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .help("Add to Today")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
        .sheet(item: $editing) { entry in
            NavigationStack {
                FocusEntryEditor(store: store, draft: entry) { editing = nil }
            }
        }
    }
}

func focusErrorMessage(_ error: Error) -> String {
    (error as? TodoHubError)?.userMessage ?? error.localizedDescription
}
