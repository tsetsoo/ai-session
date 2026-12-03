import AISessionCore
import SwiftData
import SwiftUI

/// Conversations across all computers, filtered to Needs you, To review, Working or All. Tapping one calls
/// `onOpen` with its todo; the caller owns navigation. Given a `selection` (the Mac list column)
/// rows select by todo id instead, and the sidebar picks the filter.
struct ConversationListView: View {
    enum Filter: Hashable, CaseIterable {
        case needsYou, review, working, all

        static func initial(counts: [Int]) -> Filter {
            zip(allCases, counts).first { $0.1 > 0 }?.0 ?? .review
        }

        func todoCount(_ board: ConversationBoard, hiddenTodoIDs: Set<String>) -> Int {
            Set(conversations(board).map(\.todoId)).subtracting(hiddenTodoIDs).count
        }

        func conversations(_ board: ConversationBoard) -> [Conversation] {
            let conversations: [Conversation]
            switch self {
            case .needsYou: conversations = board.needsYou
            case .review: conversations = board.review
            case .working: conversations = board.working
            case .all: conversations = board.all
            }
            #if os(macOS)
            return board.activeFirst(conversations)
            #else
            return conversations
            #endif
        }
    }

    @Binding var filter: Filter
    let onOpen: (Todo) -> Void
    private let showsFilterPicker: Bool
    /// ⌘1–⌘9 next to the first nine conversations of the filter.
    private let showsShortcuts: Bool
    private let query: String
    private let selection: Binding<String?>?

    @Environment(AppModel.self) private var model
    @Query(sort: \HostEntity.displayName) private var hosts: [HostEntity]
    @State private var actions = ConversationRowActions()
    @AppStorage("showScheduledTodos") private var showScheduled = true

    init(filter: Binding<Filter>, showsFilterPicker: Bool = true, showsShortcuts: Bool = false,
         query: String = "", selection: Binding<String?>? = nil, onOpen: @escaping (Todo) -> Void) {
        _filter = filter
        self.showsFilterPicker = showsFilterPicker
        self.showsShortcuts = showsShortcuts
        self.query = query
        self.selection = selection
        self.onOpen = onOpen
    }

    private var store: TodoHubStore { model.store }

    var body: some View {
        let board = model.board
        let todos = Dictionary(store.todos.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let filtered = filter.conversations(board)
        let conversations = filtered.filter { conversation in
            let todo = todos[conversation.todoId]
            if !showScheduled, todo?.scheduledJobId != nil { return false }
            return ListSearch.matches(query, todo?.title,
                                      RowText.conversationSearchText(conversation),
                                      conversation.statusMessage)
        }
        let shortcuts: [String: Int] = showsShortcuts
            ? Dictionary(uniqueKeysWithValues: filtered.prefix(9).enumerated().map { ($1.listKey, $0 + 1) })
            : [:]
        let active = conversations.filter { board.workStatus(of: $0) == .active }
        SelectableList(selection: selection) {
            ListStatusBanner(store: store)
            if showsFilterPicker {
                Section {
                    filterPicker(board: board, hiddenTodoIDs: showScheduled ? [] : Set(store.todos.filter { $0.scheduledJobId != nil }.map(\.id)))
                }
                .skinnedRows()
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            }
            // Keep the section in place as the filter becomes empty and fills again.
            // Replacing whole sections lets the Mac List reuse a header's cached height
            // for a conversation, clipping its computer and status lines.
            Section {
                #if os(macOS)
                if active.isEmpty {
                    TodoHoldDropArea(store: store, status: .active)
                }
                #endif
                if conversations.isEmpty {
                    Group {
                        if filtered.isEmpty && !store.hasLoadedOnce {
                            // Before the first sync "Nothing needs you" would be a guess.
                            ProgressView()
                                .frame(maxWidth: .infinity, minHeight: DS.rowMinHeight)
                        } else if filtered.isEmpty {
                            emptyState
                        } else {
                            ContentUnavailableView.search(text: query)
                        }
                    }
                    .listRowBackground(Color.clear)
                } else {
                    ForEach(active, id: \.listKey) { conversation in
                        row(conversation, todo: todos[conversation.todoId], board: board,
                            shortcut: shortcuts[conversation.listKey])
                    }
                }
            } header: {
                #if os(macOS)
                Text("Active").textCase(nil)
                    .todoStatusDropTarget(store: store, status: .active)
                #endif
            } footer: {
                #if os(iOS)
                if !conversations.isEmpty {
                    Text("Swipe left to close or delete. Swipe right to copy the resume command.")
                }
                #endif
            }
            .skinnedRows()
            ForEach([TodoWorkStatus.waiting, .onHold], id: \.self) { status in
                let items = conversations.filter { board.workStatus(of: $0) == status }
                if showsWorkStatusSection(hasItems: !items.isEmpty) {
                    Section {
                        #if os(macOS)
                        if items.isEmpty {
                            TodoHoldDropArea(store: store, status: status)
                        }
                        #endif
                        ForEach(items, id: \.listKey) { conversation in
                            row(conversation, todo: todos[conversation.todoId], board: board,
                                shortcut: shortcuts[conversation.listKey])
                        }
                    } header: {
                        Text("\(status.label) (\(items.count))").textCase(nil)
                            .todoStatusDropTarget(store: store, status: status)
                    }
                    .skinnedRows()
                }
            }
        }
        .listStyle(.insetGrouped)
        .refreshable {
            // Background: a failure shows in the banner, not in the shell's Todos alert.
            await store.refresh(trigger: .background)
            await model.refreshLiveness(hosts: hosts)
        }
        .conversationActions(actions, store: store, hosts: hosts)
    }

    private func filterPicker(board: ConversationBoard, hiddenTodoIDs: Set<String>) -> some View {
        func label(_ title: String, _ status: Filter) -> Text {
            Text("\(title) \(status.todoCount(board, hiddenTodoIDs: hiddenTodoIDs))")
        }
        return Picker("Show", selection: $filter) {
            label("Needs you", .needsYou).tag(Filter.needsYou)
            label("To review", .review).tag(Filter.review)
            label("Working", .working).tag(Filter.working)
            label("All", .all).tag(Filter.all)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }

    /// The row's Resume while its usage limit's reset is offered (and the hub is reachable).
    private func resumeAction(_ conversation: Conversation) -> (() -> Void)? {
        guard conversation.paused?.offer == true, !store.isOffline else { return nil }
        return { actions.resumeAfterLimit(conversation, store: store, hosts: hosts) }
    }

    private func row(_ conversation: Conversation, todo: Todo?, board: ConversationBoard,
                     shortcut: Int?) -> some View {
        let status = board.status(of: conversation)
        let open: (() -> Void)? = todo.map { todo in
            {
                model.selectedConversationID = conversation.listKey
                onOpen(todo)
            }
        }
        return ConversationRow(
            title: RowText.conversationTitle(todoTitle: todo?.title ?? "Conversation", label: conversation.label),

            conversation: conversation,
            status: status,
            isBusy: actions.inFlight.contains(conversation.listKey),
            onDone: todo.flatMap { todo in
                todo.completed || store.isOffline ? nil : { Task { await store.toggle(todo) } }
            },
            shortcut: shortcut,
            onResume: resumeAction(conversation),
            review: store.reviewSummaries[conversation.listKey]
        )
        .attentionPulse(serial: model.rowPulses[conversation.listKey], at: model.rowPulseDates[conversation.listKey],
                        tint: (status == .needsYou ? AttentionKind.needsYou : .review).pulseTint)
        .tag(conversation.listKey)
        .listRowBackground(selection == nil ? DS.rowBackground(selected: false) : nil)
        .rowTap(selection == nil ? open : nil)
        .conversationRowMenu(conversation, todo: todo, isRunning: status != .closed, actions: actions,
                             store: store, hosts: hosts, open: open)
        .todoDragSource(todo, store: store)
        .todoStatusDropTarget(store: store, status: todo?.workStatus ?? .active)
    }

    @ViewBuilder private var emptyState: some View {
        switch filter {
        case .needsYou:
            ContentUnavailableView("Nothing needs you", systemImage: "checkmark.circle")
        case .review:
            ContentUnavailableView("Nothing to review", systemImage: "checkmark.circle")
        case .working:
            ContentUnavailableView {
                Label("Nothing working", systemImage: "bolt")
            } description: {
                Text("Open a todo to start a conversation.")
            }
        case .all:
            ContentUnavailableView {
                Label("No conversations yet", systemImage: "bubble.left.and.bubble.right")
            } description: {
                Text("Open a todo to start one.")
            }
        }
    }
}

#if DEBUG
private struct ConversationListPreview: View {
    @State private var filter = ConversationListView.Filter.needsYou

    var body: some View {
        NavigationStack {
            ConversationListView(filter: $filter) { _ in }
                .navigationTitle("Conversations")
        }
    }
}

#Preview("Conversations") {
    ConversationListPreview()
        .environment(AppModel(demo: true))
        .modelContainer(for: HostEntity.self, inMemory: true)
}
#endif
