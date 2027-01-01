import AISessionCore
import SwiftData
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// The detail and list resolve the same active destination. A computer page can remain
/// underneath a shell as its Back destination, but must not keep the list selected meanwhile.
enum ShellDestination: Equatable {
    case shell(UUID)
    case computerPage(ComputerPage)
    case conversation(String?)

    static func resolve(sidebar: AppModel.SidebarItem?, page: ComputerPage?, shellID: UUID?,
                        todoID: String?) -> Self {
        if let shellID { return .shell(shellID) }
        if case .computer = sidebar, let page { return .computerPage(page) }
        return .conversation(todoID)
    }

    var listTag: String? {
        switch self {
        case .shell: ComputerPage.shell.tag
        case let .computerPage(page): page.tag
        case let .conversation(id): id
        }
    }

    var todoID: String? {
        if case let .conversation(id) = self { return id }
        return nil
    }

    func popOutAction(_ perform: @escaping (String) -> Void) -> (() -> Void)? {
        guard let todoID else { return nil }
        return { perform(todoID) }
    }

    var showsConversation: Bool {
        if case .conversation = self { return true }
        return false
    }
}

/// The Mac app, and iPad in regular width: sidebar, list column and the selected todo's
/// conversation frame, like the Claude desktop app.
struct MacShell: View {
    /// Settings as a sheet, optionally opened on one destination (iPad, and fixes like the
    /// token banner's Open Settings; the Mac's ⌘, opens the Settings window).
    private struct SettingsRequest: Identifiable {
        let id = UUID()
        let initial: SettingsDestination?
    }

    @Environment(AppModel.self) private var model
    @Query(sort: \HostEntity.displayName) private var hosts: [HostEntity]
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettingsWindow
    #endif
    @State private var query = ""
    @State private var settings: SettingsRequest?
    @State private var showingAdd = false
    @State private var showingNewFromConversation = false
    /// The palette's "Link a conversation to …".
    @State private var linkTarget: Todo?
    /// ⌘K.
    @State private var showingPalette = false
    /// `-uiDemoPalette <query>`: the palette opens with this query.
    @State private var initialPaletteQuery = ""
    /// ⏎, a double-click or Open for the selected todo's frame.
    @State private var frameRequest: FrameRequest?
    @State private var toolbarRequest: ConversationToolbarRequest?
    @State private var projectEditor: ProjectEditorSheet.Mode?
    @State private var selectedComputerPage: (computerID: String, page: ComputerPage)?

    private var computerPage: ComputerPage? {
        get {
            guard case let .computer(id) = model.sidebarSelection,
                  selectedComputerPage?.computerID == id else { return nil }
            return selectedComputerPage?.page
        }
        nonmutating set {
            guard case let .computer(id) = model.sidebarSelection, let newValue else {
                selectedComputerPage = nil
                return
            }
            selectedComputerPage = (id, newValue)
        }
    }
    /// The sidebar row picked for the user at launch, until they pick one or it moves to Needs you.
    @State private var defaultSidebar: AppModel.SidebarItem?
    /// ⌘⌫ on the selected todo: asks before it goes.
    @State private var todoToDelete: Todo?

    private var store: TodoHubStore { model.store }

    /// A todo linked from Automation (a run's or an idea's): back to Sessions, then open it.
    private func openTodoFromAutomation(_ todoID: String) {
        model.appMode = .sessions
        model.pendingOpenTodoID = todoID
    }

    private func showConversation(for todo: Todo, conversation: Conversation? = nil) {
        model.appMode = .sessions
        model.shells.selectedID = nil
        model.sidebarSelection = Self.sidebarTarget(showing: todo, conversation: conversation, from: sidebarItem, board: model.board)
        computerPage = nil
        model.selectedConversationID = conversation?.listKey ?? store.conversationToOpen(forTodo: todo.id)
        model.selectedTodoID = todo.id
        #if os(macOS)
        if model.poppedOut.contains(todo.id) { model.popOut(todo.id, openWindow: openWindow) }
        #endif
    }

    private func openTodayConversation(_ todoID: String, key: String? = nil) {
        guard model.appMode == .today, store.todos.contains(where: { $0.id == todoID }) else { return }
        if model.todayItem != .todaysTodos { model.todayItem = .today }
        if let key {
            model.selectedConversationID = key
        } else if model.todayTodoID != todoID {
            model.selectedConversationID = store.conversationToOpen(forTodo: todoID)
        }
        model.selectedTodoID = todoID
        model.requestTerminalFocus(todoID: todoID)
    }

    /// A day from Weekly: back to Sessions, the project's page, that day of its Updates open.
    private func openUpdateDay(_ projectId: String, _ day: String) {
        model.updateDayRequest = .init(projectId: projectId, day: day)
        model.appMode = .sessions
        model.sidebarSelection = .project(projectId)
        model.selectedProjectID = projectId
    }

    @AppStorage(DockBadge.enabledKey) private var dockBadgeEnabled = true

    var body: some View {
        NavigationSplitView {
            workspaceSidebar
                .navigationSplitViewColumnWidth(min: 200, ideal: 232, max: 320)
        } content: {
            workspaceList
                .navigationSplitViewColumnWidth(min: 300, ideal: 352, max: 520)
        } detail: {
            workspaceDetail
        }
        .tint(DS.accent)
        .environment(\.openAppSettings) { settings = SettingsRequest(initial: $0) }
        .environment(\.listPrimaryAction, start)
        .sheet(item: $settings) { request in
            SettingsView(initial: request.initial)
        }
        .sheet(isPresented: $showingAdd) {
            AddTodoSheet(project: selectedProject, computerID: selectedComputerID, store: store)
                .tint(DS.accent)
        }
        .sheet(isPresented: $showingNewFromConversation) {
            NewTodoFromConversationSheet(store: store)
                .tint(DS.accent)
        }
        .sheet(item: $linkTarget) { todo in
            LinkConversationSheet(todo: todo, store: store)
                .tint(DS.accent)
        }
        .overlay {
            if showingPalette {
                CommandPalette(isPresented: $showingPalette, selectedTodoID: visibleTodoID,
                               shortcutList: Self.shortcutList(for: sidebarItem, board: model.board),
                               initialQuery: initialPaletteQuery, onActivate: activate,
                               onDismiss: returnFocusToTerminal)
            }
        }
        // While it is open, terminals leave keyboard focus in its search field.
        .onChange(of: showingPalette, initial: true) { _, open in model.isPaletteOpen = open }
        .onDisappear { model.isPaletteOpen = false }
        // ⌘K, ⌘1–⌘9 and ⌘N in the Conversation menu act on this window's shell.
        .focusedSceneValue(\.shellCommands, shellCommands)
        .todoDeleteConfirmation($todoToDelete, store: store)
        .todoStoreErrorAlert(store)
        .sheet(item: $projectEditor) { mode in
            ProjectEditorSheet(mode: mode, store: store) { project in
                model.sidebarSelection = .project(project.id)
            }
        }
        .sheet(isPresented: Binding(get: { model.selectedProjectID != nil }, set: {
            if !$0 { model.selectedProjectID = nil }
        })) {
            if let id = model.selectedProjectID {
                NavigationStack {
                    ProjectDetailView(projectId: id, store: store) { todo in
                        model.selectedProjectID = nil
                        open(todo)
                    }
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close") { model.selectedProjectID = nil }
                        }
                    }
                }
                #if os(macOS)
                .frame(minWidth: 640, minHeight: 540)
                #endif
            }
        }
        .onChange(of: store.todayAccessDenied, initial: true) { _, denied in
            if denied, model.appMode == .today { model.appMode = .sessions }
        }
        .onChange(of: model.appMode) { _, mode in
            if mode != .sessions { model.selectedProjectID = nil }
        }
        // Launched before sync filled the board: move to Needs you once something does, unless
        // the user has picked a row since.
        .onChange(of: model.board.needsYou.isEmpty) { _, empty in
            guard let chosen = defaultSidebar, model.sidebarSelection == chosen else {
                defaultSidebar = nil
                return
            }
            guard !empty else { return }
            model.sidebarSelection = .needsYou
            defaultSidebar = nil
        }
        .onChange(of: DockBadge.Input(count: model.board.needsYou.count, enabled: dockBadgeEnabled), initial: true) { _, input in
            DockBadge.apply(input)
        }
        .onChange(of: model.sidebarSelection) { _, item in
            guard model.appMode == .sessions else { return }
            query = ""
            if computerPage == nil { selectedComputerPage = nil }
            model.shells.selectedID = nil
            if case let .project(id) = item,
               let todoID = model.selectedTodoID,
               !store.todos.contains(where: { $0.id == todoID && $0.projectId == id }) {
                model.selectedTodoID = nil
                model.selectedConversationID = nil
            }
        }
        .onChange(of: model.sessionsTodoID) { _, id in
            if id != nil { model.shells.selectedID = nil }
        }
        .onAppear(perform: applyInitialSelection)
        // A tapped "needs you" notification (routed by AppModel): select it only. The
        // selection attaches if it runs and never starts one; a popped-out one comes forward.
        .onChange(of: model.pendingOpenTodoID, initial: true) { _, todoID in
            guard let todoID, let todo = store.todos.first(where: { $0.id == todoID }) else { return }
            model.pendingOpenTodoID = nil
            showConversation(for: todo)
        }
        // The Home-screen "New Todo" quick action (iPad in regular width): the New Todo sheet,
        // or nothing while the todo server isn't set up.
        .onChange(of: model.quickAddFocusRequested, initial: true) { _, requested in
            guard requested else { return }
            model.quickAddFocusRequested = false
            if model.isConfigured { showingAdd = true }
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

    private var workspaceSidebar: some View {
        @Bindable var model = model
        return VStack(spacing: 0) {
            WorkspaceNavigation()
            Divider()
            switch model.appMode {
            case .automation:
                AutomationSidebar()
            case .today:
                TodaySidebar()
            case .sessions:
                SidebarView(selection: $model.sidebarSelection, openSettings: {
                    settings = SettingsRequest(initial: nil)
                }, addProject: addProject)
            }
        }
    }

    @ViewBuilder
    private var workspaceList: some View {
        switch model.appMode {
        case .automation:
            AutomationListColumn(onOpenTodo: openTodoFromAutomation)
        case .today:
            if model.isConfigured {
                TodayListColumn(onOpenTodo: { openTodayConversation($0) }) { conversation in
                    openTodayConversation(conversation.todoId, key: conversation.listKey)
                }
            } else {
                notConfigured
            }
        case .sessions:
            contentColumn
        }
    }

    private var workspaceDetail: some View {
        ZStack {
            // Both workspaces use the same mounted conversation column and terminal pool.
            ShellDetail(frameRequest: $frameRequest, toolbarRequest: $toolbarRequest, computerPage: computerPage)
                .opacity(showsShellDetail ? 1 : 0)
                .allowsHitTesting(showsShellDetail)
                .accessibilityHidden(!showsShellDetail)
            if model.appMode == .automation {
                NavigationStack {
                    AutomationDetailColumn(onOpenTodo: openTodoFromAutomation)
                }
                .background(.background)
            }
            if model.appMode == .today, !model.showsTodayConversation {
                NavigationStack {
                    TodayDetailColumn(onOpenTodo: openTodoFromAutomation, onOpenDay: openUpdateDay)
                }
                .background(.background)
            }
        }
    }

    // MARK: List column

    private var sidebarItem: AppModel.SidebarItem { model.sidebarSelection ?? .review }

    @ViewBuilder
    private var contentColumn: some View {
        let item = sidebarItem
        Group {
            if model.isConfigured {
                list(for: item)
                    // ⌘⏎ / ⌘⌫ while the list has focus, not the search field.
                    .focusedValue(\.selectedTodoCommands, selectedTodoCommands)
            } else {
                notConfigured
            }
        }
        .navigationTitle(ContentHeader.title(for: item, computers: store.computers, projects: store.projects))
        #if os(macOS)
        .navigationSubtitle(ContentHeader.subtitle(for: item, board: model.board, projects: store.projects))
        #endif
        .toolbar {
            if let project = selectedProject {
                ToolbarItem(id: "list.projectDetails", placement: .primaryAction) {
                    Button("Project Details", systemImage: "info.circle") { model.selectedProjectID = project.id }
                }
            }
            if case let .computer(id) = item {
                if store.computers.contains(where: { $0.id == id }) {
                    ToolbarItem(id: "list.computerHealth", placement: .primaryAction) {
                        Button("Health & Updates", systemImage: "stethoscope") {
                            selection.wrappedValue = ComputerPage.health.tag
                        }
                    }
                }
                ToolbarItem(id: "list.addProject", placement: .primaryAction) {
                    Button("Add Project", systemImage: "folder.badge.plus") { addProject(id) }
                        .disabled(!store.canCreateProject(on: id))
                }
            }
            ToolbarItem(id: "list.newTodo", placement: .primaryAction) {
                // Click: new todo. The menu (its arrow on the Mac, a hold on iPad): new todo from
                // an existing conversation.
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
                    Label("New Todo", systemImage: "plus")
                } primaryAction: {
                    showingAdd = true
                }
                .help("New Todo")
                .disabled(!model.isConfigured || store.isOffline)
            }
        }
    }

    @ViewBuilder
    private func list(for item: AppModel.SidebarItem) -> some View {
        switch item {
        case .needsYou, .review, .working:
            ConversationListView(filter: .constant(Self.conversationFilter(for: item) ?? .all), showsFilterPicker: false,
                                 showsShortcuts: Self.showsShortcuts, query: query, selection: selection,
                                 onOpen: { open($0) })
        case .todos:
            todoList()
        case .computers:
            ComputerListView(onOpenHealth: openComputerHealth) { model.sidebarSelection = .computer($0.id) }
        case let .project(id):
            if let project = store.project(id: id) {
                todoList(project)
            } else if !store.hasLoadedOnce {
                ProgressView()
            } else {
                ContentUnavailableView("Project Unavailable", systemImage: "folder")
            }
        case let .computer(id):
            if let computer = store.computers.first(where: { $0.id == id }) {
                ComputerDetailView(computer: computer, query: query, selection: selection, onOpen: { open($0) })
                    .id(id)
            } else {
                ContentUnavailableView("Computer Not Found", systemImage: "desktopcomputer")
            }
        }
    }

    private func todoList(_ project: Project? = nil) -> some View {
        TodoListView(project: project, query: query, selection: selection, onRestart: { todo in
            model.shells.selectedID = nil
            computerPage = nil
            model.selectedConversationID = store.mostUrgent(forTodo: todo.id)?.listKey
            model.selectedTodoID = todo.id
            toolbarRequest = ConversationToolbarRequest(command: .restart, todoID: todo.id)
        }, onOpen: { open($0) })
        .id(project?.id)
    }

    /// ⌘1–⌘9 hints in the conversation lists: a keyboard is a given on the Mac only.
    private static var showsShortcuts: Bool {
        #if os(macOS)
        true
        #else
        false
        #endif
    }

    private var notConfigured: some View {
        ServerNotConfiguredView()
    }

    private var selectedProject: Project? {
        if case let .project(id) = sidebarItem { return store.project(id: id) }
        return nil
    }

    private var selectedComputerID: String? {
        if case let .computer(id) = sidebarItem { return id }
        return nil
    }

    private func addProject(_ computerID: String) {
        projectEditor = .create(nil, computerID: computerID)
    }

    // MARK: Fast paths

    /// For the Conversation menu; none while one of the shell's sheets is up.
    private var shellCommands: ShellCommands? {
        guard model.appMode != .automation, settings == nil, !showingAdd,
              !showingNewFromConversation, linkTarget == nil else { return nil }
        let canAdd = model.isConfigured && !store.isOffline
        let shortcuts = model.appMode == .sessions ? Self.shortcutList(for: sidebarItem, board: model.board) : []
        return ShellCommands(
            goTo: { showingPalette = true },
            conversationTitles: shortcuts.prefix(9).map { c in
                let title = store.todos.first { $0.id == c.todoId }?.title ?? "Conversation"
                return RowText.conversationTitle(todoTitle: title, label: c.label)
            },
            openConversation: { n in
                guard let conversation = model.board.conversation(atShortcut: n, in: shortcuts),
                      let todo = store.todos.first(where: { $0.id == conversation.todoId }) else { return }
                showingPalette = false
                go(to: todo, conversation: conversation)
            },
            newTodo: canAdd ? {
                showingPalette = false
                showingAdd = true
            } : nil,
            popOutConversation: popOutConversation,
            reviewConversation: reviewConversation,
            toggleTerminal: visibleTodoID.map { id in { toolbarRequest = ConversationToolbarRequest(command: .toggleTerminal, todoID: id) } }
        )
    }

    /// The todo the list column has selected, for Mark as Done and Delete Todo…; none offline.
    private var selectedTodoCommands: SelectedTodoCommands? {
        guard model.isConfigured, !store.isOffline, let id = visibleTodoID,
              let todo = store.todos.first(where: { $0.id == id }) else { return nil }
        return SelectedTodoCommands(
            isDone: todo.completed,
            toggleDone: { Task { await store.toggle(todo) } },
            delete: { todoToDelete = todo }
        )
    }

    private var showsShellDetail: Bool { model.appMode == .sessions || model.showsTodayConversation }

    private var destination: ShellDestination {
        if model.appMode != .sessions {
            return .conversation(model.showsTodayConversation ? model.selectedTodoID : nil)
        }
        return ShellDestination.resolve(sidebar: model.sidebarSelection, page: computerPage,
                                 shellID: model.shells.selectedID, todoID: model.selectedTodoID)
    }

    /// The todo whose conversation the detail column shows, also used by scene commands.
    private var visibleTodoID: String? { destination.todoID }

    private var reviewConversation: (() -> Void)? {
        #if os(macOS)
        guard let todoID = visibleTodoID,
              let conversation = store.displayed(forTodo: todoID, selectedKey: model.selectedConversationID) else { return nil }
        return { model.openReview(todoID: todoID, conversation: conversation, openWindow: openWindow) }
        #else
        return nil
        #endif
    }

    private var popOutConversation: (() -> Void)? {
        #if os(macOS)
        return destination.popOutAction { model.popOut($0, openWindow: openWindow) }
        #else
        return nil
        #endif
    }

    private func openComputerHealth(_ computer: Computer) {
        model.appMode = .sessions
        model.sidebarSelection = .computer(computer.id)
        selection.wrappedValue = ComputerPage.health.tag
    }

    /// A palette row: ⏎ opens it here, ⌘⏎ a conversation or todo in its own window.
    private func activate(_ item: PaletteItem, newWindow: Bool) {
        switch item {
        case let .conversation(todo, conversation, _, _):
            #if os(macOS)
            if newWindow {
                model.popOut(todo.id, openWindow: openWindow)
                return
            }
            #endif
            go(to: todo, conversation: conversation)
        case let .todo(todo, _, _):
            #if os(macOS)
            if newWindow {
                model.popOut(todo.id, openWindow: openWindow)
                return
            }
            #endif
            go(to: todo)
        case let .project(project):
            model.appMode = .sessions
            model.sidebarSelection = .project(project.id)
            model.selectedProjectID = project.id
        case .computers:
            model.appMode = .sessions
            model.sidebarSelection = .computers
        case let .computerHealth(computer):
            openComputerHealth(computer)
        case .action(.newTodo):
            showingAdd = true
        case let .action(.linkConversation(todoID, _)):
            linkTarget = store.todos.first { $0.id == todoID }
        case .action(.newTodoFromConversation):
            showingNewFromConversation = true
        case .action(.openSettings):
            #if os(macOS)
            openSettingsWindow()
            #else
            settings = SettingsRequest(initial: nil)
            #endif
        case .action(.toggleTerminal):
            if let id = visibleTodoID { toolbarRequest = ConversationToolbarRequest(command: .toggleTerminal, todoID: id) }
        }
    }

    /// ⌘K and ⌘1–⌘9: show the todo in a list that has it, select it and start (or resume)
    /// `conversation`, or its most urgent one, like ⏎. A popped-out one comes forward instead.
    private func go(to todo: Todo, conversation: Conversation? = nil) {
        model.appMode = .sessions
        model.sidebarSelection = Self.sidebarTarget(showing: todo, conversation: conversation, from: sidebarItem,
                                                    board: model.board)
        open(todo, conversation: conversation)
        // Already attached, nothing reconnects to take focus: type into it straight away.
        model.requestTerminalFocus(todoID: todo.id)
    }

    /// Esc or a click outside the palette: keyboard focus back in the terminal on screen.
    private func returnFocusToTerminal() {
        if let id = Self.terminalToFocus(visibleTodoID: visibleTodoID, poppedOut: model.poppedOut) {
            model.requestTerminalFocus(todoID: id)
        }
    }

    /// The terminal the detail column shows, if any: a popped-out todo shows a placeholder.
    static func terminalToFocus(visibleTodoID: String?, poppedOut: Set<String>) -> String? {
        guard let visibleTodoID, !poppedOut.contains(visibleTodoID) else { return nil }
        return visibleTodoID
    }

    /// The conversation list a sidebar row shows, if it shows one.
    static func conversationFilter(for item: AppModel.SidebarItem) -> ConversationListView.Filter? {
        switch item {
        case .needsYou: .needsYou
        case .review: .review
        case .working: .working
        default: nil
        }
    }

    /// ⌘1–⌘9 number the conversation list on screen. Other lists draw no numbers, so there
    /// the shortcuts are off.
    static func shortcutList(for item: AppModel.SidebarItem, board: ConversationBoard) -> [Conversation] {
        conversationFilter(for: item)?.conversations(board) ?? []
    }

    /// The current list when it has the todo (or `conversation`), else the conversation list for
    /// its status, else the todo’s project or the full todo list.
    static func sidebarTarget(showing todo: Todo, conversation: Conversation? = nil, from current: AppModel.SidebarItem,
                              board: ConversationBoard) -> AppModel.SidebarItem {
        let status = conversation.map(board.status(of:)) ?? board.status(forTodo: todo.id)
        let list: AppModel.SidebarItem? = switch status {
        case .needsYou: .needsYou
        case .idle: .review
        case .working, .paused: .working
        case .ready, .closed, nil: nil
        }
        switch current {
        case let .project(id) where id == todo.projectId: return current
        case .todos: return current
        case _ where current == list: return current
        default: return list ?? todo.projectId.map(AppModel.SidebarItem.project) ?? .todos
        }
    }

    // MARK: Selection

    /// Todo ids, and a computer's pages by `ComputerPage.tag`.
    private var selection: Binding<String?> {
        Binding(get: { destination.listTag }, set: { tag in
            if let page = ComputerPage(tag: tag) {
                model.shells.selectedID = nil
                computerPage = page
                if page != .shell { model.selectedTodoID = nil }
            } else if let conversation = store.conversations.values.first(where: { $0.listKey == tag }) {
                model.shells.selectedID = nil
                computerPage = nil
                model.selectedConversationID = conversation.listKey
                model.selectedTodoID = conversation.todoId
            } else {
                model.shells.selectedID = nil
                computerPage = nil
                model.selectedConversationID = tag.flatMap { store.conversationToOpen(forTodo: $0) }
                model.selectedTodoID = tag
            }
            // A click lands keyboard focus in the terminal; arrowing through the list keeps it
            // in the list. A terminal still connecting focuses itself when it connects.
            if Self.selectionIsClick, model.shells.selectedID == nil, computerPage == nil, let todoID = model.selectedTodoID {
                model.requestTerminalFocus(todoID: todoID)
            }
        })
    }

    /// The list sets its selection while it handles the event that changed it, so the
    /// current event is that click or key.
    private static var selectionIsClick: Bool {
        #if os(macOS)
        switch NSApp.currentEvent?.type {
        case .leftMouseDown?, .leftMouseUp?: return true
        default: return false
        }
        #else
        false
        #endif
    }

    /// "Open" from a row's context menu: select it and start (or resume) `conversation`, or the
    /// todo's most urgent one.
    private func open(_ todo: Todo, conversation: Conversation? = nil) {
        model.shells.selectedID = nil
        computerPage = nil
        model.selectedConversationID = conversation?.listKey ?? store.conversationToOpen(forTodo: todo.id)
        model.selectedTodoID = todo.id
        start(todo.id)
    }

    /// ⏎ or a double-click on a row: start (or resume) its conversation. A page row just shows.
    private func start(_ tag: String) {
        guard ComputerPage(tag: tag) == nil else { return }
        #if os(macOS)
        if model.poppedOut.contains(tag) {
            model.popOut(tag, openWindow: openWindow)
            return
        }
        #endif
        frameRequest = FrameRequest(kind: .start, todoID: tag)
    }

    private func applyInitialSelection() {
        #if DEBUG
        if DemoFixtures.isEnabled {
            // `-uiDemoSidebar needsyou|review|working|todos|project:<id>|computer:<id>` and `-uiDemoOpen <todo id>`.
            // Only on first appearance: an iPad shell swap keeps what was selected.
            if model.sidebarSelection == nil {
                model.sidebarSelection = DemoFixtures.value(after: "-uiDemoSidebar")
                    .flatMap(AppModel.SidebarItem.init(demoArgument:)) ?? .review
            }
            if model.selectedTodoID == nil {
                model.selectedTodoID = DemoFixtures.value(after: "-uiDemoOpen") ?? model.board.open.first?.todoId
            }
            // `-uiDemoMode today|automation`: that mode instead of Sessions.
            if let mode = DemoFixtures.value(after: "-uiDemoMode").flatMap(AppMode.init(rawValue:)) {
                model.appMode = mode
            }
            // `-uiDemoPalette <query>`: the ⌘K palette open with that query ("" for none).
            if let query = DemoFixtures.value(after: "-uiDemoPalette") {
                initialPaletteQuery = query
                showingPalette = true
            }
            #if os(macOS)
            // `-uiDemoPopOut <todo id>`: that conversation in its own window.
            if let id = DemoFixtures.value(after: "-uiDemoPopOut") {
                model.popOut(id, openWindow: openWindow)
                // `-uiDemoMainKey`: the main window back in front, to show its placeholder active.
                if ProcessInfo.processInfo.arguments.contains("-uiDemoMainKey") {
                    let title = store.todos.first { $0.id == id }?.title
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        NSApplication.shared.windows
                            .first { $0.isVisible && $0.canBecomeMain && $0.title != title }?
                            .makeKeyAndOrderFront(nil)
                    }
                }
            }
            // Launched from a script, the window would stay inactive and draw its selection grey.
            NSApplication.shared.activate(ignoringOtherApps: true)
            // `-uiDemoFocusList`: keyboard focus in the list column, to show the focused selection.
            if ProcessInfo.processInfo.arguments.contains("-uiDemoFocusList") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: Self.focusListColumn)
            }
            #endif
            return
        }
        // `-demoProjects` (canned projects, see TodoHubDemo): open on Projects.
        if let demo = store.demo, model.sidebarSelection == nil {
            model.sidebarSelection = (ProjectsDemo.projectPage(store) ?? demo.projects.first?.id).map(AppModel.SidebarItem.project)
            model.selectedProjectID = ProjectsDemo.projectPage(store)
        }
        #endif
        if model.sidebarSelection == nil {
            let item: AppModel.SidebarItem = model.board.needsYou.isEmpty ? .review : .needsYou
            model.sidebarSelection = item
            defaultSidebar = item
        }
    }

    #if DEBUG && os(macOS)
    /// The key window's second table from the left: the list column (the first is the sidebar).
    private static func focusListColumn() {
        guard let window = NSApplication.shared.keyWindow, let root = window.contentView else { return }
        func tables(in view: NSView) -> [NSTableView] {
            (view as? NSTableView).map { [$0] } ?? view.subviews.flatMap(tables)
        }
        let sorted = tables(in: root).sorted {
            $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX
        }
        if sorted.count > 1 { window.makeFirstResponder(sorted[1]) }
    }
    #endif
}

// MARK: - Detail column

/// The detail column. Kept off `MacShell`'s body so clicking a conversation does not rebuild
/// the list. Conversations you have already opened stay mounted underneath Projects and a
/// computer page, so coming back shows the terminal that is still attached.
private struct ShellDetail: View {
    @Binding var frameRequest: FrameRequest?
    @Binding var toolbarRequest: ConversationToolbarRequest?
    let computerPage: ComputerPage?

    @Environment(AppModel.self) private var model
    @Query(sort: \HostEntity.displayName) private var hosts: [HostEntity]

    private var store: TodoHubStore { model.store }

    private var destination: ShellDestination {
        ShellDestination.resolve(sidebar: model.sidebarSelection, page: computerPage,
                                 shellID: model.shells.selectedID, todoID: model.sessionsTodoID)
    }

    var body: some View {
        // The shell row is a row above the column, not an inset: the conversation's switcher
        // was laid out under an inset row and hidden (seen 2026-11-07).
        detailStack
    }

    private var detailStack: some View {
        ZStack {
            ConversationColumn(
                request: $frameRequest, toolbarRequest: $toolbarRequest,
                showsConversation: model.showsTodayConversation || (model.appMode == .sessions && destination.showsConversation)
            )
            sessionPage
                .opacity(model.appMode == .sessions ? 1 : 0)
                .allowsHitTesting(model.appMode == .sessions)
                .accessibilityHidden(model.appMode != .sessions)
        }
    }

    @ViewBuilder
    private var sessionPage: some View {
        switch destination {
        case let .shell(id):
            if let shell = model.shells.shells.first(where: { $0.id == id }) {
                shellDetail(shell)
            }
        case let .computerPage(page):
            if case let .computer(id) = model.sidebarSelection,
               let computer = store.computers.first(where: { $0.id == id }) {
                let host = HostLookup.host(for: computer, in: hosts)
                NavigationStack {
                    page.destination(computer: computer, host: host)
                }
                .id("\(id)|\(page.rawValue)")
            }
        case .conversation(nil):
            ContentUnavailableView {
                Label("Select a conversation", systemImage: "bubble.left.and.bubble.right")
            } description: {
                Text("⌘K to jump · ⌘N new todo")
            }
        case .conversation:
            EmptyView()
        }
    }

    @ViewBuilder
    private func shellDetail(_ shell: WorkspaceShell) -> some View {
        if let host = hosts.first(where: { $0.id == shell.hostID }) {
            NavigationStack {
                PersistentShellTerminal(shell: shell, host: host)
            }
            .id(shell.id)
        } else {
            ContentUnavailableView("Shell Unavailable", systemImage: "terminal",
                                   description: Text("Set up access to \(shell.computerName) in Settings."))
        }
    }

}

/// The conversations whose terminals stay alive. Selecting one that is already mounted shows
/// it immediately. A new running conversation waits `SelectionAttacher.delay` before it is
/// mounted, so arrowing through the list does not attach every row.
private struct ConversationColumn: View {
    @Binding var request: FrameRequest?
    @Binding var toolbarRequest: ConversationToolbarRequest?
    let showsConversation: Bool

    @Environment(AppModel.self) private var model
    @Query(sort: \HostEntity.displayName) private var hosts: [HostEntity]
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif
    @State private var shown: [String] = []
    /// Whether each mounted conversation runs on this Mac, decided once when it is mounted,
    /// so a frame never changes pool (and pushes out another) while it stays.
    @State private var mountedLocally: [String: Bool] = [:]
    /// A running conversation selected, not mounted yet: the settle window.
    @State private var pendingID: String?
    /// Commands from this column's single toolbar to the frontmost frame.
    /// The frontmost frame's terminal, for enabling Reconnect / Copy / Paste.
    @State private var terminalState: ConversationTerminalState?
    /// One Memories inspector for the column. It follows the conversation in front, so a
    /// switch swaps its contents instead of closing it and opening another frame's.
    @State private var sidePanel: ConversationSidePanel?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var frontmostID: String? {
        guard showsConversation else { return nil }
        return model.selectedTodoID
    }

    var body: some View {
        ZStack {
            ForEach(shown, id: \.self) { id in
                if let todo = model.store.todos.first(where: { $0.id == id }) {
                    ConversationDetail(
                        todo: todo, request: $request, toolbarRequest: $toolbarRequest,
                        isFrontmost: frontmostID == id, sharesColumn: true,
                        attachImmediately: true
                    ) {
                        shown.removeAll { $0 == id }
                        model.clearConversationSelection(forTodo: id)
                    }
                    .environment(\.toggleWorkersPanel, { send(.workers, for: id) })
                    .environment(\.toggleBrowserPanel, {
                        guard frontmostID == id else { return }
                        ConversationSidePanel.toggle(.browser, in: $sidePanel, reduceMotion: reduceMotion)
                    })
                    .opacity(frontmostID == id ? 1 : 0)
                    .allowsHitTesting(frontmostID == id)
                    .accessibilityHidden(frontmostID != id)
                    .zIndex(frontmostID == id ? 1 : 0)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            if let pendingID, pendingID == frontmostID, !shown.contains(pendingID) {
                // The same blank the frame shows while a selection settles.
                Color.clear.modifier(OnTerminalBackground())
                    .allowsHitTesting(false)
            }
        }
        .background { windowTitle }
        .onPreferenceChange(ConversationTerminalStateKey.self) { terminalState = $0 }
        .modifier(MemoriesPresenter(
            isPresented: Binding(get: { sidePanel != nil && frontmostID != nil }, set: { if !$0 { sidePanel = nil } }),
            kind: sidePanel ?? .memories,
            todoID: frontmostID ?? "",
            conversation: frontmostID.flatMap {
                model.store.displayed(forTodo: $0, selectedKey: model.selectedConversationID)
            },
            store: model.store,
            browserDestination: terminalState?.todoID == frontmostID ? terminalState?.browserDestination : nil
        ))
        .toolbar {
            if frontmostID != nil { columnToolbar }
        }
        .onChange(of: frontmostID, initial: true) { _, id in syncSelection(id) }
        #if DEBUG
        // Screenshots: `-uiDemoPanel workers|memories` opens the side column.
        .onAppear {
            guard DemoFixtures.isEnabled else { return }
            switch DemoFixtures.value(after: "-uiDemoPanel") {
            case "workers": sidePanel = .workers
            case "memories": sidePanel = .memories
            default: break
            }
            #if os(macOS)
            // `-uiDemoSnapshot <png path>`: the window draws itself into a file after 4 s
            // (no screen-recording permission needed).
            if let path = DemoFixtures.value(after: "-uiDemoSnapshot") {
                // An inspector's backdrop doesn't draw into a snapshot: `-uiDemoPanel workers`
                // shows the panel alone in a plain window and snapshots that.
                var panelWindow: NSWindow?
                if sidePanel == .workers, let id = frontmostID,
                   let conversation = model.store.displayed(forTodo: id, selectedKey: nil) {
                    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 720),
                                          styleMask: [.titled], backing: .buffered, defer: false)
                    window.contentView = NSHostingView(rootView: WorkersPanel(conversation: conversation, store: model.store)
                        .modelContainer(for: HostEntity.self, inMemory: true))
                    window.makeKeyAndOrderFront(nil)
                    panelWindow = window
                }
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(4))
                    guard let view = panelWindow?.contentView
                        ?? NSApp.windows.first(where: { $0.isVisible && $0.isMainWindow })?.contentView
                        ?? NSApp.windows.first(where: \.isVisible)?.contentView,
                        let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
                    view.cacheDisplay(in: view.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                }
            }
            #endif
        }
        #endif
        .onChange(of: model.store.todos.map(\.id)) { _, ids in
            let alive = Set(ids)
            let kept = shown.filter { alive.contains($0) }
            if kept != shown { shown = kept }
            if let pendingID, !alive.contains(pendingID) { self.pendingID = nil }
            if let id = model.todayTodoID, !alive.contains(id) { model.clearConversationSelection(forTodo: id) }
        }
        .task(id: pendingID) {
            guard let pendingID else { return }
            try? await Task.sleep(for: .seconds(SelectionAttacher.delay))
            guard !Task.isCancelled, self.pendingID == pendingID else { return }
            mount(pendingID)
            self.pendingID = nil
        }
    }

    /// The column owns the window title: each mounted frame would otherwise publish its own.
    @ViewBuilder
    private var windowTitle: some View {
        if let id = frontmostID,
           let todo = model.store.todos.first(where: { $0.id == id }) {
            Color.clear
                .frame(width: 0, height: 0)
                .navigationTitle(todo.title)
                #if os(macOS)
                .navigationSubtitle(ConversationFrame.subtitle(
                    todo: todo, store: model.store, includeFolder: true, selectedKey: model.selectedConversationID
                ))
                #endif
                .navigationBarTitleDisplayMode(.inline)
        }
    }

    /// One toolbar for every mounted frame. Each item's identifier is its `ToolbarItem` id,
    /// and those ids do not change with the selection, so AppKit updates the items. A view
    /// `.id()` is not an `NSToolbar` identifier: the old Mac group used those, and a
    /// selection change inserted a second copy of an item already in the bar.
    @ToolbarContentBuilder
    private var columnToolbar: some ToolbarContent {
        if let id = frontmostID,
           let todo = model.store.todos.first(where: { $0.id == id }) {
            let ids = ConversationToolbar.columnItemIDs(todoID: id)
            let state = terminalState?.todoID == id ? terminalState : nil
            let hasConversation = model.store.mostUrgent(forTodo: todo.id) != nil
            #if os(iOS)
            ToolbarItem(id: ids[0], placement: .principal) {
                ConversationToolbarTitle(
                    title: todo.title,
                    subtitle: ConversationFrame.subtitle(
                        todo: todo, store: model.store, includeFolder: false
                    ),
                    style: .centered,
                    onRename: model.store.isOffline ? nil : { send(.rename, for: todo.id) }
                )
            }
            ToolbarItem(id: ids[1], placement: .topBarTrailing) {
                columnActions(
                    todo: todo, hasConversation: hasConversation, state: state,
                    showsCopy: false, showsPopOut: false, copyInMenu: true
                )
            }
            #else
            ToolbarItem(id: ids[0], placement: .primaryAction) {
                ConversationToolbarTitle(
                    title: todo.title,
                    subtitle: ConversationFrame.subtitle(
                        todo: todo, store: model.store, includeFolder: true
                    ),
                    style: .leading,
                    onRename: model.store.isOffline ? nil : { send(.rename, for: todo.id) }
                )
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            ToolbarItem(id: ids[1], placement: .primaryAction) {
                columnActions(
                    todo: todo, hasConversation: hasConversation, state: state,
                    showsCopy: true, showsPopOut: true, copyInMenu: false
                )
            }
            #endif
        }
    }

    private func columnActions(
        todo: Todo,
        hasConversation: Bool,
        state: ConversationTerminalState?,
        showsCopy: Bool,
        showsPopOut: Bool,
        copyInMenu: Bool
    ) -> some View {
        let conversation = model.store.displayed(forTodo: todo.id, selectedKey: model.selectedConversationID)
        return ConversationToolbarActions(
            status: ConversationToolbar.displayStatus(todo: todo, store: model.store, selectedKey: model.selectedConversationID),
            statusDetail: conversation.flatMap { RowText.pauseDetail($0, now: Date()) },
            pullRequest: model.store.displayed(forTodo: todo.id, selectedKey: model.selectedConversationID)?.pullRequest,
            workers: conversation.map { WorkerTally(hub: $0.workers) },
            showsCopy: showsCopy,
            canCopy: hasConversation,
            offersResume: conversation.map { ResumeCommand.string(for: $0) != nil } ?? true,
            showsPopOut: showsPopOut,
            hasConversation: hasConversation,
            canChange: hasConversation && !model.store.isOffline,
            canRename: !model.store.isOffline,
            canChangeServers: hasConversation && !model.store.isOffline
                && ConversationStart.managesMCP(model.store.displayed(forTodo: todo.id, selectedKey: model.selectedConversationID)?.tool ?? ""),
            canRestart: hasConversation,
            isReady: state?.isReady ?? false,
            isConnected: state?.isConnected ?? false,
            copyInMenu: copyInMenu,
            onRename: { send(.rename, for: todo.id) },
            onSteps: TodoStepsButton.applies(to: todo, store: model.store) ? { send(.steps, for: todo.id) } : nil,
            onServers: { send(.servers, for: todo.id) },
            onRestart: { send(.restart, for: todo.id) },
            onCopy: { send(.copyResume, for: todo.id) },
            onPopOut: popOut(todo.id),
            onMemories: { send(.memories, for: todo.id) },
            onWorkers: Self.offersWorkers ? { send(.workers, for: todo.id) } : nil,
            onClose: { send(.close, for: todo.id) },
            onDelete: { send(.delete, for: todo.id) },
            removalActionTitle: model.store.displayed(forTodo: todo.id, selectedKey: model.selectedConversationID)?.removalActionTitle ?? "Delete Conversation",
            onReconnect: { send(.reconnect, for: todo.id) },
            onCopyScreen: { send(.copyScreen, for: todo.id) },
            onPaste: { send(.paste, for: todo.id) },
            showsAddAgent: hasConversation,
            onAddAgent: { send(.addAgent, for: todo.id) },
            isDuplicating: state?.isDuplicating ?? false,
            onReview: reviewAction(todo.id),
            resumeOnReset: ConversationToolbar.resumeToggle(conversation),
            onToggleResume: { send(.toggleResume, for: todo.id) },
            showsResumeNow: conversation?.paused?.offer == true && !model.store.isOffline,
            onResumeNow: { send(.resumeNow, for: todo.id) },
            onTakeover: conversation?.tool == "codex" ? { send(.takeover, for: todo.id) } : nil,
            onEarlierThreads: (conversation.map { ["claude", "codex"].contains($0.tool) && !$0.id.isEmpty } ?? false)
                ? { send(.earlierThreads, for: todo.id) } : nil
        )
    }

    /// The Mac's Workers panel; the iPad's chat has the cards.
    private static var offersWorkers: Bool {
        #if os(macOS)
        true
        #else
        false
        #endif
    }

    private func send(_ command: ConversationToolbarCommand, for todoID: String) {
        switch command {
        case .memories: sidePanel = .memories; return
        case .workers:
            ConversationSidePanel.toggle(.workers, in: $sidePanel, reduceMotion: reduceMotion)
            return
        default: break
        }
        toolbarRequest = ConversationToolbarRequest(command: command, todoID: todoID)
    }

    /// Through the frame, like the other actions: it resolves the conversation (also one
    /// just started that the hub hasn't listed yet).
    private func reviewAction(_ todoID: String) -> (() -> Void)? {
        #if os(macOS)
        return { send(.review, for: todoID) }
        #else
        return nil
        #endif
    }

    private func popOut(_ todoID: String) -> () -> Void {
        #if os(macOS)
        return { model.popOut(todoID, openWindow: openWindow) }
        #else
        return {}
        #endif
    }

    private func syncSelection(_ id: String?) {
        guard let id, model.store.todos.contains(where: { $0.id == id }) else {
            pendingID = nil
            return
        }
        switch model.attachReadiness(forTodo: id) {
        case .running, .awaitingLiveness:
            if shown.contains(id) {
                pendingID = nil
                mount(id)
            } else {
                pendingID = id
            }
        case .closed, .unknown:
            // In front of the warm terminals, not in one of their slots. Arrowing through
            // closed rows must not disconnect a live session.
            pendingID = nil
            mount(id)
        }
    }

    private func mount(_ id: String) {
        // Ids dropped elsewhere (deleted, gone from the hub) are decided afresh if they come back.
        var local = mountedLocally.filter { shown.contains($0.key) }
        if local[id] == nil { local[id] = isLocal(id) }
        shown = WarmConversationMount.select(id, in: shown, protects: protectsTerminal,
                                             isLocal: { local[$0] ?? false })
        let kept = local.filter { shown.contains($0.key) }
        if kept != mountedLocally { mountedLocally = kept }
    }

    /// The conversation runs on this Mac: its terminal is a local PTY, cheap to keep attached.
    private func isLocal(_ id: String) -> Bool {
        #if os(macOS)
        guard let computer = model.store.displayed(forTodo: id, selectedKey: model.conversationKey(forTodo: id))?.computer,
              let host = HostLookup.host(for: computer, in: hosts) else { return false }
        return ThisMac.matches(hostname: host.hostname, username: host.username)
        #else
        return false
        #endif
    }

    /// Running, and a conversation still waiting on its first listing. Closed and unknown
    /// are the one card swapped in front.
    private func protectsTerminal(_ id: String) -> Bool {
        switch model.attachReadiness(forTodo: id) {
        case .running, .awaitingLiveness: return true
        case .closed, .unknown: return false
        }
    }
}

// MARK: - Selecting vs attaching

/// Turns the Mac's selection into attaching its conversation's terminal, never starting one.
///
/// - A selection settles for 150 ms first, so arrowing through the list attaches only where it
///   stops. Like `TerminalResizeDebouncer` it takes an injectable scheduler for tests. The
///   detail column waits that long before mounting a new frame, then selects with `immediate`
///   so the wait is not paid twice.
/// - It attaches only once the conversation's tmux session was listed alive: attaching runs
///   `ai-todo-open`, which would quietly recreate a dead session. If the computer hasn't been
///   listed yet it asks for a liveness refresh of that computer and waits; the answer acts at
///   once, since the selection already settled. If it gets no answer it stays on Start / Resume.
/// - It re-evaluates when the selected conversation's running state changes: starting to run
///   elsewhere attaches (debounced), closing drops to Start / Resume.
/// - A frame kept mounted behind the one on screen does not open a terminal. One that is
///   already attached stays attached, so coming back shows it at once.
@MainActor
@Observable
final class SelectionAttacher {
    typealias Scheduler = (@escaping @MainActor @Sendable () -> Void) -> Void

    nonisolated static let delay: TimeInterval = 0.15

    /// The selected todo's readiness; the detail reads it from `AppModel`, tests fake it.
    @ObservationIgnored var readiness: (String) -> AttachReadiness = { _ in .unknown }
    /// Delivers `.attach` / `.detach` to the frame.
    @ObservationIgnored var perform: (FrameRequest) -> Void = { _ in }

    /// Between a selection (or a change in its running state) and acting on it.
    private(set) var isSettling = false
    /// True after the first `evaluate`, so the frame can avoid a Start card flash before then.
    private(set) var hasEvaluated = false
    /// Bumped when the selection's computer needs a liveness refresh; the detail runs it.
    private(set) var livenessRequests = 0
    /// False while another conversation is the one on screen.
    private(set) var isFrontmost = true

    @ObservationIgnored private let scheduler: Scheduler
    @ObservationIgnored private(set) var selection: String?
    /// The selection's last definite state (`.running` or `.closed`): only a change acts.
    @ObservationIgnored private var lastKnown: AttachReadiness?
    @ObservationIgnored private var askedForLiveness = false
    /// The liveness answer this selection asked for has not arrived yet. Only that answer
    /// acts at once; later changes settle as usual.
    @ObservationIgnored private var awaitingAnswer = false
    /// Popped out into its own window: that window's attacher asks for liveness, not this one.
    @ObservationIgnored var isSuspended = false
    @ObservationIgnored private var generation = 0

    init(scheduler: @escaping Scheduler = { work in
        DispatchQueue.main.asyncAfter(deadline: .now() + SelectionAttacher.delay, execute: work)
    }) {
        self.scheduler = scheduler
    }

    /// - Parameter immediate: the caller already waited out `delay` (the detail column does,
    ///   before it mounts the frame). Evaluate in this turn instead of waiting again.
    func select(_ todoID: String?, immediate: Bool = false) {
        guard todoID != selection else { return }
        selection = todoID
        lastKnown = nil
        askedForLiveness = false
        awaitingAnswer = false
        hasEvaluated = false
        if todoID == nil {
            generation += 1
            isSettling = false
            hasEvaluated = true
        } else if immediate {
            generation += 1
            isSettling = false
            evaluate()
        } else {
            schedule()
        }
    }

    /// The same selection, evaluated afresh (Bring Back from a pop-out window).
    func reselect() {
        lastKnown = nil
        askedForLiveness = false
        awaitingAnswer = false
        if selection != nil { schedule() }
    }

    /// The detail column shows one conversation at a time and keeps the others mounted.
    /// Leaving cancels an attach that has not fired yet and leaves a live terminal up.
    /// Coming back to a live terminal does not attach again.
    func setFrontmost(_ frontmost: Bool) {
        guard frontmost != isFrontmost else { return }
        isFrontmost = frontmost
        if !frontmost {
            generation += 1
            isSettling = false
            return
        }
        guard selection != nil, lastKnown != .running else { return }
        schedule()
    }

    /// The newest liveness refresh ended without an answer and none is running
    /// (`AppModel.livenessAbandoned`): a selection still waiting asks again, or it would stay
    /// on "Connecting to …" for good.
    func livenessAbandoned() {
        guard let todoID = selection, readiness(todoID) == .awaitingLiveness else { return }
        askedForLiveness = false
        if !isSettling { evaluate() }
    }

    /// The board or liveness changed for the selection.
    func inputsChanged() {
        guard let todoID = selection, !isSettling else { return }
        if !isFrontmost {
            // A terminal left open in the background still has to drop when its session ends.
            if readiness(todoID) == .closed, lastKnown == .running {
                perform(FrameRequest(kind: .detach, todoID: todoID))
                lastKnown = .closed
            }
            return
        }
        // The answer to this selection's own liveness request: it settled before asking.
        if awaitingAnswer, readiness(todoID) != .awaitingLiveness {
            awaitingAnswer = false
            evaluate()
            return
        }
        schedule()
    }

    private func schedule() {
        generation += 1
        let thisGeneration = generation
        isSettling = true
        scheduler { @MainActor [weak self] in
            guard let self, self.generation == thisGeneration else { return }
            self.isSettling = false
            self.evaluate()
        }
    }

    private func evaluate() {
        hasEvaluated = true
        guard let todoID = selection else { return }
        switch readiness(todoID) {
        case .running:
            // A hidden frame must not open a second client.
            guard isFrontmost else { return }
            if lastKnown != .running { perform(FrameRequest(kind: .attach, todoID: todoID)) }
            lastKnown = .running
        case .closed:
            if lastKnown == .running { perform(FrameRequest(kind: .detach, todoID: todoID)) }
            lastKnown = .closed
        case .awaitingLiveness:
            guard isFrontmost else { return }
            if !askedForLiveness, !isSuspended {
                askedForLiveness = true
                awaitingAnswer = true
                livenessRequests += 1
            }
        case .unknown:
            // Neither attach (it could recreate a dead session) nor drop a live terminal.
            break
        }
    }
}

/// Which conversation frames stay mounted in the detail column. The most recently selected
/// running conversations stay, oldest first, so coming back to one shows the terminal that
/// is already attached. A closed conversation is one extra card in front of those; it does
/// not take a slot, and the next closed conversation replaces it.
enum WarmConversationMount {
    /// Three live terminals over SSH: the one on screen and the two you just left. Older ones
    /// disconnect.
    static let capacity = 3
    /// Terminals on this Mac are a local PTY each, with no network to hold, so more stay.
    /// They count apart from `capacity`.
    static let localCapacity = 6

    /// Mounts `id`. `protects` is true for a conversation whose terminal must stay (running,
    /// or still waiting on a listing). A closed or unknown id is shown in addition and
    /// replaces the previous one. The default treats every id as a live terminal over SSH.
    static func select(
        _ id: String,
        in ids: [String],
        protects: (String) -> Bool = { _ in true },
        isLocal: (String) -> Bool = { _ in false }
    ) -> [String] {
        var warm = ids.filter(protects)
        guard protects(id) else { return warm + [id] }
        warm.removeAll { $0 == id }
        warm.append(id)
        // Newest first, so the oldest of each kind is the one that goes.
        var remote = 0
        var local = 0
        let kept = warm.reversed().filter { id in
            if isLocal(id) {
                local += 1
                return local <= localCapacity
            }
            remote += 1
            return remote <= capacity
        }
        return kept.reversed()
    }
}

/// A todo's frame attached by its own `SelectionAttacher`: the shell's detail column (the
/// selection changes underneath it), each pop-out window (one todo), and the phone shell's
/// frame re-opened after an iPad shell swap.
struct ConversationDetail: View {
    let todo: Todo
    @Binding var request: FrameRequest?
    /// The column toolbar. Pop-out windows pass `.constant(nil)` and keep the frame's toolbar.
    var toolbarRequest: Binding<ConversationToolbarRequest?> = .constant(nil)
    /// The pop-out window itself, rather than the main window's detail.
    var isWindow = false
    /// False while this frame is kept mounted behind the conversation on screen.
    var isFrontmost = true
    /// Several frames share the detail column. See `ConversationFrame.sharesColumn`.
    var sharesColumn = false
    /// The column already waited `SelectionAttacher.delay` before mounting this frame.
    var attachImmediately = false
    let onDeleted: () -> Void

    @Environment(AppModel.self) private var model
    @Query(sort: \HostEntity.displayName) private var hosts: [HostEntity]
    @State private var attacher = SelectionAttacher()
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    #endif

    var body: some View {
        let readiness = model.attachReadiness(forTodo: todo.id)
        let poppedOut = !isWindow && model.poppedOut.contains(todo.id)
        TodoConversationScreen(
            todo: todo, store: model.store, request: $request,
            placeholder: placeholder(readiness: readiness, poppedOut: poppedOut),
            isSuspended: poppedOut, isFrontmost: isFrontmost, sharesColumn: sharesColumn,
            toolbarRequest: toolbarRequest, onPopOut: popOutAction, onDeleted: onDeleted
        )
        .id(todo.id)
        .safeAreaInset(edge: .top, spacing: 0) {
            if isFrontmost, !poppedOut {
                ConversationFocusStrip(todo: todo, store: model.store,
                                       showsTodayButton: !model.showsTodayConversation || isWindow,
                                       onToday: model.openToday)
            }
        }
        .onChange(of: todo.id, initial: true) { _, id in
            // A request left for another todo must not fire when that one is selected again.
            // Clear it before select: an immediate attach writes a new request.
            if isFrontmost, request?.todoID != id { request = nil }
            attacher.readiness = { [model] in model.attachReadiness(forTodo: $0) }
            let request = $request
            attacher.perform = { request.wrappedValue = $0 }
            // Before select: an immediate attach must see whether this frame is on screen.
            attacher.setFrontmost(isFrontmost)
            attacher.select(id, immediate: attachImmediately)
        }
        .onChange(of: isFrontmost) { _, front in attacher.setFrontmost(front) }
        .onChange(of: readiness) { _, _ in attacher.inputsChanged() }
        .onChange(of: poppedOut, initial: true) { wasPoppedOut, poppedOut in
            attacher.isSuspended = poppedOut
            if wasPoppedOut, !poppedOut { attacher.reselect() }
        }
        .task(id: attacher.livenessRequests) {
            guard attacher.livenessRequests > 0 else { return }
            await model.refreshLiveness(forTodo: todo.id, hosts: hosts)
        }
        .onChange(of: model.livenessAbandoned) { _, _ in attacher.livenessAbandoned() }
    }

    private func placeholder(readiness: AttachReadiness, poppedOut: Bool) -> FramePlaceholder? {
        #if os(macOS)
        if poppedOut {
            return .poppedOut(showWindow: { model.popOut(todo.id, openWindow: openWindow) }, bringBack: bringBack)
        }
        #endif
        // The first body runs before select. A running conversation would otherwise flash Start.
        if !attacher.hasEvaluated {
            switch readiness {
            case .running, .awaitingLiveness: return .settling
            case .closed, .unknown: break
            }
        }
        switch readiness {
        case .running:
            return attacher.isSettling ? .settling : nil
        case .awaitingLiveness:
            let computer = model.store.mostUrgent(forTodo: todo.id)?.computer.name ?? "the computer"
            return attacher.isSettling ? .settling : .checking(computer: computer)
        case .closed, .unknown:
            return nil
        }
    }

    #if os(macOS)
    private var popOutAction: (() -> Void)? {
        isWindow ? nil : { model.popOut(todo.id, openWindow: openWindow) }
    }

    /// Closes the pop-out window; this frame then attaches again under the same rules.
    private func bringBack() {
        dismissWindow(id: ConversationWindow.id, value: todo.id)
        model.closeConversationWindow(forTodo: todo.id)
    }
    #else
    private var popOutAction: (() -> Void)? { nil }
    #endif
}

#if os(macOS)
/// ⧉ / ⇧⌘O: one todo's conversation in its own window, keyed by todo id. The main window's
/// detail shows a placeholder meanwhile, so two clients don't fight over the terminal size.
struct ConversationWindow: View {
    static let id = "conversation"

    let todoID: String?

    @Environment(AppModel.self) private var model
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var request: FrameRequest?

    /// Before the first refresh the todo may just not be loaded yet.
    private var isFirstSync: Bool {
        model.isConfigured && !model.store.hasLoadedOnce
    }

    var body: some View {
        Group {
            if let todoID, let todo = model.store.todos.first(where: { $0.id == todoID }) {
                ConversationDetail(todo: todo, request: $request, isWindow: true) { dismissWindow() }
            } else if todoID != nil, isFirstSync {
                FrameLoadingView(title: "Loading conversation…")
            } else {
                ContentUnavailableView("Conversation Not Found", systemImage: "bubble.left.and.bubble.right")
            }
        }
        .environment(\.frameOwnsWindow, true)
        .tint(DS.accent)
        // Also when the window comes back through state restoration.
        .onAppear { if let todoID { model.poppedOut.insert(todoID) } }
        .onDisappear { if let todoID { model.closeConversationWindow(forTodo: todoID) } }
        // Restored without the main window, nothing else would sync the todos.
        .task { await model.startSync() }
    }
}

extension AppModel {
    /// Opens the todo's own window, or brings it forward.
    func popOut(_ todoID: String, openWindow: OpenWindowAction) {
        poppedOut.insert(todoID)
        openWindow(id: ConversationWindow.id, value: todoID)
    }
}
#endif

#if DEBUG
extension AppModel.SidebarItem {
    /// `-uiDemoSidebar` values: needsyou, review, working, todos, project:<id>, or computer:<id>.
    init?(demoArgument: String) {
        switch demoArgument {
        case "needsyou": self = .needsYou
        case "review": self = .review
        case "working", "running": self = .working
        case "todos": self = .todos
        default:
            if demoArgument.hasPrefix("project:") {
                self = .project(String(demoArgument.dropFirst("project:".count)))
            } else if demoArgument.hasPrefix("computer:") {
                self = .computer(String(demoArgument.dropFirst("computer:".count)))
            } else {
                return nil
            }
        }
    }
}
#endif
