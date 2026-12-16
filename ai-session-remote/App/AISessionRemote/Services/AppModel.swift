import AISessionCore
import Foundation
import Observation
#if os(iOS)
import UIKit
#endif

/// What the Mac's selection may do with a todo's conversation, from the board and liveness.
enum AttachReadiness: Equatable {
    /// Its tmux session was listed alive: attach.
    case running
    /// Closed, gone, or never started: Start / Resume.
    case closed
    /// Its computer hasn't been listed yet, or not in the last `AppModel.listingMaxAge`: wait
    /// for a liveness refresh.
    case awaitingLiveness
    /// Its computer didn't answer, or the conversation changed after the listing: neither
    /// attach nor drop a terminal already attached.
    case unknown
}

/// Which sidebar section a conversation just arrived in.
enum AttentionKind: Hashable {
    case needsYou, review

    /// Banner body: never conversation text.
    var body: String {
        switch self {
        case .needsYou: return "Needs you"
        case .review: return "Ready for review"
        }
    }
}

/// An arrival alert: the todo title and "Needs you" or "Ready for review", never a status
/// message or any conversation text, so it matches what a push can carry.
struct WaitingAlert: Equatable {
    let todoId: String
    /// The conversation's `listKey`: Mac banners are per conversation.
    let conversationKey: String
    let sessionId: String
    let title: String
    let kind: AttentionKind
    var body: String { kind.body }
}

/// Where a conversation arriving in Needs you or To review goes. Tests inject it.
@MainActor
struct WaitingAlerts {
    /// Settings → Notifications ("notify.needsYou"): off, no banners and no buzz. Sounds and
    /// pulses don't depend on it.
    var isEnabled: () -> Bool
    /// The todo on screen while the app is active (`nil`: none).
    var frontmostTodoID: () -> String?
    /// Mac: only the conversation shown for that todo counts as on screen, so its siblings still
    /// signal. iPhone: the whole todo, as before.
    var onScreenPerConversation: Bool
    /// Posts a banner; `withSound` asks it to carry the arrival sound (so Focus silences it).
    /// Returns whether a banner did carry it.
    var post: (WaitingAlert, _ withSound: Bool) -> Bool
    /// The buzz instead of an alert for the conversation on screen.
    var feedback: () -> Void
    /// One sound per refresh with arrivals when no banner carried it (Mac; a no-op on iOS).
    var sound: (AttentionKind) -> Void
    /// After every refresh: remove delivered banners whose conversation left the section they
    /// announced (`listKey`s now in Needs you, in To review).
    var clearStale: (_ needsYou: Set<String>, _ review: Set<String>) -> Void
    /// After every refresh: the Needs you count for the Dock badge.
    var badge: (Int) -> Void

    /// The coordinator owns permission, push-vs-local dedup and the Mac rule; its presence is
    /// what `VisiblePresence` reported, cleared while the app is inactive.
    static var live: WaitingAlerts {
        WaitingAlerts(
            isEnabled: { NotificationCenterCoordinator.shared.isEnabled },
            frontmostTodoID: { NotificationCenterCoordinator.shared.visibleTodoId },
            onScreenPerConversation: PlatformSupport.isMac,
            post: { NotificationCenterCoordinator.shared.postAttention($0, withSound: $1) },
            feedback: { PlatformSupport.needsYouFeedback() },
            sound: { AttentionSound.play($0) },
            clearStale: { NotificationCenterCoordinator.shared.clearStaleAttention(needsYou: $0, review: $1) },
            badge: { DockBadge.apply(count: $0) }
        )
    }
}

/// App-level state shared by the whole UI: the hub store, which tmux sessions are really alive
/// on each computer, and the navigation selection. Created once in `AISessionRemoteApp`.
@MainActor
@Observable
final class AppModel {
    typealias TmuxListing = @Sendable (Computer) async throws -> Set<String>

    enum SidebarItem: Hashable {
        case needsYou, review, working, todos, computers, project(String), computer(String)
    }

    let shells = ShellWorkspace()

    let store: TodoHubStore
    /// computerID to its tmux session names. A computer that is absent is unknown (its hub
    /// status is kept).
    private(set) var liveTmux: [String: Set<String>] = [:]
    /// computerID to when the newest finished liveness refresh listed it, answered or not.
    /// Until then, and once that is older than `listingMaxAge`, the Mac's selection waits for a
    /// fresh listing before attaching.
    private(set) var livenessChecked: [String: Date] = [:]
    /// How old a listing may be for the selection to attach on it: a session started since, or
    /// one a reboot ended, only shows in a newer one.
    static let listingMaxAge: TimeInterval = 45
    /// Bumped when the newest liveness refresh ended without publishing (cancelled, or
    /// superseded by one that was then cancelled) and none is left running. Selections still
    /// waiting on liveness ask again on this, and only on this: re-asking while another
    /// refresh runs would supersede it, and two waiting frames would do that to each other
    /// forever.
    private(set) var livenessAbandoned = 0
    /// computerID to when its `liveTmux` entry was listed (when the listing was asked for).
    private(set) var listedAt: [String: Date] = [:]
    private struct MonitorCheck {
        var snapshot: StatusMonitorSnapshot?
        var failure: StatusFreshness.State
        var checkedAt: Date
    }
    private var monitorChecks: [String: MonitorCheck] = [:]
    private var lastStatusConfirmed: [String: Date] = [:]
    @ObservationIgnored private var checkingMonitors = false

    func statusFreshness(for conversation: Conversation, at date: Date) -> StatusFreshness {
        #if DEBUG
        if DemoFixtures.isEnabled { return .init(state: .live) }
        #endif
        guard conversation.tool == "claude" || conversation.tool == "codex",
              conversation.status != .closed else { return .init(state: .live) }
        let key = conversation.computer.id + ":" + conversation.tool + ":" + conversation.sessionId
        let last = lastStatusConfirmed[key]
        guard let check = monitorChecks[conversation.computer.id] else { return .init(state: .checking) }
        guard date.timeIntervalSince(check.checkedAt) < 60 else {
            return .init(state: .stale, lastConfirmedAt: last)
        }
        guard let snapshot = check.snapshot else { return .init(state: check.failure, lastConfirmedAt: last) }
        return .init(state: snapshot.confirmedAt(tool: conversation.tool, sessionID: conversation.sessionId) == nil ? .unavailable : .live,
                     lastConfirmedAt: last)
    }

    /// Lightweight heartbeat reads while a shell is active, independent of hub state changes.
    func refreshStatusMonitoring(hosts: [HostEntity]) async {
        guard !checkingMonitors, listTmuxOverride == nil else { return }
        #if DEBUG
        guard !DemoFixtures.isEnabled else { return }
        #endif
        checkingMonitors = true
        defer { checkingMonitors = false }
        let factory = SessionServiceFactory()
        var connections: [String: (service: SessionService, config: HostConnectionConfig)] = [:]
        for computer in store.computers {
            guard let host = HostLookup.host(for: computer, in: hosts),
                  let connection = try? factory.make(for: host) else {
                monitorChecks[computer.id] = MonitorCheck(snapshot: nil, failure: .unavailable, checkedAt: now())
                continue
            }
            connections[computer.id] = connection
        }
        await withTaskGroup(of: (String, StatusMonitorSnapshot?, StatusFreshness.State).self) { group in
            for (id, connection) in connections {
                group.addTask {
                    do { return (id, try await connection.service.statusMonitorSnapshot(config: connection.config), .live) }
                    catch SSHRemoteError.unreachable { return (id, nil, .offline) }
                    catch { return (id, nil, .unavailable) }
                }
            }
            for await (id, snapshot, failure) in group {
                guard !Task.isCancelled else { continue }
                applyStatusMonitorSnapshot(snapshot, computerID: id, failure: failure)
            }
        }
    }

    func applyStatusMonitorSnapshot(_ snapshot: StatusMonitorSnapshot?, computerID: String,
                                    failure: StatusFreshness.State = .unavailable) {
        monitorChecks[computerID] = MonitorCheck(snapshot: snapshot, failure: failure, checkedAt: now())
        for conversation in store.conversations.values where conversation.computer.id == computerID {
            if let confirmed = snapshot?.confirmedAt(tool: conversation.tool, sessionID: conversation.sessionId) {
                lastStatusConfirmed[computerID + ":" + conversation.tool + ":" + conversation.sessionId] = confirmed
            }
        }
    }
    /// Bumped when a conversation changed after its computer's listing and isn't in it (started
    /// or reported since). Each shell lists again on this (`.task(id:)`); the first value, 0,
    /// lists every computer, and later values list only the stale ones.
    private(set) var relistRequests = 0

    var sidebarSelection: SidebarItem?
    /// Automation mode: which list, and what fills the big pane. Kept while in Sessions mode, so
    /// switching back returns to the same place (an unsaved job form included).
    /// The Mac's window mode. The phone routes Today and Automation to their own tabs.
    var appMode: AppMode = .sessions
    var automationItem: AutomationItem = .jobs
    /// Automation → Ideas showing only this project (from a project page's ideas link).
    var automationIdeasProject: String?
    var automationJobs: JobsPaneTarget?
    var automationIdeas: IdeasPaneTarget?
    var automationRunID: String?
    /// Today mode: which list, and the reminder or person in the big pane ("new" for a form).
    var todayItem: TodayItem = .today
    var todaySelection: String?
    private(set) var todayNavigationRequest = 0
    /// Automation → Watchers: the issue in the big pane.
    var automationWatchIssue: String?
    /// The job form's draft and what it started from; dirty when they differ.
    var jobDraft: JobDraft?
    var jobDraftOriginal: JobDraft?
    /// A project page's "Ideas" link: Automation → Ideas, only that project.
    func openIdeas(projectId: String) {
        automationIdeasProject = projectId
        automationItem = .ideas
        automationIdeas = nil
        appMode = .automation
    }

    /// A day in Weekly's "From N daily updates": the project page opens with that day of its
    /// Updates section expanded and scrolled to. The section clears it once loaded.
    var updateDayRequest: UpdateDayRequest?

    struct UpdateDayRequest: Equatable {
        let projectId: String
        let day: String
    }

    var jobDraftIsDirty: Bool { jobDraft.map { $0.isDirty(comparedTo: jobDraftOriginal ?? JobDraft()) } ?? false }
    private(set) var sessionsTodoID: String?
    private var sessionsConversationID: String?
    var todayTodoID: String?
    private var todayConversationID: String?
    private var popOutConversationIDs: [String: String] = [:]

    /// Today and Sessions share the conversation column and keep independent selections.
    var selectedTodoID: String? {
        get { appMode == .today ? todayTodoID : sessionsTodoID }
        set {
            if appMode == .today { todayTodoID = newValue }
            else { sessionsTodoID = newValue }
        }
    }

    var selectedConversationID: String? {
        get { appMode == .today ? todayConversationID : sessionsConversationID }
        set {
            if appMode == .today { todayConversationID = newValue }
            else { sessionsConversationID = newValue }
        }
    }

    func conversationKey(forTodo id: String) -> String? {
        if appMode == .today, todayTodoID == id { return todayConversationID }
        if sessionsTodoID == id { return sessionsConversationID }
        if todayTodoID == id { return todayConversationID }
        if let key = popOutConversationIDs[id] { return key }
        guard let key = selectedConversationID,
              store.conversations(forTodo: id).contains(where: { $0.listKey == key }) else { return nil }
        return key
    }

    func selectConversation(_ key: String, forTodo id: String) {
        if id == selectedTodoID {
            selectedConversationID = key
        } else if id == todayTodoID {
            todayConversationID = key
        } else if id == sessionsTodoID {
            sessionsConversationID = key
        } else if poppedOut.contains(id) {
            popOutConversationIDs[id] = key
        }
    }

    func closeConversationWindow(forTodo id: String) {
        poppedOut.remove(id)
        popOutConversationIDs.removeValue(forKey: id)
    }

    var showsTodayConversation: Bool {
        appMode == .today && (todayItem == .today || todayItem == .todaysTodos) && todayTodoID != nil
    }

    func clearConversationSelection(forTodo id: String) {
        popOutConversationIDs.removeValue(forKey: id)
        if sessionsTodoID == id {
            sessionsTodoID = nil
            sessionsConversationID = nil
        }
        if todayTodoID == id {
            todayTodoID = nil
            todayConversationID = nil
        }
    }
    /// The project shown in the detail column while the sidebar is on Projects.
    var selectedProjectID: String?
    var poppedOut: Set<String> = []
    /// Set by notification taps and the palette.
    var pendingOpenTodoID: String?
    /// The Home-screen "New Todo" quick action: show the Todos list and focus quick-add.
    /// The quick-add field clears it once focused.
    var quickAddFocusRequested = false
    /// The ⌘K palette is open: terminals don't take keyboard focus by themselves meanwhile (on
    /// connect, or when a waiting conversation opens), so typing stays in its search field.
    var isPaletteOpen = false
    /// Asks the frame showing a todo to put keyboard focus back in its connected terminal.
    private(set) var terminalFocusRequest: TerminalFocusRequest?

    struct TerminalFocusRequest: Equatable {
        let todoID: String
        /// Makes each ask a change, even for the same todo.
        let serial: Int
    }

    /// Whether a terminal may take keyboard focus by itself now.
    var allowsTerminalAutoFocus: Bool { !isPaletteOpen && (appMode == .sessions || showsTodayConversation) }

    func requestTerminalFocus(todoID: String) {
        terminalFocusRequest = TerminalFocusRequest(todoID: todoID, serial: (terminalFocusRequest?.serial ?? 0) + 1)
    }

    /// Replaces the SSH listing; tests inject it. Production builds it from the hosts.
    private let listTmuxOverride: TmuxListing?
    private let alerts: WaitingAlerts
    /// Conversation statuses (by `listKey`) at the last refresh (`nil` until the first one after launch or a
    /// reconnect): the baseline for "turned waiting" alerts.
    private var lastStatuses: [String: ConversationStatus]?
    /// Conversation `listKey` → how many times it arrived in Needs you / To review; rows pulse when it changes.
    private(set) var rowPulses: [String: Int] = [:]
    /// Section → arrivals into it; the sidebar row pulses when it changes.
    private(set) var sectionPulses: [AttentionKind: Int] = [:]
    /// Conversation `listKey` → when it last arrived, so a row that appears right after (it moved lists) pulses.
    private(set) var rowPulseDates: [String: Date] = [:]
    /// The time of a liveness listing; tests fix it.
    private let now: () -> Date
    /// Incremented per refresh; only the latest, uncancelled one may publish its result.
    private var livenessGeneration = 0
    /// The generation whose result is in `liveTmux` (0: none yet).
    private var publishedLivenessGeneration = 0
    private var livenessRefreshesRunning = 0
    /// The first load and the start of live updates, owned by the model rather than by the
    /// view that asked first: that view going away (an iPad shell swap at launch, a restored
    /// pop-out window closed) must not cancel it.
    private var firstLoad: Task<Void, Never>?
    /// The conversation changes (todo, created, status time) a relist was already asked for.
    @ObservationIgnored private var relistedFor: Set<String> = []
    /// A stale listing that failed, asked again after `staleRetryDelay`. One at a time.
    @ObservationIgnored private var staleRetry: Task<Void, Never>?
    /// How long a failed stale listing waits before the shell asks again.
    var staleRetryDelay: Duration = .seconds(2)
    /// Numbers listings in the order they were asked for. Wall-clock times can tie.
    @ObservationIgnored private var nextListingOrder = 0
    /// computerID to the order of the listing its `liveTmux` entry came from. A listing asked
    /// for earlier never replaces it, whichever finishes last.
    @ObservationIgnored private var listingOrder: [String: Int] = [:]
    /// A single-computer listing that got no answer, asked once more after `staleRetryDelay`.
    @ObservationIgnored private var computerRetries: [String: Task<Void, Never>] = [:]
    /// One board for the current inputs. Reads in one turn return this instance.
    @ObservationIgnored private var cachedBoard: ConversationBoard?
    @ObservationIgnored private var cachedBoardInputs: BoardInputs?

    /// Todos, conversations and the listings the cached board was built from.
    private struct BoardInputs: Equatable {
        var todos: [Todo]
        var conversations: [String: Conversation]
        var liveTmux: [String: Set<String>]
        var listedAt: [String: Date]
    }

    var board: ConversationBoard {
        let inputs = BoardInputs(todos: store.todos, conversations: store.conversations, liveTmux: liveTmux,
                                 listedAt: listedAt)
        if let cachedBoard, cachedBoardInputs == inputs { return cachedBoard }
        let built = ConversationBoard(todos: inputs.todos, conversations: inputs.conversations,
                                      liveTmux: inputs.liveTmux, listedAt: inputs.listedAt)
        cachedBoard = built
        cachedBoardInputs = inputs
        return built
    }

    #if DEBUG
    init(store: TodoHubStore? = nil, demo: Bool = DemoFixtures.isEnabled, listTmux: TmuxListing? = nil,
         alerts: WaitingAlerts? = nil, now: @escaping () -> Date = Date.init) {
        // A demo never reads (or shows) the real offline cache.
        let store = store ?? TodoHubStore(cache: demo ? TodoHubStore.scratchCache() : TodoHubStore.defaultCache())
        self.store = store
        self.listTmuxOverride = listTmux
        self.alerts = alerts ?? .live
        self.now = now
        observeRefreshes()
        if demo {
            store.seedForDemo(
                todos: DemoFixtures.todos, conversations: DemoFixtures.conversations,
                computers: DemoFixtures.computers,
                projects: DemoFixtures.demoProjects + DemoFixtures.addSheetProjects
            )
            // Demo data never lists tmux: its running conversations count as alive.
            for computer in DemoFixtures.computers {
                liveTmux[computer.id] = Set(DemoFixtures.conversations
                    .filter { $0.computer.id == computer.id && $0.status != .closed }
                    .map(\.tmuxName))
            }
            // Never stale: demo launches don't list.
            livenessChecked = Dictionary(uniqueKeysWithValues: DemoFixtures.computers.map { ($0.id, Date.distantFuture) })
        } else if ProcessInfo.processInfo.arguments.contains("-demoProjects") {
            // Screenshots of Projects: canned hub data, no hub contacted.
            store.loadDemo(.sample)
        }
        watchForRelist()
    }
    #else
    init(store: TodoHubStore? = nil, listTmux: TmuxListing? = nil, alerts: WaitingAlerts? = nil) {
        let store = store ?? TodoHubStore()
        self.store = store
        self.listTmuxOverride = listTmux
        self.alerts = alerts ?? .live
        self.now = Date.init
        observeRefreshes()
        watchForRelist()
    }
    #endif

    // MARK: Arrivals in Needs you / To review

    private func observeRefreshes() {
        store.onRefresh = { [weak self] fetched in self?.announceArrivals(fetched) }
    }

    /// The one place a conversation arriving in Needs you (turned `waiting`) or To review
    /// (finished a turn and shows in `board.review`) is announced: a pulse, one sound per
    /// refresh, and an alert through the coordinator; only a buzz for the conversation on
    /// screen in the active app. Baseline refreshes record statuses and announce nothing.
    private func announceArrivals(_ fetched: TodoHubStore.Fetched) {
        let previous = fetched.isBaseline ? nil : lastStatuses
        let snapshot = StatusTransitions.snapshot(fetched.conversations)
        lastStatuses = snapshot
        let board = board
        let needsYou = Set(board.needsYou.map(\.listKey))
        let inReview = Set(board.review.map(\.listKey))
        alerts.badge(board.needsYou.count)
        alerts.clearStale(needsYou, inReview)
        prunePulses(keeping: Set(snapshot.keys))

        #if os(iOS)
        LiveActivityManager.shared.sync(conversations: fetched.conversations, todos: fetched.todos, projects: store.projects)
        #endif

        // Only what the board shows in the section: a waiting conversation whose tmux session
        // is gone is Closed, a done todo or a paused run isn't To review.
        let waiting = StatusTransitions.newlyWaiting(previous: previous, current: fetched.conversations)
            .filter { needsYou.contains($0.listKey) }
        let finished = StatusTransitions.newlyFinished(previous: previous, current: fetched.conversations)
            .filter { inReview.contains($0.listKey) }
        let arrivals = waiting.map { ($0, AttentionKind.needsYou) } + finished.map { ($0, AttentionKind.review) }
        guard !arrivals.isEmpty else { return }

        let frontmost = alerts.frontmostTodoID()
        let shownKey = frontmost.flatMap { store.displayed(forTodo: $0, selectedKey: conversationKey(forTodo: $0))?.listKey }
        func isOnScreen(_ conversation: Conversation) -> Bool {
            guard conversation.todoId == frontmost else { return false }
            guard alerts.onScreenPerConversation, let shownKey else { return true }
            return conversation.listKey == shownKey
        }
        let enabled = alerts.isEnabled()
        let signalled = arrivals.filter { conversation, kind in
            guard isOnScreen(conversation) else { return true }
            if enabled, kind == .needsYou { alerts.feedback() }
            return false
        }
        guard !signalled.isEmpty else { return }
        let loudest: AttentionKind = signalled.contains { $0.1 == .needsYou } ? .needsYou : .review
        var soundCarried = false
        for (conversation, kind) in signalled {
            rowPulses[conversation.listKey, default: 0] += 1
            rowPulseDates[conversation.listKey] = now()
            sectionPulses[kind, default: 0] += 1
            guard enabled else { continue }
            let alert = WaitingAlert(
                todoId: conversation.todoId,
                conversationKey: conversation.listKey,
                sessionId: conversation.sessionId,
                title: fetched.todos.first { $0.id == conversation.todoId }?.title ?? "Conversation",
                kind: kind
            )
            if alerts.post(alert, !soundCarried && kind == loudest) { soundCarried = true }
        }
        if !soundCarried { alerts.sound(loudest) }
    }

    /// Drops pulse bookkeeping for conversations the hub no longer lists.
    private func prunePulses(keeping keys: Set<String>) {
        if rowPulses.keys.contains(where: { !keys.contains($0) }) {
            rowPulses = rowPulses.filter { keys.contains($0.key) }
        }
        if rowPulseDates.keys.contains(where: { !keys.contains($0) }) {
            rowPulseDates = rowPulseDates.filter { keys.contains($0.key) }
        }
    }

    /// Whether the todo server is set up. Demo launches always are.
    var isConfigured: Bool {
        #if DEBUG
        if DemoFixtures.isEnabled { return true }
        #endif
        return store.isConfigured
    }

    /// The first load, then live updates. Idempotent: each shell calls it, and so does a pop-out
    /// window restored without the main window. Demo launches never touch the network.
    func startSync() async {
        #if DEBUG
        if DemoFixtures.isEnabled || store.demo != nil { return }
        #endif
        guard store.isConfigured else { return }
        if firstLoad == nil {
            let store = store
            firstLoad = Task {
                await store.refresh()
                store.startLiveUpdates()
            }
        }
        await firstLoad?.value
    }

    // MARK: Listing again

    /// Follows the board for conversations newer than their computer's listing.
    private func watchForRelist() {
        let stale = withObservationTracking {
            Set(board.newerThanListing.map(Self.relistKey))
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.watchForRelist() }
        }
        let fresh = stale.subtracting(relistedFor)
        // Only what is still stale: a relisted conversation drops out, and the set stays small.
        relistedFor = relistedFor.intersection(stale).union(fresh)
        if !fresh.isEmpty {
            staleRetry?.cancel()
            staleRetry = nil
            relistRequests += 1
        }
    }

    private static func relistKey(_ conversation: Conversation) -> String {
        "\(conversation.todoId)|\(conversation.createdAt)|\(conversation.statusUpdatedAt ?? "")"
    }

    /// `UIApplicationShortcutItems` type of the Home-screen "New Todo" quick action.
    static let newTodoShortcutType = "com.aisessionremote.newTodo"

    func openToday() {
        guard !store.todayAccessDenied else { return }
        if appMode == .today { Task { await store.loadToday() } }
        todayItem = .today
        todaySelection = nil
        todayNavigationRequest += 1
        appMode = .today
    }

    /// Routes notification taps (`pendingOpenTodoID`) and the Home-screen quick action
    /// (`quickAddFocusRequested`) into the shells. The main window calls it; repeating is
    /// harmless. Setting the hooks replays a tap or quick action that launched the app.
    func installSystemEntryPoints() {
        NotificationCenterCoordinator.shared.onOpenTodo = { [weak self] todoId in
            Task { await self?.openFromNotification(todoId) }
        }
        NotificationCenterCoordinator.shared.onOpenToday = { [weak self] in
            self?.openToday()
        }
        NotificationCenterCoordinator.shared.onReminderChanged = { [weak self] in
            Task { await self?.store.loadToday() }
        }
        #if os(iOS)
        AppDelegate.onShortcutItem = { [weak self] item in
            guard item.type == Self.newTodoShortcutType else { return false }
            MainActor.assumeIsolated { self?.quickAddFocusRequested = true }
            return true
        }
        #endif
    }

    /// A tapped "needs you" notification: open that todo's conversation, loading the todos
    /// first if it isn't known yet.
    func openFromNotification(_ todoId: String) async {
        if !store.todos.contains(where: { $0.id == todoId }) {
            await store.refresh()
        }
        guard store.todos.contains(where: { $0.id == todoId }) else { return }
        pendingOpenTodoID = todoId
    }

    /// Which computers `refreshLiveness` lists. Every scope applies its answers per computer,
    /// and only over a listing asked for earlier (see `listingOrder`).
    enum LivenessScope: Sendable {
        /// Every hub computer. Only the newest full pass applies; a computer that does not
        /// answer is checked and absent.
        case full
        /// Computers with a conversation in `board.newerThanListing`. Nothing stale: return
        /// without listing or a new generation. A computer that does not answer keeps its
        /// names, is not checked, and is asked again after `staleRetryDelay`.
        case stale
        /// One computer: what a selection waiting on liveness asks for, so it waits on that
        /// computer alone, not the slowest one. One that does not answer is checked and absent,
        /// as in a full pass, and asked once more after `staleRetryDelay`.
        case computer(String)
    }

    /// One pass's answers. `failuresAreChecked`: a computer that did not answer counts as
    /// listed with nothing (full, computer) rather than unchecked with its old names (stale).
    private struct Listing {
        var result: [String: Set<String>]
        var targets: [Computer]
        var askedAt: Date
        var order: Int
        var failuresAreChecked: Bool
    }

    /// Lists tmux sessions on hub computers, in parallel. A computer with no matching host
    /// counts as one that did not answer.
    func refreshLiveness(hosts: [HostEntity], scope: LivenessScope = .full) async {
        await refreshLiveness(hosts: hosts, scope: scope, isRetry: false)
    }

    private func refreshLiveness(hosts: [HostEntity], scope: LivenessScope, isRetry: Bool) async {
        #if DEBUG
        // Demo data never touches the network; keep the seeded statuses.
        if DemoFixtures.isEnabled && listTmuxOverride == nil { return }
        #endif
        let computers = store.computers
        let targets: [Computer]
        var isFull = false
        var isStale = false
        switch scope {
        case .full:
            targets = computers
            isFull = true
        case .stale:
            let staleIDs = Set(board.newerThanListing.map(\.computer.id))
            targets = computers.filter { staleIDs.contains($0.id) }
            isStale = true
        case let .computer(id):
            targets = computers.filter { $0.id == id }
        }
        // Nothing to list, or no host saved yet (SwiftData still loading): every listing would
        // fail and, for a full or computer pass, stamp the computers checked. The shell task id
        // includes computers and hosts, so this runs again when they arrive. A test double may
        // list with an empty host array. Before any generation change, so an empty pass never
        // supersedes one in flight or marks it abandoned.
        if targets.isEmpty { return }
        if !isStale, listTmuxOverride == nil, hosts.isEmpty { return }

        // Only a full pass takes a generation: the newest one supersedes older full passes.
        if isFull { livenessGeneration += 1 }
        let generation = livenessGeneration
        livenessRefreshesRunning += 1
        defer {
            livenessRefreshesRunning -= 1
            if livenessRefreshesRunning == 0, publishedLivenessGeneration != livenessGeneration {
                livenessAbandoned += 1
            }
        }
        // Anything that changed after this moment may be missing from the listing.
        let askedAt = now()
        nextListingOrder += 1
        let order = nextListingOrder
        let listTmux = listTmuxOverride ?? Self.sshListing(hosts: hosts, computers: targets)
        var result: [String: Set<String>] = [:]
        await withTaskGroup(of: (String, Set<String>?).self) { group in
            for computer in targets {
                group.addTask { (computer.id, try? await listTmux(computer)) }
            }
            for await (id, names) in group {
                if let names { result[id] = names }
            }
        }
        guard !Task.isCancelled else { return }
        if isFull {
            guard generation == livenessGeneration else { return }
            publishedLivenessGeneration = generation
        }
        apply(Listing(result: result, targets: targets, askedAt: askedAt, order: order,
                      failuresAreChecked: !isStale))
        if isFull {
            // Computers the hub no longer has.
            let ids = Set(computers.map(\.id))
            liveTmux = liveTmux.filter { ids.contains($0.key) }
            listedAt = listedAt.filter { ids.contains($0.key) }
            livenessChecked = livenessChecked.filter { ids.contains($0.key) }
            listingOrder = listingOrder.filter { ids.contains($0.key) }
        }
        let failed = Set(targets.lazy.filter { result[$0.id] == nil }.map(\.id))
        switch scope {
        case .full:
            break
        case .stale:
            if !failed.isEmpty { scheduleStaleRetry(failedComputers: failed) }
        case let .computer(id):
            if failed.contains(id), !isRetry { scheduleComputerRetry(id, hosts: hosts) }
        }
    }

    /// Applies a listing computer by computer, skipping any computer whose listing held was
    /// asked for later (a pass that started after this one and finished first).
    private func apply(_ listing: Listing) {
        var sessions = liveTmux
        var listed = listedAt
        var checked = livenessChecked
        var orders = listingOrder
        for computer in listing.targets {
            let id = computer.id
            if let current = orders[id], current > listing.order { continue }
            if let names = listing.result[id] {
                sessions[id] = names
            } else if listing.failuresAreChecked {
                // Checked and unknown; the stamp lets a conversation that starts afterwards
                // show as stale, so the next pass can clear it.
                sessions.removeValue(forKey: id)
            } else {
                // A failed pass is not a check. Leaving the old stamp would make a conversation
                // that started since then `.unknown` (Start) instead of waiting for the retry.
                checked.removeValue(forKey: id)
                continue
            }
            listed[id] = listing.askedAt
            checked[id] = listing.askedAt
            orders[id] = listing.order
        }
        listingOrder = orders
        if sessions != liveTmux { liveTmux = sessions }
        if listed != listedAt { listedAt = listed }
        if checked != livenessChecked { livenessChecked = checked }
    }

    /// A flaky link should not leave the selection on Start / Resume for `listingMaxAge`:
    /// one more try, a moment later.
    private func scheduleComputerRetry(_ id: String, hosts: [HostEntity]) {
        computerRetries[id]?.cancel()
        let delay = staleRetryDelay
        computerRetries[id] = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            self.computerRetries[id] = nil
            await self.refreshLiveness(hosts: hosts, scope: .computer(id), isRetry: true)
        }
    }

    /// Shell task identity. A pass that starts before computers or hosts exist changes this
    /// when they arrive, so the listing runs again instead of keeping the empty result.
    func automaticLivenessID(hostIDs: [UUID]) -> String {
        let computers = store.computers.map(\.id).sorted().joined(separator: ",")
        let hosts = hostIDs.map(\.uuidString).sorted().joined(separator: ",")
        return "\(relistRequests)|\(computers)|\(hosts)"
    }

    /// The shell asks once per change. A failed computer is forgotten, then asked again after
    /// `staleRetryDelay`, so a throw does not leave the conversation unconfirmed.
    private func scheduleStaleRetry(failedComputers: Set<String>) {
        let keys = Set(board.newerThanListing.filter { failedComputers.contains($0.computer.id) }.map(Self.relistKey))
        guard !keys.isEmpty else { return }
        relistedFor.subtract(keys)
        staleRetry?.cancel()
        let delay = staleRetryDelay
        staleRetry = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            self.staleRetry = nil
            let still = Set(self.board.newerThanListing.map(Self.relistKey)).subtracting(self.relistedFor)
            guard !still.isEmpty else { return }
            self.relistRequests += 1
        }
    }

    /// Lists the computer of the todo's displayed conversation, the one `attachReadiness`
    /// judges, or every computer when it has none.
    func refreshLiveness(forTodo id: String, hosts: [HostEntity]) async {
        let computerID = store.displayed(forTodo: id, selectedKey: conversationKey(forTodo: id))?.computer.id
        await refreshLiveness(hosts: hosts, scope: computerID.map(LivenessScope.computer) ?? .full)
    }

    /// Whether the Mac's selection may attach to this todo's conversation. Attaching runs
    /// `ai-todo-open`, which recreates a dead tmux session, so it needs the session seen alive.
    func attachReadiness(forTodo id: String) -> AttachReadiness {
        guard let conversation = store.displayed(forTodo: id, selectedKey: conversationKey(forTodo: id)),
              let status = board.status(forTodo: id), status != .closed else { return .closed }
        let computerID = conversation.computer.id
        let refreshable = store.computers.contains { $0.id == computerID }
        // Never listed, or listed too long ago (a reboot since would have ended the session,
        // and the hub would still say busy): wait for a fresh listing.
        if refreshable {
            guard let checked = livenessChecked[computerID],
                  now().timeIntervalSince(checked) <= Self.listingMaxAge else { return .awaitingLiveness }
        }
        guard let names = liveTmux[computerID] else { return .unknown }
        // Missing from the listing yet not closed: it changed after the listing, which the
        // board's relist request is refreshing. Neither attach nor drop a terminal meanwhile.
        return names.contains(conversation.tmuxName) ? .running : .unknown
    }

    /// HostEntity is a SwiftData model, so resolve each computer's connection on the main actor
    /// up front; the returned closure only touches Sendable values.
    private static func sshListing(hosts: [HostEntity], computers: [Computer]) -> TmuxListing {
        struct NoConnection: Error {}
        let factory = SessionServiceFactory()
        var connections: [String: (service: SessionService, config: HostConnectionConfig)] = [:]
        for computer in computers {
            guard let host = HostLookup.host(for: computer, in: hosts),
                  let made = try? factory.make(for: host) else { continue }
            connections[computer.id] = made
        }
        return { computer in
            guard let connection = connections[computer.id] else { throw NoConnection() }
            let sessions = try await connection.service.listSessions(config: connection.config)
            return Set((sessions.ai + sessions.other).map(\.tmuxName))
        }
    }
}
