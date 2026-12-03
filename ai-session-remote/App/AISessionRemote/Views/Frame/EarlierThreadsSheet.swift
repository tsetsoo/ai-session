import AISessionCore
import SwiftUI

/// "Earlier Threads…": the sessions this conversation has had. /clear and /new start a new
/// one in the same window and the todo follows it; the earlier ones stay in the tool's history.
/// Switching ends the tool in the window (it refuses while it works or waits for an answer),
/// links the todo to the chosen session and opens it again.
struct EarlierThreadsSheet: View {
    let conversation: Conversation
    let store: TodoHubStore
    let onSwitch: (_ sessionId: String) -> Void
    let onCancel: () -> Void

    @State private var sessions: [ConversationSession]?
    @State private var loadError: String?
    @State private var pending: ConversationSession?

    private var tool: String { RowText.toolName(conversation.tool) }

    var body: some View {
        NavigationStack {
            Form {
                if let sessions {
                    Section {
                        ForEach(sessions) { session in
                            row(session)
                        }
                    } footer: {
                        Text(sessions.count < 2
                             ? "Only one so far. After /clear or /new the earlier threads show up here."
                             : "Switching ends \(tool) in this window, then opens the thread you pick. Text you typed but didn't send is lost.")
                    }
                } else if let loadError {
                    Text(loadError).foregroundStyle(.secondary)
                } else {
                    ProgressView()
                }
            }
            .skinnedList()
            #if os(macOS)
            .formStyle(.grouped)
            #endif
            .navigationTitle("Earlier Threads")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done", action: onCancel)
                }
            }
            .confirmationDialog(
                "Switch to this thread?",
                isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                titleVisibility: .visible,
                presenting: pending
            ) { session in
                Button("Switch") { onSwitch(session.sessionId) }
                Button("Cancel", role: .cancel) {}
            } message: { session in
                Text("\(tool) in this window ends and opens \u{201C}\(Self.title(session))\u{201D}. The thread it shows now stays in this list.")
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 320)
        #endif
        .task {
            do {
                sessions = try await store.sessions(of: conversation)
            } catch {
                loadError = "Couldn't load the threads: \(error.localizedDescription)"
            }
        }
    }

    @ViewBuilder
    private func row(_ session: ConversationSession) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.title(session))
                    .lineLimit(2)
                Text(Self.detail(session))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Spacer()
            if session.current {
                Text("Current").font(.caption).foregroundStyle(.secondary)
            } else {
                Button("Switch") { pending = session }
            }
        }
    }

    static func title(_ session: ConversationSession) -> String {
        let title = session.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty ? "Untitled thread" : title
    }

    static func detail(_ session: ConversationSession) -> String {
        let id = String(session.sessionId.prefix(8))
        guard let date = (session.lastActivity ?? session.firstActivity).flatMap({ HubDates.date(from: $0) }) else {
            return id
        }
        return "\(id) · \(date.formatted(.relative(presentation: .named)))"
    }
}
