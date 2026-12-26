# AI Session Remote

An iOS app for managing remote hosts and AI coding sessions.

## Requirements

- Xcode 27 or later (the pinned SwiftTerm release builds with Swift 6.4)
- XcodeGen (`brew install xcodegen`)
- An iOS 17 or later device or simulator

## Generate and open

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
xcodegen generate
open AISessionRemote.xcodeproj
```

The project uses the local `AISessionCore` Swift package and targets iOS 17 or later.
On the first build, Xcode may ask you to enable `SwiftTermBuildInfoPlugin`, which
generates SwiftTerm's build metadata and terminal capability table.

## Terminal Browser on Mac

The Mac app includes [Terminal Browser](https://github.com/zenbu-labs/terminal-browser).
Open a conversation, click the globe next to its tool name, and enter an HTTP or HTTPS
URL. The browser unpacks on first use. The network picker lets you preview from this Mac
or from the conversation's computer. With the remote computer selected,
`http://localhost:3000` opens port 3000 on that computer.

Remote previews use the Mac's OpenSSH configuration, including its SSH agent and
known hosts. The host must accept OpenSSH connections and allow TCP forwarding.
The Mac build downloads and verifies a pinned Terminal Browser archive for each target
architecture. Subsequent builds reuse the verified archives in Derived Data.

## Host prerequisites

Each host must be reachable from the iPhone (the supported setup is a Tailscale-connected
Mac or Linux machine), with:

- Tailscale installed, signed in, and able to resolve or reach the hostname
- `sshd` enabled and accepting the configured user
- `tmux` installed (`brew install tmux` on macOS or `apt install tmux` on Debian/Ubuntu)
- The selected CLI on the SSH user's `PATH`: `claude`, `codex`, `agent`, or `agy`

The app starts and attaches sessions through SSH; it does not install or configure these
host dependencies.

To use Antigravity, install [Antigravity CLI](https://antigravity.google/docs/cli/tutorial) on
the host as the SSH user, then choose **Antigravity** in **New Session**. If prompted,
complete Google’s sign-in in the terminal using the URL and code it shows. Reopen a live
session from the app. To reopen a saved conversation after its tmux session ends, start
Antigravity again in the project directory and use `/resume`, or enter the conversation’s
UUID in **New Session**. Use `/usage` to check your quota.

With current host helpers, **Computer Health** shows the installed Antigravity CLI version
and sign-in state. For Google’s standard install, **Update** runs `agy update` on the host.
Sign in as the SSH user and complete Antigravity’s first-run screens before scheduling
unattended work. If a Todo launch is waiting for first-run setup or workspace trust, open its
pane from the computer’s **Other Sessions** and review the prompt there. A Todo reconnect
waits for a new status report from that pane. If initial message delivery is uncertain,
check the history before sending it again.
An unconfirmed research launch stays with its original attempt. Reopening and linking a
confirmed session resolves it. If the original pane has stopped and you verified it never
received the prompt, use **Resolve…** on the idea’s attempt to confirm and retry.
Restarting a running Antigravity conversation requires explicit confirmation.

With the updated Todo Hub server, choose **Antigravity** when starting a Todo conversation,
adding an agent, or configuring a research attempt or scheduled conversation. The Todo
uses Antigravity’s conversation ID across launches and shows quota usage by model group.
Antigravity uses its own configured MCP servers for these sessions.

## Import an SSH key

In the host editor, choose an unencrypted OpenSSH private key from Files. The parser supports
**Ed25519** and **ECDSA P-256/P-384/P-521** keys in the `openssh-key-v1` format. Generate one
with `ssh-keygen -t ed25519 -N ""` or `ssh-keygen -t ecdsa -b 256 -N ""`, then install the
matching `.pub` key in the host user's `~/.ssh/authorized_keys`.

RSA and passphrase-protected private keys are unsupported by the current SwiftNIO SSH crypto
integration and are rejected. Keep the private key on the device protected by its keychain;
never commit it to this repository.

## Build from the command line

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
xcodebuild -scheme AISessionRemote \
  -destination 'platform=iOS Simulator,name=iPhone 16' \
  build
```

For a physical device, select your Apple Development team in the Xcode project signing
settings. A free Personal Team can install a development build on a device for local testing,
but it cannot create TestFlight builds and provisioning typically expires after seven days.
TestFlight distribution requires the paid Apple Developer Program, an App Store Connect app,
and an archive signed with a distribution profile.

## Mac release and automatic updates

The **Release Mac app** workflow builds a universal Mac app for relevant pushes to
`main` and publishes it to the repository’s `mac-latest` release. Its manifest
advances only after the archive for that build is available. To activate it,
configure the repository Actions secrets `MAC_SIGNING_P12` (base64-encoded PKCS#12
containing an Apple Development certificate and its private key for team
`233QTK6KCL`) and `MAC_SIGNING_PASSWORD` (the export password). Run the workflow on
`main` to publish the first release.

Choose **AI Session Remote → Check for Updates…** to download and verify the
latest release. **Install and Restart** replaces the app after it quits and
opens it again. The updater keeps the previous build until the new app confirms
that it finished launching. If the new app crashes during startup or fails to
confirm, the updater restores the previous build. Manual and background updates
both use the installation in `~/Applications`.

Only one installed copy runs at a time. When the installed app starts, it quits any
older installed copy, so after an update the new build is the one left. Development
and test builds are not affected. `rebuild-mac-app.sh` and `deploy-mac-app.sh` report
an error if more than one copy is running when they finish.

Choose **AI Session Remote → Automatic Updates… → Turn On** once per Mac to
enable background checks. If macOS asks for approval, allow AI Session Remote
under Login Items in System Settings. The built-in updater checks at login
and every 15 minutes in a logged-in session. It updates when the app is closed,
verifies startup in a hidden launch, and then closes the app. If the app is open, it
updates itself once nobody has used the Mac for 15 minutes, and reopens on the same
conversation. It waits while a dialog, a sheet or a second window is open, or while a
text field or a changed job form holds something unsent. It retries failed downloads on the
next check and skips a build that already failed startup until a new release
appears or you retry manually.

The updater checks the archive’s SHA-256 checksum before unpacking it. It then
verifies the Apple Development signature, team, app identifier, and commit
embedded in the signed bundle before swapping the app. It skips
downgrades and divergent builds. Updater errors are logged to macOS unified
logging under subsystem `com.aisessionremote.mac` and category `AppUpdater`. Use
`scripts/rebuild-mac-app.sh` for local development installs.

### Deploy a local build to the Macs

From a clean, committed checkout on the signing Mac, run:

```sh
ai-session-remote/scripts/deploy-mac-app.sh
```

This builds once and updates this Mac and the other Macs listed in
`~/.ai-remote/hosts.conf` over SSH. That file has one `user@host` per line, an
optional label after it, and `#` comments. The entry labelled `pi` (the hub's
Raspberry Pi) is skipped here; `setup-aisession-hosts.sh` uses every entry, and
`measure_stage1_latency.sh` and `delay_proxy.py` use the `pi` one. The scripts
exit 64 when the file is missing. To update this Mac and a subset of the others,
pass their `user@host` destinations.
Deployments use the existing `~/.ssh/id_ed25519_aisession` key by default and
require known SSH host keys. Set `AISESSION_DEPLOY_KEY` to select a different key.
A running app is asked to quit before the verified bundle replaces it, then
reopens. Each result reports the installed commit, the running commit when
known, and whether startup was confirmed. Unreachable Macs are listed
separately. The script continues the rollout when one Mac fails. Quit the app
on that Mac if needed and rerun the script. Deploy the same commit through GitHub, or a descendant, to
return a locally deployed build to the public update channel.

The Pi release workflow checks real full-access and scoped responses for the
todo, computer, conversation, and project lists with the Swift decoders from
the supported Mac baseline and the latest published Mac revision. Run
`scripts/check-hub-compatibility.sh` locally to check the supported baseline.

For hub response changes, deploy additive changes first and release clients
that can decode both formats. Keep serving old required fields until every
supported Mac has moved to the new client, including machines that are offline
or still have the app open. This allows the hub and Mac releases to run on
independent schedules.

## Sessions and metadata

Session names are slugs (`[a-z0-9-]+`) and are namespaced by tool as
`ai/<tool>/<slug>` (for example, `ai/claude/globex-revenue`). The app creates and attaches
these sessions through `tmux`; it does not rename arbitrary pre-existing tmux sessions.
On the host, session metadata is stored under `~/.ai-remote/` so the app can associate
sessions with their tool, working directory, and display title. This directory is host data
and should be included in backups if that metadata matters.

## Adding hosts from the command line (Mac)

The Mac app can add SSH hosts without the host editor, then exit:

```sh
"/path/to/AI Session Remote.app/Contents/MacOS/AI Session Remote" \
  --add-host "<mac3>" <user>@192.0.2.20 ~/.ssh/id_ed25519_aisession \
  --add-host "this Mac" me@192.0.2.40:22 ~/.ssh/id_ed25519_aisession
```

- Each key must be an unencrypted Ed25519 or ECDSA key. It is stored in the app's Keychain, the same as when you pick it in the editor. The Mac app is signed with the Apple Development certificate for team 233QTK6KCL so that prompt does not come back on every rebuild. After this signing change, click Always Allow once for keys already stored.
- If a host with the same user, hostname and port already exists, its key is replaced instead of adding a duplicate.
- Open the app normally afterwards.

## Todo conversations

Each todo in todo-server can have one Claude conversation on the computer assigned to its
section (Sp / I / Si / P). todo-server only stores the mapping; the app SSHes to the computer
and runs a helper there. Install the helpers on every computer that hosts conversations:

```sh
export AI_TODO_INSTALL_TOKEN=...       # install.sh reads the token from the environment
scripts/todo/install.sh --hub-url http://192.0.2.10:8080
scripts/todo/install.sh --dry-run      # show what would change
scripts/todo/install.sh --uninstall    # remove scripts, hooks and the tmux line
```

Pass the token in the `AI_TODO_INSTALL_TOKEN` environment variable, not as `--token TOKEN`: an
argument shows in the process list of every user on the computer. `--token` still works but is
deprecated, and wins over the variable when both are given. install.sh ignores `TODO_API_TOKEN`
in the environment: shells and MCP sessions export it, and a re-run there would write the full
token back into a conf that should hold only the computer's helper token. The app's
`--hub-token` launch argument follows the same rule: it reads `AI_TODO_INSTALL_TOKEN` when
`--hub-token` is not given.

The installer is safe to re-run. It sets up:

- `~/.ai-remote/bin/ai-todo-open <tmux_name> <cwd> <session_id> [claude|codex]`: the command
  the app runs. It attaches to the todo's tmux session if it is running. Otherwise:
  - Claude (the default) starts `claude --session-id <id>`, or `claude --resume <id>` once the
    conversation exists in `~/.claude/projects`, so a reboot or a closed conversation picks up
    where it left off.
  - Codex runs `codex resume <id> --approve-for-me` for a linked, existing conversation,
    or `codex --approve-for-me` for a new one. New and resumed Codex sessions use automatic
    approval review with the workspace-write sandbox. Attaching keeps a running session's
    current permissions. This requires a Codex CLI that supports `--approve-for-me`.
    It exits 94 for a missing conversation id, because Codex can't start one with a chosen id.
    It exits 95 when another Codex holds the conversation's writer lock (Codex's shared server,
    the ChatGPT app, a codex in another terminal), naming the process instead of resuming into
    Codex's "This conversation is open in another app" screen. `ai-todo-status writer <tmux_name> <id>`
    prints the same explanation; the app shows that command on its "open in another Codex" screen.
- `~/.ai-remote/bin/ai-todo-sessions`: lists, deletes and prunes this computer's Claude Code and
  Codex conversations, so the app can link existing ones to todos.
  - `list --json [--tool claude|codex] [--limit N]` prints the newest first, with title, folder,
    prompt count, and whether it is running (and in which tmux session). Empty Claude
    transcripts and Codex sub-agent threads are skipped.
  - `delete <claude|codex> <id> [--permanent]` removes a Claude conversation's files, or archives
    a Codex one (`codex delete` with `--permanent`). It refuses while the conversation is running.
  - `prune --older-than DAYS [--tool T] [--yes]` targets conversations unused for DAYS that aren't
    running or linked to a todo. It asks todo-server which ones are linked, and refuses if it
    can't reach it. Without `--yes` it only lists what it would delete.
- `~/.ai-remote/bin/ai-todo-limits --tool claude|codex|cursor [--session ID]`: the limits for that
  tool's login on this computer. The chat shows a 5-hour, weekly, or monthly figure only when
  that login has one. Tokens stay on the computer; the script prints percents and reset times.
- `~/.ai-remote/bin/ai-todo-transcript <claude|codex|cursor> <id>`: one conversation's user and
  assistant text, read when you duplicate it into another tool. It does not call a model. Exit 94
  when the conversation has no transcript on this computer, or one with no text.
- `~/.ai-remote/bin/ai-todo-hook`: Claude Code hooks merged into `~/.claude/settings.json`.
  `UserPromptSubmit` posts `busy`, `Notification` posts `waiting`, and `Stop` posts `idle` to
  `POST /api/conversations/status`. Only sessions named `ai/claude/todo-*` report.
  - Claude's "waiting for your input" notification after it has finished counts as `idle`, not `waiting`.
  - `PostToolUse` puts the status back to `busy` after you answer a permission prompt. It posts only when the last status sent wasn't already `busy`, which it checks in `~/.ai-remote/hook-state/`.
  - Existing settings and hooks are kept, and the file is backed up before each change.
  - The hook runs in the background with a 3 s limit and always exits 0, so a slow or
    unreachable hub never blocks Claude.
- `~/.ai-remote/bin/ai-todo-codex-notify`: Codex's `notify` program, set in `~/.codex/config.toml`.
  - When a turn completes, it posts `idle` (with `"tool":"codex"`) for conversations in tmux sessions named `ai/codex/todo-*`.
  - Codex allows only one `notify`. If one is already configured, `install.sh` leaves it alone and explains how to proceed.
  - `install.sh --chain-codex-notify` wraps an existing `notify` so both run. `--uninstall` puts the original back.
- `~/.ai-remote/bin/ai-todo-status`: a persistent Claude/Codex status monitor. It reads the managed
  runtime's metadata over its private Unix socket, so approval prompts and questions remain
  waiting until answered, then return to working while the tool runs. It never submits prompts
  or resumes threads. Idle is confirmed once more before reporting completion.
  - Claude is polled through `claude agents --json --all`. A successful main-turn Stop
    can settle an interactive conversation even if that same runtime keeps reporting busy
    while shells remain open. The publisher checks the transcript's final Stop summary
    and retains the completion evidence across heartbeats and service restarts. Pending
    runtime approvals/questions, non-shell background tasks, an unavailable task registry,
    and a different runtime process remain authoritative. New prompts or main-thread tools
    retire completion; SubagentStart/SubagentStop update the remaining agent work. Task
    commands, descriptions and final responses are never copied into status records.
    `scripts/todo/install.sh --claude-status-only` updates the hooks and monitor on a host.
  - Failed deliveries are kept in `~/.ai-remote/status-state/` and retried independently of
    the terminal. Reporter timestamps prevent delayed hooks or retries from undoing a newer state.
    The latest user-turn identity survives coalescing, so a fast or offline result becomes
    unread once even when the hub never received its intermediate busy state.
  - New Codex launches use an observable local runtime with that terminal's MCP settings
    and environment; the monitor also reads the shared managed runtime. The CLI resolver probes normal,
    standalone and nvm installations, skipping broken shims on non-interactive SSH PATHs and
    preferring the installed managed runtime's matching client. App-started terminals skip
    interactive updater menus; no global Codex installation or update policy is changed.
  - macOS installs `com.ai-remote.todo-status` with RunAtLoad and KeepAlive. Other hosts should
    run `ai-todo-status watch` under their user service manager.
  - `scripts/todo/install.sh --status-only` updates this integration without changing the hub
    config, Claude settings or nightly memory jobs. Existing Codex clients outside the managed
    runtime need reconnecting once; future launches are monitored automatically.
  - Run `~/.ai-remote/bin/ai-todo-status doctor` on each host to check the service, runtime,
    hook trust and pending deliveries. `python3 scripts/todo/test-status.py` is offline;
    `python3 scripts/todo/test-codex-live.py` explicitly runs disposable completion, approval,
    interruption, user-input and hub-outage turns using the host's existing Codex login and configured model.
    `python3 scripts/todo/test-codex-terminal.py` checks fresh/resumed terminals, working
    folders, MCP selection and environment in an isolated home.
  - Claude is reconciled through `claude agents --json --all`, including already-open
    interactive and background sessions. Approval prompts and questions remain waiting
    until answered; approved tools return to busy while they execute. Background work
    remains busy between steps, and failed sessions remain waiting for attention.
  - Claude hooks cover permission requests, questions, failed tools, API failures and
    session exit. Claude and Codex use separate outboxes/snapshots, including when their
    session IDs coincide. Delayed hooks cannot undo a newer status or reviewed result.
  - `scripts/todo/install.sh --claude-status-only` updates Claude hooks and the shared
    monitor while preserving Codex settings, hub credentials and nightly jobs. Both
    `CLAUDE_CONFIG_DIR` and `CODEX_HOME` are retained in the monitor's launchd environment.
  - `python3 scripts/todo/test-claude-live.py` runs opt-in native completion, approval,
    question, interruption, failed-tool, hub-outage and saved-resume tests with the host's
    existing login/model and a disposable session; it never approves user conversations.

To rebuild the Mac app you run, use `scripts/rebuild-mac-app.sh`. It builds Release, checks the Apple Development team, and replaces `~/Applications/AI Session Remote.app`. `scripts/build-mac-release.sh` only prints the built `.app` path.

For a Codex terminal stuck on “This conversation is open in another app”, use the
conversation’s **… → Take Over Conversation…** action. After confirmation it stops the
other Codex backend holding the conversation and retries here, keeping saved history.
Other conversations sharing that backend may be interrupted; unsent text may be lost.
The host needs updated todo scripts (`ai-todo-status takeover NAME ID`).
- On Mac, copying a complete code snippet restores its original text from the saved reply
  when there is a unique match. This removes Claude's display wrapping and padding while
  preserving quoted spaces, actual newlines, continuations and heredocs for `!` commands.
  Unmatched/ambiguous selections and unavailable transcripts keep ordinary terminal copying.
- `~/.ai-remote/todo-hub.conf` (mode 600): `TODO_HUB_URL` and `TODO_API_TOKEN` for the hook.
- `~/.ai-remote/tmux.conf`, sourced from `~/.tmux.conf`. Run `tmux source-file ~/.tmux.conf`
  to apply it to a running server. It sets:
  - no Esc delay;
  - `window-size latest`, so the iPhone and Mac can share a session;
  - extended keys, so Shift+Enter reaches Claude;
  - OSC 52 clipboard, mouse, focus events, true color and 50k lines of scrollback.

`scripts/todo/test-todo-scripts.sh` runs everything offline in a sandbox with a temp `HOME`,
fake `claude` and `codex` binaries, a fake hub and a private tmux socket.

## Non-goals

This project does not provide push notifications, a background daemon or always-on service,
or App Store distribution. It is a foreground iOS client for manually managed SSH hosts.

## SSH (`NIOSSHClient`)

`App/AISessionRemote/Services/NIOSSHClient.swift` implements `SSHExecuting` on top of
[`apple/swift-nio-ssh`](https://github.com/apple/swift-nio-ssh).

- **Private keys**: `swift-nio-ssh` has no OpenSSH/PEM parser of its own (CryptoKit can't decrypt
  passphrase-protected keys, so upstream only exposes raw-key initializers — see
  [apple/swift-nio-ssh#94](https://github.com/apple/swift-nio-ssh/issues/94)).
  `OpenSSHPrivateKeyParser.swift` parses the `openssh-key-v1` binary format (the default output
  of `ssh-keygen` since OpenSSH 7.8) to fill that gap. Only **unencrypted Ed25519 and ECDSA
  (P256/P384/P521)** keys are supported; RSA and passphrase-protected keys are rejected with a
  clear error. Generate a compatible key with `ssh-keygen -t ed25519 -N ""`.
- **Host key trust (TOFU)**: `TOFUHostKeyStore` accepts a host's key on first connection and
  pins its SHA-256 fingerprint in `UserDefaults`, keyed by `host:port`; later connections must
  match exactly or the connection fails. This is a v1 stopgap, not a hardened implementation:
  the fingerprint map lives in `UserDefaults` (not Keychain), so it could be wiped/restored
  along with app data, and there's no UI yet to inspect or reset a stored fingerprint. A
  follow-up should move it to the Keychain and add a "forget this host" action.
- **Error mapping**: `SSHRemoteError` has no generic protocol/handshake case. Failures before
  the TCP connection is established (DNS, refused, timeout) map to `.unreachable`; anything
  that fails after TCP connects (handshake, host key rejection, user auth, channel setup) maps
  to `.authenticationFailed`. A non-zero remote exit code is not an error — `exec` always
  returns a normal `SSHExecResult`, and callers like `SessionService` decide if that's a
  failure.
- **Bounded execution / no hangs**: `NIOSSHHandler` is paired with `SSHConnectionErrorHandler`
  (closes the channel on `errorCaught`), matching `apple/swift-nio-ssh`'s own client example.
  Without it, a rejected TOFU host key or failed auth can otherwise leave the connection open
  with nothing to close it, hanging `exec()` forever. Two additional NIO-scheduled deadlines
  back this up: `handshakeDeadlineSeconds` (default 15s, bounds SSH handshake through
  session-channel-open) and `execTimeoutSeconds` (default 30s, bounds the remote command). Both
  only ever force-close a channel, never complete a promise directly, so they can't race a
  "real" completion into a double-fulfillment crash. `ReachabilityProbe` constructs its own
  `NIOSSHClient` with much tighter deadlines (5s/8s/5s) since a reachability check should fail
  fast, and `HostsListView.refreshReachability()` probes all hosts concurrently so one
  unreachable host can't stall the rest.
- **Not yet exercised against a live host**: this was built and proved via `xcodebuild` compile
  only; no manual Tailscale-host `exec`/reachability test was run in this environment. The
  `ExecOutputHandler`/`ReachabilityProbe` flow follows the exec pattern from
  `apple/swift-nio-ssh`'s own `NIOSSHClient` example (session channel → `ExecRequest` →
  capture stdout/stderr/exit status), but should be validated against a real host before
  shipping.
- **Tests**: `App/AISessionRemoteTests` (an `AISessionRemoteTests` unit-test target hosted by
  the app) covers `TOFUHostKeyStore.evaluate` and `OpenSSHPrivateKeyParser` happy/error paths.
  `xcodebuild ... build-for-testing` succeeds, but this environment can't run them
  (`CoreSimulatorService` is unavailable), so they haven't been executed — only compiled.
