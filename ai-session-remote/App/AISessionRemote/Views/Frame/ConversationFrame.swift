import AISessionCore
import SwiftData
import SwiftUI

/// Shown in the frame's terminal area in place of the loader's state.
enum FramePlaceholder {
    /// The selection is settling before it attaches: just the terminal background, so arrowing
    /// through running conversations doesn't flash Start / Resume.
    case settling
    /// Waiting for the computer's tmux sessions to be listed before attaching.
    case checking(computer: String)
    /// The conversation is attached in its own window (Mac).
    case poppedOut(showWindow: () -> Void, bringBack: () -> Void)
}

extension EnvironmentValues {
    /// The frame fills its own window (the Mac pop-out), so the window's native title and
    /// subtitle name the todo and the frame doesn't repeat them in its toolbar.
    @Entry var frameOwnsWindow = false
    @Entry var toggleWorkersPanel: (() -> Void)? = nil
    @Entry var toggleBrowserPanel: (() -> Void)? = nil
}

/// A todo's conversation: a native header (title, computer · folder, live
/// status pill, actions) around the terminal area. The tool is a band on the terminal.
/// The header renders from local data at once; the terminal area moves through the loader's
/// phases on the terminal's own background.
struct ConversationFrame: View {
    let todo: Todo
    let loader: ConversationLoader
    let store: TodoHubStore
    let onDeleted: () -> Void
    /// `.settling` and `.checking` apply only while the loader is idle; `.poppedOut` always.
    private let placeholder: FramePlaceholder?
    /// ⧉ Open in New Window (Mac); nil hides it, as in the pop-out window itself.
    private let onPopOut: (() -> Void)?
    /// The detail column keeps other conversations mounted. Only the one on screen names
    /// itself in the window and takes the keyboard.
    private let isFrontmost: Bool
    /// See `TerminalSurface.isOnScreen`: a side-by-side pane.
    private let isOnScreen: Bool?
    /// A side-by-side pane: this frame acts on that conversation, not the todo's selected one.
    private let pinnedConversationKey: String?
    /// Several frames share the detail column, so the column owns the window title and the
    /// toolbar. A phone screen and a pop-out window are the only frame in their navigation.
    private let sharesColumn: Bool
    private let makeTransport: (HostConnectionConfig, TerminalMode) -> any TerminalTransport
    @Binding private var toolbarRequest: ConversationToolbarRequest?

    @Query(sort: \HostEntity.displayName) private var hosts: [HostEntity]
    @Environment(\.frameOwnsWindow) private var ownsWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.toggleWorkersPanel) private var toggleWorkersPanel
    @Environment(\.toggleBrowserPanel) private var toggleBrowserPanel
    /// Absent in previews.
    @Environment(AppModel.self) private var appModel: AppModel?
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif
    @State private var terminal = TerminalHandle()
    #if os(macOS)
    @State private var shellVisible = false
    @State private var shellOpened = false
    #endif
    @State private var clipboardSessionID: String?
    /// The transcript the clipboard code came from, so a status change reads only what is new.
    @State private var clipboardMessages: [ConversationMessage] = []
    /// This todo's usage (own + sub-agents), shown at the right of the limits strip.
    @State private var todoUsage: UsageSummary?
    @State private var copied = TransientValue<Bool>(for: .toast)
    @State private var showingDeleteConfirmation = false
    @State private var renameTarget: Todo?
    @State private var stepsTarget: Todo?
    @State private var showingCloseConfirmation = false
    @State private var handoffFollowUp: GuardedHandoffStatus?
    @State private var handoffFollowUpSourceID: String?
    @State private var handoffRetryRun: JobRun?
    @State private var isRetryingHandoff = false
    @State private var handoffRetryError: String?
    @State private var guardedHandoffSource: Conversation?
    @State private var guardedHandoffMessage = ""
    @State private var guardedHandoffError: String?
    @State private var submittingGuardedHandoff = false
    @State private var failure: ActionFailure?
    @State private var sheet: FrameSheet?
    @State private var sidePanel: ConversationSidePanel?
    /// Arms the key bar's Approve on a fresh `waiting`; typing disarms it.
    @State private var approveGate = ApproveGate()
    /// Opened while waiting: keyboard focus goes to the terminal once it connects.
    @State private var waitingFocus = WaitingFocus()
    /// The tool step. Empty until the frame appears, then the device's last tool, or Claude.
    @AppStorage(ConversationStart.storageKey) private var lastStartedTool = ""
    @State private var toolChoice = ""
    @State private var isStarting = false
    @State private var toolError: String?
    /// Several agents on Start (empty: one, today's tool picker), their first message, and
    /// the commit they all start from.
    @State private var agentRows: [ResearchAgentRow] = []
    @State private var startModel = ""
    @State private var startEffort = ""
    @State private var firstMessageText = ""
    @State private var startBase: StartBase?
    /// The start state's own pick of servers; until there is one, the defaults show.
    @State private var serverChoice: [String]?
    @State private var hasServerChoice = false
    /// "Servers…": the conversation whose checklist is open, then the one waiting on a restart.
    @State private var serversTarget: Conversation?
    /// "Restart…": the conversation whose restart sheet is open.
    @State private var restartSheetTarget: Conversation?
    /// A restart the computer refused while the tool works or waits: asked before forcing it.
    @State private var restartRequest: RestartRequest?
    @State private var takeoverTarget: Conversation?
    @State private var isTakingOver = false
    /// How the conversation just created should attach, and the text to type once it connects.
    @State private var duplicateLaunch: DuplicateLaunch?
    /// The conversation an Add Agent sheet is open for.
    @State private var addAgentSource: Conversation?
    @State private var isDuplicating = false
    /// Typing a duplicate's hand-off once the new tool takes pastes. Cancelled when the frame goes.
    @State private var handoffTask: Task<Void, Never>?
    #if os(iOS)
    @AppStorage("conversation.phoneChat") private var showsChat = true
    #endif

    init(
        todo: Todo,
        loader: ConversationLoader,
        store: TodoHubStore,
        placeholder: FramePlaceholder? = nil,
        onPopOut: (() -> Void)? = nil,
        isFrontmost: Bool = true,
        sharesColumn: Bool = false,
        toolbarRequest: Binding<ConversationToolbarRequest?> = .constant(nil),
        pinnedConversationKey: String? = nil,
        isOnScreen: Bool? = nil,
        onDeleted: @escaping () -> Void,
        makeTransport: @escaping (HostConnectionConfig, TerminalMode) -> any TerminalTransport = {
            SSHTerminalSession(config: $0, mode: $1)
        }
    ) {
        self.todo = todo
        self.loader = loader
        self.store = store
        self.placeholder = placeholder
        self.onPopOut = onPopOut
        self.isFrontmost = isFrontmost
        self.sharesColumn = sharesColumn
        self._toolbarRequest = toolbarRequest
        self.pinnedConversationKey = pinnedConversationKey
        self.isOnScreen = isOnScreen
        self.onDeleted = onDeleted
        self.makeTransport = makeTransport
    }

    var body: some View {
        // `sharesColumn` is fixed for the life of the frame. The branch stays put, so the
        // terminal inside is not rebuilt when another conversation is selected.
        // Shared frames publish no toolbar: the column owns the one window toolbar.
        if ConversationToolbar.framePublishesToolbar(sharesColumn: sharesColumn) {
            frame
                .navigationTitle(todo.title)
                #if os(macOS)
                .navigationSubtitle(meta(includeFolder: true))
                #endif
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { frameToolbar }
        } else {
            frame
                .preference(key: ConversationTerminalStateKey.self, value: terminalState)
                .onChange(of: toolbarRequest, initial: true) { _, request in
                    guard let command = ConversationToolbar.commandToRun(
                        pending: request, todoID: todo.id, isFrontmost: isFrontmost
                    ) else { return }
                    toolbarRequest = nil
                    performToolbar(command)
                }
        }
    }

    private var terminalState: ConversationTerminalState? {
        guard isFrontmost else { return nil }
        return ConversationTerminalState(
            todoID: todo.id,
            isReady: readyConversation != nil,
            isConnected: isConnected,
            isDuplicating: isDuplicating,
            browserDestination: readyConversation.map(TerminalBrowserDestination.init)
        )
    }

    private var frame: some View {
        serversPresentation(frameContent)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let handoffFollowUp, handoffFollowUpSourceID == conversation?.id {
                    handoffFollowUpBar(handoffFollowUp)
                }
            }
            .task(id: "\(handoffStatusSourceID ?? "")|\(conversation?.status == .closed)") {
                await observeHandoffStatus(handoffStatusSourceID)
            }
            .confirmationDialog("Retry guarded handoff?", isPresented: Binding(
                get: { handoffRetryRun != nil },
                set: { if !$0 { handoffRetryRun = nil } }
            ), presenting: handoffRetryRun) { run in
                Button("Retry Handoff") { retryHandoffFromConversation(run) }
            } message: { _ in
                Text("Close the previous follow-up from its conversation before retrying. This queues the same approved instructions.")
            }
            .sheet(isPresented: Binding(
                get: { guardedHandoffSource != nil },
                set: { if !$0 && !submittingGuardedHandoff { guardedHandoffSource = nil } }
            )) {
                guardedHandoffSheet
            }
    }

    @ViewBuilder
    private var frameTerminalContent: some View {
        #if os(macOS)
        if case let .ready(open) = loader.phase {
            NativeCollapsibleSplit(isVisible: shellVisible, onVisibilityChange: { visible in
                if visible { shellOpened = true }
                shellVisible = visible
            }, top: terminalArea, bottom: todoShell(open))
        } else {
            terminalArea
        }
        #else
        terminalArea
        #endif
    }

    private var decoratedTerminal: some View {
        frameTerminalContent
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                if let tool = chromeTool {
                    ToolBand(tool: tool, onWorkers: toolBandWorkersAction, onBrowser: browserAction)
                }
                limitsBar
                if let conversation, let message = guardedHandoffDraft {
                    Button("Approve & Hand Off") {
                        guardedHandoffMessage = message
                        guardedHandoffError = nil
                        guardedHandoffSource = conversation
                    }
                    .buttonStyle(.bordered)
                    .padding(6)
                }
            }
        }
        .overlay(alignment: .leading) {
            if let tool = chromeTool {
                Rectangle()
                    .fill(AppTheme.color(for: AITool(rawValue: tool)))
                    .opacity(DS.toolEdge.opacity)
                    .frame(width: DS.toolEdge.width)
                    .modifier(TerminalColorScheme())
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    private var browserAction: (() -> Void)? {
        #if os(macOS)
        guard readyConversation != nil else { return nil }
        if let toggleBrowserPanel { return isFrontmost ? toggleBrowserPanel : nil }
        return { ConversationSidePanel.toggle(.browser, in: $sidePanel, reduceMotion: reduceMotion) }
        #else
        return nil
        #endif
    }

    private var terminalWithEvents: some View {
        decoratedTerminal
        .onChange(of: liveStatus, initial: true) { _, status in
            if let status { approveGate.statusChanged(to: status) }
        }
        // Switching to a conversation that waits on you lands focus in its terminal; on the
        // Mac that takes it from the list. Other conversations keep the terminal's own
        // focus-after-connect.
        .onChange(of: readyTerminalID, initial: true) { _, id in
            waitingFocus.readyChanged(isReady: id != nil, status: liveStatus)
        }
        .onDisappear { handoffTask?.cancel() }
        #if os(iOS)
        .onChange(of: showsChat) { _, chat in
            if !chat, isFrontmost, terminal.isConnected { reviewOpenedConversation() }
        }
        #endif
        .onChange(of: terminal.connectionState) { _, state in
            if state == .connected { deliverDuplicateText() }
            #if os(iOS)
            if state == .connected, isFrontmost { reviewOpenedConversation() }
            #endif
            guard state == .connected, waitingFocus.connected() else { return }
            focusTerminalWhenWaiting()
        }
        .onChange(of: isFrontmost) { _, front in
            #if os(iOS)
            if front, terminal.isConnected { reviewOpenedConversation() }
            #endif
            // Coming back to a terminal that is already connected: focus it when it is waiting.
            // One that is still connecting focuses itself when it connects.
            guard front, terminal.connectionState == .connected else { return }
            waitingFocus.readyChanged(isReady: true, status: liveStatus)
            guard waitingFocus.connected() else { return }
            focusTerminalWhenWaiting()
        }
        .onChange(of: appModel?.terminalFocusRequest) { _, request in focusRequested(request) }
        .overlay(alignment: .top) {
            if isFrontmost && isDuplicating {
                DuplicatingToast().transition(.opacity)
            } else if isFrontmost && copied.value == true {
                CopiedToast().transition(.opacity)
            }
        }
        .todoRename($renameTarget, store: store, hosts: hosts)
        .todoSteps($stepsTarget, store: store)
    }

    private var terminalWithDialogs: some View {
        terminalWithEvents
        .confirmationDialog(
            conversation?.removalConfirmationTitle ?? "Delete this conversation?",
            isPresented: Binding(
                get: { isFrontmost && showingDeleteConfirmation },
                set: { if !$0 { showingDeleteConfirmation = false } }
            ),
            titleVisibility: .visible
        ) {
            Button(conversation?.removalActionTitle ?? "Delete Conversation", role: .destructive) { deleteConversation() }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let conversation {
                Text(conversation.deleteConfirmationMessage)
            }
        }
        .confirmationDialog(
            ConversationRowActions.closeWhileWorkingTitle(tool: conversation?.tool ?? "claude"),
            isPresented: Binding(
                get: { isFrontmost && showingCloseConfirmation },
                set: { if !$0 { showingCloseConfirmation = false } }
            ),
            titleVisibility: .visible
        ) {
            Button("Close Conversation", role: .destructive) { closeConversationNow() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(ConversationRowActions.closeWhileWorkingMessage)
        }
        .alert(
            failure?.title ?? "",
            isPresented: Binding(get: { isFrontmost && failure != nil }, set: { if !$0 { failure = nil } }),
            presenting: failure
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { failure in
            Text(failure.message)
        }
    }

    private var frameContent: some View {
        terminalWithDialogs
        .sheet(
            item: Binding(get: { isFrontmost ? sheet : nil }, set: { sheet = $0 }),
            onDismiss: retryAfterSettings
        ) { sheet in
            sheetContent(sheet)
        }
        .sheet(item: Binding(
            get: { isFrontmost ? addAgentSource.map(AddAgentSource.init) : nil },
            set: { if $0 == nil { addAgentSource = nil } }
        )) { item in
            AddAgentSheet(
                computer: item.source.computer,
                proposedName: DuplicateIn.proposedName(
                    existingLabels: store.conversations(forTodo: todo.id).compactMap(\.label)
                ),
                ownWorktree: ownWorktree(for: item.source),
                loadSummary: summaryLoader(for: item.source),
                onStart: { choice in startAddAgent(choice, source: item.source) },
                onCancel: { addAgentSource = nil }
            )
        }
        .modifier(MemoriesPresenter(
            isPresented: Binding(get: { presentsSidePanel }, set: { if !$0 { sidePanel = nil } }),
            kind: sidePanel ?? .memories,
            todoID: todo.id, conversation: conversation, store: store,
            browserDestination: readyConversation.map(TerminalBrowserDestination.init)
        ))
        // The conversation on screen is never alerted about, on any device.
        // Only the frame showing the terminal: a popped-out placeholder is not on screen,
        // and neither is a conversation kept attached behind the one on screen.
        .reportsVisibleConversation(todo.id, isActive: isFrontmost && !isPoppedOut)
    }

    private var presentsSidePanel: Bool {
        // A pop-out grid has no column inspector, so each visible grid pane can host its browser.
        if sidePanel == .browser {
            return toggleBrowserPanel == nil && (isOnScreen ?? isFrontmost)
        }
        return !sharesColumn && isFrontmost && sidePanel != nil
    }

    /// Servers… and Restart…: their sheets, and the question when the tool is working or waiting.
    private func serversPresentation(_ content: some View) -> some View {
        content
        .confirmationDialog("Take Over Conversation?", isPresented: Binding(
            get: { isFrontmost && takeoverTarget != nil },
            set: { if !$0 { takeoverTarget = nil } }
        ), titleVisibility: .visible, presenting: takeoverTarget) { target in
            Button("Take Over", role: .destructive) { takeOver(target) }
            Button("Cancel", role: .cancel) {}
        } message: { target in
            Text("Stops the other Codex process holding this conversation on \(target.computer.name), then reconnects here. This can interrupt work in other conversations sharing that process. Saved conversation history is kept; unsent text may be lost.")
        }
        .confirmationDialog(
            "Restart \(RowText.toolName(restartRequest?.conversation.tool ?? "claude")) Anyway?",
            isPresented: Binding(
                get: { isFrontmost && restartRequest != nil },
                set: { if !$0 { restartRequest = nil } }
            ),
            titleVisibility: .visible,
            presenting: restartRequest
        ) { request in
            Button("Restart", role: .destructive) {
                restart(request.conversation, chrome: request.chrome, search: request.search, model: request.model, effort: request.effort, force: true)
            }
            Button("Cancel", role: .cancel) {}
        } message: { request in
            Text("\(request.message) Restarting stops it where it is; it resumes in the same conversation.")
        }
        .sheet(isPresented: Binding(
            get: { isFrontmost && serversTarget != nil },
            set: { if !$0 { serversTarget = nil } }
        )) {
            if let conversation = serversTarget {
                MCPServersSheet(
                    computer: conversation.computer, store: store, hosts: hosts,
                    selection: conversation.mcpServers,
                    allowsUnmanaged: conversation.mcpServers == nil || defaultServers(for: conversation.computer) == nil,
                    confirmTitle: "Save",
                    onConfirm: { names in
                        serversTarget = nil
                        saveServers(names, for: conversation)
                    },
                    onCancel: { serversTarget = nil }
                )
            }
        }
        .sheet(isPresented: Binding(
            get: { isFrontmost && restartSheetTarget != nil },
            set: { if !$0 { restartSheetTarget = nil } }
        )) {
            if let conversation = restartSheetTarget {
                RestartSheet(
                    conversation: conversation, store: store, hosts: hosts,
                    onConfirm: { servers, chrome, search, model, effort in
                        restartSheetTarget = nil
                        restartWithChanges(conversation, servers: servers, chrome: chrome, search: search, model: model, effort: effort)
                    },
                    onCancel: { restartSheetTarget = nil }
                )
            }
        }
    }

    // MARK: Terminal area

    @ViewBuilder
    private var terminalArea: some View {
        if let placeholder = activePlaceholder {
            placeholderState(placeholder)
        } else {
            phaseArea
        }
    }

    private var isPoppedOut: Bool {
        if case .poppedOut = placeholder { return true }
        return false
    }

    private var activePlaceholder: FramePlaceholder? {
        switch placeholder {
        case .poppedOut: placeholder
        case .settling, .checking: loader.phase == .idle ? placeholder : nil
        case nil: nil
        }
    }

    @ViewBuilder
    private func placeholderState(_ placeholder: FramePlaceholder) -> some View {
        switch placeholder {
        case .settling:
            onTerminalBackground(Color.clear)
        case let .checking(computer):
            onTerminalBackground(FrameStateBlock(showsProgress: true, title: "Connecting to \(computer)…"))
        case let .poppedOut(showWindow, bringBack):
            onTerminalBackground(FrameStateBlock(
                systemImage: Self.popOutSymbol,
                title: "Open in its own window",
                message: "Attached there, so this window doesn't fight it over the terminal size.",
                primary: FrameStateButton(title: "Show Window", action: showWindow),
                secondary: FrameStateButton(title: "Bring Back", action: bringBack)
            ))
        }
    }

    static let popOutSymbol = "macwindow.on.rectangle"

    @ViewBuilder
    private var phaseArea: some View {
        switch loader.phase {
        case .idle:
            if ConversationStart.needsConfirm(
                hasConversation: ConversationStart.hasStartedSession(conversation?.sessionId)
            ) {
                onTerminalBackground(ScrollView { toolStep.frame(maxWidth: .infinity) })
            } else {
                onTerminalBackground(idleState)
            }
        case .preparing:
            onTerminalBackground(FrameStateBlock(showsProgress: true, title: preparingTitle))
        case let .ready(open):
            #if os(iOS)
            PhoneConversationView(
                conversation: conversation ?? open.conversation, config: open.config, store: store,
                terminal: terminal, inputDestination: inputDestination(for: open), isFrontmost: isFrontmost, status: liveStatus,
                voiceChats: { voiceChats(onScreen: conversation ?? open.conversation) }, onRelay: { await relay($1, to: $0) },
                chatStates: { chatStates(onScreen: conversation ?? open.conversation) },
                showsChat: $showsChat
            ) {
                liveTerminal(open)
            }
            .id(open.surfaceID)
            #else
            let result = terminalReviewResult(for: open)
            let blocker = isFrontmost ? reviewBlocker(for: open) : ""
            liveTerminal(open)
                .task(id: result?.statusRevision) {
                    guard let result else { return }
                    await reviewTerminalResult(result)
                }
                .task(id: blocker) {
                    guard isFrontmost else { return }
                    TodoHubStore.reviewLog.notice("frame \(open.id, privacy: .public) eligible=\(result != nil): \(blocker, privacy: .public)")
                }
                .id(open.surfaceID)
                .task(id: clipboardSourceID) {
                    guard clipboardSourceID != nil, let conversation else { return }
                    let identity = "\(conversation.id):\(conversation.sessionId)"
                    if clipboardSessionID != identity {
                        terminal.setClipboardCode([])
                        clipboardSessionID = identity
                        clipboardMessages = []
                    }
                    do {
                        let messages = try await store.conversationMessages(
                            of: conversation, config: open.config, previous: clipboardMessages
                        )
                        guard !Task.isCancelled else { return }
                        clipboardMessages = messages
                        terminal.setClipboardCode(CommandClipboard.candidates(in: messages.map(\.text)))
                    } catch {
                        // Selection remains usable when the transcript helper is unavailable.
                    }
                }
            #endif
        case let .problem(problem):
            onTerminalBackground(FrameStateView(
                problem: problem,
                actions: actions,
                tool: conversation?.tool,
                resumeCommand: conversation.flatMap(ResumeCommand.string(for:))
            ))
        }
    }

    #if os(iOS)
    /// The chats Voice Mode can send to: running, with an agent whose questions the computer can
    /// recognize.
    private func voiceChats(onScreen current: Conversation) -> [VoiceChat] {
        runningChats(onScreen: current).filter { conversation, _ in
            !conversation.sessionId.isEmpty && ["claude", "codex"].contains(conversation.tool)
        }.map(\.1)
    }

    /// How the running chats are doing; nil while the hub can't be reached.
    private func chatStates(onScreen current: Conversation) -> [ChatNews.Entry]? {
        guard let appModel, !store.isOffline else { return nil }
        let board = appModel.board
        return runningChats(onScreen: current).map { conversation, chat in
            ChatNews.Entry(chat: chat, state: .init(board.status(of: conversation)), stamp: conversation.statusUpdatedAt)
        }
    }

    /// The open chats of todos that aren't done.
    private func runningChats(onScreen current: Conversation) -> [(Conversation, VoiceChat)] {
        guard let appModel else { return [] }
        let todos = Dictionary(store.todos.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return appModel.board.open.compactMap { conversation in
            guard let todo = todos[conversation.todoId], !todo.completed else { return nil }
            let main = store.displayed(forTodo: todo.id, selectedKey: appModel.conversationKey(forTodo: todo.id))
            let project = conversation.projectId ?? todo.projectId
            return (conversation, VoiceChat(
                id: conversation.listKey, todoID: todo.id, title: todo.title, label: conversation.label,
                project: project.flatMap { id in store.projects.first { $0.id == id }?.name }, tool: conversation.tool,
                isMain: main?.listKey == conversation.listKey, isCurrent: conversation.listKey == current.listKey
            ))
        }
    }

    private func relay(_ message: String, to chat: VoiceChat) async -> RelayResult {
        guard let conversation = store.conversations.values.first(where: { $0.listKey == chat.id }) else { return .notRunning }
        guard let config = try? HostLookup.config(for: conversation.computer, in: hosts) else { return .failed }
        // From before it is sent: a quick task may be over by the time it is confirmed.
        let isNew = VoiceNews.shared.follow(chat.id)
        let result = await ChatSender(
            exec: { try await NIOSSHClient().exec(config, command: $0) },
            transcript: { try await store.conversationMessages(of: conversation, config: config, previous: $0) }
        ).send(message, to: conversation)
        if isNew, result != .sent, result != .unconfirmed { VoiceNews.shared.unfollow(chat.id) }
        return result
    }
    #endif

    #if os(macOS)
    private func todoShell(_ open: OpenTodoConversation) -> some View {
        VStack(spacing: 0) {
            HStack {
                Button {
                    toggleShell()
                } label: {
                    Label("Terminal", systemImage: "terminal")
                }
                .buttonStyle(.borderless)
                .help(shellVisible ? "Hide terminal" : "Show terminal")
                Spacer()
            }
            .font(.caption)
            .padding(.horizontal, 12)
            .frame(height: 30)
            if shellOpened {
                TerminalSurface(
                    config: open.config,
                    mode: .attach(TmuxCommandBuilder.persistentShell(
                        tmuxName: linkedShell?.tmuxName ?? "todo-shell-\(todo.id)", cwd: open.conversation.cwd
                    )),
                    hostName: open.conversation.computer.name,
                    inputDestination: inputDestination(for: open),
                    folder: open.conversation.cwd,
                    focusOnConnect: false,
                    isFrontmost: isFrontmost && shellVisible,
                    isOnScreen: (isOnScreen ?? isFrontmost) && shellVisible,
                    makeTransport: makeTransport
                )
                .id(linkedShell?.id)
                .frame(maxWidth: .infinity, maxHeight: shellVisible ? .infinity : 0, alignment: .top)
                .clipped()
                .opacity(shellVisible ? 1 : 0)
                .allowsHitTesting(shellVisible)
            }
        }
    }

    private var linkedShell: WorkspaceShell? {
        guard let conversation, let host = HostLookup.host(for: conversation.computer, in: hosts) else { return nil }
        return appModel?.shells.shells.first { $0.todoID == todo.id && $0.hostID == host.id }
    }

    private func toggleShell() {
        shellOpened = true
        shellVisible.toggle()
    }
    #endif

    private func inputDestination(for open: OpenTodoConversation) -> String {
        // Use the attached conversation even when the board has already refreshed its metadata.
        let session = open.conversation
        let folder = session.worktreeSource ?? session.cwd
        let project = store.project(id: session.projectId)?.name
            ?? (folder as NSString).lastPathComponent
        return [session.computer.name, project].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func liveTerminal(_ open: OpenTodoConversation) -> some View {
        let conversation = open.conversation
        return TerminalSurface(
                config: open.config,
                mode: .attach(attachCommand(for: open)),
                hostName: conversation.computer.name,
                inputDestination: inputDestination(for: open),
                folder: conversation.cwd,
                focusOnConnect: showsTerminalGrid,
                handle: terminal,
                onConnectionFailed: { error in
                    let noted = SSHSignInRecord.problem(hostID: open.config.hostID)
                    let failure = TerminalConnectFailure.classify(error, signInProblem: noted)
                    #if os(iOS)
                    // Keep the chat and its draft mounted through a temporary network failure.
                    if showsChat, failure == .unreachable { return }
                    #endif
                    loader.connectionFailed(failure, error: error)
                },
                onEnded: { exitStatus in loader.ended(exitStatus: exitStatus) },
                // Only while armed: otherwise every keystroke would write this @State.
                onUserInput: { if approveGate.isArmed { approveGate.userTyped() } },
                tool: conversation.tool,
                approveEnabled: approveGate.isEnabled(tool: conversation.tool),
                isFrontmost: isFrontmost,
                isOnScreen: isOnScreen,
                showsTerminalGrid: showsTerminalGrid,
                makeTransport: makeTransport
            )
    }

    private var showsTerminalGrid: Bool {
        #if os(iOS)
        !showsChat
        #else
        true
        #endif
    }

    private var toolStep: some View {
        let folder = store.project(id: todo.projectId)?.folder
        let computer = newConversationComputer
        return VStack(spacing: DS.spacing.m) {
            Text("Start a conversation")
                .font(.title3.weight(.semibold))
            if let computer {
                Text(computer.name)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                Text("No computer is assigned to this todo")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            if let folder, !folder.isEmpty {
                Text(folder)
                    .font(.subheadline.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if agentRows.isEmpty {
                Picker("Tool", selection: Binding(
                    get: { toolChoice },
                    set: {
                        toolChoice = $0
                        startModel = ""
                        startEffort = ""
                    }
                )) {
                    Text("Claude").tag("claude")
                    Text("Codex").tag("codex")
                    Text("Cursor").tag("cursor")
                    Text("Antigravity").tag("antigravity")
                }
                .pickerStyle(.menu)
                .frame(maxWidth: 360)
                .labelsHidden()
                if let computer {
                    ConversationLaunchOptions(
                        tool: toolChoice, computerId: computer.id, model: $startModel, effort: $startEffort
                    )
                }
            }
            if let computer {
                StartAgentsSection(
                    rows: $agentRows, toolChoice: $toolChoice, model: $startModel, effort: $startEffort, text: $firstMessageText, base: $startBase,
                    offered: offeredTools, computerId: computer.id, refusal: StartAgents.refusal(project: store.project(id: todo.projectId)),
                    loadBase: loadStartBase
                )
                .disabled(isStarting)
            }
            if let computer = newConversationComputer, usesServers {
                MCPServersStartRow(
                    computer: computer, store: store, hosts: hosts,
                    selection: serverSelection,
                    allowsUnmanaged: defaultServers(for: computer) == nil
                )
            }
            if let toolError {
                Text(toolError)
                    .font(.footnote)
                    .foregroundStyle(DS.destructive)
                    .multilineTextAlignment(.center)
            }
            HStack(spacing: DS.spacing.m) {
                Button("Cancel", action: onDeleted)
                    .buttonStyle(.bordered)
                    .disabled(isStarting)
                if computer == nil {
                    // A conversation needs a project computer.
                    Button("Choose Computer") { openSettings(.computers) }
                        .buttonStyle(.borderedProminent)
                        .tint(DS.accent)
                } else {
                    Button(isStarting ? "Starting…" : "Start") { confirmTool() }
                        .buttonStyle(.borderedProminent)
                        .tint(DS.accent)
                        .disabled(isStarting || !canStartAgents)
                }
            }
            if TodoStepsButton.applies(to: todo, store: store) {
                Button("Run in Steps…", systemImage: TodoStepsButton.symbol) { stepsTarget = todo }
                    .buttonStyle(.borderless)
                    .help("Several agents one after another, in the same copy of the project")
            }
        }
        .frame(maxWidth: 440)
        .padding(DS.spacing.xl)
        .disabled(isStarting)
        .onAppear {
            if toolChoice.isEmpty {
                toolChoice = ConversationStart.selectedTool(remembered: lastStartedTool.isEmpty ? nil : lastStartedTool)
            }
        }
    }

    private func confirmTool() {
        guard !isStarting else { return }
        if agentRows.count > 1 {
            startSeveralAgents()
            return
        }
        let tool = ConversationStart.selectedTool(remembered: toolChoice)
        let servers = ConversationStart.managesMCP(tool) ? serverSelection.wrappedValue : nil
        let firstMessage = StartAgents.firstMessage(firstMessageText)
        lastStartedTool = tool
        isStarting = true
        toolError = nil
        Task {
            defer { isStarting = false }
            do {
                let conversation = try await startConversation(tool: tool, mcpServers: servers, firstMessage: firstMessage)
                firstMessageText = ""
                loader.attachOpened(conversation)
                nameNewConversation(conversation)
            } catch {
                toolError = TodoHubStore.message(for: error)
            }
        }
    }

    /// The tools the project's computer has (all of them when it hasn't said).
    private var offeredTools: [String] {
        ResearchAgents.offeredTools(installed: newConversationComputer?.tools)
    }

    /// Claude and Codex take an MCP selection; Cursor has none.
    private var usesServers: Bool {
        agentRows.isEmpty ? ConversationStart.managesMCP(toolChoice) : agentRows.contains { ConversationStart.managesMCP($0.tool) }
    }

    private var canStartAgents: Bool {
        agentRows.isEmpty ? ResearchAgents.isValidModel(startModel) : StartAgents.canStart(
            rows: agentRows, text: firstMessageText, offered: offeredTools, base: startBase,
            refusal: StartAgents.refusal(project: store.project(id: todo.projectId))
        )
    }

    /// `origin/HEAD` on the project's computer, after a fetch: where every agent starts.
    private func loadStartBase() async throws -> StartBase {
        guard let computer = newConversationComputer,
              let folder = store.project(id: todo.projectId)?.folder.trimmingCharacters(in: .whitespaces), !folder.isEmpty
        else {
            throw TodoHubError.conflict("This todo has no project folder on a computer yet.")
        }
        return try await store.startBase(folder: folder, computer: computer, config: newConversationConfig())
    }

    /// Several agents: the first becomes the todo's conversation on screen, the others join
    /// it in the switcher. One that didn't start is named; the rest keep going.
    private func startSeveralAgents() {
        guard let base = startBase, let message = StartAgents.firstMessage(firstMessageText) else { return }
        let rows = agentRows
        let servers = serverSelection.wrappedValue
        lastStartedTool = StartAgents.rememberedTool(rows) ?? rows[0].tool
        isStarting = true
        toolError = nil
        Task {
            defer { isStarting = false }
            do {
                let outcome = try await store.startAgents(
                    todo: todo, rows: rows, firstMessage: message, base: base, mcpServers: servers,
                    config: newConversationConfig(), computerName: newConversationComputer?.name ?? "the computer"
                )
                agentRows = []
                firstMessageText = ""
                startBase = nil
                loader.attachOpened(outcome.first)
                nameNewConversation(outcome.first)
                if let note = StartAgents.startedNote(total: rows.count, failures: outcome.failures) {
                    failure = ActionFailure(title: "Some Agents Didn't Start", message: note)
                }
            } catch {
                toolError = TodoHubStore.message(for: error)
            }
        }
    }

    private func nameNewConversation(_ conversation: Conversation) {
        guard ["claude", "codex"].contains(conversation.tool),
              let config = try? HostLookup.config(for: conversation.computer, in: hosts) else { return }
        let name = todo.title
        Task {
            // Some tools create the transcript only after the first prompt.
            for _ in 0..<120 {
                guard !Task.isCancelled else { return }
                let result = try? await NIOSSHClient().exec(config, command: TmuxCommandBuilder.renameRemoteConversation(
                    tool: conversation.tool, sessionId: conversation.sessionId, name: name
                ))
                if let result, result.exitCode != 66 { return }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func startConversation(tool: String, mcpServers: [String]?, firstMessage: String?) async throws -> Conversation {
        #if DEBUG
        if DemoFixtures.isEnabled {
            return try await DemoFixtures.loaderDependencies().openConversation(todo)
        }
        #endif
        return try await store.openConversation(
            for: todo, tool: tool, config: newConversationConfig(), mcpServers: mcpServers,
            model: ResearchAgentRow(tool: tool, model: startModel).trimmedModel,
            firstMessage: firstMessage, effort: startEffort.isEmpty ? nil : startEffort
        )
    }

    /// How to reach the project's computer, where a new conversation starts.
    private func newConversationConfig() throws -> HostConnectionConfig {
        guard let computer = store.usualComputer(for: todo) else {
            throw TodoHubError.conflict("No computer is assigned to this todo")
        }
        guard let host = HostLookup.host(for: computer, in: hosts) else {
            throw HostLookup.Failure.noHost(computer)
        }
        do {
            return try SessionServiceFactory().make(for: host).config
        } catch {
            throw HostLookup.Failure.keyUnavailable(host.displayName)
        }
    }

    /// The servers a new conversation starts with, exactly as the start state's checklist shows
    /// them: the defaults until the checklist changes them.
    private var serverSelection: Binding<[String]?> {
        Binding(
            get: {
                if hasServerChoice { return serverChoice }
                return newConversationComputer.flatMap(defaultServers(for:))
            },
            set: {
                serverChoice = $0
                hasServerChoice = true
            }
        )
    }

    /// The project's computer, where a new conversation starts, with its stored default.
    private var newConversationComputer: Computer? {
        store.usualComputer(for: todo)
    }

    /// What a new conversation on `computer` starts with: the project's default, else the computer's.
    private func defaultServers(for computer: Computer) -> [String]? {
        let stored = store.computers.first { $0.id == computer.id } ?? computer
        return MCPSelection.initial(project: store.project(id: todo.projectId), computer: stored)
    }

    private var idleState: some View {
        let target = startTarget
        let tool = RemoteConversationPicker.toolName(target?.tool ?? "claude")
        let resumes = conversation != nil
        return FrameStateBlock(
            systemImage: target?.tool == "codex" ? "chevron.left.forwardslash.chevron.right" : "sparkle",
            iconTint: DS.accent,
            title: resumes ? "Resume" : "No conversation yet",
            message: target.map { target in
                resumes
                    ? "Picks the \(tool) conversation back up in \(target.folder) on \(target.computer)."
                    : "Starts \(tool) in \(target.folder) on \(target.computer)."
            },
            primary: FrameStateButton(title: Self.startTitle) {
                startConversation()
            }
        )
    }

    private static var startTitle: String {
        #if os(macOS)
        "Start Conversation ⏎"
        #else
        "Start Conversation"
        #endif
    }

    private var preparingTitle: String {
        guard let computer = startTarget?.computer else { return "Starting conversation…" }
        return "Starting conversation on \(computer)…"
    }

    private func onTerminalBackground(_ content: some View) -> some View {
        content.modifier(OnTerminalBackground())
    }

    // MARK: Header

    /// Phone and pop-out only. The shared column installs its own items.
    @ToolbarContentBuilder
    private var frameToolbar: some ToolbarContent {
        let ids = ConversationToolbar.frameItemIDs(showsTitle: !ownsWindow)
        #if os(iOS)
        if ids.contains(ConversationToolbar.titleID) {
            ToolbarItem(id: ConversationToolbar.titleID, placement: .principal) {
                ConversationToolbarTitle(title: todo.title, subtitle: meta(includeFolder: false), style: .centered,
                                         onRename: store.isOffline ? nil : { renameTarget = todo })
            }
        }
        ToolbarItem(id: ConversationToolbar.actionsID, placement: .topBarTrailing) {
            toolbarActions(showsCopy: false, showsPopOut: false, copyInMenu: true)
        }
        #else
        if ids.contains(ConversationToolbar.titleID) {
            ToolbarItem(id: ConversationToolbar.titleID, placement: .primaryAction) {
                ConversationToolbarTitle(title: todo.title, subtitle: meta(includeFolder: true), style: .leading,
                                         onRename: store.isOffline ? nil : { renameTarget = todo })
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        ToolbarItem(id: ConversationToolbar.actionsID, placement: .primaryAction) {
            toolbarActions(showsCopy: true, showsPopOut: onPopOut != nil, copyInMenu: false)
        }
        #endif
    }

    private func toolbarActions(showsCopy: Bool, showsPopOut: Bool, copyInMenu: Bool) -> some View {
        ConversationToolbarActions(
            status: displayStatus,
            statusDetail: conversation.flatMap { RowText.pauseDetail($0, now: Date()) },
            pullRequest: conversation?.pullRequest,
            workers: conversation.map { WorkerTally(hub: $0.workers) },
            showsCopy: showsCopy,
            canCopy: conversation != nil,
            offersResume: conversation.map { ResumeCommand.string(for: $0) != nil } ?? true,
            showsPopOut: showsPopOut,
            hasConversation: conversation != nil,
            canChange: conversation != nil && !store.isOffline,
            canRename: !store.isOffline,
            canChangeServers: canChangeServers,
            canRestart: canRestart,
            isReady: readyConversation != nil,
            isConnected: isConnected,
            copyInMenu: copyInMenu,
            onRename: { renameTarget = todo },
            onSteps: TodoStepsButton.applies(to: todo, store: store) ? { stepsTarget = todo } : nil,
            onServers: changeServers,
            onRestart: openRestart,
            onCopy: copyResumeCommand,
            onPopOut: { onPopOut?() },
            onMemories: { sidePanel = .memories },
            onWorkers: workersAction,
            onClose: closeConversation,
            onDelete: { showingDeleteConfirmation = true },
            removalActionTitle: conversation?.removalActionTitle ?? "Delete Conversation",
            onReconnect: { terminal.reconnect() },
            onCopyScreen: { copyScreen() },
            onPaste: { terminal.paste() },
            showsAddAgent: conversation != nil,
            onAddAgent: beginAddAgent,
            isDuplicating: isDuplicating,
            onReview: reviewAction,
            resumeOnReset: ConversationToolbar.resumeToggle(conversation),
            onToggleResume: toggleResume,
            showsResumeNow: conversation?.paused?.offer == true && !store.isOffline,
            onResumeNow: resumeNow,
            onTakeover: conversation?.tool == "codex" && !isTakingOver ? { takeoverTarget = conversation } : nil,
            onEarlierThreads: earlierThreadsAction
        )
    }

    /// Earlier Threads…: a Claude or Codex conversation the hub has listed (it has an id).
    private var earlierThreadsAction: (() -> Void)? {
        guard let conversation, ["claude", "codex"].contains(conversation.tool), !conversation.id.isEmpty else { return nil }
        return { sheet = .earlierThreads(conversation) }
    }

    /// Back to an earlier thread: end the tool in the window (refused while it works or waits
    /// for an answer, checked on the thread it runs now), link the todo to the chosen thread,
    /// then attach, which opens it. In that order: a window still on the newer thread would
    /// move the link straight back to it when it is opened.
    private func switchThread(_ conversation: Conversation, to sessionId: String) {
        let tool = RowText.toolName(conversation.tool)
        perform("Couldn't Switch Thread") { _, config in
            let result = try await RemoteRestart.restart(conversation, config: config)
            if result.isRefused {
                failure = ActionFailure(title: "Can't Switch Now",
                                        message: (result.message ?? "It's busy.") + " Try again once \(tool) is idle.")
                return
            }
            if result.result == "failed" {
                failure = ActionFailure(title: "Couldn't Switch Thread", message: result.message ?? "\(tool) didn't stop.")
                return
            }
            let moved = try await store.moveSession(conversation, to: sessionId)
            loader.restart(moved)
        }
    }

    /// Resume After Session Limit on or off for the conversation on screen.
    private func toggleResume() {
        guard let conversation, !conversation.id.isEmpty else { return }
        let on = !conversation.resumeOnReset
        Task {
            do {
                try await store.setResumeOnReset(on, for: conversation)
            } catch {
                failure = ActionFailure(title: "Couldn't Change Resume", message: TodoHubStore.message(for: error))
            }
        }
    }

    /// The one-tap Resume: the computer types the resume message if the conversation can take it.
    private func resumeNow() {
        perform("Couldn't Resume") { conversation, config in
            let outcome = try await store.resumeAfterLimit(conversation, config: config)
            guard !outcome.resumed else { return }
            failure = ActionFailure(title: "Not Resumed", message: RowText.resumeRefusal(
                reason: outcome.reason, resetsAt: outcome.resetDate, tool: conversation.tool, now: Date()))
        }
    }

    /// Workers (Mac): the phone shows them as cards in its chat.
    private var workersAction: (() -> Void)? {
        #if os(macOS)
        { ConversationSidePanel.toggle(.workers, in: $sidePanel, reduceMotion: reduceMotion) }
        #else
        nil
        #endif
    }

    private var toolBandWorkersAction: (() -> Void)? {
        #if os(macOS)
        guard conversation != nil else { return nil }
        return toggleWorkersPanel ?? workersAction
        #else
        return nil
        #endif
    }

    private var reviewAction: (() -> Void)? {
        #if os(macOS)
        guard let appModel else { return nil }
        return { appModel.openReview(todoID: todo.id, conversation: conversation, openWindow: openWindow) }
        #else
        // The phone: the open comments and findings, with Send and Dismiss.
        guard let conversation else { return nil }
        return { sheet = .review(conversation) }
        #endif
    }

    private func performToolbar(_ command: ConversationToolbarCommand) {
        switch command {
        case .rename: if !store.isOffline { renameTarget = todo }
        case .steps: if TodoStepsButton.applies(to: todo, store: store) { stepsTarget = todo }
        case .servers: changeServers()
        case .restart: openRestart()
        case .takeover:
            if conversation?.tool == "codex", !isTakingOver { takeoverTarget = conversation }
        case .earlierThreads: earlierThreadsAction?()
        case .copyResume: copyResumeCommand()
        case .memories: sidePanel = .memories
        case .workers: sidePanel = .workers
        case .toggleTerminal:
            #if os(macOS)
            if readyConversation != nil { toggleShell() }
            #endif
        case .close: closeConversation()
        case .delete: showingDeleteConfirmation = true
        case .reconnect: terminal.reconnect()
        case .copyScreen: copyScreen()
        case .paste: terminal.paste()
        case .review: reviewAction?()
        case .toggleResume: toggleResume()
        case .resumeNow: resumeNow()
        case .addAgent: beginAddAgent()
        }
    }

    /// The hub's status for this todo's conversation, as last heard.
    private var liveStatus: ConversationStatus? {
        conversation?.status ?? todo.conversationStatus
    }

    /// Live status; nil (no pill) when the todo has never had a conversation.
    private var displayStatus: ConversationDisplayStatus? {
        ConversationToolbar.displayStatus(todo: todo, store: store, selectedKey: appModel?.conversationKey(forTodo: todo.id))
    }

    private func meta(includeFolder: Bool) -> String {
        Self.subtitle(todo: todo, store: store, includeFolder: includeFolder, selectedKey: appModel?.conversationKey(forTodo: todo.id))
    }

    /// Computer and folder from the displayed conversation or its project. The folder is middle-truncated. The tool is the band, not this line.
    /// The detail column uses the same line for the window subtitle while several frames stay mounted.
    static func subtitle(todo: Todo, store: TodoHubStore, includeFolder: Bool, selectedKey: String? = nil) -> String {
        let target: (computer: String, folder: String)? = {
            if let conversation = store.displayed(forTodo: todo.id, selectedKey: selectedKey) {
                return (conversation.computer.name, conversation.cwd)
            }
            if let computer = store.usualComputer(for: todo) {
                let folder = store.project(id: todo.projectId)?.folder ?? ""
                return (computer.name, folder)
            }
            return nil
        }()
        guard let target else { return "No computer" }
        let folder = includeFolder && !target.folder.isEmpty ? middleTruncated(target.folder) : nil
        return RowText.frameSubtitle(computer: target.computer, folder: folder)
    }

    /// The tool this frame is for: the running conversation, else where a new one would start.
    private var chromeTool: String? {
        let tool = conversation?.tool ?? startTarget?.tool
        guard let tool, !tool.isEmpty else { return nil }
        return tool
    }

    private static func middleTruncated(_ path: String, limit: Int = 40) -> String {
        guard path.count > limit else { return path }
        let head = (limit - 1) / 2
        return "\(path.prefix(head))…\(path.suffix(limit - 1 - head))"
    }

    // MARK: Data

    private var readyConversation: OpenTodoConversation? {
        if case let .ready(open) = loader.phase { return open }
        return nil
    }

    /// The terminal surface's identity while ready: a new one connects afresh.
    private var readyTerminalID: String? {
        readyConversation?.surfaceID
    }

    /// After the surface's own focus-after-connect and whatever the list did with the click or
    /// key that selected this conversation.
    private func focusTerminalWhenWaiting() {
        guard showsTerminalGrid else { return }
        #if DEBUG
        // Screenshots: `-uiDemoKeyboard down` keeps the soft keyboard away.
        if DemoFixtures.isEnabled, DemoFixtures.value(after: "-uiDemoKeyboard") == "down" { return }
        #endif
        Task {
            try? await Task.sleep(for: .milliseconds(250))
            // Not from under the ⌘K palette's search field; closing it brings focus back.
            guard showsTerminalGrid, appModel?.allowsTerminalAutoFocus ?? true else { return }
            terminal.focus()
        }
    }

    /// The ⌘K palette closed (or went to this conversation): keyboard focus back in the
    /// terminal when it is already connected. One that connects later focuses itself.
    private func focusRequested(_ request: AppModel.TerminalFocusRequest?) {
        guard let request, request.todoID == todo.id, !isPoppedOut,
              terminal.connectionState == .connected else { return }
        Task {
            // After the palette's field has left the window.
            try? await Task.sleep(for: .milliseconds(50))
            terminal.focus()
        }
    }

    /// A live terminal on screen (the handle can lag behind a phase change).
    private var isConnected: Bool {
        readyConversation != nil && terminal.isConnected
    }

    private var clipboardSourceID: String? {
        guard isFrontmost, isConnected, let conversation else { return nil }
        return "\(conversation.id):\(conversation.sessionId):\(conversation.statusRevision):\(conversation.statusUpdatedAt ?? "")"
    }

    private var conversation: Conversation? {
        let pinned = pinnedConversationKey.flatMap { store.conversation(withKey: $0) }
        return ConversationSwitcherModel.frameConversation(
            pinned: pinned,
            displayed: pinnedConversationKey == nil
                ? store.displayed(forTodo: todo.id, selectedKey: appModel?.conversationKey(forTodo: todo.id)) : nil,
            ready: readyConversation?.conversation
        )
    }

    /// Start or resume: a pane brings back its own conversation; otherwise the todo's (hub
    /// get-or-create).
    private func startConversation() {
        if pinnedConversationKey != nil, let conversation {
            loader.restart(conversation)
        } else {
            Task { await loader.start() }
        }
    }

    /// Warm frames stay mounted. Only the one on screen refreshes limits. A popped-out
    /// placeholder has no bar.
    @ViewBuilder
    private var limitsBar: some View {
        if let target = limitsTarget, !isPoppedOut {
            UsageLimitsBar(
                computer: target.computer,
                tool: target.tool,
                sessionId: target.sessionId,
                polls: isFrontmost,
                usage: todoUsage
            )
            .id("\(target.computer.id)|\(target.computer.hostname)|\(target.computer.port)|\(target.computer.username)|\(target.tool)|\(target.sessionId ?? "")")
            .task(id: "\(todo.id)|\(isFrontmost)") {
                guard isFrontmost else { return }
                await pollTodoUsage()
            }
        }
    }

    /// The todo's usage from the hub while this frame is in front. Computers upload stats
    /// every few minutes, so a slow poll is enough; a failed read keeps the last numbers.
    private func pollTodoUsage() async {
        while !Task.isCancelled {
            if let usage = try? await store.todoUsage(todoId: todo.id), !Task.isCancelled {
                todoUsage = usage
            }
            try? await Task.sleep(for: .seconds(120))
        }
    }

    /// The computer the chat runs on, and the tool whose limits to read there.
    /// A window that login does not have is left out by the script.
    private var limitsTarget: (computer: Computer, tool: String, sessionId: String?)? {
        if let conversation {
            let session = conversation.sessionId.isEmpty ? nil : conversation.sessionId
            return (conversation.computer, conversation.tool, session)
        }
        return nil
    }

    /// Where the conversation runs (or would start): the linked one, else the project's computer.
    private var startTarget: (computer: String, folder: String, tool: String)? {
        if let conversation {
            return (conversation.computer.name, conversation.cwd, conversation.tool)
        }
        if let computer = store.usualComputer(for: todo) {
            let folder = store.project(id: todo.projectId)?.folder ?? ""
            return (computer.name, folder, "")
        }
        return nil
    }

    // MARK: Actions

    #if os(iOS)
    private func reviewOpenedConversation() {
        guard !showsChat else { return } // Chat acknowledges after its text has loaded.
        guard let conversation else { return }
        Task { await store.review(conversation) }
    }
    #else
    /// The hub can report the finished turn after the terminal has already connected.
    /// Use the current hub record and check that it belongs to the terminal on screen.
    private func terminalReviewResult(for open: OpenTodoConversation) -> Conversation? {
        guard isFrontmost, terminal.isConnected, !store.isOffline,
              conversation?.listKey == open.id,
              let current = store.conversation(withKey: open.id),
              !current.id.isEmpty, current.status == .idle, !current.reviewed,
              current.paused == nil else { return nil }
        return current
    }

    /// For the log: what keeps the terminal on screen from acknowledging its result.
    private func reviewBlocker(for open: OpenTodoConversation) -> String {
        let current = store.conversation(withKey: open.id)
        return [
            isFrontmost ? nil : "not frontmost",
            terminal.isConnected ? nil : "terminal \(terminal.connectionState)",
            store.isOffline ? "offline" : nil,
            conversation?.listKey == open.id ? nil : "frame shows \(conversation?.listKey ?? "none")",
            current == nil ? "not in store" : nil,
            current.map { "\($0.status.rawValue) rev \($0.statusRevision) reviewed=\($0.reviewed) paused=\($0.paused != nil)" },
        ].compactMap { $0 }.joined(separator: ", ")
    }

    private func reviewTerminalResult(_ result: Conversation) async {
        // Retry transient failures while this exact result is still open.
        for delay in [Duration.zero, .seconds(1), .seconds(3)] {
            if delay != .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled, let open = readyConversation,
                  let current = terminalReviewResult(for: open),
                  current.id == result.id, current.statusRevision == result.statusRevision else { return }
            if await store.review(current) { return }
        }
    }
    #endif

    private var actions: FrameActions {
        FrameActions(
            openSettings: openSettings,
            setUpAccess: { computer in
                sheet = .hostEditor(HostEditorPrefill(
                    displayName: computer.name,
                    hostname: computer.hostname,
                    port: computer.port,
                    username: computer.username
                ))
            },
            editAccess: { name in
                // The problem names the computer; the conversation on screen is the one it is about.
                if let computer = conversation?.computer, computer.name == name,
                   let host = HostLookup.host(for: computer, in: hosts) {
                    sheet = .editHost(host)
                } else {
                    openSettings(.access)
                }
            },
            retry: { startConversation() },
            copy: copy,
            unlink: unlinkConversation,
            takeOver: conversation?.tool == "codex" && !isTakingOver ? { takeoverTarget = conversation } : nil
        )
    }

    private func openSettings(_ destination: SettingsDestination) {
        // "Change Folder" doesn't know the section; it is this todo's.
        sheet = .settings(destination)
    }

    /// A settings sheet closed while a problem shows: try again with what was just fixed.
    private func retryAfterSettings() {
        guard case .problem = loader.phase else { return }
        if !ConversationStart.hasStartedSession(conversation?.sessionId) {
            loader.reset()
            return
        }
        startConversation()
    }

    private func copyResumeCommand() {
        guard let conversation, let command = ResumeCommand.string(for: conversation) else { return }
        copy(command)
    }

    private func copy(_ text: String) {
        PlatformSupport.pasteboardString = text
        showCopied()
    }

    /// The selection, or else the screen; the same toast as the resume command.
    private func copyScreen() {
        if terminal.copyScreen() { showCopied() }
    }

    private func showCopied() {
        copied.show(true)
    }

    private var handoffStatusSourceID: String? {
        guard isFrontmost, !store.isOffline, let conversation, !conversation.id.isEmpty else { return nil }
        return conversation.id
    }

    private func observeHandoffStatus(_ sourceID: String?) async {
        guard let sourceID else { return }
        if handoffFollowUpSourceID != sourceID { handoffRetryError = nil }
        while !Task.isCancelled {
            do {
                let latest = try await store.guardedHandoffStatus(conversationID: sourceID)
                guard !Task.isCancelled, conversation?.id == sourceID else { return }
                handoffFollowUpSourceID = latest == nil ? nil : sourceID
                handoffFollowUp = latest
                if latest == nil { return }
            } catch TodoHubError.server(let status, _) where (400..<500).contains(status) && status != 408 && status != 429 {
                return
            } catch {
                // A failed request does not tell us whether approval queued a handoff.
                // Keep checking while this conversation is visible.
            }
            try? await Task.sleep(for: .seconds(5))
        }
    }

    private func handoffFollowUpBar(_ followUp: GuardedHandoffStatus) -> some View {
        let run = followUp.run
        let canRetry = run.state == "failed" || run.state == "missed"
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(handoffStatusTitle(followUp)).font(.callout.weight(.medium))
                Spacer()
                if let todoID = run.todoId, let appModel {
                    Button("Open Follow-up", systemImage: "arrow.up.forward.app") {
                        Task { await appModel.openFromNotification(todoID) }
                    }
                }
                if canRetry {
                    Button("Retry", systemImage: "arrow.clockwise") {
                        if run.todoId == nil {
                            retryHandoffFromConversation(run)
                        } else {
                            handoffRetryRun = run
                        }
                    }
                    .disabled(isRetryingHandoff || store.isOffline)
                }
            }
            if let result = followUp.fixResult {
                DisclosureGroup("Reported fix result") {
                    VStack(alignment: .leading, spacing: 4) {
                        if let commit = result.commit {
                            Text(verbatim: commit).font(.caption.monospaced()).textSelection(.enabled)
                        } else {
                            Text("No commit reported").font(.caption)
                        }
                        Text(handoffTestTitle(result.testStatus)).font(.caption.weight(.medium))
                        Text(verbatim: result.tests).font(.caption).textSelection(.enabled)
                        if !result.uncertainty.isEmpty {
                            Text("Remaining uncertainty").font(.caption.weight(.medium))
                            Text(verbatim: result.uncertainty).font(.caption).textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.callout)
            }
            if canRetry, let result = run.result {
                Text(result).font(.caption).foregroundStyle(.secondary)
            }
            if let handoffRetryError {
                Text(handoffRetryError).font(.caption).foregroundStyle(DS.error)
            }
        }
        .padding(8)
        .background(.regularMaterial)
        .overlay(alignment: .top) { Divider() }
    }

    private func handoffTestTitle(_ status: String) -> String {
        switch status {
        case "passed": return "Tests passed"
        case "failed": return "Tests failed"
        case "not-run": return "Tests not run"
        default: return "Test results"
        }
    }

    private func handoffStatusTitle(_ followUp: GuardedHandoffStatus) -> String {
        switch followUp.run.state {
        case "failed", "missed": return "Guarded follow-up failed"
        case "due", "waiting": return "Guarded follow-up queued"
        case "running": return "Guarded follow-up starting"
        case "done":
            switch followUp.conversationStatus {
            case .busy: return "Guarded follow-up running"
            case .waiting: return "Guarded follow-up needs input"
            case .idle where followUp.paused: return "Guarded follow-up paused"
            case .idle where followUp.hasTurn: return "Guarded follow-up ready to review"
            case .closed: return "Guarded follow-up closed"
            default: return "Guarded follow-up started"
            }
        default: return "Guarded follow-up"
        }
    }

    private func retryHandoffFromConversation(_ run: JobRun) {
        guard let sourceID = handoffFollowUpSourceID, !isRetryingHandoff else { return }
        isRetryingHandoff = true
        handoffRetryError = nil
        Task {
            defer { isRetryingHandoff = false }
            do {
                try await store.retryGuardedHandoff(run)
                let latest = try await store.guardedHandoffStatus(conversationID: sourceID)
                if conversation?.id == sourceID { handoffFollowUp = latest }
            } catch {
                if conversation?.id == sourceID { handoffRetryError = error.localizedDescription }
            }
        }
    }

    private var guardedHandoffDraft: String? {
        guard !store.isOffline, let conversation, conversation.status == .idle,
              conversation.paused == nil, conversation.label == nil else { return nil }
        let notes = (store.openWatchIssues + store.recentWatchIssues)
            .filter { $0.todoId == conversation.todoId && $0.watcher == "scrape-health" && $0.outcome == "needs_you" }
            .compactMap { issue in issue.outcomeNote.map { "\(issue.title)\n\($0)" } }
        return notes.isEmpty ? nil : notes.joined(separator: "\n\n")
    }

    private var guardedHandoffSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Approve guarded handoff").font(.headline)
            if let project = store.project(id: todo.projectId) {
                Text(project.name).font(.subheadline)
            }
            Text("The next agent can edit code and run tests in an isolated worktree. This conversation closes after the follow-up is queued.")
                .font(.callout)
            TextEditor(text: $guardedHandoffMessage)
                .accessibilityLabel("Handover message")
                .frame(minHeight: 160)
            if let guardedHandoffError {
                Text(guardedHandoffError).font(.callout).foregroundStyle(DS.error)
            }
            HStack {
                Spacer()
                Button("Cancel") { guardedHandoffSource = nil }
                Button("Approve & Queue", action: submitGuardedHandoff)
                    .buttonStyle(.borderedProminent)
                    .disabled(guardedHandoffMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                              || guardedHandoffMessage.utf8.count > 8_000)
            }
        }
        .padding()
        .frame(idealWidth: 480, idealHeight: 300)
        .disabled(submittingGuardedHandoff)
        .interactiveDismissDisabled(submittingGuardedHandoff)
    }

    private func submitGuardedHandoff() {
        guard let source = guardedHandoffSource, !submittingGuardedHandoff else { return }
        let message = guardedHandoffMessage
        let config = readyConversation?.config
        submittingGuardedHandoff = true
        guardedHandoffError = nil
        Task {
            defer { submittingGuardedHandoff = false }
            do {
                try await store.approveGuardedHandoff(source, message: message)
            } catch {
                guardedHandoffError = error.localizedDescription
                return
            }
            guardedHandoffSource = nil
            loader.reset()
            do {
                let host = try config ?? HostLookup.config(for: source.computer, in: hosts)
                try await store.stopConversationTerminal(source, config: host)
            } catch {
                failure = ActionFailure(title: "Handoff Queued", message: "The original terminal could not be stopped.")
            }
        }
    }

    /// Close from the menu or the column toolbar: asks first while the tool is still working,
    /// since closing stops it mid-task.
    private func closeConversation() {
        if conversation?.status == .busy {
            showingCloseConfirmation = true
        } else {
            closeConversationNow()
        }
    }

    /// Ends tmux and keeps the conversation resumable (the old "Kill Session").
    private func closeConversationNow() {
        perform("Couldn't Close Conversation") { conversation, config in
            try await store.closeConversation(conversation, config: config)
            loader.reset()
        }
    }

    /// Servers…: a linked Claude or Codex conversation, with the hub online.
    private var canChangeServers: Bool {
        guard let conversation else { return false }
        return !store.isOffline && ConversationStart.managesMCP(conversation.tool)
    }

    private func changeServers() {
        guard canChangeServers else { return }
        serversTarget = conversation
    }

    /// Stores the new selection; the tool restarts to pick it up. The computer refuses while it
    /// works or waits, and then the user is asked. One that isn't running uses it when it next starts.
    private func saveServers(_ names: [String]?, for conversation: Conversation) {
        guard names != conversation.mcpServers else { return }
        Task {
            do {
                try await store.setServers(names, for: conversation)
            } catch {
                failure = ActionFailure(
                    title: "Couldn't Change Servers",
                    message: ConversationRowActions.message(for: error, computer: conversation.computer)
                )
                return
            }
            guard readyConversation?.conversation.id == conversation.id else { return }
            restart(store.conversations(forTodo: todo.id).first { $0.id == conversation.id } ?? conversation)
        }
    }

    /// Restart…: Claude, Codex or Cursor, on the computer's installed version.
    private var canRestart: Bool { conversation != nil }

    private func openRestart() {
        guard canRestart else { return }
        restartSheetTarget = conversation
    }

    /// Restart… confirmed: save other servers first (the hub passes them on the next start).
    private func restartWithChanges(_ conversation: Conversation, servers: [String]?, chrome: ChromeChoice, search: Bool?, model: String?, effort: String?) {
        Task {
            var target = conversation
            if ConversationStart.managesMCP(conversation.tool), servers != conversation.mcpServers {
                do {
                    try await store.setServers(servers, for: conversation)
                } catch {
                    failure = ActionFailure(
                        title: "Couldn't Change Servers",
                        message: ConversationRowActions.message(for: error, computer: conversation.computer)
                    )
                    return
                }
                target = store.conversations(forTodo: todo.id).first { $0.id == conversation.id } ?? conversation
            }
            restart(target, chrome: chrome, search: search, model: model, effort: effort)
        }
    }

    /// Ends the tool on the computer (the hub row stays open, unlike Close), then attaches
    /// again: `ai-todo-open` resumes the conversation on the installed version, with the
    /// servers it now has and its saved settings. The computer refuses while the tool works or
    /// waits for an answer; the user is asked, then it is forced. A Codex conversation with no
    /// rollout yet can't be resumed, so it keeps running as it is.
    private func restart(_ conversation: Conversation, chrome: ChromeChoice = .keep, search: Bool? = nil,
                         model: String? = nil, effort: String? = nil, force: Bool = false) {
        let tool = RowText.toolName(conversation.tool)
        perform("Couldn't Restart \(tool)") { _, config in
            let hasRollout = ServersRestart.checksRollout(conversation.tool)
                ? try? await store.codexHasRollout(conversation, config: config)
                : nil
            guard ServersRestart.decide(tool: conversation.tool, hasRollout: hasRollout) == .restart else {
                failure = ActionFailure(title: "Not Restarted", message: ServersRestart.notStartedMessage)
                return
            }
            do {
                let result = try await RemoteRestart.restart(conversation, config: config, force: force, chrome: chrome, search: search, model: model, effort: effort)
                if result.isRefused {
                    let message = result.message ?? "It's busy."
                    if result.canForce {
                        restartRequest = RestartRequest(conversation: conversation, chrome: chrome, search: search, model: model, effort: effort, message: message)
                    } else {
                        failure = ActionFailure(title: "Can't Restart \(tool) Now", message: message)
                    }
                    return
                }
                if result.result == "failed" {
                    failure = ActionFailure(title: "Couldn't Restart \(tool)", message: result.message ?? "The restart failed.")
                    return
                }
            } catch let error as RemoteRestart.OldScripts where conversation.tool != "antigravity" && chrome == .keep && search == nil && model == nil && effort == nil {
                // Scripts from before restart: end tmux as before, asking first while it works.
                _ = error
                if conversation.status == .busy, !force {
                    restartRequest = RestartRequest(conversation: conversation, chrome: chrome, search: search, model: model, effort: effort, message: "It's working on a turn.")
                    return
                }
                try await store.endSession(conversation, config: config)
            }
            loader.restart(conversation)
        }
    }

    private func takeOver(_ target: Conversation) {
        guard !isTakingOver else { return }
        isTakingOver = true
        Task {
            defer { isTakingOver = false }
            do {
                let config = try HostLookup.config(for: target.computer, in: hosts)
                try await RemoteRestart.takeover(target, config: config)
                // The user may have selected another conversation during the remote stop.
                if conversation?.sessionId == target.sessionId,
                   conversation?.tmuxName == target.tmuxName {
                    loader.restart(target)
                }
            } catch {
                failure = ActionFailure(title: "Couldn't Take Over Conversation",
                                        message: ConversationRowActions.message(for: error, computer: target.computer))
            }
        }
    }

    private func deleteConversation() {
        if let conversation, conversation.unlinksWithoutDeleting {
            Task {
                do {
                    try await store.unlinkConversation(conversation)
                    onDeleted()
                } catch {
                    failure = ActionFailure(title: "Couldn't Unlink Conversation",
                                            message: TodoHubStore.message(for: error))
                }
            }
            return
        }
        perform("Couldn't Delete Conversation") { conversation, config in
            try await store.deleteConversation(conversation, config: config)
            onDeleted()
        }
    }

    /// The conversation is gone from the computer: drop the link so the todo can start afresh.
    private func unlinkConversation() {
        if conversation?.unlinksWithoutDeleting == true {
            deleteConversation()
            return
        }
        perform("Couldn't Unlink Conversation") { conversation, config in
            try await store.deleteConversation(conversation, config: config)
            loader.reset()
        }
    }

    /// Runs a conversation action over SSH: the open terminal's config, else the matching host's.
    private func perform(
        _ failureTitle: String,
        _ body: @escaping (Conversation, HostConnectionConfig) async throws -> Void
    ) {
        guard let conversation else { return }
        let openConfig = readyConversation?.config
        Task {
            do {
                let config = try openConfig ?? HostLookup.config(for: conversation.computer, in: hosts)
                try await body(conversation, config)
            } catch {
                // Worded like the lists' actions: no SSH words, no raw remote output.
                failure = ActionFailure(
                    title: failureTitle,
                    message: ConversationRowActions.message(for: error, computer: conversation.computer)
                )
            }
        }
    }

    // MARK: Sheets

    @ViewBuilder
    private func sheetContent(_ sheet: FrameSheet) -> some View {
        switch sheet {
        case let .settings(destination):
            SettingsView(initial: destination)
        case let .hostEditor(prefill):
            // Create mode: the host and its key are saved together, and Cancel leaves nothing.
            HostEditorView(prefill: prefill)
        case let .editHost(host):
            // Its Forget Host Key clears the identity this device trusted.
            HostEditorView(host: host)
        case let .review(conversation):
            ReviewItemsSheet(opened: conversation, hub: store)
        case let .earlierThreads(conversation):
            EarlierThreadsSheet(conversation: conversation, store: store, onSwitch: { sessionId in
                self.sheet = nil
                switchThread(conversation, to: sessionId)
            }, onCancel: { self.sheet = nil })
        }
    }

    // MARK: Duplicate

    /// The PTY command for this conversation: a native fork when this duplicate asked for one,
    /// otherwise the usual `ai-todo-open` resume with the conversation's servers.
    private func attachCommand(for open: OpenTodoConversation) -> String {
        if let launch = duplicateLaunch, launch.conversationID == open.conversation.id,
           let command = launch.attachCommand {
            return command
        }
        return open.attachCommand
    }

    private func beginAddAgent() {
        guard !isDuplicating, let source = conversation else { return }
        addAgentSource = source
    }

    /// The added agent gets a worktree of its own when this one has one and its project wants it.
    private func ownWorktree(for source: Conversation) -> Bool {
        projectWorktrees(for: source)
    }

    /// A git project with worktrees on: each agent gets a worktree of its own (the hub's rule).
    private func projectWorktrees(for source: Conversation) -> Bool {
        let projectId = source.projectId ?? todo.projectId
        guard let project = store.projects.first(where: { $0.id == projectId }) else { return false }
        return project.worktrees && !(project.repoUrl ?? "").trimmingCharacters(in: .whitespaces).isEmpty
    }

    private func summaryLoader(for source: Conversation) -> () async throws -> String {
        let openConfig = readyConversation?.config
        return {
            let config = try openConfig ?? HostLookup.config(for: source.computer, in: hosts)
            return try await store.summarizeConversation(source, config: config)
        }
    }

    private func startAddAgent(_ choice: AddAgentChoice, source: Conversation) {
        addAgentSource = nil
        guard !isDuplicating else { return }
        withAnimation { isDuplicating = true }
        let openConfig = readyConversation?.config
        Task {
            defer { withAnimation { isDuplicating = false } }
            do {
                let config = try openConfig ?? HostLookup.config(for: source.computer, in: hosts)
                let worktrees = projectWorktrees(for: source)
                var transcript = ""
                var firstMessage: String?
                var summary = choice.summary
                switch choice.handoff {
                case .summary:
                    break
                case .full:
                    let forks = !worktrees && source.tool == choice.tool
                        && ForkCommand.arguments(tool: choice.tool, sessionId: source.sessionId) != nil
                    if !forks {
                        transcript = try await store.captureTranscript(of: source, config: config)
                        if !TranscriptBudget.fits(tool: choice.tool, characterCount: transcript.count) {
                            summary = try await store.summarizeConversation(source, config: config)
                        }
                    }
                case .fresh:
                    firstMessage = AddAgent.firstUserMessage(try await store.conversationMessages(of: source, config: config))
                }
                let plan = AddAgent.plan(
                    source: source, tool: choice.tool, model: choice.model, label: choice.name, handoff: choice.handoff,
                    projectWorktrees: worktrees, transcript: transcript, firstUserMessage: firstMessage,
                    confirmedSummary: summary
                )
                if case let .cancelled(reason) = plan.start {
                    if let reason { failure = ActionFailure(title: "Couldn't Add Agent", message: reason) }
                    return
                }
                let base: String? = if plan.ownWorktree {
                    switch plan.base {
                    case .sourceSnapshot: try await store.snapshot(of: source, config: config)
                    case .sourceBase: source.worktreeBase
                    }
                } else { nil }
                try await startDuplicate(plan, source: source, baseSha: base, config: config, effort: choice.effort)
            } catch {
                failure = ActionFailure(
                    title: "Couldn't Add Agent",
                    message: ConversationRowActions.message(for: error, computer: source.computer)
                )
            }
        }
    }

    /// Creates the row only when the plan is a fork or a start, records the session the tool
    /// is using, then attaches that conversation. The source terminal is a different one.
    private func startDuplicate(
        _ addPlan: AddAgentPlan, source: Conversation, baseSha: String?, config: HostConnectionConfig, effort: String?
    ) async throws {
        let plan = addPlan.duplicatePlan
        let tool = addPlan.tool
        var created: Conversation?
        try await DuplicateIn.perform(plan) {
            created = try await store.duplicateConversation(
                source: source, tool: tool, label: label(of: plan),
                ownWorktree: addPlan.ownWorktree, model: addPlan.model, baseSha: baseSha
            )
        }
        guard let created else { return }
        let ready = try await store.prepareDuplicate(created, plan: plan, config: config, effort: effort)
        // Claude and Codex got the text as their first message; only Cursor's is typed in.
        if case let .start(text, _) = plan, DuplicateHandoff.firstPrompt(plan, tool: tool) == nil {
            duplicateLaunch = DuplicateLaunch(conversationID: ready.id, attachCommand: nil, paste: text)
        } else {
            duplicateLaunch = nil
        }
        appModel?.selectConversation(ready.listKey, forTodo: todo.id)
        loader.show(ready)
    }

    private func label(of plan: DuplicateHandoff.Plan) -> String {
        switch plan {
        case let .fork(_, label), let .start(_, label): return label
        case .cancelled: return ""
        }
    }

    /// The new tool is connected: type the transcript or the edited summary, then Enter. The
    /// tool has usually not turned bracketed paste on yet, so this waits for it; otherwise each
    /// newline in the text would submit a piece of it.
    private func deliverDuplicateText() {
        guard let launch = duplicateLaunch,
              launch.conversationID == readyConversation?.conversation.id,
              let paste = launch.paste else { return }
        // Kept until it is typed: a reconnect during the wait delivers it on the next connect.
        handoffTask?.cancel()
        handoffTask = Task {
            guard await terminal.submitWhenPasteReady(paste) else { return }
            duplicateLaunch?.paste = nil
        }
    }
}

private struct DuplicateLaunch {
    var conversationID: String
    var attachCommand: String?
    var paste: String?
}

/// Resolves tool colors in the terminal's light or dark scheme, which can differ from the app.
private struct TerminalColorScheme: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("terminal.theme") private var themeRaw = TerminalTheme.system.rawValue

    func body(content: Content) -> some View {
        let palette = TerminalAppearance.palette(
            theme: TerminalTheme(rawValue: themeRaw) ?? .system,
            colorScheme: colorScheme,
            skin: SkinStore.shared.skin
        )
        content.environment(\.colorScheme, palette.isDark ? .dark : .light)
    }
}

/// Icon and name across the top of the terminal, in the terminal's own light or dark scheme.
private struct ToolBand: View {
    let tool: String
    var onWorkers: (() -> Void)? = nil
    var onBrowser: (() -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("terminal.theme") private var themeRaw = TerminalTheme.system.rawValue

    var body: some View {
        let palette = TerminalAppearance.palette(
            theme: TerminalTheme(rawValue: themeRaw) ?? .system,
            colorScheme: colorScheme,
            skin: SkinStore.shared.skin
        )
        HStack(spacing: DS.spacing.s) {
            ToolIcon(tool: tool, side: 26)
            Text(RowText.toolName(tool))
                .font(.subheadline.weight(.bold))
                .foregroundStyle(AppTheme.color(for: AITool(rawValue: tool)))
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if let onBrowser {
                Button(action: onBrowser) { Image(systemName: "globe") }
                    .buttonStyle(.borderless)
                    .help("Show or Hide Terminal Browser")
                    .accessibilityLabel("Show or Hide Terminal Browser")
            }
            if let onWorkers {
                Button(action: onWorkers) { Image(systemName: "person.2") }
                    .buttonStyle(.borderless)
                    .help("Show or Hide Subagents")
                    .accessibilityLabel("Show or Hide Subagents")
            }
        }
        .padding(.horizontal, DS.spacing.m)
        .padding(.vertical, DS.spacing.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            ZStack {
                Color(palette.background)
                AppTheme.color(for: AITool(rawValue: tool)).opacity(0.08)
            }
        }
        .modifier(TerminalColorScheme())
    }
}

/// Whether Servers… restarts the tool after saving a new selection.
enum ServersRestart: Equatable {
    case restart
    /// Saved only: the new servers apply when the tool next starts.
    case saveOnly

    static let notStartedMessage =
        "Codex can't restart a conversation before its first message. Any new servers apply when it next starts."

    /// Only Codex needs the rollout check: Claude starts with `--session-id` when it has no transcript.
    static func checksRollout(_ tool: String) -> Bool { tool == "codex" }

    /// `hasRollout` is nil when the check didn't run or failed: restart as usual rather than block.
    static func decide(tool: String, hasRollout: Bool?) -> ServersRestart {
        checksRollout(tool) && hasRollout == false ? .saveOnly : .restart
    }
}

private struct RestartRequest {
    let conversation: Conversation
    let chrome: ChromeChoice
    let search: Bool?
    let model: String?
    let effort: String?
    let message: String
}

private struct ActionFailure {
    let title: String
    let message: String
}

private enum FrameSheet: Identifiable {
    case settings(SettingsDestination)
    case hostEditor(HostEditorPrefill)
    case editHost(HostEntity)
    case review(Conversation)
    case earlierThreads(Conversation)

    var id: String {
        switch self {
        case let .review(conversation): "review-\(conversation.listKey)"
        case let .earlierThreads(conversation): "threads-\(conversation.listKey)"
        case let .settings(destination): "settings-\(destination)"
        case let .hostEditor(prefill): "host-\(prefill.id)"
        case let .editHost(host): "edit-host-\(host.id)"
        }
    }
}

/// An Add Agent sheet's subject, identified for `.sheet(item:)`.
private struct AddAgentSource: Identifiable {
    var source: Conversation
    var id: String { source.listKey }
}
