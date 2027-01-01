import AISessionCore
import SwiftUI

extension View {
    /// The Steps sheet for `target`. Set the binding to open it.
    func todoSteps(_ target: Binding<Todo?>, store: TodoHubStore) -> some View {
        sheet(item: target) { TodoStepsSheet(todo: $0, store: store) }
    }
}

/// "Steps…" for a todo's menus: a project's open todo, with the hub online.
struct TodoStepsButton: View {
    static let symbol = "list.number"

    let todo: Todo
    let store: TodoHubStore
    let open: (Todo) -> Void

    static func applies(to todo: Todo, store: TodoHubStore) -> Bool {
        !store.isOffline && !todo.completed && todo.projectId != nil
    }

    var body: some View {
        if Self.applies(to: todo, store: store) {
            Button {
                open(todo)
            } label: {
                Label("Steps…", systemImage: Self.symbol)
            }
        }
    }
}

private extension ChainStep {
    var symbol: String {
        switch state {
        case "running": "circle.dotted.circle"
        case "blocked", "stopped", "failed": "exclamationmark.circle.fill"
        case "done": "checkmark.circle.fill"
        case "skipped": "forward.circle"
        default: "circle"
        }
    }

    var tint: Color {
        switch state {
        case "running": DS.info
        case "blocked", "stopped", "failed": DS.attention
        case "done": DS.success
        default: .secondary
        }
    }
}

/// Above a todo's chat: where its steps are, and Continue when one needs the user.
struct TodoStepsBar: View {
    let todo: Todo
    let store: TodoHubStore
    /// Mounted behind another conversation: don't ask the hub.
    let isFrontmost: Bool

    @Environment(\.scenePhase) private var scenePhase
    @State private var showing: Todo?
    @State private var working = false
    @State private var errorMessage: String?

    private var chain: TodoChain? { store.chains[todo.id] }

    var body: some View {
        VStack(spacing: 0) {
            if let chain {
                HStack(spacing: DS.spacing.s) {
                    Button { showing = todo } label: {
                        HStack(spacing: DS.spacing.s) {
                            Image(systemName: chain.waiting?.symbol ?? TodoStepsButton.symbol)
                                .foregroundStyle(chain.waiting?.tint ?? .secondary)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(chain.summary).font(.callout.weight(.medium))
                                if let reason = chain.waiting?.reason {
                                    Text(reason).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Shows the steps")
                    if chain.waiting != nil {
                        Button("Continue", action: goOn)
                            .controlSize(.small)
                            .buttonStyle(.bordered)
                            .disabled(working || store.isOffline)
                            .help("Start this step again in a new chat")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
        }
        .todoSteps($showing, store: store)
        #if DEBUG
        .onAppear {
            // Screenshots: `-uiDemoStepsSheet` opens the sheet.
            if DemoFixtures.isEnabled, ProcessInfo.processInfo.arguments.contains("-uiDemoStepsSheet") { showing = todo }
        }
        #endif
        .alert("Couldn't Continue", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        .task(id: "\(isFrontmost && scenePhase != .background)|\(store.revision)|\(chain?.isRunning == true)") {
            guard isFrontmost, scenePhase != .background, todo.projectId != nil else { return }
            repeat {
                _ = try? await store.loadChain(todoId: todo.id)
                // The hub doesn't say what changed, so a running chain is asked for again.
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
            } while store.chains[todo.id]?.isRunning == true
        }
    }

    private func goOn() {
        working = true
        Task {
            defer { working = false }
            do {
                try await store.actOnChain(todoId: todo.id, .continue)
            } catch {
                errorMessage = TodoHubStore.message(for: error)
                _ = try? await store.loadChain(todoId: todo.id)
            }
        }
    }
}

/// A todo's steps: what each agent did, the ones still to come, and Start, Continue, Skip and
/// Cancel.
struct TodoStepsSheet: View {
    let todo: Todo
    let store: TodoHubStore

    @Environment(\.dismiss) private var dismiss
    @State private var draft: ChainDraft?
    @State private var computerId = ""
    @State private var working = false
    @State private var errorMessage: String?
    @State private var confirming: Confirmation?

    private enum Confirmation: Identifiable {
        case skip, cancel, remove, discard
        var id: Self { self }

        var title: String {
            switch self {
            case .skip: "Skip this step?"
            case .cancel: "Cancel the steps?"
            case .remove: "Remove the steps?"
            case .discard: "Discard your changes?"
            }
        }

        var button: String {
            switch self {
            case .skip: "Skip Step"
            case .cancel: "Cancel Steps"
            case .remove: "Remove Steps"
            case .discard: "Discard Changes"
            }
        }

        var message: String {
            switch self {
            case .skip: "Its chat closes and the next step starts. Files and commits stay."
            case .cancel: "The running agent stops. Files and commits stay, and Start goes on from the same step."
            case .remove: "The chats, files and commits stay."
            case .discard: "The steps you changed aren't saved."
            }
        }
    }

    private var chain: TodoChain? { store.chains[todo.id] }
    private var begun: [ChainStep] { chain?.begun ?? [] }
    private var computer: Computer? { store.computers.first { $0.id == computerId } }
    private var offered: [String] {
        ResearchAgents.offeredTools(installed: computer?.tools).filter(ChainDraft.tools.contains)
    }
    private var isDirty: Bool { draft?.isDirty == true || movedComputer }
    private var movedComputer: Bool { chain.map { $0.computerId != computerId } ?? false }
    private var problem: String? { draft?.problem(offered: offered, begun: begun.count) }
    private var canStart: Bool {
        guard let draft, !working, problem == nil, !computerId.isEmpty, chain?.isRunning != true else { return false }
        return !draft.rows.isEmpty || chain?.canStart == true
    }
    private var canSave: Bool {
        guard let draft, !working, isDirty, problem == nil, !computerId.isEmpty else { return false }
        return !(draft.rows.isEmpty && begun.isEmpty)
    }

    var body: some View {
        NavigationStack {
            Form {
                if draft == nil, errorMessage == nil {
                    ProgressView()
                }
                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle").foregroundStyle(DS.warning)
                        if draft == nil {
                            Button("Try Again") { Task { await load() } }
                        }
                    }
                }
                if draft != nil {
                    status
                    if chain?.hasStarted != true { computerPicker }
                    ForEach(begun) { begunStep($0) }
                    editor
                    removal
                }
            }
            .skinnedList()
            .formStyle(.grouped)
            .navigationTitle("Steps")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { if isDirty { confirming = .discard } else { dismiss() } }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if chain?.isRunning == true {
                        Button("Save") { save(thenStart: false) }.disabled(!canSave)
                    } else {
                        Button("Start") { save(thenStart: true) }.disabled(!canStart)
                    }
                }
            }
            .confirmationDialog(
                confirming?.title ?? "",
                isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                titleVisibility: .visible, presenting: confirming
            ) { item in
                Button(item.button, role: .destructive) { confirmed(item) }
                Button("Keep", role: .cancel) {}
            } message: { Text($0.message) }
        }
        .interactiveDismissDisabled(isDirty)
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 520)
        #endif
        .task {
            while !Task.isCancelled {
                if !working { await load() }
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
    }

    // MARK: Sections

    @ViewBuilder private var status: some View {
        if let chain, chain.hasStarted {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text(chain.summary).font(.headline)
                    if let branch = chain.branch {
                        Text(branch).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                if chain.waiting != nil {
                    Button("Continue", systemImage: "arrow.clockwise") { act(.continue) }.disabled(working)
                    Button("Skip This Step…", systemImage: "forward") { confirming = .skip }.disabled(working)
                }
                if chain.isRunning {
                    Button("Cancel Steps…", systemImage: "xmark.circle", role: .destructive) { confirming = .cancel }.disabled(working)
                }
            } footer: {
                if chain.waiting != nil {
                    footnote("Answer in the step's chat and it goes on by itself. Continue starts the step again in a new chat.")
                } else if chain.current == nil {
                    footnote("Nothing was pushed or merged. Review the branch, then mark the todo done.")
                }
            }
        }
    }

    private var computerPicker: some View {
        Section {
            Picker("Computer", selection: $computerId) {
                ForEach(store.computers) { Text($0.name).tag($0.id) }
            }
        } footer: {
            footnote("The steps run one after another in the same copy of the project. Each agent gets the notes of the ones before it. Nothing is pushed or merged.")
        }
    }

    private func begunStep(_ step: ChainStep) -> some View {
        Section {
            Label {
                Text(step.stateText)
            } icon: {
                Image(systemName: step.symbol).foregroundStyle(step.tint)
            }
            Text(step.prompt).lineLimit(4)
            if let reason = step.reason, step.needsYou {
                detail("Reason", reason)
            }
            if let note = step.note {
                detail("Note", note)
            }
        } header: {
            Text("Step \(step.position) · \(ResearchAgents.toolName(step.tool))")
        }
    }

    /// On the Mac a form's footer would otherwise be set to the right.
    private func footnote(_ text: String, warning: Bool = false) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(warning ? DS.warning : .secondary)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func detail(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(text).font(.callout).textSelection(.enabled)
        }
    }

    @ViewBuilder private var editor: some View {
        if let rows = Binding($draft)?.rows {
            ForEach(rows) { $row in
                let index = rows.wrappedValue.firstIndex { $0.id == row.id } ?? 0
                Section {
                    Picker("Agent", selection: $row.tool) {
                        ForEach(offered, id: \.self) { Text(ResearchAgents.toolName($0)).tag($0) }
                        if !offered.contains(row.tool) {
                            Text("\(ResearchAgents.toolName(row.tool)) (not installed)").tag(row.tool)
                        }
                    }
                    .onChange(of: row.tool) {
                        row.model = ""
                        row.effort = ""
                    }
                    ConversationLaunchOptions(tool: row.tool, computerId: computerId, model: $row.model, effort: $row.effort)
                    TextField("Prompt", text: $row.prompt, prompt: Text("What this agent should do"), axis: .vertical)
                        .lineLimit(3...10)
                        .labelsHidden()
                } header: {
                    HStack {
                        Text("Step \(begun.count + index + 1)")
                        Spacer()
                        rowMenu(row.id, index: index, count: rows.count)
                    }
                }
            }
            Section {
                Button("Add Step", systemImage: "plus") { draft?.add(offered: offered, after: begun.last?.tool) }
                    .disabled(offered.isEmpty || draft?.canAdd(begun: begun.count) != true)
                if chain?.isRunning != true, isDirty {
                    Button("Save for Later", systemImage: "tray.and.arrow.down") { save(thenStart: false) }.disabled(!canSave)
                }
            } footer: {
                if offered.isEmpty {
                    footnote("Claude or Codex must be installed on this computer.")
                } else if let problem, isDirty {
                    footnote(problem, warning: true)
                }
            }
        }
    }

    private func rowMenu(_ id: UUID, index: Int, count: Int) -> some View {
        Menu {
            Button("Move Up", systemImage: "arrow.up") { draft?.move(id, by: -1) }.disabled(index == 0)
            Button("Move Down", systemImage: "arrow.down") { draft?.move(id, by: 1) }.disabled(index == count - 1)
            Button("Delete Step", systemImage: "trash", role: .destructive) { draft?.rows.removeAll { $0.id == id } }
                .disabled(count + begun.count == 1)
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("Step \(begun.count + index + 1) options")
    }

    @ViewBuilder private var removal: some View {
        if let chain, !chain.isRunning {
            Section {
                Button("Remove Steps…", systemImage: "trash", role: .destructive) { confirming = .remove }.disabled(working)
            }
        }
    }

    // MARK: Hub

    private func load() async {
        do {
            let chain = try await store.loadChain(todoId: todo.id)
            guard !working else { return } // a change finished first
            if draft == nil {
                computerId = chain?.computerId ?? store.usualComputer(for: todo)?.id ?? store.computers.first?.id ?? ""
                draft = ChainDraft(chain: chain, offered: offered)
                errorMessage = nil
            } else {
                draft?.update(from: chain)
                if let chain, chain.hasStarted { computerId = chain.computerId }
            }
        } catch {
            // Once the steps are shown, a missed refresh isn't worth a message.
            if draft == nil, !Task.isCancelled { errorMessage = TodoHubStore.message(for: error) }
        }
    }

    private func save(thenStart: Bool) {
        guard let draft else { return }
        run {
            if isDirty || chain == nil {
                try await store.saveChain(todoId: todo.id, SaveChainRequest(computerId: computerId, steps: draft.steps))
                // Saved even if Start fails now.
                if let chain { self.draft?.reset(to: chain) }
            }
            if thenStart { try await store.actOnChain(todoId: todo.id, .start) }
            dismiss()
        }
    }

    private func act(_ action: ChainAction) {
        run { try await store.actOnChain(todoId: todo.id, action) }
    }

    private func confirmed(_ item: Confirmation) {
        switch item {
        case .skip: act(.skip)
        case .cancel: act(.cancel)
        case .discard: dismiss()
        case .remove:
            run {
                try await store.deleteChain(todoId: todo.id)
                dismiss()
            }
        }
    }

    private func run(_ body: @escaping () async throws -> Void) {
        working = true
        errorMessage = nil
        Task {
            do {
                try await body()
            } catch {
                errorMessage = TodoHubStore.message(for: error)
            }
            working = false
            await load()
        }
    }
}
