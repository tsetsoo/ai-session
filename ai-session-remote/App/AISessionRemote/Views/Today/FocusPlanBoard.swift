import AISessionCore
import SwiftUI
import UniformTypeIdentifiers

// Moving between days and filling a day: the week strip on top of every plan, the capacity
// meter, and the board where todos are dragged from their projects into the day.

// MARK: - Day strip

/// One week of days with a step to the day before and after, a jump back to today, and a
/// calendar for any other date. A dot marks the days that already have a plan.
struct FocusDayStrip: View {
    let day: String
    let plannedDays: Set<String>
    /// Days before this one can't be picked (the board plans today and later).
    var earliest: String? = nil
    /// ⌘[ and ⌘] step a day. Only for a sheet: in the main window they belong to the terminal.
    var usesShortcuts = false
    let onPick: (String) -> Void
    @State private var showsCalendar = false
    @State private var calendarDate = Date.now

    private var today: String { FocusPlan.day() }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.spacing.s) {
            HStack(alignment: .center, spacing: DS.spacing.s) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(Self.title(day)).font(.title3.weight(.semibold))
                    Text(Self.distance(from: today, to: day)).font(.caption).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 0)
                if day != today {
                    Button("Today") { onPick(today) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                Button {
                    calendarDate = FocusPlan.date(forDay: day) ?? .now
                    showsCalendar = true
                } label: {
                    Label("Choose Date", systemImage: "calendar").labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .help("Choose a date")
                .popover(isPresented: $showsCalendar) { calendar }
            }
            HStack(spacing: 2) {
                step(-1, label: "Previous Day", systemImage: "chevron.left", key: "[")
                ForEach(FocusPlan.week(containing: day), id: \.self, content: cell)
                step(1, label: "Next Day", systemImage: "chevron.right", key: "]")
            }
        }
        .padding(.vertical, DS.spacing.xs)
    }

    private func allowed(_ candidate: String) -> Bool { earliest.map { candidate >= $0 } ?? true }

    private func step(_ days: Int, label: String, systemImage: String, key: KeyEquivalent) -> some View {
        let target = FocusPlan.day(day, offsetBy: days)
        return Button { onPick(target) } label: {
            Image(systemName: systemImage)
                .font(.callout.weight(.semibold))
                .frame(width: 26, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(allowed(target) ? DS.accent : Color.secondary.opacity(0.4))
        .disabled(!allowed(target))
        .keyboardShortcut(usesShortcuts ? KeyboardShortcut(key, modifiers: .command) : nil)
        .accessibilityLabel(label)
        .help(label)
    }

    private func cell(_ candidate: String) -> some View {
        let selected = candidate == day
        let isToday = candidate == today
        let date = FocusPlan.date(forDay: candidate)
        return Button { onPick(candidate) } label: {
            VStack(spacing: 2) {
                Text(date?.formatted(Self.style.weekday(.abbreviated)) ?? "")
                    .font(.caption2)
                    .foregroundStyle(selected ? DS.onAccent.opacity(0.85) : Color.secondary)
                Text(String(Int(candidate.suffix(2)) ?? 0))
                    .font(.callout.weight(selected || isToday ? .bold : .regular))
                    .monospacedDigit()
                    .foregroundStyle(selected ? DS.onAccent : isToday ? DS.accent : candidate < today ? Color.secondary : Color.primary)
                Circle()
                    .fill(plannedDays.contains(candidate) ? (selected ? DS.onAccent : DS.accent) : Color.clear)
                    .frame(width: 4, height: 4)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(selected ? DS.accent : Color.clear, in: RoundedRectangle(cornerRadius: DS.radius(8), style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: DS.radius(8), style: .continuous)
                    .strokeBorder(isToday && !selected ? DS.accent.opacity(0.5) : Color.clear, lineWidth: 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!allowed(candidate))
        .opacity(allowed(candidate) ? 1 : 0.35)
        .accessibilityLabel([Self.title(candidate), isToday ? "today" : nil,
                             plannedDays.contains(candidate) ? "has a plan" : nil].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// Browsing months moves the selection on some platforms, so the day opens on the button.
    private var calendar: some View {
        VStack(spacing: DS.spacing.s) {
            DatePicker("Date", selection: $calendarDate,
                       in: (earliest.flatMap(FocusPlan.date(forDay:)) ?? .distantPast)...Date.distantFuture,
                       displayedComponents: .date)
                .datePickerStyle(.graphical)
                .labelsHidden()
                .environment(\.timeZone, TodayTime.zone)
            Button("Show \(Self.title(FocusPlan.day(calendarDate)))") {
                showsCalendar = false
                onPick(FocusPlan.day(calendarDate))
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
        }
        .padding()
        .frame(minWidth: 300)
        .presentationCompactAdaptation(.popover)
    }

    private static var style: Date.FormatStyle {
        Date.FormatStyle(date: .omitted, time: .omitted, timeZone: TodayTime.zone)
    }

    static func title(_ day: String) -> String {
        FocusPlan.date(forDay: day)?.formatted(style.weekday(.wide).month(.abbreviated).day()) ?? day
    }

    static func distance(from today: String, to day: String) -> String {
        guard let start = FocusPlan.date(forDay: today), let end = FocusPlan.date(forDay: day) else { return "" }
        // Both are midnights in one zone; a clock change moves the gap by an hour at most.
        let days = Int((end.timeIntervalSince(start) / 86_400).rounded())
        switch days {
        case 0: return "Today"
        case 1: return "Tomorrow"
        case -1: return "Yesterday"
        default: return days > 0 ? "In \(days) days" : "\(-days) days ago"
        }
    }
}

// MARK: - Capacity

/// The day's points against the 24 planned and the 36 at most.
struct FocusCapacityMeter: View {
    let points: Int
    var closed = false
    var canManageDay = true

    private var caption: String {
        if closed { return "Day closed" }
        if points > FocusPlan.maximum { return "Over by \(points - FocusPlan.maximum) points. Shrink or remove an outcome." }
        if points > FocusPlan.target { return "Using reserve, \(FocusPlan.maximum - points) points left" }
        return "\(FocusPlan.target - points) points free before the reserve"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent(canManageDay ? "Capacity" : "Visible Work",
                           value: canManageDay ? "\(points) / \(FocusPlan.maximum)" : "\(points) pts")
                .monospacedDigit()
            if canManageDay {
                GeometryReader { proxy in
                    let scale = proxy.size.width / Double(FocusPlan.maximum)
                    ZStack(alignment: .leading) {
                        Capsule().fill(.secondary.opacity(0.16))
                        Capsule().fill(points > FocusPlan.maximum ? DS.error : points > FocusPlan.target ? DS.attention : DS.accent)
                            .frame(width: scale * Double(min(points, FocusPlan.maximum)))
                        Rectangle().fill(Color.primary.opacity(0.65))
                            .frame(width: 2)
                            .offset(x: scale * Double(FocusPlan.target) - 1)
                    }
                }
                .frame(height: 7)
                .accessibilityHidden(true)
                Text(caption).font(.caption).foregroundStyle(points > FocusPlan.maximum ? DS.error : Color.secondary)
            } else if closed {
                Text("Day closed").font(.caption).foregroundStyle(.secondary)
            }
        }
        .animation(.snappy(duration: 0.2), value: points)
    }
}

// MARK: - Board

/// A todo on its way into a day. Its own type: the todo lists' status sections must not take it.
struct FocusDragTodo: Codable, Transferable {
    let todoID: String

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "com.aisessionremote.focus-todo", conformingTo: .data))
    }
}

/// Plan a day: open todos by project on one side, the day on the other. Drag a todo across, or
/// press its plus. Nothing is saved until Save Plan, or until you move to another day.
struct FocusPlanBoard: View {
    private struct TodoGroup: Identifiable {
        let id: String
        let name: String
        let todos: [Todo]
    }

    private static let carriedID = "carried-over"

    let store: TodoHubStore
    @State private var day: String
    /// The saved plan the edits started from.
    @State private var loaded: FocusPlan?
    @State private var entries: [FocusEntry] = []
    @State private var mainID: String?
    @State private var search = ""
    @State private var collapsed: Set<String> = []
    @State private var newTitle = ""
    @State private var newProjectID: String?
    @State private var isCreating = false
    @State private var isSaving = false
    /// False until this day's plan has been read from the hub since the board showed it.
    @State private var isFresh = false
    @State private var isDropTarget = false
    @State private var message: String?
    @Environment(\.dismiss) private var dismiss
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif

    init(store: TodoHubStore, day: String) {
        self.store = store
        _day = State(initialValue: max(day, FocusPlan.day()))
    }

    private var isWide: Bool {
        #if os(iOS)
        sizeClass != .compact
        #else
        true
        #endif
    }

    private var isDirty: Bool {
        guard let loaded else { return false }
        return entries != loaded.entries || mainID != loaded.mainTodoId
    }

    private var canEdit: Bool { isFresh && !isSaving && loaded?.closed == false && day >= FocusPlan.day() }
    private var planned: [FocusEntry] { entries.filter { !$0.deferred } }
    private var points: Int { planned.reduce(0) { $0 + $1.size.points } }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                FocusDayStrip(day: day, plannedDays: store.plannedFocusDays, earliest: FocusPlan.day(),
                              usesShortcuts: true, onPick: switchDay)
                    .padding(.horizontal, DS.spacing.l)
                    .padding(.top, DS.spacing.s)
                    .disabled(isSaving)
                if let message {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(DS.error)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, DS.spacing.l)
                        .padding(.vertical, DS.spacing.xs)
                }
                Divider().padding(.top, DS.spacing.s)
                if isWide {
                    HStack(spacing: 0) {
                        source
                        Divider()
                        plan.frame(minWidth: 320, idealWidth: 380, maxWidth: 440)
                    }
                } else {
                    VStack(spacing: 0) {
                        // The day takes only the room its outcomes need; the todos get the rest.
                        plan.frame(maxHeight: min(380, 170 + CGFloat(planned.count) * 86))
                        Divider()
                        source
                    }
                }
            }
            .background(DS.windowBackground ?? .clear)
            .navigationTitle("Plan Day")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save Plan") {
                        Task { if await save() { dismiss() } }
                    }
                    .disabled(!isDirty || points > FocusPlan.maximum || isSaving || store.isSavingFocus || store.isOffline)
                }
            }
        }
        .interactiveDismissDisabled(isDirty)
        #if os(iOS)
        // On an iPad the page size leaves room for the two columns side by side.
        .modifier(PageSizedSheet())
        #endif
        .task(id: day) {
            isFresh = false
            adopt()
            await store.loadFocus(day: day)
            guard !Task.isCancelled else { return }
            adopt()
            isFresh = true
            try? await store.loadFocusDays()
        }
        .onChange(of: store.focusPlan(for: day)) { _, _ in
            if !isSaving { rebase() }
        }
        .onChange(of: store.todayAccessDenied) { _, denied in
            if denied { dismiss() }
        }
        #if os(macOS)
        .frame(minWidth: 780, idealWidth: 900, minHeight: 560, idealHeight: 640)
        #endif
    }

    // MARK: Todos by project

    private var groups: [TodoGroup] {
        let occupied = Set(planned.map(\.id))
        let carried = Set(store.focusCandidates(for: day).map(\.id))
        let open = store.todos.filter { todo in
            !todo.completed && !todo.onHold && !occupied.contains(todo.id)
                && (search.isEmpty || todo.title.localizedCaseInsensitiveContains(search)
                    || (store.project(id: todo.projectId)?.name.localizedCaseInsensitiveContains(search) ?? false))
        }.sorted(by: Self.mostPressingFirst)
        var result: [TodoGroup] = []
        let fromLastPlan = open.filter { carried.contains($0.id) }
        if !fromLastPlan.isEmpty {
            result.append(TodoGroup(id: Self.carriedID, name: "Unfinished from your last plan", todos: fromLastPlan))
        }
        let byProject = Dictionary(grouping: open.filter { !carried.contains($0.id) }) { $0.projectId ?? "" }
        result += byProject.map { id, todos in
            TodoGroup(id: "project/\(id)", name: store.project(id: id.isEmpty ? nil : id)?.name ?? "No project", todos: todos)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return result
    }

    private static func mostPressingFirst(_ lhs: Todo, _ rhs: Todo) -> Bool {
        let levels = TodoImportance.allCases
        if lhs.importance != rhs.importance {
            return (levels.firstIndex(of: lhs.importance) ?? 0) > (levels.firstIndex(of: rhs.importance) ?? 0)
        }
        if lhs.dueDate != rhs.dueDate { return (lhs.dueDate ?? "9999") < (rhs.dueDate ?? "9999") }
        return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
    }

    private var source: some View {
        let groups = groups
        return VStack(spacing: 0) {
            VStack(spacing: DS.spacing.s) {
                HStack(spacing: DS.spacing.s) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search todos and projects", text: $search)
                        .textFieldStyle(.plain)
                    if !search.isEmpty {
                        Button { search = "" } label: {
                            Label("Clear Search", systemImage: "xmark.circle.fill").labelStyle(.iconOnly)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, DS.spacing.s)
                .padding(.vertical, 7)
                .background(DS.chipFill, in: RoundedRectangle(cornerRadius: DS.radius(8), style: .continuous))
                newTodoField
            }
            .padding(DS.spacing.m)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: DS.spacing.xs) {
                    if groups.isEmpty {
                        Text(search.isEmpty ? "Every open todo is already in this plan." : "No open todo matches “\(search)”.")
                            .foregroundStyle(.secondary)
                            .padding(DS.spacing.m)
                    }
                    ForEach(groups) { group in
                        Section {
                            if !collapsed.contains(group.id) || !search.isEmpty {
                                ForEach(group.todos) { sourceRow($0, showsProject: group.id == Self.carriedID) }
                            }
                        } header: {
                            groupHeader(group)
                        }
                    }
                }
                .padding(.horizontal, DS.spacing.m)
                .padding(.bottom, DS.spacing.m)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func groupHeader(_ group: TodoGroup) -> some View {
        HStack(spacing: DS.spacing.s) {
            Button {
                if collapsed.contains(group.id) { collapsed.remove(group.id) } else { collapsed.insert(group.id) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .rotationEffect(.degrees(collapsed.contains(group.id) && search.isEmpty ? 0 : 90))
                        .foregroundStyle(.secondary)
                    Text(group.name).font(.subheadline.weight(.semibold))
                    Text("\(group.todos.count)").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(collapsed.contains(group.id) ? "Shows this project's todos" : "Hides this project's todos")
            if group.id == Self.carriedID, canEdit {
                Button("Add All") { group.todos.forEach { add($0.id) } }
                    .buttonStyle(.borderless)
                    .font(.subheadline)
            }
        }
        .padding(.vertical, 6)
    }

    private func sourceRow(_ todo: Todo, showsProject: Bool) -> some View {
        let detail = [showsProject ? store.project(id: todo.projectId)?.name : nil,
                      todo.importance == .medium ? nil : todo.importance.rawValue.capitalized,
                      todo.dueDate.map { "Due \($0)" }].compactMap { $0 }.joined(separator: ", ")
        return HStack(spacing: DS.spacing.s) {
            Image(systemName: "line.3.horizontal")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(todo.title).font(.callout).lineLimit(2)
                if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 0)
            Button { add(todo.id) } label: {
                Label("Add to Plan", systemImage: "plus.circle.fill")
                    .labelStyle(.iconOnly)
                    .font(.title3)
            }
            .buttonStyle(.plain)
            .foregroundStyle(canEdit ? DS.accent : Color.secondary)
            .disabled(!canEdit)
            .help("Add to the plan")
        }
        .padding(.horizontal, DS.spacing.s)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DS.chipFill.opacity(0.6), in: RoundedRectangle(cornerRadius: DS.radius(8), style: .continuous))
        .contentShape(.dragPreview, RoundedRectangle(cornerRadius: DS.radius(8), style: .continuous))
        .draggable(FocusDragTodo(todoID: todo.id))
    }

    // MARK: New todo

    private var projects: [Project] {
        store.projects.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var newProject: Project? {
        projects.first { $0.id == newProjectID } ?? projects.first
    }

    @ViewBuilder
    private var newTodoField: some View {
        if let newProject {
            HStack(spacing: DS.spacing.s) {
                Image(systemName: "plus").foregroundStyle(.secondary)
                TextField("New todo for this day", text: $newTitle)
                    .textFieldStyle(.plain)
                    .onSubmit(createTodo)
                    .disabled(isCreating)
                Menu {
                    Picker("Project", selection: Binding(get: { newProject.id }, set: { newProjectID = $0 })) {
                        ForEach(projects) { project in
                            Text(store.computers.count > 1 ? "\(project.name) (\(project.computer.name))" : project.name)
                                .tag(project.id)
                        }
                    }
                    .pickerStyle(.inline)
                } label: {
                    Text(newProject.name).font(.caption).lineLimit(1)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("Project for the new todo, \(newProject.name)")
                if isCreating {
                    ProgressView().controlSize(.small)
                } else if !newTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button("Add", action: createTodo).buttonStyle(.borderless).fontWeight(.semibold)
                }
            }
            .padding(.horizontal, DS.spacing.s)
            .padding(.vertical, 7)
            .background(DS.chipFill, in: RoundedRectangle(cornerRadius: DS.radius(8), style: .continuous))
            .disabled(!canEdit || store.isOffline)
        }
    }

    private func createTodo() {
        let title = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !isCreating, canEdit, let project = newProject else { return }
        isCreating = true
        let createdFor = day
        Task {
            defer { isCreating = false }
            do {
                if let todo = try await store.addTodo(title: title, projectId: project.id) {
                    newTitle = ""
                    message = nil
                    // The todo exists either way; it joins the plan only if that day is still open here.
                    if day == createdFor { add(todo.id) }
                }
            } catch {
                message = focusErrorMessage(error)
            }
        }
    }

    // MARK: The day

    private var plan: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.spacing.s) {
                if let loaded {
                    FocusCapacityMeter(points: points, closed: loaded.closed, canManageDay: loaded.canManageDay)
                        .padding(.bottom, DS.spacing.xs)
                    if loaded.closed {
                        Text("This day is closed. Reopen it from Today to change it.").foregroundStyle(.secondary)
                    }
                    ForEach(planned) { entry in
                        planRow(binding(entry.id), canManageDay: loaded.canManageDay)
                    }
                    if canEdit { dropHint(isEmpty: planned.isEmpty) }
                } else if let problem = store.focusError(for: day) {
                    Text(problem).foregroundStyle(.secondary)
                    Button("Retry") { Task { await store.loadFocus(day: day); adopt() } }
                } else {
                    ProgressView().frame(maxWidth: .infinity).padding()
                }
            }
            .padding(DS.spacing.m)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(isDropTarget ? DS.accent.opacity(0.08) : Color.clear)
        .dropDestination(for: FocusDragTodo.self) { items, _ in
            guard canEdit else { return false }
            items.forEach { add($0.todoID) }
            return true
        } isTargeted: { isDropTarget = $0 }
    }

    private func dropHint(isEmpty: Bool) -> some View {
        Text(isDropTarget ? "Release to add" : isEmpty ? (isWide ? "Drag todos here, or press the plus next to one." : "Press the plus next to a todo to plan it.")
             : (isWide ? "Drag another todo here" : "Add more from the list below"))
            .font(.callout)
            .foregroundStyle(isDropTarget ? DS.accent : Color.secondary)
            .frame(maxWidth: .infinity, minHeight: isEmpty && isWide ? 120 : 44)
            .overlay {
                RoundedRectangle(cornerRadius: DS.radius(10), style: .continuous)
                    .strokeBorder(isDropTarget ? DS.accent : Color.secondary.opacity(0.35),
                                  style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
            }
    }

    private func planRow(_ entry: Binding<FocusEntry>, canManageDay: Bool) -> some View {
        let value = entry.wrappedValue
        let todo = store.todos.first { $0.id == value.id }
        let isMain = mainID == value.id
        let locked = value.done || !canEdit
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: DS.spacing.s) {
                if canManageDay {
                    Button { mainID = isMain ? nil : value.id } label: {
                        Label(isMain ? "Main Outcome" : "Make Main Outcome", systemImage: isMain ? "star.fill" : "star")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(isMain ? DS.star : Color.secondary)
                    .disabled(locked)
                    .help(isMain ? "The day's main outcome" : "Make this the day's main outcome")
                }
                TextField("Outcome", text: entry.outcome, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.callout.weight(.medium))
                    .lineLimit(1...4)
                    .disabled(locked)
                if value.done {
                    Label("Done", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(DS.success)
                } else if canEdit {
                    Button { remove(value.id) } label: {
                        Label("Remove from Plan", systemImage: "xmark").labelStyle(.iconOnly).font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Remove from the plan")
                }
            }
            HStack(spacing: DS.spacing.s) {
                Text([store.project(id: todo?.projectId)?.name,
                      todo.map { $0.title == value.outcome ? nil : $0.title } ?? "Todo unavailable"]
                    .compactMap { $0 }.joined(separator: ", "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Picker("Size", selection: entry.size) {
                    ForEach(FocusSize.allCases) { size in
                        Text("\(size.title.prefix(1)) \(size.points)")
                            .accessibilityLabel("\(size.title), \(size.points) points")
                            .tag(size)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
                .disabled(locked)
            }
        }
        .padding(DS.spacing.s)
        .background(DS.chipFill, in: RoundedRectangle(cornerRadius: DS.radius(10), style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: DS.radius(10), style: .continuous)
                .strokeBorder(isMain ? DS.accent.opacity(0.6) : Color.clear, lineWidth: 1)
        }
    }

    private func binding(_ id: String) -> Binding<FocusEntry> {
        Binding(
            get: { entries.first { $0.id == id } ?? FocusEntry(todoId: id) },
            set: { updated in
                if let index = entries.firstIndex(where: { $0.id == id }) { entries[index] = updated }
            }
        )
    }

    // MARK: Changes

    private func adopt() {
        guard let plan = store.focusPlan(for: day) else {
            loaded = nil
            entries = []
            mainID = nil
            return
        }
        loaded = plan
        entries = plan.entries
        mainID = plan.mainTodoId
    }

    /// The plan changed on the hub: keep what was changed here and take the rest from there.
    private func rebase() {
        guard let base = loaded, let latest = store.focusPlan(for: day), isDirty else {
            adopt()
            return
        }
        guard latest != base else { return }
        func saved(_ id: String, in plan: FocusPlan) -> FocusEntry? { plan.entries.first { $0.id == id } }
        var merged: [FocusEntry] = entries.compactMap { mine in
            let old = saved(mine.id, in: base)
            guard let new = saved(mine.id, in: latest) else {
                // Removed elsewhere and untouched here: gone. Added or edited here: kept.
                return mine == old ? nil : mine
            }
            // Finished work can't be changed; an outcome untouched here follows the hub.
            return new.done || mine == old ? new : mine
        }
        for new in latest.entries where !merged.contains(where: { $0.id == new.id }) {
            // New on the hub, or finished there after it was removed here.
            if saved(new.id, in: base) == nil || new.done { merged.append(new) }
        }
        if mainID == base.mainTodoId { mainID = latest.mainTodoId }
        if let main = mainID, !merged.contains(where: { $0.id == main && !$0.deferred }) { mainID = nil }
        entries = merged
        loaded = latest
    }

    private func add(_ todoID: String) {
        guard canEdit, let todo = store.todos.first(where: { $0.id == todoID }), !todo.completed else { return }
        let existing = entries.firstIndex { $0.id == todoID }
        if let existing, !entries[existing].deferred { return }
        // A saved outcome removed by mistake comes back as it was saved.
        var entry = existing.map { entries[$0] }
            ?? loaded?.entries.first { $0.id == todoID }
            ?? store.focusCandidates(for: day).first { $0.id == todoID }
            ?? FocusEntry(todoId: todoID)
        entry.deferred = false
        if entry.outcome.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { entry.outcome = todo.title }
        guard points + entry.size.points <= FocusPlan.maximum else {
            message = "This day is full. Shrink or remove an outcome to make room."
            return
        }
        message = nil
        withAnimation(.snappy(duration: 0.2)) {
            if let existing { entries[existing] = entry } else { entries.append(entry) }
        }
    }

    private func remove(_ id: String) {
        message = nil
        withAnimation(.snappy(duration: 0.2)) {
            entries.removeAll { $0.id == id }
            if mainID == id { mainID = nil }
        }
    }

    private func switchDay(_ picked: String) {
        guard picked != day, picked >= FocusPlan.day() else { return }
        Task {
            if await save() {
                message = nil
                day = picked
            }
        }
    }

    /// True when there is nothing left unsaved.
    private func save() async -> Bool {
        guard !isSaving else { return false }
        rebase()
        guard isDirty, var plan = loaded else { return true }
        guard points <= FocusPlan.maximum else {
            message = "This day is over capacity. Shrink or remove an outcome."
            return false
        }
        plan.entries = entries.map { entry in
            var entry = entry
            let outcome = entry.outcome.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallback = store.todos.first { $0.id == entry.id }?.title ?? "Untitled"
            entry.outcome = String(String.UnicodeScalarView((outcome.isEmpty ? fallback : outcome).unicodeScalars.prefix(500)))
            return entry
        }
        let open = plan.entries.filter { !$0.deferred }
        if plan.canManageDay {
            plan.mainTodoId = open.first { $0.id == mainID }?.id ?? open.first { !$0.done }?.id
        }
        if let active = plan.activeTodoId, !open.contains(where: { $0.id == active && !$0.done }) {
            plan.activeTodoId = nil
        }
        // Nothing is edited while the save runs, so adopting the saved plan loses nothing.
        isSaving = true
        defer { isSaving = false }
        do {
            try await store.saveFocus(plan)
            adopt()
            message = nil
            return true
        } catch {
            // A refused save reloads the plan: fold it in so the next try starts from it.
            rebase()
            message = focusErrorMessage(error)
            return false
        }
    }
}

#if os(iOS)
private struct PageSizedSheet: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.presentationSizing(.page)
        } else {
            content
        }
    }
}
#endif
