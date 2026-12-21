import AISessionCore
import SwiftUI

/// Puts text on the clipboard.
@MainActor
func copyToClipboard(_ text: String) {
    #if os(macOS)
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
    #else
    UIPasteboard.general.string = text
    #endif
}

/// "5 min ago" for a hub time.
@MainActor
private func ago(_ hubTime: String?) -> String {
    guard let date = HubDates.date(from: hubTime) else { return "–" }
    return RelativeDateTimeFormatter().localizedString(for: date, relativeTo: .now)
}

/// The list's content, shared by the Mac (selectable rows) and the phone (pushed rows): watch
/// jobs' last checks, open issues by group, then the ones cleared in the last 7 days.
struct WatchersListContent<Row: View>: View {
    let store: TodoHubStore
    /// The Mac's selected issue; nil on the phone, whose rows push.
    var selection: Binding<String?>?
    let onOpenTodo: (String) -> Void
    @State private var showingInvestigationSearch = false
    @ViewBuilder let row: (WatchIssue) -> Row

    private var watchJobs: [(SchedulerJob, WatchJobAction)] {
        store.jobs.compactMap { job in
            if case let .watch(w) = job.action { return (job, w) }
            return nil
        }
    }

    var body: some View {
        List(selection: selection ?? .constant(nil)) {
            Button("Search investigations", systemImage: "magnifyingglass") {
                showingInvestigationSearch = true
            }
            .disabled(store.isOffline)
            if watchJobs.isEmpty {
                Text("No watch jobs yet. Make one in Jobs (Does: Watch).").font(.callout).foregroundStyle(.secondary)
            }
            ForEach(watchJobs, id: \.0.id) { job, watch in
                WatchJobStatus(job: job, watch: watch)
            }
            if store.openWatchIssues.isEmpty && !watchJobs.isEmpty {
                Label("No open issues", systemImage: "checkmark.circle").foregroundStyle(.secondary)
            }
            ForEach(WatchIssueGrouping.grouped(store.openWatchIssues), id: \.group) { group in
                Section("\(group.group.title) · \(group.issues.count)") {
                    ForEach(group.issues) { issue in row(issue) }
                }
            }
            if !store.recentWatchIssues.isEmpty {
                Section("Cleared in the last 7 days") {
                    ForEach(store.recentWatchIssues) { issue in row(issue) }
                }
            }
        }
        .skinnedList()
        .task(id: store.revision) { await store.loadRecentWatchIssues() }
        .sheet(isPresented: $showingInvestigationSearch) {
            InvestigationSearchSheet(store: store) { todoID in
                showingInvestigationSearch = false
                onOpenTodo(todoID)
            }
        }
    }
}

private struct InvestigationSearchSheet: View {
    let store: TodoHubStore
    let onOpenTodo: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var results: [WatchInvestigationMatch]?
    @State private var error: String?

    private var searchTerm: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            List {
                if searchTerm.isEmpty {
                    Text("Search saved scrape-health investigations and fix results.")
                        .foregroundStyle(.secondary)
                } else if let error {
                    Text(error).foregroundStyle(DS.warning)
                } else if let results {
                    if results.isEmpty {
                        Text("No matching investigations").foregroundStyle(.secondary)
                    }
                    ForEach(results) { match in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(verbatim: match.title).font(.headline)
                            Text(ago(match.updatedAt)).font(.caption).foregroundStyle(.secondary)
                            if let summary = match.summary, !summary.isEmpty {
                                Text(verbatim: summary).font(.callout).textSelection(.enabled)
                            }
                            if let commit = match.commit {
                                Text(verbatim: commit).font(.caption.monospaced()).textSelection(.enabled)
                            }
                            if let tests = match.tests {
                                if let testStatus = match.testStatus {
                                    Text(testStatus == "passed" ? "Tests passed" :
                                         testStatus == "failed" ? "Tests failed" : "Tests not run")
                                        .font(.caption.weight(.medium))
                                }
                                Text(verbatim: tests).font(.callout).textSelection(.enabled)
                            }
                            if let uncertainty = match.uncertainty, !uncertainty.isEmpty {
                                Text("Remaining uncertainty").font(.caption.weight(.medium))
                                Text(verbatim: uncertainty).font(.callout).textSelection(.enabled)
                            }
                            if !match.evidence.isEmpty {
                                DisclosureGroup(match.tests == nil ? "Incident evidence" : "Handover and incident evidence") {
                                    Text(verbatim: match.evidence).font(.callout).textSelection(.enabled)
                                }
                            }
                            HStack {
                                if let id = match.sourceTodoId {
                                    Button("Open investigation") { onOpenTodo(id) }.buttonStyle(.borderless)
                                }
                                if let id = match.fixTodoId {
                                    Button("Open fix") { onOpenTodo(id) }.buttonStyle(.borderless)
                                }
                            }
                        }
                    }
                } else {
                    ProgressView()
                }
            }
            .skinnedList()
            .searchable(text: $query, prompt: "Provider, error, symptom, or commit")
            .navigationTitle("Search investigations")
            .toolbar { Button("Done") { dismiss() } }
        }
        #if os(macOS)
        .frame(minWidth: 560, minHeight: 420)
        #endif
        .task(id: searchTerm) {
            let term = searchTerm
            results = nil
            error = nil
            guard !term.isEmpty else { return }
            do {
                try await Task.sleep(for: .milliseconds(260))
                let matches = try await store.searchWatchInvestigations(term)
                guard !Task.isCancelled, term == searchTerm else { return }
                results = matches
            } catch {
                guard !Task.isCancelled, term == searchTerm else { return }
                self.error = error.localizedDescription
            }
        }
    }
}

/// One watch job's last check, and why it failed.
private struct WatchJobStatus: View {
    let job: SchedulerJob
    let watch: WatchJobAction

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Label(job.name, systemImage: job.enabled ? "eye" : "eye.slash").font(.callout.weight(.medium))
            if let run = job.lastRun {
                if run.state == "failed" {
                    Text("Last check failed \(ago(run.updatedAt)): \(run.result ?? "")")
                        .font(.caption).foregroundStyle(DS.warning).lineLimit(3)
                } else {
                    Text("Last check \(ago(run.updatedAt)) · \(run.state)").font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text(job.enabled ? "Not checked yet" : "Off").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct WatchIssueRow: View {
    let issue: WatchIssue
    let store: TodoHubStore
    /// Opens the conversation that took it; nil hides the button.
    var onOpenTodo: ((String) -> Void)?

    var body: some View {
        HStack(alignment: .top) {
            details
            Spacer(minLength: 4)
            if let todo = issue.todoId, let onOpenTodo {
                Button { onOpenTodo(todo) } label: { Image(systemName: "bubble.left.and.text.bubble.right") }
                    .buttonStyle(.borderless)
                    .help("Open the conversation that took it")
                    .accessibilityLabel("Open Conversation")
            }
        }
        .contextMenu {
            if let todo = issue.todoId, let onOpenTodo {
                Button("Open Conversation") { onOpenTodo(todo) }
            }
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(issue.title).lineLimit(2)
            HStack(spacing: 6) {
                if let folder = issue.folder { Text(folder) }
                Text("first \(ago(issue.firstSeen)) · last \(ago(issue.lastSeen))")
            }
            .font(.caption).foregroundStyle(.secondary)
            if let error = issue.resolveError {
                Text(error).font(.caption).foregroundStyle(DS.warning).lineLimit(1)
            }
        }
    }
}

/// Automation → Watchers, list column (Mac).
struct WatchersList: View {
    let store: TodoHubStore
    @Binding var selection: String?
    let onOpenTodo: (String) -> Void

    var body: some View {
        WatchersListContent(store: store, selection: $selection, onOpenTodo: onOpenTodo) { issue in
            WatchIssueRow(issue: issue, store: store, onOpenTodo: onOpenTodo).tag(issue.id)
        }
        .navigationTitle("Watchers")
    }
}

/// Automation → Watchers, big pane: one issue and what to do about it.
struct WatchIssueDetail: View {
    let store: TodoHubStore
    let issueID: String?
    let onOpenTodo: (String) -> Void

    @Environment(\.openURL) private var openURL
    @State private var confirmingResolve = false
    @State private var working = false
    @State private var errorMessage: String?

    private var issue: WatchIssue? {
        guard let issueID else { return nil }
        return store.openWatchIssues.first { $0.id == issueID } ?? store.recentWatchIssues.first { $0.id == issueID }
    }

    var body: some View {
        if let issue {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(issue.title).font(.title3.weight(.semibold)).textSelection(.enabled)
                    HStack(spacing: 8) {
                        Text(issue.state == "cleared" ? "Cleared" : issue.group.title)
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(.quaternary, in: Capsule())
                        if let folder = issue.folder { Text(folder).font(.caption).foregroundStyle(.secondary) }
                        Text("first seen \(ago(issue.firstSeen)) · last \(ago(issue.lastSeen))").font(.caption).foregroundStyle(.secondary)
                    }
                    section("What happened") {
                        Text(issue.outcomeText).font(.callout.weight(.medium))
                        if let note = issue.outcomeNote, !note.isEmpty {
                            Text(note).textSelection(.enabled)
                        }
                    }
                    if issue.branch != nil || !issue.commits.isEmpty || issue.worktree != nil {
                        section("Where the fix is") {
                            if let branch = issue.branch { copyRow("Branch", branch) }
                            if let worktree = issue.worktree { copyRow("Folder", worktree) }
                            ForEach(issue.commits, id: \.self) { copyRow("Commit", $0) }
                            if issue.mergeRequestState == "queued" {
                                Label("Draft merge request queued", systemImage: "hourglass")
                            } else if issue.mergeRequestState == "opened",
                                      let url = SafeLink.webURL(issue.mergeRequestMessage ?? "") {
                                Button { openURL(url) } label: { Label("Open merge request in GitLab", systemImage: "safari") }
                            } else if issue.mergeRequestState == "failed",
                                      let message = issue.mergeRequestMessage {
                                Label(message, systemImage: "exclamationmark.triangle")
                                    .foregroundStyle(DS.warning)
                            }
                        }
                    }
                    let steps = issue.nextSteps(resolveLabel: store.watcherInfo(for: issue)?.resolve == false ? nil : resolveLabel(issue))
                    if !steps.isEmpty {
                        section("Next") {
                            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                                Text("\(index + 1). \(step)")
                            }
                        }
                    }
                    if let error = issue.resolveError {
                        Label("Resolve failed: \(error)", systemImage: "exclamationmark.triangle").foregroundStyle(DS.warning)
                    }
                    if let errorMessage {
                        Label(errorMessage, systemImage: "exclamationmark.triangle").foregroundStyle(DS.warning)
                    }
                    actions(issue)
                    Divider()
                    Text(issue.details.isEmpty ? "No details." : issue.details)
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding()
            }
            .navigationTitle(issue.key)
            .task(id: issue.jobId) {
                if let job = store.jobs.first(where: { $0.id == issue.jobId }), case let .watch(w) = job.action {
                    await store.loadWatchers(computerId: w.computerId)
                }
            }
            .confirmationDialog("\(resolveLabel(issue)): “\(issue.title)”?", isPresented: $confirmingResolve) {
                Button("Resolve") { run { try await store.resolveWatchIssue(issue) } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Do this once the fix is deployed. If it happens again, it comes back as a new issue.")
            }
        } else {
            AutomationEmpty(text: store.openWatchIssues.isEmpty ? "No open issues." : "Choose an issue to see its details.")
        }
    }

    @ViewBuilder
    private func actions(_ issue: WatchIssue) -> some View {
        let buttons = Group {
            if let url = SafeLink.webURL(issue.url) {
                Button { openURL(url) } label: { Label("Open in \(issue.watcher.capitalized)", systemImage: "safari") }
            }
            if let todo = issue.todoId {
                Button { onOpenTodo(todo) } label: { Label("Open Conversation", systemImage: "bubble.left") }
            }
            if issue.state == "open" && store.watcherInfo(for: issue)?.resolve != false {
                Button { confirmingResolve = true } label: { Label(resolveLabel(issue), systemImage: "checkmark.circle") }
            }
            if issue.state == "resolving" {
                Label("Resolving… this Mac does it within a minute", systemImage: "hourglass").foregroundStyle(.secondary)
            }
            if issue.canRetry && issue.state == "open" {
                Button { run { try await store.retryWatchIssue(issue) } } label: { Label("Try Again", systemImage: "arrow.clockwise") }
            }
        }
        #if os(macOS)
        HStack { buttons }.disabled(working || store.isOffline)
        #else
        VStack(alignment: .leading, spacing: 10) { buttons }.disabled(working || store.isOffline)
        #endif
    }

    private func resolveLabel(_ issue: WatchIssue) -> String {
        store.watcherInfo(for: issue)?.resolveLabel ?? "Resolve in \(issue.watcher.capitalized)"
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func copyRow(_ label: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            Text(label).font(.caption).foregroundStyle(.secondary).frame(width: 56, alignment: .leading)
            Text(value).font(.callout.monospaced()).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
            Button { copyToClipboard(value) } label: { Image(systemName: "doc.on.doc") }
                .buttonStyle(.borderless)
                .accessibilityLabel("Copy \(label)")
        }
    }

    private func run(_ action: @escaping () async throws -> Void) {
        working = true
        errorMessage = nil
        Task {
            do { try await action() } catch { errorMessage = error.localizedDescription }
            working = false
        }
    }
}
