import AISessionCore
import SwiftUI

struct FocusPlanSection: View {
    let store: TodoHubStore
    let onOpenTodo: (String) -> Void
    @State private var choosing = false
    @State private var wrapUp: FocusPlan?
    @State private var editing: FocusEntry?
    @State private var error: String?

    var body: some View {
        Section("Focus plan") {
            if let plan = store.focusPlan {
                capacity(plan)
                if plan.entries.isEmpty {
                    Text("Choose a todo and give it an outcome for today.")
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
                if plan.closed {
                    Button("Reopen Plan") { change(plan) { $0.closed = false } }
                } else {
                    Button { choosing = true } label: {
                        Label("Add to Today", systemImage: "plus")
                    }
                    if !plan.entries.isEmpty {
                        Button("Wrap Up Today") { wrapUp = plan }
                    }
                }
            } else if let problem = store.focusError {
                Text(problem).foregroundStyle(.secondary)
                Button("Retry") { Task { await store.loadFocus() } }
            } else {
                ProgressView()
            }
        }
        .skinnedRows()
        .sheet(isPresented: $choosing) {
            FocusTodoPicker(store: store)
        }
        .sheet(item: $editing) { entry in
            FocusEntryEditor(store: store, draft: entry)
        }
        .sheet(isPresented: Binding(get: { wrapUp != nil }, set: { if !$0 { wrapUp = nil } })) {
            if let wrapUp { FocusWrapUp(store: store, plan: wrapUp) }
        }
        .alert("Couldn't Update Today", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    private func capacity(_ plan: FocusPlan) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent("Capacity", value: "\(plan.points) / \(FocusPlan.maximum)")
                .monospacedDigit()
            GeometryReader { proxy in
                let scale = proxy.size.width / Double(FocusPlan.maximum)
                ZStack(alignment: .leading) {
                    Capsule().fill(.secondary.opacity(0.16))
                    Capsule().fill(plan.points > FocusPlan.target ? Color.orange : Color.accentColor)
                        .frame(width: scale * Double(plan.points))
                    Rectangle().fill(Color.primary.opacity(0.65))
                        .frame(width: 2)
                        .offset(x: scale * Double(FocusPlan.target) - 1)
                }
            }
            .frame(height: 7)
            .accessibilityHidden(true)
            Text(plan.closed ? "Day closed" : "24 planned · \(max(0, FocusPlan.maximum - max(FocusPlan.target, plan.points))) reserve left")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func featuredEntry(in plan: FocusPlan) -> FocusEntry? {
        guard !plan.closed else { return nil }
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
            Menu {
                if !plan.closed {
                    Button("Edit Outcome and Next Action") { editing = entry }
                    if entry.deferred, todo != nil {
                        Button("Bring Back Today") {
                            var returning = entry
                            returning.deferred = false
                            editing = returning
                        }
                    } else if !entry.done && !entry.deferred {
                        if plan.mainTodoId != entry.todoId {
                            Button("Make Main Outcome") { change(plan) { $0.mainTodoId = entry.todoId } }
                        }
                        Button("Mark Outcome Done") {
                            change(plan) { updated in
                                guard let index = updated.entries.firstIndex(where: { $0.id == entry.id }) else { return }
                                updated.entries[index].done = true
                                if updated.activeTodoId == entry.id { updated.activeTodoId = nil }
                            }
                        }
                        Button("Defer to Tomorrow") {
                            change(plan) { updated in
                                guard let index = updated.entries.firstIndex(where: { $0.id == entry.id }) else { return }
                                updated.entries[index].deferred = true
                                if updated.activeTodoId == entry.id { updated.activeTodoId = nil }
                                if updated.mainTodoId == entry.id { updated.mainTodoId = nil }
                            }
                        }
                    }
                }
            } label: {
                Label("Actions", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .disabled(store.isSavingFocus)
    }

    private func outcomeLabel(_ entry: FocusEntry, title: String?, plan: FocusPlan, featured: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if featured {
                Text(rowStatus(entry, plan: plan)).font(.caption).foregroundStyle(.secondary)
            }
            Text(entry.outcome)
                .font(featured ? .headline : .callout)
                .fontWeight(plan.mainTodoId == entry.todoId ? .semibold : nil)
            Text(title ?? "Todo unavailable").foregroundStyle(.secondary)
            if !entry.nextAction.isEmpty {
                Text(entry.nextAction).foregroundStyle(.secondary)
            }
            if !featured { Text(rowStatus(entry, plan: plan)).foregroundStyle(.secondary) }
        }
        .font(.callout)
    }

    private func open(_ entry: FocusEntry, in plan: FocusPlan) {
        if plan.closed || entry.done || entry.deferred || plan.activeTodoId == entry.id {
            onOpenTodo(entry.id)
        } else {
            change(plan, open: entry.id) { $0.activeTodoId = entry.id }
        }
    }

    private func rowStatus(_ entry: FocusEntry, plan: FocusPlan) -> String {
        var labels = [entry.size.title]
        if plan.mainTodoId == entry.todoId { labels.append("Main outcome") }
        if plan.activeTodoId == entry.todoId { labels.append("In focus") }
        if entry.done { labels.append("Done") }
        if entry.deferred { labels.append("Deferred") }
        return labels.joined(separator: " · ")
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

private struct FocusTodoPicker: View {
    let store: TodoHubStore
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var editing: FocusEntry?

    private var todos: [Todo] {
        let occupied = Set(store.focusPlan?.entries.filter { !$0.deferred }.map(\.id) ?? [])
        return store.todos.filter {
            !$0.completed && !$0.onHold && !occupied.contains($0.id)
                && (search.isEmpty || $0.title.localizedCaseInsensitiveContains(search))
        }.sorted { lhs, rhs in
            let levels = TodoImportance.allCases
            if lhs.importance != rhs.importance {
                return (levels.firstIndex(of: lhs.importance) ?? 0) > (levels.firstIndex(of: rhs.importance) ?? 0)
            }
            if lhs.dueDate != rhs.dueDate { return (lhs.dueDate ?? "9999") < (rhs.dueDate ?? "9999") }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
    }

    var body: some View {
        NavigationStack {
            List {
                let previous = todos.filter { todo in
                    store.focusCandidates.contains { $0.id == todo.id }
                }
                if !previous.isEmpty {
                    Section("From Your Last Plan") { ForEach(previous, content: pickRow) }
                }
                Section("Todos") {
                    ForEach(todos.filter { todo in !previous.contains { $0.id == todo.id } }, content: pickRow)
                }
            }
            .searchable(text: $search)
            .navigationTitle("Add to Today")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
            .sheet(item: $editing) { entry in
                FocusEntryEditor(store: store, draft: entry) { dismiss() }
            }
        }
        #if os(macOS)
        .frame(minWidth: 450, minHeight: 420)
        #endif
    }

    private func pickRow(_ todo: Todo) -> some View {
        Button {
            var entry = store.focusPlan?.entries.first { $0.id == todo.id }
                ?? store.focusCandidates.first { $0.id == todo.id }
                ?? FocusEntry(todoId: todo.id)
            entry.deferred = false
            editing = entry
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(todo.title)
                Text([todo.importance.rawValue.capitalized, todo.dueDate.map { "Due \($0)" }]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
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

    init(store: TodoHubStore, draft: FocusEntry, onSave: @escaping () -> Void = {}) {
        self.store = store
        _draft = State(initialValue: draft)
        _original = State(initialValue: store.focusPlan?.entries.first { $0.id == draft.id })
        _day = State(initialValue: FocusPlan.day())
        self.onSave = onSave
    }

    private var proposedPoints: Int {
        let plan = store.focusPlan
        let current = plan?.entries.first { $0.id == draft.id && !$0.deferred }
        return (plan?.points ?? 0) - (current?.size.points ?? 0) + (draft.deferred ? 0 : draft.size.points)
    }

    var body: some View {
        NavigationStack {
            Form {
                Text(store.todos.first { $0.id == draft.id }?.title ?? "Todo unavailable")
                TextField("Outcome for today", text: $draft.outcome, axis: .vertical)
                Picker("Size", selection: $draft.size) {
                    ForEach(FocusSize.allCases) { size in
                        Text("\(size.title) · \(size.points) points").tag(size)
                    }
                }
                .disabled(draft.done)
                TextField("Next action", text: $draft.nextAction, axis: .vertical)
                Text(proposedPoints > FocusPlan.maximum
                     ? "Defer or resize a commitment to make room."
                     : "\(proposedPoints) of \(FocusPlan.maximum) points")
                    .foregroundStyle(.secondary)
                if let error { Text(error).foregroundStyle(.red) }
            }
            .formStyle(.grouped)
            .navigationTitle("Today's Outcome")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if let plan = store.focusPlan, proposedPoints > max(plan.points, FocusPlan.target) {
                            confirmReserve = true
                        } else {
                            save()
                        }
                    }
                    .disabled(store.isSavingFocus || store.isOffline || store.focusPlan?.closed != false
                              || proposedPoints > FocusPlan.maximum || draft.outcome.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                              || draft.outcome.unicodeScalars.count > 500 || draft.nextAction.unicodeScalars.count > 500)
                }
            }
            .confirmationDialog("Use Reserve Capacity?", isPresented: $confirmReserve, titleVisibility: .visible) {
                Button("Use Reserve") { save() }
            } message: {
                Text("This puts today's plan at \(proposedPoints) points.")
            }
        }
        #if os(macOS)
        .frame(minWidth: 450, minHeight: 340)
        #endif
    }

    private func save() {
        guard day == FocusPlan.day(), var plan = store.focusPlan, !plan.closed,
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
        if plan.mainTodoId == nil, !entry.deferred { plan.mainTodoId = entry.id }
        Task {
            do {
                try await store.saveFocus(plan)
                dismiss()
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
                if let error { Text(error).foregroundStyle(.red) }
            }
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
            FocusEntryEditor(store: store, draft: entry)
        }
    }
}

private func focusErrorMessage(_ error: Error) -> String {
    (error as? TodoHubError)?.userMessage ?? error.localizedDescription
}
