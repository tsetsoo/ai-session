#if os(iOS)
import AISessionCore
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The terminal stays mounted and connected while the transcript is read. Switching modes
/// neither reattaches tmux nor loses a draft, scroll position, or the terminal's paste mode.
struct PhoneConversationView<TerminalContent: View>: View {
    let conversation: Conversation
    let config: HostConnectionConfig
    let store: TodoHubStore
    let terminal: TerminalHandle
    let inputDestination: String
    let isFrontmost: Bool
    let status: ConversationStatus?
    /// The running chats, and sending to one of them, for Voice Mode.
    var voiceChats: () -> [VoiceChat] = { [] }
    var onRelay: (VoiceChat, String) async -> RelayResult = { _, _ in .failed }
    /// How the running chats are doing; nil while the hub can't be reached.
    var chatStates: () -> [ChatNews.Entry]? = { nil }
    @Binding var showsChat: Bool
    @ViewBuilder let terminalContent: () -> TerminalContent

    @Environment(\.scenePhase) private var scenePhase
    @State private var messages: [ConversationMessage] = []
    /// Work this conversation delegated, shown as cards where it started.
    @State private var workers: [DelegatedWorker] = []
    @State private var workersFetchedAt: Date?
    @State private var openWorker: DelegatedWorker?
    @State private var draft = ""
    @State private var loadError: String?
    @State private var refreshAttempt = 0
    @State private var choosingPhotos = false
    @State private var sendError: String?
    @State private var isLoading = true
    @State private var isSending = false
    @State private var sendTask: Task<Void, Never>?
    @State private var follow = ChatFollow()
    @State private var pending: [PendingSend] = []
    @State private var notes: [AnsweredNote] = []
    @State private var reviewedOnOpen = false
    @State private var composing = false
    @State private var draftEditor = ChatDraftEditorHandle()
    @State private var composerMode = ChatComposerMode.normal
    /// The last option tapped found a different question on screen.
    @State private var promptChanged = false
    /// How many of the newest items the chat draws; "Show earlier messages" raises it.
    @State private var windowLimit = ChatTimeline.windowSize
    /// Pasted photos on their way to the computer.
    @State private var photoUploads = PhotoUploads()
    @State private var fileAttachments = FileAttachments()
    /// Paths of photos on the computer whose message hasn't been sent yet.
    @State private var uploadedPhotos: [String] = []

    private var attachmentsUploading: Bool { photoUploads.isUploading || fileAttachments.isUploading }
    private var needsApproval: Bool { status == .waiting }
    /// The question on screen, read from the live terminal behind the chat.
    private var prompt: TerminalPrompt? { showsChat ? terminal.prompt : nil }
    /// Waiting on something the app can't read: show the bottom of the terminal instead.
    private var showsFallback: Bool { showsChat && prompt == nil && needsApproval }
    private var isBusy: Bool { status == .busy }
    /// Voice Mode keeps the app running with the screen locked, so replies keep coming in then.
    private var shouldPoll: Bool { showsChat && isFrontmost && (scenePhase == .active || VoiceConversation.shared.isOn) }
    private var pollID: String? {
        guard shouldPoll else { return nil }
        return "\(conversation.id):\(conversation.sessionId):\(conversation.statusRevision):\(status?.rawValue ?? ""):\(terminal.isConnected):\(refreshAttempt)"
    }
    private var items: [ChatItem] { ChatTimeline.items(entries: messages, pending: pending, notes: notes, workers: shownWorkers) }
    /// The transcripts' workers with the hub's status on top: "needs you", and still working
    /// through a long silent tool call.
    private var shownWorkers: [DelegatedWorker] { DelegatedWorker.merging(workers, hub: conversation.workers) }
    /// The strip's counts: from the cards once they're loaded, from the hub until then.
    private var workerTally: WorkerTally {
        workers.isEmpty ? WorkerTally(hub: conversation.workers) : WorkerTally(workers: shownWorkers)
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Conversation view", selection: $showsChat) {
                Text("Chat").tag(true)
                Text("Terminal").tag(false)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.vertical, 8)

            // The terminal gets exactly the space there is. Its own minimum height would otherwise
            // size the stack, and with the keyboard up the chat's messages got no room at all.
            GeometryReader { proxy in
                ZStack {
                    terminalContent()
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .opacity(showsChat ? 0 : 1)
                        .allowsHitTesting(!showsChat)
                        .accessibilityHidden(showsChat)
                    if showsChat { chat(promptMaxHeight: proxy.size.height * 0.6) }
                }
            }
        }
        .onChange(of: showsChat, initial: true) { _, chat in
            if chat { terminal.resignFocus() }
            if !chat { reviewedOnOpen = false; ReadAloud.shared.stop() }
            composing = false
        }
        .onChange(of: isFrontmost) { _, front in
            if !front {
                reviewedOnOpen = false
                sendTask?.cancel()
                photoUploads.cancelAll()
                fileAttachments.cancel()
                composing = false
                ReadAloud.shared.stop()
            }
        }
        .onChange(of: terminal.isConnected) { _, connected in
            if !connected {
                fileAttachments.cancel()
                photoUploads.cancelAll()
            }
        }
        .onDisappear { sendTask?.cancel(); photoUploads.cancelAll(); fileAttachments.cancel(); ReadAloud.shared.stop() }
        // Read Aloud stops when the app leaves the foreground, and so does its button. Voice Mode
        // goes on reading in the background.
        .onChange(of: scenePhase) { _, phase in
            if phase != .active, !VoiceConversation.shared.isOn { ReadAloud.shared.stop() }
        }
        #if DEBUG
        .task {
            // Screenshots: `-uiDemoCompose` focuses the message field, so the keyboard layout shows
            // (`-uiDemoDraft <text>` fills it).
            guard DemoFixtures.isEnabled, ProcessInfo.processInfo.arguments.contains("-uiDemoCompose") else { return }
            try? await Task.sleep(for: .seconds(3))
            if let text = DemoFixtures.value(after: "-uiDemoDraft") { draft = text }
            composing = true
        }
        .task {
            // Screenshots: `-uiDemoWorker <id>` opens that worker's sheet (`-uiDemoWorkerActivity` unfolds what it did).
            guard DemoFixtures.isEnabled, let id = DemoFixtures.value(after: "-uiDemoWorker") else { return }
            try? await Task.sleep(for: .seconds(2))
            openWorker = DemoFixtures.delegatedWorkers.first { $0.id == id }
        }
        #endif
        .task(id: pollID) {
            guard shouldPoll else { return }
            var full = true
            var quietPolls = 0
            while !Task.isCancelled {
                // A full read whenever polling (re)starts; later polls fetch only what is new.
                let changed = await refresh(full: full)
                quietPolls = changed ? 0 : min(quietPolls + 1, 4)
                full = false
                // The live terminal supplies approval prompts independently of transcript polling.
                let base = isBusy ? 1 : 3
                let ceiling = isBusy ? 8 : 30
                let delay = min(base * (1 << quietPolls), ceiling)
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
        }
    }

    private func chat(promptMaxHeight: CGFloat) -> some View {
        VStack(spacing: 0) {
            let tally = workerTally
            if tally.showsStrip {
                let waiting = shownWorkers.last { $0.needsYou }
                WorkerStrip(tally: tally, onTap: waiting.map { worker in { openWorker = worker } })
            }
            ScrollViewReader { proxy in
                ScrollView {
                    // Not lazy: a lazy stack guesses unseen rows' heights, and when the keyboard
                    // shrinks the view it can scroll past the real rows and show nothing.
                    // Drawing only the newest items keeps a long chat cheap instead.
                    VStack(alignment: .leading, spacing: 16) {
                        if isLoading && messages.isEmpty {
                            ProgressView("Loading conversation…").frame(maxWidth: .infinity)
                        } else if messages.isEmpty && pending.isEmpty && loadError == nil {
                            Text("Send a message to start the conversation.")
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 30)
                        }
                        let window = ChatTimeline.window(self.items, limit: windowLimit)
                        if window.hidden > 0 {
                            Button("Show earlier messages") { windowLimit += ChatTimeline.windowSize }
                                .font(.footnote.weight(.medium))
                                .frame(maxWidth: .infinity)
                        }
                        let liveActivity = isBusy ? Self.activityID(window.items.last) : nil
                        ForEach(window.items) { item in row(item, isLive: item.id == liveActivity) }
                        if isBusy { ChatWorkingLine() }
                        Color.clear.frame(height: 1).id(ChatFollowBottom.endID)
                            .onAppear { if !ChatFollowBottom.usesGeometry { follow.jumpToLatest() } }
                            .onDisappear { if !ChatFollowBottom.usesGeometry { follow.userScrolled(distanceFromBottom: .infinity) } }
                    }
                    .padding()
                }
                .scrollDismissesKeyboard(.interactively)
                .modifier(ChatFollowBottom(follow: $follow, proxy: proxy, contentVersion: contentVersion))
            }
            if let loadError {
                Text(loadError).font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
            }
            if terminal.connectionState == .failed {
                Button {
                    terminal.reconnect()
                } label: {
                    Label("Reconnect", systemImage: "arrow.clockwise")
                }
                .padding(.vertical, 8)
            } else if terminal.connectionState == .connecting {
                ProgressView("Connecting…").font(.footnote).padding(.vertical, 8)
            } else if loadError != nil, terminal.isConnected {
                Button("Retry Chat") { refreshAttempt += 1 }
                    .font(.footnote)
                    .padding(.vertical, 8)
            }
            if let prompt, composing {
                // While typing, the card would leave no room for the messages.
                ChatPromptBanner(question: prompt.question) { composing = false }
            } else if let prompt {
                ChatPromptCard(prompt: prompt, changed: promptChanged, onChoose: { choose($0, in: prompt) })
            } else if showsFallback, composing {
                ChatPromptBanner(question: "Needs your input") { composing = false }
            } else if showsFallback {
                ChatScreenFallbackCard(
                    lines: terminal.screenTail,
                    maxContentHeight: max(44, promptMaxHeight - 100),
                    onKey: { terminal.send($0.bytes(tool: conversation.tool)) },
                    onOpenTerminal: { showsChat = false }
                )
            }
            if let sendError {
                Text(sendError).font(.footnote).foregroundStyle(DS.destructive).padding(.horizontal)
            }
            if ReadAloud.shared.isSpeaking {
                Button { ReadAloud.shared.stop() } label: {
                    Label("Stop Reading", systemImage: "stop.circle.fill")
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.thinMaterial, in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.bottom, 4)
            }
            HStack {
                FileAttachmentButton(
                    config: config, connected: terminal.isConnected, attachments: fileAttachments,
                    choosePhotos: { choosingPhotos = true }, onUploaded: attachPath
                )
                Spacer()
                PasteButton(supportedContentTypes: terminal.isConnected ? [.image, .plainText] : [.plainText]) {
                    paste($0)
                }
                .labelStyle(.titleAndIcon)
                .controlSize(.small)
            }
            .padding(.horizontal)
            FileAttachmentStatus(attachments: fileAttachments)
            InputDestinationLabel(destination: inputDestination)
                .padding(.horizontal)
                .padding(.vertical, 4)
            ChatComposer(
                draft: $draft, focused: $composing, mode: $composerMode, editor: draftEditor,
                connected: terminal.isConnected, promptShowing: prompt != nil || showsFallback,
                isSending: isSending, attachmentsUploading: attachmentsUploading, onPastePhoto: terminal.isConnected ? pastePhoto : nil,
                onSend: { send() }, onVoiceSend: { send(byVoice: true) }, onQuickReply: { send($0, clearsDraft: false) },
                photoStatus: photoUploads.status,
                voiceAvailable: shouldPoll,
                voiceReady: !isBusy && pending.isEmpty,
                latestReply: messages.last { $0.role == .assistant },
                prompt: prompt,
                onAnswerPrompt: answerByVoice,
                sendFailed: sendError != nil,
                progressEntries: progressEntries,
                // Tested with these two: a message sent mid-task joins the work, and Escape stops it.
                agentListens: isBusy && ["claude", "codex"].contains(conversation.tool),
                onTell: tellByVoice,
                onInterrupt: interruptByVoice,
                voiceChats: voiceChats,
                onRelay: onRelay,
                chatStates: chatStates
            )
        }
        .background(DS.windowBackground ?? Color(uiColor: .systemGroupedBackground))
        .dropDestination(for: URL.self) { urls, _ in
            guard terminal.isConnected, isFrontmost, !urls.isEmpty else { return false }
            fileAttachments.upload(urls, config: config, onUploaded: attachPath)
            return true
        }
        .sheet(isPresented: $choosingPhotos) {
            ChatPhotoPicker { photos in
                choosingPhotos = false
                uploadPhotos(photos)
            }
        }
        .sheet(item: $openWorker) { opened in
            // The list refreshes underneath, so show its newest copy of this worker.
            WorkerSheet(
                worker: shownWorkers.first { $0.id == opened.id } ?? opened,
                conversation: conversation, config: config, store: store, toolName: RowText.toolName(conversation.tool)
            )
        }
        .onChange(of: terminal.prompt?.signature) { _, signature in
            if case let .answering(answering, _) = composerMode, answering.signature != signature { composerMode = .normal }
            if signature == nil { promptChanged = false }
        }
    }

    /// An option without words is answered now; one that takes words opens the composer for them.
    private func choose(_ option: Int, in prompt: TerminalPrompt) {
        if prompt.options[option].needsText {
            composerMode = .answering(prompt: prompt, option: option)
            composing = true
            return
        }
        if terminal.answer(prompt, option: option, tool: conversation.tool) {
            answered(prompt, option: option)
        } else {
            promptChanged = true
        }
    }

    /// Voice Mode's answer. Words it already has go with the option; an option that still needs
    /// them waits in the composer, without raising the keyboard.
    private func answerByVoice(_ prompt: TerminalPrompt, option: Int, text: String?) async -> PromptAnswerResult {
        if let text {
            if await answer(text, to: prompt, option: option) { return .answered }
        } else if prompt.options[option].needsText {
            composerMode = .answering(prompt: prompt, option: option)
            return .answered
        } else if terminal.answer(prompt, option: option, tool: conversation.tool) {
            answered(prompt, option: option)
            return .answered
        } else {
            promptChanged = true
        }
        return terminal.prompt?.signature == prompt.signature ? .failed : .questionChanged
    }

    /// The transcript for Voice Mode's progress reports; nil when it can't be loaded. Until it
    /// shows the message just sent, its steps are the last turn's.
    private func progressEntries() -> [ConversationMessage]? {
        if loadError != nil { return nil }
        return pending.allSatisfy(\.midTask) ? messages : []
    }

    /// Voice Mode's "tell it …", for a working agent. False when it wasn't delivered.
    private func tellByVoice(_ text: String) async -> Bool {
        guard !isSending, !attachmentsUploading, !AgentInterruption.mayShowMenu(terminal.screenTail) else { return false }
        return await deliver(text, clearsDraft: false, byVoice: true)
    }

    /// Voice Mode's "stop the agent": Escape, only while its screen says it works and no question
    /// is on it (Escape would cancel that), then watching until it has stopped.
    private func interruptByVoice() async -> AgentInterruptResult {
        guard terminal.isConnected, terminal.prompt == nil, AgentInterruption.isWorking(terminal.screenTail) else { return .notWorking }
        let isClaude = conversation.tool == "claude"
        var interruption = AgentInterruption(queuedMessage: isClaude && pending.contains(where: \.midTask))
        let clock = ContinuousClock()
        let start = clock.now
        terminal.send(TerminalKey.esc.bytes(tool: conversation.tool))
        while true {
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return .unconfirmed }
            // Without the connection the screen is empty, which isn't the agent stopping.
            guard terminal.isConnected, terminal.prompt == nil else { return .unconfirmed }
            let working = AgentInterruption.isWorking(terminal.screenTail)
            switch interruption.update(working: working, elapsed: (clock.now - start) / .seconds(1)) {
            case .wait: break
            case .escapeAgain: terminal.send(TerminalKey.esc.bytes(tool: conversation.tool))
            // Codex leaves a command it started running in the background.
            case .stopped: return .stopped(commandMayRun: !isClaude)
            case .stillWorking: return .unconfirmed
            }
        }
    }

    private func answered(_ prompt: TerminalPrompt, option: Int) {
        promptChanged = false
        notes.append(AnsweredNote(text: "✓ \(prompt.options[option].label) · \(prompt.question)", afterCount: messages.count))
        follow.jumpToLatest()
    }

    private static func activityID(_ item: ChatItem?) -> String? {
        guard let item, case .activity = item else { return nil }
        return item.id
    }

    /// Changes whenever something is added or a step arrives, for the iOS 17 follow.
    private var contentVersion: Int {
        messages.count &* 31 &+ pending.count &* 7 &+ notes.count &+ shownWorkers.count &* 131 &+ (isBusy ? 1 : 0)
    }

    @ViewBuilder
    private func row(_ item: ChatItem, isLive: Bool) -> some View {
        let tool = RowText.toolName(conversation.tool)
        switch item {
        case let .time(_, date):
            ChatTimestamp(date: date)
        case let .message(message):
            ChatMessageView(message: message, toolName: tool)
        case let .activity(_, steps, summary):
            ChatActivityRow(steps: steps, summary: summary, isLive: isLive)
        case let .pending(send):
            ChatMessageView(message: ConversationMessage(id: send.id.uuidString, role: .user, text: send.text), toolName: tool, isPending: true)
        case let .delegation(worker):
            ChatWorkerCard(worker: worker) { openWorker = worker }
        case let .note(note):
            Text(note.text)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @discardableResult
    private func refresh(full: Bool = false) async -> Bool {
        var changed = false
        do {
            let result = try await store.conversationMessages(of: conversation, config: config, previous: full ? [] : messages)
            guard !Task.isCancelled else { return false }
            changed = messages != result
            if changed { messages = result }
            await refreshWorkers(entries: result, full: full)
            let stillPending = ChatTimeline.unconfirmed(pending, in: result, busy: isBusy || needsApproval)
            if stillPending != pending { pending = stillPending }
            loadError = nil
            if !reviewedOnOpen, !result.isEmpty {
                // A busy result or a failed request is not an acknowledgement. Retry
                // after loading the current result, including after a busy/idle turn.
                let acknowledged = await store.review(conversation)
                guard !Task.isCancelled else { return false }
                reviewedOnOpen = acknowledged
            }
        } catch {
            guard !Task.isCancelled else { return false }
            if error is RemoteConversations.NoTranscript {
                loadError = messages.isEmpty ? "The transcript will appear after the first message." : nil
            } else {
                loadError = "Couldn’t load chat. Try Terminal, or update the todo helpers on \(conversation.computer.name)."
            }
        }
        isLoading = false
        return changed
    }

    /// Only for a chat that delegated, and while a worker works. A failure keeps the last list:
    /// the cards are extra, the chat is not.
    private func refreshWorkers(entries: [ConversationMessage], full: Bool) async {
        let due = (full && !workers.isEmpty)
            || Delegation.needsRefresh(entries: entries, workers: shownWorkers, lastFetch: workersFetchedAt, hub: conversation.workers)
        guard due else { return }
        workersFetchedAt = Date()
        guard let fetched = try? await store.delegatedWorkers(of: conversation, config: config), !Task.isCancelled else { return }
        if fetched != workers { workers = fetched }
    }

    private func insertInDraft(_ text: String) {
        if showsChat, let view = draftEditor.view, view.window != nil {
            draftEditor.insert(text)
        } else {
            draft += text
        }
    }

    private func paste(_ providers: [NSItemProvider]) {
        if terminal.isConnected,
           let provider = providers.first(where: { $0.canLoadObject(ofClass: UIImage.self) }) {
            pastePhoto(PastedPhoto(provider: provider))
        } else if let provider = providers.first(where: { $0.canLoadObject(ofClass: NSString.self) }) {
            _ = provider.loadObject(ofClass: NSString.self) { object, _ in
                guard let text = object as? String else { return }
                Task { @MainActor in insertInDraft(text) }
            }
        }
    }

    private func attachPath(_ path: String) {
        uploadedPhotos.append(path)
        if let last = draft.last, !last.isWhitespace { draft += " " }
        draft += PhotoUpload.typed(path) + " "
    }

    private func pastePhoto(_ photo: PastedPhoto) { uploadPhotos([photo]) }

    private func uploadPhotos(_ photos: [PastedPhoto]) {
        guard terminal.isConnected, isFrontmost else { return }
        photoUploads.start(photos, config: config, computerName: conversation.computer.name, onUploaded: attachPath)
    }

    /// The photos in a sent message are deleted from the computer an hour from now.
    private func sent(_ text: String) {
        photoUploads.clearError()
        let paths = PhotoUpload.paths(in: text, from: uploadedPhotos)
        guard !paths.isEmpty else { return }
        uploadedPhotos.removeAll { paths.contains($0) }
        let command = PhotoUpload.deleteCommand(paths: paths)
        Task { _ = try? await NIOSSHClient().exec(config, command: command) }
    }

    private func send(byVoice: Bool = false) {
        guard !attachmentsUploading, !isSending else { return }
        if case let .answering(prompt, option) = composerMode {
            sendAnswer(draft, to: prompt, option: option)
        } else {
            send(draft, clearsDraft: true, byVoice: byVoice)
        }
    }

    private func sendAnswer(_ text: String, to prompt: TerminalPrompt, option: Int) {
        sendTask = Task { @MainActor in _ = await answer(text, to: prompt, option: option) }
    }

    /// Chooses the option with its words. When that fails the words are kept in the draft.
    private func answer(_ text: String, to prompt: TerminalPrompt, option: Int) async -> Bool {
        isSending = true
        sendError = nil
        defer { isSending = false }
        if await terminal.answer(prompt, option: option, text: text, tool: conversation.tool) {
            sent(text)
            if draft == text { draft = "" }
            composerMode = .normal
            answered(prompt, option: option)
            return true
        }
        if !draft.contains(text) { draft = QuickAdd.text(typed: draft, dictated: text) }
        promptChanged = true
        composerMode = .normal
        sendError = "That question changed before your answer was sent. Your answer is saved here."
        return false
    }

    private func send(_ text: String, clearsDraft: Bool, byVoice: Bool = false) {
        guard !attachmentsUploading, !isSending else { return }
        isSending = true
        sendTask = Task { @MainActor in _ = await deliver(text, clearsDraft: clearsDraft, byVoice: byVoice) }
    }

    /// `byVoice`: Voice Mode reads the reply, so the agent is asked for a line to hear. Only the
    /// terminal gets that note; the draft and the waiting bubble keep the user's words.
    private func deliver(_ text: String, clearsDraft: Bool, byVoice: Bool = false) async -> Bool {
        let local = PendingSend(text: text, afterCount: messages.count, midTask: isBusy)
        isSending = true
        sendError = nil
        pending.append(local)
        follow.jumpToLatest()
        defer { isSending = false }
        let asks = byVoice && VoiceModeSettings.summaries && SpokenSummary.isSupported(tool: conversation.tool)
        if await terminal.sendMessage(asks ? SpokenSummary.asking(text) : text) {
            sent(text)
            if byVoice { VoiceNews.shared.follow(conversation.listKey) }
            if clearsDraft, draft == text { draft = "" }
            await refresh()
            return true
        }
        pending.removeAll { $0.id == local.id }
        sendError = terminal.prompt != nil
            ? "\(RowText.toolName(conversation.tool)) is asking something first. Answer it above; your draft is saved here."
            : "The session isn’t ready for a message. Open Terminal to check it. Your draft is saved here."
        return false
    }
}

private struct ChatPhotoPicker: UIViewControllerRepresentable {
    let onSelection: ([PastedPhoto]) -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = 0
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: PHPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onSelection: onSelection) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let onSelection: ([PastedPhoto]) -> Void

        init(onSelection: @escaping ([PastedPhoto]) -> Void) {
            self.onSelection = onSelection
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            onSelection(results.map { PastedPhoto(provider: $0.itemProvider) })
        }
    }
}
#endif
