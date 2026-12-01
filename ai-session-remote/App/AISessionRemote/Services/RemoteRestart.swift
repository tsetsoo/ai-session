import AISessionCore
import Foundation

/// Restarting one conversation on its computer (`ai-todo-status restart` over SSH), and its
/// saved launch settings. Only on the user's request.
enum RemoteRestart {
    static func takeover(_ conversation: Conversation, config: HostConnectionConfig) async throws {
        let result = try await NIOSSHClient(execTimeoutSeconds: 90).exec(config, command:
            TmuxCommandBuilder.takeoverConversation(tmuxName: conversation.tmuxName, sessionId: conversation.sessionId))
        if result.exitCode == TmuxCommandBuilder.scriptMissingExitCode || result.exitCode == 64 {
            throw OldScripts(computer: conversation.computer.name)
        }
        guard let decoded = try? RestartResult.decode(Data(result.stdout.utf8)) else {
            throw Failed(message: "The computer couldn't take over this conversation.")
        }
        guard result.exitCode == 0, decoded.result == "taken_over" else {
            throw Failed(message: decoded.message ?? "The conversation is still held by another app.")
        }
    }

    /// The computer's scripts predate restart: the caller falls back to ending tmux.
    struct OldScripts: LocalizedError {
        let computer: String
        var errorDescription: String? {
            "The todo scripts on \(computer) are too old for this. Run scripts/todo/install.sh there."
        }
    }

    struct Failed: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Refused and failed come back as results (with the computer's message), not errors.
    static func restart(
        _ conversation: Conversation, config: HostConnectionConfig, force: Bool = false,
        chrome: ChromeChoice = .keep, reopen: Bool = false, search: Bool? = nil,
        model: String? = nil, effort: String? = nil
    ) async throws -> RestartResult {
        // Reopening passes the conversation's own worktree, so one deleted since is made again.
        // Scripts from before that answer 64 for it: those retry without it.
        let worktree = reopen ? conversation.worktree : nil
        var result = try await exec(conversation, config: config, force: force, chrome: chrome, reopen: reopen,
                                    worktree: worktree, search: search, model: model, effort: effort)
        if result.exitCode == 64, worktree != nil {
            result = try await exec(conversation, config: config, force: force, chrome: chrome, reopen: reopen,
                                    worktree: nil, search: search, model: model, effort: effort)
        }
        if result.exitCode == TmuxCommandBuilder.scriptMissingExitCode || result.exitCode == 64 {
            throw OldScripts(computer: conversation.computer.name)
        }
        if let decoded = try? RestartResult.decode(Data(result.stdout.utf8)) {
            return decoded
        }
        let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        throw Failed(message: detail.isEmpty ? "The restart failed (exit \(result.exitCode))." : String(detail.prefix(300)))
    }

    private static func exec(
        _ conversation: Conversation, config: HostConnectionConfig, force: Bool, chrome: ChromeChoice, reopen: Bool,
        worktree: (folder: String, branch: String)?, search: Bool?, model: String?, effort: String?
    ) async throws -> SSHExecResult {
        let command = TmuxCommandBuilder.restartConversation(
            tmuxName: conversation.tmuxName, sessionId: conversation.sessionId, tool: conversation.tool,
            force: force, chrome: chrome, reopenCwd: reopen ? conversation.cwd : nil,
            mcpServers: reopen ? conversation.mcpServers : nil, worktree: worktree, search: search, model: model, effort: effort
        )
        // Stop (10 s at most), the writer lock (10 s), and a reopen (90 s; 240 s when it may make
        // the worktree again).
        return try await NIOSSHClient(execTimeoutSeconds: worktree == nil ? 150 : 300).exec(config, command: command)
    }

    /// nil when the computer's scripts predate launch settings.
    static func settings(_ conversation: Conversation, config: HostConnectionConfig) async throws -> LaunchSettings? {
        let result = try await NIOSSHClient(execTimeoutSeconds: 20).exec(
            config, command: TmuxCommandBuilder.launchSettings(tool: conversation.tool, sessionId: conversation.sessionId))
        guard result.exitCode == 0 else { return nil }
        return try? LaunchSettings.decode(Data(result.stdout.utf8))
    }

    /// A one-line summary of a done restart, e.g. "Restarted on 2.1.319 (was 2.1.310)."
    static func summary(_ result: RestartResult) -> String {
        switch (result.after, result.before) {
        case let (after?, before?) where after != before: "Restarted on \(after) (was \(before))."
        case let (after?, _): "Restarted on \(after)."
        default: "Restarted."
        }
    }
}
