import XCTest
@testable import AISessionCore

final class MCPServersTests: XCTestCase {
    private let decoder = TodoHubClient.makeDecoder()
    private let computerJSON = #"{"id":"m1","name":"Sundial","hostname":"h","port":22,"username":"me","created_at":"","updated_at":""}"#

    private func conversationJSON(_ extra: String) -> Data {
        Data("""
        {"todo_id":"t","computer":\(computerJSON),"cwd":"~/x","tool":"claude","tmux_name":"n","session_id":"s","status":"idle","created_at":""\(extra)}
        """.utf8)
    }

    private func conversation(_ servers: [String]?, tool: String = "claude") -> Conversation {
        Conversation(todoId: "t", computer: Computer(id: "m", name: "M", hostname: "h", username: "u"),
                     cwd: "~/code", tool: tool, tmuxName: "n", sessionId: "abc-123", status: .idle, mcpServers: servers)
    }

    // MARK: Decoding

    func testConversationDistinguishesMissingNullAndEmpty() throws {
        XCTAssertNil(try decoder.decode(Conversation.self, from: conversationJSON("")).mcpServers)
        XCTAssertNil(try decoder.decode(Conversation.self, from: conversationJSON(#","mcp_servers":null"#)).mcpServers)
        XCTAssertEqual(try decoder.decode(Conversation.self, from: conversationJSON(#","mcp_servers":[]"#)).mcpServers, [])
        XCTAssertEqual(try decoder.decode(Conversation.self, from: conversationJSON(#","mcp_servers":["grafana","slack"]"#)).mcpServers,
                       ["grafana", "slack"])
    }

    func testComputerAndProjectDefaultsDecodeAndOlderHubsMissThem() throws {
        let old = try decoder.decode(Computer.self, from: Data(computerJSON.utf8))
        XCTAssertNil(old.mcpDefault)
        let withDefault = try decoder.decode(
            Computer.self, from: Data(computerJSON.replacingOccurrences(of: "}", with: #","mcp_default":[]}"#).utf8))
        XCTAssertEqual(withDefault.mcpDefault, [])

        let project = """
        {"id":"p","name":"n","section":"Si","computer":\(computerJSON),"folder":"~/f","mcp_default":["a"]}
        """
        XCTAssertEqual(try decoder.decode(Project.self, from: Data(project.utf8)).mcpDefault, ["a"])
        let bare = """
        {"id":"p","name":"n","section":"Si","computer":\(computerJSON),"folder":"~/f"}
        """
        XCTAssertNil(try decoder.decode(Project.self, from: Data(bare.utf8)).mcpDefault)
    }

    func testServerListDecodesErrorEntriesWithNullKind() throws {
        let json = """
        [{"name":"grafana","kind":"http","summary":"https://g.example/mcp","error":null},
         {"name":"broken","kind":null,"summary":"","error":"invalid JSON"}]
        """
        let servers = try MCPServer.decodeList(Data(json.utf8))
        XCTAssertEqual(servers.map(\.name), ["grafana", "broken"])
        XCTAssertEqual(servers[0].kind, "http")
        XCTAssertNil(servers[0].error)
        XCTAssertNil(servers[1].kind)
        XCTAssertEqual(servers[1].error, "invalid JSON")
        XCTAssertEqual(servers[0].id, "grafana")
    }

    // MARK: Encoding

    private func json<T: Encodable>(_ value: T) throws -> String {
        let encoder = TodoHubClient.makeEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    func testUpdateRequestsEncodeSetClearAndUnchanged() throws {
        XCTAssertEqual(try json(UpdateProjectRequest(mcpDefault: .clear)), #"{"mcp_default":null}"#)
        XCTAssertEqual(try json(UpdateProjectRequest(mcpDefault: .set(["a", "b"]))), #"{"mcp_default":["a","b"]}"#)
        XCTAssertEqual(try json(UpdateProjectRequest(mcpDefault: .set([]))), #"{"mcp_default":[]}"#)
        XCTAssertEqual(try json(UpdateProjectRequest(name: "x")), #"{"name":"x"}"#)
        XCTAssertEqual(try json(UpdateComputerRequest(mcpDefault: .clear)), #"{"mcp_default":null}"#)
        XCTAssertEqual(try json(UpdateComputerRequest()), "{}")
    }

    func testOpenAndSetServersBodies() throws {
        XCTAssertEqual(try json(OpenConversationRequest(tool: "claude")), #"{"tool":"claude","worktrees":true}"#)
        XCTAssertEqual(try json(OpenConversationRequest(tool: "claude", mcpServers: [])), #"{"mcp_servers":[],"tool":"claude","worktrees":true}"#)
        XCTAssertEqual(try json(SetConversationServersRequest(mcpServers: nil)), #"{"mcp_servers":null}"#)
        XCTAssertEqual(try json(SetConversationServersRequest(mcpServers: ["a"])), #"{"mcp_servers":["a"]}"#)
    }

    // MARK: Selection

    func testInitialSelectionPrefersTheProject() {
        let computer = Computer(id: "m", name: "M", hostname: "h", username: "u", mcpDefault: ["c"])
        let project = Project(id: "p", name: "P", computer: computer, folder: "~/p", mcpDefault: ["p"])
        let bare = Project(id: "q", name: "Q", computer: computer, folder: "~/q")
        let none = Project(id: "r", name: "R", computer: computer, folder: "~/r", mcpDefault: [])
        XCTAssertEqual(MCPSelection.initial(project: project, computer: computer), ["p"])
        XCTAssertEqual(MCPSelection.initial(project: bare, computer: computer), ["c"])
        XCTAssertEqual(MCPSelection.initial(project: nil, computer: computer), ["c"])
        XCTAssertEqual(MCPSelection.initial(project: none, computer: computer), [])
        XCTAssertNil(MCPSelection.initial(project: nil, computer: Computer(id: "m", name: "M", hostname: "h", username: "u")))
    }

    // MARK: Commands

    func testOpenTodoConversationMcpFlag() {
        let base = TmuxCommandBuilder.openTodoConversation(tmuxName: "n", cwd: "~/x", sessionId: "s")
        XCTAssertEqual(TmuxCommandBuilder.openTodoConversation(tmuxName: "n", cwd: "~/x", sessionId: "s", mcpServers: nil), base)
        XCTAssertTrue(base.hasSuffix(#"exec "$HOME/.ai-remote/bin/ai-todo-open" 'n' '~/x' 's'"#))

        let none = TmuxCommandBuilder.openTodoConversation(tmuxName: "n", cwd: "~/x", sessionId: "s", mcpServers: [])
        XCTAssertTrue(none.hasSuffix(#"exec "$HOME/.ai-remote/bin/ai-todo-open" --mcp '' 'n' '~/x' 's'"#), none)

        let two = TmuxCommandBuilder.openTodoConversation(tmuxName: "n", cwd: "~/x", sessionId: "s", tool: "codex", mcpServers: ["grafana", "slack"])
        XCTAssertTrue(two.hasSuffix(#"exec "$HOME/.ai-remote/bin/ai-todo-open" --mcp 'grafana,slack' 'n' '~/x' 's' 'codex'"#), two)

        let cursor = TmuxCommandBuilder.openTodoConversation(tmuxName: "n", cwd: "~/x", sessionId: "s", tool: "cursor", mcpServers: ["a"])
        XCTAssertFalse(cursor.contains("--mcp"))
    }

    func testFreshTodoConversationMcpFlag() {
        let base = TmuxCommandBuilder.freshTodoConversation(tmuxName: "n", cwd: "~/x", tool: "codex")
        XCTAssertEqual(TmuxCommandBuilder.freshTodoConversation(tmuxName: "n", cwd: "~/x", tool: "codex", mcpServers: nil), base)
        XCTAssertTrue(base.hasSuffix(#"AI_TODO_OPEN_DETACH=1 exec "$HOME/.ai-remote/bin/ai-todo-open" 'n' '~/x' - 'codex'"#), base)

        let none = TmuxCommandBuilder.freshTodoConversation(tmuxName: "n", cwd: "~/x", tool: "codex", mcpServers: [])
        XCTAssertTrue(none.hasSuffix(#"ai-todo-open" --mcp '' 'n' '~/x' - 'codex'"#), none)

        let two = TmuxCommandBuilder.freshTodoConversation(tmuxName: "n", cwd: "~/x", tool: "codex", mcpServers: ["grafana", "slack"])
        XCTAssertTrue(two.hasSuffix(#"ai-todo-open" --mcp 'grafana,slack' 'n' '~/x' - 'codex'"#), two)

        let cursor = TmuxCommandBuilder.freshTodoConversation(tmuxName: "n", cwd: "~/x", tool: "cursor", mcpServers: ["a"])
        XCTAssertFalse(cursor.contains("--mcp"))
    }

    func testListMCPServersCommand() {
        XCTAssertTrue(TmuxCommandBuilder.listMCPServers().hasSuffix(#"exec "$HOME/.ai-remote/bin/ai-todo-mcp" list --json"#))
    }

    func testForkDetachedWithServersEvaluatesLaunchArgsAfterTheCommand() {
        let args = ["claude", "--resume", "src", "--fork-session"]
        let plain = TmuxCommandBuilder.forkDetached(tmuxName: "n", cwd: "~/x", arguments: args)
        XCTAssertEqual(TmuxCommandBuilder.forkDetached(tmuxName: "n", cwd: "~/x", arguments: args, mcpServers: nil), plain)
        XCTAssertTrue(plain.contains("'claude' '--resume' 'src' '--fork-session' || exit $?"))
        XCTAssertFalse(plain.contains("ai-todo-mcp"))

        let managed = TmuxCommandBuilder.forkDetached(tmuxName: "n", cwd: "~/x", arguments: args, mcpServers: ["a", "b"])
        XCTAssertTrue(managed.contains(#"mcp_args=$("$HOME/.ai-remote/bin/ai-todo-mcp" launch-args claude 'a,b') || exit $?"#), managed)
        XCTAssertTrue(managed.contains("set -- 'claude'"))
        XCTAssertTrue(managed.contains(#"eval "set -- \"\$@\" $mcp_args""#))
        XCTAssertTrue(managed.contains(#"set -- "$@" '--resume' 'src' '--fork-session'"#))
        XCTAssertTrue(managed.contains(#"LC_ALL="${LC_ALL:-en_US.UTF-8}" "$@" || exit $?"#))
    }

    func testCodexHasRolloutCommand() {
        let command = TmuxCommandBuilder.codexHasRollout(sessionId: "019f-x")
        XCTAssertTrue(command.hasPrefix("export PATH="))
        XCTAssertTrue(command.hasSuffix(
            #"[ -n "$(find "${CODEX_HOME:-$HOME/.codex}/sessions" -name 'rollout-*-019f-x.jsonl' -print -quit 2>/dev/null)" ]"#
        ), command)
    }

    #if os(macOS)
    func testCodexHasRolloutExitsZeroOnlyWithTheRollout() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let day = home.appendingPathComponent(".codex/sessions/2026/10/25")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        func status(_ id: String, codexHome: String? = nil) throws -> Int32 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", TmuxCommandBuilder.codexHasRollout(sessionId: id)]
            var environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
            if let codexHome { environment["CODEX_HOME"] = codexHome }
            process.environment = environment
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }
        XCTAssertEqual(try status("abc"), 1)
        try Data().write(to: day.appendingPathComponent("rollout-2026-10-25T00-00-00-abc.jsonl"))
        XCTAssertEqual(try status("abc"), 0)
        XCTAssertEqual(try status("other"), 1)
        XCTAssertEqual(try status("abc", codexHome: home.appendingPathComponent("elsewhere").path), 1)
    }
    #endif

    func testResumeCommandWithAndWithoutServers() {
        XCTAssertEqual(ResumeCommand.string(for: conversation(nil)), "cd ~/'code' && claude --resume abc-123")
        XCTAssertEqual(ResumeCommand.string(for: conversation(["grafana", "slack"])),
                       #"cd ~/'code' && eval "claude $(~/.ai-remote/bin/ai-todo-mcp launch-args claude 'grafana,slack') --resume abc-123""#)
        XCTAssertEqual(ResumeCommand.string(for: conversation([], tool: "codex")),
                       #"cd ~/'code' && eval "codex $(~/.ai-remote/bin/ai-todo-mcp launch-args codex '') resume abc-123""#)
        XCTAssertEqual(ResumeCommand.string(for: conversation(["a"], tool: "cursor")), "cd ~/'code' && agent --resume abc-123")
    }
}

#if os(macOS)
/// Runs the fork command in `/bin/sh` under a temporary HOME: `tmux` is a shell function that
/// runs the pane's command in place, `ai-todo-mcp` and `claude` are stand-ins. The fork's claude
/// must see the env file's variables, as ai-todo-open's tools do.
final class ForkMCPEnvTests: XCTestCase {
    private var home: URL!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".ai-remote/bin"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".ai-remote/mcp"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude/projects/p"), withIntermediateDirectories: true)
        // Two words, one with a space and a quote, so a re-split shows up.
        try script("echo \"--strict-mcp-config --mcp-config '/m/a b.json' 'it'\\\\''s'\"", at: ".ai-remote/bin/ai-todo-mcp")
        try script("""
            out="$HOME/claude.out"
            printf '%s\\n' "${GRAFANA_TOKEN:-unset}" >"$out"
            for a in "$@"; do printf '[%s]' "$a"; done >>"$out"
            : >"$HOME/.claude/projects/p/forked.jsonl"
            """, at: "fake-claude")
    }

    override func tearDownWithError() throws {
        if let home { try? FileManager.default.removeItem(at: home) }
    }

    private func script(_ body: String, at path: String) throws {
        let url = home.appendingPathComponent(path)
        try ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func runFork() throws -> (status: Int32, stdout: String, claude: [String]) {
        let command = TmuxCommandBuilder.forkDetached(
            tmuxName: "ai/claude/todo-f", cwd: home.path,
            arguments: [home.appendingPathComponent("fake-claude").path, "--resume", "src", "--fork-session"],
            mcpServers: ["a b"]
        )
        // Skip to the pane's command (after `--`) and run it here.
        let tmux = #"tmux() { [ "$1" = new-session ] || return 0; while [ "$1" != -- ]; do shift; done; shift; "$@"; }"#
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", tmux + "\n" + command]
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = Pipe()
        try process.run()
        let stdout = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let claude = (try? String(contentsOf: home.appendingPathComponent("claude.out"), encoding: .utf8)) ?? ""
        return (process.terminationStatus, String(decoding: stdout, as: UTF8.self),
                claude.split(separator: "\n").map(String.init))
    }

    func testForkWithServersReadsTheEnvFile() throws {
        try "GRAFANA_TOKEN=from-env-file\n".write(to: home.appendingPathComponent(".ai-remote/mcp/env"), atomically: true, encoding: .utf8)
        let result = try runFork()
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.stdout, "created forked\n")
        XCTAssertEqual(result.claude, [
            "from-env-file",
            "[--strict-mcp-config][--mcp-config][/m/a b.json][it's][--resume][src][--fork-session]",
        ])
    }

    func testForkWithServersWithoutAnEnvFile() throws {
        let result = try runFork()
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.claude.first, "unset")
        XCTAssertEqual(result.claude.last, "[--strict-mcp-config][--mcp-config][/m/a b.json][it's][--resume][src][--fork-session]")
    }
}
#endif
