/// Shell commands shown to the user to copy into a terminal.
public enum ResumeCommand {
    /// `nil` when the session id or tool is not one the host would ever have issued: both end up
    /// in a shell line, so anything else is never offered for copying.
    public static func string(for c: Conversation) -> String? {
        guard isSafeSessionId(c.sessionId), let tool = AITool(rawValue: c.tool), tool != .shell else { return nil }
        let resume: String
        switch c.tool {
        case "codex": resume = "codex resume \(c.sessionId)"
        case "antigravity": resume = "agy --conversation \(quote(c.sessionId))"
        case "cursor": resume = "agent --resume \(c.sessionId)"
        default: resume = "\(c.tool) --resume \(c.sessionId)"
        }
        if let names = c.mcpServers, c.tool == "claude" || c.tool == "codex" {
            // The host's helper prints the MCP flags as shell-quoted words, which `eval` splits.
            let verb = c.tool == "codex" ? "resume" : "--resume"
            let helper = "~/.ai-remote/bin/ai-todo-mcp launch-args \(c.tool) \(quote(names.joined(separator: ",")))"
            return "cd \(quotedPath(c.cwd)) && eval \"\(c.tool) $(\(helper)) \(verb) \(c.sessionId)\""
        }
        return "cd \(quotedPath(c.cwd)) && \(resume)"
    }

    private static func isSafeSessionId(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x5F || $0 == 0x2D }
    }

    /// Names whatever else holds a Codex conversation, as `ai-todo-open` does when it exits 95.
    public static func writerCheck(for c: Conversation) -> String {
        "~/.ai-remote/bin/ai-todo-status writer \(quote(c.tmuxName)) \(quote(c.sessionId))"
    }

    /// The token is not an argument: install.sh reads `AI_TODO_INSTALL_TOKEN` from the environment,
    /// so it never shows in the process list (and an exported `TODO_API_TOKEN` is never used).
    public static func install(hubURL: String) -> String {
        "scripts/todo/install.sh --hub-url \(quote(hubURL))"
    }

    private static func quote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Keeps a leading `~` outside the quotes so the shell still expands it.
    private static func quotedPath(_ path: String) -> String {
        if path == "~" { return "~" }
        if path.hasPrefix("~/") { return "~/" + quote(String(path.dropFirst(2))) }
        return quote(path)
    }
}
