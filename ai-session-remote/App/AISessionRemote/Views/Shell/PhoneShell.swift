#if os(iOS)
import AISessionCore
import SwiftData
import SwiftUI

/// The iPhone app opens on Today. Sessions is badged with the Needs-you count.
/// Each tab is its own navigation stack with a large title and ⚙ for Settings; opening a todo
/// pushes its conversation full screen, without the tab bar. Opening never starts the agent: a
/// running conversation attaches, anything else shows Start / Resume.
///
/// On iPad in compact width the open conversation is kept in `AppModel.selectedTodoID`, so it
/// survives the swap to and from `MacShell` (see `reopenSelection`).
struct PhoneShell: View {
    enum Tab: String, Hashable {
        case today, todos, conversations, projects, automation, computers
    }

    enum Route: Hashable {
        /// A todo's conversation, from a tap, a notification, or the Mac layout's selection
        /// pushed again after an iPad shell swap. It attaches only if the conversation runs,
        /// like a selection on the Mac.
        case todo(String)
        case todayPage(TodayItem)
        case computer(String)
        case project(String)

        var todoID: String? {
            switch self {
            case let .todo(id): id
            case .computer, .project, .todayPage: nil
            }
        }
    }

    /// Settings as a sheet, optionally opened on one destination.
    private struct SettingsRequest: Identifiable {
        let id = UUID()
        let initial: SettingsDestination?
    }

    @Environment(AppModel.self) private var model
    @Query(sort: \HostEntity.displayName) private var hosts: [HostEntity]
    @State private var tab: Tab = .today
    @State private var todosPath: [Route] = []
    @State private var conversationsPath: [Route] = []
    @State private var projectsPath: [Route] = []
    @State private var computersPath: [Route] = []
    @State private var todayPath: [Route] = []
    /// Unused (Automation pushes views, not routes); keeps `currentPath` total.
    @State private var automationPath: [Route] = []
    @AppStorage("showScheduledTodos") private var showScheduled = true
    @State private var filter = ConversationListView.Filter.review
    /// Once the filter is picked by hand it stays; until then it follows the default rule.
    @State private var filterChosen = false
    /// The Todos tab's grouping, kept across launches.
    @AppStorage("todos.grouping") private var todoGrouping = TodoGrouping.project
    @State private var settings: SettingsRequest?
    @State private var showingAdd = false
    @State private var showingNewFromConversation = false
    /// `.attach` / `.detach` for each tab's open conversation, so one tab's request can't be
    /// taken or cleared by a frame in another.
    @State private var frameRequests: [Tab: FrameRequest] = [:]

    init() {
        #if DEBUG
        // `-demoProjects` (canned projects, see TodoHubDemo) opens on the Projects tab.
        if ProcessInfo.processInfo.arguments.contains("-demoProjects") {
            _tab = State(initialValue: .projects)
        }
        // Screenshots: `-uiDemoTab todos|conversations|projects|computers`, `-uiDemoSettings
        // [page]` and `-uiDemoOpen <todo id>` (pushes that todo's conversation on the selected tab).
        guard DemoFixtures.isEnabled else { return }
        let tab = DemoFixtures.value(after: "-uiDemoTab").flatMap(Tab.init(rawValue:)) ?? .conversations
        _tab = State(initialValue: tab)
        if ProcessInfo.processInfo.arguments.contains("-uiDemoSettings") {
            // An optional destination: server, computers, access, terminal, notifications.
            let initial: SettingsDestination? = switch DemoFixtures.value(after: "-uiDemoSettings") {
            case "server": .server
            case "computers": .computers
            case "access": .access
            case "terminal": .terminal
            case "notifications": .notifications
            default: nil
            }
            _settings = State(initialValue: SettingsRequest(initial: initial))
        }
        if let todoID = DemoFixtures.value(after: "-uiDemoOpen") {
            switch tab {
            case .todos: _todosPath = State(initialValue: [.todo(todoID)])
            case .conversations: _conversationsPath = State(initialValue: [.todo(todoID)])
            case .projects: _projectsPath = State(initialValue: [.todo(todoID)])
            case .computers: _computersPath = State(initialValue: [.todo(todoID)])
            case .today: _todayPath = State(initialValue: [.todo(todoID)])
            case .automation: break
            }
        }
        #endif
    }

    private var store: TodoHubStore { model.store }

    var body: some View {
        TabView(selection: $tab) {
            if !store.todayAccessDenied {
                NavigationStack(path: $todayPath) {
                    Group {
                        if isConfigured {
                            PhoneTodayRoot(store: store, onOpenTodo: { openTodayConversation($0) }, onOpenConversation: { conversation in
                                openTodayConversation(conversation.todoId, key: conversation.listKey)
                            }, onShow: { todayPath.append(.todayPage($0)) })
                        } else {
                            notConfigured
                        }
                    }
                    .phoneTab("Today", openSettings: openSettings)
                    .navigationDestination(for: Route.self) { destination($0, path: $todayPath, in: .today) }
                }
                .tabItem { Label("Today", systemImage: "sun.max") }
                .badge(store.dueReminderCount)
                .tag(Tab.today)
            }

            NavigationStack(path: $conversationsPath) {
                conversationsRoot
                    .phoneTab("Sessions", openSettings: openSettings)
                    .navigationDestination(for: Route.self) { destination($0, path: $conversationsPath, in: .conversations) }
            }
            .tabItem { Label("Sessions", systemImage: "bubble.left.and.bubble.right") }
            .badge(filterCounts.first ?? 0)
            .tag(Tab.conversations)

            NavigationStack(path: $todosPath) {
                todosRoot
                    .phoneTab("Todos", openSettings: openSettings)
                    .toolbar { addMenu }
                    .navigationDestination(for: Route.self) { destination($0, path: $todosPath, in: .todos) }
            }
            .tabItem { Label("Todos", systemImage: "checklist") }
            .tag(Tab.todos)

            NavigationStack(path: $projectsPath) {
                projectsRoot
                    .phoneTab("Projects", openSettings: openSettings)
                    .navigationDestination(for: Route.self) { destination($0, path: $projectsPath, in: .projects) }
            }
            .tabItem { Label("Projects", systemImage: "folder") }
            .badge(store.pendingMemoryCount)
            .tag(Tab.projects)

            NavigationStack(path: $computersPath) {
                computersRoot
                    .phoneTab("Computers", openSettings: openSettings)
                    .navigationDestination(for: Route.self) { destination($0, path: $computersPath, in: .computers) }
            }
            .tabItem { Label("Computers", systemImage: "desktopcomputer") }
            .tag(Tab.computers)

            NavigationStack {
                Group {
                    if isConfigured {
                        PhoneAutomationRoot(store: store, onOpenTodo: openTodoFromAutomation)
                    } else {
                        notConfigured
                    }
                }
                .phoneTab("Automation", openSettings: openSettings)
            }
            .tabItem { Label("Automation", systemImage: "bolt.horizontal.circle") }
            .badge(store.pendingIdeaCount)
            .tag(Tab.automation)
        }
        .tint(DS.accent)
        .onChange(of: model.appMode, initial: true) { _, mode in
            if mode == .automation {
                tab = .automation
                model.appMode = .sessions
            } else if mode == .today, !store.todayAccessDenied {
                tab = .today
            }
        }
        .onChange(of: store.todayAccessDenied, initial: true) { _, denied in
            if denied, tab == .today { tab = .conversations }
        }
        .onChange(of: model.todayNavigationRequest) { _, _ in
            todayPath = []
            tab = .today
        }
        .environment(\.openAppSettings) { openSettings($0) }
        .sheet(item: $settings) { request in
            SettingsView(initial: request.initial)
        }
        .sheet(isPresented: $showingAdd) {
            AddTodoSheet(store: store)
                .tint(DS.accent)
        }
        .sheet(isPresented: $showingNewFromConversation) {
            NewTodoFromConversationSheet(store: store)
                .tint(DS.accent)
        }
        .todoStoreErrorAlert(store)
        .onAppear {
            applyDefaultFilter()
            reopenSelection()
            syncWorkspaceSelection()
            #if DEBUG
            // `-uiDemoAdd` opens the New Todo sheet.
            if DemoFixtures.isEnabled, ProcessInfo.processInfo.arguments.contains("-uiDemoAdd") {
                showingAdd = true
            }
            if projectsPath.isEmpty, let id = ProjectsDemo.projectPage(store) {
                projectsPath = [.project(id)]
            }
            #endif
        }
        .onChange(of: tab) { _, _ in
            applyDefaultFilter()
            syncWorkspaceSelection()
        }
        .onChange(of: filterCounts) { _, _ in applyDefaultFilter() }
        .onChange(of: openTodoID) { _, _ in syncWorkspaceSelection() }
        // A tapped "needs you" notification (routed by AppModel).
        .onChange(of: model.pendingOpenTodoID, initial: true) { _, todoID in
            guard let todoID else { return }
            model.pendingOpenTodoID = nil
            showConversation(for: todoID, key: store.conversationToOpen(forTodo: todoID))
        }
        .onOpenURL { url in
            guard url.scheme == "aisessionremote", url.host == "conversation",
                  let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                      .queryItems?.first(where: { $0.name == "id" })?.value,
                  !id.isEmpty else { return }
            Task {
                if store.conversations[id] == nil { await store.refresh() }
                guard let conversation = store.conversations[id] else { return }
                showConversation(for: conversation.todoId, key: id)
            }
        }
        // The Home-screen "New Todo" quick action. Open the New Todo sheet.
        .onChange(of: model.quickAddFocusRequested, initial: true) { _, requested in
            guard requested else { return }
            guard isConfigured else {
                // No list, no field: drop it so it can't grab focus later.
                model.quickAddFocusRequested = false
                return
            }
            tab = .todos
            todosPath = []
            model.quickAddFocusRequested = false
            showingAdd = true
        }
        .task { await model.startSync() }
        .modifier(StatusMonitoring(hosts: hosts))
        // One listing for this shell. The first pass (still 0) lists every computer; a later
        // bump lists only computers whose conversations changed after their listing.
        .task(id: model.automaticLivenessID(hostIDs: hosts.map(\.id))) {
            let scope: AppModel.LivenessScope = model.relistRequests == 0 ? .full : .stale
            await model.refreshLiveness(hosts: hosts, scope: scope)
        }
    }

    // MARK: Tabs

    @ViewBuilder
    private var todosRoot: some View {
        if !isConfigured {
            notConfigured
        } else if store.todos.isEmpty && !store.hasLoadedOnce {
            ProgressView()
        } else {
            TodoListView(grouping: $todoGrouping) {
                todosPath.append(.todo($0.id))
            }
        }
    }

    @ViewBuilder
    private var conversationsRoot: some View {
        if !isConfigured {
            notConfigured
        } else {
            ConversationListView(filter: Binding(
                get: { filter },
                set: { filter = $0; filterChosen = true }
            )) { conversationsPath.append(.todo($0.id)) }
        }
    }

    @ViewBuilder
    private var projectsRoot: some View {
        if !isConfigured {
            notConfigured
        } else {
            ProjectsList(store: store, route: Route.project) { projectsPath.append(.project($0)) }
        }
    }

    @ViewBuilder
    private var computersRoot: some View {
        if !isConfigured {
            notConfigured
        } else {
            ComputerListView { computersPath.append(.computer($0.id)) }
        }
    }

    private var notConfigured: some View {
        ServerNotConfiguredView()
    }

    @ToolbarContentBuilder
    private var addMenu: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            // Tap: new todo. Hold: new todo from an existing conversation.
            Menu {
                Button {
                    showingAdd = true
                } label: {
                    Label("New Todo", systemImage: "plus")
                }
                Button {
                    showingNewFromConversation = true
                } label: {
                    Label("New Todo from Conversation…", systemImage: "text.bubble")
                }
            } label: {
                Image(systemName: "plus")
            } primaryAction: {
                showingAdd = true
            }
            .accessibilityLabel("Add Todo")
            .disabled(!isConfigured || store.isOffline)
        }
    }

    // MARK: Navigation

    @ViewBuilder
    private func destination(_ route: Route, path: Binding<[Route]>, in routeTab: Tab) -> some View {
        switch route {
        case let .todo(id):
            if let todo = store.todos.first(where: { $0.id == id }) {
                // A tap is deliberate, so a running conversation attaches without the Mac's
                // browsing delay. A frame left open in another tab isn't frontmost, so the same
                // todo open in two tabs attaches only where it is shown.
                ConversationDetail(todo: todo, request: frameRequest(for: routeTab),
                                   isFrontmost: tab == routeTab, attachImmediately: true) {
                    if path.wrappedValue.last == route { path.wrappedValue.removeLast() }
                }
                .toolbar(.hidden, for: .tabBar)
            } else {
                ContentUnavailableView("Todo Not Found", systemImage: "checklist")
            }
        case let .todayPage(item):
            PhoneTodayPage(item: item, store: store, onOpenTodo: { openTodayConversation($0) },
                           onOpenDay: openUpdateDay)
        case let .computer(id):
            if let computer = store.computers.first(where: { $0.id == id }) {
                ComputerDetailView(computer: computer) { path.wrappedValue.append(.todo($0.id)) }
            } else {
                ContentUnavailableView("Computer Not Found", systemImage: "desktopcomputer")
            }
        case let .project(id):
            ProjectDetailView(projectId: id, store: store) { path.wrappedValue.append(.todo($0.id)) }
        }
    }

    /// A day from Weekly: the project's page on the Projects tab, that day of its Updates open.
    private func openUpdateDay(_ projectId: String, _ day: String) {
        model.updateDayRequest = .init(projectId: projectId, day: day)
        tab = .projects
        projectsPath = [.project(projectId)]
    }

    /// A todo linked from Automation: shown on the Todos tab.
    private func openTodoFromAutomation(_ todoID: String) {
        model.appMode = .sessions
        model.selectedTodoID = todoID
        model.selectedConversationID = store.conversationToOpen(forTodo: todoID)
        tab = .todos
        todosPath = [.todo(todoID)]
    }

    private func openTodayConversation(_ todoID: String, key: String? = nil) {
        model.appMode = .today
        model.selectedTodoID = todoID
        model.todayItem = .today
        model.selectedConversationID = key ?? store.conversationToOpen(forTodo: todoID)
        todayPath.append(.todo(todoID))
    }

    /// Shows the selected conversation on the Conversations tab without starting an agent.
    private func showConversation(for todoID: String, key: String?) {
        model.appMode = .sessions
        model.selectedTodoID = todoID
        model.selectedConversationID = key
        tab = .conversations
        conversationsPath = [.todo(todoID)]
    }

    private func frameRequest(for tab: Tab) -> Binding<FrameRequest?> {
        Binding(get: { frameRequests[tab] }, set: { frameRequests[tab] = $0 })
    }

    private var currentPath: Binding<[Route]> {
        switch tab {
        case .todos: $todosPath
        case .conversations: $conversationsPath
        case .projects: $projectsPath
        case .computers: $computersPath
        case .today: $todayPath
        case .automation: $automationPath
        }
    }

    /// The conversation on screen, if any: the Mac layout selects it after an iPad shell swap.
    private var openTodoID: String? {
        currentPath.wrappedValue.last?.todoID
    }

    private func syncWorkspaceSelection() {
        let showsToday = tab == .today
        if showsToday, !store.todayAccessDenied { model.appMode = .today }
        else if model.appMode == .today { model.appMode = .sessions }
        if let id = openTodoID {
            if model.selectedTodoID != id,
               !store.conversations(forTodo: id).contains(where: { $0.listKey == model.selectedConversationID }) {
                model.selectedConversationID = store.conversationToOpen(forTodo: id)
            }
            model.selectedTodoID = id
        } else {
            model.selectedTodoID = nil
        }
    }

    /// After an iPad shell swap (regular → compact width), the conversation the Mac layout had
    /// selected is pushed again. It never starts one: it attaches only if it already runs.
    private func reopenSelection() {
        guard let id = model.selectedTodoID, store.todos.contains(where: { $0.id == id }) else { return }
        if model.appMode == .today { tab = .today }
        else if tab == .today, todayPath.isEmpty { tab = .conversations }
        let paths = todayPath + todosPath + conversationsPath + projectsPath + computersPath
        guard !paths.contains(where: { $0.todoID == id }) else { return }
        currentPath.wrappedValue.append(.todo(id))
    }

    private func openSettings(_ destination: SettingsDestination?) {
        settings = SettingsRequest(initial: destination)
    }

    private var filterCounts: [Int] {
        let hidden: Set<String> = showScheduled ? [] : Set(store.todos.filter { $0.scheduledJobId != nil }.map(\.id))
        return ConversationListView.Filter.allCases.map { $0.todoCount(model.board, hiddenTodoIDs: hidden) }
    }

    /// Follow the first populated segment until the user picks a filter.
    private func applyDefaultFilter() {
        guard tab == .conversations, !filterChosen else { return }
        filter = .initial(counts: filterCounts)
    }

    private var isConfigured: Bool { model.isConfigured }
}

private extension View {
    /// A tab's root: large title and ⚙ on the leading side.
    func phoneTab(_ title: String, openSettings: @escaping (SettingsDestination?) -> Void) -> some View {
        navigationTitle(title)
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        openSettings(nil)
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("Settings")
                }
            }
    }
}
#endif
