#!/usr/bin/env bash
# Offline tests for scripts/todo: ai-todo-open, ai-todo-review, ai-todo-sessions, ai-todo-hook, ai-todo-mcp, tmux.conf, install.sh.
# Fully sandboxed: temp HOME, fake claude + codex, fake todo-server, private tmux socket.
# Never touches the real ~/.claude, ~/.tmux.conf, ~/.ai-remote or tmux server.
set -euo pipefail

# Fail loudly unless every test ran. bash reads a script as it goes, so a syntax error halfway
# down, or an edit to this file mid-run, used to end the suite early with exit 0. Run from a
# private copy that parsed cleanly; cleanup() fails any exit that didn't reach the end.
if [[ -z "${AI_TODO_TEST_COPY:-}" ]]; then
  AI_TODO_TEST_SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
  AI_TODO_TEST_COPY="$(mktemp)"
  cp "$0" "$AI_TODO_TEST_COPY"
  if ! bash -n "$AI_TODO_TEST_COPY"; then
    rm -f "$AI_TODO_TEST_COPY"
    echo "FAIL: $0 does not parse" >&2
    exit 1
  fi
  export AI_TODO_TEST_SCRIPT_DIR AI_TODO_TEST_COPY
  exec bash "$AI_TODO_TEST_COPY" "$@"
fi
SCRIPT_DIR="$AI_TODO_TEST_SCRIPT_DIR"
SCRIPT_COPY="$AI_TODO_TEST_COPY"
unset AI_TODO_TEST_SCRIPT_DIR AI_TODO_TEST_COPY
SANDBOX="$(mktemp -d)"
SANDBOX="$(cd "$SANDBOX" && pwd -P)"
# Never reach the real claude, codex or launchctl: drop PATH entries under the real home and
# put guards first. Tests pass their fakes explicitly (AI_TODO_*_BIN, fake launchctl).
GUARD_BIN="${SANDBOX}/guard-bin"
mkdir -p "$GUARD_BIN"
for guarded in claude codex launchctl; do
  printf '#!/bin/sh\necho "%s $*" >>"%s/guard.log"\nexit 99\n' "$guarded" "$SANDBOX" >"${GUARD_BIN}/${guarded}"
  chmod +x "${GUARD_BIN}/${guarded}"
done
PATH="${GUARD_BIN}:$(printf '%s' "$PATH" | tr ':' '\n' | grep -v "^${HOME}" | paste -sd: -)"
export PATH
export HOME="${SANDBOX}/home"
export PYTHONDONTWRITEBYTECODE=1  # tests import ai_todo_redact.py from the source tree
# install.sh honours CODEX_HOME; never let it point at a real Codex config.
unset CODEX_HOME
mkdir -p "$HOME"
SOCK="aitodo-test-$$"
export AI_TODO_TMUX_SOCKET="$SOCK"
HUB_PID=""
EXTRA_PIDS=""

cleanup() {
  local status=$?
  tmux -L "$SOCK" kill-server >/dev/null 2>&1 || true
  tmux -L "${SOCK}-mcpenv" kill-server >/dev/null 2>&1 || true
  for pid in $HUB_PID $EXTRA_PIDS; do
    kill "$pid" >/dev/null 2>&1 || true
    wait "$pid" 2>/dev/null || true
  done
  rm -rf "$SANDBOX" "$SCRIPT_COPY" ${FX:+"$FX"}
  if [[ -z "$SUITE_COMPLETE" ]]; then
    echo "FAIL: suite stopped early after ${passes} passes" >&2
    ((status != 0)) || status=1
  fi
  exit "$status"
}
SUITE_COMPLETE=""
passes=0
trap cleanup EXIT

pass() { echo "PASS: $*"; passes=$((passes + 1)); }
fail() { echo "FAIL: $*" >&2; exit 1; }

# Fake claude: records its cwd and arguments, then stays alive like a real session.
FAKE_CLAUDE="${SANDBOX}/bin/claude"
CLAUDE_LOG="${SANDBOX}/claude.log"
mkdir -p "${SANDBOX}/bin"
cat >"$FAKE_CLAUDE" <<EOF
#!/bin/sh
echo "\$(pwd -P) \$*" >>"$CLAUDE_LOG"
exec sleep 300
EOF
chmod +x "$FAKE_CLAUDE"
export AI_TODO_CLAUDE_BIN="$FAKE_CLAUDE"

OPEN="${SCRIPT_DIR}/ai-todo-open"
HOOK="${SCRIPT_DIR}/ai-todo-hook"
SID="9b2f6c3e-1d4a-4e7b-8c55-2f0e8a1b7d90"
NAME="ai/claude/todo-0f3a9c21"
mkdir -p "${HOME}/programming"

wait_for_log_lines() {
  for _ in $(seq 1 50); do
    [[ -f "$CLAUDE_LOG" && $(wc -l <"$CLAUDE_LOG") -ge $1 ]] && return 0
    sleep 0.1
  done
  fail "fake claude did not start (expected $1 log lines)"
}

# --- ai-todo-open -----------------------------------------------------------

for args in "ai/claude/other x $SID" "ai/claude/todo-Bad ~ $SID" "$NAME ~ not-a-uuid" "$NAME ~" \
  "--mcp" "$NAME ~ $SID --mcp grafana" "$NAME --mcp grafana ~ $SID" "--mcp grafana --mcp slack $NAME ~ $SID"; do
  # shellcheck disable=SC2086
  if AI_TODO_OPEN_DETACH=1 "$OPEN" $args >/dev/null 2>&1; then
    fail "ai-todo-open accepted bad arguments: $args"
  fi
done
pass "ai-todo-open rejects bad tmux names, session ids and argument counts, and --mcp anywhere but first"

# tmux without CLIENT_UTF8 rewrites Cyrillic and symbols as underscores.
grep -q 'exec tmux -u ' "$OPEN" || fail "ai-todo-open must exec tmux -u (UTF-8 client)"
grep -q ' -u "$@"' "$OPEN" || fail "ai-todo-open must pass -u for a private tmux socket too"
grep -q 'LANG=$session_lang' "$OPEN" || fail "ai-todo-open must give new sessions a UTF-8 locale"
pass "ai-todo-open attaches with UTF-8 so Cyrillic and symbols are not replaced"

out="$(AI_TODO_OPEN_DETACH=1 "$OPEN" "$NAME" '~/programming' "$SID")"
[[ "$out" == created ]] || fail "first open printed '$out', expected created"
tmux -L "$SOCK" has-session -t "=$NAME" || fail "tmux session $NAME was not created"
wait_for_log_lines 1
[[ "$(tail -n 1 "$CLAUDE_LOG")" == "${HOME}/programming --session-id ${SID}" ]] \
  || fail "unexpected claude start: $(tail -n 1 "$CLAUDE_LOG")"
pass "first open creates the tmux session in the expanded ~ cwd with --session-id"

out="$(AI_TODO_OPEN_DETACH=1 "$OPEN" "$NAME" '~/programming' "$SID")"
[[ "$out" == attach ]] || fail "second open printed '$out', expected attach"
sleep 0.3
[[ $(wc -l <"$CLAUDE_LOG") -eq 1 ]] || fail "second open started claude again"
pass "second open attaches to the running session without starting claude again"

# The apps read Claude's and Codex's questions off the bottom of the screen; tmux's
# status bar must not sit under them. A session from before this change loses it on attach.
[[ "$(tmux -L "$SOCK" show-options -v -t "=$NAME:" status)" == off ]] \
  || fail "a new conversation session still shows the tmux status bar"
tmux -L "$SOCK" set-option -t "=$NAME:" status on
out="$(AI_TODO_OPEN_DETACH=1 "$OPEN" "$NAME" '~/programming' "$SID")"
[[ "$out" == attach ]] || fail "status-bar reopen printed '$out', expected attach"
[[ "$(tmux -L "$SOCK" show-options -v -t "=$NAME:" status)" == off ]] \
  || fail "attaching did not turn off the status bar of an older session"
pass "conversation sessions have no tmux status bar, older ones lose it on attach"

# A hand-off reaches a new Claude conversation as its first message (Add agent).
HO_NAME="ai/claude/todo-0f3a9c23"; HO_SID="9b2f6c3e-1d4a-4e7b-8c55-2f0e8a1b7d93"
printf 'Summary: fix the login.\nSecond line' >"${SANDBOX}/handoff.txt"
before=$(wc -l <"$CLAUDE_LOG")
out="$(AI_TODO_OPEN_DETACH=1 "$OPEN" --prompt-file "${SANDBOX}/handoff.txt" "$HO_NAME" '~/programming' "$HO_SID")"
[[ "$out" == created ]] || fail "hand-off open printed '$out'"
wait_for_log_lines $((before + 1))
grep -q -- "--session-id ${HO_SID} Summary: fix the login." "$CLAUDE_LOG" || fail "claude did not get the hand-off as its first message: $(tail -n 2 "$CLAUDE_LOG")"
[[ ! -e "${SANDBOX}/handoff.txt" ]] || fail "the hand-off file was left behind"
tmux -L "$SOCK" kill-session -t "=$HO_NAME"
pass "ai-todo-open gives a new Claude conversation its hand-off as the first message, and deletes the file"
# A long hand-off (a whole conversation) never goes through tmux's command line, which
# refuses about 16 KB: the session reads it from the file.
HO2_NAME="ai/claude/todo-0f3a9c25"; HO2_SID="9b2f6c3e-1d4a-4e7b-8c55-2f0e8a1b7d95"
python3 -c 'import sys; open(sys.argv[1], "w").write("Transcript start. " + "word " * 8000 + "THE END")' "${SANDBOX}/handoff-long.txt"
before=$(wc -l <"$CLAUDE_LOG")
out="$(AI_TODO_OPEN_DETACH=1 "$OPEN" --prompt-file "${SANDBOX}/handoff-long.txt" "$HO2_NAME" '~/programming' "$HO2_SID" 2>"${SANDBOX}/ho2.err")" \
  || fail "a 40 KB hand-off failed to start: $(cat "${SANDBOX}/ho2.err")"
wait_for_log_lines $((before + 1))
tail -n 1 "$CLAUDE_LOG" | grep -q -- "--session-id ${HO2_SID} Transcript start\. word .*THE END$" || fail "the long hand-off did not arrive whole"
for _ in $(seq 1 30); do [[ -e "${SANDBOX}/handoff-long.txt" ]] || break; sleep 0.1; done
[[ ! -e "${SANDBOX}/handoff-long.txt" ]] || fail "the long hand-off file was left behind"
tmux -L "$SOCK" kill-session -t "=$HO2_NAME"
# Attaching to a running session uses no prompt, and the file still goes.
printf 'unused' >"${SANDBOX}/handoff-unused.txt"
AI_TODO_OPEN_DETACH=1 "$OPEN" --prompt-file "${SANDBOX}/handoff-unused.txt" "$NAME" '~/programming' "$SID" >/dev/null
[[ ! -e "${SANDBOX}/handoff-unused.txt" ]] || fail "an attach left the hand-off file behind"
pass "a long hand-off reaches the tool whole (read inside the session, not through tmux's command line); an attach removes the file"

# The running-session fast path comes before the tool lookup: no claude binary needed.
out="$(AI_TODO_CLAUDE_BIN=/nonexistent PATH=/usr/bin:/bin:"$(dirname "$(command -v tmux)")" \
  AI_TODO_OPEN_DETACH=1 "$OPEN" "$NAME" '~/programming' "$SID")"
[[ "$out" == attach ]] || fail "a running session should attach before the tool checks, printed '$out'"
pass "a running session attaches before the checks a new one needs"

tmux -L "$SOCK" kill-session -t "=$NAME"
mkdir -p "${HOME}/.claude/projects/-home-programming"
touch "${HOME}/.claude/projects/-home-programming/${SID}.jsonl"
out="$(AI_TODO_OPEN_DETACH=1 "$OPEN" "$NAME" '~/programming' "$SID")"
[[ "$out" == resumed ]] || fail "open after restart printed '$out', expected resumed"
wait_for_log_lines 2
[[ "$(tail -n 1 "$CLAUDE_LOG")" == "${HOME}/programming --resume ${SID}" ]] \
  || fail "unexpected claude resume: $(tail -n 1 "$CLAUDE_LOG")"
pass "open after the session died resumes the conversation with --resume"

if AI_TODO_OPEN_DETACH=1 "$OPEN" "ai/claude/todo-missing" '~/nope' "$SID" >/dev/null 2>&1; then
  fail "open accepted a missing cwd"
else
  [[ $? -eq 93 ]] || fail "missing cwd should exit 93"
fi
pass "open exits 93 when the cwd does not exist"

# Unattended starts (the scheduler runner): --detached, --prompt-file, --auto-approve.
U_NAME=ai/claude/todo-unattended1
U_SID=$(python3 -c 'import uuid; print(uuid.uuid4())')
U_PROMPT="${SANDBOX}/prompt.txt"
printf 'Research the parser.\nKeep it short.' >"$U_PROMPT"
lines_before=$(wc -l <"$CLAUDE_LOG")
out="$("$OPEN" --detached --auto-approve --prompt-file "$U_PROMPT" "$U_NAME" '~/programming' "$U_SID" claude)" \
  || fail "unattended open failed"
[[ "$out" == created ]] || fail "unattended open printed '$out'"
pass "open_detached_does_not_attach: --detached starts the session and returns"
wait_for_log_lines $((lines_before + 1))
python3 - "$CLAUDE_LOG" "$HOME" "$U_SID" <<'PY' || fail "unattended claude argv wrong: $(tail -n 2 "$CLAUDE_LOG")"
import sys
log, home, sid = sys.argv[1:4]
text = open(log).read()
want = "%s/programming --session-id %s --permission-mode auto Research the parser.\nKeep it short." % (home, sid)
assert text.rstrip("\n").endswith(want), repr(text[-300:])
PY
[[ ! -e "$U_PROMPT" ]] || fail "the prompt file was not removed"
pass "open_prompt_file_becomes_initial_prompt_claude"
pass "open_auto_approve_claude_flag"
tmux -L "$SOCK" kill-session -t "=$U_NAME"
mkdir -p "${HOME}/.claude/projects/-home-programming" && touch "${HOME}/.claude/projects/-home-programming/${U_SID}.jsonl"
printf 'Ignored on resume' >"$U_PROMPT"
lines_before=$(wc -l <"$CLAUDE_LOG")
out="$("$OPEN" --detached --prompt-file "$U_PROMPT" "$U_NAME" '~/programming' "$U_SID" claude)"
[[ "$out" == resumed ]] || fail "unattended resume printed '$out'"
wait_for_log_lines $((lines_before + 1))
# Started with --auto-approve and nothing in the transcript yet: the saved setting comes back.
[[ "$(tail -n 1 "$CLAUDE_LOG")" == "${HOME}/programming --resume ${U_SID} --permission-mode auto" ]] \
  || fail "resume got the prompt or lost auto mode: $(tail -n 1 "$CLAUDE_LOG")"
tmux -L "$SOCK" kill-session -t "=$U_NAME"
pass "open_prompt_ignored_on_resume"
pass "open_resume_keeps_saved_auto_approve"
# The transcript's latest settings win: a /model switch and a Shift+Tab to plan mode come
# back; manual mode needs no flag; a conversation that never chose a model gets none.
cat >"${HOME}/.claude/projects/-home-programming/${U_SID}.jsonl" <<JSONL
{"type":"user","permissionMode":"auto","message":{"role":"user","content":"hi"}}
{"type":"assistant","message":{"model":"claude-sonnet-5-5","role":"assistant"}}
{"type":"user","permissionMode":"plan","message":{"role":"user","content":"/model"}}
{"type":"assistant","isSidechain":true,"message":{"model":"claude-haiku-5-5"}}
{"type":"assistant","message":{"model":"claude-opus-5-5[1m]","role":"assistant"}}
JSONL
lines_before=$(wc -l <"$CLAUDE_LOG")
out="$("$OPEN" --detached "$U_NAME" '~/programming' "$U_SID" claude)"
[[ "$out" == resumed ]] || fail "settings resume printed '$out'"
wait_for_log_lines $((lines_before + 1))
[[ "$(tail -n 1 "$CLAUDE_LOG")" == "${HOME}/programming --resume ${U_SID} --permission-mode plan --model claude-opus-5-5[1m]" ]] \
  || fail "resume lost the latest model or mode: $(tail -n 1 "$CLAUDE_LOG")"
tmux -L "$SOCK" kill-session -t "=$U_NAME"
D_NAME=ai/claude/todo-defaults1
D_SID=$(python3 -c 'import uuid; print(uuid.uuid4())')
cat >"${HOME}/.claude/projects/-home-programming/${D_SID}.jsonl" <<JSONL
{"type":"user","permissionMode":"manual","message":{"role":"user","content":"hi"}}
{"type":"assistant","message":{"model":"claude-opus-5-5","role":"assistant"}}
JSONL
lines_before=$(wc -l <"$CLAUDE_LOG")
out="$("$OPEN" --detached "$D_NAME" '~/programming' "$D_SID" claude)"
[[ "$out" == resumed ]] || fail "defaults resume printed '$out'"
wait_for_log_lines $((lines_before + 1))
[[ "$(tail -n 1 "$CLAUDE_LOG")" == "${HOME}/programming --resume ${D_SID}" ]] \
  || fail "a conversation on the default model and manual mode got flags: $(tail -n 1 "$CLAUDE_LOG")"
tmux -L "$SOCK" kill-session -t "=$D_NAME"
pass "open_resume_reapplies_latest_model_and_mode"
U2_NAME=ai/claude/todo-unattended2
U2_SID=$(python3 -c 'import uuid; print(uuid.uuid4())')
lines_before=$(wc -l <"$CLAUDE_LOG")
out="$("$OPEN" --auto-approve --mcp '' --detached "$U2_NAME" '~/programming' "$U2_SID")" || fail "options in another order failed"
[[ "$out" == created ]] || fail "options in another order printed '$out'"
wait_for_log_lines $((lines_before + 1))
tail -n 1 "$CLAUDE_LOG" | grep -q -- "--permission-mode auto" || fail "--auto-approve lost with --mcp: $(tail -n 1 "$CLAUDE_LOG")"
tmux -L "$SOCK" kill-session -t "=$U2_NAME"
if "$OPEN" --mcp a --mcp b --detached "$U2_NAME" '~/programming' "$U2_SID" >/dev/null 2>&1; then fail "two --mcp were accepted"; fi
pass "open_options_any_order_with_mcp"

U3_NAME=ai/claude/todo-model1
U3_SID=$(python3 -c 'import uuid; print(uuid.uuid4())')
lines_before=$(wc -l <"$CLAUDE_LOG")
out="$("$OPEN" --detached --model haiku --effort high "$U3_NAME" '~/programming' "$U3_SID" claude)" || fail "open --model failed"
wait_for_log_lines $((lines_before + 1))
[[ "$(tail -n 1 "$CLAUDE_LOG")" == "${HOME}/programming --session-id ${U3_SID} --model haiku --effort high" ]] || fail "claude --model argv: $(tail -n 1 "$CLAUDE_LOG")"
tmux -L "$SOCK" kill-session -t "=$U3_NAME"
status=0; "$OPEN" --detached --model 'x;rm' "$U3_NAME" '~/programming' "$U3_SID" claude >/dev/null 2>&1 || status=$?
[[ $status -eq 64 ]] || fail "a bad model id exit $status"
pass "open_passes_model_and_effort_to_claude (and refuses a bad id)"

# --- ai-todo-sessions + Codex in ai-todo-open ----------------------------------

SESSIONS="${SCRIPT_DIR}/ai-todo-sessions"
OLD=202001010000   # touch -t timestamp for conversations not used in years
PROJ="${HOME}/.claude/projects/-home-programming"
CODEX_DAY="${HOME}/.codex/sessions/2026/01/02"
mkdir -p "$PROJ" "$CODEX_DAY" "${HOME}/.claude/sessions" "${HOME}/.claude/file-history" "${HOME}/.claude/session-env"

C_NEW=11111111-1111-4111-8111-111111111111     # recent, listed first
C_OLD=22222222-2222-4222-8222-222222222222     # old, unlinked: pruned
C_LINKED=33333333-3333-4333-8333-333333333333  # old, linked to a todo: kept
C_RUN=44444444-4444-4444-8444-444444444444     # old, live per ~/.claude/sessions: kept
C_ARGV=55555555-5555-4555-8555-555555555555    # old, live per `claude --resume <id>` argv: kept
C_STALE=66666666-6666-4666-8666-666666666666   # old, sessions file of a dead pid: pruned
C_EMPTY=77777777-7777-4777-8777-777777777777   # old, no real prompt: unlisted, pruned
C_DEL=88888888-8888-4888-8888-888888888888     # deleted explicitly
X_OLD=019f0000-0000-7000-8000-000000000001     # codex, old: archived by prune
X_LINKED=019f0000-0000-7000-8000-000000000002  # codex, old, linked: kept
X_RUN=019f0000-0000-7000-8000-000000000003     # codex, old, running in tmux: kept
X_SUB=019f0000-0000-7000-8000-000000000004     # codex sub-agent thread: skipped

claude_conv() { # <id> <first prompt> [more prompts...]
  local id=$1 f="${PROJ}/$1.jsonl"; shift
  printf '{"type":"user","cwd":"%s","message":{"role":"user","content":[{"type":"tool_result","content":"x"}]}}\n' "${HOME}/programming" >"$f"
  for p in "$@"; do
    printf '{"type":"user","cwd":"%s","message":{"role":"user","content":"%s"}}\n' "${HOME}/programming" "$p" >>"$f"
    printf '{"type":"assistant","cwd":"%s","message":{"role":"assistant","content":[{"type":"text","text":"ok"}]}}\n' "${HOME}/programming" >>"$f"
  done
}
codex_conv() { # <id> <source json> <prompt>
  local f="${CODEX_DAY}/rollout-2026-01-02T10-00-00-$1.jsonl"
  printf '{"timestamp":"t","type":"session_meta","payload":{"id":"%s","cwd":"%s","source":%s}}\n' "$1" "${HOME}/programming" "$2" >"$f"
  printf '{"timestamp":"t","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<environment_context>x</environment_context>"}]}}\n' >>"$f"
  printf '{"timestamp":"t","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"%s"}]}}\n' "$3" >>"$f"
}

claude_conv "$C_NEW" 'fix   the\nparser' "and add tests"   # \n is a JSON escape: titles collapse whitespace
for id in "$C_OLD" "$C_LINKED" "$C_RUN" "$C_ARGV" "$C_STALE" "$C_DEL"; do claude_conv "$id" "old work $id"; done
printf '{"type":"user","message":{"content":"<command-name>/clear</command-name>"}}\n' >"${PROJ}/${C_EMPTY}.jsonl"
mkdir -p "${PROJ}/${C_DEL}/subagents" "${HOME}/.claude/file-history/${C_DEL}" "${HOME}/.claude/session-env/${C_DEL}" "${HOME}/.claude/file-history/${C_OLD}"
touch "${PROJ}/${C_DEL}/subagents/a.jsonl"
codex_conv "$X_OLD" '"cli"' "codex old work"
codex_conv "$X_LINKED" '"cli"' "codex linked work"
codex_conv "$X_RUN" '"cli"' "codex running work"
codex_conv "$X_SUB" '{"subagent":{"parent":"x"}}' "sub-agent prompt"
C_MCP=99999999-9999-4999-8999-999999999999    # old, running via ai-todo-open --mcp: kept
X_MCP=019f0000-0000-7000-8000-000000000006     # codex, old, running via ai-todo-open --mcp: kept
claude_conv "$C_MCP" "mcp work"
codex_conv "$X_MCP" '"cli"' "codex mcp work"
for f in "$PROJ"/*.jsonl "$CODEX_DAY"/*.jsonl; do
  [[ "$f" == *"$C_NEW"* || "$f" == *"/${SID}.jsonl" ]] || touch -t "$OLD" "$f"
done

# Live processes: a sessions file for C_RUN (alive pid), a dead pid for C_STALE,
# `claude --resume C_ARGV` and `codex resume X_RUN` running inside tmux panes.
sleep 300 &
EXTRA_PIDS="$EXTRA_PIDS $!"
printf '{"pid":%s,"sessionId":"%s"}' "$!" "$C_RUN" >"${HOME}/.claude/sessions/$!.json"
printf '{"pid":999999,"sessionId":"%s"}' "$C_STALE" >"${HOME}/.claude/sessions/999999.json"
mkdir -p "${SANDBOX}/run"
printf '#!/bin/sh\nsleep 300\n' >"${SANDBOX}/run/claude"
printf '#!/bin/sh\nsleep 300\n' >"${SANDBOX}/run/codex"
chmod +x "${SANDBOX}/run/claude" "${SANDBOX}/run/codex"
tmux -L "$SOCK" new-session -d -s argv-claude -- "${SANDBOX}/run/claude" --resume "$C_ARGV"
tmux -L "$SOCK" new-session -d -s argv-codex -- "${SANDBOX}/run/codex" resume "$X_RUN"
# Started by ai-todo-open with --mcp: the MCP flags come before the id, and the env file
# wrapper (/bin/sh -c '... exec "$@"') must leave the tool itself as the pane's process.
mkdir -p "${HOME}/.ai-remote/mcp"
printf '{"mcpServers":{"grafana":{"command":"docker","args":["run","mcp/grafana"]}}}\n' >"${HOME}/.ai-remote/mcp/grafana.json"
printf 'GRAFANA_TOKEN=fake\n' >"${HOME}/.ai-remote/mcp/env"
AI_TODO_CLAUDE_BIN="${SANDBOX}/run/claude" AI_TODO_OPEN_DETACH=1 \
  "$OPEN" --mcp grafana "ai/claude/todo-mcplist" '~/programming' "$C_MCP" >/dev/null || fail "claude --mcp open for list failed"
AI_TODO_CODEX_BIN="${SANDBOX}/run/codex" AI_TODO_OPEN_DETACH=1 \
  "$OPEN" --mcp grafana "ai/codex/todo-mcplist" '~/programming' "$X_MCP" codex >/dev/null || fail "codex --mcp open for list failed"
sleep 0.5

# Fake codex: records archive/delete/resume calls; resume stays alive like a real session.
FAKE_CODEX="${SANDBOX}/bin/codex"
CODEX_LOG="${SANDBOX}/codex.log"
cat >"$FAKE_CODEX" <<EOF
#!/bin/sh
echo "\$(pwd -P) \$*" >>"$CODEX_LOG"
case " \$* " in *" resume "*) exec sleep 300 ;; esac
exit 0
EOF
chmod +x "$FAKE_CODEX"
export AI_TODO_CODEX_BIN="$FAKE_CODEX"

"$SESSIONS" list --json >"${SANDBOX}/list.json"
python3 - "${SANDBOX}/list.json" <<PY || fail "list --json output wrong: $(cat "${SANDBOX}/list.json")"
import json, re, sys
rows = json.load(open(sys.argv[1]))
ids = [r["session_id"] for r in rows]
assert all(set(r) == {"tool","session_id","cwd","title","updated_at","prompts","running","tmux_session"} for r in rows), rows[0]
assert ids[0] == "$C_NEW", ids
assert "$C_EMPTY" not in ids and "$SID" not in ids, "conversations without a real prompt must be skipped"
assert "$X_SUB" not in ids, "codex sub-agent threads must be skipped"
assert {"$X_OLD", "$X_LINKED", "$X_RUN", "$C_OLD"} <= set(ids), ids
new = rows[0]
assert new["tool"] == "claude" and new["cwd"] == "~/programming", new
assert new["title"] == "fix the parser" and new["prompts"] == 2, new
assert re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ", new["updated_at"]), new
times = [r["updated_at"] for r in rows]
assert times == sorted(times, reverse=True), times
by = {r["session_id"]: r for r in rows}
assert by["$X_OLD"]["tool"] == "codex" and by["$X_OLD"]["title"] == "codex old work", by["$X_OLD"]
assert by["$C_RUN"]["running"] and by["$C_RUN"]["tmux_session"] is None, by["$C_RUN"]
assert by["$C_ARGV"]["running"] and by["$C_ARGV"]["tmux_session"] == "argv-claude", by["$C_ARGV"]
assert by["$X_RUN"]["running"] and by["$X_RUN"]["tmux_session"] == "argv-codex", by["$X_RUN"]
assert not by["$C_STALE"]["running"] and not by["$C_OLD"]["running"], "dead or absent processes are not running"
assert by["$C_MCP"]["running"] and by["$C_MCP"]["tmux_session"] == "ai/claude/todo-mcplist", by["$C_MCP"]
assert by["$X_MCP"]["running"] and by["$X_MCP"]["tmux_session"] == "ai/codex/todo-mcplist", by["$X_MCP"]
PY
[[ "$("$SESSIONS" list --json --tool codex --limit 2 | python3 -c 'import json,sys; r=json.load(sys.stdin); print(len(r), {x["tool"] for x in r})')" == "2 {'codex'}" ]] \
  || fail "list --tool/--limit not applied"
pass "list --json: fields, newest first, skips empty and sub-agent conversations, --tool/--limit"
pass "list detects running conversations (sessions file, claude/codex argv, started with --mcp) and their tmux session"
tmux -L "$SOCK" kill-session -t "=ai/claude/todo-mcplist"
tmux -L "$SOCK" kill-session -t "=ai/codex/todo-mcplist"
rm -f "${HOME:?}/.ai-remote/mcp/grafana.json" "${HOME:?}/.ai-remote/mcp/env" "${PROJ:?}/${C_MCP:?}.jsonl" \
  "${CODEX_DAY:?}/rollout-2026-01-02T10-00-00-${X_MCP:?}.jsonl"

if "$SESSIONS" delete claude "$C_RUN" >/dev/null 2>&1; then fail "delete removed a running conversation"; else [[ $? -eq 65 ]] || fail "delete of a running conversation should exit 65"; fi
[[ -f "${PROJ}/${C_RUN}.jsonl" ]] || fail "running conversation's transcript was removed"
if "$SESSIONS" delete codex "$X_RUN" >/dev/null 2>&1; then fail "delete archived a running codex conversation"; fi
pass "delete refuses running conversations"

"$SESSIONS" delete claude "$C_DEL" >/dev/null
[[ ! -e "${PROJ}/${C_DEL}.jsonl" && ! -e "${PROJ}/${C_DEL}" && ! -e "${HOME}/.claude/file-history/${C_DEL}" && ! -e "${HOME}/.claude/session-env/${C_DEL}" ]] \
  || fail "delete left Claude files behind"
[[ -f "${PROJ}/${C_OLD}.jsonl" && -d "${HOME}/.claude/file-history/${C_OLD}" && -f "${PROJ}/${C_NEW}.jsonl" ]] || fail "delete removed another conversation's files"
if "$SESSIONS" delete claude "$C_DEL" >/dev/null 2>&1; then fail "deleting a missing conversation succeeded"; else [[ $? -eq 66 ]] || fail "missing conversation should exit 66"; fi
if "$SESSIONS" delete claude "../../etc" >/dev/null 2>&1; then fail "delete accepted a path as an id"; fi
pass "delete removes only that Claude conversation's transcript, sub-agent dir, file-history and session-env"

"$SESSIONS" delete codex "$X_OLD" >/dev/null
"$SESSIONS" delete codex "$X_OLD" --permanent >/dev/null
[[ "$(cut -d' ' -f2- "$CODEX_LOG")" == "archive ${X_OLD}"$'\n'"delete ${X_OLD}" ]] || fail "codex delete calls wrong: $(cat "$CODEX_LOG")"
: >"$CODEX_LOG"
pass "codex delete archives by default and deletes with --permanent"

# rename: Claude reads the last custom-title line of the transcript, even one another
# process appended while it runs; Codex names threads through its app-server.
"$SESSIONS" rename claude "$C_NEW" $'  Fix the "parser"\n  again ✓  ' >/dev/null || fail "claude rename failed"
python3 - "${PROJ}/${C_NEW}.jsonl" "$C_NEW" <<'PY' || fail "claude rename line wrong: $(tail -1 "${PROJ}/${C_NEW}.jsonl")"
import json, sys
lines = open(sys.argv[1], encoding="utf-8").read().splitlines()
assert json.loads(lines[-1]) == {"type": "custom-title", "customTitle": 'Fix the "parser" again ✓', "sessionId": sys.argv[2]}, lines[-1]
assert json.loads(lines[-2])["type"] == "assistant", "rename must append, not rewrite"
PY
before=$(cat "${PROJ}/${C_NEW}.jsonl")
for bad in "claude ../../etc name" "claude ${C_NEW}" "cursor ${C_NEW} name" "bogus ${C_NEW} name"; do
  # shellcheck disable=SC2086
  if "$SESSIONS" rename $bad >/dev/null 2>&1; then fail "rename accepted: $bad"; else [[ $? -eq 64 ]] || fail "rename $bad should exit 64"; fi
done
if "$SESSIONS" rename claude "$C_NEW" $' \n ' >/dev/null 2>&1; then fail "rename accepted a blank name"; else [[ $? -eq 64 ]] || fail "blank name should exit 64"; fi
if "$SESSIONS" rename claude "$C_DEL" "gone" >/dev/null 2>&1; then fail "rename of a missing conversation succeeded"; else [[ $? -eq 66 ]] || fail "missing conversation should exit 66"; fi
[[ "$(cat "${PROJ}/${C_NEW}.jsonl")" == "$before" ]] || fail "a refused rename changed the transcript"
# A transcript without a final newline (Claude mid-write) gets one before our line.
printf '{"type":"user","message":{"content":"x"}}' >>"${PROJ}/${C_OLD}.jsonl"
"$SESSIONS" rename claude "$C_OLD" "Half line" >/dev/null || fail "claude rename after a partial line failed"
tail -2 "${PROJ}/${C_OLD}.jsonl" | python3 -c 'import json,sys; [json.loads(l) for l in sys.stdin]' \
  || fail "rename after a partial line broke the JSONL: $(tail -2 "${PROJ}/${C_OLD}.jsonl")"
touch -t "$OLD" "${PROJ}/${C_OLD}.jsonl"  # still old for the prune tests below
pass "rename claude appends a custom-title line (whitespace collapsed, after a newline); bad args 64, missing 66"

FAKE_APP_SERVER="${SANDBOX}/bin/fake-codex-rename"
RENAME_LOG="${SANDBOX}/codex-rename.log"
cat >"$FAKE_APP_SERVER" <<EOF
#!/usr/bin/env python3
import json, sys
assert sys.argv[1:] == ["app-server"], sys.argv
for line in sys.stdin:
    msg = json.loads(line)
    rid = msg.get("id")
    if rid is None:
        continue
    if msg["method"] == "thread/name/set":
        # A server request reusing the client's id comes first; it is not the answer.
        print(json.dumps({"id": rid, "method": "item/tool/requestUserInput", "params": {}}), flush=True)
        with open("${RENAME_LOG}", "a") as f:
            f.write(json.dumps(msg["params"], ensure_ascii=False) + "\n")
        if msg["params"]["name"] == "refuse":
            print(json.dumps({"id": rid, "error": {"code": -32600, "message": "no rollout found"}}), flush=True)
            continue
    print(json.dumps({"id": rid, "result": {}}), flush=True)
EOF
chmod +x "$FAKE_APP_SERVER"
AI_TODO_CODEX_BIN="$FAKE_APP_SERVER" "$SESSIONS" rename codex "$X_LINKED" "Codex ✓ name" >/dev/null || fail "codex rename failed"
[[ "$(cat "$RENAME_LOG")" == "{\"threadId\": \"${X_LINKED}\", \"name\": \"Codex ✓ name\"}" ]] || fail "codex rename call wrong: $(cat "$RENAME_LOG")"
if AI_TODO_CODEX_BIN="$FAKE_APP_SERVER" "$SESSIONS" rename codex "$X_LINKED" "refuse" >/dev/null 2>"${SANDBOX}/rename.err"; then
  fail "codex rename ignored an app-server error"
fi
grep -q "no rollout found" "${SANDBOX}/rename.err" || fail "codex rename error not reported: $(cat "${SANDBOX}/rename.err")"
if AI_TODO_CODEX_BIN="$FAKE_APP_SERVER" "$SESSIONS" rename codex "019f0000-0000-7000-8000-00000000dead" "x" >/dev/null 2>&1; then
  fail "rename of a codex thread without a rollout succeeded"
else
  [[ $? -eq 66 ]] || fail "codex thread without a rollout should exit 66"
fi
pass "rename codex calls thread/name/set through codex app-server, reports its errors; no rollout 66"

# Fake todo-server listing the linked conversations (one per key name).
LHUB_PORT_FILE="${SANDBOX}/lhub.port"
python3 - "$LHUB_PORT_FILE" "$C_LINKED" "$X_LINKED" <<'PY' &
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
port_path, c_linked, x_linked = sys.argv[1:4]
class Hub(BaseHTTPRequestHandler):
    def do_GET(self):
        body = json.dumps([{"tool": "claude", "session_id": c_linked},
                           {"tool": "codex", "claude_session_id": x_linked}]).encode()
        self.send_response(200 if self.path == "/api/conversations?show=all" else 404)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *args):
        pass
import socket
socket.getfqdn = lambda name="": name or "localhost"  # HTTPServer.server_bind: no reverse DNS (stalls on CI runners)
server = HTTPServer(("127.0.0.1", 0), Hub)
open(port_path, "w").write(str(server.server_port))
server.serve_forever()
PY
EXTRA_PIDS="$EXTRA_PIDS $!"
for _ in $(seq 1 50); do [[ -s "$LHUB_PORT_FILE" ]] && break; sleep 0.1; done
PRUNE_CONF="${SANDBOX}/prune-hub.conf"
printf "TODO_HUB_URL='http://127.0.0.1:%s'\nTODO_API_TOKEN=''\n" "$(cat "$LHUB_PORT_FILE")" >"$PRUNE_CONF"

AI_TODO_HUB_CONF="$PRUNE_CONF" "$SESSIONS" prune --older-than 30 >"${SANDBOX}/prune.txt"
for id in "$C_OLD" "$C_STALE" "$C_EMPTY" "$X_OLD"; do
  grep -q "would delete .* $id " "${SANDBOX}/prune.txt" || fail "dry run did not list $id: $(cat "${SANDBOX}/prune.txt")"
done
for id in "$C_NEW" "$C_LINKED" "$C_RUN" "$C_ARGV" "$X_LINKED" "$X_RUN" "$X_SUB" "$SID"; do
  ! grep -q "$id" "${SANDBOX}/prune.txt" || fail "dry run listed $id, which must be kept"
done
[[ -f "${PROJ}/${C_OLD}.jsonl" && ! -s "$CODEX_LOG" ]] || fail "dry run deleted something"
pass "prune without --yes only lists old, unlinked, non-running conversations"

AI_TODO_HUB_CONF="$PRUNE_CONF" "$SESSIONS" prune --older-than 30d --yes >/dev/null
[[ ! -e "${PROJ}/${C_OLD}.jsonl" && ! -e "${HOME}/.claude/file-history/${C_OLD}" && ! -e "${PROJ}/${C_STALE}.jsonl" && ! -e "${PROJ}/${C_EMPTY}.jsonl" ]] \
  || fail "prune --yes left old conversations"
for id in "$C_NEW" "$C_LINKED" "$C_RUN" "$C_ARGV"; do [[ -f "${PROJ}/${id}.jsonl" ]] || fail "prune --yes removed $id"; done
[[ "$(cut -d' ' -f2- "$CODEX_LOG")" == "archive ${X_OLD}" ]] || fail "prune --yes codex calls wrong: $(cat "$CODEX_LOG")"
: >"$CODEX_LOG"
pass "prune --yes deletes them (Claude files, Codex archive) and keeps linked, running and recent ones"

printf "TODO_HUB_URL='http://127.0.0.1:9'\n" >"${SANDBOX}/down.conf"
claude_conv "$C_OLD" "back again"
touch -t "$OLD" "${PROJ}/${C_OLD}.jsonl"
if AI_TODO_HUB_CONF="${SANDBOX}/down.conf" "$SESSIONS" prune --older-than 30 --yes >/dev/null 2>&1; then
  fail "prune ran with the hub unreachable"
else
  [[ $? -eq 65 ]] || fail "prune with the hub down should exit 65"
fi
[[ -f "${PROJ}/${C_OLD}.jsonl" ]] || fail "prune deleted with the hub unreachable"
pass "prune refuses (exit 65) when todo-server can't be reached"

XNAME="ai/codex/todo-0f3a9c21"
out="$(AI_TODO_OPEN_DETACH=1 "$OPEN" "$XNAME" '~/programming' "$X_LINKED" codex)"
[[ "$out" == resumed ]] || fail "codex open printed '$out', expected resumed"
for _ in $(seq 1 50); do [[ -s "$CODEX_LOG" ]] && break; sleep 0.1; done
[[ "$(cat "$CODEX_LOG")" == "${HOME}/programming resume ${X_LINKED} --approve-for-me" ]] || fail "unexpected codex start: $(cat "$CODEX_LOG")"
[[ "$(AI_TODO_OPEN_DETACH=1 "$OPEN" "$XNAME" '~/programming' "$X_LINKED" codex)" == attach ]] || fail "second codex open did not attach"
if AI_TODO_OPEN_DETACH=1 "$OPEN" "ai/codex/todo-nothere" '~/programming' 019f0000-0000-7000-8000-0000000000ff codex >/dev/null 2>&1; then
  fail "codex open accepted an unknown conversation"
else
  [[ $? -eq 94 ]] || fail "unknown codex conversation should exit 94"
fi
if AI_TODO_OPEN_DETACH=1 "$OPEN" "$NAME" '~/programming' "$X_LINKED" codex >/dev/null 2>&1; then fail "codex open accepted a claude tmux name"; fi
if AI_TODO_OPEN_DETACH=1 "$OPEN" "$XNAME" '~/programming' "$X_LINKED" cursor >/dev/null 2>&1; then fail "cursor open accepted a codex tmux name"; fi
pass "ai-todo-open codex: resumes in tmux, attaches when running, exits 94 for unknown ids, checks tool vs name"

# Another Codex holding the conversation's writer lock: say which one and exit 95 instead of
# leaving the TUI on "This conversation is open in another app". Codex flocks the lock file;
# the holder does the same, with the argv a real holder would have after its arguments.
WLOCK="${HOME}/.codex/thread-writer-locks/${X_RUN}.lock"
mkdir -p "$(dirname "$WLOCK")"
HOLDER="${SANDBOX}/bin/lock-holder"
cat >"$HOLDER" <<'EOF'
#!/usr/bin/env python3
import fcntl, sys, time
handle = open(sys.argv[1], "a")
if sys.argv[2] == "lock":
    fcntl.flock(handle, fcntl.LOCK_EX)
open(sys.argv[3], "w").close()
time.sleep(300)
EOF
chmod +x "$HOLDER"
HOLDER_PID=
start_holder() { # <lock|open> <argv...>: HOLDER_PID once it has the lock file
  local ready="${SANDBOX}/holder.ready" mode=$1
  shift
  rm -f "$ready"
  "$HOLDER" "$WLOCK" "$mode" "$ready" "$@" </dev/null >/dev/null 2>&1 &
  HOLDER_PID=$!
  EXTRA_PIDS="$EXTRA_PIDS $HOLDER_PID"
  for _ in $(seq 1 50); do [[ -e "$ready" ]] && return; sleep 0.1; done
  fail "lock holder never opened the lock"
}
stop_holder() { kill "$HOLDER_PID" 2>/dev/null || true; wait "$HOLDER_PID" 2>/dev/null || true; }
open_held() { # <tmux name>: ai-todo-open's exit status, stderr in held.err
  local status=0
  AI_TODO_OPEN_DETACH=1 "$OPEN" "$1" '~/programming' "$X_RUN" codex >"${SANDBOX}/held.out" 2>"${SANDBOX}/held.err" || status=$?
  echo "$status"
}
saved_codex_log=$(cat "$CODEX_LOG")

start_holder lock app-server --listen unix:// --managed-daemon
[[ "$(open_held ai/codex/todo-held)" == 95 ]] || fail "a conversation the shared server holds should exit 95: $(cat "${SANDBOX}/held.err")"
grep -q "pid ${HOLDER_PID}: Codex's shared server" "${SANDBOX}/held.err" && grep -q 'codex app-server daemon restart' "${SANDBOX}/held.err" \
  || fail "shared server message wrong: $(cat "${SANDBOX}/held.err")"
tmux -L "$SOCK" has-session -t "=ai/codex/todo-held" 2>/dev/null && fail "a held conversation still started a tmux session"
stop_holder

start_holder lock some-other-codex
[[ "$(open_held ai/codex/todo-held)" == 95 ]] || fail "a conversation another Codex holds should exit 95: $(cat "${SANDBOX}/held.err")"
grep -q "pid ${HOLDER_PID}: /" "${SANDBOX}/held.err" && grep -q "stop that process" "${SANDBOX}/held.err" \
  || fail "other Codex message wrong: $(cat "${SANDBOX}/held.err")"
stop_holder

# Another todo's backend (they outlive their tmux session): named, with the session if it runs.
other_sock="${HOME}/.ai-remote/status-state/r/$(printf '%s' ai/codex/todo-other | shasum -a 256 | cut -c1-12).sock"
start_holder lock app-server --listen "unix://${other_sock}"
[[ "$(open_held ai/codex/todo-held)" == 95 ]] || fail "another todo's backend holding it should exit 95: $(cat "${SANDBOX}/held.err")"
grep -q "backend for a todo session that has closed" "${SANDBOX}/held.err" && grep -q "kill ${HOLDER_PID}" "${SANDBOX}/held.err" \
  || fail "closed todo backend message wrong: $(cat "${SANDBOX}/held.err")"
tmux -L "$SOCK" new-session -d -s ai/codex/todo-other -- sleep 300
[[ "$(open_held ai/codex/todo-held)" == 95 ]] || fail "a running todo's backend holding it should exit 95"
grep -q "backend for ai/codex/todo-other, which has it open" "${SANDBOX}/held.err" || fail "running todo backend message wrong: $(cat "${SANDBOX}/held.err")"
tmux -L "$SOCK" kill-session -t "=ai/codex/todo-other"
stop_holder

# Its own backend (same tmux name), or a process with the file open but not locked, doesn't count.
own_sock="${HOME}/.ai-remote/status-state/r/$(printf '%s' ai/codex/todo-held | shasum -a 256 | cut -c1-12).sock"
start_holder lock app-server --listen "unix://${own_sock}"
[[ "$(open_held ai/codex/todo-held)" == 0 && "$(cat "${SANDBOX}/held.out")" == resumed ]] || fail "its own backend's lock blocked the resume: $(cat "${SANDBOX}/held.err")"
tmux -L "$SOCK" kill-session -t "=ai/codex/todo-held"
stop_holder
start_holder open some-reader
[[ "$(open_held ai/codex/todo-held)" == 0 ]] || fail "a file opened without the lock blocked the resume: $(cat "${SANDBOX}/held.err")"
tmux -L "$SOCK" kill-session -t "=ai/codex/todo-held"
stop_holder
printf '%s\n' "$saved_codex_log" >"$CODEX_LOG"
pass "ai-todo-open codex: a conversation another Codex holds exits 95 naming it (shared server, other todo's backend, other); its own backend and unlocked opens don't count"

U_LINKED=4e21e083-3303-468c-a212-e5d1cd2c7515
UNAME="ai/cursor/todo-0f3a9c21"
mkdir -p "${HOME}/.cursor/chats/workspace/${U_LINKED}"
FAKE_AGENT="${SANDBOX}/bin/agent"
AGENT_LOG="${SANDBOX}/agent.log"
cat >"$FAKE_AGENT" <<EOF
#!/bin/sh
if [ "\$1" = status ]; then
  echo "Logged in as test"
  exit 0
fi
echo "\$(pwd -P) \$* store=\${AGENT_CLI_CREDENTIAL_STORE:-}" >>"$AGENT_LOG"
[ "\$1" = --resume ] && exec sleep 300
exit 0
EOF
chmod +x "$FAKE_AGENT"
export AI_TODO_AGENT_BIN="$FAKE_AGENT"
out="$(AI_TODO_OPEN_DETACH=1 "$OPEN" "$UNAME" '~/programming' "$U_LINKED" cursor)"
[[ "$out" == resumed ]] || fail "cursor open printed '$out', expected resumed"
for _ in $(seq 1 50); do [[ -s "$AGENT_LOG" ]] && break; sleep 0.1; done
[[ "$(cat "$AGENT_LOG")" == "${HOME}/programming --resume ${U_LINKED} store=file" ]] || fail "unexpected cursor start: $(cat "$AGENT_LOG")"
[[ "$(AI_TODO_OPEN_DETACH=1 "$OPEN" "$UNAME" '~/programming' "$U_LINKED" cursor)" == attach ]] || fail "second cursor open did not attach"
if AI_TODO_OPEN_DETACH=1 "$OPEN" "ai/cursor/todo-nothere" '~/programming' aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee cursor >/dev/null 2>&1; then
  fail "cursor open accepted an unknown conversation"
else
  [[ $? -eq 94 ]] || fail "unknown cursor conversation should exit 94"
fi
if AI_TODO_OPEN_DETACH=1 "$OPEN" "$NAME" '~/programming' "$U_LINKED" cursor >/dev/null 2>&1; then fail "cursor open accepted a claude tmux name"; fi
if env -u AI_TODO_AGENT_BIN AI_TODO_OPEN_DETACH=1 "$OPEN" "ai/cursor/todo-missingbin" '~/programming' "$U_LINKED" cursor >/dev/null 2>&1; then
  fail "cursor open ran without an agent binary"
else
  [[ $? -eq 90 ]] || fail "missing agent should exit 90"
fi
pass "ai-todo-open cursor: resumes with agent --resume, attaches when running, exits 94 for unknown ids, exits 90 without agent"

# A fresh Codex or Cursor conversation has no id until the tool creates one.
# Codex before 0.163 writes the rollout at startup.
META_CLI='{"type":"session_meta","payload":{"source":"cli"}}'
META_SUB='{"type":"session_meta","payload":{"source":{"subagent":{"other":"guardian"}}}}'
FRESH_CODEX="${SANDBOX}/bin/codex-fresh"
cat >"$FRESH_CODEX" <<EOF
#!/bin/sh
[ "\$*" = --approve-for-me ] || exit 99
mkdir -p "\$HOME/.codex/sessions/2026/10/20"
echo '$META_CLI' > "\$HOME/.codex/sessions/2026/10/20/rollout-2026-10-20T00-00-00-NEWCODX.jsonl"
exec sleep 300
EOF
chmod +x "$FRESH_CODEX"
out="$(AI_TODO_CODEX_BIN="$FRESH_CODEX" AI_TODO_OPEN_DETACH=1 "$OPEN" "ai/codex/todo-new1" '~/programming' - codex)"
[[ "$out" == "created NEWCODX" ]] || fail "fresh codex printed '$out'"
tmux -L "$SOCK" kill-session -t "=ai/codex/todo-new1" 2>/dev/null || true
rm -f "$HOME"/.codex/sessions/2026/10/20/rollout-2026-10-20T00-00-00-NEWCODX.jsonl
PROMPT_CODEX="${SANDBOX}/bin/codex-prompt"
cat >"$PROMPT_CODEX" <<EOF
#!/bin/sh
printf '%s\n' "\$@" >"${SANDBOX}/codex-prompt.args"
[ "\$1" = --approve-for-me ] || exit 99
mkdir -p "\$HOME/.codex/sessions/2026/10/20"
echo '$META_CLI' > "\$HOME/.codex/sessions/2026/10/20/rollout-2026-10-20T00-00-00-PROMPTCX.jsonl"
exec sleep 300
EOF
chmod +x "$PROMPT_CODEX"
printf 'Codex, look at the logs.' >"${SANDBOX}/codex-prompt.txt"
out="$(AI_TODO_CODEX_BIN="$PROMPT_CODEX" "$OPEN" --detached --auto-approve --prompt-file "${SANDBOX}/codex-prompt.txt" "ai/codex/todo-prompt1" '~/programming' - codex)"
[[ "$out" == "created PROMPTCX" ]] || fail "codex with a prompt printed '$out'"
[[ "$(cat "${SANDBOX}/codex-prompt.args")" == "--approve-for-me"$'\n'"-c"$'\n'"sandbox_workspace_write.network_access=true"$'\n'"Codex, look at the logs." ]] || fail "codex prompt argv: $(cat "${SANDBOX}/codex-prompt.args")"
tmux -L "$SOCK" kill-session -t "=ai/codex/todo-prompt1" 2>/dev/null || true
rm -f "$HOME"/.codex/sessions/2026/10/20/rollout-2026-10-20T00-00-00-PROMPTCX.jsonl
pass "open_prompt_file_becomes_initial_prompt_codex"
printf 'Codex, add it.' >"${SANDBOX}/codex-prompt.txt"
out="$(AI_TODO_CODEX_BIN="$PROMPT_CODEX" "$OPEN" --detached --auto-approve --model gpt-6.1-terra --effort ultra --prompt-file "${SANDBOX}/codex-prompt.txt" "ai/codex/todo-prompt2" '~/programming' - codex)"
[[ "$(cat "${SANDBOX}/codex-prompt.args")" == "--approve-for-me"$'\n'"-c"$'\n'"sandbox_workspace_write.network_access=true"$'\n'"-m"$'\n'"gpt-6.1-terra"$'\n'"-c"$'\n''model_reasoning_effort="ultra"'$'\n'"Codex, add it." ]] || fail "codex -m argv (unattended runs reach the hub: network on): $(cat "${SANDBOX}/codex-prompt.args")"
tmux -L "$SOCK" kill-session -t "=ai/codex/todo-prompt2" 2>/dev/null || true
rm -f "$HOME"/.codex/sessions/2026/10/20/rollout-2026-10-20T00-00-00-PROMPTCX.jsonl
pass "open_passes_model_and_ultra_effort_to_codex"

# Codex 0.163 writes the rollout only after the first message. At startup its TUI marks
# the thread under tui-thread-reference-capabilities.
MARKS="${HOME}/.codex/tui-thread-reference-capabilities"
LOCKS="${HOME}/.codex/thread-writer-locks"
mkdir -p "$MARKS" "$LOCKS"
MARK_CODEX="${SANDBOX}/bin/codex-mark"
cat >"$MARK_CODEX" <<EOF
#!/bin/sh
: > "$MARKS/01a16548-895c-7ff3-bbf0-a83014fc8ef9"
: > "$LOCKS/01a16548-895c-7ff3-bbf0-a83014fc8ef9.lock"
exec sleep 300
EOF
chmod +x "$MARK_CODEX"
out="$(AI_TODO_CODEX_BIN="$MARK_CODEX" AI_TODO_OPEN_DETACH=1 "$OPEN" "ai/codex/todo-new2" '~/programming' - codex)"
[[ "$out" == "created 01a16548-895c-7ff3-bbf0-a83014fc8ef9" ]] || fail "fresh codex with a TUI mark printed '$out'"

# Codex started with -c overrides (`--mcp`) runs its own app-server: no TUI mark, only the
# thread's writer lock, held open by the pane's codex process. Another Codex's lock that
# appears meanwhile (not held by this pane) is not the new conversation.
LOCK_CODEX="${SANDBOX}/bin/codex-lock"
cat >"$LOCK_CODEX" <<EOF
#!/bin/sh
: > "$LOCKS/01a17375-0000-7000-8000-00000000f00d.lock"
exec 3>>"$LOCKS/01a17375-2583-7b71-9f1d-26964c5c5219.lock"
exec sleep 300
EOF
chmod +x "$LOCK_CODEX"
out="$(AI_TODO_CODEX_BIN="$LOCK_CODEX" AI_TODO_OPEN_DETACH=1 "$OPEN" "ai/codex/todo-new-lock" '~/programming' - codex)"
[[ "$out" == "created 01a17375-2583-7b71-9f1d-26964c5c5219" ]] || fail "fresh codex holding only its writer lock printed '$out'"
tmux -L "$SOCK" kill-session -t "=ai/codex/todo-new-lock" 2>/dev/null || true
pass "a fresh Codex with only a writer lock (as with --mcp) is found through the lock its pane holds"

# With an ai-todo-status backend, the new conversation is the thread that backend loaded,
# not whatever appears first: another Codex's new thread (here a TUI mark written at once)
# would otherwise be taken for it. Threads the backend already had are not new.
LOADED="${SANDBOX}/backend-loaded"
echo 01a1cccc-0000-7000-8000-00000000c0c0 >"$LOADED"
OWN_CODEX="${SANDBOX}/bin/codex-own"
cat >"$OWN_CODEX" <<EOF
#!/bin/sh
: > "$MARKS/01a1aaaa-0000-7000-8000-00000000a0a0"
sleep 1
echo 01a1bbbb-0000-7000-8000-00000000b0b0 >>"$LOADED"
exec sleep 300
EOF
cat >"${SANDBOX}/fake-backend-status" <<EOF
#!/bin/sh
case "\$1" in
  codex-path) echo "$OWN_CODEX" ;;
  terminal) shift 3; exec "\$@" ;;
  loaded) [ "\$2" = ai/codex/todo-own ] && cat "$LOADED" ;;
esac
EOF
chmod +x "$OWN_CODEX" "${SANDBOX}/fake-backend-status"
out="$(env -u AI_TODO_CODEX_BIN AI_TODO_STATUS_BIN="${SANDBOX}/fake-backend-status" AI_TODO_OPEN_DETACH=1 \
  "$OPEN" "ai/codex/todo-own" '~/programming' - codex)" || fail "fresh codex with its own backend failed: $out"
[[ "$out" == "created 01a1bbbb-0000-7000-8000-00000000b0b0" ]] || fail "fresh codex with its own backend printed '$out'"
tmux -L "$SOCK" kill-session -t "=ai/codex/todo-own" 2>/dev/null || true
pass "a fresh Codex with its own backend is the thread that backend loaded, not another Codex's new one"

# The todo's own window moved to another thread (/clear, /new, a switch): opening the todo
# follows it. The hub link moves to the thread the window shows and nothing is stopped.
DRIFT_OTHER=01a1dddd-0000-7000-8000-00000000d0d0
DRIFT_DIR="${SANDBOX}/drift"
mkdir -p "$DRIFT_DIR"
DRIFT_HUB_LOG="${DRIFT_DIR}/hub.log"
DRIFT_HUB_PORT="${DRIFT_DIR}/hub.port"
python3 - "$DRIFT_HUB_PORT" "$DRIFT_HUB_LOG" "$X_RUN" <<'PY' 2>"${DRIFT_DIR}/hub.err" &
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
port_path, log_path, linked = sys.argv[1:4]
class Hub(BaseHTTPRequestHandler):
    def answer(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0)).decode()
        with open(log_path, "a") as log:
            log.write("%s %s %s %s\n" % (self.command, self.path, self.headers.get("Authorization"), body))
        if self.path == "/api/conversations/resume" and json.loads(body).get("session_id") == linked:
            self.send_response(200)
            self.end_headers()
            self.wfile.write(json.dumps({"conversation_id": "conv-drift", "tmux_name": "x"}).encode())
        elif self.path == "/api/conversations/conv-drift/session":
            self.send_response(204)
            self.end_headers()
        else:
            self.send_response(404)
            self.end_headers()
    do_POST = do_PUT = answer
    def log_message(self, *args):
        pass
import socket
socket.getfqdn = lambda name="": name or "localhost"  # HTTPServer.server_bind: no reverse DNS (stalls on CI runners)
server = HTTPServer(("127.0.0.1", 0), Hub)
open(port_path, "w").write(str(server.server_port))
server.serve_forever()
PY
drift_hub_pid=$!
EXTRA_PIDS="$EXTRA_PIDS $drift_hub_pid"
for _ in $(seq 1 200); do [[ -s "$DRIFT_HUB_PORT" ]] && break; sleep 0.1; done
[[ -s "$DRIFT_HUB_PORT" ]] || fail "the drift test hub did not start: $(cat "${DRIFT_DIR}/hub.err" 2>/dev/null)"
DRIFT_CONF="${DRIFT_DIR}/hub.conf"
printf "TODO_HUB_URL='http://127.0.0.1:%s'\nTODO_HELPER_API_TOKEN='helper-secret'\n" "$(cat "$DRIFT_HUB_PORT")" >"$DRIFT_CONF"
cat >"${SANDBOX}/fake-drift-status" <<EOF
#!/bin/sh
case "\$1" in
  shown) [ -e "$DRIFT_DIR/unknown" ] && exit 1; echo "$DRIFT_OTHER" ;;
  loaded) echo "$DRIFT_OTHER" ;;
esac
EOF
chmod +x "${SANDBOX}/fake-drift-status"
tmux -L "$SOCK" new-session -d -s ai/codex/todo-drift -- sleep 300
drift_pid=$(tmux -L "$SOCK" list-panes -t "=ai/codex/todo-drift:" -F '#{pane_pid}')
out="$(AI_TODO_HUB_CONF="$DRIFT_CONF" AI_TODO_STATUS_BIN="${SANDBOX}/fake-drift-status" AI_TODO_OPEN_DETACH=1 \
  "$OPEN" "ai/codex/todo-drift" '~/programming' "$X_RUN" codex 2>"$DRIFT_DIR/err")" || fail "opening a moved window failed: $(cat "$DRIFT_DIR/err"); hub log: $(cat "$DRIFT_HUB_LOG" 2>/dev/null)"
[[ "$out" == attach ]] || fail "a moved window printed '$out'"
kill -0 "$drift_pid" 2>/dev/null || fail "following the window stopped it"
grep -q "^PUT /api/conversations/conv-drift/session Bearer helper-secret {\"session_id\":\"$DRIFT_OTHER\",\"expected_session_id\":\"$X_RUN\"}" "$DRIFT_HUB_LOG" \
  || fail "the todo's link did not move to the shown thread: $(cat "$DRIFT_HUB_LOG")"
ps_out=$(ps -ax -o command=); [[ "$ps_out" != *helper-secret* ]] || fail "the hub token showed up in ps"  # not ps | grep: grep's own argv matches
# Shown thread unknown (an approval prompt hides the footer): nothing moves, exit 97 as before.
: >"$DRIFT_DIR/unknown"
: >"$DRIFT_HUB_LOG"
status=0
AI_TODO_HUB_CONF="$DRIFT_CONF" AI_TODO_STATUS_BIN="${SANDBOX}/fake-drift-status" AI_TODO_OPEN_DETACH=1 \
  "$OPEN" "ai/codex/todo-drift" '~/programming' "$X_RUN" codex >/dev/null 2>&1 || status=$?
[[ "$status" == 97 ]] || fail "an unknown shown thread should keep exit 97, got $status"
[[ ! -s "$DRIFT_HUB_LOG" ]] || fail "an unknown shown thread still moved the link: $(cat "$DRIFT_HUB_LOG")"
kill -0 "$drift_pid" 2>/dev/null || fail "an unknown shown thread stopped the window"
tmux -L "$SOCK" kill-session -t "=ai/codex/todo-drift" 2>/dev/null || true
pass "ai-todo-open codex: a todo window on another thread (/clear, /new) moves the todo's link to it and stops nothing; unknown: unchanged"

# A Codex that writes both for one thread is still one new conversation.
BOTH_CODEX="${SANDBOX}/bin/codex-both"
cat >"$BOTH_CODEX" <<EOF
#!/bin/sh
mkdir -p "\$HOME/.codex/sessions/2026/10/22"
: > "$MARKS/01a16549-0000-7000-8000-000000000001"
echo '$META_CLI' > "\$HOME/.codex/sessions/2026/10/22/rollout-2026-10-22T00-00-00-01a16549-0000-7000-8000-000000000001.jsonl"
exec sleep 300
EOF
chmod +x "$BOTH_CODEX"
out="$(AI_TODO_CODEX_BIN="$BOTH_CODEX" AI_TODO_OPEN_DETACH=1 "$OPEN" "ai/codex/todo-new3" '~/programming' - codex)"
[[ "$out" == "created 01a16549-0000-7000-8000-000000000001" ]] || fail "fresh codex with mark and rollout printed '$out'"

# Other Codex activity during the wait is not the new conversation: an older TUI thread
# sending its first message, a sub-agent or guardian thread of another Codex (a lock and a
# rollout, no TUI mark), and names that are not thread ids.
OLD_MARK_ONLY=01a16540-0000-7000-8000-000000000002
: >"$MARKS/$OLD_MARK_ONLY"
BUSY_CODEX="${SANDBOX}/bin/codex-busy"
cat >"$BUSY_CODEX" <<EOF
#!/bin/sh
mkdir -p "\$HOME/.codex/sessions/2026/10/22" "$MARKS/sub"
echo '$META_CLI' > "\$HOME/.codex/sessions/2026/10/22/rollout-2026-10-22T00-00-01-${OLD_MARK_ONLY}.jsonl"
: > "$LOCKS/01a16541-0000-7000-8000-000000000003.lock"
echo '$META_SUB' > "\$HOME/.codex/sessions/2026/10/22/rollout-2026-10-22T00-00-02-01a16541-0000-7000-8000-000000000003.jsonl"
: > "$MARKS/not-a-thread"
: > "$MARKS/sub/01a16542-0000-7000-8000-000000000006"
sleep 0.5
: > "$MARKS/01a1654a-0000-7000-8000-000000000004"
exec sleep 300
EOF
chmod +x "$BUSY_CODEX"
out="$(AI_TODO_CODEX_BIN="$BUSY_CODEX" AI_TODO_OPEN_DETACH=1 "$OPEN" "ai/codex/todo-new4" '~/programming' - codex)"
[[ "$out" == "created 01a1654a-0000-7000-8000-000000000004" ]] || fail "fresh codex beside other codex activity printed '$out'"

# A conversation that was started and never sent a message can't be resumed. Say why.
EMPTY_CODEX=01a1654b-0000-7000-8000-000000000005
: >"$MARKS/$EMPTY_CODEX"
if err="$(AI_TODO_OPEN_DETACH=1 "$OPEN" "ai/codex/todo-empty1" '~/programming' "$EMPTY_CODEX" codex 2>&1 >/dev/null)"; then
  fail "codex open resumed a conversation with no messages"
else
  [[ $? -eq 94 ]] || fail "codex conversation with no messages should exit 94"
  [[ "$err" == *"has no messages"* ]] || fail "codex conversation with no messages said '$err'"
fi

# An archived one is not called empty, even with its mark still there.
ARCHIVED_CODEX=01a1654c-0000-7000-8000-000000000007
: >"$MARKS/$ARCHIVED_CODEX"
mkdir -p "${HOME}/.codex/archived_sessions"
echo "$META_CLI" >"${HOME}/.codex/archived_sessions/rollout-2026-10-22T00-00-03-${ARCHIVED_CODEX}.jsonl"
if err="$(AI_TODO_OPEN_DETACH=1 "$OPEN" "ai/codex/todo-archived1" '~/programming' "$ARCHIVED_CODEX" codex 2>&1 >/dev/null)"; then
  fail "codex open resumed an archived conversation"
else
  [[ $? -eq 94 ]] || fail "archived codex conversation should exit 94"
  [[ "$err" == *"is archived"* ]] || fail "archived codex conversation said '$err'"
fi

# Cursor: the id is the one passed to --new-session-id, whatever other chat appears.
FRESH_AGENT="${SANDBOX}/bin/agent-fresh"
AGENT_ID_FILE="${SANDBOX}/agent-fresh.id"
cat >"$FRESH_AGENT" <<EOF
#!/bin/sh
if [ "\$1" = status ]; then
  # The keychain store is logged out on this machine. Only the file store counts.
  if [ "\${AGENT_CLI_CREDENTIAL_STORE:-}" != file ]; then
    echo "Not logged in"
    exit 0
  fi
  echo "Logged in as test"
  exit 0
fi
case " \$* " in
  *" --new-session-id "*) ;;
  *) echo "expected --new-session-id, got: \$*" >&2; exit 1 ;;
esac
echo "\$2" > "$AGENT_ID_FILE"
mkdir -p "\$HOME/.cursor/chats/abc/OTHERCHAT"
sleep 0.5
mkdir -p "\$HOME/.cursor/chats/abc/\$2"
exec sleep 300
EOF
chmod +x "$FRESH_AGENT"
out="$(AI_TODO_AGENT_BIN="$FRESH_AGENT" AI_TODO_OPEN_DETACH=1 "$OPEN" "ai/cursor/todo-new1" '~/programming' - cursor)"
[[ -s "$AGENT_ID_FILE" && "$out" == "created $(cat "$AGENT_ID_FILE")" ]] || fail "fresh cursor printed '$out'"

LOGGED_OUT="${SANDBOX}/bin/agent-logged-out"
LOGGED_OUT_LOG="${SANDBOX}/agent-logged-out.log"
cat >"$LOGGED_OUT" <<EOF
#!/bin/sh
if [ "\$1" = status ]; then
  echo "Not logged in"
  exit 0
fi
echo "started \$*" >>"$LOGGED_OUT_LOG"
exec sleep 300
EOF
chmod +x "$LOGGED_OUT"
if AI_TODO_AGENT_BIN="$LOGGED_OUT" AI_TODO_OPEN_DETACH=1 "$OPEN" "ai/cursor/todo-loggedout" '~/programming' - cursor >"${SANDBOX}/loggedout.out" 2>"${SANDBOX}/loggedout.err"; then
  fail "logged-out cursor start should fail"
else
  [[ $? -eq 94 ]] || fail "logged-out cursor start should exit 94"
fi
grep -q "AGENT_CLI_CREDENTIAL_STORE=file agent login" "${SANDBOX}/loggedout.err" || fail "logged-out cursor start stderr: $(cat "${SANDBOX}/loggedout.err")"
tmux -L "$SOCK" has-session -t "=ai/cursor/todo-loggedout" 2>/dev/null && fail "logged-out cursor start left a tmux session"
[[ ! -s "$LOGGED_OUT_LOG" ]] || fail "logged-out cursor start launched agent"
if AI_TODO_AGENT_BIN="$LOGGED_OUT" AI_TODO_OPEN_DETACH=1 "$OPEN" "ai/cursor/todo-loggedout2" '~/programming' "$U_LINKED" cursor >"${SANDBOX}/loggedout-resume.out" 2>"${SANDBOX}/loggedout-resume.err"; then
  fail "logged-out cursor resume should fail"
else
  [[ $? -eq 94 ]] || fail "logged-out cursor resume should exit 94"
fi
grep -q "AGENT_CLI_CREDENTIAL_STORE=file agent login" "${SANDBOX}/loggedout-resume.err" || fail "logged-out cursor resume stderr: $(cat "${SANDBOX}/loggedout-resume.err")"
tmux -L "$SOCK" has-session -t "=ai/cursor/todo-loggedout2" 2>/dev/null && fail "logged-out cursor resume left a tmux session"
pass "ai-todo-open refuses a new Cursor conversation when agent is not logged in"

# A research attempt on Cursor: the first message and the model reach `agent`.
PROMPT_AGENT="${SANDBOX}/bin/agent-prompt"
cat >"$PROMPT_AGENT" <<EOF
#!/bin/sh
if [ "\$1" = status ]; then echo "Logged in as test"; exit 0; fi
for a in "\$@"; do printf '%s\n' "\$a"; done >"${SANDBOX}/agent-prompt.args"
mkdir -p "\$HOME/.cursor/chats/abc/\$2"
exec sleep 300
EOF
chmod +x "$PROMPT_AGENT"
printf 'Cursor, research this.' >"${SANDBOX}/cursor-prompt.txt"
out="$(AI_TODO_AGENT_BIN="$PROMPT_AGENT" "$OPEN" --detached --model 'sonnet[1m]' --prompt-file "${SANDBOX}/cursor-prompt.txt" "ai/cursor/todo-prompt3" '~/programming' - cursor)" \
  || fail "cursor with a prompt failed"
[[ "$(sed -n '1p;3,$p' "${SANDBOX}/agent-prompt.args")" == "--new-session-id"$'\n'"--trust"$'\n'"--model"$'\n'"sonnet[1m]"$'\n'"Cursor, research this." ]] \
  || fail "cursor prompt argv: $(cat "${SANDBOX}/agent-prompt.args")"
[[ ! -e "${SANDBOX}/cursor-prompt.txt" ]] || fail "the cursor prompt file was left behind"
tmux -L "$SOCK" kill-session -t "=ai/cursor/todo-prompt3" 2>/dev/null || true
pass "open_cursor_takes_prompt_file_and_model"

QUIET="${SANDBOX}/bin/quiet-tool"
printf '#!/bin/sh\nexec sleep 300\n' >"$QUIET"
chmod +x "$QUIET"
if AI_TODO_CODEX_BIN="$QUIET" AI_TODO_OPEN_DETACH=1 "$OPEN" "ai/codex/todo-quiet" '~/programming' - codex >/dev/null 2>&1; then
  fail "a fresh codex that writes no id should fail"
else
  [[ $? -eq 94 ]] || fail "missing fresh id should exit 94"
fi
tmux -L "$SOCK" has-session -t "=ai/codex/todo-quiet" 2>/dev/null && fail "failed fresh start left a tmux session"
TWO="${SANDBOX}/bin/codex-two"
cat >"$TWO" <<EOF
#!/bin/sh
mkdir -p "\$HOME/.codex/sessions/2026/10/20"
echo '$META_CLI' > "\$HOME/.codex/sessions/2026/10/20/rollout-2026-10-20T00-00-00-ONE.jsonl"
echo '$META_CLI' > "\$HOME/.codex/sessions/2026/10/20/rollout-2026-10-20T00-00-01-TWO.jsonl"
exec sleep 300
EOF
chmod +x "$TWO"
if AI_TODO_CODEX_BIN="$TWO" AI_TODO_OPEN_DETACH=1 "$OPEN" "ai/codex/todo-two" '~/programming' - codex >/dev/null 2>&1; then
  fail "two new codex files should not be guessed"
else
  [[ $? -eq 94 ]] || fail "two new codex files should exit 94"
fi
pass "ai-todo-open starts a new Codex or Cursor conversation and reports the id the tool assigns"

# A failed fresh start can leave the tmux name behind. The next fresh open replaces it.
STUCK="${SANDBOX}/bin/codex-stuck"
cat >"$STUCK" <<EOF
#!/bin/sh
mkdir -p "\$HOME/.codex/sessions/2026/10/20"
echo '$META_CLI' > "\$HOME/.codex/sessions/2026/10/20/rollout-2026-10-20T00-00-02-STUCKID.jsonl"
exec sleep 300
EOF
chmod +x "$STUCK"
tmux -L "$SOCK" new-session -d -s "ai/codex/todo-stuck" -c "$HOME" -- sleep 300
out="$(AI_TODO_CODEX_BIN="$STUCK" AI_TODO_OPEN_DETACH=1 "$OPEN" "ai/codex/todo-stuck" '~/programming' - codex)"
[[ "$out" == "created STUCKID" ]] || fail "a leftover fresh session printed '$out'"
pass "a leftover tmux session is replaced when Codex or Cursor starts fresh"

# --- review fixes: open rollouts, fail closed, hub answers, duplicates, kill+wait, ids, PATH ---

# A Codex conversation whose rollout file a process holds open (no id in any argv).
: >"$CODEX_LOG"
X_OPEN=019f0000-0000-7000-8000-000000000005
codex_conv "$X_OPEN" '"cli"' "codex open in the desktop app"
X_OPEN_FILE="$(ls "$CODEX_DAY"/rollout-*-"$X_OPEN".jsonl)"
touch -t "$OLD" "$X_OPEN_FILE"
python3 -c 'import sys, time; f = open(sys.argv[1]); time.sleep(300)' "$X_OPEN_FILE" &
HOLDER=$!
EXTRA_PIDS="$EXTRA_PIDS $HOLDER"
sleep 0.5
"$SESSIONS" list --json --tool codex | python3 -c "import json,sys; r={x['session_id']:x for x in json.load(sys.stdin)}; assert r['$X_OPEN']['running'], r['$X_OPEN']" \
  || fail "a codex conversation with its rollout held open was not marked running"
if "$SESSIONS" delete codex "$X_OPEN" >/dev/null 2>&1; then fail "delete archived a codex conversation whose rollout is open"; else [[ $? -eq 65 ]] || fail "open rollout delete should exit 65"; fi
AI_TODO_HUB_CONF="$PRUNE_CONF" "$SESSIONS" prune --older-than 30 >"${SANDBOX}/prune2.txt"
! grep -q "$X_OPEN" "${SANDBOX}/prune2.txt" || fail "prune listed a codex conversation whose rollout is open"
[[ ! -s "$CODEX_LOG" ]] || fail "codex was called for an open rollout: $(cat "$CODEX_LOG")"
pass "codex conversations with their rollout file held open count as running (delete and prune refuse)"

kill "$HOLDER" 2>/dev/null; wait "$HOLDER" 2>/dev/null || true
if AI_TODO_PS=/nonexistent/ps "$SESSIONS" delete codex "$X_OPEN" >/dev/null 2>&1; then fail "delete ran without ps"; else [[ $? -eq 65 ]] || fail "delete without ps should exit 65"; fi
if AI_TODO_LSOF=/nonexistent/lsof "$SESSIONS" delete codex "$X_OPEN" >/dev/null 2>&1; then fail "delete ran without lsof"; else [[ $? -eq 65 ]] || fail "delete without lsof should exit 65"; fi
if AI_TODO_HUB_CONF="$PRUNE_CONF" AI_TODO_PS=/nonexistent/ps "$SESSIONS" prune --older-than 30 --yes >/dev/null 2>&1; then fail "prune ran without ps"; else [[ $? -eq 65 ]] || fail "prune without ps should exit 65"; fi
if AI_TODO_HUB_CONF="$PRUNE_CONF" AI_TODO_LSOF=/nonexistent/lsof "$SESSIONS" prune --older-than 30 --yes >/dev/null 2>&1; then fail "prune ran without lsof"; else [[ $? -eq 65 ]] || fail "prune without lsof should exit 65"; fi
[[ -f "$X_OPEN_FILE" && ! -s "$CODEX_LOG" ]] || fail "something was deleted while running conversations were unknown"
AI_TODO_PS=/nonexistent/ps "$SESSIONS" list --json >/dev/null 2>&1 || fail "list should still work (unmarked) without ps"
pass "delete and prune fail closed (exit 65) when ps or lsof can't be run; list still works"

# A hub that answers 200 with something other than a list of conversations.
HUB2_BODY="${SANDBOX}/hub2.body"
HUB2_PORT_FILE="${SANDBOX}/hub2.port"
python3 - "$HUB2_PORT_FILE" "$HUB2_BODY" <<'PY' &
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
port_path, body_path = sys.argv[1:3]
class Hub(BaseHTTPRequestHandler):
    def do_GET(self):
        body = open(body_path, "rb").read()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *args):
        pass
import socket
socket.getfqdn = lambda name="": name or "localhost"  # HTTPServer.server_bind: no reverse DNS (stalls on CI runners)
server = HTTPServer(("127.0.0.1", 0), Hub)
open(port_path, "w").write(str(server.server_port))
server.serve_forever()
PY
EXTRA_PIDS="$EXTRA_PIDS $!"
for _ in $(seq 1 50); do [[ -s "$HUB2_PORT_FILE" ]] && break; sleep 0.1; done
HUB2_CONF="${SANDBOX}/hub2.conf"
printf "TODO_HUB_URL='http://127.0.0.1:%s'\n" "$(cat "$HUB2_PORT_FILE")" >"$HUB2_CONF"
for body in '{"conversations": []}' '{"error": "login required"}' '[["not", "an", "object"]]'; do
  printf '%s' "$body" >"$HUB2_BODY"
  if AI_TODO_HUB_CONF="$HUB2_CONF" "$SESSIONS" prune --older-than 30 --yes >/dev/null 2>&1; then
    fail "prune ran when the hub answered $body"
  else
    [[ $? -eq 65 ]] || fail "prune with hub answer $body should exit 65"
  fi
done
[[ -f "$X_OPEN_FILE" && ! -s "$CODEX_LOG" && -f "${PROJ}/${C_OLD}.jsonl" ]] || fail "prune deleted after a bad hub answer"
printf '[{"tool":"codex","session_id":"%s","claude_session_id":null},{"tool":"claude","session_id":null,"claude_session_id":"%s"}]' "$X_OPEN" "$C_OLD" >"$HUB2_BODY"
AI_TODO_HUB_CONF="$HUB2_CONF" "$SESSIONS" prune --older-than 30 >"${SANDBOX}/prune3.txt" || fail "prune with a valid hub list failed"
! grep -q "$X_OPEN" "${SANDBOX}/prune3.txt" || fail "prune listed a codex conversation linked by session_id (claude_session_id null)"
! grep -q "$C_OLD" "${SANDBOX}/prune3.txt" || fail "prune listed a conversation linked by claude_session_id"
pass "prune refuses (exit 65) unless the hub answers a list; accepts session_id or claude_session_id, null-safe"

# The same Claude id in two project folders: one conversation, last used = newest copy.
C_DUP=99999999-9999-4999-8999-999999999999
PROJ_B="${HOME}/.claude/projects/-home-programming-worktree"
mkdir -p "$PROJ_B" "${HOME}/.claude/todos" "${HOME}/.claude/file-history/${C_DUP}"
claude_conv "$C_DUP" "dup old copy"
touch -t "$OLD" "${PROJ}/${C_DUP}.jsonl"
cp "${PROJ}/${C_DUP}.jsonl" "${PROJ_B}/${C_DUP}.jsonl"   # recent copy
printf '{"version":1,"entries":[{"sessionId":"%s","fullPath":"x"},{"sessionId":"%s","fullPath":"y"}],"originalPath":"%s"}' \
  "$C_DUP" "$C_NEW" "${HOME}/programming" >"${PROJ}/sessions-index.json"
touch "${HOME}/.claude/todos/${C_DUP}-agent-${C_DUP}.json" "${HOME}/.claude/todos/${C_NEW}-agent-${C_NEW}.json"
"$SESSIONS" list --json --tool claude | python3 -c "
import json, sys
rows = [r for r in json.load(sys.stdin) if r['session_id'] == '$C_DUP']
assert len(rows) == 1, rows
assert not rows[0]['updated_at'].startswith('2020'), rows[0]
" || fail "a Claude id in two project folders should list once, with the newest copy's time"
AI_TODO_HUB_CONF="$PRUNE_CONF" "$SESSIONS" prune --older-than 30 >"${SANDBOX}/prune4.txt"
! grep -q "$C_DUP" "${SANDBOX}/prune4.txt" || fail "prune listed a conversation whose newest copy is recent"
"$SESSIONS" delete claude "$C_DUP" >/dev/null || fail "deleting the duplicated conversation failed"
[[ ! -e "${PROJ}/${C_DUP}.jsonl" && ! -e "${PROJ_B}/${C_DUP}.jsonl" && ! -e "${HOME}/.claude/file-history/${C_DUP}" ]] \
  || fail "delete left a copy of the duplicated conversation"
[[ ! -e "${HOME}/.claude/todos/${C_DUP}-agent-${C_DUP}.json" && -e "${HOME}/.claude/todos/${C_NEW}-agent-${C_NEW}.json" ]] \
  || fail "delete removed the wrong todos files"
python3 -c "
import json, sys
d = json.load(open(sys.argv[1]))
ids = [e['sessionId'] for e in d['entries']]
assert ids == ['$C_NEW'], ids
assert d['version'] == 1 and d['originalPath'], d
" "${PROJ}/sessions-index.json" || fail "sessions-index.json not updated correctly: $(cat "${PROJ}/sessions-index.json")"
pass "a Claude id in several project folders is one conversation; delete removes every copy, its index entries and todos files"

# delete --kill-tmux: ends the todo's tmux session, waits for the process to exit, deletes.
C_KILL=aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa
KNAME="ai/claude/todo-aaaaaaaa"
claude_conv "$C_KILL" "kill me"
tmux -L "$SOCK" new-session -d -s "$KNAME" -- "${SANDBOX}/run/claude" --resume "$C_KILL"
sleep 0.5
out="$("$SESSIONS" delete claude "$C_KILL" --kill-tmux "$KNAME" --wait 5)" || fail "delete --kill-tmux failed: $out"
! tmux -L "$SOCK" has-session -t "=$KNAME" 2>/dev/null || fail "delete --kill-tmux left the tmux session"
[[ ! -e "${PROJ}/${C_KILL}.jsonl" ]] || fail "delete --kill-tmux left the transcript"
out="$("$SESSIONS" delete claude "$C_KILL" --kill-tmux "$KNAME")" || fail "repeat delete --kill-tmux should succeed"
[[ "$out" == *"already gone"* ]] || fail "repeat delete should say already gone: $out"
"$SESSIONS" delete codex 019f0000-0000-7000-8000-0000000000aa --missing-ok >/dev/null || fail "--missing-ok should exit 0 for a missing conversation"
if "$SESSIONS" delete claude "$C_KILL" --kill-tmux "ai/codex/todo-aaaaaaaa" >/dev/null 2>&1; then fail "--kill-tmux accepted another tool's tmux name"; else [[ $? -eq 64 ]] || fail "bad --kill-tmux should exit 64"; fi
start=$(date +%s)
if "$SESSIONS" delete claude "$C_RUN" --kill-tmux "ai/claude/todo-notmux" --wait 1 >/dev/null 2>&1; then
  fail "delete --kill-tmux removed a conversation still running outside tmux"
else
  [[ $? -eq 65 ]] || fail "still-running conversation should exit 65 after --wait"
fi
[[ $(( $(date +%s) - start )) -le 4 && -f "${PROJ}/${C_RUN}.jsonl" ]] || fail "--wait didn't time out promptly or deleted"
pass "delete --kill-tmux ends the tmux session, waits, deletes; missing = already gone; refuses if still running"

# Cursor chats live in ~/.cursor/chats/<hash>/<id>/ and transcripts in agent-transcripts/<id>/.
U_DEL=bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb
U_KEEP=cccccccc-cccc-4ccc-8ccc-cccccccccccc
U_RUN=dddddddd-dddd-4ddd-8ddd-dddddddddddd
U_KILL=eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee
U_OPEN=ffffffff-ffff-4fff-8fff-ffffffffffff
U_MISS=12121212-1212-4121-8121-121212121212
cursor_chat() { printf '%s\n' "$1" >"${HOME}/.cursor/chats/workspace/${1}/store.db"; }
mkdir -p "${HOME}/.cursor/chats/workspace/${U_DEL}" "${HOME}/.cursor/chats/workspace/${U_KEEP}" \
  "${HOME}/.cursor/chats/workspace/${U_RUN}" "${HOME}/.cursor/chats/other/${U_DEL}" \
  "${HOME}/.cursor/projects/proj/agent-transcripts/${U_DEL}" \
  "${HOME}/.cursor/projects/proj/agent-transcripts/${U_KEEP}"
cursor_chat "$U_DEL"
cursor_chat "$U_KEEP"
cursor_chat "$U_RUN"
echo keep >"${HOME}/.cursor/chats/other/${U_DEL}/store.db"
echo transcript >"${HOME}/.cursor/projects/proj/agent-transcripts/${U_DEL}/${U_DEL}.jsonl"
echo keep-transcript >"${HOME}/.cursor/projects/proj/agent-transcripts/${U_KEEP}/keep.jsonl"
printf '#!/bin/sh\nsleep 300\n' >"${SANDBOX}/run/agent"
chmod +x "${SANDBOX}/run/agent"
tmux -L "$SOCK" new-session -d -s argv-cursor -- "${SANDBOX}/run/agent" --resume "$U_RUN"
sleep 0.5
if "$SESSIONS" delete cursor "$U_RUN" >/dev/null 2>&1; then
  fail "delete removed a running cursor conversation"
else
  [[ $? -eq 65 ]] || fail "delete of a running cursor conversation should exit 65"
fi
[[ -f "${HOME}/.cursor/chats/workspace/${U_RUN}/store.db" ]] || fail "running cursor chat was removed"
U_FRESH=abababab-abab-4aba-8aba-abababababab
mkdir -p "${HOME}/.cursor/chats/workspace/${U_FRESH}"
echo fresh >"${HOME}/.cursor/chats/workspace/${U_FRESH}/store.db"
tmux -L "$SOCK" new-session -d -s argv-cursor-new -- "${SANDBOX}/run/agent" --new-session-id "$U_FRESH" --trust
sleep 0.5
if "$SESSIONS" delete cursor "$U_FRESH" >/dev/null 2>&1; then
  fail "delete removed a cursor chat started with --new-session-id"
else
  [[ $? -eq 65 ]] || fail "delete of a fresh cursor conversation should exit 65"
fi
[[ -f "${HOME}/.cursor/chats/workspace/${U_FRESH}/store.db" ]] || fail "fresh cursor chat was removed"
mkdir -p "${HOME}/.cursor/chats/workspace/${U_OPEN}"
echo open >"${HOME}/.cursor/chats/workspace/${U_OPEN}/store.db"
python3 -c 'import sys, time; f = open(sys.argv[1]); time.sleep(300)' "${HOME}/.cursor/chats/workspace/${U_OPEN}/store.db" &
EXTRA_PIDS="$EXTRA_PIDS $!"
sleep 0.5
if "$SESSIONS" delete cursor "$U_OPEN" >/dev/null 2>&1; then
  fail "delete removed a cursor chat whose store is open"
else
  [[ $? -eq 65 ]] || fail "open cursor store delete should exit 65"
fi
[[ -f "${HOME}/.cursor/chats/workspace/${U_OPEN}/store.db" ]] || fail "open cursor store was removed"
"$SESSIONS" delete cursor "$U_DEL" >/dev/null || fail "cursor delete failed"
[[ ! -e "${HOME}/.cursor/chats/workspace/${U_DEL}" && ! -e "${HOME}/.cursor/chats/other/${U_DEL}" ]] \
  || fail "cursor delete left a chat directory"
[[ ! -e "${HOME}/.cursor/projects/proj/agent-transcripts/${U_DEL}" ]] || fail "cursor delete left the transcript"
[[ -f "${HOME}/.cursor/chats/workspace/${U_KEEP}/store.db" && -f "${HOME}/.cursor/projects/proj/agent-transcripts/${U_KEEP}/keep.jsonl" ]] \
  || fail "cursor delete removed another conversation"
if "$SESSIONS" delete cursor "$U_MISS" >/dev/null 2>&1; then fail "deleting a missing cursor conversation succeeded"; else [[ $? -eq 66 ]] || fail "missing cursor conversation should exit 66"; fi
"$SESSIONS" delete cursor "$U_MISS" --missing-ok >/dev/null || fail "--missing-ok should exit 0 for a missing cursor conversation"
CKILL="ai/cursor/todo-eeeeeeee"
mkdir -p "${HOME}/.cursor/chats/workspace/${U_KILL}"
echo kill >"${HOME}/.cursor/chats/workspace/${U_KILL}/store.db"
tmux -L "$SOCK" new-session -d -s "$CKILL" -- "${SANDBOX}/run/agent" --resume "$U_KILL"
sleep 0.5
out="$("$SESSIONS" delete cursor "$U_KILL" --kill-tmux "$CKILL" --wait 5)" || fail "cursor delete --kill-tmux failed: $out"
! tmux -L "$SOCK" has-session -t "=$CKILL" 2>/dev/null || fail "cursor delete --kill-tmux left the tmux session"
[[ ! -e "${HOME}/.cursor/chats/workspace/${U_KILL}" ]] || fail "cursor delete --kill-tmux left the chat"
if "$SESSIONS" delete cursor "$U_KILL" --kill-tmux "ai/claude/todo-eeeeeeee" >/dev/null 2>&1; then
  fail "--kill-tmux accepted another tool's tmux name for cursor"
else
  [[ $? -eq 64 ]] || fail "bad cursor --kill-tmux should exit 64"
fi
pass "cursor delete removes every chat copy and its transcript; refuses while running; --kill-tmux ends the session first"

# prune only passes valid ids to delete.
printf '{"type":"user","cwd":"%s","message":{"content":"stray agent file"}}\n' "${HOME}/programming" >"${PROJ}/agent-foo.jsonl"
touch -t "$OLD" "${PROJ}/agent-foo.jsonl"
AI_TODO_HUB_CONF="$PRUNE_CONF" "$SESSIONS" prune --older-than 30 >"${SANDBOX}/prune5.txt" 2>"${SANDBOX}/prune5.err"
! grep -q "would delete .*agent-foo" "${SANDBOX}/prune5.txt" || fail "prune listed a file with an invalid id"
grep -q "unexpected id: 'agent-foo'" "${SANDBOX}/prune5.err" || fail "prune didn't report the skipped id: $(cat "${SANDBOX}/prune5.err")"
pass "prune skips (and reports) conversations whose id doesn't look like a session id"

# ai-todo-open passes its PATH into new tmux sessions: an already-running tmux server
# started with a bare environment can still run npm-installed codex (needs `node`).
NVM_BIN="${HOME}/.nvm/versions/node/v99.0.0/bin"
mkdir -p "$NVM_BIN"
NODE_LOG="${SANDBOX}/node.log"
printf '#!/bin/sh\necho "node $*" >>"%s"\nexec sleep 300\n' "$NODE_LOG" >"${NVM_BIN}/fakenode"
printf '#!/usr/bin/env fakenode\n' >"${NVM_BIN}/codex"
chmod +x "${NVM_BIN}/fakenode" "${NVM_BIN}/codex"
PSOCK="${SOCK}-path"
printf '#!/bin/sh\ncase "$1" in codex-path) echo "%s/codex";; terminal) shift 3; exec "$@";; esac\n' "$NVM_BIN" >"${SANDBOX}/fake-nvm-status"
chmod +x "${SANDBOX}/fake-nvm-status"
env -i HOME="$HOME" PATH=/usr/bin:/bin "$(command -v tmux)" -L "$PSOCK" new-session -d -s keep -- sleep 300
out="$(env -u AI_TODO_CODEX_BIN PATH=/usr/bin:/bin AI_TODO_STATUS_BIN="${SANDBOX}/fake-nvm-status" AI_TODO_TMUX_SOCKET="$PSOCK" AI_TODO_OPEN_DETACH=1 \
  "$OPEN" "ai/codex/todo-pathtest" '~/programming' "$X_LINKED" codex)" || fail "ai-todo-open via nvm codex failed: $out"
for _ in $(seq 1 50); do [[ -s "$NODE_LOG" ]] && break; sleep 0.1; done
tmux -L "$PSOCK" kill-server >/dev/null 2>&1 || true
grep -q "resume ${X_LINKED}" "$NODE_LOG" 2>/dev/null || fail "npm-installed codex couldn't find node inside an existing tmux server"
pass "ai-todo-open passes the resolved PATH into new tmux sessions (nvm codex works with a running tmux server)"

# Nested launches passed PATH on with the tool directories prepended again each time, and
# on macOS every command lookup that reached a /home entry was an automount. The session
# gets each directory once, the tool directories first, and nothing under /home on macOS.
PATH_LOG="${SANDBOX}/session-path.log"
printf '#!/bin/sh\nprintf "%%s\\n" "$PATH" >"%s"\nexec sleep 300\n' "$PATH_LOG" >"${SANDBOX}/path-claude"
chmod +x "${SANDBOX}/path-claude"
TMUX_DIR="$(dirname "$(command -v tmux)")"
DUP_PATH="/usr/bin:/bin:${TMUX_DIR}:/usr/local/bin:${TMUX_DIR}:/home/linuxbrew/.linuxbrew/bin:/usr/bin:/bin"
out="$(env PATH="$DUP_PATH" AI_TODO_CLAUDE_BIN="${SANDBOX}/path-claude" AI_TODO_TMUX_SOCKET="$PSOCK" AI_TODO_OPEN_DETACH=1 \
  "$OPEN" "ai/claude/todo-pathdup" '~/programming' "77777777-1111-4222-8333-444444444444" claude)" \
  || fail "ai-todo-open with a repeated PATH failed: $out"
for _ in $(seq 1 50); do [[ -s "$PATH_LOG" ]] && break; sleep 0.1; done
tmux -L "$PSOCK" kill-server >/dev/null 2>&1 || true
python3 - "$PATH_LOG" "$(uname)" <<'PY' || fail "session PATH: $(cat "$PATH_LOG" 2>/dev/null)"
import sys
dirs = open(sys.argv[1]).read().strip().split(":")
assert len(dirs) == len(set(dirs)), dirs
assert dirs[0] == "/opt/homebrew/bin", dirs
assert "/usr/bin" in dirs and "/bin" in dirs, dirs
if sys.argv[2] == "Darwin":
    assert not any(d.startswith("/home/") for d in dirs), dirs
PY
pass "ai-todo-open gives the session each PATH directory once, and nothing under /home on macOS"

# --- ai-todo-hook -------------------------------------------------------------

HUB_LOG="${SANDBOX}/hub.log"
HUB_PORT_FILE="${SANDBOX}/hub.port"
python3 - "$HUB_LOG" "$HUB_PORT_FILE" <<'PY' &
import json, os, sys, time
from http.server import BaseHTTPRequestHandler, HTTPServer

log_path, port_path = sys.argv[1], sys.argv[2]
# When this file exists, the next post writes "now + 1" into the file it names: a keystroke
# in the conversation right after the hook posted (for the waiting re-check test).
touch_on_post = os.path.join(os.path.dirname(log_path), "touch-on-post")
# When this file exists, the next post is answered 404 (and the file removed): a session id
# the hub doesn't know yet.
not_found_once = os.path.join(os.path.dirname(log_path), "not-found-once")

class Hub(BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        with open(log_path, "a") as f:
            f.write(json.dumps({
                "path": self.path,
                "auth": self.headers.get("Authorization"),
                "type": self.headers.get("Content-Type"),
                "body": json.loads(body),
            }) + "\n")
        if os.path.exists(touch_on_post):
            with open(touch_on_post) as f:
                target = f.read().strip()
            os.remove(touch_on_post)
            with open(target, "w") as f:
                f.write(str(int(time.time()) + 1))
        if os.path.exists(not_found_once):
            os.remove(not_found_once)
            self.send_response(404)
            self.end_headers()
            return
        self.send_response(204)
        self.end_headers()

    def log_message(self, *args):
        pass

import socket
socket.getfqdn = lambda name="": name or "localhost"  # HTTPServer.server_bind: no reverse DNS (stalls on CI runners)
server = HTTPServer(("127.0.0.1", 0), Hub)
with open(port_path, "w") as f:
    f.write(str(server.server_port))
server.serve_forever()
PY
HUB_PID=$!
for _ in $(seq 1 50); do [[ -s "$HUB_PORT_FILE" ]] && break; sleep 0.1; done
[[ -s "$HUB_PORT_FILE" ]] || fail "fake hub did not start"
HUB_URL="http://127.0.0.1:$(cat "$HUB_PORT_FILE")"

CONF="${SANDBOX}/todo-hub.conf"
printf "TODO_HUB_URL='%s/'\nTODO_API_TOKEN='s3cret'\n" "$HUB_URL" >"$CONF"
export AI_TODO_HUB_CONF="$CONF" AI_TODO_HOOK_SYNC=1
# No waiting re-check delay unless a test asks for one.
export AI_TODO_RECHECK_DELAY=0

printf '{"session_id":"%s","hook_event_name":"Notification","message":"Claude needs your \\"permission\\""}' "$SID" \
  | AI_TODO_TMUX_SESSION="$NAME" "$HOOK" waiting
python3 - "$HUB_LOG" "$SID" <<'PY' || fail "hook request was wrong: $(cat "$HUB_LOG")"
import json, sys
req = json.loads(open(sys.argv[1]).read().splitlines()[-1])
assert req["path"] == "/api/conversations/status", req
assert req["auth"] == "Bearer s3cret", req
assert req["type"] == "application/json", req
assert isinstance(req["body"].pop("event_timestamp_ns"), int)
assert req["body"] == {"tool":"claude", "session_id": sys.argv[2], "status": "waiting", "attended": False,
                       "message": 'Claude needs your "permission"'}, req
PY
pass "hook posts status + message with the bearer token"

printf '{"session_id":"%s","hook_event_name":"Stop"}' "$SID" | AI_TODO_TMUX_SESSION="$NAME" "$HOOK" idle
[[ $(wc -l <"$HUB_LOG") -eq 2 ]] || fail "idle hook did not post"
python3 -c 'import json,sys; b=json.loads(open(sys.argv[1]).read().splitlines()[-1])["body"]; assert isinstance(b.pop("event_timestamp_ns"),int); assert b=={"tool":"claude","session_id":sys.argv[2],"status":"idle","attended":False}, b' "$HUB_LOG" "$SID" \
  || fail "idle hook body wrong"
pass "hook posts idle without a message"

printf 'not json' | AI_TODO_TMUX_SESSION="$NAME" "$HOOK" busy
printf '{"session_id":"%s"}' "$SID" | AI_TODO_TMUX_SESSION="$NAME" "$HOOK" bogus
printf '{"session_id":"%s"}' "$SID" | AI_TODO_TMUX_SESSION="$NAME" "$HOOK" seed
[[ $(wc -l <"$HUB_LOG") -eq 2 ]] || fail "hook posted for bad input or a bad status"
pass "hook ignores invalid JSON, unknown statuses and seed without an id"

# SessionStart (`start`): only /clear in a todo window asks ai-todo-status to follow it,
# and nothing is printed (SessionStart output becomes the model's context).
CLEARED_LOG="${SANDBOX}/cleared.log"
cat >"${SANDBOX}/fake-cleared-status" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >>"$CLEARED_LOG"
echo moved
EOF
chmod +x "${SANDBOX}/fake-cleared-status"
start_out=$(
  printf '{"session_id":"01a238f3-e72e-7023","hook_event_name":"SessionStart","source":"clear"}' \
    | AI_TODO_STATUS_BIN="${SANDBOX}/fake-cleared-status" AI_TODO_TMUX_SESSION="ai/codex/todo-c8db9f90" "$HOOK" --codex start
  printf '{"session_id":"%s","hook_event_name":"SessionStart","source":"clear"}' "$SID" \
    | AI_TODO_STATUS_BIN="${SANDBOX}/fake-cleared-status" AI_TODO_TMUX_SESSION="$NAME" "$HOOK" start
  printf '{"session_id":"%s","hook_event_name":"SessionStart","source":"startup"}' "$SID" \
    | AI_TODO_STATUS_BIN="${SANDBOX}/fake-cleared-status" AI_TODO_TMUX_SESSION="$NAME" "$HOOK" start
  printf '{"session_id":"%s","hook_event_name":"SessionStart","source":"clear"}' "$SID" \
    | AI_TODO_STATUS_BIN="${SANDBOX}/fake-cleared-status" AI_TODO_TMUX_SESSION="ai/claude/globex-revenue" "$HOOK" start
  printf '{"session_id":"%s","hook_event_name":"SessionStart","source":"clear"}' "$SID" \
    | AI_TODO_STATUS_BIN="${SANDBOX}/fake-cleared-status" AI_TODO_TMUX_SESSION="ai/codex/todo-c8db9f90" "$HOOK" start
)
[[ -z "$start_out" ]] || fail "SessionStart hook printed: $start_out"
[[ "$(cat "$CLEARED_LOG")" == "cleared codex ai/codex/todo-c8db9f90 01a238f3-e72e-7023
cleared claude $NAME $SID" ]] || fail "SessionStart hook calls wrong: $(cat "$CLEARED_LOG")"
[[ $(wc -l <"$HUB_LOG") -eq 2 ]] || fail "SessionStart hook posted a status"
pass "hook start: /clear in a todo window follows the new session; startup, other windows and tools don't"

# Turns of a background job (`claude attach`) run their hooks outside the todo's tmux
# session: report them by id anyway, unattended unless a todo pane shows the conversation.
OUTSIDE_SID="4bb0448b-c814-41b3-a216-32cc0d398499"
printf '{"session_id":"%s","hook_event_name":"Stop"}' "$OUTSIDE_SID" | env -u TMUX -u AI_TODO_TMUX_SESSION "$HOOK" idle
printf '{"session_id":"%s","hook_event_name":"Stop"}' "$OUTSIDE_SID" | AI_TODO_TMUX_SESSION="ai/claude/globex-revenue" "$HOOK" idle
[[ $(wc -l <"$HUB_LOG") -eq 4 ]] || fail "hook did not post outside a todo session"
python3 -c 'import json,sys; b=json.loads(open(sys.argv[1]).read().splitlines()[-1])["body"]; assert isinstance(b.pop("event_timestamp_ns"),int); assert b=={"tool":"claude","session_id":sys.argv[2],"status":"idle","attended":False}, b' "$HUB_LOG" "$OUTSIDE_SID" \
  || fail "outside-tmux body wrong: $(tail -1 "$HUB_LOG")"
pass "hook reports conversations outside a todo tmux session by id, unattended"

last_status() {
  python3 -c 'import json,sys; print(json.loads(open(sys.argv[1]).read().splitlines()[-1])["body"]["status"])' "$HUB_LOG"
}
printf '{"session_id":"%s","hook_event_name":"Notification","notification_type":"idle_prompt","message":"Claude is waiting for your input"}' "$SID" \
  | AI_TODO_TMUX_SESSION="$NAME" "$HOOK" waiting
[[ $(wc -l <"$HUB_LOG") -eq 5 && "$(last_status)" == idle ]] || fail "idle notification was not reported as idle: $(tail -1 "$HUB_LOG")"
pass "the idle notification is reported as idle, not waiting"

tool() { printf '{"session_id":"%s","hook_event_name":"PostToolUse"}' "$SID" | AI_TODO_TMUX_SESSION="$NAME" "$HOOK" tool; }
tool
[[ $(wc -l <"$HUB_LOG") -eq 6 && "$(last_status)" == busy ]] || fail "first tool call after idle did not post busy"
tool
tool
[[ $(wc -l <"$HUB_LOG") -eq 6 ]] || fail "repeated tool calls posted busy again"
printf '{"session_id":"%s","hook_event_name":"Notification","message":"Claude needs your permission"}' "$SID" \
  | AI_TODO_TMUX_SESSION="$NAME" "$HOOK" waiting
tool
[[ $(wc -l <"$HUB_LOG") -eq 8 && "$(last_status)" == busy ]] || fail "tool call after a permission prompt did not post busy"
pass "tool calls post busy once after waiting/idle and stay quiet while busy"

# attended: a tmux client attached to the conversation had keyboard activity recently.
ACTIVITY="${SANDBOX}/client-activity"
last_attended() {
  python3 -c 'import json,sys; print(json.loads(open(sys.argv[1]).read().splitlines()[-1])["body"]["attended"])' "$HUB_LOG"
}
waiting() { # [env...]: one waiting hook for the todo conversation
  printf '{"session_id":"%s","hook_event_name":"Notification","message":"Claude needs your permission"}' "$SID" \
    | env AI_TODO_TMUX_SESSION="$NAME" AI_TODO_CLIENT_ACTIVITY_FILE="$ACTIVITY" "$@" "$HOOK" waiting
}
date +%s >"$ACTIVITY"
before=$(wc -l <"$HUB_LOG")
waiting AI_TODO_RECHECK_DELAY=0
[[ $(wc -l <"$HUB_LOG") -eq $((before + 1)) && "$(last_attended)" == True ]] \
  || fail "recent client activity was not reported as attended: $(tail -1 "$HUB_LOG")"
echo $(( $(date +%s) - 3600 )) >"$ACTIVITY"
waiting AI_TODO_RECHECK_DELAY=0
[[ $(wc -l <"$HUB_LOG") -eq $((before + 2)) && "$(last_attended)" == False ]] \
  || fail "old activity counted as attended, or a re-check posted without new activity"
pass "hook reports attended from recent tmux client activity"

# Re-check: a keystroke after the prompt (the user answered it) re-posts waiting + attended.
before=$(wc -l <"$HUB_LOG")
printf '%s\n' "$ACTIVITY" >"${SANDBOX}/touch-on-post"
waiting AI_TODO_RECHECK_DELAY=2
[[ $(wc -l <"$HUB_LOG") -eq $((before + 2)) ]] || fail "re-check did not post: $(tail -2 "$HUB_LOG")"
[[ "$(last_status)" == waiting && "$(last_attended)" == True ]] || fail "re-check body wrong: $(tail -1 "$HUB_LOG")"
python3 -c 'import json,sys; l=open(sys.argv[1]).read().splitlines(); assert json.loads(l[-2])["body"]["attended"] is False, l[-2]' "$HUB_LOG" \
  || fail "the first post should not be attended"
pass "hook re-checks a waiting prompt and reports the answer as attended"

wait_for_posts() { # <count>: until the fake hub has logged this many requests
  for _ in $(seq 1 50); do [[ $(wc -l <"$HUB_LOG") -ge $1 ]] && return 0; sleep 0.1; done
  fail "expected $1 hub requests, got $(wc -l <"$HUB_LOG")"
}

# Answered and the quick tool finished before the re-check: the status moved on, so the
# re-check must not post waiting again.
before=$(wc -l <"$HUB_LOG")
echo $(( $(date +%s) - 3600 )) >"$ACTIVITY"
printf '%s\n' "$ACTIVITY" >"${SANDBOX}/touch-on-post"
waiting AI_TODO_RECHECK_DELAY=2 &
recheck_pid=$!
wait_for_posts $((before + 1))
tool
wait "$recheck_pid"
[[ $(wc -l <"$HUB_LOG") -eq $((before + 2)) && "$(last_status)" == busy ]] \
  || fail "re-check posted after the status moved on: $(tail -2 "$HUB_LOG")"
pass "no re-check once the conversation moved on from waiting"

# Prompt 1's late re-check must not speak for prompt 2: a keystroke after prompt 2 appeared
# answers neither on prompt 1's behalf.
before=$(wc -l <"$HUB_LOG")
echo $(( $(date +%s) - 3600 )) >"$ACTIVITY"
waiting AI_TODO_RECHECK_DELAY=3 &
recheck_pid=$!
wait_for_posts $((before + 1))
tool
waiting AI_TODO_RECHECK_DELAY=0
echo $(( $(date +%s) + 1 )) >"$ACTIVITY"
wait "$recheck_pid"
[[ $(wc -l <"$HUB_LOG") -eq $((before + 3)) && "$(last_status)" == waiting && "$(last_attended)" == False ]] \
  || fail "prompt 1's re-check posted for prompt 2: $(tail -3 "$HUB_LOG")"
pass "a re-check only speaks for its own prompt"

before=$(wc -l <"$HUB_LOG")
echo $(( $(date +%s) + 5 )) >"$ACTIVITY"
printf '{"session_id":"%s","hook_event_name":"Stop"}' "$SID" \
  | AI_TODO_TMUX_SESSION="$NAME" AI_TODO_CLIENT_ACTIVITY_FILE="$ACTIVITY" AI_TODO_RECHECK_DELAY=0 "$HOOK" idle
[[ $(wc -l <"$HUB_LOG") -eq $((before + 1)) ]] || fail "idle must not re-check"
pass "no re-check for busy/idle"

# A todo pane running `claude attach <id[:8]>` (or `--resume <id>`) is the session for
# "attended", even though the job's hook runs outside it.
ATTACH_NAME="ai/claude/todo-a77ac4ed"
tmux -L "$SOCK" new-session -d -s "$ATTACH_NAME" -- /bin/sh -c "exec -a 'claude attach ${OUTSIDE_SID:0:8}' sleep 60" \
  || fail "could not start the attach pane"
sleep 0.3
ps -o args= -p "$(tmux -L "$SOCK" list-panes -t "=$ATTACH_NAME" -F '#{pane_pid}')" | grep -q "attach ${OUTSIDE_SID:0:8}" \
  || fail "the attach pane does not show its argv: $(ps -o args= -p "$(tmux -L "$SOCK" list-panes -t "=$ATTACH_NAME" -F '#{pane_pid}')")"
date +%s >"$ACTIVITY"
printf '{"session_id":"%s","hook_event_name":"Stop"}' "$OUTSIDE_SID" \
  | env -u TMUX -u AI_TODO_TMUX_SESSION AI_TODO_CLIENT_ACTIVITY_FILE="$ACTIVITY" "$HOOK" idle
[[ "$(last_attended)" == True ]] || fail "attended was not found through the attach pane: $(tail -1 "$HUB_LOG")"
printf '{"session_id":"%s","hook_event_name":"Stop"}' "$SID" \
  | env -u TMUX -u AI_TODO_TMUX_SESSION AI_TODO_CLIENT_ACTIVITY_FILE="$ACTIVITY" "$HOOK" idle
[[ "$(last_attended)" == False ]] || fail "another conversation counted as attended through the attach pane"
tmux -L "$SOCK" kill-session -t "=$ATTACH_NAME"
pass "hook finds the todo tmux session whose pane attaches the job, for attended"

# seed: the background job's state, attended (whoever seeds is opening it).
JOBS="${SANDBOX}/claude-jobs"
mkdir -p "${JOBS}/${OUTSIDE_SID:0:8}"
job_state() { # <state> <tempo> [transcript name]
  printf '{"state":"%s","tempo":"%s","linkScanPath":"/p/%s"}' "$1" "$2" "${3:-${OUTSIDE_SID}.jsonl}" >"${JOBS}/${OUTSIDE_SID:0:8}/state.json"
}
seed() { AI_TODO_CLAUDE_JOBS="$JOBS" "$HOOK" seed "$OUTSIDE_SID" </dev/null; }
before=$(wc -l <"$HUB_LOG")
job_state working active; seed
[[ "$(last_status)" == busy && "$(last_attended)" == True ]] || fail "working job not seeded busy: $(tail -1 "$HUB_LOG")"
job_state blocked active; seed
[[ "$(last_status)" == busy ]] || fail "an active job not seeded busy"
job_state blocked blocked; seed
[[ "$(last_status)" == idle ]] || fail "a blocked job not seeded idle"
job_state done idle; seed
[[ "$(last_status)" == idle && $(wc -l <"$HUB_LOG") -eq $((before + 4)) ]] || fail "done job not seeded idle"
job_state working active "someone-else.jsonl"; seed
AI_TODO_CLAUDE_JOBS="$JOBS" "$HOOK" seed "11111111-0000-4000-8000-000000000000" </dev/null
[[ $(wc -l <"$HUB_LOG") -eq $((before + 4)) ]] || fail "seed posted for another conversation's job or no job"
pass "seed posts a background job's state (busy while active or working, else idle), attended, only for its own job"

# ai-todo-open seeds a Claude todo's job state when it opens it, in the background.
SEED_LOG="${SANDBOX}/seed.log"
printf '#!/bin/sh\necho "$*" >>"%s"\n' "$SEED_LOG" >"${SANDBOX}/fake-seed-hook"
chmod +x "${SANDBOX}/fake-seed-hook"
seed_open() { # <sid>: open $NAME (already running, so it attaches) with that id
  AI_TODO_OPEN_DETACH=1 AI_TODO_CLAUDE_JOBS="$JOBS" AI_TODO_HOOK_BIN="${SANDBOX}/fake-seed-hook" "$OPEN" "$NAME" '~/programming' "$1" >/dev/null
}
tmux -L "$SOCK" has-session -t "=$NAME" || fail "$NAME should still be running here"
seed_open "$OUTSIDE_SID"
seed_open "$SID"
for _ in $(seq 1 20); do [[ -s "$SEED_LOG" ]] && break; sleep 0.1; done
sleep 0.2
[[ "$(cat "$SEED_LOG")" == "seed ${OUTSIDE_SID}" ]] || fail "ai-todo-open seeded wrong: $(cat "$SEED_LOG" 2>/dev/null)"
pass "ai-todo-open seeds the status of a Claude todo that is a background job, and only that"

# --- ai-todo-codex-notify ---------------------------------------------------------

NOTIFY="${SCRIPT_DIR}/ai-todo-codex-notify"
XTMUX="ai/codex/todo-0f3a9c21"
TURN=$(printf '{"type":"agent-turn-complete","thread-id":"%s","turn-id":"t1","cwd":"/x","client":"codex-tui","input-messages":["hi"],"last-assistant-message":"OK"}' "$X_LINKED")
before=$(wc -l <"$HUB_LOG")
AI_TODO_TMUX_SESSION="$XTMUX" "$NOTIFY" "$TURN" || fail "codex notify exited non-zero"
[[ $(wc -l <"$HUB_LOG") -eq $((before + 1)) ]] || fail "codex notify did not post"
python3 - "$HUB_LOG" "$X_LINKED" <<'PY' || fail "codex notify request was wrong: $(tail -1 "$HUB_LOG")"
import json, sys
req = json.loads(open(sys.argv[1]).read().splitlines()[-1])
assert req["path"] == "/api/conversations/status", req
assert req["auth"] == "Bearer s3cret", req
assert isinstance(req["body"].pop("event_timestamp_ns"), int), req
assert req["body"] == {"session_id": sys.argv[2], "tool": "codex", "status": "idle", "attended": False}, req
PY
APPROVAL=$(printf '{"type":"approval-requested","thread-id":"%s"}' "$X_LINKED")
date +%s >"$ACTIVITY"
AI_TODO_TMUX_SESSION="$XTMUX" AI_TODO_CLIENT_ACTIVITY_FILE="$ACTIVITY" AI_TODO_RECHECK_DELAY=0 "$NOTIFY" "$APPROVAL"
[[ "$(last_status)" == waiting && "$(last_attended)" == True ]] || fail "approval-requested was not reported as attended waiting"
echo $(( $(date +%s) - 3600 )) >"$ACTIVITY"
printf '%s\n' "$ACTIVITY" >"${SANDBOX}/touch-on-post"
before=$(wc -l <"$HUB_LOG")
AI_TODO_TMUX_SESSION="$XTMUX" AI_TODO_CLIENT_ACTIVITY_FILE="$ACTIVITY" AI_TODO_RECHECK_DELAY=2 "$NOTIFY" "$APPROVAL"
[[ $(wc -l <"$HUB_LOG") -eq $((before + 2)) && "$(last_attended)" == True ]] || fail "codex re-check did not report the answer: $(tail -2 "$HUB_LOG")"
echo $(( $(date +%s) - 3600 )) >"$ACTIVITY"
printf '%s\n' "$ACTIVITY" >"${SANDBOX}/touch-on-post"
before=$(wc -l <"$HUB_LOG")
AI_TODO_TMUX_SESSION="$XTMUX" AI_TODO_CLIENT_ACTIVITY_FILE="$ACTIVITY" AI_TODO_RECHECK_DELAY=2 "$NOTIFY" "$APPROVAL" &
recheck_pid=$!
wait_for_posts $((before + 1))
AI_TODO_TMUX_SESSION="$XTMUX" "$NOTIFY" "$TURN"
wait "$recheck_pid"
[[ $(wc -l <"$HUB_LOG") -eq $((before + 2)) && "$(last_status)" == idle ]] \
  || fail "codex re-check posted after the turn completed: $(tail -2 "$HUB_LOG")"
pass "codex notify posts idle on agent-turn-complete (waiting on approval-requested) with tool=codex and the token"

before=$(wc -l <"$HUB_LOG")
AI_TODO_TMUX_SESSION="ai/claude/todo-0f3a9c21" "$NOTIFY" "$TURN"
env -u TMUX -u AI_TODO_TMUX_SESSION "$NOTIFY" "$TURN"
[[ $(wc -l <"$HUB_LOG") -eq $((before + 2)) && "$(last_attended)" == False ]] \
  || fail "codex notify did not report a thread outside a todo session: $(tail -1 "$HUB_LOG")"
pass "codex notify reports threads outside a todo tmux session (desktop app, shared app-server) by id"

# The shared app-server's tmux environment is another todo's: the pane running
# `codex resume <thread-id>` decides attended, not $TMUX.
RESUME_NAME="ai/codex/todo-5e5e5e5e"
tmux -L "$SOCK" new-session -d -s "$RESUME_NAME" -- /bin/sh -c "exec -a 'codex resume ${X_LINKED}' sleep 60" \
  || fail "could not start the resume pane"
sleep 0.3
date +%s >"$ACTIVITY"
env -u TMUX -u AI_TODO_TMUX_SESSION AI_TODO_CLIENT_ACTIVITY_FILE="$ACTIVITY" "$NOTIFY" "$TURN"
[[ "$(last_attended)" == True ]] || fail "codex attended was not found through the resume pane: $(tail -1 "$HUB_LOG")"
tmux -L "$SOCK" kill-session -t "=$RESUME_NAME"
pass "codex notify finds the todo tmux session whose pane resumes the thread, for attended"

before=$(wc -l <"$HUB_LOG")
AI_TODO_TMUX_SESSION="$XTMUX" "$NOTIFY" '{"type":"something-else","thread-id":"x"}'
AI_TODO_TMUX_SESSION="$XTMUX" "$NOTIFY" 'not json'
AI_TODO_TMUX_SESSION="$XTMUX" "$NOTIFY" '{"type":"agent-turn-complete","thread-id":"../../etc"}'
AI_TODO_TMUX_SESSION="$XTMUX" "$NOTIFY"
[[ $(wc -l <"$HUB_LOG") -eq $before ]] || fail "codex notify posted for a non-todo session or bad payload"
pass "codex notify ignores other events, bad JSON and bad ids"

CHAIN_LOG="${SANDBOX}/chain.log"
printf '#!/bin/sh\nprintf "%%s|" "$@" >>"%s"\n' "$CHAIN_LOG" >"${SANDBOX}/orig-notify"
chmod +x "${SANDBOX}/orig-notify"
before=$(wc -l <"$HUB_LOG")
AI_TODO_TMUX_SESSION="$XTMUX" "$NOTIFY" --chain "${SANDBOX}/orig-notify" turn-ended "$TURN"
[[ "$(cat "$CHAIN_LOG")" == "turn-ended|${TURN}|" ]] || fail "chained notify got wrong args: $(cat "$CHAIN_LOG")"
[[ $(wc -l <"$HUB_LOG") -eq $((before + 1)) ]] || fail "chained codex notify did not post"
rm -f "$CHAIN_LOG"
AI_TODO_TMUX_SESSION="other" "$NOTIFY" --chain "${SANDBOX}/orig-notify" turn-ended "$TURN"
[[ "$(cat "$CHAIN_LOG")" == "turn-ended|${TURN}|" ]] || fail "chained notify must run even for non-todo sessions"
pass "codex notify --chain runs the original program with its args + the JSON, and still reports"

printf "TODO_HUB_URL='http://127.0.0.1:9'\nTODO_API_TOKEN='s3cret'\n" >"$CONF"
start=$(date +%s)
printf '{"session_id":"%s"}' "$SID" | AI_TODO_TMUX_SESSION="$NAME" "$HOOK" busy || fail "hook failed with the hub down"
[[ $(( $(date +%s) - start )) -le 4 ]] || fail "hook took too long with the hub down"
start=$(date +%s)
printf '{"session_id":"%s"}' "$SID" | AI_TODO_HOOK_SYNC= AI_TODO_TMUX_SESSION="$NAME" "$HOOK" busy || fail "background hook failed"
[[ $(( $(date +%s) - start )) -le 1 ]] || fail "background hook blocked"
pass "hook exits 0 quickly when the hub is down, and returns immediately in background mode"

# Stop -> ai-todo-memory trigger (detached), via a fake ai-todo-memory that records its argv.
printf "TODO_HUB_URL='%s'\nTODO_API_TOKEN='s3cret'\n" "$HUB_URL" >"$CONF"
FAKE_MEMORY="${SANDBOX}/bin/fake-ai-todo-memory"
MEMORY_TRIGGERS="${SANDBOX}/memory-triggers.log"
printf '#!/bin/sh\necho "$*" >>"%s"\nsleep 5\n' "$MEMORY_TRIGGERS" >"$FAKE_MEMORY"
chmod +x "$FAKE_MEMORY"
posts=$(wc -l <"$HUB_LOG")
printf '{"session_id":"%s","hook_event_name":"Stop"}' "$SID" | AI_TODO_MEMORY_RUN=1 AI_TODO_MEMORY_BIN="$FAKE_MEMORY" AI_TODO_TMUX_SESSION="$NAME" "$HOOK" idle
sleep 0.3
[[ $(wc -l <"$HUB_LOG") -eq $posts && ! -e "$MEMORY_TRIGGERS" ]] || fail "hook did something under AI_TODO_MEMORY_RUN"
pass "hook_noop_under_memory_run: no status post and no trigger inside ai-todo-memory's own claude run"

start=$(python3 -c 'import time; print(time.time())')
printf '{"session_id":"%s","transcript_path":"/x/p q/%s.jsonl","hook_event_name":"Stop"}' "$SID" "$SID" \
  | AI_TODO_MEMORY_BIN="$FAKE_MEMORY" AI_TODO_TMUX_SESSION="ai/claude/globex-revenue" "$HOOK" idle
# The fake ai-todo-memory sleeps 5 s: returning well before that means it runs detached.
python3 -c 'import sys, time; sys.exit(0 if time.time() - float(sys.argv[1]) < 4 else 1)' "$start" || fail "the hook waited for ai-todo-memory"
for _ in $(seq 1 30); do [[ -s "$MEMORY_TRIGGERS" ]] && break; sleep 0.1; done
[[ "$(cat "$MEMORY_TRIGGERS")" == "trigger claude ${SID} --transcript /x/p q/${SID}.jsonl" ]] || fail "trigger argv wrong: $(cat "$MEMORY_TRIGGERS" 2>/dev/null)"
[[ $(wc -l <"$HUB_LOG") -eq $((posts + 1)) ]] || fail "a non-todo session did not post status"
for st in waiting busy tool; do
  printf '{"session_id":"%s","transcript_path":"/x/y.jsonl"}' "$SID" | AI_TODO_MEMORY_BIN="$FAKE_MEMORY" AI_TODO_TMUX_SESSION="$NAME" "$HOOK" "$st"
done
printf '{"session_id":"%s"}' "$SID" | AI_TODO_MEMORY_BIN="$FAKE_MEMORY" AI_TODO_TMUX_SESSION="$NAME" "$HOOK" idle
sleep 0.5
[[ "$(wc -l <"$MEMORY_TRIGGERS" | tr -d ' ')" == 2 && "$(tail -n 1 "$MEMORY_TRIGGERS")" == "trigger claude ${SID}" ]] \
  || fail "only idle should trigger (no --transcript when the hook gives none): $(cat "$MEMORY_TRIGGERS")"
pass "hook_idle_triggers_memory_detached: Stop starts 'ai-todo-memory trigger claude <sid> --transcript <path>' in the background for any session; waiting/busy/tool don't"

posts=$(wc -l <"$HUB_LOG")
printf '{"session_id":"%s"}' "$SID" | AI_TODO_MEMORY_BIN="${SANDBOX}/nonexistent/ai-todo-memory" AI_TODO_TMUX_SESSION="$NAME" "$HOOK" idle \
  || fail "hook failed without ai-todo-memory"
[[ $(wc -l <"$HUB_LOG") -eq $((posts + 1)) && "$(last_status)" == idle ]] || fail "hook without ai-todo-memory did not post idle"
pass "hook_without_memory_binary_still_posts_status (and a todo-hub.conf without TODO_COMPUTER_ID)"

# Completion evidence crosses the actual shell/CLI boundary but stays off the wire.
python3 - "$HOOK" "$HUB_LOG" "$SID" "$SANDBOX" <<'PY' || fail "Claude completion hook metadata or activity was lost"
import json, os, pathlib, subprocess, sys
hook, log, sid, sandbox = sys.argv[1:]
queue = pathlib.Path(os.environ["HOME"]) / ".ai-remote/status-state"
def call(event, state, **extra):
    data = dict(session_id=sid, hook_event_name=event, **extra)
    subprocess.run([hook, state], input=json.dumps(data), text=True, check=True)
    return json.loads((queue / ("claude." + sid + ".json")).read_text())
r = call("Stop", "idle", transcript_path=sandbox + "/" + sid + ".jsonl",
         background_tasks=[{"id":"shell", "type":"shell", "command":"private command", "description":"private description"}])
assert r["claude_turn"]["tasks"] == [{"id":"shell", "type":"shell"}], r
assert "private command" not in json.dumps(r) and "private description" not in json.dumps(r), r
r = call("SubagentStart", "busy", agent_id="a")
assert r["claude_turn"]["tasks"][-1] == {"id":"a", "type":"subagent"}, r
r = call("SubagentStop", "busy", agent_id="a", background_tasks=[])
assert r["claude_turn"]["tasks"] == [], r
# Legacy busy/sent files already say busy: PreToolUse must still retire the fence.
r = call("PreToolUse", "tool", tool_name="Bash")
assert "completion" not in r["claude_turn"], r
for req in map(json.loads, pathlib.Path(log).read_text().splitlines()):
    assert not any(k.startswith("_") for k in req["body"]), req
PY
pass "Claude Stop task metadata stays local; agent lifecycle and a main tool invalidate completion correctly"

# --- ai-todo-hook --codex (Codex 0.163+ hooks: same JSON as Claude's) -------------------

codex_hook() { # <status> <event> [extra json fields]: one Codex hook call for X_LINKED
  printf '{"session_id":"%s","turn_id":"t1","hook_event_name":"%s"%s}' "$X_LINKED" "$2" "${3:-}" \
    | AI_TODO_MEMORY_BIN="$FAKE_MEMORY" AI_TODO_TMUX_SESSION="$XTMUX" "$HOOK" --codex "$1"
}
last_body() { python3 -c 'import json,sys; b=json.loads(open(sys.argv[1]).read().splitlines()[-1])["body"]; b.pop("event_timestamp_ns", None); b.pop("turn_started_ns", None); print(json.dumps(b, sort_keys=True))' "$HUB_LOG"; }
: >"$MEMORY_TRIGGERS"
before=$(wc -l <"$HUB_LOG")
codex_hook busy UserPromptSubmit ',"prompt":"go"'
[[ $(wc -l <"$HUB_LOG") -eq $((before + 1)) ]] || fail "codex busy hook did not post"
[[ "$(last_body)" == "{\"attended\": false, \"session_id\": \"${X_LINKED}\", \"status\": \"busy\", \"tool\": \"codex\"}" ]] \
  || fail "codex busy body wrong: $(last_body)"
codex_hook waiting PermissionRequest ',"tool_name":"Bash","tool_input":{"command":"rm -rf x"}'
python3 -c 'import json,sys; b=json.loads(open(sys.argv[1]).read().splitlines()[-1])["body"]; assert isinstance(b.pop("event_timestamp_ns"),int); assert isinstance(b.pop("turn_started_ns"),int); assert b=={"session_id":sys.argv[2],"tool":"codex","status":"waiting","attended":False,"message":"Codex needs your permission to use Bash"}, b' "$HUB_LOG" "$X_LINKED" \
  || fail "codex waiting body wrong: $(last_body)"
codex_hook idle Stop ',"last_assistant_message":"done","stop_hook_active":false'
[[ "$(last_status)" == idle ]] || fail "codex Stop did not post idle"
sleep 0.3
[[ ! -s "$MEMORY_TRIGGERS" ]] || fail "a codex Stop started ai-todo-memory: $(cat "$MEMORY_TRIGGERS")"
pass "hook --codex posts busy / waiting (naming the tool) / idle as session_id + tool=codex, without a memory run"

# notify's idle and the hook's tool share one state file: a PostToolUse after notify's idle
# posts busy again, and a second one doesn't.
AI_TODO_TMUX_SESSION="$XTMUX" "$NOTIFY" "$TURN"
before=$(wc -l <"$HUB_LOG")
codex_hook tool PostToolUse ',"tool_name":"Bash"'
codex_hook tool PostToolUse ',"tool_name":"Bash"'
[[ $(wc -l <"$HUB_LOG") -eq $((before + 1)) && "$(last_status)" == busy ]] || fail "codex tool posts wrong: $(tail -2 "$HUB_LOG")"
pass "hook --codex tool posts busy once after notify's idle (shared hook-state/codex-<id>)"

# A rejected delivery must not make the next tool event skip busy. The hook itself waits
# for HTTP, even without the synchronous re-check test flag.
codex_hook idle Stop
: >"${SANDBOX}/not-found-once"
before=$(wc -l <"$HUB_LOG")
codex_hook tool PreToolUse
codex_hook tool PostToolUse
codex_hook tool PostToolUse
[[ $(wc -l <"$HUB_LOG") -eq $((before + 2)) ]] || fail "failed busy delivery was not retried exactly once"
codex_hook idle Interrupt
[[ "$(last_status)" == idle ]] || fail "Codex interruption did not clear working"
before=$(wc -l <"$HUB_LOG")
printf '{"session_id":"%s"}' "$X_LINKED" | env -u AI_TODO_HOOK_SYNC AI_TODO_TMUX_SESSION="$XTMUX" "$HOOK" --codex busy
[[ $(wc -l <"$HUB_LOG") -eq $((before + 1)) && "$(last_status)" == busy ]] || fail "hook returned before delivery finished"
pass "status delivery finishes before hook exit, retries after HTTP errors, and clears interrupted turns"

before=$(wc -l <"$HUB_LOG")
printf '{"session_id":"%s"}' "$X_LINKED" | AI_TODO_TMUX_SESSION="ai/claude/todo-0f3a9c21" "$HOOK" --codex idle
[[ $(wc -l <"$HUB_LOG") -eq $((before + 1)) && "$(last_attended)" == False ]] || fail "codex hook in a claude todo session: $(tail -1 "$HUB_LOG")"
tmux -L "$SOCK" new-session -d -s "$RESUME_NAME" -- /bin/sh -c "exec -a 'codex resume ${X_LINKED}' sleep 60" \
  || fail "could not start the resume pane"
sleep 0.3
date +%s >"$ACTIVITY"
printf '{"session_id":"%s"}' "$X_LINKED" | env -u TMUX -u AI_TODO_TMUX_SESSION AI_TODO_CLIENT_ACTIVITY_FILE="$ACTIVITY" "$HOOK" --codex busy
[[ "$(last_status)" == busy && "$(last_attended)" == True ]] || fail "codex hook attended not found through the resume pane: $(tail -1 "$HUB_LOG")"
tmux -L "$SOCK" kill-session -t "=$RESUME_NAME"
before=$(wc -l <"$HUB_LOG")
printf '{"session_id":"%s"}' "$X_LINKED" | "$HOOK" --codex seed "$X_LINKED"
printf '{"session_id":"%s"}' "$X_LINKED" | "$HOOK" --codex bogus
[[ $(wc -l <"$HUB_LOG") -eq $before ]] || fail "hook --codex posted for seed or a bad status"
pass "hook --codex finds attended through the codex resume pane only, and ignores seed and bad statuses"
unset AI_TODO_HUB_CONF AI_TODO_HOOK_SYNC
# The hook keeps per-session state under ~/.ai-remote; start the install tests clean.
rm -rf "${HOME}/.ai-remote"

# --- ai_todo_redact.py ------------------------------------------------------------

FIXTURES="${SCRIPT_DIR}/fixtures"
[[ -f "${SCRIPT_DIR}/ai_todo_redact.py" ]] || fail "ai_todo_redact.py is missing"

# Runs python with the redaction module importable; the fixture's local secret is in the env.
redact_py() { MY_SERVICE_TOKEN=LocalTok3n_Value9 python3 - "$SCRIPT_DIR" "${FIXTURES}/secrets.txt" "$@"; }

redact_py <<'PY' || fail "redaction rules"
import os, sys
sys.path.insert(0, sys.argv[1])
import ai_todo_redact as r
secrets = r.secret_values_from_env(os.environ)
seen = set()
for line in open(sys.argv[2], encoding="utf-8"):
    if line.startswith("#") or not line.strip():
        continue
    kind, text, raw = [p.strip() for p in line.rstrip("\n").split(" ::: ")]
    text = text.replace("@@", "").replace("\\n", "\n")
    if kind == "keep":
        continue
    out = r.redact(text, secrets)
    assert f"[REDACTED:{kind}]" in out, (kind, out)
    assert raw not in out, (kind, out)
    seen.add(kind)
want = {"private_key", "anthropic_key", "openai_key", "github_token", "gitlab_token", "slack_token",
        "aws_key", "google_key", "stripe_key", "jwt", "bearer", "url_credentials", "secret",
        "local_secret", "random", "cli_credentials", "cli_secret", "basic_auth", "auth_token"}
assert seen == want, want ^ seen
PY
pass "redaction replaces each rule's sample with [REDACTED:<type>] (PEM, prefixed tokens, JWT, bearer, URL credentials, key/value, local secrets, random strings)"

redact_py <<'PY' || fail "redaction exceptions"
import os, sys
sys.path.insert(0, sys.argv[1])
import ai_todo_redact as r
secrets = r.secret_values_from_env(os.environ)
for line in open(sys.argv[2], encoding="utf-8"):
    if line.startswith("keep ::: "):
        text = line.rstrip("\n").split(" ::: ")[1]
        assert r.redact(text, secrets) == text, (text, r.redact(text, secrets))
PY
pass "redaction_exceptions: 40-hex git SHAs, UUIDs, branch names, paths and prose mentioning tokens stay unchanged"

redact_py <<'PY' || fail "redaction mangled unicode"
import sys
sys.path.insert(0, sys.argv[1])
import ai_todo_redact as r
text = "Ключът е ghp_" + "Zz9Yy8Xx7Ww6Vv5Uu4Tt3Ss2Rr1Qq0Pp9Oo8 🔑 — не го споделяй; password=парола123 ✅"
out = r.redact(text, [])
assert out == "Ключът е [REDACTED:github_token] 🔑 — не го споделяй; password=[REDACTED:secret] ✅", out
plain = "Деплойът чака билда 🚀 — 日本語 ok"
assert r.redact(plain, []) == plain
PY
pass "redaction_keeps_unicode: Cyrillic, CJK and emoji survive around redacted values"

redact_py <<'PY' || fail "key/value redaction"
import sys
sys.path.insert(0, sys.argv[1])
import ai_todo_redact as r
assert r.redact("password=hunter2", []) == "password=[REDACTED:secret]", r.redact("password=hunter2", [])
assert r.redact("TODO_API_TOKEN='abc'", []) == "TODO_API_TOKEN=[REDACTED:secret]", r.redact("TODO_API_TOKEN='abc'", [])
assert r.redact("api_key=sk-ant-" + "Xy7Kp2Lm9Qr4St6Uv8Wx", []) == "api_key=[REDACTED:anthropic_key]"
env = {"TODO_API_TOKEN": "hub-token-123", "MY_KEY": "short", "PATH": "/usr/bin:/bin", "X_SECRET": "abcdefgh12"}
assert sorted(r.secret_values_from_env(env)) == ["abcdefgh12", "hub-token-123"], r.secret_values_from_env(env)
assert r.redact("x hub-token-123 y", ["hub-token-123"]) == "x [REDACTED:local_secret] y"
PY
pass "key_value_keeps_key: password=hunter2 -> password=[REDACTED:secret]; env secrets are collected by name"

redact_py <<'PY' || fail "redaction shapes"
import sys
sys.path.insert(0, sys.argv[1])
import ai_todo_redact as r
cases = {
    "postgres://app:pa/ss@w0rd@db.example.com/prod": "postgres://[REDACTED:url_credentials]@db.example.com/prod",
    "redis://:s3cr3tPw@cache:6379": "redis://[REDACTED:url_credentials]@cache:6379",
    'x {"password": "a b c", "user": "me"}': 'x {"password": [REDACTED:secret], "user": "me"}',
    "curl -u admin:pw12345x https://h": "curl -u [REDACTED:cli_credentials] https://h",
    "Authorization: Basic YWRtaW46aHVudGVyMg==": "Authorization: Basic [REDACTED:basic_auth]",
    "authorization: token 3f786850e387550fdab836ed7e6dc881de23001b": "authorization: token [REDACTED:auth_token]",
    "x --password=hunter3pw --token tok123456 y": "x --password=[REDACTED:cli_secret] --token [REDACTED:cli_secret] y",
    "mysql -h db -uroot -pS3cretPw shop": "mysql -h db -uroot -p[REDACTED:cli_secret] shop",
    "mysql -uroot -p shop": "mysql -uroot -p shop",
    "sshpass -p 'Pa55word' ssh h": "sshpass -p [REDACTED:cli_secret] ssh h",
    "Bearer 3f786850e387550fdab836ed7e6dc881de23001b": "Bearer [REDACTED:bearer]",
}
for raw, want in cases.items():
    assert r.redact(raw, []) == want, (raw, r.redact(raw, []))
PY
redact_py <<'PY' || fail "redaction key names and token prefixes"
import sys
sys.path.insert(0, sys.argv[1])
import ai_todo_redact as r
sentry = "sntrys_eyJpYXQiOjE2OTQwMDAwMDAuMDAwMDAwLCJ1cmwiOiJodHRwcyIsInJlZ2lvbl91cmwiOiJ4In0"
redacted = {
    "DB_PASS=hunter22x": "DB_PASS=[REDACTED:secret]",
    "MYSQL_PWD=s3cretpw1": "MYSQL_PWD=[REDACTED:secret]",
    "SENTRY_DSN=https://abc123@o1.ingest.sentry.io/42": "SENTRY_DSN=[REDACTED:secret]",
    "API_KEY_PROD=zzzzzzzz1": "API_KEY_PROD=[REDACTED:secret]",
    "AUTH=secretvalue1": "AUTH=[REDACTED:secret]",
    "db_credentials=abc123xyz": "db_credentials=[REDACTED:secret]",
    "export " + "NPM_TOKEN=npm_abcdefghijklmnopqrstuvwxyz0123456789": "export NPM_TOKEN=[REDACTED:npm_token]",
    "x " + sentry + " y": "x [REDACTED:sentry_token] y",
    "sntryu_" + "a1b2c3d4e5f6a7b8c9d0e1f2": "[REDACTED:sentry_token]",
    "use npm_abcdefghijklmnopqrstuvwxyz0123456789 here": "use [REDACTED:npm_token] here",
    "tskey-auth-kABCDEF123456-abcdefghijklmnop": "[REDACTED:tailscale_key]",
    "hf_" + "abcdefghijklmnopqrstuvwxyzABCDEFGH": "[REDACTED:huggingface_token]",
}
for raw, want in redacted.items():
    assert r.redact(raw, []) == want, (raw, r.redact(raw, []))
for raw in ["PASSENGER_COUNT=3", "bypass=true", "compass=north", "AUTHOR=alice", "AUTHORS_FILE=a.txt", "pass=true",
            "DSNS=3", "password_policy: none", "PWD=/Users/me/code", "pwd: /Users/me/programming"]:
    assert r.redact(raw, []) == raw, (raw, r.redact(raw, []))
PY
pass "redaction key names: _PASS/_PWD/_AUTH/_DSN/_CREDENTIALS and a trailing _PROD suffix, sntrys_/sntryu_/npm_/tskey-/hf_ tokens; PASSENGER_COUNT and bypass stay"
pass "redaction shapes: URL credentials up to the last @ (empty user, / and @ in the password), quoted key/value values, curl -u, Authorization Basic/Token, --password/--token, mysql -p<v>, sshpass -p"

# --- ai-todo-sessions stats ---------------------------------------------------------

export GIT_CONFIG_NOSYSTEM=1
git_q() { git -c user.name=t -c user.email=t@example.com -c init.defaultBranch=main -c commit.gpgsign=false "$@" >/dev/null 2>&1; }
SHOME="${SANDBOX}/shome"
S_CLAUDE=c0ffee00-0000-4000-8000-000000000001
S_CODEX=019f0000-0000-7000-8000-0000000000c1
S_CWD="${SHOME}/work/app"
S_PROJ="${SHOME}/.claude/projects/-work-app"
S_CODEX_DAY="${SHOME}/.codex/sessions/2026/10/15"
mkdir -p "$S_PROJ" "$S_CODEX_DAY" "$S_CWD"
fixture() { # <fixture file> <destination> <session id> <cwd> [home]
  sed -e "s#@CWD@#$4#g" -e "s#@HOME@#${5:-$SHOME}#g" -e "s#@SID@#$3#g" "${FIXTURES}/$1" >"$2"
}
mini_claude() { # <path> <session id> <cwd> <prompt>: one complete turn
  printf '{"type":"user","uuid":"%s-u","cwd":"%s","timestamp":"2026-10-15T08:00:00.000Z","message":{"role":"user","content":"%s"}}\n' "$2" "$3" "$4" >"$1"
  printf '{"type":"assistant","uuid":"%s-a","cwd":"%s","timestamp":"2026-10-15T08:00:05.000Z","message":{"id":"m-%s","role":"assistant","model":"claude-opus-5-5","stop_reason":"end_turn","content":[{"type":"text","text":"ok"}]}}\n' "$2" "$3" "$2" >>"$1"
}
fixture claude-stats.jsonl "${S_PROJ}/${S_CLAUDE}.jsonl" "$S_CLAUDE" "$S_CWD"
fixture codex-stats.jsonl "${S_CODEX_DAY}/rollout-2026-10-15T09-59-59-${S_CODEX}.jsonl" "$S_CODEX" "$S_CWD"
stats() { HOME="$SHOME" AI_TODO_TZ=Europe/Sofia AI_TODO_HUB_CONF="${SANDBOX}/none.conf" "$SESSIONS" stats --json "$@"; }

stats --session "claude:${S_CLAUDE}" >"${SANDBOX}/stats-claude.json" || fail "stats --json failed"
python3 - "${SANDBOX}/stats-claude.json" "$S_CLAUDE" <<'PY' || fail "claude stats wrong: $(cat "${SANDBOX}/stats-claude.json")"
import json, sys
rows = json.load(open(sys.argv[1]))
assert len(rows) == 1, rows
s = rows[0]
assert list(s) == ["tool", "session_id", "cwd", "title", "repo_root", "repo_url", "stats", "days", "by_model",
                   "workers", "copied_entries_skipped"], list(s)
assert (s["tool"], s["session_id"], s["cwd"], s["title"]) == ("claude", sys.argv[2], "~/work/app", "Add the parser please"), s
assert s["repo_root"] is None and s["repo_url"] is None, s
assert s["stats"] == {
    "prompts": 3, "assistant_turns": 3, "input_tokens": 127, "output_tokens": 210,
    "cache_read_tokens": 17200, "cache_creation_tokens": 350, "active_seconds": 300,
    "first_activity": "2026-10-15T09:00:00Z", "last_activity": "2026-10-15T22:32:00Z",
    "files_touched": ["src/parser.py", "src/config.py", "~/other/notes.md"],
    "models": ["claude-opus-5-5", "claude-sonnet-5"]}, s["stats"]
assert s["by_model"] == {
    "claude-opus-5-5": {"input_tokens": 124, "output_tokens": 150, "cache_read_tokens": 13200, "cache_creation_tokens": 300},
    "claude-sonnet-5": {"input_tokens": 3, "output_tokens": 60, "cache_read_tokens": 4000, "cache_creation_tokens": 50}}, s["by_model"]
assert (s["workers"], s["copied_entries_skipped"]) == ([], 0), s
assert s["days"] == [
    {"day": "2026-10-15", "prompts": 2, "assistant_turns": 2, "input_tokens": 122, "output_tokens": 140,
     "cache_read_tokens": 9100, "cache_creation_tokens": 300, "active_seconds": 180, "files_touched": 3},
    {"day": "2026-10-16", "prompts": 1, "assistant_turns": 1, "input_tokens": 5, "output_tokens": 70,
     "cache_read_tokens": 8100, "cache_creation_tokens": 50, "active_seconds": 120, "files_touched": 1}], s["days"]
PY
pass "stats_claude_numbers: prompts, end_turn turns, usage once per message.id, 10-min active gaps, local-day split, files, models; sidechains skipped"

stats --session "codex:${S_CODEX}" >"${SANDBOX}/stats-codex.json" || fail "codex stats failed"
python3 - "${SANDBOX}/stats-codex.json" "$S_CODEX" <<'PY' || fail "codex stats wrong: $(cat "${SANDBOX}/stats-codex.json")"
import json, sys
s = json.load(open(sys.argv[1]))[0]
assert (s["tool"], s["session_id"], s["cwd"], s["title"]) == ("codex", sys.argv[2], "~/work/app", "Refactor the module"), s
assert s["stats"] == {
    "prompts": 2, "assistant_turns": 2, "input_tokens": 1500, "output_tokens": 450,
    "cache_read_tokens": 2500, "cache_creation_tokens": None, "active_seconds": 50,
    "first_activity": "2026-10-15T10:00:00Z", "last_activity": "2026-10-15T23:00:20Z",
    "files_touched": ["src/new.py", "src/old.py", "src/gone.py"], "models": ["gpt-5.5-codex"]}, s["stats"]
assert s["days"] == [
    {"day": "2026-10-15", "prompts": 1, "assistant_turns": 1, "input_tokens": 1000, "output_tokens": 300,
     "cache_read_tokens": 1500, "cache_creation_tokens": None, "active_seconds": 30, "files_touched": 3},
    {"day": "2026-10-16", "prompts": 1, "assistant_turns": 1, "input_tokens": 500, "output_tokens": 150,
     "cache_read_tokens": 1000, "cache_creation_tokens": None, "active_seconds": 20, "files_touched": 0}], s["days"]
PY
pass "stats_codex_numbers: cumulative token_count turned into per-day deltas, task_complete turns, apply_patch files, no cache-creation figure"

[[ "$(stats | python3 -c 'import json,sys; print(sorted(r["tool"] for r in json.load(sys.stdin)))')" == "['claude', 'codex']" ]] \
  || fail "stats --since default did not pick up both recent transcripts"
touch -t "$OLD" "${S_PROJ}/${S_CLAUDE}.jsonl"
[[ "$(stats --since 2 | python3 -c 'import json,sys; print([r["tool"] for r in json.load(sys.stdin)])')" == "['codex']" ]] \
  || fail "stats --since included a transcript not changed in that window"
[[ "$(stats --since 100000 --tool claude | python3 -c 'import json,sys; print([r["tool"] for r in json.load(sys.stdin)])')" == "['claude']" ]] \
  || fail "stats --tool claude wrong"
if stats --session "claude:../x" >/dev/null 2>&1; then fail "stats accepted a bad --session"; else [[ $? -eq 64 ]] || fail "bad --session should exit 64"; fi
pass "stats scope: --since DAYS by transcript mtime (default 1), --tool, --session tool:id validated"

# Workers and copies: a Claude sub-agent, a resumed copy (old sessionId), a copy with the
# sessionId rewritten (same uuids), and Codex sub-agent threads (fork with copied history,
# guardian, nested child).
W_PROJ="${SHOME}/.claude/projects/-work-sub"
W_P=c0ffee00-0000-4000-8000-000000000010
W_R=c0ffee00-0000-4000-8000-000000000011
W_C=c0ffee00-0000-4000-8000-000000000012
W_DAY="${SHOME}/.codex/sessions/2026/10/20"
W_X=019f0000-0000-7000-8000-0000000000d1
W_Y=019f0000-0000-7000-8000-0000000000d2
W_Z=019f0000-0000-7000-8000-0000000000d3
W_W=019f0000-0000-7000-8000-0000000000d4
mkdir -p "$W_PROJ/$W_P/subagents" "$W_DAY"
python3 - "$W_PROJ" "$W_P" "$W_R" "$W_C" "$W_DAY" "$W_X" "$W_Y" "$W_Z" "$W_W" "$S_CWD" <<'PY'
import json, sys, time
proj, P, R, C, day, X, Y, Z, W, cwd = sys.argv[1:]
U1, A1 = "11111111-1111-4111-8111-111111111111", "22222222-2222-4222-8222-222222222222"


def user(sid, uuid, ts, text, **kw):
    return dict(type="user", uuid=uuid, sessionId=sid, cwd=cwd, timestamp="2026-10-20T" + ts + "Z",
                message={"role": "user", "content": text}, **kw)


def asst(sid, uuid, ts, mid, model, usage, **kw):
    i, o, cr, cc = usage
    return dict(type="assistant", uuid=uuid, sessionId=sid, cwd=cwd, timestamp="2026-10-20T" + ts + "Z",
                message={"id": mid, "role": "assistant", "model": model, "stop_reason": "end_turn",
                         "usage": {"input_tokens": i, "output_tokens": o, "cache_read_input_tokens": cr,
                                   "cache_creation_input_tokens": cc},
                         "content": [{"type": "text", "text": "ok"}]}, **kw)


def handback(entry):
    """How a sub-agent ends: a SubagentHandback tool call, stop_reason tool_use (no end_turn)."""
    entry["message"]["stop_reason"] = "tool_use"
    entry["message"]["content"] = [{"type": "tool_use", "id": "toolu_1", "name": "SubagentHandback", "input": {}}]
    return entry


def write(path, rows):
    with open(path, "w") as f:
        for r in rows:
            f.write(json.dumps(r, separators=(",", ":")) + "\n")
    time.sleep(0.05)  # creation order decides which transcript owns a copied entry


write(f"{proj}/{P}.jsonl", [user(P, U1, "10:00:00", "Plan it"),
                            asst(P, A1, "10:00:30", "msg_P1", "claude-opus-5-5", (10, 100, 1000, 50))])
write(f"{proj}/{P}/subagents/agent-a1.jsonl", [
    user(P, "33333333-3333-4333-8333-333333333333", "10:00:05", "Research X", isSidechain=True),
    handback(asst(P, "44444444-4444-4444-8444-444444444444", "10:00:20", "msg_W1", "claude-haiku-5", (5, 40, 500, 20),
                  isSidechain=True))])
with open(f"{proj}/{P}/subagents/agent-a1.meta.json", "w") as f:
    json.dump({"agentType": "Explore", "description": "Research X", "spawnDepth": 1}, f)
write(f"{proj}/{R}.jsonl", [user(P, U1, "10:00:00", "Plan it"),
                            asst(P, A1, "10:00:30", "msg_P1", "claude-opus-5-5", (10, 100, 1000, 50)),
                            user(R, "55555555-5555-4555-8555-555555555555", "11:00:00", "Continue"),
                            asst(R, "66666666-6666-4666-8666-666666666666", "11:00:20", "msg_R1", "claude-opus-5-5",
                                 (1, 10, 100, 0))])
write(f"{proj}/{C}.jsonl", [user(C, U1, "10:00:00", "Plan it"),
                            asst(C, A1, "10:00:30", "msg_P1", "claude-opus-5-5", (10, 100, 1000, 50)),
                            user(C, "77777777-7777-4777-8777-777777777777", "12:00:00", "Another"),
                            asst(C, "88888888-8888-4888-8888-888888888888", "12:00:20", "msg_C1", "claude-opus-5-5",
                                 (2, 20, 0, 0))])


def ev(ts, kind, payload):
    return {"timestamp": "2026-10-20T" + ts + "Z", "type": kind, "payload": payload}


def meta(ts, tid, **kw):
    return ev(ts, "session_meta", dict(id=tid, timestamp="2026-10-20T" + ts + "Z", cwd=cwd, **kw))


def msg(ts, text):
    return ev(ts, "response_item", {"type": "message", "role": "user",
                                    "content": [{"type": "input_text", "text": text}]})


def tokens(ts, i, cached, o):
    return ev(ts, "event_msg", {"type": "token_count", "info": {"total_token_usage": {
        "input_tokens": i, "cached_input_tokens": cached, "output_tokens": o}}})


def done(ts):
    return ev(ts, "event_msg", {"type": "task_complete"})


def model(ts, m):
    return ev(ts, "turn_context", {"cwd": cwd, "model": m})


def spawn(parent, depth, nick):
    return {"subagent": {"thread_spawn": {"parent_thread_id": parent, "depth": depth,
                                          "agent_nickname": nick, "agent_role": None}}}


def rollout(ts, tid, rows):
    write(f"{day}/rollout-2026-10-20T{ts.replace(':', '-')}-{tid}.jsonl", rows)


rollout("09:00:00", X, [meta("09:00:00", X, source="cli"), model("09:00:01", "gpt-5.5-codex"),
                        msg("09:00:02", "Spawn helpers"), tokens("09:00:10", 1000, 200, 100), done("09:00:11")])
rollout("09:05:00", Y, [meta("09:05:00.000", Y, forked_from_id=X, parent_thread_id=X, source=spawn(X, 1, "Kuhn")),
                        model("09:05:00.001", "gpt-5.5-codex"), msg("09:05:00.002", "Spawn helpers"),
                        tokens("09:05:00.003", 1000, 200, 100), done("09:05:00.004"),
                        ev("09:05:00.020", "event_msg", {"type": "thread_settings_applied"}),
                        model("09:05:02", "gpt-5.5-mini"), msg("09:05:03", "Do part 1"),
                        tokens("09:05:30", 1500, 400, 160), done("09:05:31")])
rollout("09:06:00", Z, [meta("09:06:00", Z, parent_thread_id=X, source={"subagent": {"other": "guardian"}}),
                        model("09:06:01", "gpt-5.5-mini"), msg("09:06:02", "<review>check</review>"),
                        tokens("09:06:10", 300, 0, 20), done("09:06:11")])
rollout("09:07:00", W, [meta("09:07:00", W, parent_thread_id=Y, source=spawn(Y, 2, "Noether")),
                        model("09:07:01", "gpt-5.5-mini"), msg("09:07:02", "Do part 1a"),
                        tokens("09:07:10", 50, 0, 5), done("09:07:11")])
PY
stats --session "claude:${W_P}" --session "claude:${W_R}" --session "claude:${W_C}" --session "codex:${W_X}" \
  --session "codex:${W_Y}" >"${SANDBOX}/stats-workers.json" || fail "stats with workers failed"
python3 - "${SANDBOX}/stats-workers.json" "$W_P" "$W_R" "$W_C" "$W_X" "$W_Y" "$W_Z" "$W_W" <<'PY' \
  || fail "worker/copy stats wrong: $(cat "${SANDBOX}/stats-workers.json")"
import json, sys
P, R, C, X, Y, Z, W = sys.argv[2:]
rows = {r["session_id"]: r for r in json.load(open(sys.argv[1]))}
assert sorted(rows) == sorted([P, R, C, X]), sorted(rows)  # a sub-agent thread is not a row of its own
p, r, c, x = rows[P], rows[R], rows[C], rows[X]
assert (p["stats"]["prompts"], p["stats"]["output_tokens"], p["copied_entries_skipped"]) == (1, 100, 0), p
assert p["by_model"] == {"claude-opus-5-5": {"input_tokens": 10, "output_tokens": 100, "cache_read_tokens": 1000,
                                             "cache_creation_tokens": 50}}, p["by_model"]
[w] = p["workers"]
assert (w["id"], w["kind"], w["type"], w["title"], w["depth"]) == ("a1", "agent", "Explore", "Research X", 1), w
assert (w["stats"]["prompts"], w["stats"]["assistant_turns"], w["stats"]["output_tokens"],
        w["stats"]["cache_creation_tokens"], w["stats"]["active_seconds"], w["stats"]["models"]) == (
        1, 1, 40, 20, 15, ["claude-haiku-5"]), w["stats"]
assert w["by_model"] == {"claude-haiku-5": {"input_tokens": 5, "output_tokens": 40, "cache_read_tokens": 500,
                                            "cache_creation_tokens": 20}}, w
assert [d["day"] for d in w["days"]] == ["2026-10-20"], w["days"]
for row, out in ((r, 10), (c, 20)):
    s = row["stats"]
    assert (s["prompts"], s["assistant_turns"], s["output_tokens"], s["active_seconds"],
            row["copied_entries_skipped"], row["workers"]) == (1, 1, out, 20, 2, []), row
assert (x["stats"]["prompts"], x["stats"]["output_tokens"], x["copied_entries_skipped"]) == (1, 100, 0), x
assert x["by_model"] == {"gpt-5.5-codex": {"input_tokens": 800, "output_tokens": 100, "cache_read_tokens": 200,
                                           "cache_creation_tokens": None}}, x["by_model"]
assert [(v["id"], v["kind"], v["type"], v["title"], v["depth"]) for v in x["workers"]] == [
    (Y, "agent", None, "Kuhn", 1), (Z, "internal", "guardian", None, 1), (W, "agent", None, "Noether", 2)], x["workers"]
y, z, n = x["workers"]
assert (y["stats"]["prompts"], y["stats"]["assistant_turns"], y["stats"]["input_tokens"],
        y["stats"]["output_tokens"], y["stats"]["cache_read_tokens"], y["stats"]["models"]) == (
        1, 1, 300, 60, 200, ["gpt-5.5-mini"]), y["stats"]
assert y["by_model"] == {"gpt-5.5-mini": {"input_tokens": 300, "output_tokens": 60, "cache_read_tokens": 200,
                                          "cache_creation_tokens": None}}, y
assert (z["stats"]["prompts"], z["stats"]["input_tokens"], z["stats"]["output_tokens"]) == (0, 300, 20), z["stats"]
assert (n["stats"]["prompts"], n["stats"]["output_tokens"]) == (1, 5), n["stats"]
PY
pass "stats_workers: Claude sub-agents and Codex sub-agent threads (fork history skipped, guardian internal, nested) with per-model tokens; resumed and rewritten copies counted once"

touch -t "$OLD" "${W_PROJ}/${W_P}.jsonl" "${W_PROJ}/${W_R}.jsonl" "${W_PROJ}/${W_C}.jsonl" \
  "$W_DAY"/rollout-*-"${W_X}".jsonl "$W_DAY"/rollout-*-"${W_Z}".jsonl "$W_DAY"/rollout-*-"${W_W}".jsonl
touch "$W_PROJ/$W_P/subagents/agent-a1.jsonl" "$W_DAY"/rollout-*-"${W_Y}".jsonl
stats --since 1 >"${SANDBOX}/stats-workers-since.json" || fail "stats --since failed"
python3 - "${SANDBOX}/stats-workers-since.json" "$W_P" "$W_X" "$W_R" "$W_C" <<'PY' \
  || fail "a changed sub-agent transcript did not bring its conversation into --since"
import json, sys
ids = {r["session_id"] for r in json.load(open(sys.argv[1]))}
assert {sys.argv[2], sys.argv[3]} <= ids and not ids & {sys.argv[4], sys.argv[5]}, ids
PY
pass "stats scope: a changed sub-agent transcript brings in its parent conversation"

REPO="${SHOME}/work/repo"
mkdir -p "$REPO"
git_q -C "$REPO" init
git_q -C "$REPO" commit --allow-empty -m init
git_q -C "$REPO" remote add origin "https://deploy:Sup3rPass@example.com/team/repo.git"
git_q -C "$REPO" worktree add "${REPO}/.claude/worktrees/w"
R_WT=c0ffee00-0000-4000-8000-000000000002
R_GONE=c0ffee00-0000-4000-8000-000000000003
R_RMWT=c0ffee00-0000-4000-8000-000000000008
mini_claude "${S_PROJ}/${R_WT}.jsonl" "$R_WT" "${REPO}/.claude/worktrees/w" "work in the worktree"
mini_claude "${S_PROJ}/${R_GONE}.jsonl" "$R_GONE" "${SHOME}/work/gone" "work in a deleted folder"
mini_claude "${S_PROJ}/${R_RMWT}.jsonl" "$R_RMWT" "${REPO}/.claude/worktrees/removed" "work in a worktree removed since"
stats --session "claude:${R_WT}" --session "claude:${R_GONE}" --session "claude:${R_RMWT}" >"${SANDBOX}/stats-repo.json"
python3 - "${SANDBOX}/stats-repo.json" "$R_WT" "$R_GONE" "$R_RMWT" <<'PY' || fail "repo fields wrong: $(cat "${SANDBOX}/stats-repo.json")"
import json, sys
rows = {r["session_id"]: r for r in json.load(open(sys.argv[1]))}
wt, gone = rows[sys.argv[2]], rows[sys.argv[3]]
assert wt["cwd"] == "~/work/repo/.claude/worktrees/w", wt
assert wt["repo_root"] == "~/work/repo", wt
assert wt["repo_url"] == "https://example.com/team/repo.git", wt
assert gone["repo_root"] is None and gone["repo_url"] is None, gone
removed = rows[sys.argv[4]]
assert (removed["cwd"], removed["repo_root"], removed["repo_url"]) == (
    "~/work/repo/.claude/worktrees/removed", "~/work/repo", "https://example.com/team/repo.git"), removed
PY
pass "stats_repo_fields: a worktree resolves to the main repo (with ~), origin credentials stripped, a removed worktree resolves through its parent, a missing cwd outside any repo gives nulls"

# Sessions are often started in a parent folder and then work in a repo below it.
S_MOVED=c0ffee00-0000-4000-8000-000000000006
S_DIP=c0ffee00-0000-4000-8000-000000000007
mkdir -p "${SHOME}/work/app/sub"
python3 "${FIXTURES}/transcript.py" claude "${S_PROJ}/${S_MOVED}.jsonl" "${SHOME}/work" "$S_MOVED" --turn "start in the parent" "ok"
python3 "${FIXTURES}/transcript.py" claude "${S_PROJ}/${S_MOVED}.jsonl" "${SHOME}/work/app" "$S_MOVED" \
  --turn "work in the repo 1" "ok" --turn "work in the repo 2" "ok" --turn "work in the repo 3" "ok"
python3 "${FIXTURES}/transcript.py" claude "${S_PROJ}/${S_DIP}.jsonl" "${SHOME}/work/app" "$S_DIP" \
  --turn "a1" "ok" --turn "a2" "ok" --turn "a3" "ok" --turn "a4" "ok" --turn "a5" "ok"
python3 "${FIXTURES}/transcript.py" claude "${S_PROJ}/${S_DIP}.jsonl" "${SHOME}/work/app/sub" "$S_DIP" --turn "quick look below" "ok"
stats --session "claude:${S_MOVED}" --session "claude:${S_DIP}" >"${SANDBOX}/stats-moved.json" || fail "stats for moved sessions failed"
python3 - "${SANDBOX}/stats-moved.json" "$S_MOVED" "$S_DIP" <<'PY2' || fail "effective cwd wrong: $(cat "${SANDBOX}/stats-moved.json")"
import json, sys
rows = {r["session_id"]: r["cwd"] for r in json.load(open(sys.argv[1]))}
assert rows == {sys.argv[2]: "~/work/app", sys.argv[3]: "~/work/app"}, rows
PY2
pass "stats_effective_cwd: a session started in a parent folder counts for the repo it worked in; a brief dip into a subfolder doesn't move it"

R_SECRET=c0ffee00-0000-4000-8000-000000000004
printf "TODO_HUB_URL='http://127.0.0.1:9'\nTODO_API_TOKEN='conf-secret-token-1'\n" >"${SANDBOX}/stats-hub.conf"
mini_claude "${S_PROJ}/${R_SECRET}.jsonl" "$R_SECRET" "$S_CWD" "deploy with password=hunter2xyz via conf-secret-token-1 and ghp_""A1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p6Q7r8 then write a very long explanation of everything that happened so far in this project"
HOME="$SHOME" AI_TODO_HUB_CONF="${SANDBOX}/stats-hub.conf" "$SESSIONS" stats --json --session "claude:${R_SECRET}" >"${SANDBOX}/stats-title.json"
python3 - "${SANDBOX}/stats-title.json" <<'PY' || fail "title not redacted: $(cat "${SANDBOX}/stats-title.json")"
import json, sys
t = json.load(open(sys.argv[1]))[0]["title"]
assert t.startswith("deploy with password=[REDACTED:secret] via [REDACTED:local_secret] and [REDACTED:github_token] then"), t
assert "hunter2xyz" not in t and "conf-secret-token-1" not in t and "ghp_" not in t, t
assert len(t) == 120, len(t)
PY
pass "stats_title_redacted: the title is the first prompt, redacted (incl. the hub token from todo-hub.conf), then cut to 120 chars"

# --- ai-todo-memory: extraction ---------------------------------------------------------
# Own HOME (restored after the memory sections), a stateful fake hub, the fake claude.

MEMORY="${SCRIPT_DIR}/ai-todo-memory"
TRANSCRIPT="${FIXTURES}/transcript.py"
SAVED_HOME=$HOME
export HOME="${SANDBOX}/mhome"
M_STATE="${HOME}/.ai-remote/memory-state"
M_APP="${HOME}/work/app"
M_PROJ_DIR="${HOME}/.claude/projects/-work-app"
M_HUB_STATE="${SANDBOX}/mhub-state.json"
M_HUB_LOG="${SANDBOX}/mhub.log"
M_CLAUDE_LOG="${SANDBOX}/mclaude"
M_CONF="${SANDBOX}/mhub.conf"
M_REPLY="${FIXTURES}/claude-reply.json"
M_USER="${USER:-$(id -un)}"
mkdir -p "$M_APP" "${HOME}/work/elsewhere" "$M_PROJ_DIR"

hub_reset() {
  cat >"$M_HUB_STATE" <<EOF
{"computers": [{"id": "comp-1", "name": "test-mac", "hostname": "test-mac", "username": "${M_USER}"}],
 "projects": [{"id": "proj-app", "name": "app", "computer": {"id": "comp-1", "name": "test-mac"},
               "folder": "~/work/app", "repo_url": null, "digest_enabled": true}],
 "memories": []}
EOF
}
hub_edit() { # <python code changing the state dict s>
  python3 -c 'import json, sys; p = sys.argv[1]; s = json.load(open(p)); exec(sys.argv[2]); json.dump(s, open(p, "w"))' "$M_HUB_STATE" "$1"
}
hub_reset
: >"$M_HUB_LOG"
python3 "${FIXTURES}/fake-hub.py" "$M_HUB_STATE" "$M_HUB_LOG" "${SANDBOX}/mhub.port" &
EXTRA_PIDS="$EXTRA_PIDS $!"
for _ in $(seq 1 50); do [[ -s "${SANDBOX}/mhub.port" ]] && break; sleep 0.1; done
[[ -s "${SANDBOX}/mhub.port" ]] || fail "memory fake hub did not start"
M_HUB_URL="http://127.0.0.1:$(cat "${SANDBOX}/mhub.port")"
write_conf() { # [extra conf lines...]
  {
    printf "TODO_HUB_URL='%s'\nTODO_API_TOKEN='hub-token-secret-1'\nTODO_COMPUTER_ID='comp-1'\nAI_TODO_MEMORY_DIGEST='off'\n" "$M_HUB_URL"
    for line in "$@"; do printf '%s\n' "$line"; done
  } >"$M_CONF"
}
write_conf

mem() {
  AI_TODO_HUB_CONF="$M_CONF" AI_TODO_CLAUDE_BIN="${FIXTURES}/fake-claude" FAKE_CLAUDE_LOG="$M_CLAUDE_LOG" \
    FAKE_CLAUDE_REPLY="${FAKE_CLAUDE_REPLY:-$M_REPLY}" "$MEMORY" "$@"
}
calls() { cat "${M_CLAUDE_LOG}/count" 2>/dev/null || echo 0; }
stdin_of() { cat "${M_CLAUDE_LOG}/$1.stdin"; }
requests() { # <METHOD> <path>: how many requests the fake hub got
  python3 -c '
import json, sys
print(sum(1 for l in open(sys.argv[1]) if json.loads(l)["method"] == sys.argv[2] and json.loads(l)["path"] == sys.argv[3]))' \
    "$M_HUB_LOG" "$1" "$2"
}
last_body() { # <METHOD> <path>: body of the newest such request
  python3 -c '
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1])]
print(json.dumps([r for r in rows if r["method"] == sys.argv[2] and r["path"] == sys.argv[3]][-1]["body"]))' \
    "$M_HUB_LOG" "$1" "$2"
}
offset_of() { # <tool> <session id>
  python3 -c 'import json, sys; print(json.load(open(sys.argv[1])).get("offset", "none"))' \
    "${M_STATE}/sessions/$1-$2.json" 2>/dev/null || echo none
}
size_of() { wc -c <"$1" | tr -d ' '; }
cfile() { echo "${M_PROJ_DIR}/$1.jsonl"; }

M1=d0d0d0d0-0000-4000-8000-000000000001
python3 "$TRANSCRIPT" claude "$(cfile $M1)" "$M_APP" "$M1" \
  --turn "first prompt about the parser" "first answer" --turn "second prompt about the config" "second answer"
M1_TWO=$(size_of "$(cfile $M1)")
python3 "$TRANSCRIPT" claude "$(cfile $M1)" "$M_APP" "$M1" --open "third prompt still running"
mem run claude "$M1" >"${SANDBOX}/run1.out" || fail "run failed: $(cat "${SANDBOX}/run1.out")"
[[ $(calls) -eq 1 && $(requests POST /api/memories/bulk) -eq 1 ]] \
  || fail "expected 1 claude call and 1 bulk post, got $(calls) / $(requests POST /api/memories/bulk)"
last_body POST /api/memories/bulk | python3 -c '
import json, sys
b = json.load(sys.stdin)
assert (b["computer_id"], b["tool"], b["session_id"], b["cwd"]) == ("comp-1", "claude", sys.argv[1], "~/work/app"), b
assert b["memories"] == [
    {"kind": "decision", "text": "Transcripts are parsed with the stdlib only, no third-party JSON library.",
     "files": ["src/parser.py"], "confidence": 0.9, "supersedes": []},
    {"kind": "gotcha", "text": "The fake hub answers 201 for bulk posts even when every memory is a duplicate.",
     "files": [], "confidence": 0.7, "supersedes": []}], b["memories"]
' "$M1" || fail "bulk body wrong: $(last_body POST /api/memories/bulk)"
stdin_of 1 | python3 -c '
import sys
s, sid = sys.stdin.read(), sys.argv[1]
assert s.startswith("PROJECT: app (~/work/app) on test-mac\nCONVERSATION: claude %s, cwd ~/work/app, excerpt 1/1, 2026-10-16T08:00:00.000Z – " % sid), s[:300]
assert "\n\nALREADY KNOWN:\n- (none)\n\nEXCERPT:\nUSER: first prompt about the parser\n" in s, s
for part in ("[Edit src/f", "ASSISTANT: first answer", "USER: second prompt about the config", "ASSISTANT: second answer"):
    assert part in s, part
for part in ("third prompt", "SECRET-THOUGHT", "TOOL-OUTPUT-OK"):
    assert part not in s, part
' "$M1" || fail "rendered excerpt wrong: $(stdin_of 1)"
[[ "$(offset_of claude "$M1")" == "$M1_TWO" ]] || fail "offset $(offset_of claude "$M1") should end after turn 2 ($M1_TWO)"
[[ $(requests POST /api/sessions/stats) -eq 2 ]] || fail "stats should be pushed before and after extraction"
pass "run_posts_memories_from_complete_turns: one bulk post (computer, tool, session, ~cwd), only complete turns rendered, offset after turn 2, stats pushed"
pass "low_confidence_dropped: a 0.3-confidence memory is not posted"

M2=d0d0d0d0-0000-4000-8000-000000000002
python3 "$TRANSCRIPT" claude "$(cfile $M2)" "$M_APP" "$M2" --turn "only complete prompt" "complete answer"
M2_ONE=$(size_of "$(cfile $M2)")
python3 "$TRANSCRIPT" claude "$(cfile $M2)" "$M_APP" "$M2" --partial "half written prompt"
mem run claude "$M2" >/dev/null || fail "run on a half-written transcript failed"
n=$(calls)
stdin_of "$n" | grep -q "only complete prompt" || fail "complete turn not sent"
! stdin_of "$n" | grep -q "half written" || fail "the turn with a half-written line was sent"
[[ "$(offset_of claude "$M2")" == "$M2_ONE" ]] || fail "offset went past the last complete turn"
python3 "$TRANSCRIPT" claude "$(cfile $M2)" "$M_APP" "$M2" --rest
mem run claude "$M2" >/dev/null || fail "run after the line was finished failed"
[[ $(calls) -eq $((n + 1)) ]] || fail "the finished turn was not sent"
stdin_of $((n + 1)) | grep -q "USER: half written prompt" && stdin_of $((n + 1)) | grep -q "ASSISTANT: half written answer" \
  || fail "the finished turn is incomplete: $(stdin_of $((n + 1)))"
! stdin_of $((n + 1)) | grep -q "only complete prompt" || fail "the old turn was sent again"
[[ "$(offset_of claude "$M2")" == "$(size_of "$(cfile $M2)")" ]] || fail "offset not at EOF after the finished turn"
pass "partial_trailing_line_is_not_consumed: a half-written last line stops the offset before its turn; finished later, only that turn is sent"

before_calls=$(calls)
before_posts=$(requests POST /api/memories/bulk)
mem run claude "$M1" >/dev/null || fail "second run failed"
[[ $(calls) -eq $before_calls && $(requests POST /api/memories/bulk) -eq $before_posts ]] || fail "second run sent something"
pass "second_run_sends_nothing_new: no claude call, no post"

python3 "$TRANSCRIPT" claude "$(cfile $M1)" "$M_APP" "$M1" --finish "third answer done"
mem run claude "$M1" >/dev/null || fail "run after appending failed"
[[ $(calls) -eq $((before_calls + 1)) ]] || fail "appended turn not sent"
s="$(stdin_of $((before_calls + 1)))"
[[ "$s" == *"USER: third prompt still running"* && "$s" == *"ASSISTANT: third answer done"* ]] || fail "appended turn missing: $s"
[[ "$s" != *"first prompt"* && "$s" != *"second prompt"* ]] || fail "old turns sent again: $s"
[[ "$(offset_of claude "$M1")" == "$(size_of "$(cfile $M1)")" ]] || fail "offset not at EOF"
pass "appending_a_turn_sends_only_it"

M_MOVED=d0d0d0d0-0000-4000-8000-0000000000a1
python3 "$TRANSCRIPT" claude "$(cfile $M_MOVED)" "${HOME}/work" "$M_MOVED" --turn "started in the parent folder" "ok"
python3 "$TRANSCRIPT" claude "$(cfile $M_MOVED)" "$M_APP" "$M_MOVED" \
  --turn "then worked in the app 1" "ok" --turn "then worked in the app 2" "ok"
before_calls=$(calls)
mem run claude "$M_MOVED" >/dev/null || fail "run on a session that moved into the project failed"
[[ $(calls) -eq $((before_calls + 1)) ]] || fail "a session that moved into the project was not extracted"
last_body POST /api/memories/bulk | python3 -c '
import json, sys
b = json.load(sys.stdin)
assert (b["session_id"], b["cwd"]) == (sys.argv[1], "~/work/app"), b
' "$M_MOVED" || fail "moved session posted with the wrong cwd: $(last_body POST /api/memories/bulk)"
pass "run_uses_effective_cwd: a session launched in a parent folder that worked in the project is extracted for the project"

python3 - "${M_CLAUDE_LOG}" "$HOME" <<'PY' || fail "claude flags/env/cwd wrong: $(cat "${M_CLAUDE_LOG}/1.argv")"
import json, sys
log, home = sys.argv[1], sys.argv[2]
argv = json.load(open(log + "/1.argv"))
schema = {"type": "object", "additionalProperties": False, "required": ["memories"],
          "properties": {"memories": {"type": "array", "maxItems": 12, "items": {
              "type": "object", "additionalProperties": False, "required": ["kind", "text", "confidence"],
              "properties": {
                  "kind": {"type": "string", "enum": ["decision", "gotcha", "open_thread"]},
                  "text": {"type": "string", "minLength": 10, "maxLength": 400},
                  "files": {"type": "array", "maxItems": 20, "items": {"type": "string", "maxLength": 300}},
                  "confidence": {"type": "number", "minimum": 0, "maximum": 1},
                  "supersedes": {"type": "array", "maxItems": 10, "items": {"type": "string"}}}}},
              "used": {"type": "array", "maxItems": 20, "items": {"type": "string"}}}}
assert argv[:5] == ["-p", "--no-session-persistence", "--output-format", "json", "--json-schema"], argv[:5]
assert json.loads(argv[5]) == schema, argv[5]
assert argv[6:15] == ["--tools", "", "--strict-mcp-config", "--setting-sources", "", "--model", "sonnet", "--system-prompt", argv[14]], argv[6:]
prompt = argv[14]
assert prompt.startswith("You extract durable project memory from an excerpt of an AI coding conversation.\n"), prompt
assert "- Section codes like Sp, I, Si and P are opaque labels: copy them as-is, never expand or interpret them.\n" in prompt
assert prompt.endswith("- If nothing durable happened, return an empty list."), prompt[-80:]
assert "- Skip what only matters to this session: temporary or scratch paths" in prompt, prompt
assert len(argv) == 15, argv
assert open(log + "/1.env").read() == "1\n"
assert open(log + "/1.cwd").read().strip() == home + "/.ai-remote/memory-state/run"
PY
[[ "$(stat -f '%Lp' "$M_STATE" 2>/dev/null || stat -c '%a' "$M_STATE")" == 700 ]] || fail "memory-state is not mode 700"
pass "claude_flags_and_env: -p --no-session-persistence --output-format json --json-schema <spec schema> --tools \"\" --strict-mcp-config --setting-sources \"\" --model sonnet --system-prompt; AI_TODO_MEMORY_RUN=1; cwd memory-state/run"

M3=d0d0d0d0-0000-4000-8000-000000000003
python3 - "$FIXTURES" "$(cfile $M3)" "$M_APP" "$M3" "${SANDBOX}/reply-secret.json" "${SANDBOX}/raw-secrets.txt" <<'PY'
import json, sys
sys.path.insert(0, sys.argv[1])
import transcript
texts, raws = [], []
for line in open(sys.argv[1] + "/secrets.txt", encoding="utf-8"):
    if line.startswith("#") or not line.strip() or line.startswith("keep"):
        continue
    kind, text, raw = [p.strip() for p in line.rstrip("\n").split(" ::: ")]
    texts.append(text.replace("@@", "").replace("\\n", "\n"))
    raws.append(raw)
raws.append("hub-token-secret-1")
prompt = "keep these safe: " + " | ".join(texts[:12]) + " and the hub token hub-token-secret-1"
transcript.append("claude", sys.argv[2], sys.argv[3], sys.argv[4],
                  [("turn", prompt, "noted: " + " | ".join(texts[12:]))])
token = "ghp_" + "Q1w2E3r4T5y6U7i8O9p0A1s2D3f4G5h6J7k8"
raws.append(token[4:])
json.dump({"type": "result", "is_error": False, "structured_output": {"memories": [
    {"kind": "gotcha", "text": "Deploys authenticate with " + token + " from the vault.", "files": [], "confidence": 0.9}]}},
    open(sys.argv[5], "w"))
open(sys.argv[6], "w").write("\n".join(raws) + "\n")
PY
MY_SERVICE_TOKEN=LocalTok3n_Value9 FAKE_CLAUDE_REPLY="${SANDBOX}/reply-secret.json" mem run claude "$M3" >/dev/null || fail "secrets run failed"
python3 - "${M_CLAUDE_LOG}/$(calls).stdin" "$M_HUB_LOG" "${SANDBOX}/raw-secrets.txt" <<'PY' || fail "a secret leaked"
import json, sys
stdin = open(sys.argv[1]).read()
hub = "\n".join(json.dumps(json.loads(l)["body"]) for l in open(sys.argv[2]))
for raw in open(sys.argv[3]).read().split("\n"):
    if raw:
        assert raw not in stdin, ("claude stdin", raw)
        assert raw not in hub, ("hub request", raw)
assert "[REDACTED:" in stdin and "[REDACTED:github_token] from the vault" in hub
PY
pass "stdin_has_no_secrets: no sample secret (nor the hub token) reaches claude's stdin, the posted memories or the stats title"

M3C=d0d0d0d0-0000-4000-8000-0000000000c3
python3 - "$FIXTURES" "$(cfile $M3C)" "$M_APP" "$M3C" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import transcript
w = transcript.Writer("claude", sys.argv[2], sys.argv[3], sys.argv[4])
token = "ghp_" + "A1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p6Q7r8"
command = "echo " + "x" * 180 + " " + token + " | gh auth login --with-token"  # the 200-char cut lands in the token
w.add({"type": "user", "message": {"role": "user", "content": "log in with the long command"}})
w.add({"type": "assistant", "message": {"id": "m-cut", "role": "assistant", "model": "m", "stop_reason": "tool_use",
       "content": [{"type": "tool_use", "id": "tc", "name": "Bash", "input": {"command": command}}]}})
w.add({"type": "user", "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "tc", "content": "ok"}]}})
w.claude_finish("y" * 1990 + " LocalTok3n_Value9 was used")  # the 2000-char cut lands in the env secret
w.write()
PY
MY_SERVICE_TOKEN=LocalTok3n_Value9 mem run claude "$M3C" >/dev/null || fail "truncation run failed"
s="$(stdin_of "$(calls)")"
[[ "$s" == *"[Bash: echo xxx"* && "$s" == *"ASSISTANT: yyy"* ]] || fail "truncation fixture not rendered: ${s:0:400}"
[[ "$s" != *"A1b2C3d4"* && "$s" != *"LocalTok3"* ]] || fail "a secret cut by the truncation leaked a fragment"
pass "renderer redacts before it truncates: no fragment of a token cut at 200 chars or an env secret cut at 2000 chars"

M4=d0d0d0d0-0000-4000-8000-000000000004
TODAY="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
hub_edit "
m = lambda i, **kw: dict(dict(id=i, project_id='proj-app', todo_id=None, computer_id='comp-1', tool='claude', session_id='x',
        kind='decision', text='memory ' + i, files=[], confidence=0.9, source='extracted', pinned=False, archived=False,
        created_at='2020-01-01T00:00:00Z'), **kw)
s['memories'] += [m('known-sess', session_id='$M4', archived=True), m('known-open', kind='open_thread', tool='codex'),
                  m('known-pin', pinned=True, tool=None, session_id=None), m('known-recent', created_at='$TODAY'),
                  m('known-old'), m('other-proj', project_id='proj-other', created_at='$TODAY')]"
python3 "$TRANSCRIPT" claude "$(cfile $M4)" "$M_APP" "$M4" --turn "close the open thread" "closed"
mem run claude "$M4" >/dev/null || fail "already-known run failed"
s="$(stdin_of "$(calls)")"
for id in known-sess known-open known-pin known-recent; do [[ "$s" == *"- [${id}] "* ]] || fail "ALREADY KNOWN lacks $id: $s"; done
[[ "$s" == *"- [known-open] open_thread: memory known-open"* ]] || fail "known line format wrong: $s"
for id in known-old other-proj; do [[ "$s" != *"[${id}]"* ]] || fail "ALREADY KNOWN lists $id"; done
pass "already_known_is_sent: this session's (archived too), the project's pinned, open threads and last 30 days; not old or other-project memories"

M5=d0d0d0d0-0000-4000-8000-000000000005
python3 "$TRANSCRIPT" claude "$(cfile $M5)" "$M_APP" "$M5" --turn "confidence prompt" "answer"
AI_TODO_MEMORY_MIN_CONFIDENCE=0.8 mem run claude "$M5" >/dev/null || fail "min-confidence run failed"
[[ "$(last_body POST /api/memories/bulk | python3 -c 'import json,sys; print([m["kind"] for m in json.load(sys.stdin)["memories"]])')" == "['decision']" ]] \
  || fail "AI_TODO_MEMORY_MIN_CONFIDENCE not applied"
pass "AI_TODO_MEMORY_MIN_CONFIDENCE raises the confidence cut"

M6=d0d0d0d0-0000-4000-8000-000000000006
python3 "$TRANSCRIPT" claude "$(cfile $M6)" "$M_APP" "$M6" --turn "failure prompt" "answer"
printf '{"type":"result","is_error":true,"result":"boom"}' >"${SANDBOX}/reply-error.json"
printf '{"type":"result","is_error":false,"result":"plain text only"}' >"${SANDBOX}/reply-plain.json"
posts=$(requests POST /api/memories/bulk)
for variant in exit is_error no_structured; do
  rc=0
  case $variant in
    exit) FAKE_CLAUDE_EXIT=1 mem run claude "$M6" >/dev/null 2>&1 || rc=$? ;;
    is_error) FAKE_CLAUDE_REPLY="${SANDBOX}/reply-error.json" mem run claude "$M6" >/dev/null 2>&1 || rc=$? ;;
    no_structured) FAKE_CLAUDE_REPLY="${SANDBOX}/reply-plain.json" mem run claude "$M6" >/dev/null 2>&1 || rc=$? ;;
  esac
  [[ $rc -ne 0 ]] || fail "run succeeded although claude failed ($variant)"
  [[ $(requests POST /api/memories/bulk) -eq $posts && "$(offset_of claude "$M6")" == none ]] || fail "claude failure ($variant) posted or moved the offset"
done
mem run claude "$M6" >/dev/null || fail "run after the failures failed"
[[ "$(offset_of claude "$M6")" == "$(size_of "$(cfile $M6)")" ]] || fail "offset not saved after recovery"
grep -q "step=extract" "${M_STATE}/memory.log" || fail "claude failures not logged"
! grep -q "failure prompt" "${M_STATE}/memory.log" || fail "memory.log holds transcript text"
grep -q "step=extract.*claude reported an error: boom" "${M_STATE}/memory.log" || fail "claude's own error message not logged"
M6R=d0d0d0d0-0000-4000-8000-0000000000a6
python3 "$TRANSCRIPT" claude "$(cfile $M6R)" "$M_APP" "$M6R" --turn "reason prompt" "answer"
printf '[{"type":"system"},{"type":"result","is_error":true,"api_error_status":529,"result":"Overloaded for hub-token-secret-1\\nsecond line"}]' >"${SANDBOX}/reply-529.json"
if FAKE_CLAUDE_EXIT=1 FAKE_CLAUDE_REPLY="${SANDBOX}/reply-529.json" mem run claude "$M6R" >/dev/null 2>&1; then fail "run succeeded although claude exited 1"; fi
grep "$M6R" "${M_STATE}/memory.log" | grep -q "claude exit 1: 529 Overloaded for .* second line" || fail "the reason for claude's exit is not logged"
! grep -q "hub-token-secret-1" "${M_STATE}/memory.log" || fail "memory.log holds a secret from claude's error"
# A secret across the point where the message is cut must not leave its first half behind.
python3 -c 'import json; print(json.dumps({"type": "result", "is_error": True, "result": "x" * 195 + " hub-token-secret-1 " + "y" * 200}))' >"${SANDBOX}/reply-long.json"
if FAKE_CLAUDE_EXIT=1 FAKE_CLAUDE_REPLY="${SANDBOX}/reply-long.json" mem run claude "$M6R" >/dev/null 2>&1; then fail "run succeeded although claude exited 1"; fi
grep -q "claude exit 1: x\{195\}" "${M_STATE}/memory.log" || fail "the long reason is not logged"
! grep -qE "hub-|y{30}" "${M_STATE}/memory.log" || fail "memory.log holds part of a secret, or an uncut message"
# A normal reply with a failing exit could quote the transcript: only the exit is logged.
printf '{"type":"result","is_error":false,"result":"quoted reason prompt"}' >"${SANDBOX}/reply-quoting.json"
if FAKE_CLAUDE_EXIT=1 FAKE_CLAUDE_REPLY="${SANDBOX}/reply-quoting.json" mem run claude "$M6R" >/dev/null 2>&1; then fail "run succeeded although claude exited 1"; fi
! grep -q "reason prompt" "${M_STATE}/memory.log" || fail "memory.log holds claude's normal reply"
mem run claude "$M6R" >/dev/null || fail "run after the reported error failed"
pass "claude_failure_reason: claude's error message is logged on one line, without secrets or a normal reply's text"
pass "claude_failure_keeps_offset: exit 1, is_error or no structured_output -> no post, offset unchanged, non-zero exit, logged without transcript text"

long_turns() { # <session id> <count>
  python3 - "$FIXTURES" "$(cfile "$1")" "$M_APP" "$1" "$2" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import transcript
steps = [("turn", "long prompt %02d " % i + "lorem ipsum dolor sit amet " * 14, "answer %02d" % i) for i in range(1, int(sys.argv[5]) + 1)]
transcript.append("claude", sys.argv[2], sys.argv[3], sys.argv[4], steps)
PY
}
M7=d0d0d0d0-0000-4000-8000-000000000007
long_turns "$M7" 12
base=$(calls)
AI_TODO_MEMORY_CHUNK_CHARS=2000 mem trigger claude "$M7" >/dev/null 2>&1 || fail "trigger failed"
[[ $(calls) -eq $((base + 3)) ]] || fail "trigger made $(( $(calls) - base )) claude calls, expected the cap of 3"
for n in $(seq $((base + 1)) $((base + 3))); do
  [[ $(stdin_of "$n" | python3 -c 'import sys; print(len(sys.stdin.read()))') -le 2000 ]] || fail "chunk $n is longer than 2000 chars"
done
o=$(offset_of claude "$M7")
[[ "$o" != none && "$o" -gt 0 && "$o" -lt $(size_of "$(cfile $M7)") ]] || fail "offset after 3 chunks wrong: $o"
M8=d0d0d0d0-0000-4000-8000-000000000008
long_turns "$M8" 12
base=$(calls)
if AI_TODO_MEMORY_CHUNK_CHARS=2000 FAKE_CLAUDE_EXIT=1 FAKE_CLAUDE_EXIT_AT=$((base + 2)) mem run claude "$M8" >/dev/null 2>&1; then
  fail "run with a failing second chunk succeeded"
fi
o=$(offset_of claude "$M8")
[[ $(calls) -eq $((base + 2)) && "$o" != none && "$o" -gt 0 ]] || fail "first chunk's offset not saved before the failure ($o)"
first_chunk="$(stdin_of $((base + 1)))"
AI_TODO_MEMORY_CHUNK_CHARS=2000 mem run claude "$M8" >/dev/null || fail "resumed run failed"
[[ "$(offset_of claude "$M8")" == "$(size_of "$(cfile $M8)")" ]] || fail "resumed run did not reach the end"
[[ "$first_chunk" == *"long prompt 01"* && "$(stdin_of $((base + 3)))" != *"long prompt 01"* ]] || fail "resumed run re-sent the first chunk"
[[ "$(stdin_of $((base + 3)))" == *"excerpt 1/"* ]] || fail "resumed run chunk numbering wrong"
pass "chunking_caps: chunks <= AI_TODO_MEMORY_CHUNK_CHARS, a trigger stops after 3, the offset advances per successful chunk, a later run continues"

M9=d0d0d0d0-0000-4000-8000-000000000009
mkdir -p "${HOME}/.claude/projects/-work-elsewhere"
python3 "$TRANSCRIPT" claude "${HOME}/.claude/projects/-work-elsewhere/${M9}.jsonl" "${HOME}/work/elsewhere" "$M9" --turn "unrelated prompt" "answer"
base=$(calls)
stats_before=$(requests POST /api/sessions/stats)
mem run claude "$M9" >/dev/null || fail "run outside a project failed"
[[ $(calls) -eq $base ]] || fail "claude ran for a conversation outside any project"
[[ $(requests POST /api/sessions/stats) -eq $((stats_before + 1)) ]] || fail "stats not pushed for a conversation outside any project"
last_body POST /api/sessions/stats | python3 -c '
import json, sys
b = json.load(sys.stdin)
assert b["computer_id"] == "comp-1" and [s["session_id"] for s in b["sessions"]] == [sys.argv[1]], b
assert b["sessions"][0]["cwd"] == "~/work/elsewhere" and b["sessions"][0]["title"] == "unrelated prompt", b
' "$M9" || fail "stats body wrong: $(last_body POST /api/sessions/stats)"
AI_TODO_STATS=off mem run claude "$M9" >/dev/null || fail "run with stats off failed"
[[ $(requests POST /api/sessions/stats) -eq $((stats_before + 1)) ]] || fail "AI_TODO_STATS=off still pushed stats"
mem run claude "$M9" --force >/dev/null || fail "run --force failed"
[[ $(calls) -eq $((base + 1)) ]] || fail "--force did not extract outside a project"
pass "not_in_project_skips_extraction_but_pushes_stats; AI_TODO_STATS=off pushes nothing; --force extracts anyway"

M10=d0d0d0d0-0000-4000-8000-00000000000a
python3 "$TRANSCRIPT" claude "$(cfile $M10)" "$M_APP" "$M10" --turn "memory off prompt" "answer"
base=$(calls)
stats_before=$(requests POST /api/sessions/stats)
AI_TODO_MEMORY=off mem run claude "$M10" >/dev/null || fail "run with memory off (env) failed"
write_conf "AI_TODO_MEMORY='off'"
mem run claude "$M10" >/dev/null || fail "run with memory off (conf) failed"
write_conf
[[ $(calls) -eq $base ]] || fail "AI_TODO_MEMORY=off still called claude"
[[ $(requests POST /api/sessions/stats) -eq $((stats_before + 2)) ]] || fail "AI_TODO_MEMORY=off stopped the stats push"
pass "memory_off_switch: AI_TODO_MEMORY='off' (conf or env) -> no claude call; stats still pushed"

M11=d0d0d0d0-0000-4000-8000-00000000000b
python3 "$TRANSCRIPT" claude "$(cfile $M11)" "$M_APP" "$M11" --turn "dry run prompt" "answer"
base=$(calls)
posts=$(wc -l <"$M_HUB_LOG")
mem run claude "$M11" --dry-run >"${SANDBOX}/dry.json" || fail "dry run failed"
python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
assert d["session_id"] == sys.argv[2] and [m["kind"] for m in d["memories"]] == ["decision", "gotcha"], d
' "${SANDBOX}/dry.json" "$M11" || fail "dry run output wrong: $(cat "${SANDBOX}/dry.json")"
[[ $(calls) -eq $((base + 1)) ]] || fail "dry run did not call claude"
python3 -c '
import json, sys
new = [json.loads(l) for l in open(sys.argv[1]).readlines()[int(sys.argv[2]):]]
assert all(r["method"] == "GET" for r in new), new
' "$M_HUB_LOG" "$posts" || fail "dry run sent a POST"
[[ ! -e "${M_STATE}/sessions/claude-${M11}.json" ]] || fail "dry run wrote session state"
pass "dry_run_changes_nothing: prints the memories JSON; no POST, no state"

X1=019f0000-0000-7000-8000-0000000000d1
X1_FILE="${HOME}/.codex/sessions/2026/10/16/rollout-2026-10-16T08-00-00-${X1}.jsonl"
python3 "$TRANSCRIPT" codex "$X1_FILE" "$M_APP" "$X1" --turn "codex first prompt" "codex first answer" --turn "codex second prompt" "codex second answer"
X1_TWO=$(size_of "$X1_FILE")
python3 "$TRANSCRIPT" codex "$X1_FILE" "$M_APP" "$X1" --open "codex third prompt"
mem run codex "$X1" >/dev/null || fail "codex run failed"
s="$(stdin_of "$(calls)")"
[[ "$s" == *"CONVERSATION: codex ${X1}, cwd ~/work/app"* && "$s" == *"USER: codex first prompt"* && "$s" == *"ASSISTANT: codex second answer"* ]] || fail "codex excerpt wrong: $s"
[[ "$s" == *"[Bash: cargo test -p todo-server]"* && "$s" != *"codex third prompt"* && "$s" != *"environment_context"* ]] || fail "codex rendering wrong: $s"
[[ "$(offset_of codex "$X1")" == "$X1_TWO" ]] || fail "codex offset not at the last task_complete"
last_body POST /api/memories/bulk | python3 -c 'import json,sys; b=json.load(sys.stdin); assert b["tool"]=="codex" and b["session_id"]==sys.argv[1], b' "$X1" \
  || fail "codex bulk body wrong"
pass "codex_session_extracts_by_task_complete"

cp "$(cfile $M1)" "${SANDBOX}/m1.copy"
python3 "$TRANSCRIPT" claude "${SANDBOX}/m1.copy" "$M_APP" "$M1" --turn "fourth prompt after a rewrite" "fourth answer"
inode_before=$(ls -i "$(cfile $M1)" | awk '{print $1}')
mv "${SANDBOX}/m1.copy" "$(cfile $M1)"
[[ "$(ls -i "$(cfile $M1)" | awk '{print $1}')" != "$inode_before" ]] || fail "test setup: inode did not change"
base=$(calls)
mem run claude "$M1" >/dev/null || fail "run after the file was replaced failed"
s="$(stdin_of $((base + 1)))"
[[ "$s" == *"fourth prompt after a rewrite"* && "$s" != *"third prompt"* && "$s" != *"first prompt"* ]] || fail "resume after inode change wrong: $s"
pass "inode_change_resumes_after_last_entry_id"

M12=d0d0d0d0-0000-4000-8000-00000000000c
python3 "$TRANSCRIPT" claude "$(cfile $M12)" "$M_APP" "$M12" --turn "autodetect prompt" "answer"
printf "TODO_HUB_URL='%s'\nTODO_API_TOKEN='hub-token-secret-1'\nAI_TODO_MEMORY_DIGEST='off'\n" "$M_HUB_URL" >"$M_CONF"
hub_edit "s['computers'].append({'id': 'comp-2', 'name': 'other', 'hostname': 'other-mac', 'username': '$M_USER'})"
AI_TODO_HOSTNAME=test-mac mem run claude "$M12" >/dev/null 2>"${SANDBOX}/autodetect.err" || fail "autodetect run failed: $(cat "${SANDBOX}/autodetect.err")"
[[ "$(last_body POST /api/memories/bulk | python3 -c 'import json,sys; print(json.load(sys.stdin)["computer_id"])')" == comp-1 ]] || fail "autodetect picked the wrong computer"
grep -q "TODO_COMPUTER_ID" "${SANDBOX}/autodetect.err" || fail "autodetect did not hint at TODO_COMPUTER_ID"
hub_edit "s['computers'][1]['hostname'] = 'test-mac'"
if AI_TODO_HOSTNAME=test-mac mem run claude "$M12" >/dev/null 2>&1; then fail "two matching computers were accepted"; else [[ $? -eq 65 ]] || fail "ambiguous computer should exit 65"; fi
hub_edit "s['computers'].pop()"
write_conf
pass "computer_id_autodetect: one computer matching \$USER + host name is used (with a hint); two -> exit 65"

# --- ai-todo-memory: memory upgrade extraction ----------------------------------------------

U_REPLY="${SANDBOX}/used-reply.json"
python3 - "$M_REPLY" "$U_REPLY" <<'PY'
import json, sys
r = json.load(open(sys.argv[1]))
r["structured_output"]["used"] = ["mem-known", "bogus", "mem-known"]
json.dump(r, open(sys.argv[2], "w"))
PY
# mem-known reaches ALREADY KNOWN only through fetch_known's "newest of the last 30 days" query
# (it is not shown, pinned or an open thread), so it must be recent relative to the real clock.
U_RECENT="$(date -u -v-1d +%Y-%m-%dT09:00:00Z 2>/dev/null || date -u -d '1 day ago' +%Y-%m-%dT09:00:00Z)"
hub_edit "s['memories'] += [
  dict(id='mem-known', project_id='proj-app', todo_id=None, computer_id='comp-1', tool='claude', session_id='x', kind='gotcha',
       text='Run the hub tests with cargo test from todo-app.', files=[], confidence=0.9, source='extracted', pinned=False,
       archived=False, pending=False, created_at='$U_RECENT', updated_at='$U_RECENT'),
  dict(id='mem-shown', project_id='proj-app', todo_id=None, computer_id='comp-1', tool='claude', session_id='y', kind='decision',
       text='Old decision shown in this session index only.', files=[], confidence=0.9, source='extracted', pinned=False,
       archived=False, pending=False, created_at='2020-01-01T09:00:00Z', updated_at='2020-01-01T09:00:00Z')]"

U1=d0d0d0d0-0000-4000-8000-0000000000c1
python3 "$TRANSCRIPT" claude "$(cfile $U1)" "$M_APP" "$U1" --turn "prompt that relies on the hub tests" "answer"
mkdir -p "${M_STATE}/sessions" && printf 'mem-shown\n' >"${M_STATE}/sessions/claude-${U1}.shown"
base=$(calls)
FAKE_CLAUDE_REPLY="$U_REPLY" mem run claude "$U1" >/dev/null || fail "run with used ids failed"
n=$((base + 1))
python3 - "${M_CLAUDE_LOG}/$n.argv" <<'PY' || fail "extraction schema wrong: $(cat "${M_CLAUDE_LOG}/$n.argv")"
import json, sys
argv = json.load(open(sys.argv[1]))
schema = json.loads(argv[argv.index("--json-schema") + 1])
kinds = schema["properties"]["memories"]["items"]["properties"]["kind"]["enum"]
assert kinds == ["decision", "gotcha", "open_thread"], kinds
assert schema["properties"]["used"]["type"] == "array", schema
prompt = argv[argv.index("--system-prompt") + 1]
assert "files_changed" not in prompt and "used" in prompt, prompt
PY
pass "extract_schema_has_three_kinds: decision, gotcha, open_thread, plus a used list"
stdin_of "$n" | grep -q "\[mem-shown\] decision: Old decision shown" || fail "shown ids missing from ALREADY KNOWN: $(stdin_of "$n")"
pass "extract_known_includes_shown: memories from this session's index are in ALREADY KNOWN"
last_body POST /api/memories/uses | python3 -c '
import json, re, sys
b = json.load(sys.stdin)
assert b["computer_id"] == "comp-1" and re.fullmatch(r"\d{4}-\d\d-\d\d", b["day"]), b
assert b["project_ids"] == ["proj-app"], b
assert b["uses"] == [{"id": "mem-known", "signal": "relied"}], b
' || fail "uses post wrong: $(last_body POST /api/memories/uses)"
pass "extract_posts_relied_uses: one uses post with the known ids only, the day and the project"
hub_edit "s['memories'] += [dict(id='crowd-%d' % n, project_id='proj-app', todo_id=None, computer_id='comp-1', tool='claude',
  session_id='z', kind='gotcha', text='Crowding memory number %d with enough words to take real room in the list.' % n, files=[],
  confidence=0.9, source='extracted', pinned=False, archived=False, pending=False, created_at='2026-10-16T09:00:00Z',
  updated_at='2026-10-16T09:00:00Z') for n in range(120)] + [dict(id='imp-big', project_id='proj-app', todo_id=None,
  computer_id='comp-1', tool=None, session_id=None, kind='gotcha', text='Imported file ' + 'y' * 7000, files=[], confidence=1.0,
  source='claude-memory', pinned=False, archived=False, pending=False, created_at='2026-10-16T09:00:00Z', updated_at='2026-10-16T09:00:00Z')]"
U1B=d0d0d0d0-0000-4000-8000-0000000000c9
python3 "$TRANSCRIPT" claude "$(cfile $U1B)" "$M_APP" "$U1B" --turn "prompt in a crowded project" "answer"
printf 'mem-shown\n' >"${M_STATE}/sessions/claude-${U1B}.shown"
base=$(calls)
mem run claude "$U1B" >/dev/null || fail "run in a crowded project failed"
stdin_of $((base + 1)) | grep -q "\[mem-shown\]" || fail "a shown memory fell out of a crowded ALREADY KNOWN"
! stdin_of $((base + 1)) | grep -q "imp-big" || fail "an imported Claude memory file went into ALREADY KNOWN"
hub_edit "s['memories'] = [m for m in s['memories'] if not (m['id'].startswith('crowd-') or m['id'] == 'imp-big')]"
pass "extract_known_shown_first_without_imports: shown memories come first; imported files stay out of the list"

hub_edit "s['projects'].append(dict(id='proj-work', name='work', computer=dict(id='comp-1', name='test-mac'), folder='~/work', repo_url=None, digest_enabled=True))"
rm -f "${M_STATE}/projects.json"
U2=d0d0d0d0-0000-4000-8000-0000000000c2
python3 "$TRANSCRIPT" claude "$(cfile $U2)" "$M_APP" "$U2" --turn "prompt inside a nested project" "answer"
mem run claude "$U2" >/dev/null || fail "run in a nested project failed"
last_body POST /api/memories/uses | python3 -c '
import json, sys
b = json.load(sys.stdin)
assert b["project_ids"] == ["proj-app", "proj-work"], b
assert b["uses"] == [], b
' || fail "ancestor project missing: $(last_body POST /api/memories/uses)"
hub_edit "s['projects'] = [p for p in s['projects'] if p['id'] != 'proj-work']"
rm -f "${M_STATE}/projects.json"
pass "extract_project_ids_include_ancestor: a conversation counts as an active day for the enclosing project too"

U3=d0d0d0d0-0000-4000-8000-0000000000c3
python3 "$TRANSCRIPT" claude "$(cfile $U3)" "$M_APP" "$U3" --turn "prompt with digests on" "answer"
write_conf "AI_TODO_MEMORY_DIGEST='on'"
rm -f "${M_APP}/AGENTS.md" "${M_APP}/CLAUDE.local.md"
mem run claude "$U3" >/dev/null || fail "run with digests on failed"
[[ ! -e "${M_APP}/AGENTS.md" ]] || ! grep -q "BEGIN ai-todo-memory" "${M_APP}/AGENTS.md" || fail "run wrote a digest"
write_conf
pass "extract_writes_no_digest: extraction no longer writes AGENTS.md digests"

# --- ai-todo-memory: index and search ----------------------------------------------------------

I_CACHE="${M_STATE}/cache.json"
I_LONG_PINNED="Long pinned title line"
python3 - "$I_CACHE" "$I_LONG_PINNED" <<'PY'
import json, sys, time
now = time.time()
iso = lambda t: time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(t))
def m(i, kind, text, project="proj-app", **kw):
    row = dict(id=i, project_id=project, todo_id=None, computer_id="comp-1", kind=kind, text=text, source="extracted",
               pinned=False, archived=False, pending=False, use_count=0, last_used_at=None,
               created_at="2020-01-01T00:00:00Z", updated_at="2020-01-01T00:00:00Z")
    row.update(kw)
    return row
ms = [
    m("p1", "decision", "Pinned: signing uses team 233QTK6KCL.", pinned=True),
    m("plong", "gotcha", sys.argv[2] + "\n" + "x" * 7000, source="claude-memory", pinned=True),
    m("g1", "gotcha", "Fresh gotcha from yesterday.", created_at=iso(now - 86400)),
    m("u_old", "gotcha", "Used long ago fact.", use_count=5, last_used_at="2026-10-01 10:00:00"),
    m("u_new", "decision", "Used recently fact.", use_count=1, last_used_at="2026-10-30 10:00:00"),
    m("ot", "open_thread", "Open thread never shown.", use_count=9, last_used_at="2026-10-31 10:00:00"),
    m("imp", "gotcha", "Imported note never in index.", source="claude-memory", use_count=9, last_used_at="2026-10-31 10:00:00"),
    m("glob", "gotcha", "Mac-wide global fact.", project=None, source="manual", use_count=2, last_used_at="2026-10-29 10:00:00"),
    m("oglob", "gotcha", "Other computer global.", project=None, source="manual", computer_id="comp-2", use_count=9, last_used_at="2026-10-31 10:00:00"),
    m("oproj", "gotcha", "Other project fact.", project="proj-other", use_count=9, last_used_at="2026-10-31 10:00:00"),
] + [m("f%d" % n, "gotcha", "Filler fact number %d that takes up room in the index budget for sure." % n,
       use_count=1, last_used_at="2026-01-01 10:00:00") for n in range(40)]
json.dump({"fetched_at": now, "computer_id": "comp-1",
           "projects": [{"id": "proj-app", "folder": "~/work/app"}, {"id": "proj-other", "folder": "~/work/other"}],
           "memories": ms}, open(sys.argv[1], "w"))
PY
log_lines=$(wc -l <"$M_HUB_LOG")
mem index --cwd "$M_APP" >"${SANDBOX}/index.out" || fail "index failed"
python3 - "${SANDBOX}/index.out" "$I_LONG_PINNED" <<'PY' || fail "index wrong: $(cat "${SANDBOX}/index.out")"
import sys
raw = open(sys.argv[1], "rb").read()
assert len(raw) <= 2048, len(raw)
lines = raw.decode().rstrip("\n").split("\n")
assert lines[-2:] == ["More: ~/.ai-remote/bin/ai-todo-memory search <words>",
                      'Save a fact: ~/.ai-remote/bin/ai-todo-memory add "<text>" (the user approves it)'], lines[-2:]
PY
pass "index_budget_and_hints: at most 2048 bytes, ending with the search and add hints"
python3 - "${SANDBOX}/index.out" "$I_LONG_PINNED" <<'PY' || fail "index order wrong: $(cat "${SANDBOX}/index.out")"
import sys
lines = open(sys.argv[1]).read().split("\n")
pos = lambda t: next(i for i, l in enumerate(lines) if t in l)
assert pos("Pinned: signing") < pos("Fresh gotcha") < pos("Used recently") < pos("Used long ago") < pos("Filler fact number"), lines
assert pos(sys.argv[2]) < pos("Fresh gotcha"), lines
assert lines[pos(sys.argv[2])] == "- " + sys.argv[2], lines[pos(sys.argv[2])]
PY
pass "index_order_pinned_grace_used: pinned, then new facts, then by most recent use"
pass "index_long_pinned_shows_first_line: a pinned memory longer than the budget shows its first line"
for t in "Open thread never shown" "Imported note never in index" "Other computer global" "Other project fact"; do
  ! grep -q "$t" "${SANDBOX}/index.out" || fail "index includes '$t'"
done
grep -q "Mac-wide global fact" "${SANDBOX}/index.out" || fail "index lacks this computer's global fact"
pass "index_skips_open_threads_and_unpinned_imports (and other computers and projects)"
mem index --cwd "${HOME}/work/elsewhere" >"${SANDBOX}/index-out.out" || fail "index outside a project failed"
[[ "$(grep -c '^- ' "${SANDBOX}/index-out.out")" -eq 1 ]] && grep -q "Mac-wide global fact" "${SANDBOX}/index-out.out" \
  || fail "outside a project the index should hold only globals: $(cat "${SANDBOX}/index-out.out")"
pass "index_outside_project_globals_only"
mem index --cwd "$M_APP" --json | python3 -c '
import json, sys
j = json.load(sys.stdin)
assert j["ids"][:2] == ["p1", "plong"] and "g1" in j["ids"] and "ot" not in j["ids"], j["ids"]
assert j["text"].rstrip("\n").endswith("(the user approves it)"), j["text"][-60:]
' || fail "index --json wrong"
pass "index_json_lists_ids"
[[ $(wc -l <"$M_HUB_LOG") -eq $log_lines ]] || fail "index called the hub"
pass "index_never_calls_hub"
python3 - "$I_CACHE" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
c["memories"].append(dict(id="orphan", project_id=None, todo_id=None, computer_id="comp-1", tool="claude", session_id="s9",
                          kind="gotcha", text="Orphan from a deleted project.", source="extracted", pinned=False, archived=False,
                          pending=False, use_count=9, last_used_at="2026-10-31 10:00:00", created_at="2020-01-01T00:00:00Z"))
json.dump(c, open(sys.argv[1], "w"))
PY
mem index --cwd "${HOME}/work/elsewhere" | grep -q "Orphan from a deleted project" && fail "an orphaned extracted memory became global"
pass "index_orphans_are_not_global: a memory that lost its project doesn't reach every index"
python3 - "$I_CACHE" <<'PY'
import json, sys
c = json.load(open(sys.argv[1])); c["projects"][0]["digest_enabled"] = False; json.dump(c, open(sys.argv[1], "w"))
PY
mem index --cwd "$M_APP" >"${SANDBOX}/index-off.out" || fail "index with feeding off failed"
[[ "$(grep -c '^- ' "${SANDBOX}/index-off.out")" -eq 1 ]] && grep -q "Mac-wide global fact" "${SANDBOX}/index-off.out" \
  || fail "a project with feeding switched off still fed the index: $(cat "${SANDBOX}/index-off.out")"
python3 - "$I_CACHE" <<'PY'
import json, sys
c = json.load(open(sys.argv[1])); c["projects"][0]["digest_enabled"] = True; json.dump(c, open(sys.argv[1], "w"))
PY
pass "index_respects_project_feed_switch: a project with 'Feed memories into new conversations' off adds nothing"

hub_edit "s['memories'] += [dict(id='mem-kc', project_id='proj-app', todo_id=None, computer_id='comp-1', tool=None, session_id=None,
  kind='gotcha', text='Unlock the login keychain before signing over SSH.', files=[], confidence=None, source='extracted',
  pinned=False, archived=False, pending=False, use_count=0, created_at='2026-10-20T09:00:00Z', updated_at='2026-10-20T09:00:00Z'),
  dict(id='mem-kc-other', project_id='proj-zzz', todo_id=None, computer_id='comp-1', tool=None, session_id=None,
  kind='gotcha', text='Keychain in a project of another folder.', files=[], confidence=None, source='extracted',
  pinned=False, archived=False, pending=False, use_count=0, created_at='2026-10-20T09:00:00Z', updated_at='2026-10-20T09:00:00Z')]"
mem search keychain --cwd "$M_APP" >"${SANDBOX}/search.out" || fail "search failed"
grep -q "^\[gotcha\] Unlock the login keychain before signing over SSH. — 2026-10-20$" "${SANDBOX}/search.out" || fail "search output wrong: $(cat "${SANDBOX}/search.out")"
! grep -q "another folder" "${SANDBOX}/search.out" || fail "search left the folder's projects"
last_body POST /api/memories/uses | python3 -c '
import json, sys
b = json.load(sys.stdin)
assert b["uses"] == [{"id": "mem-kc", "signal": "search"}] and b["project_ids"] == [], b
' || fail "search did not report its hits: $(last_body POST /api/memories/uses)"
pass "search_uses_hub_and_posts_search_uses"
hub_edit "s['memories'].append(dict(id='mem-kc-fabrikam', project_id=None, todo_id=None, computer_id='comp-2', tool=None, session_id=None,
  kind='gotcha', text='Keychain fact from the work Mac.', files=[], confidence=None, source='manual', pinned=False, archived=False,
  pending=False, use_count=0, created_at='2026-10-20T09:00:00Z', updated_at='2026-10-20T09:00:00Z'))"
mem search keychain --project all --cwd "$M_APP" >"${SANDBOX}/search-all.out" || fail "search --project all failed"
! grep -q "work Mac" "${SANDBOX}/search-all.out" || fail "search --project all showed another computer's global fact"
grep -q "another folder" "${SANDBOX}/search-all.out" || fail "search --project all missed another project's fact"
hub_edit "s['memories'] = [m for m in s['memories'] if m['id'] != 'mem-kc-fabrikam']"
pass "search_all_keeps_other_computers_globals_out"
write_conf
sed -i.bak "s#^TODO_HUB_URL=.*#TODO_HUB_URL='http://127.0.0.1:9'#" "$M_CONF"
mem search signing --cwd "$M_APP" >"${SANDBOX}/search-cache.out" || fail "search with the hub down failed"
grep -q "Pinned: signing uses team" "${SANDBOX}/search-cache.out" || fail "cache fallback found nothing: $(cat "${SANDBOX}/search-cache.out")"
pass "search_falls_back_to_cache"
grep -q "search hits=" "${M_STATE}/memory.log" && ! grep -q "signing" "${M_STATE}/memory.log" || fail "the log has no search line or holds the query"
write_conf
pass "search_log_has_no_query"

if mem add "Agents can approve nothing" --kind nonsense >/dev/null 2>&1; then fail "a bad kind was accepted"; else [[ $? -eq 64 ]] || fail "a bad kind should exit 64"; fi
if mem add "" >/dev/null 2>&1; then fail "empty text was accepted"; else [[ $? -eq 64 ]] || fail "empty text should exit 64"; fi
MY_SERVICE_TOKEN=LocalTok3n_Value9 mem add "Deploys use the token LocalTok3n_Value9 from the env" --cwd "$M_APP" >"${SANDBOX}/add.out" || fail "add failed"
grep -qx "Saved for approval in the app." "${SANDBOX}/add.out" || fail "add printed: $(cat "${SANDBOX}/add.out")"
last_body POST /api/memories | python3 -c '
import json, sys
b = json.load(sys.stdin)
assert (b["source"], b["pending"], b["kind"], b.get("project_id")) == ("agent", True, "gotcha", "proj-app"), b
assert "LocalTok3n_Value9" not in json.dumps(b), b
' || fail "add body wrong: $(last_body POST /api/memories)"
pass "add_posts_pending_agent"

# --- ai-todo-memory garden / retire / edit (the memory gardener) --------------------------
python3 - "$M_HUB_STATE" <<'PY'
import json, sys
p = sys.argv[1]
s = json.load(open(p))
s["_saved_memories"] = s.get("memories", [])
def m(i, text, project="proj-app", **kw):
    row = dict(id=i, project_id=project, todo_id=None, computer_id="comp-1", kind="gotcha", text=text, source="extracted",
               pinned=False, archived=False, pending=False, use_count=1, last_used_at="2026-10-30 10:00:00",
               created_at="2026-10-30 10:00:00", updated_at="2026-10-30 10:00:00")
    row.update(kw)
    return row
s["memories"] = [
    m("d1", "Pushing to main runs the Pi deploy workflow with clippy warnings as errors."),
    m("d2", "Pushing to main runs the Pi deploy workflow, clippy with warnings as errors."),
    m("d3", "Pushing to main runs the Pi deploy workflow; clippy treats warnings as errors.", pinned=True),
    m("d4", "Pushing to main runs the Pi deploy workflow with clippy warnings as errors!", source="manual"),
    m("other", "The iPhone build needs team 233QTK6KCL on the command line."),
    m("stale", "Sundial laptop used to need a VPN for the hub.", use_count=0, last_used_at=None, created_at="2026-07-01 10:00:00"),
    m("young", "Brand new fact nobody used yet.", use_count=0, last_used_at=None,
      created_at=__import__("time").strftime("%Y-%m-%d %H:%M:%S", __import__("time").gmtime())),
    m("gone", "Archived already, pushing to main runs the Pi deploy workflow with clippy.", archived=True),
    m("imp", "Pushing to main runs the Pi deploy workflow with clippy warnings as errors.", source="claude-memory"),
    # A chain: c1 ~ c2 and c2 ~ c3, but c1 and c3 share little. Not one group.
    m("c1", "alpha bravo charlie delta echo foxtrot golf hotel"),
    m("c2", "alpha bravo charlie delta echo foxtrot golf india juliet"),
    m("c3", "charlie delta echo foxtrot golf india juliet kilo lima"),
] + [m("bulk%04d" % n, "fact%d note%d item%d part%d" % (n, n, n, n), project="proj-big")
     for n in range(1100)] + [m("old-big", "A very old unused fact in the big project.", project="proj-big", use_count=0,
                               last_used_at=None, created_at="2026-06-01 10:00:00")]
s.setdefault("projects", []).append({"id": "proj-big", "name": "big", "computer": {"id": "comp-1", "name": "test-mac"},
                                     "folder": "~/work/big", "repo_url": None, "digest_enabled": True})
json.dump(s, open(p, "w"))
PY
mem garden --json >"${SANDBOX}/garden.json" || fail "garden failed"
python3 - "${SANDBOX}/garden.json" <<'PY' || fail "garden output: $(cat "${SANDBOX}/garden.json")"
import json, sys
g = json.load(open(sys.argv[1]))
groups = sorted(sorted(x["id"] for x in grp["memories"]) for grp in g["duplicates"])
assert ["d1", "d2"] in groups, groups
assert not any("imp" in grp for grp in groups), "imported memories are left alone: %s" % groups
assert not any({"c1", "c3"} <= set(grp) for grp in groups), "a chain is not one group: %s" % groups
assert sorted(x["id"] for x in g["stale"]) == ["old-big", "stale"], "paged past 1000: %s" % [x["id"] for x in g["stale"]]
assert g["duplicates"][0]["project"] == "app", g["duplicates"][0]
PY
mem garden | grep -q "d1" || fail "garden text output: $(mem garden)"
pass "garden_lists_duplicates_and_stale (never pinned, manual or archived)"

: >"$M_HUB_LOG"
mem retire d2 --reason duplicate >/dev/null || fail "retire failed"
python3 - "$M_HUB_LOG" <<'PY' || fail "retire request: $(cat "$M_HUB_LOG")"
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1])]
patches = [r for r in rows if r["method"] == "PATCH"]
assert len(patches) == 1 and patches[0]["path"] == "/api/memories/d2", patches
assert patches[0]["body"] == {"archived": True, "archived_reason": "duplicate", "by_gardener": True}, patches[0]
PY
for refused in "d3" "d4"; do
  status=0; mem retire "$refused" --reason duplicate >/dev/null 2>&1 || status=$?
  [[ $status -eq 65 ]] || fail "retire $refused (pinned or manual) exit $status"
done
status=0; mem retire d1 --reason unused >/dev/null 2>&1 || status=$?
[[ $status -eq 64 ]] || fail "retire with a bad reason exit $status"
status=0; mem retire $(seq -f "bulk%04g" 0 25) --reason retired >/dev/null 2>&1 || status=$?
[[ $status -eq 64 ]] || fail "retiring 26 at once exit $status (at most 25 per call)"
status=0; mem retire imp --reason duplicate >/dev/null 2>&1 || status=$?
[[ $status -eq 65 ]] || fail "retire of an imported memory exit $status"
pass "retire_archives_with_reason (refuses pinned and manual)"

: >"$M_HUB_LOG"
MY_SERVICE_TOKEN=LocalTok3n_Value9 mem edit d1 "Pushing to main deploys to the Pi; clippy -D warnings must pass (token LocalTok3n_Value9)." >/dev/null || fail "edit failed"
python3 - "$M_HUB_LOG" <<'PY' || fail "edit request: $(cat "$M_HUB_LOG")"
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1]) if json.loads(l)["method"] == "PATCH"]
assert rows[0]["path"] == "/api/memories/d1" and rows[0]["body"]["text"].startswith("Pushing to main deploys"), rows
assert rows[0]["body"].get("by_gardener") is True, rows
assert "LocalTok3n_Value9" not in rows[0]["body"]["text"], rows
PY
status=0; mem edit d4 "x" >/dev/null 2>&1 || status=$?
[[ $status -eq 65 ]] || fail "edit of a manual memory exit $status"
hub_edit "s['patch_status'] = 409"
status=0; mem edit d1 "Merged text" >/dev/null 2>"${SANDBOX}/edit409.err" || status=$?
hub_edit "s.pop('patch_status', None)"
[[ $status -eq 1 ]] && grep -q "HTTP 409" "${SANDBOX}/edit409.err" && ! grep -q "could not reach" "${SANDBOX}/edit409.err" \
  || fail "a hub refusal reads as unreachable: $status $(cat "${SANDBOX}/edit409.err")"
hub_edit "s['memories'] = s.pop('_saved_memories', []); s['projects'] = [p for p in s['projects'] if p['id'] != 'proj-big']"
pass "edit_rewrites_text_redacted (refuses manual)"
pass "add_redacts_secret"
mem add "Contoso login needs the AI Session key" --global --kind decision --cwd "$M_APP" >/dev/null || fail "add --global failed"
last_body POST /api/memories | python3 -c '
import json, sys
b = json.load(sys.stdin)
assert (b.get("project_id"), b["computer_id"], b["kind"]) == (None, "comp-1", "decision"), b
' || fail "add --global body wrong: $(last_body POST /api/memories)"
pass "add_global_sets_computer"
hub_edit "s['memories'] = [m for m in s['memories'] if m.get('source') != 'agent']"

# --- ai-todo-memory: session-start hook ---------------------------------------------------------

S1=e0e0e0e0-0000-4000-8000-0000000000a1
write_conf "AI_TODO_MEMORY_DIGEST='on'"
printf '{"session_id":"%s","cwd":"%s","hook_event_name":"SessionStart"}' "$S1" "$M_APP" | mem session-start >"${SANDBOX}/ss.out" \
  || fail "session-start failed"
python3 - "${SANDBOX}/ss.out" <<'PY' || fail "session-start output wrong: $(cat "${SANDBOX}/ss.out")"
import json, sys
out = json.load(open(sys.argv[1]))
h = out["hookSpecificOutput"]
assert h["hookEventName"] == "SessionStart", h
assert "Pinned: signing uses team" in h["additionalContext"], h
assert h["additionalContext"].rstrip().endswith("(the user approves it)"), h
PY
pass "session_start_prints_additional_context"
grep -qx "p1" "${M_STATE}/sessions/claude-${S1}.shown" && ! grep -q "ot" "${M_STATE}/sessions/claude-${S1}.shown" \
  || fail "shown ids wrong: $(cat "${M_STATE}/sessions/claude-${S1}.shown" 2>&1)"
printf '{"session_id":"%s","cwd":"%s"}' "$S1" "$M_APP" | mem session-start --codex >/dev/null || fail "session-start --codex failed"
[[ -s "${M_STATE}/sessions/codex-${S1}.shown" ]] || fail "codex shown ids not written"
pass "session_start_writes_shown_ids"
sed -i.bak "s#^TODO_HUB_URL=.*#TODO_HUB_URL='http://10.255.255.1:9'#" "$M_CONF"
python3 - "$I_CACHE" <<'PY'
import json, sys
c = json.load(open(sys.argv[1])); c["fetched_at"] = 0; json.dump(c, open(sys.argv[1], "w"))
PY
python3 - "$MEMORY" "$M_CONF" "$S1" "$M_APP" <<'PY' || fail "session-start with the hub down was slow or empty"
import json, os, subprocess, sys, time
env = dict(os.environ, AI_TODO_HUB_CONF=sys.argv[2])
# Two checks. Waiting on the hub would take seconds (the shortest hub timeout is 3 s), so
# every run must be far below that. The 300 ms budget is checked on the fastest of three runs:
# a single run measured 0.33 s when the Mac was busy, while an idle run takes about 0.12 s.
took = []
for _ in range(3):
    start = time.time()
    p = subprocess.run([sys.argv[1], "session-start"], input=json.dumps({"session_id": sys.argv[3], "cwd": sys.argv[4]}),
                       capture_output=True, text=True, env=env, timeout=10)
    took.append(time.time() - start)
    assert p.returncode == 0, p
    assert "Pinned: signing" in p.stdout, p.stdout
assert max(took) < 2, took
assert min(took) < 0.3, took
PY
write_conf "AI_TODO_MEMORY_DIGEST='on'"
pass "session_start_hub_down_uses_cache: exit 0, the cached index, under 300 ms (a stale cache refreshes in the background)"
out="$(printf '{"session_id":"%s","cwd":"%s"}' "$S1" "$M_APP" | AI_TODO_MEMORY_RUN=1 mem session-start)"
[[ -z "$out" ]] || fail "session-start printed inside ai-todo-memory's own claude run: $out"
out="$(printf 'not json' | mem session-start)" || fail "session-start failed on bad input"
[[ -z "$out" ]] || fail "session-start printed on bad input: $out"
write_conf
out="$(printf '{"session_id":"%s","cwd":"%s"}' "$S1" "$M_APP" | mem session-start)"
[[ -z "$out" ]] || fail "session-start printed with AI_TODO_MEMORY_DIGEST off: $out"
pass "session_start_noop_under_memory_run (and silent on bad input or with delivery switched off)"

# --- ai-todo-memory: import Claude memory files -----------------------------------------------

enc() { python3 -c 'import re, sys; print(re.sub(r"[^A-Za-z0-9]", "-", sys.argv[1]))' "$1"; }
IM_APP="${HOME}/.claude/projects/$(enc "$M_APP")/memory"
IM_ELSE="${HOME}/.claude/projects/$(enc "${HOME}/work/elsewhere")/memory"
IM_GONE="${HOME}/.claude/projects/$(enc "${HOME}/work/deleted-folder")/memory"
mkdir -p "$IM_APP" "$IM_ELSE" "$IM_GONE"
printf -- '---\nname: deploy\ndescription: Deploying over SSH needs the keychain unlocked\nmetadata:\n  type: project\n---\n\nRun security unlock-keychain first.\n' >"${IM_APP}/deploy.md"
printf -- '---\nname: worktrees\ndescription: Use worktrees for builds\nmetadata:\n  type: feedback\n---\n\nThe shared checkout is used by other sessions.\n' >"${IM_APP}/worktrees.md"
printf -- '- [Deploy](deploy.md) — index line\n' >"${IM_APP}/MEMORY.md"
printf 'bad \xff\xfe utf8\n' >"${IM_APP}/broken.md"
printf -- '---\nname: tone\ndescription: Prefers plain words\nmetadata:\n  type: user\n---\n\nToken LocalTok3n_Value9 must never leak.\n' >"${IM_ELSE}/tone.md"
printf -- '---\ndescription: From a folder that is gone\n---\nx\n' >"${IM_GONE}/gone.md"
MY_SERVICE_TOKEN=LocalTok3n_Value9 mem import >"${SANDBOX}/import.out" || fail "import failed: $(cat "${SANDBOX}/import.out")"
last_body POST /api/memories/import | python3 -c '
import json, sys
b = json.load(sys.stdin)
items = {i["source_key"].rsplit("/", 1)[1]: i for i in b["items"]}
assert set(items) == {"deploy.md", "worktrees.md", "tone.md"}, sorted(items)
assert (items["deploy.md"]["kind"], items["deploy.md"]["project_id"]) == ("gotcha", "proj-app"), items["deploy.md"]
assert items["deploy.md"]["text"].startswith("Deploying over SSH needs the keychain unlocked\n"), items["deploy.md"]
assert "unlock-keychain" in items["deploy.md"]["text"]
assert (items["worktrees.md"]["kind"], items["worktrees.md"]["project_id"]) == ("decision", "proj-app"), items["worktrees.md"]
assert (items["tone.md"]["kind"], items["tone.md"]["project_id"]) == ("decision", None), items["tone.md"]
assert "LocalTok3n_Value9" not in json.dumps(b), b
assert b["computer_id"] == "comp-1" and b.get("remove_keys", []) == [], b
' || fail "import body wrong: $(last_body POST /api/memories/import)"
pass "import_maps_project_and_kind"
pass "import_global_when_no_project"
pass "import_redacts_secret"
pass "import_skips_memory_md_and_bad_utf8 (and folders that no longer exist)"
mem import >/dev/null || fail "second import failed"
python3 - "$M_HUB_STATE" <<'PY' || fail "re-import duplicated rows"
import json, sys
rows = [m for m in json.load(open(sys.argv[1]))["memories"] if m.get("source") == "claude-memory"]
assert len(rows) == 3, [m["source_key"] for m in rows]
PY
pass "import_upserts_unchanged_key"
rm "${IM_APP}/worktrees.md"
mem import >/dev/null || fail "import after a delete failed"
last_body POST /api/memories/import | python3 -c '
import json, sys
b = json.load(sys.stdin)
assert [k.rsplit("/", 1)[1] for k in b["remove_keys"]] == ["worktrees.md"], b
' || fail "deleted file not removed: $(last_body POST /api/memories/import)"
pass "import_archives_deleted_file"
before=$(requests POST /api/memories/import)
mem nightly >/dev/null 2>&1 || true
[[ $(requests POST /api/memories/import) -gt $before ]] || fail "nightly did not import"
pass "nightly_imports_claude_memory_files"
hub_edit "s['memories'] = [m for m in s['memories'] if m.get('source') != 'claude-memory']"
rm -rf "${HOME}/.claude/projects/$(enc "${HOME}/work/elsewhere")" "${HOME}/.claude/projects/$(enc "${HOME}/work/deleted-folder")" "$IM_APP"

# --- ai-todo-memory: status reports usefulness ---------------------------------------------------

mem refresh >/dev/null 2>&1 || true
mem status --json | python3 -c '
import json, sys
s = json.load(sys.stdin)
for key in ("posted_per_day", "cache_age_s", "cache_memories", "index_bytes", "searches_7d", "last_import",
            "hooks", "most_used", "never_used", "archived_unused_7d"):
    assert key in s, (key, sorted(s))
assert isinstance(s["posted_per_day"], dict) and s["posted_per_day"], s["posted_per_day"]
assert isinstance(s["cache_memories"], int) and s["cache_memories"] > 0, s
assert set(s["hooks"]) == {"claude", "codex"}, s["hooks"]
assert isinstance(s["searches_7d"], int) and s["searches_7d"] >= 1, s["searches_7d"]
assert isinstance(s["most_used"], list) and isinstance(s["never_used"], int), s
assert s["last_import"] is not None, s
' || fail "status --json lacks usefulness: $(mem status --json)"
mem status | grep -q "^searches (7d): " || fail "status text lacks the usefulness lines: $(mem status)"
pass "status_json_has_usefulness_keys"

# --- ai-todo-memory: digest -----------------------------------------------------------------

unset XDG_CONFIG_HOME GIT_CONFIG_GLOBAL
D_NOW=1792152000 # 2026-10-16T12:00:00Z
D_BEGIN="<!-- BEGIN ai-todo-memory: managed by todo-hub, rewritten automatically; edit memories in the app -->"
D_END="<!-- END ai-todo-memory -->"
D_MULTI="${HOME}/work/multi"
D_TRACKED="${HOME}/work/tracked"
D_OWN="${HOME}/work/own"
dmem() { AI_TODO_NOW=$D_NOW mem "$@"; }
mtime() { stat -f %m "$1" 2>/dev/null || stat -c %Y "$1"; }
excluded() { grep -cx "$2" "$1/.git/info/exclude" 2>/dev/null || true; }
git_q -C "$M_APP" init
git_q -C "$M_APP" commit --allow-empty -m init
git_q -C "$M_APP" worktree add "${M_APP}/.claude/worktrees/w"
for r in repo-a repo-b; do
  mkdir -p "${D_MULTI}/$r"
  git_q -C "${D_MULTI}/$r" init
  git_q -C "${D_MULTI}/$r" commit --allow-empty -m init
done
mkdir -p "$D_TRACKED" "$D_OWN"
git_q -C "$D_TRACKED" init
printf '# Tracked agents\nKeep this file in git.\n' >"${D_TRACKED}/AGENTS.md"
git_q -C "$D_TRACKED" add AGENTS.md
git_q -C "$D_TRACKED" commit -m agents
git_q -C "$D_OWN" init
git_q -C "$D_OWN" commit --allow-empty -m init
printf 'my own notes\n' >"${D_OWN}/CLAUDE.local.md"
printf '%s\nold digest\n' '<!-- Managed by ai-todo-memory (todo-hub). Rewritten automatically — edit, pin or archive memories in the todo app. -->' >"${M_APP}/CLAUDE.local.md"
D_USER_AGENTS="$(printf '# Agents\nUser text above.\n\n%s\nstale digest\n%s\n\nUser text below.\n' "$D_BEGIN" "$D_END")"
printf '%s\n' "$D_USER_AGENTS" >"${M_APP}/AGENTS.md"
for spec in "x2:${M_APP}/.claude/worktrees/w" "x3:${D_MULTI}/repo-a" "x4:${D_TRACKED}"; do
  xid="019f0000-0000-7000-8000-0000000000${spec%%:*}"
  python3 "$TRANSCRIPT" codex "${HOME}/.codex/sessions/2026/10/16/rollout-2026-10-16T09-00-00-${xid}.jsonl" "${spec#*:}" "$xid" --turn "p" "a"
done

hub_edit "
import datetime
comp = {'id': 'comp-1', 'name': 'test-mac'}
proj = lambda i, folder, **kw: dict(dict(id=i, name=i[5:], computer=comp, folder=folder, repo_url=None, digest_enabled=True), **kw)
s['projects'] = [proj('proj-app', '~/work/app'), proj('proj-multi', '~/work/multi'), proj('proj-tracked', '~/work/tracked'),
                 proj('proj-own', '~/work/own'), proj('proj-away', '~/work/app2', computer={'id': 'comp-2', 'name': 'other'})]
day = lambda n: (datetime.date(2026, 10, 15) - datetime.timedelta(days=n)).isoformat()
def m(i, kind, text, d, project='proj-app', **kw):
    return dict(dict(id=i, project_id=project, todo_id=None, computer_id='comp-1', tool='claude', session_id='s-' + i,
                     kind=kind, text=text, files=[], confidence=0.9, source='extracted', pinned=False, archived=False,
                     created_at=d + 'T09:00:00Z', updated_at=d + 'T09:00:00Z'), **kw)
ms = [m('ot-pin', 'open_thread', 'Decide whether Codex digests should go into tracked AGENTS.md files.', '2026-08-01', pinned=True),
      m('ot-01', 'open_thread', 'Weekly rollup ignores sessions without day rows.', day(0), files=['crates/todo-server/src/stats.rs']),
      m('ot-old', 'open_thread', 'An open thread from July that nobody pinned.', '2026-07-01'),
      m('dec-pin', 'decision', 'Use SQLite in WAL mode for todo-server.', '2026-09-01', pinned=True),
      m('dec-01', 'decision', 'Todos in Sp stay without a project until a conversation links them.', day(0)),
      m('got-01', 'gotcha', 'Миграцията прави резервно копие преди v3 — не я прескачай.', day(0)),
      m('done-pin', 'done', 'Shipped the v2 conversation linking.', '2026-09-16', pinned=True),
      m('done-old', 'done', 'Finished something three weeks ago.', day(20)),
      m('arch-1', 'decision', 'An archived decision that must not show.', day(0), archived=True),
      m('other-1', 'decision', 'A memory of another project.', day(0), project='proj-other')]
ms += [m('ot-%02d' % i, 'open_thread', 'Open thread %02d is still waiting for a decision.' % i, day(i)) for i in range(2, 10)]
ms += [m('dec-%02d' % i, 'decision', 'Decision %02d keeps the scripts stdlib-only.' % i, day(i)) for i in range(2, 10)]
ms += [m('got-%02d' % i, 'gotcha', 'Gotcha %02d: launchd jobs need an absolute path.' % i, day(i)) for i in range(2, 13)]
ms += [m('done-%02d' % i, 'done', 'Done item %02d landed on main.' % i, day(i - 1)) for i in range(1, 7)]
ms += [m('fc-%02d' % i, 'files_changed', 'Change %02d touched the installer.' % i, day(i - 1), files=['scripts/todo/install.sh', 'scripts/todo/f%d.sh' % i]) for i in range(1, 7)]
ms += [m('long-%02d' % i, 'gotcha', ('Long gotcha %02d ' % i) + 'lorem ipsum dolor sit amet ' * 13, day(i % 10), project='proj-multi') for i in range(30)]
ms += [m('trk-1', 'decision', 'The tracked project keeps its AGENTS.md in git.', day(0), project='proj-tracked'),
       m('own-1', 'decision', 'The own project has its own CLAUDE.local.md.', day(0), project='proj-own')]
s['memories'] = ms"
write_conf "AI_TODO_MEMORY_DIGEST='on'"

dmem digest >/dev/null || fail "digest failed"
[[ ! -e "${M_APP}/CLAUDE.local.md" ]] || fail "a marker-owned CLAUDE.local.md was kept"
pass "digest_removes_our_claude_local_md: the marker file is deleted and no new one is written"

[[ "$(cat "${M_APP}/AGENTS.md")" == "$D_USER_AGENTS" ]] || fail "the user's untracked, not ignored AGENTS.md was changed"
dmem status --json | python3 -c '
import json, sys
assert {"path": sys.argv[1], "reason": "untracked", "project_id": "proj-app"} in json.load(sys.stdin)["skipped"]
' "${M_APP}/AGENTS.md" || fail "status does not report the skipped untracked AGENTS.md"
pass "an untracked AGENTS.md that git does not ignore is skipped and reported like a tracked one"

printf 'AGENTS.md\n' >"${M_APP}/.gitignore"
dmem digest >/dev/null || fail "digest with an ignored AGENTS.md failed"
python3 - "${M_APP}/AGENTS.md" "${FIXTURES}/digest-expected.md" "$D_BEGIN" "$D_END" <<'PY' || fail "AGENTS.md block not replaced in place: $(cat "${M_APP}/AGENTS.md")"
import sys
text, digest, begin, end = open(sys.argv[1]).read(), open(sys.argv[2]).read(), sys.argv[3], sys.argv[4]
assert text == "# Agents\nUser text above.\n\n" + begin + "\n" + digest + end + "\n\nUser text below.\n", text
PY
[[ ! -e "${M_APP}/.claude/worktrees/w/AGENTS.md" ]] || fail "a block was written into a linked worktree"
[[ -f "${D_OWN}/AGENTS.md" && "$(head -n 1 "${D_OWN}/AGENTS.md")" == "$D_BEGIN" ]] || fail "a project with only a Claude session did not get an AGENTS.md block"
[[ "$(cat "${D_OWN}/CLAUDE.local.md")" == "my own notes" ]] || fail "the user's own CLAUDE.local.md was changed"
[[ ! -e "${D_OWN}/.claude/rules/todo-hub-memories.md" ]] || fail "a Claude rules digest was written"
[[ ! -e "${D_MULTI}/repo-a/AGENTS.md" && ! -e "${D_MULTI}/repo-b/AGENTS.md" ]] || fail "AGENTS.md written outside the project folder"
[[ -f "${D_MULTI}/AGENTS.md" && "$(head -n 1 "${D_MULTI}/AGENTS.md")" == "$D_BEGIN" && "$(tail -n 1 "${D_MULTI}/AGENTS.md")" == "$D_END" ]] || fail "project AGENTS.md is not just our block"
[[ $(wc -c <"${D_MULTI}/AGENTS.md") -le 6144 && $(wc -c <"${D_MULTI}/AGENTS.md") -gt 5000 ]] || fail "AGENTS.md block not capped near 6 KB: $(wc -c <"${D_MULTI}/AGENTS.md")"
[[ ! -e "${D_MULTI}/CLAUDE.local.md" && ! -e "${M_APP}/CLAUDE.local.md" ]] || fail "CLAUDE.local.md was created"
[[ "$(git -C "$D_TRACKED" status --porcelain)" == "" && "$(cat "${D_TRACKED}/AGENTS.md")" == $'# Tracked agents\nKeep this file in git.' ]] || fail "tracked AGENTS.md was touched"
dmem status --json | python3 -c '
import json, sys
st = json.load(sys.stdin)
assert {"path": sys.argv[1], "reason": "tracked", "project_id": "proj-tracked"} in st["skipped"], st["skipped"]
' "${D_TRACKED}/AGENTS.md" || fail "status does not report the tracked AGENTS.md"
dmem status | grep -q "skipped: .*tracked/AGENTS.md (tracked)" || fail "status text does not report the tracked AGENTS.md"
dmem status | grep -q "^nightly secrets: *TODO_API_TOKEN only" || fail "status does not explain the nightly run's secret coverage"
pass "agents_md_for_every_project: the block is replaced with outside bytes intact; every digest-enabled project gets AGENTS.md (git-excluded when created, <= 6 KB), including one with only a Claude session; a tracked AGENTS.md is skipped and reported"

D_LATE="${HOME}/work/late"
X5=019f0000-0000-7000-8000-0000000000e5
mkdir -p "$D_LATE"
python3 "$TRANSCRIPT" codex "${HOME}/.codex/sessions/2026/10/16/rollout-2026-10-16T09-00-00-${X5}.jsonl" "$D_LATE" "$X5" --turn "p" "a"
hub_edit "s['projects'].append(dict(s['projects'][0], id='proj-late', name='late', folder='~/work/late'))
s['memories'].append(dict(s['memories'][0], id='late-1', project_id='proj-late', kind='decision', pinned=False,
                          created_at='2026-10-15T09:00:00Z', text='The late project became a git repository later.'))"
dmem digest >/dev/null || fail "digest in a plain folder failed"
[[ -f "${D_LATE}/AGENTS.md" && "$(head -n 1 "${D_LATE}/AGENTS.md")" == "$D_BEGIN" && ! -e "${D_LATE}/CLAUDE.local.md" ]] || fail "AGENTS.md not written into the plain folder"
git_q -C "$D_LATE" init
dmem digest >/dev/null || fail "digest after git init failed"
[[ "$(excluded "$D_LATE" /AGENTS.md)" == 1 ]] || fail "AGENTS.md we created was not git-excluded after a later git init"
[[ -z "$(git -C "$D_LATE" status --porcelain)" ]] || fail "our files show up in git status: $(git -C "$D_LATE" status --porcelain)"
pass "files we created are git-excluded on every write, so a folder that becomes a repo later never shows them"

[[ "$(cat "${D_OWN}/CLAUDE.local.md")" == "my own notes" ]] || fail "the user's own CLAUDE.local.md was changed"
[[ ! -e "${D_OWN}/.claude/rules/todo-hub-memories.md" ]] || fail "a rules digest was written for a file the user owns"
pass "digest_leaves_the_users_claude_local_md: a file we did not write stays, and the notes go to AGENTS.md"

D_FILES=("${M_APP}/AGENTS.md" "${D_MULTI}/AGENTS.md" "${D_OWN}/AGENTS.md" "${D_LATE}/AGENTS.md")
before=""; for f in "${D_FILES[@]}"; do before="$before $(mtime "$f")"; done
sleep 1
dmem digest >/dev/null || fail "second digest failed"
after=""; for f in "${D_FILES[@]}"; do after="$after $(mtime "$f")"; done
[[ "$before" == "$after" ]] || fail "an unchanged digest touched files: $before vs $after"
[[ "$(excluded "$M_APP" /AGENTS.md)" == 0 && "$(excluded "${D_OWN}" /AGENTS.md)" == 1 ]] || fail "exclude lines duplicated"
pass "digest_is_idempotent: a second run leaves every mtime and exclude line alone"

cp "${M_APP}/AGENTS.md" "${SANDBOX}/agents.good"
printf '%s\nextra\n' "$D_BEGIN" >>"${M_APP}/AGENTS.md"
cp "${M_APP}/AGENTS.md" "${SANDBOX}/agents.bad"
if dmem digest >/dev/null 2>&1; then fail "digest succeeded with duplicated markers"; fi
cmp -s "${M_APP}/AGENTS.md" "${SANDBOX}/agents.bad" || fail "AGENTS.md with duplicated markers was changed"
grep -q "unbalanced or duplicated markers" "${M_STATE}/memory.log" || fail "marker problem not logged"
cp "${SANDBOX}/agents.good" "${M_APP}/AGENTS.md"
pass "unbalanced markers: AGENTS.md left untouched, error logged"

rm -f "${D_OWN}/AGENTS.md"
dmem digest --dry-run >"${SANDBOX}/digest-dry.out" || fail "digest --dry-run failed"
[[ ! -e "${D_OWN}/AGENTS.md" && ! -e "${M_APP}/CLAUDE.local.md" ]] && grep -q "would write ${D_OWN}/AGENTS.md" "${SANDBOX}/digest-dry.out" || fail "digest --dry-run wrote or did not report"
pass "digest --dry-run prints what it would write and writes nothing"

D_SHARE="${HOME}/work/share"
mkdir -p "$D_SHARE"
hub_edit "s['projects'].append(dict(s['projects'][0], id='proj-share-a', name='share-a', folder='~/work/share'))
s['projects'].append(dict(s['projects'][0], id='proj-share-b', name='share-b', folder='~/work/share'))
s['memories'].append(dict(s['memories'][0], id='share-a', project_id='proj-share-a', kind='decision', pinned=True,
                          text='Alpha share note.', created_at='2026-10-15T09:00:00Z'))
s['memories'].append(dict(s['memories'][0], id='share-b', project_id='proj-share-b', kind='decision', pinned=True,
                          text='Beta share note.', created_at='2026-10-15T09:00:00Z'))"
dmem digest >/dev/null || fail "shared-folder digest failed"
[[ -f "${D_SHARE}/AGENTS.md" ]] || fail "shared folder has no AGENTS.md"
grep -q "Alpha share note" "${D_SHARE}/AGENTS.md" || fail "first project's note missing from the shared AGENTS.md"
grep -q "Beta share note" "${D_SHARE}/AGENTS.md" || fail "second project's note missing from the shared AGENTS.md"
[[ $(grep -c "BEGIN ai-todo-memory" "${D_SHARE}/AGENTS.md") -eq 1 ]] || fail "shared folder was written as more than one block"
pass "one AGENTS.md for two projects at the same folder"

dmem digest --project proj-share-a >/dev/null || fail "refreshing one project of a shared folder failed"
grep -q "Alpha share note" "${D_SHARE}/AGENTS.md" || fail "refreshing one project dropped its own note"
grep -q "Beta share note" "${D_SHARE}/AGENTS.md" || fail "refreshing one project dropped the other project's note"
[[ $(grep -c "BEGIN ai-todo-memory" "${D_SHARE}/AGENTS.md") -eq 1 ]] || fail "refreshing one project split the shared block"
pass "refreshing one project keeps both projects' notes in the shared AGENTS.md"

hub_edit "s['projects'][0]['folder'] = '~/work/app/'"
dmem digest >/dev/null || fail "digest with a trailing slash failed"
python3 - "${M_APP}/AGENTS.md" "${FIXTURES}/digest-expected.md" "$D_BEGIN" "$D_END" <<'PY' || fail "folder ~/work/app/ not written correctly"
import sys
text, digest, begin, end = open(sys.argv[1]).read(), open(sys.argv[2]).read(), sys.argv[3], sys.argv[4]
assert text == "# Agents\nUser text above.\n\n" + begin + "\n" + digest + end + "\n\nUser text below.\n", text
PY
hub_edit "s['projects'][0]['folder'] = '~//work/app'"
dmem digest >/dev/null || fail "digest with // failed"
[[ ! -e "${HOME}/work/app/AGENTS.md.tmp" && $(ls -a "$M_APP" | grep -c 'CLAUDE') -eq 0 ]] || fail "// spelling wrote a second file"
hub_edit "s['projects'][0]['folder'] = '~/work/app'"
pass "digest_target_accepts_trailing_slash: ~/work/app/ and ~//work/app land in the same file"

cp "${M_APP}/AGENTS.md" "${SANDBOX}/agents.before-down"
before="$(mtime "${M_APP}/AGENTS.md")"
printf "TODO_HUB_URL='http://127.0.0.1:9'\nTODO_COMPUTER_ID='comp-1'\nAI_TODO_MEMORY_DIGEST='on'\n" >"$M_CONF"
if dmem digest >/dev/null 2>&1; then fail "digest succeeded with the hub down"; fi
write_conf "AI_TODO_MEMORY_DIGEST='on'"
cmp -s "${SANDBOX}/agents.before-down" "${M_APP}/AGENTS.md" \
  && [[ "$before" == "$(mtime "${M_APP}/AGENTS.md")" ]] || fail "hub down changed the digest"
[[ -f "${M_STATE}/projects.json" ]] || fail "projects.json lost when the hub was down"
pass "hub_down_keeps_digest: unreachable hub -> files untouched, projects.json kept, non-zero exit"

hub_edit "s['projects'][0]['digest_enabled'] = False; s['projects'][1]['digest_enabled'] = False"
dmem digest >/dev/null || fail "digest with projects switched off failed"
[[ ! -e "${M_APP}/CLAUDE.local.md" && ! -e "${D_MULTI}/AGENTS.md" ]] || fail "switched-off digests not removed"
[[ "$(cat "${M_APP}/AGENTS.md")" == $'# Agents\nUser text above.\n\n\nUser text below.' ]] || fail "user AGENTS.md wrong after removing the block: $(cat "${M_APP}/AGENTS.md")"
[[ "$(cat "${D_OWN}/CLAUDE.local.md")" == "my own notes" ]] || fail "the user's CLAUDE.local.md changed"
[[ "$(cat "${D_TRACKED}/AGENTS.md")" == $'# Tracked agents\nKeep this file in git.' ]] || fail "tracked AGENTS.md touched"
pass "digest_disabled_removes_only_ours: a created AGENTS.md goes, the user's AGENTS.md keeps its text, their CLAUDE.local.md stays"

hub_edit "s['projects'][0]['digest_enabled'] = True; s['projects'][1]['digest_enabled'] = True"
dmem digest >/dev/null || fail "digest after re-enabling failed"
[[ "$(head -n 1 "${D_MULTI}/AGENTS.md")" == "$D_BEGIN" ]] || fail "re-enabled digests not written"
mem digest --remove-all >/dev/null || fail "digest --remove-all failed"
[[ ! -e "${D_MULTI}/AGENTS.md" && ! -e "${D_LATE}/AGENTS.md" && ! -e "${M_APP}/CLAUDE.local.md" ]] \
  || fail "--remove-all left digests"
[[ "$(cat "${D_OWN}/CLAUDE.local.md")" == "my own notes" && "$(cat "${M_APP}/AGENTS.md")" == $'# Agents\nUser text above.\n\n\nUser text below.' ]] \
  || fail "--remove-all touched user files"
pass "digest --remove-all removes every digest we wrote and nothing else"

# --- ai-todo-memory: trigger and nightly ---------------------------------------------------

T1=d0d0d0d0-0000-4000-8000-0000000000e1
python3 "$TRANSCRIPT" claude "$(cfile $T1)" "$M_APP" "$T1" --turn "debounce prompt one" "answer"
T_NOW=$(date +%s)
base=$(calls)
AI_TODO_NOW=$T_NOW mem trigger claude "$T1" --transcript "$(cfile $T1)" || fail "first trigger failed"
python3 "$TRANSCRIPT" claude "$(cfile $T1)" "$M_APP" "$T1" --turn "debounce prompt two" "answer"
AI_TODO_NOW=$((T_NOW + 600)) mem trigger claude "$T1" || fail "second trigger failed"
[[ $(calls) -eq $((base + 1)) ]] || fail "a trigger inside the debounce window called claude"
AI_TODO_NOW=$((T_NOW + 31 * 60)) mem trigger claude "$T1" || fail "third trigger failed"
[[ $(calls) -eq $((base + 2)) ]] || fail "a trigger after the debounce window did not call claude"
stdin_of $((base + 2)) | grep -q "debounce prompt two" || fail "the later trigger did not send the new turn"
pass "trigger_debounce: one claude call per conversation per 30 min; the next trigger after the window picks up the rest"

T2=d0d0d0d0-0000-4000-8000-0000000000e2
python3 "$TRANSCRIPT" claude "$(cfile $T2)" "$M_APP" "$T2" --turn "locked prompt" "answer"
python3 -c 'import fcntl, os, sys, time; fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT); fcntl.flock(fd, fcntl.LOCK_EX); open(sys.argv[2], "w").close(); time.sleep(60)' \
  "${M_STATE}/lock" "${SANDBOX}/locked" &
LOCKER=$!
EXTRA_PIDS="$EXTRA_PIDS $LOCKER"
for _ in $(seq 1 50); do [[ -e "${SANDBOX}/locked" ]] && break; sleep 0.1; done
base=$(calls)
start=$(date +%s)
mem trigger claude "$T2" || fail "trigger with the lock held should exit 0"
# The lock is held for 60 s: finishing well before that means the trigger did not wait for it.
[[ $(( $(date +%s) - start )) -le 20 && $(calls) -eq $base ]] || fail "trigger waited for the lock or ran claude ($(( $(date +%s) - start ))s, calls $(calls) vs $base)"
[[ ! -e "${M_STATE}/sessions/claude-${T2}.json" ]] || fail "a locked-out trigger recorded a run"
kill "$LOCKER" 2>/dev/null; wait "$LOCKER" 2>/dev/null || true
pass "trigger_skips_when_locked: exits 0 at once while another run holds the lock"

B1=d0d0d0d0-0000-4000-8000-0000000000b1
python3 "$TRANSCRIPT" claude "$(cfile $B1)" "$M_APP" "$B1" --turn "ancient prompt" "answer"
touch -t "$(date -v-10d +%Y%m%d%H%M 2>/dev/null || date -d '10 days ago' +%Y%m%d%H%M)" "$(cfile $B1)"
base=$(calls)
mem trigger claude "$B1" || fail "trigger on an old conversation failed"
[[ $(calls) -eq $base && "$(offset_of claude "$B1")" == "$(size_of "$(cfile $B1)")" ]] || fail "an old conversation was extracted or not marked read"
pass "first_run_backfill_window: a transcript last changed 10 days ago is marked read (offset = EOF) without a claude call"

AI_TODO_MEMORY_MAX_CHUNKS_NIGHT=1000 mem nightly >/dev/null 2>&1 || fail "catch-up nightly failed"
ago() { date -v-"$1"H +%Y%m%d%H%M 2>/dev/null || date -d "$1 hours ago" +%Y%m%d%H%M; }
N1=d0d0d0d0-0000-4000-8000-0000000000f1
N2=d0d0d0d0-0000-4000-8000-0000000000f2
N3=d0d0d0d0-0000-4000-8000-0000000000f3
for n in 1 2 3; do
  id_var="N$n"
  python3 "$TRANSCRIPT" claude "$(cfile "${!id_var}")" "$M_APP" "${!id_var}" --turn "nightly prompt $n" "answer"
done
touch -t "$(ago 20)" "$(cfile $N1)"
touch -t "$(ago 10)" "$(cfile $N2)"
log_lines=$(wc -l <"$M_HUB_LOG")
base=$(calls)
rm -f "${M_APP}/CLAUDE.local.md"
AI_TODO_MEMORY_MAX_CHUNKS_NIGHT=2 mem nightly >/dev/null || fail "nightly failed"
[[ $(calls) -eq $((base + 2)) ]] || fail "nightly made $(( $(calls) - base )) claude calls, cap is 2"
stdin_of $((base + 1)) | grep -q "nightly prompt 1" && stdin_of $((base + 2)) | grep -q "nightly prompt 2" || fail "nightly did not go oldest first"
[[ "$(offset_of claude "$N3")" == none ]] || fail "the conversation over the cap was marked read"
python3 - "$M_HUB_LOG" "$log_lines" "$N1" "$N2" "$N3" <<'PY' || fail "nightly stats push wrong"
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1]).readlines()[int(sys.argv[2]):]]
posts = [(r["path"], r["body"]) for r in rows if r["method"] == "POST"]
assert posts[0][0] == "/api/sessions/stats", posts[0][0]
pushed = {s["session_id"] for s in posts[0][1]["sessions"]}
assert set(sys.argv[3:6]) <= pushed, pushed
assert [p for p, _ in posts].count("/api/sessions/stats") == 1, [p for p, _ in posts]
assert "/api/memories/bulk" in [p for p, _ in posts[1:]]
PY
[[ -f "${M_STATE}/nightly.json" ]] || fail "nightly.json not written"
pass "nightly_pushes_stats_then_extracts_oldest_first_within_cap"
! grep -q "Transcripts are parsed with the stdlib only" "${M_APP}/AGENTS.md" 2>/dev/null || fail "nightly wrote a digest"
pass "nightly_writes_no_digest"

N4=d0d0d0d0-0000-4000-8000-0000000000f4
N5=d0d0d0d0-0000-4000-8000-0000000000f5
mem nightly >/dev/null 2>&1 || fail "nightly before the retry test failed"
python3 "$TRANSCRIPT" claude "$(cfile $N4)" "$M_APP" "$N4" --turn "nightly prompt 4" "answer"
touch -t "$(ago 5)" "$(cfile $N4)"
base=$(calls)
AI_TODO_MEMORY_RETRY_SECONDS=1 FAKE_CLAUDE_EXIT=1 FAKE_CLAUDE_EXIT_AT=$((base + 1)) mem nightly >/dev/null 2>&1 || fail "nightly failed although the second try worked"
[[ $(calls) -eq $((base + 2)) && "$(offset_of claude "$N4")" == "$(size_of "$(cfile $N4)")" ]] || fail "nightly did not try the failed call once more"
grep "$N4" "${M_STATE}/memory.log" | grep -q " retry step=extract" || fail "the retry is not logged"
for id in "$N4" "$N5"; do python3 "$TRANSCRIPT" claude "$(cfile $id)" "$M_APP" "$id" --turn "nightly prompt 5" "answer"; done
base=$(calls)
if AI_TODO_MEMORY_RETRY_SECONDS=1 FAKE_CLAUDE_EXIT=1 mem nightly >/dev/null 2>&1; then fail "nightly succeeded although every claude call failed"; fi
[[ $(calls) -eq $((base + 3)) ]] || fail "two failing conversations made $(( $(calls) - base )) calls, expected 3 (one retry a night)"
mem nightly >/dev/null 2>&1 || fail "nightly after the failures failed"
pass "nightly_retries_once: a failed claude call is tried again, one time a night"

H1=d0d0d0d0-0000-4000-8000-0000000000a1
python3 "$TRANSCRIPT" claude "$(cfile $H1)" "$M_APP" "$H1" --turn "hub down prompt" "answer"
python3 "$TRANSCRIPT" claude "$(cfile $N3)" "$M_APP" "$N3" --turn "nightly prompt 3b" "answer"
printf "TODO_HUB_URL='http://127.0.0.1:9'\nTODO_COMPUTER_ID='comp-1'\nAI_TODO_MEMORY_DIGEST='on'\n" >"$M_CONF"
cp "${M_APP}/AGENTS.md" "${SANDBOX}/agents.nightly"
offsets_before="$(offset_of claude "$H1") $(offset_of claude "$N3") $(offset_of claude "$M1")"
base=$(calls)
if mem nightly >/dev/null 2>&1; then fail "nightly succeeded with the hub down"; fi
if mem run claude "$H1" >/dev/null 2>&1; then fail "run succeeded with the hub down"; fi
mem trigger claude "$H1" >/dev/null 2>&1 || true
[[ "$offsets_before" == "$(offset_of claude "$H1") $(offset_of claude "$N3") $(offset_of claude "$M1")" ]] || fail "offsets changed with the hub down"
[[ $(calls) -eq $base ]] || fail "claude was called although the already-known list could not be fetched"
cmp -s "${SANDBOX}/agents.nightly" "${M_APP}/AGENTS.md" || fail "the digest changed with the hub down"
write_conf "AI_TODO_MEMORY_DIGEST='on'"
pass "hub_down_keeps_offsets: nightly, run and trigger with the hub unreachable advance nothing and keep the digest"

# --- ai-todo-runner ------------------------------------------------------------------------
# Reuses the memory sections' fake hub and HOME.

RUNNER="${SCRIPT_DIR}/ai-todo-runner"
# The runner starts ai-todo-updates in the background; this fake records each start.
R_UPDATES_LOG="${SANDBOX}/runner-updates.log"
export AI_TODO_UPDATES_BIN="${SANDBOX}/bin/fake-updates"
cat >"$AI_TODO_UPDATES_BIN" <<FAKE
#!/bin/sh
echo "\$*" >>"$R_UPDATES_LOG"
FAKE
chmod +x "$AI_TODO_UPDATES_BIN"
# And `ai-todo-status report` (the doctor report): never the real one, which asks this
# computer's own CLIs.
R_HEALTH_LOG="${SANDBOX}/runner-health.log"
R_STATUS="${SANDBOX}/bin/fake-status"
cat >"$R_STATUS" <<FAKE
#!/bin/sh
if [ "\$1" = codex-path ]; then [ -n "\${FAKE_CODEX_PATH:-}" ] && { echo "\$FAKE_CODEX_PATH"; exit 0; }; exit 90; fi
echo "\$*" >>"$R_HEALTH_LOG"
FAKE
chmod +x "$R_STATUS"
R_STATE="${HOME}/.ai-remote/runner-state"
R_TREES="${HOME}/.ai-remote/worktrees"
R_OPEN_LOG="${SANDBOX}/runner-open.log"
R_OPEN="${SANDBOX}/bin/fake-runner-open"
cat >"$R_OPEN" <<FAKE
#!/bin/sh
# Records argv (one per line, then ---) and the prompt file's text; exits \${FAKE_OPEN_EXIT:-0}.
for a in "\$@"; do printf '%s\n' "\$a"; done >>"$R_OPEN_LOG"
echo --- >>"$R_OPEN_LOG"
while [ "\$#" -gt 0 ]; do
  if [ "\$1" = --prompt-file ]; then cat "\$2" >"${SANDBOX}/runner-prompt.txt"; rm -f "\$2"; fi
  shift
done
[ -n "\${FAKE_OPEN_SLEEP:-}" ] && sleep "\$FAKE_OPEN_SLEEP"
if [ "\${FAKE_OPEN_EXIT:-0}" = 0 ]; then
  echo "\${FAKE_OPEN_OUTPUT:-created\${FAKE_OPEN_ID:+ \$FAKE_OPEN_ID}}"
fi
exit "\${FAKE_OPEN_EXIT:-0}"
FAKE
R_LIMITS="${SANDBOX}/bin/fake-limits"
cat >"$R_LIMITS" <<'FAKE'
#!/bin/sh
[ -n "${FAKE_LIMITS_SLEEP:-}" ] && sleep "$FAKE_LIMITS_SLEEP"
[ "${FAKE_LIMITS_EXIT:-0}" = 0 ] || exit "$FAKE_LIMITS_EXIT"
[ -n "${FAKE_LIMITS_JSON:-}" ] && { printf '%s\n' "$FAKE_LIMITS_JSON"; exit 0; }
if [ "${2:-}" = codex ]; then
  [ -n "${FAKE_CODEX_EXIT:-}" ] && exit "$FAKE_CODEX_EXIT"
  printf '{"tool":"codex","windows":[{"kind":"5h","used_percent":%s},{"kind":"weekly","used_percent":%s}]}\n' "${FAKE_5H:-10}" "${FAKE_CODEX_WEEK:-${FAKE_WEEK:-10}}"
  exit 0
fi
[ -n "${FAKE_CLAUDE_EXIT:-}" ] && exit "$FAKE_CLAUDE_EXIT"
printf '{"tool":"claude","windows":[{"kind":"5h","used_percent":%s},{"kind":"weekly","used_percent":%s}]}\n' "${FAKE_5H:-10}" "${FAKE_WEEK:-10}"
FAKE
chmod +x "$R_OPEN" "$R_LIMITS"
runner() {
  AI_TODO_HUB_CONF="$M_CONF" AI_TODO_OPEN_BIN="$R_OPEN" AI_TODO_LIMITS_BIN="$R_LIMITS" AI_TODO_LIMITS_TIMEOUT=2 \
    AI_TODO_STATUS_BIN="$R_STATUS" "$RUNNER" "$@"
}
R_REPO="${HOME}/work/app"
if [[ ! -d "${R_REPO}/.git" ]]; then
  git -C "$R_REPO" init -q -b main && git -C "$R_REPO" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
fi
R_PLAIN="${HOME}/work/plain"
mkdir -p "$R_PLAIN"
hub_edit "s['projects'].append(dict(id='proj-plain', name='plain', computer=dict(id='comp-1', name='test-mac'), folder='~/work/plain', repo_url=None, digest_enabled=True))"
due_run() { # <run id> <project id> <limit json> [wait_runs_24h] [tool] [folder]
  python3 - "$M_HUB_STATE" "$@" <<'PY'
import json, sys
p, rid, project, limit = sys.argv[1:5]
waits = int(sys.argv[5]) if len(sys.argv) > 5 else 0
tool = sys.argv[6] if len(sys.argv) > 6 else "claude"
folder = sys.argv[7] if len(sys.argv) > 7 else None
s = json.load(open(p))
s.setdefault("due_runs", []).append({"wait_runs_24h": waits,
  "run": {"id": rid, "job_id": "job-" + rid, "due_at": "2026-11-02 07:00:00", "state": "due"},
  "job": {"id": "job-" + rid, "name": "Nightly Research!", "enabled": True, "trigger": {"kind": "manual"},
          "max_runs_per_day": 4, "action": {"kind": "conversation", "project_id": project, "computer_id": None,
          "tool": tool, "folder": folder, "prompt": "x", "priority": "background", "limit": json.loads(limit)}}})
json.dump(s, open(p, "w"))
PY
}
runs_reset() { hub_edit "s['due_runs'] = []; s['claimed'] = []; s.pop('scheduler_settings', None); s.pop('start_response', None)"; : >"$R_OPEN_LOG"; R_MARK=$(wc -l <"$M_HUB_LOG"); }
posts_to() { # <verb>: bodies of POST /api/runs/*/<verb> since the last runs_reset, one JSON per line
  tail -n +"$((R_MARK + 1))" "$M_HUB_LOG" | python3 -c '
import json, sys
for l in sys.stdin:
    r = json.loads(l)
    if r["method"] == "POST" and r["path"].startswith("/api/runs/") and r["path"].endswith("/" + sys.argv[1]):
        print(json.dumps({"id": r["path"].split("/")[3], "body": r["body"]}))' "$1"
}
WAIT_DEFAULT='{"mode":"wait","five_hour":null,"weekly":null}'

runs_reset
due_run r-git00001 proj-app '{"mode":"always"}'
runner tick || fail "runner tick failed"
BR=$(git -C "$R_REPO" branch --list 'scheduled/*' | tr -d ' *+')
[[ "$BR" == "scheduled/nightly-research-$(date +%Y%m%d)-r-git000" ]] || fail "worktree branch wrong: '$BR'"
[[ -d "${R_TREES}/proj-app/r-git00001" ]] || fail "worktree not created"
[[ "$(git -C "${R_TREES}/proj-app/r-git00001" rev-parse --abbrev-ref HEAD)" == "$BR" ]] || fail "worktree not on its branch"
[[ "$(git -C "$R_REPO" rev-parse --abbrev-ref HEAD)" == main ]] || fail "the live checkout's branch changed"
args="$(sed -n '1,/^---$/p' "$R_OPEN_LOG")"
[[ "$args" == "--detached"$'\n'"--auto-approve"$'\n'"--prompt-file"$'\n'*$'\n'"ai/claude/todo-sched1"$'\n'"~/.ai-remote/worktrees/proj-app/r-git00001"$'\n'"5e55a0de-0000-4000-8000-000000000001"$'\n'"claude"$'\n'"---" ]] \
  || fail "ai-todo-open argv wrong: $args"
[[ "$(cat "${SANDBOX}/runner-prompt.txt")" == "PREAMBLE for ~/.ai-remote/worktrees/proj-app/r-git00001"$'\n\n'"Do the thing." ]] || fail "prompt wrong: $(cat "${SANDBOX}/runner-prompt.txt")"
posts_to start | grep -q '"cwd": "~/.ai-remote/worktrees/proj-app/r-git00001", "is_git": true' || fail "start body wrong: $(posts_to start)"
posts_to finish | grep -q '"state": "done"' || fail "finish not posted: $(posts_to finish)"
posts_to start | python3 -c '
import json, sys
rows = [json.loads(l) for l in sys.stdin]
assert rows and rows[0]["body"]["branch"].startswith("scheduled/nightly-research-"), rows
' || fail "start did not send the branch: $(posts_to start)"
pass "runner_starts_due_run_in_worktree (and tells the hub its branch)"

runs_reset
due_run r-wait0001 proj-app '{"mode":"wait","five_hour":40,"weekly":null}'
FAKE_5H=45 runner tick || fail "tick failed"
posts_to wait | grep -q '"reason": "5h 45% > 40%"' || fail "no wait with the reason: $(posts_to wait)"
! posts_to claim | grep -q r-wait0001 || fail "a run over its threshold was claimed"
pass "runner_waits_when_over_threshold"

runs_reset
due_run r-alwy0001 proj-plain '{"mode":"always"}'
FAKE_5H=99 FAKE_WEEK=99 runner tick || fail "tick failed"
posts_to claim | grep -q r-alwy0001 || fail "an always-run job waited"
pass "runner_always_mode_ignores_limits"
posts_to start | grep '"id": "r-alwy0001"' | grep -q '"cwd": "~/work/plain", "is_git": false' || fail "non-git start wrong: $(posts_to start)"
[[ ! -e "${R_TREES}/proj-plain" ]] || fail "a worktree was made for a non-git folder"
! grep -qx -- "--auto-approve" "$R_OPEN_LOG" || fail "a non-git folder got --auto-approve: $(cat "$R_OPEN_LOG")"
pass "runner_non_git_runs_in_place (and without --auto-approve)"

runs_reset
due_run r-cap00002 proj-plain "$WAIT_DEFAULT" 2
due_run r-cap00003 proj-plain "$WAIT_DEFAULT" 3
FAKE_LIMITS_EXIT=75 runner tick || fail "tick failed"
posts_to claim | grep -q r-cap00002 || fail "with 2 runs in 24h and no reading the run should start"
posts_to wait | grep '"id": "r-cap00003"' | grep -q 'no usage reading; [0-9]* runs in 24h' || fail "with 3 runs in 24h it should wait: $(posts_to wait)"
runs_reset
due_run r-slow0001 proj-plain "$WAIT_DEFAULT" 3
start=$(date +%s)
FAKE_LIMITS_SLEEP=10 runner tick || fail "tick failed"
[[ $(( $(date +%s) - start )) -le 6 ]] || fail "a hanging ai-todo-limits blocked the tick"
posts_to wait | grep -q r-slow0001 || fail "a hanging reader should count as no reading"
pass "runner_limits_failure_uses_daily_cap"

runs_reset
due_run r-taken001 proj-plain '{"mode":"always"}'
hub_edit "s['claimed'] = ['r-taken001']"
runner tick || fail "tick failed"
[[ ! -s "$R_OPEN_LOG" ]] && ! posts_to start | grep -q r-taken001 || fail "a run claimed elsewhere was started"
pass "runner_claim_conflict_skips"

R_NOORIGIN="${HOME}/work/noorigin"
mkdir -p "$R_NOORIGIN" && git -C "$R_NOORIGIN" init -q -b trunk && git -C "$R_NOORIGIN" -c user.email=t@t -c user.name=t commit -q --allow-empty -m one
hub_edit "s['projects'].append(dict(id='proj-noorigin', name='noorigin', computer=dict(id='comp-1', name='test-mac'), folder='~/work/noorigin', repo_url=None, digest_enabled=True))"
rm -f "${HOME}/.ai-remote/runner-state/projects.json"
runs_reset
due_run r-head0001 proj-noorigin '{"mode":"always"}'
runner tick || fail "tick failed"
[[ "$(git -C "${R_TREES}/proj-noorigin/r-head0001" rev-parse HEAD)" == "$(git -C "$R_NOORIGIN" rev-parse HEAD)" ]] || fail "worktree not based on HEAD"
pass "runner_worktree_without_origin_uses_head"

runs_reset
due_run r-fail0001 proj-app '{"mode":"always"}'
FAKE_OPEN_EXIT=94 runner tick || fail "tick failed"
posts_to finish | grep '"id": "r-fail0001"' | grep -q '"state": "failed"' || fail "a failed start was not reported: $(posts_to finish)"
git -C "${R_TREES}/proj-app/r-fail0001" branch --show-current | grep -q r-fail00 || fail "a failed launch removed the conversation's worktree or branch"
pass "runner_launch_failure_reports_and_keeps_conversation_worktree"

runs_reset
due_run r-deny0001 proj-app '{"mode":"always"}'
hub_edit "s['fail'] = {'POST /api/runs/r-deny0001/start': 400}"
runner tick || fail "tick failed"
hub_edit "s.pop('fail', None)"
posts_to finish | grep '"id": "r-deny0001"' | grep -q '"state": "failed"' || fail "a rejected start was not reported"
[[ ! -e "${R_TREES}/proj-app/r-deny0001" ]] || fail "a rejected start kept its unused worktree"
[[ -z "$(git -C "$R_REPO" branch --list 'scheduled/*r-deny00')" ]] || fail "a rejected start kept its unused branch"
pass "runner_rejected_start_cleans_unused_worktree"

R_MONO="${HOME}/work/mono"
if [[ ! -d "${R_MONO}/.git" ]]; then
  mkdir -p "${R_MONO}/backend" && echo x >"${R_MONO}/backend/main.go"
  git -C "$R_MONO" init -q -b main && git -C "$R_MONO" add -A && git -C "$R_MONO" -c user.email=t@t -c user.name=t commit -q -m init
fi
hub_edit "s['projects'].append(dict(id='proj-mono', name='mono', computer=dict(id='comp-1', name='test-mac'), folder='~/work/mono', repo_url=None, digest_enabled=True))"
rm -f "${HOME}/.ai-remote/runner-state/projects.json"
runs_reset
due_run r-sub00001 proj-mono '{"mode":"always"}' 0 claude '~/work/mono/backend'
runner tick || fail "tick failed"
posts_to start | grep -q '"cwd": "~/.ai-remote/worktrees/proj-mono/r-sub00001/backend", "is_git": true' || fail "subfolder start body wrong: $(posts_to start)"
grep -qx -- "~/.ai-remote/worktrees/proj-mono/r-sub00001/backend" "$R_OPEN_LOG" || fail "ai-todo-open not opened in the subfolder: $(cat "$R_OPEN_LOG")"
python3 -c '
import json, os, sys
d = json.load(open(os.path.expanduser("~/.ai-remote/runner-state/worktrees.json")))
assert d["r-sub00001"]["path"].endswith("/proj-mono/r-sub00001"), d["r-sub00001"]
' || fail "the registry should keep the worktree root"
runs_reset
due_run r-sbf00002 proj-mono '{"mode":"always"}' 0 claude '~/work/mono/backend'
FAKE_OPEN_EXIT=94 runner tick || fail "tick failed"
posts_to finish | grep '"id": "r-sbf00002"' | grep -q '"state": "failed"' || fail "the failed subfolder start was not reported: $(posts_to finish)"
[[ -d "${R_TREES}/proj-mono/r-sbf00002/backend" ]] || fail "the failed subfolder launch removed the conversation's folder"
pass "runner_subfolder_opens_inside_worktree (registry keeps the root, failed launches keep the subfolder)"

runs_reset
due_run r-nr000001 proj-plain "$WAIT_DEFAULT" 2
due_run r-nr000002 proj-plain "$WAIT_DEFAULT" 2
hub_edit "s['due_runs'][1]['job']['id'] = 'job-other'"
FAKE_LIMITS_EXIT=75 runner tick || fail "tick failed"
posts_to claim | grep '"id": "r-nr000001"' | grep -q '"no_reading": true' || fail "a claim without a reading must say so: $(posts_to claim)"
posts_to wait | grep '"id": "r-nr000002"' | grep -q 'no usage reading; 3 runs in 24h' || fail "the second no-reading run in one tick should wait: $(posts_to wait)"
pass "runner_no_reading_cap_counts_within_tick"

runs_reset
due_run r-wk000001 proj-plain "$WAIT_DEFAULT"
FAKE_LIMITS_JSON='{"tool":"claude","windows":[{"kind":"5h","used_percent":10},{"kind":"weekly","used_percent":85},{"kind":"weekly","scope":"sonnet","used_percent":30}]}' runner tick || fail "tick failed"
posts_to wait | grep -q '"reason": "weekly 85% > 80%"' || fail "a scoped weekly window hid the account one: $(posts_to wait)"
pass "runner_weekly_takes_max_window"

runs_reset
due_run r-null0001 proj-plain '{"mode":"always"}'
hub_edit "s['start_response'] = None"
runner tick || fail "tick crashed on an empty start reply"
posts_to finish | grep '"id": "r-null0001"' | grep -q '"state": "failed"' || fail "an empty start reply left the run unfinished: $(posts_to finish)"
pass "runner_bad_start_reply_reports_failed"

runs_reset
due_run r-slowopen proj-app '{"mode":"always"}'
FAKE_OPEN_SLEEP=4 AI_TODO_OPEN_TIMEOUT=1 runner tick || fail "tick failed"
posts_to finish | grep '"id": "r-slowopen"' | grep -q '"state": "failed"' || fail "a timed-out start was not reported"
[[ -d "${R_TREES}/proj-app/r-slowopen" ]] || fail "a timed-out start removed a worktree a conversation may be using"
pass "runner_open_timeout_keeps_worktree"

# A research attempt whose ai-todo-open timed out may be running: it is not marked failed
# (that would close its conversation and offer a Retry that starts a second one).
runs_reset
due_run r-slowgrp1 proj-app '{"mode":"always"}'
hub_edit "s['due_runs'][0]['group'] = dict(id='g-slow', base_sha=None, attempts=2)"
FAKE_OPEN_SLEEP=4 AI_TODO_OPEN_TIMEOUT=1 runner tick || fail "tick failed"
posts_to finish | grep '"id": "r-slowgrp1"' | grep '"state": "done"' | grep -q "timed out" || fail "a timed-out research attempt was not left running: $(posts_to finish)"
[[ -d "${R_TREES}/proj-app/r-slowgrp1" ]] || fail "a timed-out attempt lost its worktree"
pass "runner_group_open_timeout_is_not_a_failure"

runs_reset
due_run r-outside1 proj-app '{"mode":"always"}' 0 claude '~/work/elsewhere'
runner tick || fail "tick failed"
posts_to finish | grep '"id": "r-outside1"' | grep -q 'outside the project' || fail "a folder outside the project was accepted: $(posts_to finish)"
! posts_to start | grep -q r-outside1 || fail "a folder outside the project was started"
pass "runner_refuses_folder_outside_project"

runs_reset
due_run r-old00001 proj-app '{"mode":"always"}'
due_run r-work0001 proj-app '{"mode":"always"}'
hub_edit "s['due_runs'][1]['job']['id'] = 'job-other2'"
runner tick || fail "tick failed"
git -C "${R_TREES}/proj-app/r-work0001" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "scheduled work"
python3 - "${R_STATE}/worktrees.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
for run in ("r-old00001", "r-work0001"):
    d[run]["created"] -= 4 * 86400
json.dump(d, open(p, "w"))
PY
runs_reset
runner tick || fail "cleanup tick failed"
[[ ! -e "${R_TREES}/proj-app/r-old00001" ]] && ! git -C "$R_REPO" branch --list 'scheduled/*' | grep -q r-old000 || fail "an old unused worktree was kept"
[[ -d "${R_TREES}/proj-app/r-work0001" ]] || fail "a worktree with scheduled work was removed"
pass "runner_cleans_old_unused_worktrees (keeps ones with commits or changes)"

# Local files: .worktreeinclude copies, .worktreelink symlinks, only paths git ignores.
WSP="${SCRIPT_DIR}/ai-todo-workspace"
R_LOCAL="${HOME}/work/local"
mkdir -p "${R_LOCAL}/sub" && git_q -C "$R_LOCAL" init -q && git_q -C "$R_LOCAL" commit -q --allow-empty -m init
printf '.env\n/CLAUDE.md\nlocal/\nsecret.txt\n.worktreeinclude\n.worktreelink\n' >>"${R_LOCAL}/.git/info/exclude"
printf '.env\nsub/.env\nsecret-not-listed\ndraft.txt\nnotyet.env\n' >"${R_LOCAL}/.worktreeinclude"
# Ignored only by an uncommitted .gitignore: the worktree (from the base commit) wouldn't ignore it.
echo notyet.env >"${R_LOCAL}/.gitignore"; echo "SECRET=1" >"${R_LOCAL}/notyet.env"
printf '/CLAUDE.md\nlocal/\n' >"${R_LOCAL}/.worktreelink"
echo "TOKEN=1" >"${R_LOCAL}/.env"; echo "SUB=1" >"${R_LOCAL}/sub/.env"; echo "s" >"${R_LOCAL}/secret.txt"
echo "untracked, not ignored" >"${R_LOCAL}/draft.txt"; echo "# local rules" >"${R_LOCAL}/CLAUDE.md"
mkdir -p "${R_LOCAL}/local/notes" && echo n >"${R_LOCAL}/local/notes/a.md"
printf 'sub/.env\n' >>"${R_LOCAL}/.git/info/exclude"
hub_edit "s['projects'].append(dict(id='proj-local', name='local', computer=dict(id='comp-1', name='test-mac'), folder='~/work/local', repo_url=None, digest_enabled=True))"
rm -f "${R_STATE}/projects.json"
runs_reset
due_run r-local001 proj-local '{"mode":"always"}'
runner tick || fail "tick failed"
L_WT="${R_TREES}/proj-local/r-local001"
[[ -f "${L_WT}/.env" && ! -L "${L_WT}/.env" && "$(cat "${L_WT}/.env")" == "TOKEN=1" ]] || fail ".env was not copied"
[[ -f "${L_WT}/sub/.env" && ! -L "${L_WT}/sub/.env" ]] || fail "sub/.env was not copied"
[[ -L "${L_WT}/CLAUDE.md" && "$(readlink "${L_WT}/CLAUDE.md")" == "${R_LOCAL}/CLAUDE.md" ]] || fail "CLAUDE.md was not symlinked"
# local/ is ignored as a directory, so it is a real directory of symlinks (a symlink would be untracked).
[[ -d "${L_WT}/local" && ! -L "${L_WT}/local" && -L "${L_WT}/local/notes" && -f "${L_WT}/local/notes/a.md" ]] || fail "local/ was not linked entry by entry"
[[ ! -e "${L_WT}/secret.txt" ]] || fail "an ignored file not listed was brought over"
[[ ! -e "${L_WT}/draft.txt" ]] || fail "an untracked file git doesn't ignore was copied"
[[ ! -e "${L_WT}/notyet.env" ]] || fail "a file the worktree doesn't ignore was copied (it could be committed)"
[[ -z "$(git -C "$L_WT" status --porcelain)" ]] || fail "local files made the worktree dirty: $(git -C "$L_WT" status --porcelain)"
grep -q "local_files run=r-local001 copied=2 linked=2 skipped=1" "${R_STATE}/runner.log" || fail "local files not logged"
pass "runner_brings_local_files (include copies, link symlinks, a dir/ pattern links its entries, only paths ignored in the folder and the worktree, worktree stays clean)"

echo "TOKEN=2" >"${R_LOCAL}/.env"
out=$("$WSP" sync "${L_WT}/sub") || fail "sync failed"
[[ "$out" == "updated .env" && "$(cat "${L_WT}/.env")" == "TOKEN=2" ]] || fail "an untouched copy was not refreshed: $out"
echo "TOKEN=mine" >"${L_WT}/.env"; echo "TOKEN=3" >"${R_LOCAL}/.env"
set +e; out=$("$WSP" sync "$L_WT"); status=$?; set -e
[[ $status -eq 3 && "$out" == "differs .env"* && "$(cat "${L_WT}/.env")" == "TOKEN=mine" ]] || fail "an edited copy was overwritten or not reported: $status $out"
set +e; "$WSP" sync "$R_LOCAL" 2>/dev/null; status=$?; set -e
[[ $status -eq 65 ]] || fail "sync outside a worktree should exit 65: $status"
"$WSP" list --json | python3 -c '
import json, sys
r = [x for x in json.load(sys.stdin) if x["id"] == "r-local001"][0]
assert r["state"] == "dirty" and r["copied"] == [".env", "sub/.env"] and r["linked"] == ["CLAUDE.md", "local"], r' || fail "list --json wrong"
python3 - "${R_STATE}/worktrees.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["r-local001"]["created"] -= 4 * 86400
json.dump(d, open(p, "w"))
PY
runs_reset
runner tick || fail "tick failed"
[[ -d "$L_WT" ]] || fail "a worktree whose copied .env was edited was removed"
pass "workspace_sync_refreshes_untouched_copies (keeps and reports edited ones; an edited copy is dirty and kept)"

# Merged work is cleaned; unmerged commits are kept.
R_BARE="${SANDBOX}/merged-origin.git"
R_MERGED="${HOME}/work/merged"
git_q init -q --bare "$R_BARE"
git_q clone -q "$R_BARE" "${SANDBOX}/merged-seed" && git_q -C "${SANDBOX}/merged-seed" commit -q --allow-empty -m init && git_q -C "${SANDBOX}/merged-seed" push -q origin HEAD:main
git_q -C "$R_BARE" symbolic-ref HEAD refs/heads/main
git_q clone -q "$R_BARE" "$R_MERGED"
hub_edit "s['projects'].append(dict(id='proj-merged', name='merged', computer=dict(id='comp-1', name='test-mac'), folder='~/work/merged', repo_url=None, digest_enabled=True))"
rm -f "${R_STATE}/projects.json"
runs_reset
due_run r-mrg00001 proj-merged '{"mode":"always"}'
due_run r-unm00001 proj-merged '{"mode":"always"}'
hub_edit "s['due_runs'][1]['job']['id'] = 'job-other3'"
runner tick || fail "tick failed"
for r in r-mrg00001 r-unm00001; do
  echo "$r" >"${R_TREES}/proj-merged/${r}/a.txt"; git_q -C "${R_TREES}/proj-merged/${r}" add a.txt
  git_q -C "${R_TREES}/proj-merged/${r}" commit -q -m "work 1"; echo more >>"${R_TREES}/proj-merged/${r}/a.txt"
  git_q -C "${R_TREES}/proj-merged/${r}" commit -q -am "work 2"
done
# Squash-merge r-mrg00001's work into main from another clone.
printf 'r-mrg00001\nmore\n' >"${SANDBOX}/merged-seed/a.txt"
git_q -C "${SANDBOX}/merged-seed" add a.txt && git_q -C "${SANDBOX}/merged-seed" commit -q -m "squashed" && git_q -C "${SANDBOX}/merged-seed" push -q origin HEAD:main
python3 - "${R_STATE}/worktrees.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
for run in ("r-mrg00001", "r-unm00001"):
    d[run]["created"] -= 4 * 86400
json.dump(d, open(p, "w"))
PY
runs_reset
tmux -L "$AI_TODO_TMUX_SOCKET" new-session -d -s inmerged -c "${R_TREES}/proj-merged/r-mrg00001"
runner tick || fail "cleanup tick failed"
[[ -d "${R_TREES}/proj-merged/r-mrg00001" ]] || fail "a worktree a tmux pane works in was removed"
tmux -L "$AI_TODO_TMUX_SOCKET" kill-session -t inmerged
runner tick || fail "cleanup tick failed"
[[ ! -e "${R_TREES}/proj-merged/r-mrg00001" ]] && ! git -C "$R_MERGED" branch --list 'scheduled/*' | grep -q r-mrg000 || fail "a squash-merged worktree was kept"
[[ -d "${R_TREES}/proj-merged/r-unm00001" ]] || fail "a worktree with unmerged commits was removed"
grep -q "cleaned run=r-mrg00001 reason=merged" "${R_STATE}/runner.log" || fail "merged cleanup not logged"
pass "runner_cleans_merged_worktrees (squash merge counts; unmerged commits and ones in use by tmux kept)"

# Pull/merge requests: a pushed worktree branch's PR is found (gh, or glab for GitLab), POSTed
# to the hub once per change, and a merged one whose head is HEAD lets the sweep remove it.
P_WT="${R_TREES}/proj-merged/r-unm00001"
P_BRANCH="$(git -C "$P_WT" rev-parse --abbrev-ref HEAD)"
P_HEAD="$(git -C "$P_WT" rev-parse HEAD)"
P_GH="${SANDBOX}/fake-gh"; P_GH_LOG="${SANDBOX}/gh.log"; P_GH_JSON="${SANDBOX}/gh.json"
cat >"$P_GH" <<'SH'
#!/bin/sh
echo "$*" >>"$FAKE_GH_LOG"
[ "${FAKE_GH_EXIT:-0}" = 0 ] || exit "$FAKE_GH_EXIT"
cat "$FAKE_GH_JSON"
SH
chmod +x "$P_GH"; : >"$P_GH_LOG"
prunner() { FAKE_GH_LOG="$P_GH_LOG" FAKE_GH_JSON="$P_GH_JSON" AI_TODO_GH_BIN="$P_GH" AI_TODO_GLAB_BIN="$P_GH" runner "$@"; }
pr_json() { # <state> <head> [gitlab]
  if [[ -n "${3:-}" ]]; then
    printf '[{"iid":7,"web_url":"https://gitlab.com/o/r/-/merge_requests/7","state":"%s","sha":"%s","source_branch":"%s","updated_at":"2026-11-06T10:00:00Z"}]' "$1" "$2" "$P_BRANCH" >"$P_GH_JSON"
  else
    printf '[{"number":7,"url":"https://github.com/o/r/pull/7","state":"%s","headRefOid":"%s","updatedAt":"2026-11-06T10:00:00Z"}]' "$1" "$2" >"$P_GH_JSON"
  fi
}
pr_recheck() { # forget when the PR and merge were last checked
  python3 - "${R_STATE}/worktrees.json" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p)); e = d["r-unm00001"]
e["pr_checked"] = 0; e["merged_checked"] = 0
json.dump(d, open(p, "w"))
PY
}
pr_posts() { python3 - "$M_HUB_LOG" "$R_MARK" <<'PY'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1]).readlines()[int(sys.argv[2]):]]
print(json.dumps([r["body"]["items"] for r in rows if r["path"] == "/api/runner/pull-requests"]))
PY
}
git_q -C "$R_MERGED" config ai-remote.forge github
pr_json OPEN "$P_HEAD"
runs_reset; pr_recheck; prunner tick || fail "tick failed"
[[ ! -s "$P_GH_LOG" ]] || fail "gh asked about a branch that isn't on origin: $(cat "$P_GH_LOG")"
git_q -C "$R_MERGED" update-ref "refs/remotes/origin/${P_BRANCH}" "$P_HEAD"
runs_reset; pr_recheck; FAKE_GH_EXIT=4 prunner tick || fail "tick failed"
[[ "$(pr_posts)" == "[]" && -d "$P_WT" ]] || fail "a failing gh posted or removed: $(pr_posts)"
grep -q "pr_unknown run=r-unm00001" "${R_STATE}/runner.log" || fail "gh failure not logged"
runs_reset; pr_recheck; prunner tick || fail "tick failed"
[[ "$(pr_posts)" == "[[{\"cwd\": \"~/.ai-remote/worktrees/proj-merged/r-unm00001\", \"url\": \"https://github.com/o/r/pull/7\", \"state\": \"open\"}]]" ]] \
  || fail "open PR not posted: $(pr_posts)"
grep -q -- "--head ${P_BRANCH} --state all" "$P_GH_LOG" || fail "gh not asked by branch: $(cat "$P_GH_LOG")"
: >"$P_GH_LOG"; runs_reset; prunner tick || fail "tick failed"
[[ ! -s "$P_GH_LOG" && "$(pr_posts)" == "[]" ]] || fail "PR rechecked or reposted within 10 minutes"
# A post that didn't reach the hub is sent again.
pr_json MERGED 0000000000000000000000000000000000000000
hub_edit "s['prs_status'] = 500"
runs_reset; pr_recheck; prunner tick || fail "tick failed"
hub_edit "s.pop('prs_status', None)"
runs_reset; prunner tick || fail "tick failed"
[[ "$(pr_posts)" == *'"state": "merged"'* ]] || fail "a failed post was not retried: $(pr_posts)"
# Merged, but HEAD has commits past the PR's head: kept.
[[ -d "$P_WT" ]] || fail "a worktree with commits after its merged PR was removed"
# A merged PR (head = HEAD) is merged even though merge-tree says otherwise.
pr_json merged "$P_HEAD" gitlab
git_q -C "$R_MERGED" config ai-remote.forge gitlab
python3 - "${R_STATE}/worktrees.json" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p)); d["r-unm00001"].pop("pr")
json.dump(d, open(p, "w"))
PY
runs_reset; pr_recheck; prunner tick || fail "tick failed"
grep -q -- "mr list --source-branch ${P_BRANCH} --all" "$P_GH_LOG" || fail "glab not asked for GitLab: $(cat "$P_GH_LOG")"
[[ ! -e "$P_WT" ]] || fail "a worktree whose MR is merged at HEAD was kept"
grep -q "cleaned run=r-unm00001 reason=merged" "${R_STATE}/runner.log" || fail "PR-merged cleanup not logged"
[[ "$(pr_posts)" == *'merge_requests/7", "state": "merged"'* ]] || fail "merged MR not posted: $(pr_posts)"
pass "runner_links_pull_requests (gh/glab by forge, only pushed branches, unknown never merged, retried posts, merged PR at HEAD cleans)"

# Cleanup keeps the worktrees the hub lists (open todos), and doesn't run when due failed.
runs_reset
due_run r-keep0001 proj-merged '{"mode":"always"}'
runner tick || fail "tick failed"
K_WT="${R_TREES}/proj-merged/r-keep0001"
[[ -d "$K_WT" ]] || fail "keep worktree not made"
python3 - "${R_STATE}/worktrees.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
for e in d.values():
    if e.get("path", "").endswith("/r-keep0001"):
        e["created"] -= 4 * 86400
        e.pop("opened", None)
json.dump(d, open(p, "w"))
PY
runs_reset
hub_edit "s['keep_worktrees'] = ['~/.ai-remote/worktrees/proj-merged/r-keep0001/sub']"
runner tick || fail "tick failed"
[[ -d "$K_WT" ]] || fail "a worktree the hub keeps was removed"
hub_edit "s.pop('keep_worktrees', None); s['fail'] = {'GET /api/runner/due': 500}"
runner tick || true
[[ -d "$K_WT" ]] || fail "cleanup ran although the hub's due answer failed"
hub_edit "s.pop('fail', None)"
runner tick || fail "tick failed"
[[ ! -e "$K_WT" ]] || fail "an old clean worktree nobody keeps stayed"
pass "runner_keeps_listed_worktrees (kept while the hub lists it or a folder in it, no cleanup when due failed)"

# A conversation's own worktree: ai-todo-open --worktree makes it on the first open, the
# tool starts in it, later opens reuse it, and the runner's sweep knows it.
C_ID="c0ffee00-1111-4222-8333-444455556666"
C_WT="${R_TREES}/proj-merged/${C_ID}"
C_NAME="ai/claude/todo-c0ffee00"
C_SID="0c0ffee0-aaaa-4bbb-8ccc-dddddddddddd"
: >"$CLAUDE_LOG"
out="$(AI_TODO_RUNNER_STATE_DIR="$R_STATE" AI_TODO_OPEN_DETACH=1 "$OPEN" --worktree '~/work/merged' ai/fix-login-c0ffee00 \
  "$C_NAME" "~/.ai-remote/worktrees/proj-merged/${C_ID}" "$C_SID" 2>"${SANDBOX}/wt.err")" || fail "worktree open failed: $(cat "${SANDBOX}/wt.err")"
[[ "$out" == created ]] || fail "worktree open printed '$out'"
grep -q "Preparing a worktree" "${SANDBOX}/wt.err" || fail "no progress shown: $(cat "${SANDBOX}/wt.err")"
[[ "$(git -C "$C_WT" rev-parse --abbrev-ref HEAD)" == ai/fix-login-c0ffee00 ]] || fail "worktree not on its branch"
[[ "$(git -C "$C_WT" rev-parse HEAD)" == "$(git -C "$R_MERGED" rev-parse origin/main)" ]] || fail "worktree not made from origin/HEAD"
wait_for_log_lines 1
[[ "$(tail -n 1 "$CLAUDE_LOG")" == "$(cd "$C_WT" && pwd -P) --session-id ${C_SID}" ]] || fail "claude not started in the worktree: $(tail -n 1 "$CLAUDE_LOG")"
python3 - "${R_STATE}/worktrees.json" "$C_ID" "$C_WT" <<'PY' || fail "conversation worktree not registered"
import json, sys
e = json.load(open(sys.argv[1]))[sys.argv[2]]
assert e["path"] == sys.argv[3] and e["branch"] == "ai/fix-login-c0ffee00", e
PY
tmux -L "$SOCK" kill-session -t "=$C_NAME"
echo work >"${C_WT}/w.txt"
out="$(AI_TODO_RUNNER_STATE_DIR="$R_STATE" AI_TODO_OPEN_DETACH=1 "$OPEN" --worktree '~/work/merged' ai/fix-login-c0ffee00 \
  "$C_NAME" "~/.ai-remote/worktrees/proj-merged/${C_ID}" "$C_SID" 2>"${SANDBOX}/wt.err")" || fail "reopen failed: $(cat "${SANDBOX}/wt.err")"
[[ -f "${C_WT}/w.txt" ]] && ! grep -q "Preparing" "${SANDBOX}/wt.err" || fail "a reopen made the worktree again"
tmux -L "$SOCK" kill-session -t "=$C_NAME"
# Removed (swept or by hand): the next open makes it again on the same branch.
git_q -C "$R_MERGED" worktree remove --force "$C_WT"
AI_TODO_RUNNER_STATE_DIR="$R_STATE" AI_TODO_OPEN_DETACH=1 "$OPEN" --worktree '~/work/merged' ai/fix-login-c0ffee00 \
  "$C_NAME" "~/.ai-remote/worktrees/proj-merged/${C_ID}" "$C_SID" >/dev/null 2>"${SANDBOX}/wt.err" || fail "remake failed: $(cat "${SANDBOX}/wt.err")"
[[ "$(git -C "$C_WT" rev-parse --abbrev-ref HEAD)" == ai/fix-login-c0ffee00 ]] || fail "remade worktree not on its kept branch"
tmux -L "$SOCK" kill-session -t "=$C_NAME"
# A remake that fails after git made the worktree keeps the branch (it may hold commits).
echo kept >"${C_WT}/k.txt"; git_q -C "$C_WT" add k.txt; git_q -C "$C_WT" commit -q -m "conversation work"
kept_sha=$(git -C "$C_WT" rev-parse HEAD)
git_q -C "$R_MERGED" worktree remove --force "$C_WT"
PYTHONPATH="$SCRIPT_DIR" python3 - "$R_STATE/worktrees.json" "$C_WT" "${HOME}/work/merged" <<'PY' && fail "a failing remake should raise" || true
import sys, ai_todo_workspace as w
def boom(top, path): raise RuntimeError("local files failed")
w.bring_local_files = boom
w.ensure(sys.argv[1], sys.argv[2], sys.argv[3], "ai/fix-login-c0ffee00")
PY
[[ ! -e "$C_WT" && "$(git -C "$R_MERGED" rev-parse ai/fix-login-c0ffee00)" == "$kept_sha" ]] || fail "a failed remake deleted the kept branch"
[[ ! -e "${R_TREES}/proj-merged/.${C_ID}.lock" ]] || fail "a removed worktree left its lock file"
# The sweep counts a conversation's age from its last open.
AI_TODO_RUNNER_STATE_DIR="$R_STATE" "$WSP" ensure "$C_WT" "${HOME}/work/merged" ai/fix-login-c0ffee00 2>/dev/null || fail "remake failed"
python3 - "${R_STATE}/worktrees.json" "$C_ID" <<'PY'
import json, sys, time
d = json.load(open(sys.argv[1])); e = d[sys.argv[2]]
e["created"] -= 10 * 86400; e["opened"] = time.time()
json.dump(d, open(sys.argv[1], "w"))
PY
git_q -C "$C_WT" reset -q --hard origin/main  # nothing past base: clean, sweepable by age
runs_reset; runner tick || fail "tick failed"
[[ -d "$C_WT" ]] || fail "a conversation worktree opened just now was swept for its creation age"
# A folder outside git: exit 96, nothing started.
set +e
AI_TODO_RUNNER_STATE_DIR="$R_STATE" AI_TODO_OPEN_DETACH=1 "$OPEN" --worktree '~/work/plain' ai/x-c0ffee01 \
  ai/claude/todo-c0ffee01 "~/.ai-remote/worktrees/proj-plain/c0ffee01" "$C_SID" >/dev/null 2>"${SANDBOX}/wt.err"
status=$?; set -e
[[ $status -eq 96 ]] && grep -q "not in a git repository" "${SANDBOX}/wt.err" || fail "non-git worktree open: $status $(cat "${SANDBOX}/wt.err")"
! tmux -L "$SOCK" has-session -t "=ai/claude/todo-c0ffee01" 2>/dev/null || fail "a session started without its worktree"
for args in "--worktree" "--worktree ~/work/merged" "--worktree ~/work/merged bad..branch $C_NAME ~ $C_SID"; do
  # shellcheck disable=SC2086
  if AI_TODO_RUNNER_STATE_DIR="$R_STATE" AI_TODO_OPEN_DETACH=1 "$OPEN" $args >/dev/null 2>&1; then
    fail "ai-todo-open accepted bad --worktree arguments: $args"
  fi
done
pass "open_makes_the_conversation_worktree (once, from origin/HEAD, branch kept when remade; non-git folder exits 96)"

# Add agent: a worktree that starts from a given commit, e.g. a snapshot of another
# conversation's worktree with its uncommitted work (ai-todo-review status + keep).
B_SRC="${R_TREES}/proj-merged/b-source"
AI_TODO_RUNNER_STATE_DIR="$R_STATE" "$WSP" ensure "$B_SRC" "${HOME}/work/merged" ai/source-b0000001 2>/dev/null || fail "source worktree failed"
echo "uncommitted" >"${B_SRC}/draft.txt"
snap=$("${SCRIPT_DIR}/ai-todo-review" status "$B_SRC" | python3 -c 'import json,sys; print(json.load(sys.stdin)["revision"])') || fail "snapshot failed"
"${SCRIPT_DIR}/ai-todo-review" keep "$B_SRC" "$snap" >/dev/null || fail "keep failed"
B_NEW="${R_TREES}/proj-merged/b-added"
# A base this repo already has needs no fetch (several agents' adds run at once).
GIT_TRACE="${SANDBOX}/ensure-base.trace" AI_TODO_RUNNER_STATE_DIR="$R_STATE" "$WSP" ensure "$B_NEW" "${HOME}/work/merged" ai/added-b0000002 --base "$snap" 2>/dev/null || fail "ensure --base failed"
! grep -q "git fetch\|'fetch'" "${SANDBOX}/ensure-base.trace" || fail "ensure --base with a known commit fetched"
[[ "$(git -C "$B_NEW" rev-parse HEAD)" == "$snap" ]] || fail "the added worktree did not start at the snapshot"
[[ "$(cat "${B_NEW}/draft.txt")" == uncommitted ]] || fail "the source's uncommitted file is missing"
[[ -z "$(git -C "$B_NEW" status --porcelain)" ]] || fail "the added worktree is not clean"
# An existing branch is reused as it is; --base only matters for a new one.
git_q -C "$R_MERGED" worktree remove --force "$B_NEW"
AI_TODO_RUNNER_STATE_DIR="$R_STATE" "$WSP" ensure "$B_NEW" "${HOME}/work/merged" ai/added-b0000002 --base "$(git -C "$R_MERGED" rev-parse origin/main)" 2>/dev/null || fail "remake failed"
[[ "$(git -C "$B_NEW" rev-parse HEAD)" == "$snap" ]] || fail "a remake moved the kept branch to the new base"
set +e
AI_TODO_RUNNER_STATE_DIR="$R_STATE" "$WSP" ensure "${R_TREES}/proj-merged/b-bad" "${HOME}/work/merged" ai/bad-b0000003 --base 'not a sha' >/dev/null 2>&1
code=$?
set -e
[[ $code -eq 64 ]] || fail "a malformed --base should exit 64, got $code"
# Several agents start from one base: `base` prints origin/HEAD (not the local branch tip).
echo ahead >"${R_MERGED}/ahead.txt"; git_q -C "$R_MERGED" add ahead.txt; git_q -C "$R_MERGED" commit -q -m "local only"
out="$("$WSP" base "${HOME}/work/merged")" || fail "base failed"
[[ "$out" == "$(git -C "$R_MERGED" rev-parse origin/HEAD) origin/main" ]] || fail "base should print origin/HEAD and its name, got: $out"
git_q -C "$R_MERGED" reset -q --hard HEAD~1
# Origin unreachable: origin as last seen, marked stale.
origin_url=$(git -C "$R_MERGED" remote get-url origin)
git_q -C "$R_MERGED" remote set-url origin "${SANDBOX}/no-such-origin"
out="$("$WSP" base "${HOME}/work/merged")" || fail "base with origin unreachable failed"
[[ "$out" == "$(git -C "$R_MERGED" rev-parse origin/HEAD) origin/main stale" ]] || fail "an unreachable origin should be marked stale, got: $out"
git_q -C "$R_MERGED" remote set-url origin "$origin_url"
NO_REMOTE="${SANDBOX}/no-remote"; mkdir -p "$NO_REMOTE" && git_q -C "$NO_REMOTE" init -q && git_q -C "$NO_REMOTE" commit -q --allow-empty -m init
out="$("$WSP" base "$NO_REMOTE")" || fail "base without a remote failed"
[[ "$out" == "$(git -C "$NO_REMOTE" rev-parse HEAD) HEAD" ]] || fail "base without a remote should print HEAD, got: $out"
set +e
"$WSP" base "${HOME}/work/plain" >/dev/null 2>&1; code_plain=$?
"$WSP" base >/dev/null 2>&1; code_none=$?
set -e
[[ $code_plain -eq 66 && $code_none -eq 64 ]] || fail "base: non-git folder should exit 66 ($code_plain), no folder 64 ($code_none)"
pass "workspace_base_prints_origin_head (origin/HEAD and its name; HEAD without a remote; 66 outside git; 64 without a folder)"
# ai-todo-open passes it on.
printf '#!/bin/sh\necho "$*" >"%s/ws-base.log"\nexit 0\n' "$SANDBOX" >"${SANDBOX}/ws-base-stub"
chmod +x "${SANDBOX}/ws-base-stub"
B_NAME="ai/claude/todo-b0000004"; B_SID="9b2f6c3e-1d4a-4e7b-8c55-2f0e8a1b7d94"
mkdir -p "${R_TREES}/proj-merged/b-open"
AI_TODO_WORKSPACE_BIN="${SANDBOX}/ws-base-stub" AI_TODO_OPEN_DETACH=1 "$OPEN" --worktree '~/work/merged' ai/open-b0000004 --worktree-base "$snap" \
  "$B_NAME" "~/.ai-remote/worktrees/proj-merged/b-open" "$B_SID" >/dev/null 2>&1 || fail "open with --worktree-base failed"
[[ "$(cat "${SANDBOX}/ws-base.log")" == "ensure ${R_TREES}/proj-merged/b-open ${HOME}/work/merged ai/open-b0000004 --base ${snap}" ]] \
  || fail "ai-todo-open did not pass the base: $(cat "${SANDBOX}/ws-base.log")"
tmux -L "$SOCK" kill-session -t "=$B_NAME" 2>/dev/null || true
if AI_TODO_OPEN_DETACH=1 "$OPEN" --worktree '~/work/merged' ai/x --worktree-base 'zz' "$B_NAME" '~/x' "$B_SID" >/dev/null 2>&1; then
  fail "ai-todo-open accepted a malformed --worktree-base"
fi
pass "workspace_ensure_from_a_base (a snapshot with uncommitted work, kept branch not moved, bad sha 64, ai-todo-open passes it on)"

runs_reset
due_run r-codex001 proj-app '{"mode":"always"}' 0 codex
FAKE_OPEN_ID=01a1cccc-0000-7000-8000-00000000c0de runner tick || fail "tick failed"
python3 - "$M_HUB_LOG" "$R_MARK" <<'PY' || fail "the Codex conversation id was not reported: $(tail -n 5 "$M_HUB_LOG")"
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1]).readlines()[int(sys.argv[2]):]]
puts = [r for r in rows if r["method"] == "PUT" and r["path"] == "/api/todos/t-sched/conversation/session"]
assert puts and puts[-1]["body"] == {"session_id": "01a1cccc-0000-7000-8000-00000000c0de"}, puts
PY
pass "runner_reports_new_codex_session_id"

! grep -q "Do the thing" "${R_STATE}/runner.log" && grep -q "started" "${R_STATE}/runner.log" || fail "runner.log missing or holds prompt text"
runner status --json | python3 -c 'import json, sys; s = json.load(sys.stdin); assert s["last_tick"] and "started_24h" in s, s' || fail "runner status wrong"
pass "runner_log_has_no_prompt (and status --json reports the last tick)"
runs_reset

# --- ai-todo-idea --------------------------------------------------------------------------
# Reuses the memory sections' fake hub and HOME.

IDEA="${SCRIPT_DIR}/ai-todo-idea"
idea() { AI_TODO_HUB_CONF="$M_CONF" "$IDEA" "$@"; }
last_idea_post() { last_body POST /api/ideas; }

idea add "Try Hermes as a third tool" --notes "Compare with Codex." --cwd "${M_APP}/src" >"${SANDBOX}/idea.out" || fail "idea add failed"
grep -qx "Idea saved." "${SANDBOX}/idea.out" || fail "idea add printed: $(cat "${SANDBOX}/idea.out")"
last_idea_post | python3 -c '
import json, sys
b = json.load(sys.stdin)
assert (b["project_id"], b["title"], b["notes"], b["source"], b.get("pending", False)) == ("proj-app", "Try Hermes as a third tool", "Compare with Codex.", "agent", False), b
' || fail "idea add body wrong: $(last_idea_post)"
pass "idea_add_posts_agent_idea_for_cwd_project"

mkdir -p "${HOME}/.ai-remote/worktrees/proj-app/run1/sub"
idea add "From a worktree" --cwd "${HOME}/.ai-remote/worktrees/proj-app/run1/sub" >/dev/null || fail "idea add from a worktree failed"
last_idea_post | python3 -c 'import json, sys; b = json.load(sys.stdin); assert b["project_id"] == "proj-app" and b.get("pending") is True, b' || fail "a worktree idea must map to its project and wait for approval: $(last_idea_post)"
pass "idea_add_from_worktree_maps_project (and is always pending: a scheduled run can't feed the next one unreviewed)"

(cd "${HOME}/.ai-remote/worktrees/proj-app/run1/sub" && idea add "Aimed at the project" --cwd "${M_APP}/src") >/dev/null || fail "idea add from a worktree aimed at the project failed"
last_idea_post | python3 -c 'import json, sys; b = json.load(sys.stdin); assert b["project_id"] == "proj-app" and b.get("pending") is True, b' || fail "a worktree process must not clear pending by pointing --cwd at the project: $(last_idea_post)"
pass "idea_add_from_worktree_with_project_cwd_is_pending"

idea add "Maybe later" --pending --cwd "$M_APP" >"${SANDBOX}/idea.out" || fail "idea add --pending failed"
grep -qx "Idea saved for approval in the app." "${SANDBOX}/idea.out" && last_idea_post | grep -q '"pending": true' || fail "pending idea wrong: $(last_idea_post)"
pass "idea_add_pending"

MY_SERVICE_TOKEN=LocalTok3n_Value9 idea add "Use token LocalTok3n_Value9" --notes "LocalTok3n_Value9 again" --cwd "$M_APP" >/dev/null || fail "idea add with a secret failed"
! last_idea_post | grep -q "LocalTok3n_Value9" || fail "a secret left the Mac: $(last_idea_post)"
pass "idea_add_redacts_secret"

if idea add "Nowhere" --cwd "${HOME}/work/elsewhere" >/dev/null 2>&1; then fail "an idea outside any project was accepted"; else [[ $? -eq 65 ]] || fail "outside a project should exit 65"; fi
pass "idea_add_outside_project_exits_65"

hub_edit "s['ideas'] = [dict(id='idea-00000001-aaaa', project_id='proj-app', title='Try Hermes', notes='', status='researching', starred=False, pending=False, findings=None, todo_id=None, run_id=None, source='manual', created_at='x', updated_at='x')]"
printf 'Hermes works.\nIt needs a plugin.\n' | MY_SERVICE_TOKEN=LocalTok3n_Value9 idea findings idea-00000001-aaaa - >"${SANDBOX}/idea.out" || fail "findings failed"
grep -qx "Findings saved." "${SANDBOX}/idea.out" || fail "findings printed: $(cat "${SANDBOX}/idea.out")"
last_body PATCH /api/ideas/idea-00000001-aaaa | python3 -c '
import json, sys
b = json.load(sys.stdin)
assert b == {"findings": "Hermes works.\nIt needs a plugin."}, b
' || fail "findings body wrong: $(last_body PATCH /api/ideas/idea-00000001-aaaa)"
pass "idea_findings_from_stdin"
printf 'The key is LocalTok3n_Value9.\n' | MY_SERVICE_TOKEN=LocalTok3n_Value9 idea findings idea-00000001-aaaa - >/dev/null || fail "findings with a secret failed"
! last_body PATCH /api/ideas/idea-00000001-aaaa | grep -q "LocalTok3n_Value9" || fail "a secret in findings left the Mac"
pass "idea_findings_redacts_secret"

IDEA_WT="${HOME}/.ai-remote/worktrees/proj-app/run-123/sub"
mkdir -p "$IDEA_WT"
(cd "$IDEA_WT" && idea findings idea-00000001-aaaa "From the Codex attempt.") >/dev/null || fail "findings from a worktree failed"
[[ "$(last_body PATCH /api/ideas/idea-00000001-aaaa)" == '{"findings": "From the Codex attempt.", "attempt": "run-123"}' ]] \
  || fail "findings did not name the attempt: $(last_body PATCH /api/ideas/idea-00000001-aaaa)"
(cd "$M_APP" && idea findings idea-00000001-aaaa "From the project.") >/dev/null || fail "findings from the project failed"
[[ "$(last_body PATCH /api/ideas/idea-00000001-aaaa)" == '{"findings": "From the project."}' ]] \
  || fail "findings outside a worktree named an attempt: $(last_body PATCH /api/ideas/idea-00000001-aaaa)"
rm -rf "${HOME}/.ai-remote/worktrees/proj-app/run-123"
pass "idea_findings_sends_attempt_from_worktree"

idea list --cwd "$M_APP" >"${SANDBOX}/idea-list.out" || fail "idea list failed"
grep -qx "idea-000 \[researching\] Try Hermes" "${SANDBOX}/idea-list.out" || fail "idea list printed: $(cat "${SANDBOX}/idea-list.out")"
pass "idea_list_prints_ids"

runs_reset
due_run r-resrch01 proj-app '{"mode":"always"}'
hub_edit "s['due_runs'][0]['job']['action']['kind'] = 'research'"
runner tick || fail "tick failed"
posts_to finish | grep '"id": "r-resrch01"' | grep -q '"state": "done"' || fail "a research run did not start: $(posts_to finish)"
pass "runner_starts_research_run"
runs_reset

# Research Now with agents: a group's runs share one base commit. The runner proposes this
# computer's origin/HEAD (else HEAD) on the claim; the hub answers the group's base, which the
# first claim set, and every worktree starts there.
OLD_SHA=$(git -C "$R_REPO" rev-parse HEAD)
git -C "$R_REPO" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "group base"
NEW_SHA=$(git -C "$R_REPO" rev-parse HEAD)
due_run r-grpa0001 proj-app '{"mode":"always"}' 0 claude
due_run r-grpb0002 proj-app '{"mode":"always"}' 0 codex
hub_edit "s['due_runs'][0]['group'] = dict(id='g-one', base_sha=None); s['due_runs'][1]['group'] = dict(id='g-two', base_sha=None); s['group_bases'] = {'g-two': '$OLD_SHA'}"
runner tick || fail "tick failed"
posts_to claim | python3 -c '
import json, sys
rows = {r["id"]: r["body"] for r in map(json.loads, sys.stdin)}
assert rows["r-grpa0001"].get("base_sha") == sys.argv[1], rows
assert rows["r-grpb0002"].get("base_sha") == sys.argv[1], rows
' "$NEW_SHA" || fail "claims did not propose the base: $(posts_to claim)"
[[ "$(git -C "${R_TREES}/proj-app/r-grpa0001" rev-parse HEAD)" == "$NEW_SHA" ]] || fail "first group worktree not at the proposed base"
[[ "$(git -C "${R_TREES}/proj-app/r-grpb0002" rev-parse HEAD)" == "$OLD_SHA" ]] || fail "group worktree not at the group's base from the claim"
pass "runner_group_run_proposes_base_and_uses_it"

runs_reset
due_run r-plaina01 proj-plain '{"mode":"always"}'
hub_edit "s['due_runs'][0]['group'] = dict(id='g-plain', base_sha=None, attempts=2)"
runner tick || fail "tick failed"
posts_to finish | grep '"id": "r-plaina01"' | grep '"state": "failed"' | grep -q "needs a git repo" || fail "several agents in a plain folder were not refused: $(posts_to finish)"
[[ ! -s "$R_OPEN_LOG" ]] || fail "a refused group run opened a conversation"
runs_reset
due_run r-plainb01 proj-plain '{"mode":"always"}'
hub_edit "s['due_runs'][0]['group'] = dict(id='g-plain1', base_sha=None, attempts=1)"
runner tick || fail "tick failed"
posts_to finish | grep '"id": "r-plainb01"' | grep -q '"state": "done"' || fail "one agent in a plain folder did not start: $(posts_to finish)"
pass "runner_refuses_several_agents_outside_git"

runs_reset
due_run r-grpc0003 proj-app '{"mode":"always"}' 0 codex
hub_edit "s['due_runs'][0]['group'] = dict(id='g-three', base_sha='$OLD_SHA'); s['start_response'] = dict(todo_id='t-grp', tmux_name='ai/codex/todo-grp', session_id='', tool='codex', prompt='x', conversation_id='c-grp3', base_sha='$OLD_SHA')"
FAKE_OPEN_ID=codex-thread-1 runner tick || fail "tick failed"
[[ $(requests PUT /api/conversations/c-grp3/session) -eq 1 ]] || fail "the session was not reported by conversation"
[[ "$(last_body PUT /api/conversations/c-grp3/session)" == '{"session_id": "codex-thread-1"}' ]] || fail "session body: $(last_body PUT /api/conversations/c-grp3/session)"
[[ $(requests PUT /api/todos/t-grp/conversation/session) -eq 0 ]] || fail "the session went to the todo route"
pass "runner_group_session_reported_by_conversation"

runs_reset
due_run r-brackt01 proj-app '{"mode":"always"}'
hub_edit "s['start_response'] = dict(todo_id='t-m', tmux_name='ai/claude/todo-m', session_id='5e55a0de-0000-4000-8000-000000000009', tool='claude', prompt='x', model='opus[1m]', conversation_id='c-m')"
runner tick || fail "tick failed"
grep -qx -- "--model" "$R_OPEN_LOG" && grep -qxF "opus[1m]" "$R_OPEN_LOG" || fail "model with brackets not passed: $(cat "$R_OPEN_LOG")"
pass "runner_model_with_brackets_passed"
runs_reset

# Installed tools, for the Research Now sheet: reported when they change or a day passed.
rm -f "${R_STATE}/tools.json"
TOOLS_BEFORE=$(requests PUT /api/computers/comp-1/tools)
AI_TODO_CLAUDE_BIN="$R_OPEN" AI_TODO_CODEX_BIN="$R_OPEN" AI_TODO_AGENT_BIN="${SANDBOX}/no-agent" runner tick || fail "tick failed"
[[ $(requests PUT /api/computers/comp-1/tools) -eq $((TOOLS_BEFORE + 1)) ]] || fail "tools not reported"
[[ "$(last_body PUT /api/computers/comp-1/tools)" == '["claude", "codex"]' ]] || fail "tools body: $(last_body PUT /api/computers/comp-1/tools)"
AI_TODO_CLAUDE_BIN="$R_OPEN" AI_TODO_CODEX_BIN="$R_OPEN" AI_TODO_AGENT_BIN="${SANDBOX}/no-agent" runner tick || fail "tick failed"
[[ $(requests PUT /api/computers/comp-1/tools) -eq $((TOOLS_BEFORE + 1)) ]] || fail "unchanged tools were sent again"
rm -f "${R_STATE}/tools.json"
hub_edit "s['tools_status'] = 404"
AI_TODO_CLAUDE_BIN="$R_OPEN" runner tick || fail "tick failed"
AI_TODO_CLAUDE_BIN="$R_OPEN" AI_TODO_CODEX_BIN="$R_OPEN" runner tick || fail "tick failed"
[[ $(requests PUT /api/computers/comp-1/tools) -eq $((TOOLS_BEFORE + 2)) ]] || fail "an old hub (404) was asked again within the day"
hub_edit "s.pop('tools_status', None)"
# Codex as ai-todo-open finds it: `ai-todo-status codex-path` (the managed install, not on PATH).
rm -f "${R_STATE}/tools.json"
env -u AI_TODO_CODEX_BIN FAKE_CODEX_PATH="$R_OPEN" AI_TODO_CLAUDE_BIN="$R_OPEN" AI_TODO_AGENT_BIN="${SANDBOX}/no-agent" PATH="/usr/bin:/bin" \
  AI_TODO_HUB_CONF="$M_CONF" AI_TODO_OPEN_BIN="$R_OPEN" AI_TODO_LIMITS_BIN="$R_LIMITS" AI_TODO_LIMITS_TIMEOUT=2 AI_TODO_STATUS_BIN="$R_STATUS" \
  "$RUNNER" tick || fail "tick failed"
[[ "$(last_body PUT /api/computers/comp-1/tools)" == '["claude", "codex"]' ]] || fail "managed codex not reported: $(last_body PUT /api/computers/comp-1/tools)"
pass "runner_reports_installed_tools"

auto_run() { # <run id>: an assistant run whose tool is auto
  due_run "$1" proj-app '{"mode":"always"}' 0 auto
  hub_edit "s['due_runs'][-1]['run']['note'] = 'assistant:reminder:dentist'; s['start_response'] = None; s.pop('start_response')"
}
auto_tool() { posts_to start | python3 -c 'import json,sys; print(json.loads(sys.stdin.readline())["body"].get("tool"))'; }
auto_run ra1-0001
FAKE_WEEK=70 FAKE_CODEX_WEEK=20 runner tick || fail "tick failed"
[[ "$(auto_tool)" == codex ]] || fail "more codex headroom did not pick codex: $(posts_to start)"
pass "runner_auto_picks_more_weekly_headroom"
runs_reset
auto_run ra2-0002
FAKE_CLAUDE_EXIT=75 FAKE_CODEX_EXIT=75 runner tick || fail "tick failed"
[[ "$(auto_tool)" == claude ]] || fail "no readings did not fall back to claude: $(posts_to start) $(tail -3 "${R_STATE}/runner.log")"
runs_reset
auto_run ra3-0003
FAKE_CODEX_EXIT=75 FAKE_WEEK=85 runner tick || fail "tick failed"
[[ "$(auto_tool)" == codex ]] || fail "claude over 80% with no codex reading did not pick codex: $(posts_to start)"
pass "runner_auto_without_readings_uses_claude (one reading: that tool unless over 80%)"
runs_reset
# A run that may be a read-only worker (a debugging run) never resolves auto to codex, which
# ai-todo-open refuses for read-only workers; a job that names codex keeps it and fails visibly.
auto_run ra4-0004
hub_edit "s['due_runs'][-1]['run']['note'] = 'watch:'"
FAKE_WEEK=70 FAKE_CODEX_WEEK=20 runner tick || fail "tick failed"
posts_to start | python3 -c '
import json, sys
rows = [json.loads(l) for l in sys.stdin]
assert len(rows) == 1 and rows[0]["body"].get("read_only_worker") is True and rows[0]["body"].get("tool") == "claude", rows
' || fail "auto in a read-only debugging run did not pick claude: $(posts_to start)"
runs_reset
due_run rro-codex1 proj-app '{"mode":"always"}' 0 codex
hub_edit "s['due_runs'][-1]['run']['note'] = 'watch:'; s['start_response'] = {'todo_id': 't-ro', 'tmux_name': 'ai/codex/todo-ro1', 'session_id': '', 'tool': 'codex', 'prompt': 'P', 'read_only_worker': True}"
FAKE_OPEN_EXIT=91 FAKE_WEEK=70 FAKE_CODEX_WEEK=20 runner tick || fail "tick failed"
[[ "$(posts_to start | python3 -c 'import json,sys; print("tool" in json.loads(sys.stdin.readline())["body"])')" == False ]] \
  || fail "a job that names codex got a tool chosen for it: $(posts_to start)"
grep -qx -- "--read-only-worker" "$R_OPEN_LOG" && [[ "$(sed -n '/^---$/{x;p;};h' "$R_OPEN_LOG" | tail -1)" == codex ]] \
  || fail "the codex read-only worker did not reach ai-todo-open as codex: $(cat "$R_OPEN_LOG")"
posts_to finish | python3 -c '
import json, sys
rows = [json.loads(l) for l in sys.stdin]
assert len(rows) == 1 and rows[0]["body"]["state"] == "failed" and "exit 91" in rows[0]["body"]["result"], rows
' || fail "the Codex read-only refusal did not fail the run: $(posts_to finish)"
pass "runner_read_only_worker_auto_uses_claude (an explicit codex keeps codex and fails with exit 91)"
runs_reset
# A Sentry fix run (the hub answers "guarded": true) starts in the allow-list sandbox.
due_run rg-guard01 proj-app '{"mode":"always"}'
hub_edit "s['due_runs'][-1]['run']['note'] = 'watch:'; s['start_response'] = {'todo_id': 't-g', 'tmux_name': 'ai/claude/todo-g1', 'session_id': 'aaaaaaaa-0000-4000-8000-0000000000e1', 'tool': 'claude', 'prompt': 'P', 'read_only_worker': False, 'guarded': True}"
runner tick || fail "tick failed"
grep -qx -- "--guarded-worker" "$R_OPEN_LOG" || fail "a guarded start did not pass --guarded-worker: $(cat "$R_OPEN_LOG")"
posts_to start | python3 -c '
import json, sys
rows = [json.loads(l) for l in sys.stdin]
assert len(rows) == 1 and rows[0]["body"].get("guarded_worker") is True, rows
' || fail "a debugging run's start did not say the runner can start guarded workers: $(posts_to start)"
! grep -qx -- "--read-only-worker" "$R_OPEN_LOG" || fail "a guarded start also passed --read-only-worker: $(cat "$R_OPEN_LOG")"
runs_reset
due_run rg-trust01 proj-app '{"mode":"always"}'
hub_edit "s['start_response'] = {'todo_id': 't-g', 'tmux_name': 'ai/claude/todo-g1', 'session_id': 'aaaaaaaa-0000-4000-8000-0000000000e1', 'tool': 'claude', 'prompt': 'P', 'guarded': True}"
FAKE_OPEN_OUTPUT=awaiting-trust runner tick || fail "tick failed"
posts_to finish | grep -q 'Claude is waiting for folder approval' || fail "the runner did not report the pending folder approval"
runs_reset
due_run rg-plain01 proj-app '{"mode":"always"}'
runner tick || fail "tick failed"
! grep -qx -- "--guarded-worker" "$R_OPEN_LOG" || fail "a plain job passed --guarded-worker: $(cat "$R_OPEN_LOG")"
pass "runner_guarded_start_passes_guarded_worker"
runs_reset
due_run r-model001 proj-app '{"mode":"always"}'
hub_edit "s['due_runs'][0]['run']['attempt_effort'] = 'high'; s['start_response'] = {'todo_id': 't-m', 'tmux_name': 'ai/codex/todo-m1', 'session_id': '', 'tool': 'codex', 'prompt': 'P', 'model': 'gpt-6.1-terra', 'effort': 'high'}"
runner tick || fail "tick failed"
grep -qx -- "--model" "$R_OPEN_LOG" && grep -qx -- "gpt-6.1-terra" "$R_OPEN_LOG" || fail "the start's model did not reach ai-todo-open: $(cat "$R_OPEN_LOG")"
[[ "$(sed -n '/^---$/{x;p;};h' "$R_OPEN_LOG" | tail -1)" == codex ]] || fail "the start's tool was not used: $(cat "$R_OPEN_LOG")"
grep -qx -- "--effort" "$R_OPEN_LOG" && grep -qx -- "high" "$R_OPEN_LOG" || fail "the start's effort did not reach ai-todo-open"
last_body POST /api/runs/r-model001/start | python3 -c 'import json,sys; assert json.load(sys.stdin)["supports_effort"] is True'   || fail "the runner did not advertise effort support"
pass "runner_start_sends_chosen_tool_model_and_effort"
runs_reset

# --- ai-todo-runner: watchers ------------------------------------------------------------
W_DIR="${SANDBOX}/watchers"
mkdir -p "$W_DIR"
cat >"${W_DIR}/fakew" <<'FAKE'
#!/bin/sh
case "$1" in
  check)
    echo "token is $SENTRY_TOKEN" >&2
    [ -n "${FAKEW_EXIT:-}" ] && exit "$FAKEW_EXIT"
    [ -n "${FAKEW_GARBAGE:-}" ] && { echo "not json"; exit 0; }
    printf '{"problems":[{"key":"k1","title":"One","folder":"backend"},{"key":"k2","title":"Two"}],"partial":false}\n' ;;
  resolve)
    [ "$2" = bad ] && { echo "HTTP 403 for $SENTRY_TOKEN" >&2; exit 1; }
    echo "resolved $2" ;;
esac
FAKE
chmod +x "${W_DIR}/fakew"
printf "# Sentry\nexport SENTRY_TOKEN='secret123'\nSENTRY_ORG=globex\n" >"${W_DIR}/env"
chmod 600 "${W_DIR}/env"
wrunner() { AI_TODO_WATCHERS_DIR="$W_DIR" runner "$@"; }
watch_due() { # <run id> [watcher]
  python3 - "$M_HUB_STATE" "$1" "${2:-fakew}" <<'PY'
import json, sys
p, rid, watcher = sys.argv[1:4]
s = json.load(open(p))
s.setdefault("due_runs", []).append({"wait_runs_24h": 0,
  "run": {"id": rid, "job_id": "job-w", "due_at": "2026-11-03 07:00:00", "state": "due"},
  "job": {"id": "job-w", "name": "Globex Sentry", "enabled": True, "trigger": {"kind": "manual"}, "max_runs_per_day": 4,
          "action": {"kind": "watch", "project_id": "proj-app", "computer_id": "comp-1", "watcher": watcher,
                     "debug_tool": "claude", "prompt": ""}}})
json.dump(s, open(p, "w"))
PY
}
watch_posts() { # bodies of POST /api/watch/... since the last runs_reset: {"path", "body"} per line
  tail -n +"$((R_MARK + 1))" "$M_HUB_LOG" | python3 -c '
import json, sys
for l in sys.stdin:
    r = json.loads(l)
    if r["method"] == "POST" and r["path"].startswith("/api/watch/"):
        print(json.dumps({"path": r["path"], "body": r["body"]}))'
}

runs_reset
watch_due w-check01
wrunner tick || fail "watch tick failed"
posts_to report | python3 -c '
import json, sys
rows = [json.loads(l) for l in sys.stdin]
assert len(rows) == 1 and rows[0]["id"] == "w-check01", rows
assert [p["key"] for p in rows[0]["body"]["problems"]] == ["k1", "k2"], rows
' || fail "watch report wrong: $(posts_to report)"
[[ -z "$(posts_to finish)" ]] || fail "a reported check was also finished: $(posts_to finish)"
[[ -z "$(posts_to start)" ]] || fail "a watch check started a conversation"
[[ ! -s "$R_OPEN_LOG" ]] || fail "a watch check opened a terminal"
pass "runner_watch_check_reports_problems"

! grep -q secret123 "$M_HUB_LOG" || fail "the env file's token reached the hub"
! grep -rq secret123 "$R_STATE" || fail "the env file's token was logged"
pass "runner_watch_env_not_in_report"

runs_reset
watch_due w-check02
FAKEW_EXIT=3 wrunner tick || fail "tick failed"
posts_to finish | python3 -c '
import json, sys
rows = [json.loads(l) for l in sys.stdin]
assert len(rows) == 1 and rows[0]["body"]["state"] == "failed", rows
assert rows[0]["body"]["result"].startswith("watcher exit 3"), rows
' || fail "failed check: $(posts_to finish)"
[[ -z "$(posts_to report)" ]] || fail "a failed check reported problems"
! grep -q secret123 "$M_HUB_LOG" || fail "a failed check's stderr sent the token to the hub"
pass "runner_watch_check_failure_reports_failed_not_empty"

runs_reset
watch_due w-check03
FAKEW_GARBAGE=1 wrunner tick || fail "tick failed"
posts_to finish | grep -q 'watcher output is not JSON' || fail "bad json: $(posts_to finish)"
runs_reset
watch_due w-check04 ../fakew
wrunner tick || fail "tick failed"
posts_to finish | grep -q '"state": "failed"' || fail "a watcher outside the folder ran: $(posts_to finish)"
runs_reset
watch_due w-check05 missing
wrunner tick || fail "tick failed"
posts_to finish | grep -q '"state": "failed"' || fail "a missing watcher: $(posts_to finish)"
pass "runner_watch_bad_json_fails (and bad or missing watcher names)"

runs_reset
hub_edit "s['resolves'] = [{'issue_id': 'i1', 'watcher': 'fakew', 'key': 'good'}, {'issue_id': 'i2', 'watcher': 'fakew', 'key': 'bad'}]"
wrunner tick || fail "tick failed"
hub_edit "s['resolves'] = []"
watch_posts | python3 -c '
import json, sys
rows = {r["path"]: r["body"] for r in map(json.loads, sys.stdin)}
assert rows["/api/watch/issues/i1/resolve-result"] == {"ok": True, "message": "resolved good"}, rows
bad = rows["/api/watch/issues/i2/resolve-result"]
assert bad["ok"] is False and "HTTP 403" in bad["message"] and "secret123" not in bad["message"], rows
' || fail "resolves: $(watch_posts)"
pass "runner_resolves_and_reports_result"

runs_reset
watch_due w-check09
hub_edit "s['claim_status'] = 500; s['resolves'] = [{'issue_id': 'i9', 'watcher': 'fakew', 'key': 'good'}]"
wrunner tick || fail "tick failed"
hub_edit "s.pop('claim_status', None); s['resolves'] = []"
watch_posts | grep -q '/api/watch/issues/i9/resolve-result' || fail "a hub error earlier in the tick skipped the resolves: $(watch_posts)"
pass "runner_resolves_even_after_an_earlier_hub_error"

runs_reset
due_run r-dbgplain proj-plain '{"mode":"always"}'
hub_edit "s['due_runs'][0]['run']['note'] = 'watch:'"
runner tick || fail "tick failed"
posts_to finish | python3 -c '
import json, sys
rows = [json.loads(l) for l in sys.stdin]
assert len(rows) == 1 and rows[0]["body"]["state"] == "failed" and "git" in rows[0]["body"]["result"], rows
' || fail "a debugging run outside a git repo: $(posts_to finish)"
[[ -z "$(posts_to start)" && ! -s "$R_OPEN_LOG" ]] || fail "a debugging run started outside a git repo"
pass "runner_debug_run_needs_git_repo (ai-todo-watch can only report from a worktree)"

# Watcher plugins: the runner reports manifests (and which settings are set, never values).
printf '{"name":"fakew","title":"Fake","description":"Test watcher","resolve":true,"resolve_label":"Resolve in Fake","settings":[{"key":"SENTRY_TOKEN","label":"Token","secret":true},{"key":"MISSING_ONE","label":"Missing"},{"key":"OPTIONAL_ONE","label":"Optional","optional":true}]}' >"${W_DIR}/fakew.json"
printf 'not json' >"${W_DIR}/broken.json"
printf '#!/bin/sh\nexit 0\n' >"${W_DIR}/broken" && chmod +x "${W_DIR}/broken"
printf '{"name":"orphan"}' >"${W_DIR}/orphan.json"
watchers_puts() {
  tail -n +"$((R_MARK + 1))" "$M_HUB_LOG" | python3 -c '
import json, sys
for l in sys.stdin:
    r = json.loads(l)
    if r["method"] == "PUT" and r["path"].endswith("/watchers"):
        print(json.dumps({"path": r["path"], "body": r["body"]}))'
}
runs_reset
rm -f "${R_STATE}/watchers.json"
wrunner tick || fail "tick failed"
watchers_puts | python3 -c '
import json, sys
rows = [json.loads(l) for l in sys.stdin]
assert len(rows) == 1 and rows[0]["path"] == "/api/computers/comp-1/watchers", rows
body = rows[0]["body"]
assert [w["name"] for w in body] == ["fakew"], body
s = {x["key"]: x for x in body[0]["settings"]}
assert s["SENTRY_TOKEN"]["set"] is True and s["MISSING_ONE"]["set"] is False, s
assert s["OPTIONAL_ONE"]["optional"] is True and s["MISSING_ONE"]["optional"] is False, s
assert body[0]["resolve_label"] == "Resolve in Fake" and body[0]["description"] == "Test watcher", body
' || fail "watchers report: $(watchers_puts)"
! watchers_puts | grep -q secret123 || fail "a setting value was reported"
pass "runner_reports_watchers_skipping_bad_manifest (only whether settings are set)"

runs_reset
wrunner tick || fail "tick failed"
[[ -z "$(watchers_puts)" ]] || fail "an unchanged report was sent again: $(watchers_puts)"
printf '{"name":"fakew","title":"Fake 2","settings":[]}' >"${W_DIR}/fakew.json"
wrunner tick || fail "tick failed"
watchers_puts | grep -q '"Fake 2"' || fail "a changed manifest was not reported: $(watchers_puts)"
pass "runner_watchers_report_once_until_changed"

runs_reset
rm -f "${R_STATE}/watchers.json"
hub_edit "s['watchers_status'] = 404"
wrunner tick || fail "tick failed on an old hub"
hub_edit "s.pop('watchers_status', None)"
! grep -q 'watchers' <<<"$(wrunner status --json)" || fail "an old hub's 404 became an error: $(wrunner status --json)"
runs_reset
hub_edit "s['watchers_status'] = 404"
wrunner tick || fail "tick failed"
[[ -z "$(watchers_puts)" ]] || fail "an old hub was asked again within the hour"
python3 - "${R_STATE}/watchers.json" <<'PY'
import json, sys
p = sys.argv[1]; s = json.load(open(p)); s["unsupported_at"] -= 3700; json.dump(s, open(p, "w"))
PY
hub_edit "s.pop('watchers_status', None)"
wrunner tick || fail "tick failed"
[[ -n "$(watchers_puts)" ]] || fail "an hour after a 404 the runner did not try again (a hub updated later waits a day)"
pass "runner_watchers_report_404_is_quiet"

J_DIR="${SANDBOX}/jobs"
mkdir -p "${J_DIR}/upkeep" "${J_DIR}/broken" "${J_DIR}/noprompt"
printf '{"name":"upkeep","title":"Weekly upkeep","description":"Deps.","cron":"0 10 * * 0","project":"choose"}' >"${J_DIR}/upkeep/job.json"
printf 'Check the dependencies.\n' >"${J_DIR}/upkeep/prompt.md"
printf 'not json' >"${J_DIR}/broken/job.json"; printf 'x' >"${J_DIR}/broken/prompt.md"
printf '{"name":"noprompt","cron":"0 1 * * *"}' >"${J_DIR}/noprompt/job.json"
templates_puts() {
  tail -n +"$((R_MARK + 1))" "$M_HUB_LOG" | python3 -c '
import json, sys
for l in sys.stdin:
    r = json.loads(l)
    if r["method"] == "PUT" and r["path"].endswith("/job-templates"):
        print(json.dumps({"path": r["path"], "body": r["body"]}))'
}
runs_reset
rm -f "${R_STATE}/job-templates.json"
AI_TODO_JOBS_DIR="$J_DIR" wrunner tick || fail "tick failed"
templates_puts | python3 -c '
import json, sys
rows = [json.loads(l) for l in sys.stdin]
assert len(rows) == 1 and rows[0]["path"] == "/api/computers/comp-1/job-templates", rows
body = rows[0]["body"]
assert [t["name"] for t in body] == ["upkeep"], body
assert body[0]["prompt"] == "Check the dependencies.\n" and body[0]["cron"] == "0 10 * * 0" and body[0]["title"] == "Weekly upkeep", body
' || fail "job templates report: $(templates_puts)"
runs_reset
AI_TODO_JOBS_DIR="$J_DIR" wrunner tick || fail "tick failed"
[[ -z "$(templates_puts)" ]] || fail "unchanged job templates were sent again"
pass "runner_reports_job_plugins (manifest + prompt; skips broken ones; once until changed)"

rm -f "$R_UPDATES_LOG" "${R_STATE}/updates-start.json"
runs_reset
wrunner tick || fail "tick failed"
for _ in 1 2 3 4 5 6 7 8 9 10; do [[ -s "$R_UPDATES_LOG" ]] && break; sleep 0.2; done
[[ "$(cat "$R_UPDATES_LOG" 2>/dev/null)" == "run" ]] || fail "runner didn't start ai-todo-updates run: $(cat "$R_UPDATES_LOG" 2>/dev/null)"
runs_reset
wrunner tick || fail "tick failed"
sleep 0.5
[[ "$(wc -l <"$R_UPDATES_LOG" | tr -d ' ')" == 1 ]] || fail "ai-todo-updates started again within 5 minutes"
pass "runner_starts_updates_at_most_every_5_minutes"

rm -f "$R_HEALTH_LOG" "${R_STATE}/health-start.json"
runs_reset
wrunner tick || fail "tick failed"
for _ in 1 2 3 4 5 6 7 8 9 10; do [[ "$(wc -l <"$R_HEALTH_LOG" 2>/dev/null | tr -d ' ')" == 2 ]] && break; sleep 0.2; done
[[ "$(sort "$R_HEALTH_LOG" 2>/dev/null | tr '\n' ' ')" == "close-unused report " ]] \
  || fail "runner didn't start ai-todo-status report and close-unused: $(cat "$R_HEALTH_LOG" 2>/dev/null)"
runs_reset
wrunner tick || fail "tick failed"
sleep 0.5
[[ "$(wc -l <"$R_HEALTH_LOG" | tr -d ' ')" == 2 ]] || fail "the health report started again within 10 minutes"
pass "runner_reports_health_and_closes_unused_at_most_every_10_minutes"
rm -f "${W_DIR}/broken" "${W_DIR}/broken.json" "${W_DIR}/orphan.json"

WATCH="${SCRIPT_DIR}/ai-todo-watch"
W_TREE="${HOME}/.ai-remote/worktrees/proj-app/run-dbg01/src"
mkdir -p "$W_TREE"
runs_reset
(cd "$W_TREE" && AI_TODO_HUB_CONF="$M_CONF" "$WATCH" outcome sentry:1 fixed "nil check in Serve") >/dev/null || fail "outcome failed"
(cd "$W_TREE" && AI_TODO_HUB_CONF="$M_CONF" "$WATCH" release sentry:2 sentry:3) >/dev/null || fail "release failed"
(cd "$W_TREE" && AI_TODO_HUB_CONF="$M_CONF" AI_TODO_WATCHERS_DIR="$W_DIR" "$WATCH" overwhelmed "40 issues, mostly one cause password=hunter2xyz token secret123") >/dev/null || fail "overwhelmed failed"
(cd "$W_TREE" && AI_TODO_HUB_CONF="$M_CONF" "$WATCH" context sentry:1) >/dev/null || fail "Sentry context failed"
(cd "$W_TREE" && AI_TODO_HUB_CONF="$M_CONF" "$WATCH" resolve sentry:1) | grep -q '^Queued sentry:1' || fail "Sentry resolution request failed"
watch_posts | python3 -c '
import json, sys
rows = [json.loads(l) for l in sys.stdin]
assert rows[0] == {"path": "/api/watch/runs/run-dbg01/outcome", "body": {"key": "sentry:1", "outcome": "fixed", "note": "nil check in Serve"}}, rows
assert rows[1] == {"path": "/api/watch/runs/run-dbg01/release", "body": {"keys": ["sentry:2", "sentry:3"]}}, rows
assert rows[2]["path"] == "/api/watch/runs/run-dbg01/overwhelmed" and "hunter2xyz" not in rows[2]["body"]["why"], rows
assert rows[3] == {"path": "/api/watch/runs/run-dbg01/context", "body": {"key": "sentry:1"}}, rows
assert rows[4] == {"path": "/api/watch/runs/run-dbg01/resolve", "body": {"key": "sentry:1"}}, rows
assert "secret123" not in rows[2]["body"]["why"], rows
' || fail "watch helper posts: $(watch_posts)"
status=0
(cd "$W_TREE" && AI_TODO_HUB_CONF="$M_CONF" "$WATCH" outcome sentry:1 done "x") >/dev/null 2>&1 || status=$?
[[ $status -eq 64 ]] || fail "bad outcome exit $status"
runs_reset
(cd "$W_TREE" && AI_TODO_HUB_CONF="$M_CONF" "$WATCH" outcome sentry:4 fixed "nil check" --commit 5c36409e --commit 435B0CD5) >/dev/null || fail "outcome with commits failed"
watch_posts | python3 -c '
import json, sys
b = json.loads(sys.stdin.readline())["body"]
assert b == {"key": "sentry:4", "outcome": "fixed", "note": "nil check", "commits": ["5c36409e", "435B0CD5"]}, b
' || fail "commits: $(watch_posts)"
status=0
(cd "$W_TREE" && AI_TODO_HUB_CONF="$M_CONF" "$WATCH" outcome sentry:4 fixed "x" --commit) >/dev/null 2>&1 || status=$?
[[ $status -eq 64 ]] || fail "--commit without a sha exit $status"
pass "watch_helper_outcome_from_worktree (and --commit)"

status=0
(cd "$M_APP" && AI_TODO_HUB_CONF="$M_CONF" "$WATCH" outcome sentry:1 fixed "x") >/dev/null 2>"${SANDBOX}/watch.err" || status=$?
[[ $status -eq 65 ]] && grep -q 'not in a scheduled worktree' "${SANDBOX}/watch.err" || fail "outside a worktree: $status $(cat "${SANDBOX}/watch.err")"
runs_reset
hub_edit "s['watch_status'] = 404"
status=0
(cd "$W_TREE" && AI_TODO_HUB_CONF="$M_CONF" "$WATCH" outcome sentry:9 fixed "x") >/dev/null 2>&1 || status=$?
hub_edit "s.pop('watch_status', None)"
[[ $status -eq 1 ]] || fail "hub refusal exit $status"
pass "watch_helper_outside_worktree_exits_65 (and a hub refusal exits 1)"

# --- Chained steps: the runner and ai-todo-step ------------------------------------------
STEP="${SCRIPT_DIR}/ai-todo-step"
S_CHAIN=c4a10000-0000-4000-8000-000000000001
CHAIN_TREE="${R_TREES}/proj-app/${S_CHAIN}"
step_run() { # <run id> [branch] [project]
  due_run "$1" "${3:-proj-app}" '{"mode":"always"}'
  hub_edit "s['due_runs'][-1]['step'] = dict(chain_id='$S_CHAIN', **({'branch': '${2:-}'} if '${2:-}' else {}))"
}
s_git() { git -C "$CHAIN_TREE" -c user.email=t@t -c user.name=t "$@"; }

runs_reset
step_run r-step0001
runner tick || fail "tick failed"
tail -n +"$((R_MARK + 1))" "$M_HUB_LOG" | grep '/api/runner/due' | grep -q '"steps": "1"' || fail "the runner did not say it knows steps"
[[ "$(s_git rev-parse --abbrev-ref HEAD)" == steps/c4a10000 ]] || fail "the chain's worktree is not on its branch"
posts_to start | grep -q "\"cwd\": \"~/.ai-remote/worktrees/proj-app/${S_CHAIN}\", \"is_git\": true, \"branch\": \"steps/c4a10000\"" || fail "step start body wrong: $(posts_to start)"
posts_to finish | grep -q '"state": "done"' || fail "the step did not start: $(posts_to finish)"
echo one >"${CHAIN_TREE}/one.txt"; s_git add one.txt; s_git commit -q -m one
runs_reset
step_run r-step0002 steps/c4a10000
runner tick || fail "tick failed"
posts_to start | grep -q "worktrees/proj-app/${S_CHAIN}\"" || fail "step 2 did not start in the chain's worktree: $(posts_to start)"
[[ -f "${CHAIN_TREE}/one.txt" && ! -e "${R_TREES}/proj-app/r-step0002" ]] || fail "step 2 does not see step 1's work"
pass "runner_steps_share_one_worktree"

runs_reset
step_run r-step0003 steps/c4a10000
FAKE_OPEN_EXIT=90 runner tick || fail "tick failed"
posts_to finish | grep -q '"state": "failed"' || fail "a step whose agent is missing was not failed"
[[ -f "${CHAIN_TREE}/one.txt" ]] || fail "a failed step removed the chain's worktree"
hub_edit "s['fail'] = {'POST /api/runs/r-step0004/start': 409}"
runs_reset
step_run r-step0004 steps/c4a10000
runner tick || fail "tick failed"
hub_edit "s.pop('fail')"
[[ -f "${CHAIN_TREE}/one.txt" ]] || fail "a refused step removed the chain's worktree"
git -C "$R_REPO" worktree remove --force "$CHAIN_TREE"
runs_reset
step_run r-step0005 steps/c4a10000
runner tick || fail "tick failed"
[[ -f "${CHAIN_TREE}/one.txt" ]] || fail "a missing worktree was not made again from the chain's branch"
pass "runner_keeps_and_restores_the_steps_worktree"

git -C "$R_REPO" worktree remove --force "$CHAIN_TREE"
git -C "$R_REPO" branch -q -m steps/c4a10000 steps/kept
runs_reset
step_run r-step0006 steps/c4a10000
runner tick || fail "tick failed"
posts_to finish | grep -q 'worktree and branch steps/c4a10000 are gone' || fail "a step started over from a fresh base: $(posts_to finish)"
[[ ! -e "$CHAIN_TREE" ]] || fail "a fresh worktree was made for a later step"
runs_reset
step_run r-step0007 "" proj-plain
runner tick || fail "tick failed"
posts_to finish | grep -q 'steps need a git project' && ! posts_to start | grep -q . || fail "a step started outside git: $(posts_to finish)"
git -C "$R_REPO" branch -q -m steps/kept steps/c4a10000
pass "runner_never_starts_a_step_without_the_earlier_work (nor outside git)"

tmux -L "$SOCK" new-session -d -s ai/claude/todo-oldstep "sleep 300"
tmux -L "$SOCK" new-session -d -s ai/claude/todo-oldstep2 "sleep 300"
runs_reset
step_run r-step0008 steps/c4a10000
hub_edit "s['stop_sessions'] = ['ai/claude/todo-oldstep', 'ai/claude/todo-gone']"
AI_TODO_TMUX_SOCKET="$SOCK" runner tick || fail "tick failed"
! tmux -L "$SOCK" has-session -t "=ai/claude/todo-oldstep" 2>/dev/null || fail "the replaced agent still runs"
tmux -L "$SOCK" has-session -t "=ai/claude/todo-oldstep2" 2>/dev/null || fail "another session was ended"
posts_to finish | grep -q '"state": "done"' || fail "the step did not start after the old agent ended"
tmux -L "$SOCK" kill-session -t "=ai/claude/todo-oldstep2"
CHAIN_TMUX="${SANDBOX}/bin/stubborn-tmux"
printf '#!/bin/sh\nexit 0\n' >"$CHAIN_TMUX"; chmod +x "$CHAIN_TMUX"
runs_reset
step_run r-step0009 steps/c4a10000
due_run r-plain009 proj-plain '{"mode":"always"}'
AI_TODO_TMUX="$CHAIN_TMUX" runner tick || fail "tick failed"
! posts_to claim | grep -q r-step0009 || fail "a step started beside an agent that could not be ended"
posts_to claim | grep -q r-plain009 || fail "other runs were held back too"
hub_edit "s.pop('stop_sessions')"
pass "runner_ends_a_replaced_agent_before_the_next_step"

s_hand() { (cd "${CHAIN_CWD:-$CHAIN_TREE}" && AI_TODO_HUB_CONF="$M_CONF" "$STEP" "$@"); }
runs_reset
echo two >"${CHAIN_TREE}/two.txt"
s_status=0; s_hand done r-step0008 "Made two" >/dev/null 2>"${SANDBOX}/step.err" || s_status=$?
[[ $s_status -eq 66 ]] && grep -q 'two.txt' "${SANDBOX}/step.err" && [[ -z "$(posts_to handover)" ]] || fail "done with uncommitted changes: exit $s_status, $(cat "${SANDBOX}/step.err")"
s_hand blocked r-step0008 "Which login?" >"${SANDBOX}/step.out" || fail "blocked with uncommitted changes was refused"
grep -qx "The user is told that you are blocked." "${SANDBOX}/step.out" || fail "blocked printed: $(cat "${SANDBOX}/step.out")"
s_git add two.txt; s_git commit -q -m two
printf 'Made two.\nToken LocalTok3n_Value9\n' | MY_SERVICE_TOKEN=LocalTok3n_Value9 s_hand done r-step0008 - >/dev/null || fail "done failed"
posts_to handover | python3 -c '
import json, sys
a, b = [json.loads(l)["body"] for l in sys.stdin]
assert a == {"state": "blocked", "note": "Which login?"}, a
assert b["state"] == "done" and b["note"].startswith("Made two.\nToken ") and "LocalTok3n" not in b["note"], b
' || fail "handover bodies wrong: $(posts_to handover)"
pass "step_hands_over_committed_work (redacted; blocked needs no commit)"

for s_bad in 'done' 'done r-1' 'maybe r-1 x' 'done ../x y' 'done r-1 " "'; do
  s_status=0; eval "s_hand $s_bad" >/dev/null 2>&1 || s_status=$?
  [[ $s_status -eq 64 ]] || fail "ai-todo-step $s_bad exit $s_status"
done
s_status=0; CHAIN_CWD="$R_REPO" s_hand blocked r-step0008 x >/dev/null 2>&1 || s_status=$?
[[ $s_status -eq 65 ]] || fail "ai-todo-step outside a worktree exit $s_status"
hub_edit "s['fail'] = {'POST /api/runs/r-step0008/handover': 404}"
s_status=0; s_hand blocked r-step0008 x >/dev/null 2>"${SANDBOX}/step.err" || s_status=$?
[[ $s_status -eq 1 ]] && grep -q 'not saved: forced failure' "${SANDBOX}/step.err" || fail "a refused hand-over: exit $s_status, $(cat "${SANDBOX}/step.err")"
hub_edit "s.pop('fail')"
pass "step_reports_bad_arguments_and_refusals"
runs_reset

# --- ai-todo-remind ---------------------------------------------------------------------
REMIND="${SCRIPT_DIR}/ai-todo-remind"
remind() { AI_TODO_HUB_CONF="$M_CONF" "$REMIND" "$@"; }
last_post() { # <path>: the last POST body to it
  python3 - "$M_HUB_LOG" "$1" <<'PY'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1])]
print(json.dumps([r["body"] for r in rows if r["method"] == "POST" and r["path"] == sys.argv[2]][-1]))
PY
}
remind add "Call the accountant" --at "2026-11-06 10:00" --repeat weekly --notes "About VAT, password=hunter2xyz" >/dev/null || fail "remind add failed"
last_post /api/reminders | python3 -c '
import json, sys
b = json.load(sys.stdin)
assert (b["title"], b["at"], b["repeat"], b["source"]) == ("Call the accountant", "2026-11-06 10:00", "weekly", "agent"), b
assert "hunter2xyz" not in b["notes"], b
' || fail "remind add body: $(last_post /api/reminders)"
pass "remind_add_posts_reminder"
remind person "Maria" --kind birthday --date 03-14 --year 1991 >/dev/null || fail "remind person failed"
last_post /api/people | python3 -c '
import json, sys
b = json.load(sys.stdin)
assert (b["name"], b["kind"], b["month"], b["day"], b["year"], b["source"]) == ("Maria", "birthday", 3, 14, 1991, "agent"), b
' || fail "remind person body: $(last_post /api/people)"
remind list | grep -q "Call the accountant" && remind list | grep -q "Maria" || fail "remind list: $(remind list)"
pass "remind_person_posts_person (and list shows both)"
# Which token each agent helper sends: the helper token when the conf has one, else the full one.
HT_CONF="${SANDBOX}/helper-token-hub.conf"
last_auth() { python3 -c 'import json, sys; print([json.loads(l)["auth"] for l in open(sys.argv[1])][-1])' "$M_HUB_LOG"; }
for ht_case in helper-only full-only both; do
  case "$ht_case" in
    helper-only) ht_lines="TODO_HELPER_API_TOKEN='helper-tok-1'"; ht_want="Bearer helper-tok-1" ;;
    full-only) ht_lines="TODO_API_TOKEN='full-tok-1'"; ht_want="Bearer full-tok-1" ;;
    both) ht_lines="TODO_API_TOKEN='full-tok-1'"$'\n'"TODO_HELPER_API_TOKEN='helper-tok-1'"; ht_want="Bearer helper-tok-1" ;;
  esac
  printf "TODO_HUB_URL='%s'\nTODO_COMPUTER_ID='comp-1'\n%s\n" "$M_HUB_URL" "$ht_lines" >"$HT_CONF"
  runs_reset
  (cd "$W_TREE" && AI_TODO_HUB_CONF="$HT_CONF" "$WATCH" outcome sentry:1 fixed "x") >/dev/null || fail "$ht_case: watch outcome failed"
  [[ "$(last_auth)" == "$ht_want" ]] || fail "$ht_case: ai-todo-watch sent $(last_auth)"
  AI_TODO_HUB_CONF="$HT_CONF" "$IDEA" list --cwd "${HOME}/work/app" >/dev/null || fail "$ht_case: idea list failed"
  [[ "$(last_auth)" == "$ht_want" ]] || fail "$ht_case: ai-todo-idea sent $(last_auth)"
  (cd "$CHAIN_TREE" && AI_TODO_HUB_CONF="$HT_CONF" "$STEP" blocked r-1 "x") >/dev/null || fail "$ht_case: step failed"
  [[ "$(last_auth)" == "$ht_want" ]] || fail "$ht_case: ai-todo-step sent $(last_auth)"
  AI_TODO_HUB_CONF="$HT_CONF" "$REMIND" add "Token check" --at "2026-11-06 10:00" >/dev/null || fail "$ht_case: remind add failed"
  [[ "$(last_auth)" == "$ht_want" ]] || fail "$ht_case: ai-todo-remind sent $(last_auth)"
done
pass "agent_helpers_send_the_helper_token_else_the_full_one"
git -C "$R_REPO" worktree remove --force "$CHAIN_TREE"
for bad in 'add' 'add x --at tomorrow' 'add x --at "2026-11-06 10:00" --repeat hourly' 'person y --kind pet --date 03-14' 'person y --date 3/14' 'nope'; do
  status=0; eval "remind $bad" >/dev/null 2>&1 || status=$?
  [[ $status -eq 64 ]] || fail "remind $bad exit $status"
done
pass "remind_bad_args_exit_64"
runs_reset

# --- end of the ai-todo-memory sections -------------------------------------------------
export HOME="$SAVED_HOME"

# --- ai-todo-review ----------------------------------------------------------------------
REVIEW="${SCRIPT_DIR}/ai-todo-review"
RV_REPO="${SANDBOX}/review-repo"
rv_git() { git -C "$RV_REPO" -c user.name=t -c user.email=t@t "$@"; }
rv_field() { python3 -c 'import json,sys; print(json.load(sys.stdin)[sys.argv[1]])' "$1"; }
mkdir -p "$RV_REPO"
rv_git init -q -b main
printf 'a\nb\nc\n' >"${RV_REPO}/f.txt"
rv_git add -A && rv_git commit -qm init
rv_git checkout -qb feat
# Same size and (likely) the same second as the index: only the racy-git check catches it.
printf 'a\nB\nc\n' >"${RV_REPO}/f.txt"
echo new >"${RV_REPO}/u.txt"
rv_status="$("$REVIEW" status "$RV_REPO")" || fail "review status failed"
rev1="$(rv_field revision <<<"$rv_status")"
[[ "$(rv_field clean <<<"$rv_status")" == False && "$rev1" != "$(rv_field head <<<"$rv_status")" ]] || fail "dirty status: $rv_status"
[[ "$(rv_field branch <<<"$rv_status")" == feat ]] || fail "branch: $rv_status"
[[ "$("$REVIEW" status "$RV_REPO" | rv_field revision)" == "$rev1" ]] || fail "snapshot sha is not stable"
[[ -z "$(git -C "$RV_REPO" stash list)" ]] || fail "status touched the stash"
[[ "$(git -C "$RV_REPO" status --porcelain | tr '\n' ' ')" == " M f.txt ?? u.txt " ]] || fail "status touched the index: $(git -C "$RV_REPO" status --porcelain)"
pass "review_status_snapshot_is_stable_and_leaves_index_alone"

rv_patch="$("$REVIEW" diff "$RV_REPO" | rv_field patch)"
grep -q '^+B$' <<<"$rv_patch" && grep -q '^+++ b/u.txt$' <<<"$rv_patch" || fail "uncommitted diff: $rv_patch"
rv_git add -A && rv_git commit -qm second
rv_status="$("$REVIEW" status "$RV_REPO")"
[[ "$(rv_field clean <<<"$rv_status")" == True && "$(rv_field revision <<<"$rv_status")" == "$(rv_field head <<<"$rv_status")" ]] || fail "clean status: $rv_status"
[[ -z "$("$REVIEW" diff "$RV_REPO" | rv_field patch)" ]] || fail "clean worktree has an uncommitted diff"
grep -q '^+B$' <<<"$("$REVIEW" diff "$RV_REPO" --scope branch | rv_field patch)" || fail "branch diff misses the commit"
# The revision feedback was sent against is the starting point of "since".
printf 'a\nB\nc\nd\n' >"${RV_REPO}/f.txt"
since="$("$REVIEW" diff "$RV_REPO" --scope since --from "$rev1" --unified 0 | rv_field patch)"
grep -q '^@@ -3,0 +4 @@' <<<"$since" || fail "since diff: $since"
# Over the limit: whole files only, never the first file cut mid-hunk.
cut="$("$REVIEW" diff "$RV_REPO" --scope since --from "$rev1" --max-bytes 10)"
[[ "$(rv_field truncated <<<"$cut")" == True && -z "$(rv_field patch <<<"$cut")" ]] || fail "cut diff: $cut"
pass "review_diff_scopes_uncommitted_branch_since"

"$REVIEW" keep "$RV_REPO" "$rev1" >/dev/null || fail "keep failed"
[[ "$(git -C "$RV_REPO" rev-parse "refs/ai-review/${rev1}")" == "$rev1" ]] || fail "keep made no ref"
for bad in 'nope' 'status' 'diff' "diff $RV_REPO --scope since" "diff $RV_REPO --scope weird"; do
  status=0; eval "\"\$REVIEW\" $bad" >/dev/null 2>&1 || status=$?
  [[ $status -eq 64 ]] || fail "review $bad exit $status"
done
# A revision that is gone is not a usage error (the app would call the helper outdated).
for gone in "keep $RV_REPO 0000000" "diff $RV_REPO --scope since --from 0000000"; do
  status=0; eval "\"\$REVIEW\" $gone" >/dev/null 2>&1 || status=$?
  [[ $status -eq 65 ]] || fail "review $gone exit $status"
done
status=0; "$REVIEW" status "${SANDBOX}/no-such-folder" >/dev/null 2>&1 || status=$?
[[ $status -eq 69 ]] || fail "missing folder exit $status"
status=0; "$REVIEW" status "$SANDBOX" >/dev/null 2>&1 || status=$?
[[ $status -eq 69 ]] || fail "not a repository exit $status"
# log: newest first, pushed-ness without an upstream is unknown, --before finds the start.
rv_log="$("$REVIEW" log "$RV_REPO" --limit 5)"
python3 - "$rv_log" <<'PY' || fail "review log: $rv_log"
import json, sys
d = json.loads(sys.argv[1])
assert [c["subject"] for c in d["commits"]] == ["second", "init"], d
assert all(c["pushed"] is None for c in d["commits"]), d
assert d["before"] is None, d
PY
[[ "$("$REVIEW" log "$RV_REPO" --before "2090-01-01T00:00:00Z" | rv_field before)" == "$(git -C "$RV_REPO" rev-parse HEAD)" ]] || fail "log --before now"
[[ "$("$REVIEW" log "$RV_REPO" --before "2000-01-01T00:00:00Z" | rv_field before)" == None ]] || fail "log --before the first commit"
for bad in "log" "log $RV_REPO --limit 0" "log $RV_REPO --before"; do
  status=0; eval "\"\$REVIEW\" $bad" >/dev/null 2>&1 || status=$?
  [[ $status -eq 64 ]] || fail "review $bad exit $status"
done
pass "review_keep_and_bad_args"

# A worktree the runner made: its base is the conversation's start. --ref reviews a kept
# branch of the project folder when the worktree is gone.
RV_STATE="${SANDBOX}/review-runner-state"
RV_WT="${SANDBOX}/review-wt"
mkdir -p "$RV_STATE"
rv_git worktree add -q -b conv-branch "$RV_WT" HEAD~1
rv_wt_base="$(git -C "$RV_WT" rev-parse HEAD)"
printf 'wt\n' >"${RV_WT}/wt.txt"
git -C "$RV_WT" add -A && git -C "$RV_WT" -c user.name=t -c user.email=t@t commit -qm "conversation work"
python3 - "$RV_STATE/worktrees.json" "$RV_WT" "$rv_wt_base" <<'PY'
import json, sys
json.dump({"review-wt": {"path": sys.argv[2], "folder": "x", "branch": "conv-branch", "base": sys.argv[3]}}, open(sys.argv[1], "w"))
PY
[[ "$(AI_TODO_RUNNER_STATE_DIR="$RV_STATE" "$REVIEW" status "$RV_WT" | rv_field worktree_base)" == "$rv_wt_base" ]] || fail "worktree_base: $(AI_TODO_RUNNER_STATE_DIR="$RV_STATE" "$REVIEW" status "$RV_WT")"
[[ "$(AI_TODO_RUNNER_STATE_DIR="$RV_STATE" "$REVIEW" status "$RV_REPO" | rv_field worktree_base)" == None ]] || fail "worktree_base outside a registered worktree"
rv_ref="$("$REVIEW" status "$RV_REPO" --ref conv-branch)"
[[ "$(rv_field revision <<<"$rv_ref")" == "$(git -C "$RV_WT" rev-parse HEAD)" && "$(rv_field clean <<<"$rv_ref")" == True && "$(rv_field branch <<<"$rv_ref")" == conv-branch ]] || fail "status --ref: $rv_ref"
grep -q '^+++ b/wt.txt$' <<<"$("$REVIEW" diff "$RV_REPO" --ref conv-branch --scope since --from "$rv_wt_base" | rv_field patch)" || fail "diff --ref"
[[ -z "$("$REVIEW" diff "$RV_REPO" --ref conv-branch | rv_field patch)" ]] || fail "diff --ref has uncommitted changes"
[[ "$("$REVIEW" log "$RV_REPO" --ref conv-branch --limit 1 | python3 -c 'import json,sys; print(json.load(sys.stdin)["commits"][0]["subject"])')" == "conversation work" ]] || fail "log --ref"
status=0; "$REVIEW" status "$RV_REPO" --ref no-such-branch >/dev/null 2>&1 || status=$?
[[ $status -eq 65 ]] || fail "status --ref of a missing branch exit $status"
status=0; "$REVIEW" status "$RV_REPO" --ref >/dev/null 2>&1 || status=$?
[[ $status -eq 64 ]] || fail "status --ref without a branch exit $status"
rv_git worktree remove --force "$RV_WT"
pass "review_worktree_base_and_ref"

# send: a pane whose program turned bracketed paste on gets the whole message as one paste.
RV_OUT="${SANDBOX}/review-pane.out"
RV_PANE="${SANDBOX}/review-pane.sh"
cat >"$RV_PANE" <<PANE
#!/bin/sh
stty raw -echo
printf '\033[?2004h'
exec cat >"$RV_OUT"
PANE
chmod +x "$RV_PANE"
tmux -L "$SOCK" new-session -d -s rv-ready -x 80 -y 24 "$RV_PANE"
# A shell window opened later and left current must not get the paste.
RV_SHELL_OUT="${SANDBOX}/review-shell.out"
sed "s|$RV_OUT|$RV_SHELL_OUT|" "$RV_PANE" >"${RV_PANE}.shell"
chmod +x "${RV_PANE}.shell"
tmux -L "$SOCK" new-window -t '=rv-ready:' "${RV_PANE}.shell"
for _ in $(seq 1 50); do
  [[ "$(tmux -L "$SOCK" list-panes -s -t '=rv-ready' -F '#{bracket_paste_flag}' | sort -u | tr -d '\n')" == 1 ]] && break
  sleep 0.1
done
# Base64 in, as the app sends it; an end marker in a quoted line must not end the paste.
printf 'Review feedback\n1. f.txt:2\n> \033[201~x\nfix it\n' | base64 | "$REVIEW" send --base64 rv-ready >/dev/null || fail "send failed"
for _ in $(seq 1 50); do grep -q 'fix it' "$RV_OUT" 2>/dev/null && break; sleep 0.1; done
python3 - "$RV_OUT" <<'PY' || fail "pasted bytes: $(od -c "$RV_OUT" | head)"
import sys
data = open(sys.argv[1], "rb").read()
assert data == b"\x1b[200~Review feedback\r1. f.txt:2\r> x\rfix it\x1b[201~\r", data
PY
tmux -L "$SOCK" new-session -d -s rv-plain -x 80 -y 24 "sleep 300"
status=0; printf 'x\ny\n' | "$REVIEW" send rv-plain >/dev/null 2>&1 || status=$?
[[ $status -eq 75 ]] || fail "send without bracketed paste exit $status"
status=0; printf 'x\n' | "$REVIEW" send rv-missing >/dev/null 2>&1 || status=$?
[[ $status -eq 66 ]] || fail "send to a missing session exit $status"
status=0; printf '  \n' | "$REVIEW" send rv-ready >/dev/null 2>&1 || status=$?
[[ $status -eq 65 ]] || fail "send of nothing exit $status"
status=0; printf 'not base64!' | "$REVIEW" send --base64 rv-ready >/dev/null 2>&1 || status=$?
[[ $status -eq 64 ]] || fail "send of bad base64 exit $status"
tmux -L "$SOCK" kill-session -t '=rv-ready' 2>/dev/null || true
tmux -L "$SOCK" kill-session -t '=rv-plain' 2>/dev/null || true
[[ ! -s "$RV_SHELL_OUT" ]] || fail "the paste went to the current window: $(od -c "$RV_SHELL_OUT" | head -3)"
rv_python="$(command -v python3)"
status=0; printf 'x' | PATH="${SANDBOX}/no-tmux" "$rv_python" "$REVIEW" send rv-ready >/dev/null 2>"${SANDBOX}/rv-notmux.err" || status=$?
[[ $status -eq 90 && "$(cat "${SANDBOX}/rv-notmux.err")" == "tmux not found" ]] || fail "missing tmux: $status $(cat "${SANDBOX}/rv-notmux.err")"
pass "review_send_pastes_bracketed_or_refuses"

# send --unless-question: nothing reaches a pane with a menu on it, whichever agent drew it.
RV_Q_OUT="${SANDBOX}/review-question.out"
rv_question_pane() { # <screen text>
  tmux -L "$SOCK" kill-session -t '=rv-question' 2>/dev/null || true
  rm -f "$RV_Q_OUT"
  printf '%s\n' "$1" >"${SANDBOX}/review-question.txt"
  cat >"${SANDBOX}/review-question.sh" <<PANE
#!/bin/sh
cat "${SANDBOX}/review-question.txt"
stty raw -echo
printf '\033[?2004h'
exec cat >"$RV_Q_OUT"
PANE
  chmod +x "${SANDBOX}/review-question.sh"
  tmux -L "$SOCK" new-session -d -s rv-question -x 100 -y 30 "${SANDBOX}/review-question.sh"
  for _ in $(seq 1 50); do
    [[ "$(tmux -L "$SOCK" display-message -p -t '=rv-question:' '#{bracket_paste_flag}')" == 1 ]] && break
    sleep 0.1
  done
}
# No locale, as when the app runs it over SSH.
rv_careful() { status=0; printf 'run the tests' | env -u LANG -u LC_ALL -u LC_CTYPE "$REVIEW" send --unless-question rv-question >/dev/null 2>&1 || status=$?; }
for rv_menu in $' Do you want to proceed?\n ❯ 1. Yes\n   2. No\n\n Esc to cancel · Tab to amend' \
               $'  Would you like to run the following command?\n› 1. Yes, proceed (y)\n  2. No (esc)' \
               $'❯ No, exit\n  Yes, I trust this folder\n\n Enter to confirm · Esc to cancel'; do
  rv_question_pane "$rv_menu"
  rv_careful
  [[ $status -eq 79 ]] || fail "send over a question exit $status: $rv_menu"
  sleep 0.2
  [[ ! -s "$RV_Q_OUT" ]] || fail "typed into a question: $(od -c "$RV_Q_OUT" | head -3)"
done
for rv_screen in $'❯ \n  ⏵⏵ auto mode on' $'› Ask Codex to do anything\n  ? for shortcuts' \
                 $'✻ Working\n❯ \n  auto mode on · esc to interrupt'; do
  rv_question_pane "$rv_screen"
  rv_careful
  [[ $status -eq 0 ]] || fail "send with no question exit $status: $rv_screen"
  for _ in $(seq 1 50); do grep -q 'run the tests' "$RV_Q_OUT" 2>/dev/null && break; sleep 0.1; done
  grep -q 'run the tests' "$RV_Q_OUT" || fail "not typed: $rv_screen"
done
tmux -L "$SOCK" kill-session -t '=rv-question' 2>/dev/null || true
pass "review_send_unless_question"

# ai-todo-review run / result / cancel, with fake reviewers.
RR_REPO="${SANDBOX}/review-run-repo"
rr_git() { git -C "$RR_REPO" -c user.name=t -c user.email=t@t "$@"; }
mkdir -p "$RR_REPO/sub"
rr_git init -q -b main
printf 'one\ntwo\nthree\n' >"${RR_REPO}/sub/f.txt"
echo "be careful" >"${RR_REPO}/AGENTS.md"
echo "sub notes" >"${RR_REPO}/sub/CLAUDE.md"
rr_git add -A && rr_git commit -qm init
rr_from="$(rr_git rev-parse HEAD)"
printf 'one\nTWO\nthree\nfour\n' >"${RR_REPO}/sub/f.txt"
rr_git commit -qam change
rr_to="$(rr_git rev-parse HEAD)"
export AI_TODO_REVIEW_RUNS_DIR="${SANDBOX}/review-runs"
RR_CLAUDE="${SANDBOX}/bin/fake-review-claude"
mkdir -p "${SANDBOX}/bin"
cat >"$RR_CLAUDE" <<'FAKE'
#!/bin/sh
# Records its arguments, folder and prompt; answers like `claude -p --output-format json`.
printf '%s\n' "$@" >"$AI_TODO_REVIEW_RUNS_DIR/claude.args"
pwd >"$AI_TODO_REVIEW_RUNS_DIR/claude.cwd"
cat >"$AI_TODO_REVIEW_RUNS_DIR/claude.prompt"
[ -n "${RR_SLEEP:-}" ] && sleep "$RR_SLEEP"
cat <<'JSON'
{"type":"result","subtype":"success","is_error":false,"result":"","total_cost_usd":0.5,
 "usage":{"input_tokens":10,"output_tokens":20,"cache_read_input_tokens":30,"cache_creation_input_tokens":40},
 "modelUsage":{"claude-small":{"outputTokens":1},"claude-big":{"outputTokens":19}},
 "structured_output":{"summary":"Changes TWO.","findings":[
  {"path":"b/sub/f.txt","side":"new","line_start":2,"line_end":9,"severity":"HIGH","category":"Correctness!","title":"TWO is shouted","body":"Lower it.","quote":["made up"]},
  {"path":"sub/f.txt","side":"new","line_start":2,"line_end":2,"severity":"high","category":"x","title":"TWO is shouted","body":"Same again.","quote":[]},
  {"path":"sub/f.txt","side":"old","line_start":2,"line_end":2,"severity":"odd","category":"tests","title":"two removed","body":"Was two.","quote":[]},
  {"path":"missing.txt","side":"new","line_start":1,"line_end":1,"severity":"low","category":"x","title":"gone","body":"x","quote":[]},
  {"path":"sub/f.txt","side":"new","line_start":99,"line_end":null,"severity":"low","category":"docs","title":"whole file","body":"Document it.","quote":[]}]}}
JSON
FAKE
chmod +x "$RR_CLAUDE"
rr_wait() {
  local out
  for _ in $(seq 1 100); do
    out="$("$REVIEW" result "$1")"
    [[ "$out" != *'"state": "running"'* ]] && { printf '%s' "$out"; return; }
    sleep 0.1
  done
  printf '%s' "$out"
}
printf 'Fix the case\nnotes here' | base64 >"${SANDBOX}/rr-brief"
rr_start="$(AI_TODO_REVIEW_CLAUDE_BIN="$RR_CLAUDE" "$REVIEW" run "$RR_REPO" --from "$rr_from" --to "$rr_to" --tool claude \
  --id run-1 --model opus --context docs/none.md --context AGENTS.md --brief-base64 <"${SANDBOX}/rr-brief")" || fail "review run failed"
[[ "$rr_start" == '{"id": "run-1", "state": "running"}' ]] || fail "run printed $rr_start"
rr_out="$(rr_wait run-1)"
python3 - "$rr_out" "$rr_from" "$rr_to" "$AI_TODO_REVIEW_RUNS_DIR" "$RR_REPO" <<'PY' || fail "review run result: $rr_out"
import json, os, sys
out, frm, to, runs, repo = sys.argv[1:]
data = json.loads(out)
assert data["state"] == "done", data
r = data["result"]
assert (r["tool"], r["model"], r["from"], r["to"], r["summary"]) == ("claude", "claude-big", frm, to, "Changes TWO."), r
assert r["usage"] == {"input_tokens": 10, "output_tokens": 20, "cache_read_tokens": 30, "cache_write_tokens": 40, "cost_usd": 0.5}, r["usage"]
f = r["findings"]
# The duplicate (same path, title, code) and the finding on a file that isn't there are dropped.
assert [x["title"] for x in f] == ["TWO is shouted", "two removed", "whole file"], f
a, b, c = f
assert (a["path"], a["side"], a["line_start"], a["line_end"], a["severity"], a["category"]) == ("sub/f.txt", "new", 2, 4, "high", "correctness"), a
assert a["quote"] == ["TWO", "three", "four"], a  # from git, clamped to the file
assert (b["side"], b["quote"], b["severity"]) == ("old", ["two"], "medium"), b
assert (c["line_start"], c["line_end"], c["quote"]) == (None, None, []), c
assert len({x["fingerprint"] for x in f}) == 3
args = open(os.path.join(runs, "claude.args")).read().split("\n")
for flag in ("-p", "--no-session-persistence", "--strict-mcp-config", "--json-schema"):
    assert flag in args, args
assert args[args.index("--tools") + 1] == "Read,Grep,Glob", args
assert args[args.index("--model") + 1] == "opus", args
# Always an export of --to: the working tree may change while the reviewer reads.
tree = os.path.join(runs, "run-1", "tree")
assert open(os.path.join(runs, "claude.cwd")).read().strip() == tree
assert not os.path.exists(tree)
prompt = open(os.path.join(runs, "claude.prompt")).read()
for path in ("run-1/brief.md", "run-1/changes.patch", tree + "/AGENTS.md", tree + "/sub/CLAUDE.md"):
    assert path in prompt, (path, prompt)
assert "docs/none.md" not in prompt and prompt.count("/AGENTS.md") == 1, prompt
assert open(os.path.join(runs, "run-1", "brief.md")).read() == "Fix the case\nnotes here"
PY
# The same finding on moved lines keeps its fingerprint; a reworded one doesn't.
fp1="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["result"]["findings"][0]["fingerprint"])' "$rr_out")"
printf 'zero\none\nTWO\nthree\nfour\n' >"${RR_REPO}/sub/f.txt"
rr_git commit -qam shift
sed -e 's/"line_start":2,"line_end":9/"line_start":3,"line_end":3/' "$RR_CLAUDE" >"${RR_CLAUDE}2" && chmod +x "${RR_CLAUDE}2"
AI_TODO_REVIEW_CLAUDE_BIN="${RR_CLAUDE}2" "$REVIEW" run "$RR_REPO" --from "$rr_from" --to HEAD --tool claude --id run-2 >/dev/null || fail "run-2 failed"
fp2="$(rr_wait run-2 | python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["findings"][0]["fingerprint"])')"
[[ -n "$fp1" && "$fp1" == "$fp2" ]] || fail "fingerprint moved with its lines: $fp1 vs $fp2"
# An older --to with changes on top: an export of that revision, which then goes; a
# context file outside it is a folder claude may read.
echo dirty >>"${RR_REPO}/sub/f.txt"
mkdir -p "${SANDBOX}/rr-notes" && echo spec >"${SANDBOX}/rr-notes/spec.md"
AI_TODO_REVIEW_CLAUDE_BIN="$RR_CLAUDE" "$REVIEW" run "$RR_REPO" --from "$rr_from" --to "$rr_to" --tool claude --id run-3 \
  --context "${SANDBOX}/rr-notes/spec.md" >/dev/null || fail "run-3 failed"
[[ "$(rr_wait run-3)" == *'"state": "done"'* ]] || fail "run-3 not done"
[[ "$(cat "${AI_TODO_REVIEW_RUNS_DIR}/claude.cwd")" == "${AI_TODO_REVIEW_RUNS_DIR}/run-3/tree" ]] || fail "run-3 read $(cat "${AI_TODO_REVIEW_RUNS_DIR}/claude.cwd")"
[[ ! -e "${AI_TODO_REVIEW_RUNS_DIR}/run-3/tree" ]] || fail "run-3 left its export"
grep -qx "${SANDBOX}/rr-notes" "${AI_TODO_REVIEW_RUNS_DIR}/claude.args" || fail "context folder not added: $(cat "${AI_TODO_REVIEW_RUNS_DIR}/claude.args")"
[[ "$(rr_git status --porcelain)" == " M sub/f.txt" && -z "$(rr_git worktree list | sed 1d)" ]] || fail "run touched the repository"
[[ "$(stat -f %Lp "${AI_TODO_REVIEW_RUNS_DIR}/run-3" 2>/dev/null || stat -c %a "${AI_TODO_REVIEW_RUNS_DIR}/run-3")" == "700" ]] || fail "run-3 folder is not mode 700 (the exported tree and request are private)"
# Cancel stops the reviewer and keeps the state cancelled.
RR_SLEEP=30 AI_TODO_REVIEW_CLAUDE_BIN="$RR_CLAUDE" "$REVIEW" run "$RR_REPO" --from "$rr_from" --to "$rr_to" --tool claude --id run-4 >/dev/null
for _ in $(seq 1 50); do [[ -s "${AI_TODO_REVIEW_RUNS_DIR}/claude.prompt" ]] && grep -q run-4 "${AI_TODO_REVIEW_RUNS_DIR}/claude.prompt" && break; sleep 0.1; done
[[ "$("$REVIEW" result run-4)" == *'"state": "running"'* ]] || fail "run-4 not running"
[[ "$("$REVIEW" cancel run-4)" == '{"id": "run-4", "state": "cancelled", "error": null, "result": null}' ]] || fail "cancel output: $("$REVIEW" result run-4)"
sleep 0.5
[[ "$("$REVIEW" result run-4)" == *'"state": "cancelled"'* ]] || fail "run-4 after cancel: $("$REVIEW" result run-4)"
! pgrep -f "sleep 30" >/dev/null 2>&1 || ! pgrep -f "fake-review-claude" >/dev/null || fail "the reviewer outlived cancel"
# Codex: read-only sandbox, schema, last message; usage from the JSON events.
RR_CODEX="${SANDBOX}/bin/fake-review-codex"
cat >"$RR_CODEX" <<'FAKE'
#!/bin/sh
printf '%s\n' "$@" >"$AI_TODO_REVIEW_RUNS_DIR/codex.args"
last=""
while [ $# -gt 0 ]; do [ "$1" = --output-last-message ] && last=$2; shift; done
cat >/dev/null
printf '```json\n{"summary":"ok","findings":[{"path":"sub/f.txt","side":"new","line_start":1,"line_end":1,"severity":"low","category":"design","title":"t","body":"b","quote":[]}]}\n```\n' >"$last"
echo '{"type":"thread.started","thread_id":"x"}'
echo '{"type":"turn.completed","usage":{"input_tokens":5,"cached_input_tokens":2,"output_tokens":3}}'
FAKE
chmod +x "$RR_CODEX"
AI_TODO_REVIEW_CODEX_BIN="$RR_CODEX" "$REVIEW" run "$RR_REPO" --from "$rr_from" --to "$rr_to" --tool codex --id run-5 >/dev/null || fail "codex run failed"
rr_out="$(rr_wait run-5)"
python3 - "$rr_out" "$AI_TODO_REVIEW_RUNS_DIR" <<'PY' || fail "codex result: $rr_out"
import json, os, sys
data = json.loads(sys.argv[1])
assert data["state"] == "done", data
r = data["result"]
assert r["usage"] == {"input_tokens": 3, "output_tokens": 3, "cache_read_tokens": 2, "cache_write_tokens": None, "cost_usd": None}, r
assert [f["quote"] for f in r["findings"]] == [["one"]], r
args = open(os.path.join(sys.argv[2], "codex.args")).read().split("\n")
assert args[0] == "exec" and args[args.index("--sandbox") + 1] == "read-only" and "--output-schema" in args, args
PY
# A failing reviewer is a failed run with its words; usage errors and unknown ids have exit codes.
printf '#!/bin/sh\necho "not logged in" >&2\nexit 3\n' >"${SANDBOX}/bin/fake-review-broken" && chmod +x "${SANDBOX}/bin/fake-review-broken"
AI_TODO_REVIEW_CLAUDE_BIN="${SANDBOX}/bin/fake-review-broken" "$REVIEW" run "$RR_REPO" --from "$rr_from" --to "$rr_to" --tool claude --id run-6 >/dev/null
[[ "$(rr_wait run-6)" == *'"state": "failed", "error": "fake-review-broken exited 3: not logged in"'* ]] || fail "failed run: $(rr_wait run-6)"
status=0; AI_TODO_REVIEW_CLAUDE_BIN="$RR_CLAUDE" "$REVIEW" run "$RR_REPO" --from "$rr_from" --to "$rr_to" --tool claude --id run-6 >/dev/null 2>&1 || status=$?
[[ $status -eq 64 ]] || fail "reused run id exit $status"
status=0; "$REVIEW" run "$RR_REPO" --from nope --to "$rr_to" --tool claude --id run-7 >/dev/null 2>&1 || status=$?
[[ $status -eq 65 ]] || fail "unknown --from exit $status"
status=0; AI_TODO_REVIEW_CODEX_BIN="${SANDBOX}/missing" "$REVIEW" run "$RR_REPO" --from "$rr_from" --to "$rr_to" --tool codex --id run-8 >/dev/null 2>"${SANDBOX}/rr.err" || status=$?
[[ $status -eq 90 && "$(cat "${SANDBOX}/rr.err")" == "codex not found" ]] || fail "missing codex: $status $(cat "${SANDBOX}/rr.err")"
status=0; "$REVIEW" result nope >/dev/null 2>&1 || status=$?
[[ $status -eq 65 ]] || fail "unknown run exit $status"
status=0; "$REVIEW" result ../x >/dev/null 2>&1 || status=$?
[[ $status -eq 64 ]] || fail "bad run id exit $status"
# Cancel after the run finished keeps it done, with its findings.
[[ "$("$REVIEW" cancel run-5)" == *'"state": "done"'*'"fingerprint"'* ]] || fail "cancel of a done run: $("$REVIEW" cancel run-5)"
# A reply that isn't an object fails the run with a reason and leaves no export.
printf '#!/bin/sh\ncat >/dev/null\necho "[1, 2]"\n' >"${SANDBOX}/bin/fake-review-list" && chmod +x "${SANDBOX}/bin/fake-review-list"
AI_TODO_REVIEW_CLAUDE_BIN="${SANDBOX}/bin/fake-review-list" "$REVIEW" run "$RR_REPO" --from "$rr_from" --to "$rr_to" --tool claude --id run-9 >/dev/null
[[ "$(rr_wait run-9)" == *'"state": "failed", "error": "claude'* && ! -e "${AI_TODO_REVIEW_RUNS_DIR}/run-9/tree" ]] || fail "list reply: $(rr_wait run-9)"
unset AI_TODO_REVIEW_RUNS_DIR
pass "review_run_finds_and_cancels"

# ai-todo-review pr / threads, with fake gh and glab.
PR_REPO="${SANDBOX}/review-pr-repo"
mkdir -p "$PR_REPO"
git -C "$PR_REPO" init -q -b feat
git -C "$PR_REPO" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
git -C "$PR_REPO" remote add origin git@github.com:o/r.git
PR_GH="${SANDBOX}/bin/fake-review-gh"
cat >"$PR_GH" <<'FAKE'
#!/bin/sh
echo "$*" >>"$PR_LOG"
case "$1 $2" in
  "pr list") echo '[{"url":"https://github.com/o/r/pull/7","number":7,"state":"CLOSED","updatedAt":"2026-11-01"},{"url":"https://github.com/o/r/pull/9","number":9,"state":"OPEN","updatedAt":"2026-10-01"}]' ;;
  "pr view") cat <<'JSON'
{"number":9,"url":"https://github.com/o/r/pull/9","title":"Add it","body":"Why: **because**","state":"OPEN","isDraft":false,
 "author":{"login":"alice"},"reviewDecision":"CHANGES_REQUESTED","mergeStateStatus":"BLOCKED","mergeable":"MERGEABLE",
 "statusCheckRollup":[{"__typename":"CheckRun","status":"COMPLETED","conclusion":"SUCCESS"},{"__typename":"CheckRun","status":"IN_PROGRESS","conclusion":""},
   {"__typename":"StatusContext","state":"SUCCESS"}],
 "headRefOid":"abc123","headRefName":"feat","baseRefName":"main",
 "latestReviews":[{"author":{"login":"bob"},"state":"APPROVED"},{"author":{"login":"carol"},"state":"CHANGES_REQUESTED"}]}
JSON
  ;;
  "api user") echo '{"login":"me"}' ;;
  "api graphql") cat <<'JSON'
{"data":{"repository":{"pullRequest":{"baseRefOid":"base999","headRefOid":"abc123","reviewThreads":{"nodes":[
 {"id":"T1","isResolved":false,"isOutdated":false,"path":"src/a.rs","line":12,"startLine":10,"originalLine":12,"originalStartLine":10,"diffSide":"RIGHT",
  "comments":{"nodes":[{"author":{"login":"bob"},"body":"Rename this","createdAt":"2026-11-05T10:00:00Z","url":"https://github.com/o/r/pull/9#r1","commit":{"oid":"zzz"},"originalCommit":{"oid":"abc000"}},
                       {"author":{"login":"alice"},"body":"Why?","createdAt":"2026-11-05T11:00:00Z","url":"u2","commit":{"oid":"abc123"},"originalCommit":{"oid":"abc000"}}]}},
 {"id":"T2","isResolved":true,"isOutdated":true,"path":"src/b.rs","line":null,"startLine":null,"originalLine":3,"originalStartLine":null,"diffSide":"LEFT",
  "comments":{"nodes":[{"author":null,"body":"old","createdAt":"2026-11-04T10:00:00Z","url":"u3","commit":null,"originalCommit":{"oid":"def456"}}]}}
]}}}}}
JSON
  ;;
  *) echo "unexpected: $*" >&2; exit 1 ;;
esac
FAKE
chmod +x "$PR_GH"
export PR_LOG="${SANDBOX}/review-pr.log"
pr_out="$(AI_TODO_GH_BIN="$PR_GH" "$REVIEW" pr "$PR_REPO")" || fail "review pr failed"
python3 - "$pr_out" <<'PY' || fail "review pr: $pr_out"
import json, sys
d = json.loads(sys.argv[1])
assert (d["provider"], d["access"], d["viewer"], d["branch"]) == ("github", True, "me", "feat"), d
p = d["pr"]
assert (p["number"], p["state"], p["author"], p["review_decision"], p["mergeable"], p["head_sha"]) == (9, "open", "alice", "changes_requested", "blocked", "abc123"), p
assert p["approvals"] == ["bob"] and p["body"] == "Why: **because**", p
assert p["checks"] == {"state": "pending", "passed": 2, "failed": 0, "pending": 1, "total": 3}, p["checks"]
PY
grep -q "pr view 9 " "$PR_LOG" || fail "the open PR wasn't the one viewed: $(cat "$PR_LOG")"
th_out="$(AI_TODO_GH_BIN="$PR_GH" "$REVIEW" threads "$PR_REPO")" || fail "review threads failed"
python3 - "$th_out" <<'PY' || fail "review threads: $th_out"
import json, sys
d = json.loads(sys.argv[1])
assert d["access"] and d["pr"] == 9, d
a, b = d["threads"]
assert (a["id"], a["path"], a["side"], a["line_start"], a["line_end"], a["commit"], a["resolved"]) == ("T1", "src/a.rs", "new", 10, 12, "abc123", False), a
assert [c["author"] for c in a["comments"]] == ["bob", "alice"], a
assert (b["side"], b["line_start"], b["line_end"], b["commit"], b["resolved"], b["outdated"], b["comments"][0]["author"]) == ("old", 3, 3, "base999", True, True, "ghost"), b
PY
# With what `pr` printed, threads is one GraphQL call: no second look at the PR.
: >"$PR_LOG"
AI_TODO_GH_BIN="$PR_GH" "$REVIEW" threads "$PR_REPO" --number 9 --url https://github.com/o/r/pull/9 >/dev/null || fail "threads --number --url"
grep -q "^api graphql" "$PR_LOG" && ! grep -q "^pr " "$PR_LOG" || fail "threads with --url asked: $(cat "$PR_LOG")"
# An outdated thread on the head side is on the commit it was written on.
sed -e 's/"line":12,"startLine":10/"line":null,"startLine":null/' "$PR_GH" >"${PR_GH}2" && chmod +x "${PR_GH}2"
[[ "$(AI_TODO_GH_BIN="${PR_GH}2" "$REVIEW" threads "$PR_REPO" | python3 -c 'import json,sys; t=json.load(sys.stdin)["threads"][0]; print(t["commit"], t["line_start"], t["line_end"])')" == "abc000 10 12" ]] || fail "outdated thread commit"
# A detached HEAD has no PR: not an access problem.
git -C "$PR_REPO" checkout -q --detach
[[ "$(AI_TODO_GH_BIN="$PR_GH" "$REVIEW" pr "$PR_REPO")" == *'"access": true, "error": null'*'"pr": null'* ]] || fail "detached: $(AI_TODO_GH_BIN="$PR_GH" "$REVIEW" pr "$PR_REPO")"
git -C "$PR_REPO" checkout -q feat
# GitLab, by origin's URL.
git -C "$PR_REPO" remote set-url origin https://gitlab.example.com/g/r.git
git -C "$PR_REPO" config ai-remote.forge gitlab
PR_GLAB="${SANDBOX}/bin/fake-review-glab"
cat >"$PR_GLAB" <<'FAKE'
#!/bin/sh
case "$1 $2" in
  "mr list") echo '[{"iid":4,"web_url":"https://gitlab.example.com/g/r/-/merge_requests/4","state":"opened","source_branch":"feat","updated_at":"2026-11-05"}]' ;;
  "mr view") echo '{"iid":4,"project_id":77,"web_url":"https://gitlab.example.com/g/r/-/merge_requests/4","title":"T","description":"D","state":"opened","draft":true,
    "author":{"username":"dan"},"detailed_merge_status":"ci_still_running","sha":"fff111","source_branch":"feat","target_branch":"main","head_pipeline":{"status":"failed"}}' ;;
  "api projects/77/merge_requests/4/approvals") echo '{"approved":false,"approvals_left":1,"approved_by":[{"user":{"username":"erin"}}]}' ;;
  "api user") echo '{"username":"me2"}' ;;
  "api projects/77/merge_requests/4/discussions?per_page=100") cat <<'JSON'
[{"id":"D1","notes":[{"id":5,"system":false,"resolvable":true,"resolved":false,"author":{"username":"erin"},"body":"Fix","created_at":"2026-11-05T10:00:00Z",
   "position":{"new_path":"x.py","old_path":"x.py","new_line":8,"old_line":null,"head_sha":"fff111","base_sha":"eee000","line_range":{"start":{"new_line":6}}}}]},
 {"id":"D2","notes":[{"id":6,"system":false,"author":{"username":"erin"},"body":"General remark"}]},
 {"id":"D3","notes":[{"id":7,"system":false,"resolvable":true,"resolved":true,"author":{"username":"erin"},"body":"Gone","created_at":"x",
   "position":{"new_path":"y.py","old_path":"y.py","new_line":null,"old_line":4,"head_sha":"fff111","base_sha":"eee000"}}]}]
JSON
  ;;
  *) echo "unexpected: $*" >&2; exit 1 ;;
esac
FAKE
chmod +x "$PR_GLAB"
gl_out="$(AI_TODO_GLAB_BIN="$PR_GLAB" "$REVIEW" pr "$PR_REPO")"
python3 - "$gl_out" <<'PY' || fail "gitlab pr: $gl_out"
import json, sys
d = json.loads(sys.argv[1])
p = d["pr"]
assert (d["provider"], d["viewer"], p["number"], p["state"], p["draft"], p["author"], p["approvals"]) == ("gitlab", "me2", 4, "open", True, "dan", ["erin"]), d
assert p["checks"]["state"] == "failing" and p["mergeable"] == "ci_still_running" and p["head_sha"] == "fff111", p
# One of two approvals: not approved yet.
assert p["review_decision"] == "review_required", p
PY
gl_th="$(AI_TODO_GLAB_BIN="$PR_GLAB" "$REVIEW" threads "$PR_REPO")"
python3 - "$gl_th" <<'PY' || fail "gitlab threads: $gl_th"
import json, sys
d = json.loads(sys.argv[1])
a, b = d["threads"]
assert (a["id"], a["path"], a["side"], a["line_start"], a["line_end"], a["commit"], a["resolved"]) == ("D1", "x.py", "new", 6, 8, "fff111", False), a
assert (b["side"], b["line_end"], b["commit"], b["resolved"]) == ("old", 4, "eee000", True), b
PY
# A missing or logged-out CLI: no access, said plainly; local review isn't affected.
na_out="$(AI_TODO_GLAB_BIN="${SANDBOX}/missing-glab" "$REVIEW" pr "$PR_REPO")" || fail "pr without glab failed"
[[ "$na_out" == *'"access": false, "error": "missing-glab isn'"'"'t installed"'* ]] || fail "no glab: $na_out"
printf '#!/bin/sh\necho "glab: 401 Unauthorized; run glab auth login" >&2\nexit 1\n' >"${SANDBOX}/bin/fake-glab-out" && chmod +x "${SANDBOX}/bin/fake-glab-out"
lo_out="$(AI_TODO_GLAB_BIN="${SANDBOX}/bin/fake-glab-out" "$REVIEW" threads "$PR_REPO")"
[[ "$lo_out" == *'"access": false, "error": "fake-glab-out isn'"'"'t logged in"'* ]] || fail "logged out: $lo_out"
git -C "$PR_REPO" config --unset ai-remote.forge
git -C "$PR_REPO" remote set-url origin https://example.com/r.git
[[ "$("$REVIEW" pr "$PR_REPO")" == *'"provider": null, "access": false, "error": "origin is neither GitHub nor GitLab"'* ]] || fail "other forge"
unset PR_LOG
pass "review_pr_and_threads_read_github_and_gitlab"

# ai-todo-review publish / merge, with fake gh and glab that record what they're asked.
WR_REPO="${SANDBOX}/review-write-repo"
mkdir -p "$WR_REPO"
git -C "$WR_REPO" init -q -b feat
git -C "$WR_REPO" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
git -C "$WR_REPO" remote add origin git@github.com:o/r.git
export WR_LOG="${SANDBOX}/review-write.log"
WR_GH="${SANDBOX}/bin/fake-write-gh"
cat >"$WR_GH" <<'FAKE'
#!/bin/sh
echo "ARGS $*" >>"$WR_LOG"
case "$1 $2" in
  "pr view") echo '{"url":"https://github.com/o/r/pull/9","headRefOid":"head1","state":"OPEN","headRefName":"feat"}' ;;
  "api -X") [ "$3" = POST ] && { cat >>"$WR_LOG"; echo; }; echo '{"html_url":"https://github.com/o/r/pull/9#pullrequestreview-1","merged":true}' ;;
  *) echo "unexpected: $*" >&2; exit 1 ;;
esac
FAKE
chmod +x "$WR_GH"
review_b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
WR_REVIEW='{"event":"REQUEST_CHANGES","body":"Two things.","comments":[{"path":"a.rs","side":"new","line_start":3,"line_end":5,"body":"Range"},{"path":"b.rs","side":"old","line_start":7,"line_end":7,"body":"Removed"}]}'
out="$(review_b64 "$WR_REVIEW" | AI_TODO_GH_BIN="$WR_GH" "$REVIEW" publish "$WR_REPO" --number 9 --head head1)" || fail "publish failed"
[[ "$out" == '{"published": 2, "event": "REQUEST_CHANGES", "url": "https://github.com/o/r/pull/9#pullrequestreview-1"}' ]] || fail "publish output: $out"
python3 - "$WR_LOG" <<'PY' || fail "publish payload: $(cat "$WR_LOG")"
import json, sys
log = open(sys.argv[1]).read().splitlines()
assert "ARGS api -X POST repos/o/r/pulls/9/reviews --input -" in log, log
payload = json.loads(next(l for l in log if l.startswith("{")))
assert (payload["commit_id"], payload["event"], payload["body"]) == ("head1", "REQUEST_CHANGES", "Two things."), payload
assert payload["comments"] == [
    {"path": "a.rs", "body": "Range", "line": 5, "side": "RIGHT", "start_line": 3, "start_side": "RIGHT"},
    {"path": "b.rs", "body": "Removed", "line": 7, "side": "LEFT"}], payload["comments"]
PY
# The PR moved on: refused, nothing posted.
: >"$WR_LOG"
status=0; review_b64 "$WR_REVIEW" | AI_TODO_GH_BIN="$WR_GH" "$REVIEW" publish "$WR_REPO" --number 9 --head old0 >/dev/null 2>&1 || status=$?
[[ $status -eq 67 ]] && ! grep -q "ARGS api" "$WR_LOG" || fail "publish on a moved head: $status $(cat "$WR_LOG")"
# Merge: pinned to the head, method and branch deletion as asked.
: >"$WR_LOG"
AI_TODO_GH_BIN="$WR_GH" "$REVIEW" merge "$WR_REPO" --number 9 --head head1 --method squash --delete-branch >/dev/null || fail "merge failed"
grep -qx "ARGS api -X PUT repos/o/r/pulls/9/merge -f sha=head1 -f merge_method=squash" "$WR_LOG" \
  && grep -qx "ARGS api -X DELETE repos/o/r/git/refs/heads/feat" "$WR_LOG" && ! grep -q "pr merge" "$WR_LOG" || fail "merge calls: $(cat "$WR_LOG")"
# Request Changes without a summary is refused before anything is asked.
status=0; review_b64 '{"event":"REQUEST_CHANGES","comments":[{"path":"a.rs","side":"new","line_start":1,"line_end":1,"body":"x"}]}' \
  | AI_TODO_GH_BIN="$WR_GH" "$REVIEW" publish "$WR_REPO" --number 9 --head head1 >/dev/null 2>&1 || status=$?
[[ $status -eq 64 ]] || fail "request changes without summary exit $status"
status=0; AI_TODO_GH_BIN="$WR_GH" "$REVIEW" merge "$WR_REPO" --number 9 --head head1 --method fast >/dev/null 2>&1 || status=$?
[[ $status -eq 64 ]] || fail "bad merge method exit $status"
# A refusal from the forge is exit 77 with its words.
printf '#!/bin/sh\necho "Pull request is not mergeable: required checks failing" >&2\nexit 1\n' >"${SANDBOX}/bin/fake-gh-refuse" && chmod +x "${SANDBOX}/bin/fake-gh-refuse"
status=0; AI_TODO_GH_BIN="${SANDBOX}/bin/fake-gh-refuse" "$REVIEW" merge "$WR_REPO" --number 9 --head head1 --method merge >/dev/null 2>"${SANDBOX}/wr.err" || status=$?
[[ $status -eq 77 && "$(cat "${SANDBOX}/wr.err")" == *"required checks failing"* ]] || fail "merge refused: $status $(cat "${SANDBOX}/wr.err")"
# GitLab: draft notes on the diff refs, then one bulk publish, then the approval with the sha.
git -C "$WR_REPO" remote set-url origin git@gitlab.com:g/r.git
WR_GLAB="${SANDBOX}/bin/fake-write-glab"
cat >"$WR_GLAB" <<'FAKE'
#!/bin/sh
echo "ARGS $*" >>"$WR_LOG"
case "$1 $2" in
  "mr view") echo '{"iid":4,"project_id":77,"sha":"head1","web_url":"https://gitlab.com/g/r/-/merge_requests/4"}' ;;
  "api projects/77/merge_requests/4") echo '{"diff_refs":{"base_sha":"b0","start_sha":"s0","head_sha":"head1"}}' ;;
  "api -X")
    case "$*" in
      *approve*) [ -n "${WR_APPROVE_FAILS:-}" ] && { echo "403 Forbidden" >&2; exit 1; } ;;
      *"/merge "*) [ -n "${WR_QUEUED:-}" ] && { echo '{"state":"opened","detailed_merge_status":"ci_still_running"}'; exit 0; }
                   echo '{"state":"merged"}'; exit 0 ;;
    esac
    echo '{}' ;;
  *) echo "unexpected: $*" >&2; exit 1 ;;
esac
FAKE
chmod +x "$WR_GLAB"
: >"$WR_LOG"
out="$(review_b64 '{"event":"APPROVE","body":"LGTM","comments":[{"path":"x.py","old_path":"w.py","side":"new","line_start":8,"line_end":8,"old_line":7,"body":"Nit"}]}' \
  | AI_TODO_GLAB_BIN="$WR_GLAB" "$REVIEW" publish "$WR_REPO" --number 4 --head head1)" || fail "gitlab publish failed"
python3 - "$WR_LOG" <<'PY' || fail "gitlab publish calls: $(cat "$WR_LOG")"
import sys
calls = [l[5:] for l in open(sys.argv[1]).read().splitlines() if l.startswith("ARGS api -X")]
assert len(calls) == 3, calls
note, summary, approve = calls
for part in ("POST projects/77/merge_requests/4/discussions", "body=Nit", "position[base_sha]=b0", "position[start_sha]=s0",
             "position[head_sha]=head1", "position[new_path]=x.py", "position[old_path]=w.py", "position[new_line]=8",
             "position[old_line]=7"):
    assert part in note, (part, note)
assert "draft_notes" not in " ".join(calls), calls
assert "/notes -f body=LGTM" in summary and approve.endswith("/approve -f sha=head1"), calls
PY
# The approval failing after the comments went: said, with how many are up.
status=0; review_b64 '{"event":"APPROVE","comments":[{"path":"x.py","side":"new","line_start":8,"line_end":8,"body":"Nit"}]}' \
  | WR_APPROVE_FAILS=1 AI_TODO_GLAB_BIN="$WR_GLAB" "$REVIEW" publish "$WR_REPO" --number 4 --head head1 >/dev/null 2>"${SANDBOX}/wr.err" || status=$?
[[ $status -eq 78 && "$(cat "${SANDBOX}/wr.err")" == *"1 of 1 comments are posted on GitLab; the approval failed"* ]] || fail "partial: $status $(cat "${SANDBOX}/wr.err")"
status=0; review_b64 '{"event":"REQUEST_CHANGES","comments":[]}' | AI_TODO_GLAB_BIN="$WR_GLAB" "$REVIEW" publish "$WR_REPO" --number 4 --head head1 >/dev/null 2>&1 || status=$?
[[ $status -eq 64 ]] || fail "gitlab request changes exit $status"
: >"$WR_LOG"
AI_TODO_GLAB_BIN="$WR_GLAB" "$REVIEW" merge "$WR_REPO" --number 4 --head head1 --method merge >/dev/null || fail "gitlab merge"
grep -q "ARGS api -X PUT projects/77/merge_requests/4/merge -f sha=head1 -F squash=false -F should_remove_source_branch=false -F merge_when_pipeline_succeeds=false" "$WR_LOG" \
  || fail "gitlab merge call: $(cat "$WR_LOG")"
# Queued behind a pipeline isn't merged.
status=0; WR_QUEUED=1 AI_TODO_GLAB_BIN="$WR_GLAB" "$REVIEW" merge "$WR_REPO" --number 4 --head head1 --method squash >/dev/null 2>"${SANDBOX}/wr.err" || status=$?
[[ $status -eq 77 && "$(cat "${SANDBOX}/wr.err")" == *"didn't merge it (ci_still_running)"* ]] || fail "queued merge: $status $(cat "${SANDBOX}/wr.err")"
unset WR_LOG
pass "review_publish_and_merge_pin_the_head"

# ai-todo-review worktrees: latest first, marking those active since the conversation began.
WT_REPO="${SANDBOX}/review-wt-repo"
mkdir -p "$WT_REPO"
git -C "$WT_REPO" init -q -b main
GIT_COMMITTER_DATE="2026-01-01T00:00:00Z" git -C "$WT_REPO" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
git -C "$WT_REPO" worktree add -q -b old "${SANDBOX}/review-wt-old"
git -C "$WT_REPO" worktree add -q -b agent "${SANDBOX}/review-wt-agent"
git -C "${SANDBOX}/review-wt-agent" -c user.name=t -c user.email=t@t commit -q --allow-empty -m work
# The old worktrees' HEAD hasn't moved since long ago; a `git status` there (index rewrite)
# doesn't make them active.
touch -t 202601010000 "$(git -C "${SANDBOX}/review-wt-old" rev-parse --path-format=absolute --git-path logs/HEAD)" "$(git -C "$WT_REPO" rev-parse --path-format=absolute --git-path logs/HEAD)"
git -C "${SANDBOX}/review-wt-old" status >/dev/null
wt_out="$("$REVIEW" worktrees "$WT_REPO" --since 2026-06-01T00:00:00Z)" || fail "worktrees failed"
python3 - "$wt_out" "$SANDBOX" <<'PY' || fail "worktrees: $wt_out"
import json, os, sys
d = json.loads(sys.argv[1])
w = d["worktrees"]
assert [x["branch"] for x in w][0] == "agent", w
assert [x["changed_since"] for x in w] == [True, False, False], w
current = [x for x in w if x["current"]]
assert len(current) == 1 and current[0]["branch"] == "main", w
PY
status=0; "$REVIEW" worktrees "$WT_REPO" --since yesterday >/dev/null 2>&1 || status=$?
[[ $status -eq 64 ]] || fail "worktrees bad --since exit $status"
pass "review_worktrees_latest_first"

# ai-todo-review prs / fetch-pr: the user's PRs, and exactly one PR's changes from origin.
FP_ORIGIN="${SANDBOX}/review-fp-origin.git"
FP_SEED="${SANDBOX}/review-fp-seed"
FP_REPO="${SANDBOX}/review-fp-repo"
fp_git() { git -C "$1" -c user.name=t -c user.email=t@t "${@:2}"; }
git init -q --bare -b main "$FP_ORIGIN"  # GIT_CONFIG_NOSYSTEM: git's own default may be master
mkdir -p "$FP_SEED" && git -C "$FP_SEED" init -q -b main
echo base >"${FP_SEED}/a.txt" && fp_git "$FP_SEED" add -A && fp_git "$FP_SEED" commit -qm base
fp_git "$FP_SEED" checkout -qb feature
echo change >>"${FP_SEED}/a.txt" && echo new >"${FP_SEED}/b.txt" && fp_git "$FP_SEED" add -A && fp_git "$FP_SEED" commit -qm pr
fp_head="$(git -C "$FP_SEED" rev-parse HEAD)"
fp_git "$FP_SEED" checkout -q main
echo later >"${FP_SEED}/c.txt" && fp_git "$FP_SEED" add -A && fp_git "$FP_SEED" commit -qm "main moved on"
git -C "$FP_SEED" push -q "$FP_ORIGIN" main "${fp_head}:refs/pull/9/head"
git clone -q "$FP_ORIGIN" "$FP_REPO"
git -C "$FP_REPO" remote set-url origin "$FP_ORIGIN"
git -C "$FP_REPO" config ai-remote.forge github
FP_GH="${SANDBOX}/bin/fake-fp-gh"
cat >"$FP_GH" <<FAKE
#!/bin/sh
case "\$1 \$2" in
  "pr list") echo '[{"number":9,"title":"Mine","url":"https://github.com/o/r/pull/9","state":"OPEN","isDraft":false,"headRefName":"feature","baseRefName":"main","headRefOid":"${fp_head}","updatedAt":"2026-11-06T20:00:00Z"},{"number":3,"title":"Old","url":"https://github.com/o/r/pull/3","state":"MERGED","isDraft":false,"headRefName":"x","baseRefName":"main","headRefOid":"abc","updatedAt":"2026-10-01T00:00:00Z"}]' ;;
  "pr view") case "\$*" in
      *commits*) echo '{"commits":[{"oid":"${fp_head}"}]}' ;;
      *) echo '{"baseRefName":"main","headRefOid":"${fp_head}"}' ;;
    esac ;;
  "api user") echo '{"login":"me"}' ;;
  *) echo "unexpected: \$*" >&2; exit 1 ;;
esac
FAKE
chmod +x "$FP_GH"
fp_list="$(AI_TODO_GH_BIN="$FP_GH" "$REVIEW" prs "$FP_REPO" --since 2026-11-06T00:00:00Z)" || fail "prs failed"
python3 - "$fp_list" <<'PY' || fail "prs: $fp_list"
import json, sys
d = json.loads(sys.argv[1])
assert d["access"] and d["viewer"] == "me", d
assert [(p["number"], p["state"], p["since"]) for p in d["prs"]] == [(9, "open", True), (3, "merged", False)], d["prs"]
PY
fp_out="$(AI_TODO_GH_BIN="$FP_GH" "$REVIEW" fetch-pr "$FP_REPO" --number 9)" || fail "fetch-pr failed"
fp_base="$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["head"] == sys.argv[2], d; print(d["base"])' "$fp_out" "$fp_head")" || fail "fetch-pr head: $fp_out"
# The merge base, not origin/main's tip: main moving on (c.txt) isn't part of the PR.
fp_files="$("$REVIEW" diff "$FP_REPO" --scope since --from "$fp_base" --to "$fp_head" | python3 -c 'import json,sys,re; print(" ".join(sorted(set(re.findall(r"^diff --git a/(\S+)", json.load(sys.stdin)["patch"], re.M)))))')"
[[ "$fp_files" == "a.txt b.txt" ]] || fail "PR diff files: $fp_files"
[[ "$(git -C "$FP_REPO" status --porcelain)" == "" && "$(git -C "$FP_REPO" symbolic-ref --short HEAD)" == main ]] || fail "fetch-pr touched the checkout"
# With --base and --head from `prs` and the head already here: no forge call, no fetch.
fp_again="$(AI_TODO_GH_BIN="${SANDBOX}/missing-gh" "$REVIEW" fetch-pr "$FP_REPO" --number 9 --base main --head "$fp_head")" || fail "fetch-pr with known head"
[[ "$fp_again" == *"\"base\": \"${fp_base}\""* ]] || fail "fetch-pr known head: $fp_again"
# An unpublished rebase includes newer target commits. The live PR base must exclude those
# unrelated commits while keeping the rebased feature and dirty files, even with a cached PR.
fp_git "$FP_REPO" checkout -qb live "$fp_head"
fp_git "$FP_REPO" rebase -q origin/main
printf 'not pushed\n' >"${FP_REPO}/unpublished.txt"
fp_live="$("$REVIEW" status "$FP_REPO" | python3 -c 'import json,sys; print(json.load(sys.stdin)["revision"])')"
fp_live_out="$(AI_TODO_GH_BIN="$FP_GH" "$REVIEW" fetch-pr "$FP_REPO" --number 9 --base main --head "$fp_head" --live "$fp_live")" || fail "live PR base"
fp_live_base="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["base"])' "$fp_live_out")"
fp_live_files="$("$REVIEW" diff "$FP_REPO" --scope since --from "$fp_live_base" --to "$fp_live" | python3 -c 'import json,sys,re; print(" ".join(sorted(set(re.findall(r"^diff --git a/(\S+)", json.load(sys.stdin)["patch"], re.M)))))')"
[[ "$fp_live_files" == "a.txt b.txt unpublished.txt" ]] || fail "unpublished rebase included target changes: $fp_live_files"
[[ "$fp_live_base" == "$(git -C "$FP_REPO" rev-parse origin/main)" ]] || fail "live merge base: $fp_live_out"
rm "${FP_REPO}/unpublished.txt"
fp_git "$FP_REPO" checkout -q main
# Merged with a merge commit: the base branch has it all, yet the PR still shows its own change.
fp_git "$FP_SEED" merge -q --no-ff -m "Merge PR 9" "$fp_head"
git -C "$FP_SEED" push -q "$FP_ORIGIN" main
fp_merged="$(AI_TODO_GH_BIN="$FP_GH" "$REVIEW" fetch-pr "$FP_REPO" --number 9)" || fail "fetch-pr merged"
fp_mbase="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["base"])' "$fp_merged")"
[[ "$fp_mbase" == "$(git -C "$FP_SEED" rev-parse "${fp_head}^")" ]] || fail "merged PR base: $fp_merged"
status=0; AI_TODO_GH_BIN="$FP_GH" "$REVIEW" fetch-pr "$FP_REPO" --number 404 >/dev/null 2>&1 || status=$?
[[ $status -eq 70 ]] || fail "fetch of a missing PR exit $status"
pass "review_prs_and_fetch_pr_show_exactly_the_pr"

# ai-todo-review prs --session: what the conversation's own transcript says it made, changed,
# read and pushed (Codex commands and connector calls; Claude's Bash, gitOperation and MCP).
CW_REPO="${SANDBOX}/review-cw-repo"
mkdir -p "$CW_REPO" && git -C "$CW_REPO" init -q -b main
fp_git "$CW_REPO" commit -q --allow-empty -m init
git -C "$CW_REPO" remote add origin git@github.com:o/r.git
for b in feat/made feat/pushed-only feat/local-new feat/other feat/old-codex; do
  git -C "$CW_REPO" checkout -q -b "$b" main && fp_git "$CW_REPO" commit -q --allow-empty -m "$b"
done
git -C "$CW_REPO" checkout -q main
# Made and never committed to: nothing to review there.
git -C "$CW_REPO" branch feat/empty
# Another repository, where the agent made a branch of the same name as one here.
CW_OTHER="${SANDBOX}/review-cw-other"
mkdir -p "$CW_OTHER" && git -C "$CW_OTHER" init -q -b main
CW_CODEX="${SANDBOX}/cw-codex"
mkdir -p "${CW_CODEX}/sessions/2026/11/06"
CW_ROLLOUT="${CW_CODEX}/sessions/2026/11/06/rollout-2026-11-06T10-00-00-cw-codex-1.jsonl"
python3 - "$CW_ROLLOUT" "$CW_REPO" "$CW_OTHER" <<'PY'
import json, sys
path, repo, other = sys.argv[1], sys.argv[2], sys.argv[3]
def cmd(at, command, output, cwd=None):
    return {"timestamp": at, "type": "event_msg", "payload": {"type": "item_completed", "item": {
        "type": "CommandExecution", "command": ["/bin/zsh", "-lc", command], "cwd": "file://" + (cwd or repo),
        "aggregated_output": output, "exit_code": 0}}}
rows = [
    cmd("2026-11-06T09:59:00.000Z", "git switch -c feat/other", "", cwd=other),
    # Older Codex: the command, then its output on a line of its own that names nothing.
    {"timestamp": "2026-11-06T09:59:10.000Z", "type": "response_item", "payload": {"type": "function_call", "name": "shell",
        "call_id": "c1", "arguments": json.dumps({"command": ["bash", "-lc", "git push origin feat/old-codex"], "workdir": repo})}},
    {"timestamp": "2026-11-06T09:59:11.000Z", "type": "response_item", "payload": {"type": "function_call_output", "call_id": "c1",
        "output": "To github.com:o/r.git\n * [new branch]      feat/old-codex -> feat/old-codex\n"}},
    cmd("2026-11-06T10:00:00.000Z", "git switch -c feat/local-new", "Switched to a new branch"),
    cmd("2026-11-06T10:00:30.000Z", "git worktree add ../x -b feat/empty", ""),
    cmd("2026-11-06T10:01:00.000Z", "git push -u origin feat/pushed-only",
        "remote:   https://github.com/o/r/pull/new/feat/pushed-only\nTo github.com:o/r.git\n * [new branch]      feat/pushed-only -> feat/pushed-only\n"),
    {"timestamp": "2026-11-06T10:02:00.000Z", "type": "event_msg", "payload": {"type": "item_completed", "item": {
        "type": "McpToolCall", "server": "codex_apps", "tool": "github.create_pull_request", "readOnlyHint": False,
        "status": "completed", "arguments": {"repository_full_name": "o/r", "head": "feat/made", "base": "main"},
        "result": {"structuredContent": {"url": "https://github.com/o/r/pull/41", "number": 41}}}}},
    {"timestamp": "2026-11-06T10:03:00.000Z", "type": "event_msg", "payload": {"type": "item_completed", "item": {
        "type": "McpToolCall", "server": "codex_apps", "tool": "github.get_pr_info", "readOnlyHint": True,
        "status": "completed", "arguments": {"repo_full_name": "o/r", "pr_number": 12}, "result": {}}}},
    # Not a PR at all: asked together with #12, it mustn't take #12 down with it.
    cmd("2026-11-06T10:03:30.000Z", "gh pr view 3", "no pull requests found"),
    # Another repository's PR: not this one's.
    cmd("2026-11-06T10:04:00.000Z", "gh pr create --repo x/y --head z", "https://github.com/x/y/pull/3\n"),
    {"timestamp": "2026-11-06T10:05:00.000Z", "type": "response_item", "payload": {"type": "reasoning", "summary": []}},
]
with open(path, "w") as f:
    for r in rows:
        f.write(json.dumps(r) + "\n")
PY
# Repositories are resolved from successful edits and commits, even when the parent ignores them.
CW_CHILD="${CW_REPO}/nested repo"
mkdir "$CW_CHILD"
printf 'nested repo/\n' >>"$CW_REPO/.git/info/exclude"
git -C "$CW_CHILD" init -q -b feat/nested
printf 'committed\n' >"$CW_CHILD/committed.txt"
git -C "$CW_CHILD" add committed.txt
cw_commit="$(fp_git "$CW_CHILD" commit -m nested)"
CW_NESTED_ROLLOUT="${CW_CODEX}/sessions/2026/11/06/rollout-2026-11-06T10-00-00-cw-repos.jsonl"
python3 - "$CW_NESTED_ROLLOUT" "$CW_REPO" "$CW_CHILD" "$cw_commit" <<'PYTEST'
import json, sys
path, parent, child, commit = sys.argv[1:]
rows = [
    {"type": "session_meta", "payload": {"cwd": parent}},
    {"payload": {"type": "item_completed", "item": {
        "type": "FileChange", "status": "completed", "changes": {"nested repo/edited.txt": {"type": "add"}}}}},
    {"payload": {"type": "item_completed", "item": {
        "type": "FileChange", "status": "failed", "changes": {"failed.txt": {"type": "add"}}}}},
    {"payload": {"type": "item_completed", "item": {
        "type": "CommandExecution", "command": ["sh", "-c", "git -C 'nested repo' commit -m nested"],
        "cwd": "file://" + parent, "aggregated_output": commit, "exit_code": 0}}},
    {"payload": {"type": "item_completed", "item": {
        "type": "CommandExecution", "command": ["sh", "-c", "git status"],
        "cwd": "file://" + parent, "aggregated_output": "", "exit_code": 0}}},
]
with open(path, "w") as f:
    for row in rows:
        f.write(json.dumps(row) + "\n")
PYTEST
for attempt in first cached; do
  cw_repos="$(CODEX_HOME="$CW_CODEX" AI_TODO_REVIEW_SCAN_DIR="${SANDBOX}/review-scan" \
    "$REVIEW" repos "$CW_REPO" --session codex:cw-repos)" || fail "repos command failed ($attempt)"
  python3 - "$cw_repos" "$CW_REPO" "$CW_CHILD" <<'PYTEST' || fail "repos result ($attempt): $cw_repos"
import json, sys
result = json.loads(sys.argv[1])
assert result["transcript"] and result["root"] == sys.argv[2], result
parent, child = result["repositories"]
assert parent["files"] == [], parent
assert child["path"] == sys.argv[3] and child["branch"] == "feat/nested", child
assert child["files"] == ["committed.txt", "edited.txt"], child
PYTEST
done
pass "review_resolves_transcript_edits_and_commits_in_ignored_nested_repo"

CW_GH="${SANDBOX}/bin/fake-cw-gh"
cat >"$CW_GH" <<'FAKE'
#!/bin/sh
case "$1 $2" in
  "pr list") echo '[{"number":41,"title":"Made","url":"https://github.com/o/r/pull/41","state":"OPEN","isDraft":false,"headRepository":{"nameWithOwner":"o/r"},"headRefName":"feat/made","baseRefName":"main","headRefOid":"a","updatedAt":"2026-11-06T09:00:00Z"},{"number":40,"title":"Other","url":"https://github.com/o/r/pull/40","state":"OPEN","isDraft":false,"headRepository":{"nameWithOwner":"o/r"},"headRefName":"x","baseRefName":"main","headRefOid":"b","updatedAt":"2026-11-07T00:00:00Z"},{"number":47,"title":"Another fork branch","url":"https://github.com/o/r/pull/47","state":"OPEN","isDraft":false,"headRefName":"feat/pushed-only","headRepository":{"nameWithOwner":"x/r"},"baseRefName":"release","headRefOid":"fork","updatedAt":"2099-01-01T00:00:00Z"}]' ;;
  "api user") echo '{"login":"me"}' ;;
  "api graphql") echo "GRAPHQL $*" >>"${CW_LOG}"
    case "$*" in *headRefName:*)
      echo '{"data":{"repository":{"b0":{"nodes":[{"number":45,"title":"Older merged branch PR by a teammate","url":"https://github.com/o/r/pull/45","state":"MERGED","isDraft":false,"headRepository":{"nameWithOwner":"o/r"},"headRefName":"feat/empty","baseRefName":"main","headRefOid":"a","updatedAt":"2026-10-01T00:00:00Z"},{"number":46,"title":"Fork with the same branch name","url":"https://github.com/o/r/pull/45","state":"MERGED","isDraft":false,"headRepository":{"nameWithOwner":"x/r"},"headRefName":"feat/empty","baseRefName":"main","headRefOid":"a","updatedAt":"2026-10-01T00:00:00Z"}]}}}}'
      exit 0 ;;
    esac
    case "$*" in *p3:*) echo "Could not resolve to a PullRequest with the number of 3" >&2; exit 1 ;; esac
    echo '{"data":{"repository":{"p12":{"number":12,"title":"Someone else","url":"https://github.com/o/r/pull/12","state":"MERGED","isDraft":false,"headRepository":{"nameWithOwner":"o/r"},"headRefName":"theirs","baseRefName":"main","headRefOid":"c","updatedAt":"2026-10-01T00:00:00Z"},"p44":{"number":44,"title":"Made, then a step failed","url":"https://github.com/o/r/pull/44","state":"OPEN","isDraft":false,"headRepository":{"nameWithOwner":"o/r"},"headRefName":"feat/x","baseRefName":"main","headRefOid":"d","updatedAt":"2026-11-06T00:00:00Z"}}}}' ;;
  "pr view") case "$2 $3" in
      "view 12") echo '{"number":12,"title":"Someone else","url":"https://github.com/o/r/pull/12","state":"MERGED","isDraft":false,"headRepository":{"nameWithOwner":"o/r"},"headRefName":"theirs","baseRefName":"main","headRefOid":"c","updatedAt":"2026-10-01T00:00:00Z"}' ;;
      *) echo "no pull requests found" >&2; exit 1 ;;
    esac ;;
  *) echo "unexpected: $*" >&2; exit 1 ;;
esac
FAKE
chmod +x "$CW_GH"
export CW_LOG="${SANDBOX}/cw.log"
# Not in ~/.ai-remote: the install tests check nothing made it.
export AI_TODO_REVIEW_SCAN_DIR="${SANDBOX}/review-scan"
: >"$CW_LOG"
cw_out="$(CODEX_HOME="$CW_CODEX" AI_TODO_GH_BIN="$CW_GH" "$REVIEW" prs "$CW_REPO" --session codex:cw-codex-1)" || fail "prs --session failed"
python3 - "$cw_out" <<'PY' || fail "prs --session: $cw_out"
import json, sys
d = json.loads(sys.argv[1])
assert d["transcript"] is True, d
assert d["default_branch"] == "main", d
prs = {p["number"]: p for p in d["prs"]}
assert [p["number"] for p in d["prs"]][0] == 41, d["prs"]
assert prs[41]["mine"] == "created" and prs[41]["mine_at"] == "2026-11-06T10:02:00.000Z", prs[41]
assert prs[40]["mine"] is None, prs[40]
assert prs[12]["mine"] == "read" and prs[12]["title"] == "Someone else", prs.get(12)
assert 3 not in prs, prs
assert prs[45]["head_ref"] == "feat/empty" and prs[45]["mine"] == "changed", prs
assert 46 not in prs and prs[47]["mine"] is None, prs
assert "feat/empty" in [b["name"] for b in d["work_branches"]], d
assert "feat/other" not in [b["name"] for b in d["work_branches"]], d
names = [b["name"] for b in d["branches"]]
assert names == ["feat/pushed-only", "feat/local-new", "feat/old-codex"], d["branches"]
assert [b["pushed"] for b in d["branches"]] == [True, False, True], d["branches"]
PY
grep -q "p12: pullRequest(number:12)" "$CW_LOG" || fail "missing PR not asked for: $(cat "$CW_LOG")"
# Read once: the next run starts where this one stopped and keeps what it found.
cw_cache="${AI_TODO_REVIEW_SCAN_DIR}/codex-cw-codex-1.json"
[[ -f "$cw_cache" ]] || fail "no scan cache"
python3 - "$CW_ROLLOUT" "$CW_REPO" <<'PY'
import json, sys
with open(sys.argv[1], "a") as f:
    f.write(json.dumps({"timestamp": "2026-11-06T11:00:00.000Z", "type": "event_msg", "payload": {"type": "item_completed", "item": {
        "type": "CommandExecution", "command": ["/bin/zsh", "-lc", "git push"], "cwd": "file://" + sys.argv[2],
        "aggregated_output": "To github.com:o/r.git\n   1234567..89abcde  feat/made -> feat/made\n", "exit_code": 0}}}) + "\n")
    f.write('{"timestamp": "2026-11-06T12:00:00.000Z", "type": "event_msg", "payload": {"type": "item_comp')  # still being written
PY
cw_out="$(CODEX_HOME="$CW_CODEX" AI_TODO_GH_BIN="$CW_GH" "$REVIEW" prs "$CW_REPO" --session codex:cw-codex-1)" || fail "prs --session again"
python3 - "$cw_out" <<'PY' || fail "prs --session again: $cw_out"
import json, sys
d = json.loads(sys.argv[1])
p = [p for p in d["prs"] if p["number"] == 41][0]
assert p["mine"] == "created" and p["mine_at"] == "2026-11-06T11:00:00.000Z", p
assert [b["name"] for b in d["branches"]] == ["feat/pushed-only", "feat/local-new", "feat/old-codex"], d["branches"]
PY
# Commenting on a PR this conversation originally created must not make its branch
# look newer than branches it actually worked on. Replace the intentionally partial tail.
python3 - "$CW_ROLLOUT" "$CW_REPO" <<'PY_COMMENT'
import json, sys
path, repo = sys.argv[1:]
with open(path) as f: content = f.read()
with open(path, "w") as f:
    f.write(content[:content.rfind("\n") + 1])
    f.write(json.dumps({"timestamp": "2026-11-06T23:00:00.000Z", "type": "event_msg", "payload": {"type": "item_completed", "item": {
        "type": "CommandExecution", "command": ["/bin/zsh", "-lc", "gh pr comment 41 --body reviewed"], "cwd": "file://" + repo,
        "aggregated_output": "", "exit_code": 0}}}) + "\n")
PY_COMMENT
cw_comment="$(CODEX_HOME="$CW_CODEX" AI_TODO_GH_BIN="$CW_GH" "$REVIEW" prs "$CW_REPO" --session codex:cw-codex-1)" || fail "comment attribution"
python3 - "$cw_comment" <<'PY_COMMENT_CHECK' || fail "comment changed branch activity: $cw_comment"
import json, sys
d = json.loads(sys.argv[1])
b = next(b for b in d["work_branches"] if b["name"] == "feat/made")
assert b["at"] == "2026-11-06T11:00:00.000Z", b
assert next(p for p in d["prs"] if p["number"] == 41)["mine_at"] == "2026-11-06T23:00:00.000Z", d
PY_COMMENT_CHECK
# Claude: Bash with its output, gitOperation notes, an MCP call.
CW_CLAUDE="${SANDBOX}/cw-claude"
mkdir -p "${CW_CLAUDE}/projects/p"
python3 - "${CW_CLAUDE}/projects/p/cw-claude-1.jsonl" "$CW_REPO" <<'PY'
import json, sys
path, repo = sys.argv[1], sys.argv[2]
def use(at, i, name, inp):
    return {"type": "assistant", "timestamp": at, "cwd": repo, "message": {"content": [{"type": "tool_use", "id": i, "name": name, "input": inp}]}}
def res(at, i, text, extra=None):
    d = {"type": "user", "timestamp": at, "cwd": repo, "message": {"content": [{"type": "tool_result", "tool_use_id": i, "content": text}]}}
    if extra is not None:
        d["toolUseResult"] = extra
    return d
rows = [
    use("2026-11-06T10:00:00.000Z", "t1", "Bash", {"command": "git push -q -u origin HEAD && gh pr create --fill"}),
    res("2026-11-06T10:00:05.000Z", "t1", "https://github.com/o/r/pull/41",
        {"stdout": "https://github.com/o/r/pull/41", "stderr": "",
         "gitOperation": {"push": {"branch": "feat/pushed-only"}, "pr": {"number": 41, "url": "https://github.com/o/r/pull/41", "action": "created"}}}),
    use("2026-11-06T10:10:00.000Z", "t2", "mcp__github__get_pull_request", {"owner": "o", "repo": "r", "pull_number": 12}),
    res("2026-11-06T10:10:01.000Z", "t2", "{}"),
    use("2026-11-06T10:20:00.000Z", "t3", "Bash", {"command": "gh pr merge 40 --squash"}),
    res("2026-11-06T10:20:01.000Z", "t3", "", {"stdout": "", "stderr": ""}),
    # A number inside quotes isn't a PR.
    use("2026-11-06T10:21:00.000Z", "t4", "Bash", {"command": 'gh pr comment 40 --body "fixed in 7 places"'}),
    res("2026-11-06T10:21:01.000Z", "t4", "", {"stdout": "", "stderr": ""}),
    # The command failed after the create: the result is a string; the URL is in the content.
    use("2026-11-06T10:30:00.000Z", "t5", "Bash", {"command": "gh pr create --fill && make check"}),
    res("2026-11-06T10:30:09.000Z", "t5", "https://github.com/o/r/pull/44\nmake: *** [check] Error 1", "Error: Exit code 2"),
]
with open(path, "w") as f:
    for r in rows:
        f.write(json.dumps(r) + "\n")
PY
cw_out="$(CLAUDE_CONFIG_DIR="$CW_CLAUDE" AI_TODO_GH_BIN="$CW_GH" "$REVIEW" prs "$CW_REPO" --session claude:cw-claude-1)" || fail "prs claude session"
python3 - "$cw_out" <<'PY' || fail "prs claude session: $cw_out"
import json, sys
d = json.loads(sys.argv[1])
prs = {p["number"]: p for p in d["prs"]}
assert prs[41]["mine"] == "created", prs[41]
assert prs[40]["mine"] == "changed" and prs[40]["mine_at"] == "2026-11-06T10:21:00.000Z", prs[40]
assert prs[12]["mine"] == "read", prs.get(12)
assert prs[44]["mine"] == "created", prs.get(44)
assert 7 not in prs, prs
assert [p["number"] for p in d["prs"]][:3] == [44, 40, 41], d["prs"]
assert [b["name"] for b in d["branches"]] == ["feat/pushed-only"], d["branches"]
PY
# Branch ownership remains usable when the forge CLI is missing; no repository-wide
# activity heuristic is needed to find the conversation's live worktree.
cw_offline="$(CODEX_HOME="$CW_CODEX" AI_TODO_GH_BIN="${SANDBOX}/missing-gh" "$REVIEW" prs "$CW_REPO" --session codex:cw-codex-1)" || fail "offline work ownership"
python3 - "$cw_offline" <<'PY_CHECK' || fail "offline ownership: $cw_offline"
import json, sys
d = json.loads(sys.argv[1])
assert not d["access"] and d["prs"] == [], d
assert "feat/made" in [b["name"] for b in d["work_branches"]], d
PY_CHECK
# No transcript on this computer: said, and the list is as before.
cw_out="$(AI_TODO_GH_BIN="$CW_GH" "$REVIEW" prs "$CW_REPO" --session codex:nope)" || fail "prs without transcript"
[[ "$cw_out" == *'"transcript": false'* && "$cw_out" != *'"branches"'* ]] || fail "prs without transcript: $cw_out"
status=0; "$REVIEW" prs "$CW_REPO" --session 'codex:a;b' >/dev/null 2>&1 || status=$?
[[ $status -eq 64 ]] || fail "prs bad --session exit $status"
# GitLab source-project identity is just as important as GitHub's head repository.
python3 - "$REVIEW" <<'PY_SOURCE' || fail "GitLab branch source identity"
import runpy, sys
m = runpy.run_path(sys.argv[1])
g = m["fetch_branch_prs"].__globals__
g["origin_slug"] = lambda root: "o/r"
g["forge_json"] = lambda *args: [
    {"iid": 1, "source_project_id": 7, "target_project_id": 7, "source_branch": "feature", "state": "opened"},
    {"iid": 2, "source_project_id": 8, "target_project_id": 7, "source_branch": "feature", "state": "opened"}]
rows = m["fetch_branch_prs"]("gitlab", "/repo", ["feature"])
assert [(r["number"], r["head_repository"]) for r in rows] == [(1, "o/r")], rows
# A custom shared default is not a task branch even if the transcript pushed it.
g["default_branch_ref"] = lambda root: "refs/remotes/origin/develop"
g["git"] = lambda *args, **kwargs: ("refs/heads/develop\nrefs/heads/feature", "")
g["line"] = lambda *args: "1"
work = m["Work"]({"branches": {"develop": {"at": "2099", "pushed": True}, "feature": {"at": "2026", "pushed": True}}})
out = {"access": False}
m["add_work"]("github", "/repo", [], work, out)
assert [b["name"] for b in out["work_branches"]] == ["feature"], out
PY_SOURCE
unset CW_LOG AI_TODO_REVIEW_SCAN_DIR
pass "review_prs_from_the_conversations_transcript"

# --- tmux.conf ----------------------------------------------------------------

tmux -L "${SOCK}-conf" -f /dev/null new-session -d -s conftest
if ! tmux -L "${SOCK}-conf" source-file "${SCRIPT_DIR}/tmux.conf" 2>"${SANDBOX}/tmuxconf.err"; then
  tmux -L "${SOCK}-conf" kill-server
  fail "tmux.conf did not load: $(cat "${SANDBOX}/tmuxconf.err")"
fi
[[ "$(tmux -L "${SOCK}-conf" show -sv escape-time)" == 0 ]] || fail "escape-time not applied"
[[ "$(tmux -L "${SOCK}-conf" show -gv mouse)" == on ]] || fail "mouse not applied"
tmux -L "${SOCK}-conf" show -g terminal-features | grep -q clipboard || fail "clipboard terminal feature not applied"
tmux -L "${SOCK}-conf" show -g terminal-features | grep -q hyperlinks || fail "hyperlinks terminal feature not applied"
tmux -L "${SOCK}-conf" kill-server
pass "tmux.conf loads cleanly on tmux $(tmux -V | cut -d' ' -f2)"

# --- install.sh -----------------------------------------------------------------

INSTALL="${SCRIPT_DIR}/install.sh"
SETTINGS="${HOME}/.claude/settings.json"
# A fake launchctl that records its calls replaces the guard for the installer tests.
LAUNCHCTL_LOG="${SANDBOX}/launchctl.log"
printf '#!/bin/sh\necho "$*" >>"%s"\nexit 0\n' "$LAUNCHCTL_LOG" >"${GUARD_BIN}/launchctl"
[[ "$(command -v launchctl)" == "${GUARD_BIN}/launchctl" ]] || fail "the fake launchctl is not first on PATH"
PLIST="${HOME}/Library/LaunchAgents/com.ai-remote.todo-memory.plist"
GUI="gui/$(id -u)"
# A fake `codex app-server` for trusting hooks: lists every command hook in hooks.json
# (untrusted unless already in trusted.json) and records config/batchWrite edits there.
FAKE_CODEX="${SANDBOX}/bin/fake-codex-app-server"
CODEX_TRUST_LOG="${SANDBOX}/codex-trust.log"
cat >"$FAKE_CODEX" <<EOF
#!/usr/bin/env python3
import hashlib, json, os, sys
assert sys.argv[1:] == ["app-server"], sys.argv
home = os.environ.get("CODEX_HOME") or os.path.expanduser("~/.codex")
hooks_path = os.path.join(home, "hooks.json")
trusted_path = os.path.join(home, "trusted.json")
trusted = json.load(open(trusted_path)) if os.path.exists(trusted_path) else {}
for line in sys.stdin:
    msg = json.loads(line)
    method, rid = msg.get("method"), msg.get("id")
    if rid is None:
        continue
    if method == "initialize":
        result = {"userAgent": "fake"}
    elif method == "hooks/list":
        # A server request reusing the client's id comes first; it is not the answer.
        print(json.dumps({"id": rid, "method": "item/tool/requestUserInput", "params": {}}), flush=True)
        hooks = []
        data = json.load(open(hooks_path)).get("hooks", {}) if os.path.exists(hooks_path) else {}
        for event, groups in data.items():
            for gi, group in enumerate(groups):
                for hi, h in enumerate(group.get("hooks", [])):
                    key = f"{hooks_path}:{event}:{gi}:{hi}"
                    current = "sha256:" + hashlib.sha256(h["command"].encode()).hexdigest()
                    hooks.append({"key": key, "command": h["command"], "sourcePath": hooks_path,
                                  "currentHash": current,
                                  "trustStatus": "trusted" if trusted.get(key) == current else "untrusted"})
        # A lookalike that turned up in hooks.json after install.sh merged it: never ours.
        hooks.append({"key": f"{hooks_path}:Stop:9:0", "command": "echo /.ai-remote/bin/ai-todo-hook",
                      "sourcePath": hooks_path, "currentHash": "sha256:0", "trustStatus": "untrusted"})
        result = {"data": [{"cwd": msg["params"]["cwds"][0], "hooks": hooks}]}
    elif method == "config/batchWrite":
        with open("${CODEX_TRUST_LOG}", "a") as f:
            f.write(json.dumps(msg["params"]) + "\n")
        for edit in msg["params"]["edits"]:
            for key, value in edit["value"].items():
                trusted[key] = value["trusted_hash"]
        json.dump(trusted, open(trusted_path, "w"))
        result = {"status": "ok"}
    else:
        print(json.dumps({"id": rid, "error": {"message": "unknown"}}), flush=True)
        continue
    print(json.dumps({"id": rid, "result": result}), flush=True)
EOF
chmod +x "$FAKE_CODEX"
export AI_TODO_CODEX_BIN="$FAKE_CODEX"
on_mac() { [[ "$(uname -s)" == Darwin ]]; }
mkdir -p "${HOME}/.claude"
cat >"$SETTINGS" <<'EOF'
{
  "model": "opus",
  "hooks": {
    "Stop": [{"hooks": [{"type": "command", "command": "afplay /System/Library/Sounds/Glass.aiff"}]}],
    "PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "echo pre"}]}]
  }
}
EOF
printf 'set -g status off\n' >"${HOME}/.tmux.conf"
original_settings="$(cat "$SETTINGS")"

"$INSTALL" --dry-run --hub-url http://hub:8080 --token tok >/dev/null
[[ "$(cat "$SETTINGS")" == "$original_settings" ]] || fail "--dry-run changed settings.json"
[[ ! -e "${HOME}/.ai-remote" ]] || fail "--dry-run created ~/.ai-remote"
[[ "$(cat "${HOME}/.tmux.conf")" == "set -g status off" ]] || fail "--dry-run changed ~/.tmux.conf"
[[ ! -e "$LAUNCHCTL_LOG" && ! -e "$PLIST" ]] || fail "--dry-run wrote the plist or ran launchctl"
pass "install --dry-run changes nothing"

OLD_DIGEST_DIR="${SANDBOX}/old-digest"
mkdir -p "$OLD_DIGEST_DIR" "${HOME}/.ai-remote/memory-state"
printf '%s\nold digest line\n%s\n' '<!-- BEGIN ai-todo-memory: managed by todo-hub, rewritten automatically; edit memories in the app -->' '<!-- END ai-todo-memory -->' >"${OLD_DIGEST_DIR}/AGENTS.md"
printf '{"projects": {"p": {"targets": [{"kind": "codex", "path": "%s/AGENTS.md", "created_by_us": true}], "skipped": []}}}' "$OLD_DIGEST_DIR" >"${HOME}/.ai-remote/memory-state/digests.json"
"$INSTALL" --hub-url http://hub:8080 --token tok >/dev/null
[[ ! -e "${OLD_DIGEST_DIR}/AGENTS.md" ]] || ! grep -q "old digest line" "${OLD_DIGEST_DIR}/AGENTS.md" || fail "install left an old digest block: $(cat "${OLD_DIGEST_DIR}/AGENTS.md")"
pass "install_removes_old_digest_blocks"
[[ -x "${HOME}/.ai-remote/bin/ai-todo-watch" ]] || fail "ai-todo-watch not installed"
[[ -x "${HOME}/.ai-remote/watchers/sentry" ]] || fail "the sentry watcher not installed"
python3 -c 'import json,sys; assert json.load(open(sys.argv[1]))["name"] == "sentry"' "${HOME}/.ai-remote/watchers/sentry.json" || fail "the sentry manifest not installed"
[[ "$(stat -f %Lp "${HOME}/.ai-remote/watchers")" == 700 ]] || fail "watchers dir mode $(stat -f %Lp "${HOME}/.ai-remote/watchers")"
printf "SENTRY_TOKEN='mine'\n" >"${HOME}/.ai-remote/watchers/env"
# An extra install; the launchd test below counts the calls of the others.
cp "$LAUNCHCTL_LOG" "${SANDBOX}/launchctl.keep" 2>/dev/null || : >"${SANDBOX}/launchctl.keep"
"$INSTALL" >/dev/null
cp "${SANDBOX}/launchctl.keep" "$LAUNCHCTL_LOG"
[[ "$(cat "${HOME}/.ai-remote/watchers/env")" == "SENTRY_TOKEN='mine'" ]] || fail "install touched watchers/env"
# A tarball of scripts/todo alone carries no watcher plugins: say so, keep what is installed.
ONLY_SCRIPTS="${SANDBOX}/only-scripts/x/y"
mkdir -p "$ONLY_SCRIPTS" && cp -R "${SCRIPT_DIR}/." "$ONLY_SCRIPTS/"
cp "$LAUNCHCTL_LOG" "${SANDBOX}/launchctl.keep2"
"${ONLY_SCRIPTS}/install.sh" >"${SANDBOX}/only-scripts.out" 2>&1 || fail "install without watchers failed: $(cat "${SANDBOX}/only-scripts.out")"
cp "${SANDBOX}/launchctl.keep2" "$LAUNCHCTL_LOG"
grep -q "no watcher plugins found" "${SANDBOX}/only-scripts.out" || fail "install did not warn about missing watcher plugins: $(cat "${SANDBOX}/only-scripts.out")"
[[ -x "${HOME}/.ai-remote/watchers/sentry" ]] || fail "install without plugins removed the installed watcher"
pass "install_places_sentry_watcher_keeps_env (and warns when a tarball carries no plugins)"
A_DIR="${HOME}/.ai-remote/assistant"
[[ -x "${HOME}/.ai-remote/bin/ai-todo-remind" ]] || fail "ai-todo-remind not installed"
[[ -x "${HOME}/.ai-remote/bin/ai-todo-step" ]] || fail "ai-todo-step not installed"
git -C "$A_DIR" rev-parse --verify -q HEAD >/dev/null || fail "the assistant folder is not a git repo with a commit"
grep -q "ai-todo-remind" "${A_DIR}/AGENTS.md" && grep -q "ai-todo-remind" "${A_DIR}/CLAUDE.md" || fail "the assistant folder's instructions are missing"
cp "$LAUNCHCTL_LOG" "${SANDBOX}/launchctl.keep3"
"$INSTALL" >/dev/null
cp "${SANDBOX}/launchctl.keep3" "$LAUNCHCTL_LOG"
[[ $(git -C "$A_DIR" rev-list --count HEAD) -eq 1 ]] || fail "a re-install added commits to the assistant repo"
pass "install_creates_assistant_folder (a git repo, once)"
for j in weekly-upkeep memory-gardener; do
  python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); assert m["name"] == sys.argv[2] and m["cron"], m' "${HOME}/.ai-remote/jobs/${j}/job.json" "$j" \
    && [[ -s "${HOME}/.ai-remote/jobs/${j}/prompt.md" ]] || fail "job plugin ${j} not installed"
done
mkdir -p "${HOME}/.ai-remote/jobs/removed-job"
printf '{"name":"removed-job","cron":"0 1 * * *"}' >"${HOME}/.ai-remote/jobs/removed-job/job.json"
cp "$LAUNCHCTL_LOG" "${SANDBOX}/launchctl.keep5"
"$INSTALL" >/dev/null
cp "${SANDBOX}/launchctl.keep5" "$LAUNCHCTL_LOG"
[[ ! -e "${HOME}/.ai-remote/jobs/removed-job" ]] || fail "a job plugin no longer in the repo was kept"
[[ -s "${HOME}/.ai-remote/jobs/weekly-upkeep/prompt.md" ]] || fail "the cleanup removed a current plugin"
pass "install_places_job_plugins (and removes ones no longer in the repo)"
# A Mac whose git signs every commit (no gpg here), and a folder left half-made by that failure.
rm -rf "${A_DIR}/.git"
git -C "$A_DIR" init -q -b main
printf '[commit]\n\tgpgsign = true\n[gpg]\n\tprogram = /nonexistent/gpg\n' >"${SANDBOX}/gpg-gitconfig"
cp "$LAUNCHCTL_LOG" "${SANDBOX}/launchctl.keep4"
GIT_CONFIG_GLOBAL="${SANDBOX}/gpg-gitconfig" "$INSTALL" >"${SANDBOX}/gpg-install.out" 2>&1 || fail "install failed with commit signing on: $(tail -3 "${SANDBOX}/gpg-install.out")"
cp "${SANDBOX}/launchctl.keep4" "$LAUNCHCTL_LOG"
git -C "$A_DIR" rev-parse --verify -q HEAD >/dev/null || fail "the half-made assistant repo was not finished"
pass "install_assistant_folder_survives_commit_signing (and finishes a half-made repo)"
"$INSTALL" >/dev/null
check_installed() {
  python3 - "$SETTINGS" "${HOME}/.ai-remote/bin" <<'PY'
import json, sys
s = json.load(open(sys.argv[1]))
bin_dir = sys.argv[2]
assert s["model"] == "opus", s
hooks = s["hooks"]
def commands(event):
    return [h["command"] for g in hooks.get(event, []) for h in g["hooks"]]
assert commands("UserPromptSubmit") == [f"{bin_dir}/ai-todo-hook busy"], commands("UserPromptSubmit")
assert commands("Notification") == [f"{bin_dir}/ai-todo-hook waiting"], commands("Notification")
assert commands("Stop") == ["afplay /System/Library/Sounds/Glass.aiff", f"{bin_dir}/ai-todo-hook idle"], commands("Stop")
assert commands("PostToolUse") == [f"{bin_dir}/ai-todo-hook tool"], commands("PostToolUse")
assert commands("PreToolUse") == ["echo pre", f"{bin_dir}/ai-todo-hook tool"], commands("PreToolUse")
for event, status in {"PermissionRequest":"waiting", "PostToolUseFailure":"tool", "SessionEnd":"idle",
                      "StopFailure":"waiting", "Elicitation":"waiting", "ElicitationResult":"tool",
                      "SubagentStart":"busy", "SubagentStop":"busy"}.items():
    assert commands(event) == [f"{bin_dir}/ai-todo-hook {status}"], (event, commands(event))
assert commands("SessionStart") == [f"{bin_dir}/ai-todo-hook start", f"{bin_dir}/ai-todo-memory session-start"], commands("SessionStart")
assert hooks["PreToolUse"][0]["matcher"] == "Bash"
assert s["projectInstructions"] == "claude-md-and-agents-md", s.get("projectInstructions")
assert s["model"] == "opus"
PY
}
check_installed || fail "settings.json after install is wrong: $(cat "$SETTINGS")"
# Every helper in scripts/todo, not a hand-kept list: a new one must not be left out again.
for helper in "${SCRIPT_DIR}"/ai-todo-* "${SCRIPT_DIR}"/ai_todo_*.py; do
  [[ -f "${HOME}/.ai-remote/bin/$(basename "$helper")" ]] || fail "$(basename "$helper") not installed"
  if [[ -x "$helper" ]]; then
    [[ -x "${HOME}/.ai-remote/bin/$(basename "$helper")" ]] || fail "$(basename "$helper") installed without execute"
  fi
done
[[ "$(grep -c 'source-file -q ~/.ai-remote/tmux.conf' "${HOME}/.tmux.conf")" -eq 1 ]] || fail "tmux source line not added exactly once"
grep -q 'set -g status off' "${HOME}/.tmux.conf" || fail "existing ~/.tmux.conf content lost"
[[ "$(stat -f '%Lp' "${HOME}/.ai-remote/todo-hub.conf" 2>/dev/null || stat -c '%a' "${HOME}/.ai-remote/todo-hub.conf")" == 600 ]] \
  || fail "todo-hub.conf is not mode 600"
grep -qx "TODO_HUB_URL='http://hub:8080'" "${HOME}/.ai-remote/todo-hub.conf" || fail "hub URL not written"
grep -qx "TODO_API_TOKEN='tok'" "${HOME}/.ai-remote/todo-hub.conf" || fail "token not kept on re-run"
ls "${HOME}/.claude/settings.json.bak-"* >/dev/null 2>&1 || fail "settings.json was not backed up"
pass "install merges hooks once, keeps existing settings and hooks, writes a 600 config, sources tmux.conf once"

[[ -x "${HOME}/.ai-remote/bin/ai-todo-memory" && -f "${HOME}/.ai-remote/bin/ai_todo_redact.py" ]] || fail "ai-todo-memory / ai_todo_redact.py not installed"
[[ "$(stat -f '%Lp' "${HOME}/.ai-remote/memory-state" 2>/dev/null || stat -c '%a' "${HOME}/.ai-remote/memory-state")" == 700 ]] \
  || fail "memory-state is not mode 700"
"${HOME}/.ai-remote/bin/ai-todo-sessions" stats --json >"${SANDBOX}/installed-stats.out" 2>"${SANDBOX}/installed-stats.err" \
  && [[ ! -s "${SANDBOX}/installed-stats.err" ]] \
  && python3 -c 'import json, sys; assert isinstance(json.load(open(sys.argv[1])), list)' "${SANDBOX}/installed-stats.out" \
  || fail "installed ai-todo-sessions stats failed or can't find ai_todo_redact.py: $(cat "${SANDBOX}/installed-stats.err" "${SANDBOX}/installed-stats.out")"
if on_mac; then
  python3 - "$PLIST" "${HOME}/.ai-remote" <<'PY' || fail "plist wrong: $(cat "$PLIST")"
import plistlib, sys
p = plistlib.load(open(sys.argv[1], "rb"))
ai = sys.argv[2]
assert p["Label"] == "com.ai-remote.todo-memory", p
assert p["ProgramArguments"] == [ai + "/bin/ai-todo-memory", "nightly"], p
assert p["StartCalendarInterval"] == {"Hour": 3, "Minute": 30}, p
assert p["StandardOutPath"] == p["StandardErrorPath"] == ai + "/memory-state/launchd.log", p
PY
  expected="bootout ${GUI}/com.ai-remote.todo-memory"$'\n'"bootstrap ${GUI} ${PLIST}"$'\n'"bootout ${GUI}/com.ai-remote.todo-status"$'\n'"bootstrap ${GUI} ${HOME}/Library/LaunchAgents/com.ai-remote.todo-status.plist"$'\n'"bootout ${GUI}/com.ai-remote.todo-runner"$'\n'"bootstrap ${GUI} ${HOME}/Library/LaunchAgents/com.ai-remote.todo-runner.plist"
  [[ "$(cat "$LAUNCHCTL_LOG")" == "${expected}"$'\n'"${expected}" ]] || fail "launchctl calls wrong: $(cat "$LAUNCHCTL_LOG")"
fi
pass "install_memory_and_launchd: ai-todo-memory + ai_todo_redact.py installed, memory-state 700, plist (03:30, nightly) booted out then bootstrapped"
if on_mac; then
  python3 - "${HOME}/Library/LaunchAgents/com.ai-remote.todo-runner.plist" "${HOME}/.ai-remote" <<'PY' || fail "runner plist wrong: $(cat "${HOME}/Library/LaunchAgents/com.ai-remote.todo-runner.plist")"
import plistlib, sys
p = plistlib.load(open(sys.argv[1], "rb"))
ai = sys.argv[2]
assert p["Label"] == "com.ai-remote.todo-runner", p
assert p["ProgramArguments"] == [ai + "/bin/ai-todo-runner", "tick"], p
assert p["StartInterval"] == 60 and p["RunAtLoad"] is True, p
for job in ("memory", "status", "runner"):  # Background makes a job's disk access 10 times slower
    with open(sys.argv[1].replace("todo-runner", "todo-" + job), "rb") as f:
        assert "ProcessType" not in plistlib.load(f), job
assert p["StandardOutPath"] == p["StandardErrorPath"] == ai + "/runner-state/launchd.log", p
PY
fi
[[ "$(stat -f '%Lp' "${HOME}/.ai-remote/worktrees" 2>/dev/null || stat -c '%a' "${HOME}/.ai-remote/worktrees")" == 700 ]] || fail "worktrees dir is not 700"
pass "install_runner_agent: ai-todo-runner tick every 60 s, worktrees dir 700"

python3 - "$INSTALL" "$HOME" <<'PY' || fail "status-only update changed unrelated settings or jobs"
import os, pathlib, plistlib, subprocess, sys
install, home = sys.argv[1], pathlib.Path(sys.argv[2])
paths = [home / ".claude/settings.json", home / ".ai-remote/todo-hub.conf",
         home / ".ai-remote/bin/ai-todo-memory", home / "Library/LaunchAgents/com.ai-remote.todo-memory.plist"]
before = {str(p): p.read_bytes() if p.exists() else None for p in paths}
subprocess.run([install, "--status-only"], stdout=subprocess.DEVNULL, check=True)
assert before == {str(p): p.read_bytes() if p.exists() else None for p in paths}
if sys.platform == "darwin":
    job = plistlib.load(open(home / "Library/LaunchAgents/com.ai-remote.todo-status.plist", "rb"))
    assert job["RunAtLoad"] and job["KeepAlive"], job
    assert job["ProgramArguments"] == [str(home / ".ai-remote/bin/ai-todo-status"), "watch"], job
PY
pass "status-only installs the persistent monitor without changing Claude, hub credentials or nightly memory"

python3 - "$INSTALL" "$HOME" <<'PY' || fail "Claude-only status update changed unrelated settings or jobs"
import pathlib, subprocess, sys
install, home = sys.argv[1], pathlib.Path(sys.argv[2])
paths = [home / ".codex/config.toml", home / ".codex/hooks.json", home / ".ai-remote/todo-hub.conf",
         home / ".ai-remote/bin/ai-todo-memory", home / "Library/LaunchAgents/com.ai-remote.todo-memory.plist"]
before = {str(p): p.read_bytes() if p.exists() else None for p in paths}
subprocess.run([install, "--claude-status-only"], stdout=subprocess.DEVNULL, check=True)
assert before == {str(p): p.read_bytes() if p.exists() else None for p in paths}
PY
pass "claude-status-only preserves Codex settings, hub credentials and nightly memory"

"$INSTALL" --token newtok >/dev/null
grep -qx "TODO_HUB_URL='http://hub:8080'" "${HOME}/.ai-remote/todo-hub.conf" || fail "hub URL lost when only --token was given"
grep -qx "TODO_API_TOKEN='newtok'" "${HOME}/.ai-remote/todo-hub.conf" || fail "token not updated"
pass "re-running with --token updates only the token"

# The rewrite never creates a file with group/other bits: stub chmod and mv to record the temp file's mode
# at the moment chmod/mv touch it (a 600 chmod after creation would hide a 644 creation, so check before it).
REAL_MV="$(command -v mv)"
REAL_CHMOD="$(command -v chmod)"
MODE_LOG="${SANDBOX}/conf-tmp-modes.log"
: >"$MODE_LOG"
for stub_cmd in mv chmod; do
  real="$REAL_MV"; [[ $stub_cmd == chmod ]] && real="$REAL_CHMOD"
  cat >"${GUARD_BIN}/${stub_cmd}" <<STUB
#!/bin/sh
for a in "\$@"; do
  case "\$a" in *todo-hub.conf.tmp.*) [ -e "\$a" ] && { stat -f %Lp "\$a" 2>/dev/null || stat -c %a "\$a"; } >>"${MODE_LOG}";; esac
done
exec "${real}" "\$@"
STUB
  "$REAL_CHMOD" +x "${GUARD_BIN}/${stub_cmd}"
done
(umask 022; "$INSTALL" --token newtok >/dev/null)
rm -f "${GUARD_BIN}/mv" "${GUARD_BIN}/chmod"
[[ -s "$MODE_LOG" ]] || fail "the stubs never saw the conf temp file"
[[ "$(grep -vcx '600' "$MODE_LOG")" == "0" ]] || fail "a conf temp file had group/other bits: $(tr '\n' ' ' <"$MODE_LOG")"
[[ "$(stat -f %Lp "${HOME}/.ai-remote/todo-hub.conf" 2>/dev/null || stat -c %a "${HOME}/.ai-remote/todo-hub.conf")" == "600" ]] || fail "final conf is not mode 600"
pass "conf rewrite creates its temp file with mode 600 even under a 022 umask"

# The token can come from the environment, so it need not be an argument visible in `ps`; --token wins.
AI_TODO_INSTALL_TOKEN=envtok "$INSTALL" >/dev/null
grep -qx "TODO_API_TOKEN='envtok'" "${HOME}/.ai-remote/todo-hub.conf" || fail "AI_TODO_INSTALL_TOKEN from the environment was not written: $(cat "${HOME}/.ai-remote/todo-hub.conf")"
grep -qx "TODO_HUB_URL='http://hub:8080'" "${HOME}/.ai-remote/todo-hub.conf" || fail "hub URL lost when the token came from the environment"
AI_TODO_INSTALL_TOKEN=envtok "$INSTALL" --token argtok >/dev/null
grep -qx "TODO_API_TOKEN='argtok'" "${HOME}/.ai-remote/todo-hub.conf" || fail "--token did not win over AI_TODO_INSTALL_TOKEN"
AI_TODO_INSTALL_TOKEN=envtok "$INSTALL" --dry-run --hub-url http://dry:1 >/dev/null
grep -qx "TODO_API_TOKEN='argtok'" "${HOME}/.ai-remote/todo-hub.conf" || fail "a dry run wrote the environment token"
# An exported TODO_API_TOKEN (shells, MCP sessions' ~/.ai-remote/mcp/env) is never written back.
TODO_API_TOKEN=exported "$INSTALL" >/dev/null
grep -qx "TODO_API_TOKEN='argtok'" "${HOME}/.ai-remote/todo-hub.conf" || fail "an exported TODO_API_TOKEN was written into the conf: $(cat "${HOME}/.ai-remote/todo-hub.conf")"
"$INSTALL" --token newtok >/dev/null
pass "install.sh reads AI_TODO_INSTALL_TOKEN when --token is not given; --token wins; an exported TODO_API_TOKEN is ignored"

OUR_NOTIFY="notify = [\"${HOME}/.ai-remote/bin/ai-todo-codex-notify\"]"
[[ -x "${HOME}/.ai-remote/bin/ai-todo-codex-notify" ]] || fail "ai-todo-codex-notify not installed"
[[ "$(grep -c '^notify' "${HOME}/.codex/config.toml")" -eq 1 ]] && grep -qxF "$OUR_NOTIFY" "${HOME}/.codex/config.toml" \
  || fail "codex notify not added exactly once: $(cat "${HOME}/.codex/config.toml")"
pass "install adds our notify to a codex config without one, once"

[[ "$(grep -c '^hide_rate_limit_model_nudge = true$' "${HOME}/.codex/config.toml")" -eq 1 ]] \
  || fail "codex rate limit nudge not hidden exactly once: $(cat "${HOME}/.codex/config.toml")"
CX="${SANDBOX}/codex-nudge"
mkdir -p "$CX"
printf 'model = "gpt-5"\n\n[notice.model_migrations]\n"gpt-5.2" = "gpt-5.2-codex"\n\n[tui]\nx = 1' >"${CX}/config.toml"
CODEX_HOME="$CX" "$INSTALL" >/dev/null
CODEX_HOME="$CX" "$INSTALL" >/dev/null
python3 - "${CX}/config.toml" <<'PY2' || fail "nudge not added as [notice] next to [notice.model_migrations]: $(cat "${CX}/config.toml")"
import sys, re
text = open(sys.argv[1]).read()
assert text.count("hide_rate_limit_model_nudge") == 1 and text.count("[notice]") == 1, text
assert '"gpt-5.2" = "gpt-5.2-codex"' in text and "x = 1\n" in text, text
try:
    import tomllib
except ImportError:
    sys.exit(0)
c = tomllib.loads(text)
assert c["notice"]["hide_rate_limit_model_nudge"] is True and c["notice"]["model_migrations"] and c["tui"]["x"] == 1, c
PY2
printf '[notice]\nhide_full_access_warning = true\n\n[tui]\n' >"${CX}/config.toml"
CODEX_HOME="$CX" "$INSTALL" >/dev/null
[[ "$(sed -n '/^\[notice\]/,$p' "${CX}/config.toml")" == $'[notice]\nhide_rate_limit_model_nudge = true\nhide_full_access_warning = true\n\n[tui]' ]] \
  || fail "nudge not put in the existing [notice]: $(cat "${CX}/config.toml")"
printf 'notice = { hide_full_access_warning = true }\n' >"${CX}/config.toml"
CODEX_HOME="$CX" "$INSTALL" --status-only >/dev/null
grep -qx 'notice = { hide_full_access_warning = true }' "${CX}/config.toml" && ! grep -q 'hide_rate_limit_model_nudge\|^\[notice\]' "${CX}/config.toml" \
  || fail "inline notice table was edited: $(cat "${CX}/config.toml")"
CODEX_HOME="$CX" "$INSTALL" --uninstall >/dev/null
"$INSTALL" >/dev/null
pass "install hides Codex's rate limit model card once: next to [notice.model_migrations], in an existing [notice], never in an inline notice or over an explicit false"

CX="${SANDBOX}/codex-hooks"
mkdir -p "$CX"
cat >"${CX}/hooks.json" <<'EOF'
{"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "say done"}]}]}}
EOF
: >"$CODEX_TRUST_LOG"
out="$(CODEX_HOME="$CX" "$INSTALL")"
CODEX_HOME="$CX" "$INSTALL" >/dev/null
python3 - "${CX}/hooks.json" "${HOME}/.ai-remote/bin/ai-todo-hook" <<'PY' || fail "codex hooks.json wrong: $(cat "${CX}/hooks.json")"
import json, sys
hooks = json.load(open(sys.argv[1]))["hooks"]
cmds = {e: [h["command"] for g in groups for h in g["hooks"]] for e, groups in hooks.items()}
b = sys.argv[2]
m = b.replace("ai-todo-hook", "ai-todo-memory")
assert cmds == {"Stop": ["say done", f"{b} --codex idle"], "UserPromptSubmit": [f"{b} --codex busy"],
                "PermissionRequest": [f"{b} --codex waiting"], "PostToolUse": [f"{b} --codex tool"],
                "PreToolUse": [f"{b} --codex tool"], "Interrupt": [f"{b} --codex idle"],
                "SessionEnd": [f"{b} --codex idle"], "SessionStart": [f"{b} --codex start", f"{m} session-start --codex"]}, cmds
PY
grep -q "codex hooks: trusted 9" <<<"$out" || fail "install did not report trusting the codex hooks: $out"
python3 - "$CODEX_TRUST_LOG" "${CX}/hooks.json" <<'PY' || fail "codex trust writes wrong: $(cat "$CODEX_TRUST_LOG")"
import json, sys
writes = [json.loads(l) for l in open(sys.argv[1])]
assert len(writes) == 1, writes  # the re-run found them trusted already
edit = writes[0]["edits"][0]
assert edit["keyPath"] == "hooks.state" and edit["mergeStrategy"] == "upsert", edit
keys = sorted(edit["value"])
assert keys == sorted(f"{sys.argv[2]}:{e}" for e in ["PermissionRequest:0:0", "PostToolUse:0:0", "PreToolUse:0:0", "Interrupt:0:0", "SessionEnd:0:0", "SessionStart:0:0", "SessionStart:1:0", "Stop:1:0", "UserPromptSubmit:0:0"]), keys
assert all(v["trusted_hash"].startswith("sha256:") for v in edit["value"].values())
PY
CODEX_HOME="$CX" "$INSTALL" --uninstall >/dev/null
[[ "$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1]))))' "${CX}/hooks.json")" \
  == '{"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "say done"}]}]}}' ]] \
  || fail "uninstall did not leave only the foreign codex hook: $(cat "${CX}/hooks.json")"
printf '{ broken' >"${CX}/hooks.json"
out="$(CODEX_HOME="$CX" "$INSTALL" 2>&1)" || fail "install failed on an invalid codex hooks.json: $out"
[[ "$(cat "${CX}/hooks.json")" == "{ broken" ]] || fail "install modified an invalid codex hooks.json"
out="$(CODEX_HOME="$CX" "$INSTALL" --uninstall 2>&1)"
grep -qF "WARNING: our hooks are still in ${CX}/hooks.json" <<<"$out" || fail "uninstall did not warn about an invalid codex hooks.json: $out"
[[ "$(cat "${CX}/hooks.json")" == "{ broken" ]] || fail "uninstall modified an invalid codex hooks.json"
"$INSTALL" >/dev/null
pass "install merges the codex hooks into hooks.json and trusts exactly ours (not a lookalike, past a server request reusing the id); uninstall keeps foreign hooks and warns when it can't remove ours"

CX="${SANDBOX}/codex2"
mkdir -p "$CX"
cat >"${CX}/config.toml" <<'EOF'
model = "gpt-5"
notify = ["/Applications/Other.app/notify", "turn-ended"]

[projects."/x"]
trust_level = "trusted"

[notice]
hide_rate_limit_model_nudge = false
EOF
cp "${CX}/config.toml" "${SANDBOX}/codex2.orig"
out="$(CODEX_HOME="$CX" "$INSTALL")"
cmp -s "${CX}/config.toml" "${SANDBOX}/codex2.orig" || fail "install changed an existing foreign notify without --chain-codex-notify"
grep -q "left unchanged" <<<"$out" || fail "install did not explain the existing notify: $out"
CODEX_HOME="$CX" "$INSTALL" --chain-codex-notify >/dev/null
grep -qxF "notify = [\"${HOME}/.ai-remote/bin/ai-todo-codex-notify\", \"--chain\", \"/Applications/Other.app/notify\", \"turn-ended\"]" "${CX}/config.toml" \
  || fail "notify not chained: $(cat "${CX}/config.toml")"
python3 - "${CX}/config.toml" <<'PY' || fail "chained config lost other keys/order"
import sys
text = open(sys.argv[1]).read()
assert text.index("notify") < text.index("[projects"), text
assert 'model = "gpt-5"' in text and 'trust_level = "trusted"' in text, text
PY
[[ -f "${HOME}/.ai-remote/codex-notify-original" ]] || fail "original notify line not saved"
ls "${CX}/config.toml.bak-"* >/dev/null 2>&1 || fail "config.toml was not backed up"
grep -q "already set up" <<<"$(CODEX_HOME="$CX" "$INSTALL" --chain-codex-notify)" || fail "re-running chain is not idempotent"
CODEX_HOME="$CX" "$INSTALL" --uninstall >/dev/null
cmp -s "${CX}/config.toml" "${SANDBOX}/codex2.orig" || fail "uninstall did not restore the original notify: $(cat "${CX}/config.toml")"
[[ ! -e "${HOME}/.ai-remote/codex-notify-original" ]] || fail "saved original notify left behind"
pass "an existing codex notify is left alone, chained only with --chain-codex-notify, and restored by uninstall"
"$INSTALL" >/dev/null

printf "AI_TODO_MEMORY_MODEL='opus'\n" >>"${HOME}/.ai-remote/todo-hub.conf"
"$INSTALL" --computer-id 78e7ef89-0000-4000-8000-000000000001 >/dev/null
grep -qx "TODO_COMPUTER_ID='78e7ef89-0000-4000-8000-000000000001'" "${HOME}/.ai-remote/todo-hub.conf" || fail "--computer-id not written"
grep -qx "TODO_HUB_URL='http://hub:8080'" "${HOME}/.ai-remote/todo-hub.conf" && grep -qx "TODO_API_TOKEN='newtok'" "${HOME}/.ai-remote/todo-hub.conf" \
  && grep -qx "AI_TODO_MEMORY_MODEL='opus'" "${HOME}/.ai-remote/todo-hub.conf" || fail "--computer-id lost other settings: $(cat "${HOME}/.ai-remote/todo-hub.conf")"
"$INSTALL" --computer-id 78e7ef89-0000-4000-8000-000000000002 >/dev/null
[[ $(grep -c '^TODO_COMPUTER_ID=' "${HOME}/.ai-remote/todo-hub.conf") -eq 1 ]] || fail "TODO_COMPUTER_ID duplicated"
[[ "$(stat -f '%Lp' "${HOME}/.ai-remote/todo-hub.conf" 2>/dev/null || stat -c '%a' "${HOME}/.ai-remote/todo-hub.conf")" == 600 ]] || fail "todo-hub.conf lost mode 600"
pass "--computer-id is written to todo-hub.conf (once), keeping the other settings"

: >"$LAUNCHCTL_LOG"
"$INSTALL" --no-nightly >/dev/null
check_installed || fail "settings.json changed by --no-nightly: $(cat "$SETTINGS")"
if on_mac; then
  [[ ! -e "$PLIST" && "$(cat "$LAUNCHCTL_LOG")" == "bootout ${GUI}/com.ai-remote.todo-memory"* ]] || fail "--no-nightly left the job: $(cat "$LAUNCHCTL_LOG")"
fi
"$INSTALL" >/dev/null
{ ! on_mac || [[ -f "$PLIST" ]]; } || fail "re-install did not restore the plist"
check_installed || fail "settings.json hooks differ from before after re-installing: $(cat "$SETTINGS")"
pass "install_no_nightly: no plist, the job is booted out; settings.json hooks stay exactly today's"

LINK_SRC="${SANDBOX}/mcp-src"
mkdir -p "$LINK_SRC" "${HOME}/.ai-remote/mcp"
printf '{}\n' >"${LINK_SRC}/one.json"
printf '{}\n' >"${LINK_SRC}/two.json"
printf 'not a server\n' >"${LINK_SRC}/notes.txt"
printf '{"mine":true}\n' >"${HOME}/.ai-remote/mcp/two.json"
"$INSTALL" --mcp-link "$LINK_SRC" >/dev/null
"$INSTALL" --mcp-link "$LINK_SRC" >/dev/null
[[ -L "${HOME}/.ai-remote/mcp/one.json" && "$(readlink "${HOME}/.ai-remote/mcp/one.json")" == "${LINK_SRC}/one.json" ]] \
  || fail "--mcp-link did not symlink one.json: $(ls -l "${HOME}/.ai-remote/mcp")"
[[ ! -L "${HOME}/.ai-remote/mcp/two.json" && "$(cat "${HOME}/.ai-remote/mcp/two.json")" == '{"mine":true}' ]] \
  || fail "--mcp-link replaced an existing two.json"
[[ ! -e "${HOME}/.ai-remote/mcp/notes.txt" ]] || fail "--mcp-link linked a non-json file"
[[ "$(ls "${HOME}/.ai-remote/mcp" | wc -l | tr -d ' ')" -eq 2 ]] || fail "--mcp-link duplicated: $(ls "${HOME}/.ai-remote/mcp")"
[[ "$(stat -f '%Lp' "${HOME}/.ai-remote/mcp" 2>/dev/null || stat -c '%a' "${HOME}/.ai-remote/mcp")" == 700 ]] || fail "mcp folder is not mode 700"
status=0
"$INSTALL" --mcp-link "${SANDBOX}/no-such-dir" >/dev/null 2>&1 || status=$?
[[ $status -eq 64 ]] || fail "--mcp-link with a missing folder exited $status"
pass "install_mcp_link"

cp "$SETTINGS" "${SANDBOX}/settings.good"
printf '{ broken' >"$SETTINGS"
if "$INSTALL" >/dev/null 2>&1; then fail "install accepted an invalid settings.json"; fi
[[ "$(cat "$SETTINGS")" == "{ broken" ]] || fail "install modified an invalid settings.json"
cp "${SANDBOX}/settings.good" "$SETTINGS"
pass "install refuses an invalid settings.json and leaves it alone"

mkdir -p "${HOME}/.ai-remote/hook-state" && printf 'busy\n' >"${HOME}/.ai-remote/hook-state/someid"
mkdir -p "${HOME}/.ai-remote/memory-state/sessions"
touch "${HOME}/.ai-remote/memory-state/sessions/claude-x.json"
: >"$LAUNCHCTL_LOG"
"$INSTALL" --uninstall >"${SANDBOX}/uninstall.out"
[[ ! -e "${HOME}/.ai-remote/hook-state" ]] || fail "uninstall left ~/.ai-remote/hook-state"
[[ ! -e "${HOME}/.ai-remote/bin/ai-todo-codex-notify" ]] || fail "uninstall left ai-todo-codex-notify"
! grep -q 'ai-todo-codex-notify' "${HOME}/.codex/config.toml" || fail "uninstall left our codex notify: $(cat "${HOME}/.codex/config.toml")"
python3 - "$SETTINGS" <<'PY' || fail "settings.json after uninstall is wrong: $(cat "$SETTINGS")"
import json, sys
s = json.load(open(sys.argv[1]))
hooks = s["hooks"]
assert "UserPromptSubmit" not in hooks and "Notification" not in hooks, hooks
assert [h["command"] for g in hooks["Stop"] for h in g["hooks"]] == ["afplay /System/Library/Sounds/Glass.aiff"], hooks
assert hooks["PreToolUse"][0]["matcher"] == "Bash"
assert s["model"] == "opus"
assert "projectInstructions" not in s, s.get("projectInstructions")
PY
for helper in "${SCRIPT_DIR}"/ai-todo-* "${SCRIPT_DIR}"/ai_todo_*.py; do
  [[ ! -e "${HOME}/.ai-remote/bin/$(basename "$helper")" ]] || fail "uninstall left $(basename "$helper") behind"
done
[[ ! -e "${HOME}/.ai-remote/tmux.conf" ]] || fail "uninstall left tmux.conf behind"
! grep -q 'ai-remote/tmux.conf' "${HOME}/.tmux.conf" || fail "uninstall left the tmux source line"
grep -q 'set -g status off' "${HOME}/.tmux.conf" || fail "uninstall removed other ~/.tmux.conf lines"
pass "uninstall removes only our hooks, scripts, tmux line, codex notify and hook state"

[[ ! -e "${HOME}/.ai-remote/bin/ai-todo-memory" && ! -e "${HOME}/.ai-remote/bin/ai_todo_redact.py" ]] || fail "uninstall left ai-todo-memory"
[[ -f "${HOME}/.ai-remote/memory-state/sessions/claude-x.json" ]] || fail "uninstall removed memory-state"
grep -q "kept ${HOME}/.ai-remote/memory-state" "${SANDBOX}/uninstall.out" || fail "uninstall did not print the memory-state path"
[[ -L "${HOME}/.ai-remote/mcp/one.json" ]] || fail "uninstall removed ~/.ai-remote/mcp"
grep -q "kept ${HOME}/.ai-remote/mcp" "${SANDBOX}/uninstall.out" || fail "uninstall did not print the mcp path"
if on_mac; then
  [[ ! -e "$PLIST" && "$(cat "$LAUNCHCTL_LOG")" == "bootout ${GUI}/com.ai-remote.todo-memory"* ]] || fail "uninstall did not boot out the job: $(cat "$LAUNCHCTL_LOG")"
  [[ ! -e "${HOME}/Library/LaunchAgents/com.ai-remote.todo-runner.plist" ]] && grep -q "bootout ${GUI}/com.ai-remote.todo-runner" "$LAUNCHCTL_LOG" || fail "uninstall left the runner agent"
fi
[[ -d "${HOME}/.ai-remote/worktrees" ]] || fail "uninstall removed the worktrees"
pass "uninstall_removes_job_keeps_state: bootout, plist and ai-todo-memory removed, memory-state kept and printed"

"$INSTALL" >/dev/null
REMOVE_ALL_LOG="${SANDBOX}/remove-all.log"
printf '#!/bin/sh\n[ -e "%s" ] && echo "$* (plist still there)" >>"%s" || echo "$*" >>"%s"\n' "$PLIST" "$REMOVE_ALL_LOG" "$REMOVE_ALL_LOG" \
  >"${HOME}/.ai-remote/bin/ai-todo-memory"
"$INSTALL" --uninstall --remove-digests >/dev/null
[[ "$(cat "$REMOVE_ALL_LOG" 2>/dev/null)" == "digest --remove-all"* && ! -e "${HOME}/.ai-remote/bin/ai-todo-memory" ]] \
  || fail "--remove-digests did not run digest --remove-all before removing ai-todo-memory: $(cat "$REMOVE_ALL_LOG" 2>/dev/null)"
pass "uninstall_remove_digests_runs_remove_all_first"

LIMITS="${SCRIPT_DIR}/ai-todo-limits"
chmod +x "$LIMITS"
TOKEN="sk-ant-oat01-TESTTOKEN-DO-NOT-LEAK"
CURSOR_TOKEN="cursor-access-TESTTOKEN-DO-NOT-LEAK"
export AI_TODO_LIMITS_OFFLINE=1

mkdir -p "${HOME}/.claude"
cat >"${HOME}/.claude/.credentials.json" <<EOF
{"claudeAiOauth":{"accessToken":"${TOKEN}","refreshToken":"refresh-should-not-leak","expiresAt":1}}
EOF
export AI_TODO_LIMITS_HTTP_STATUS=200
export AI_TODO_LIMITS_HTTP_BODY='{"five_hour":{"utilization":25,"resets_at":"2026-10-18T15:00:00Z"},"seven_day":{"utilization":40,"resets_at":"2026-10-20T00:00:00Z"},"seven_day_opus":{"utilization":40,"resets_at":"2026-10-20T00:00:00Z"},"extra_usage":{"is_enabled":false,"utilization":99,"monthly_limit":100,"used_credits":1}}'
"$LIMITS" --tool claude >"${SANDBOX}/limits-claude.out" 2>"${SANDBOX}/limits-claude.err" \
  || fail "claude limits failed: $(cat "${SANDBOX}/limits-claude.err")"
[[ ! -s "${SANDBOX}/limits-claude.err" ]] || fail "claude limits stderr: $(cat "${SANDBOX}/limits-claude.err")"
! grep -q "$TOKEN" "${SANDBOX}/limits-claude.out" "${SANDBOX}/limits-claude.err" || fail "claude token leaked"
! grep -q "refresh-should-not-leak" "${SANDBOX}/limits-claude.out" || fail "claude refresh token leaked"
python3 - "${SANDBOX}/limits-claude.out" <<'PY' || fail "claude limits JSON: $(cat "${SANDBOX}/limits-claude.out")"
import json, sys
data = json.load(open(sys.argv[1]))
assert data["tool"] == "claude", data
kinds = [(w["kind"], w.get("scope"), w["used_percent"]) for w in data["windows"]]
assert kinds == [("5h", None, 25.0), ("weekly", None, 40.0)], kinds
assert data["windows"][0]["resets_at"] == "2026-10-18T15:00:00Z"
assert all(w["kind"] != "monthly" for w in data["windows"])
PY
pass "limits_claude_5h_and_weekly: expired file token still used offline; matching opus weekly and disabled extra usage omitted"

export AI_TODO_LIMITS_HTTP_BODY='{"five_hour":null,"seven_day":null,"seven_day_opus":{"utilization":80,"resets_at":"2026-10-21T00:00:00Z"},"extra_usage":{"is_enabled":true,"monthly_limit":10000,"used_credits":2500}}'
"$LIMITS" --tool claude >"${SANDBOX}/limits-claude2.out" 2>"${SANDBOX}/limits-claude2.err" \
  || fail "claude scoped limits failed"
python3 - "${SANDBOX}/limits-claude2.out" <<'PY' || fail "claude scoped JSON: $(cat "${SANDBOX}/limits-claude2.out")"
import json, sys
data = json.load(open(sys.argv[1]))
kinds = [(w["kind"], w.get("scope"), w["used_percent"]) for w in data["windows"]]
assert kinds == [("weekly", "opus", 80.0), ("monthly", None, 25.0)], kinds
PY
pass "limits_claude_opus_weekly_and_extra_monthly: no overall weekly, monthly from credits over the cap"

rm -f "${HOME}/.claude/.credentials.json"
unset CLAUDE_CODE_OAUTH_TOKEN
"$LIMITS" --tool claude >"${SANDBOX}/limits-claude-none.out" 2>"${SANDBOX}/limits-claude-none.err" \
  || fail "claude limits without a login should still exit 0"
python3 - "${SANDBOX}/limits-claude-none.out" <<'PY' || fail "signed-out claude still showed limits: $(cat "${SANDBOX}/limits-claude-none.out")"
import json, sys
assert json.load(open(sys.argv[1]))["windows"] == []
PY
export AI_TODO_LIMITS_HTTP_STATUS=401
mkdir -p "${HOME}/.claude"
printf '%s\n' "{\"claudeAiOauth\":{\"accessToken\":\"${TOKEN}\",\"expiresAt\":9999999999999}}" >"${HOME}/.claude/.credentials.json"
status=0
"$LIMITS" --tool claude >"${SANDBOX}/limits-claude-401.out" 2>"${SANDBOX}/limits-claude-401.err" || status=$?
[[ $status -eq 75 ]] || fail "401 exit was $status: $(cat "${SANDBOX}/limits-claude-401.err" "${SANDBOX}/limits-claude-401.out")"
[[ ! -s "${SANDBOX}/limits-claude-401.out" ]] || fail "401 wrote a limits body: $(cat "${SANDBOX}/limits-claude-401.out")"
! grep -q "$TOKEN" "${SANDBOX}/limits-claude-401.out" "${SANDBOX}/limits-claude-401.err" || fail "token leaked on 401"
pass "limits_claude_signed_out_or_rejected: no login prints an empty list; a failed request exits 75 and prints nothing"

# A known account whose credentials cannot be read must keep its last quota.
rm -f "${HOME}/.claude/.credentials.json"
printf '%s\n' '{"oauthAccount":{"accountUuid":"acct-test"}}' >"${HOME}/.claude.json"
export AI_TODO_LIMITS_CACHE=1 AI_TODO_HUB_CONF="${SANDBOX}/no-hub.conf"
mkdir -p "${HOME}/.ai-remote/limits-cache"
python3 - "${HOME}/.ai-remote/limits-cache/claude.json" <<'PYTEST'
import json, sys, time
json.dump({"at": time.time() - 300, "windows": [{"kind": "5h", "used_percent": 42}]}, open(sys.argv[1], "w"))
PYTEST
"$LIMITS" --tool claude >"${SANDBOX}/limits-claude-credential-unavailable.out" || fail "known account lost its cached quota"
python3 - "${SANDBOX}/limits-claude-credential-unavailable.out" <<'PYTEST' || fail "known account replaced cached quota"
import json, sys
assert json.load(open(sys.argv[1]))["windows"][0]["used_percent"] == 42
PYTEST
unset AI_TODO_LIMITS_CACHE AI_TODO_HUB_CONF
rm -f "${HOME}/.claude.json" "${HOME}/.ai-remote/limits-cache/claude.json"
printf '%s\n' "{\"claudeAiOauth\":{\"accessToken\":\"${TOKEN}\",\"expiresAt\":9999999999999}}" >"${HOME}/.claude/.credentials.json"
pass "limits_claude_inaccessible_credentials_keep_cached_reading"

# The cache: a fresh reading is reused, a 429 pauses requests and shows the last reading.
export AI_TODO_LIMITS_CACHE=1
export AI_TODO_HUB_CONF="${SANDBOX}/no-hub.conf"   # local cache only here; the hub is tested next
LCACHE="${HOME}/.ai-remote/limits-cache/claude.json"
rm -f "$LCACHE"
limits_5h() {
  "$LIMITS" --tool claude 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["windows"][0]["used_percent"])'
}
age_cache() {  # $1: "at" seconds ago, $2: "blocked_until" seconds from now (optional)
  python3 - "$LCACHE" "$1" "${2:-}" <<'PY'
import json, sys, time
path, ago, until = sys.argv[1], float(sys.argv[2]), sys.argv[3]
data = json.load(open(path))
data["at"] = time.time() - ago
if until:
    data["blocked_until"] = time.time() + float(until)
json.dump(data, open(path, "w"))
PY
}
export AI_TODO_LIMITS_HTTP_STATUS=200
export AI_TODO_LIMITS_HTTP_BODY='{"five_hour":{"utilization":10,"resets_at":"2026-10-18T15:00:00Z"}}'
[[ "$(limits_5h)" == "10.0" ]] || fail "cache: first reading"
! grep -q "$TOKEN" "$LCACHE" || fail "cache stored the token"
export AI_TODO_LIMITS_HTTP_BODY='{"five_hour":{"utilization":20,"resets_at":"2026-10-18T15:00:00Z"}}'
[[ "$(limits_5h)" == "10.0" ]] || fail "cache: a fresh reading was not reused"
age_cache 600
export AI_TODO_LIMITS_HTTP_STATUS=429 AI_TODO_LIMITS_RETRY_AFTER=250
[[ "$(limits_5h)" == "10.0" ]] || fail "cache: a 429 did not show the last reading"
python3 -c 'import json,sys,time; d=json.load(open(sys.argv[1])); assert 200 < d["blocked_until"] - time.time() <= 250, d' "$LCACHE" \
  || fail "cache: 429 did not pause for its Retry-After: $(cat "$LCACHE")"
export AI_TODO_LIMITS_HTTP_STATUS=200
[[ "$(limits_5h)" == "10.0" ]] || fail "cache: asked again while paused"
age_cache 600 -1
[[ "$(limits_5h)" == "20.0" ]] || fail "cache: no new request after the pause"
age_cache 7200 300
status=0
"$LIMITS" --tool claude >/dev/null 2>&1 || status=$?
[[ $status -eq 75 ]] || fail "cache: a paused request with only an old reading exited $status"
unset AI_TODO_LIMITS_CACHE AI_TODO_LIMITS_RETRY_AFTER
rm -f "$LCACHE"
pass "limits_cache: reuses a fresh reading, pauses for a 429's Retry-After showing the last reading, fails past an hour"

# Shared per account through the hub: reuse its reading, fetch only with the lease, report back.
LHUB_DIR="${SANDBOX}/limits-hub"
mkdir -p "$LHUB_DIR"
python3 - "$LHUB_DIR" <<'PY' &
import json, os, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
d = sys.argv[1]
class Hub(BaseHTTPRequestHandler):
    def handle_one(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0)).decode()
        with open(os.path.join(d, "log"), "a") as f:
            f.write(json.dumps({"method": self.command, "path": self.path,
                                "auth": self.headers.get("Authorization"), "body": body}) + "\n")
        if self.command == "POST":
            out = open(os.path.join(d, "claim.json"), "rb").read()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(out)
        else:
            self.send_response(204)
            self.end_headers()
    do_POST = handle_one
    do_PUT = handle_one
    def log_message(self, *args):
        pass
import socket
socket.getfqdn = lambda name="": name or "localhost"  # HTTPServer.server_bind: no reverse DNS (stalls on CI runners)
server = HTTPServer(("127.0.0.1", 0), Hub)
open(os.path.join(d, "port"), "w").write(str(server.server_port))
server.serve_forever()
PY
EXTRA_PIDS="$EXTRA_PIDS $!"
for _ in $(seq 1 50); do [[ -s "${LHUB_DIR}/port" ]] && break; sleep 0.1; done
printf 'TODO_HUB_URL=http://127.0.0.1:%s\nTODO_API_TOKEN=hubtoken\n' "$(cat "${LHUB_DIR}/port")" >"${LHUB_DIR}/hub.conf"
export AI_TODO_HUB_CONF="${LHUB_DIR}/hub.conf" AI_TODO_LIMITS_CACHE=1
printf '{"oauthAccount":{"accountUuid":"acct-1234"}}\n' >"${HOME}/.claude.json"
ACCOUNT_KEY="claude-$(printf 'acct-1234' | shasum -a 256 | cut -c1-32)"
rm -f "$LCACHE" "${LHUB_DIR}/log"

# Another computer's fresh reading: shown, and no usage request (it would fail with a 500).
printf '{"fetch":false,"windows":[{"kind":"5h","used_percent":33.0}],"age_seconds":30,"blocked_seconds":null}' >"${LHUB_DIR}/claim.json"
export AI_TODO_LIMITS_HTTP_STATUS=500
[[ "$(limits_5h)" == "33.0" ]] || fail "hub: a shared reading was not used"
grep -q "\"path\": \"/api/limits/${ACCOUNT_KEY}/claim\"" "${LHUB_DIR}/log" || fail "hub: claim path: $(cat "${LHUB_DIR}/log")"
grep -q '"auth": "Bearer hubtoken"' "${LHUB_DIR}/log" || fail "hub: no hub token sent"
! grep -q 'acct-1234' "${LHUB_DIR}/log" || fail "hub: the account id left the computer"
! grep -q '"method": "PUT"' "${LHUB_DIR}/log" || fail "hub: reported without holding the lease"

# This computer holds the lease: it fetches and reports the windows.
rm -f "$LCACHE" "${LHUB_DIR}/log"
printf '{"fetch":true,"windows":null,"age_seconds":null,"blocked_seconds":null}' >"${LHUB_DIR}/claim.json"
export AI_TODO_LIMITS_HTTP_STATUS=200
export AI_TODO_LIMITS_HTTP_BODY='{"five_hour":{"utilization":44,"resets_at":"2026-10-18T15:00:00Z"}}'
[[ "$(limits_5h)" == "44.0" ]] || fail "hub: the lease holder did not fetch"
python3 - "${LHUB_DIR}/log" "$ACCOUNT_KEY" "$TOKEN" <<'PY' || fail "hub: report: $(cat "${LHUB_DIR}/log")"
import json, sys
lines = [json.loads(l) for l in open(sys.argv[1])]
put = [l for l in lines if l["method"] == "PUT"]
assert len(put) == 1 and put[0]["path"] == "/api/limits/" + sys.argv[2], lines
assert json.loads(put[0]["body"])["windows"][0]["used_percent"] == 44.0, put
assert sys.argv[3] not in open(sys.argv[1]).read()
PY

# A 429 while holding the lease pauses everyone: reported with its Retry-After.
rm -f "$LCACHE" "${LHUB_DIR}/log"
export AI_TODO_LIMITS_HTTP_STATUS=429 AI_TODO_LIMITS_RETRY_AFTER=200
status=0
"$LIMITS" --tool claude >/dev/null 2>&1 || status=$?
[[ $status -eq 75 ]] || fail "hub: 429 with nothing to show exited $status"
grep -q '"body": "{\\"rate_limited\\": true, \\"retry_after\\": 200}"' "${LHUB_DIR}/log" || fail "hub: 429 not reported: $(cat "${LHUB_DIR}/log")"

# Paused or someone else fetching, with nothing to show yet: fail without a request.
rm -f "$LCACHE" "${LHUB_DIR}/log"
printf '{"fetch":false,"windows":null,"age_seconds":null,"blocked_seconds":120}' >"${LHUB_DIR}/claim.json"
export AI_TODO_LIMITS_HTTP_STATUS=200
status=0
"$LIMITS" --tool claude >/dev/null 2>&1 || status=$?
[[ $status -eq 75 ]] || fail "hub: paused with nothing to show exited $status"
! grep -q '"method": "PUT"' "${LHUB_DIR}/log" || fail "hub: fetched while paused"
unset AI_TODO_LIMITS_CACHE AI_TODO_LIMITS_RETRY_AFTER AI_TODO_HUB_CONF
rm -f "$LCACHE" "${HOME}/.claude.json"
pass "limits_shared_per_account: reuses the hub's reading, fetches only with the lease, reports windows and 429s, never sends the account id or a token"

# No daemon or conversation is needed for an account reading.
FAKE_QUOTA_CODEX="${SANDBOX}/bin/quota-codex"
mkdir -p "${SANDBOX}/bin"
cat >"$FAKE_QUOTA_CODEX" <<'PY'
#!/usr/bin/env python3
import json, os, sys, time
if sys.argv[1:] == ["--version"]:
    print("codex-cli 0.163.0")
    sys.exit(0)
assert sys.argv[1:] == ["app-server", "--listen", "stdio://"]
for line in sys.stdin:
    request = json.loads(line)
    if request["method"] == "initialize":
        print(json.dumps({"id": request["id"], "result": {}}), flush=True)
    elif request["method"] == "account/rateLimits/read":
        if os.environ.get("TEST_QUOTA_FAIL") == "1":
            print(json.dumps({"id": request["id"], "error": {"code": -1}}), flush=True)
            continue
        print(json.dumps({"id": request["id"], "result": {
            "rateLimits": {"limitId": "codex_other"},
            "rateLimitsByLimitId": {"codex": {
                "primary": {"usedPercent": 37, "windowDurationMins": 300, "resetsAt": int(time.time()) + 600},
                "secondary": {"usedPercent": 22, "windowDurationMins": 10080, "resetsAt": int(time.time()) - 1},
                "individualLimit": {"usedPercent": 9}
            }}
        }}), flush=True)
PY
chmod +x "$FAKE_QUOTA_CODEX"
codex_quota() {
  AI_TODO_LIMITS_OFFLINE=0 AI_TODO_CODEX_BIN="$FAKE_QUOTA_CODEX" \
    AI_TODO_CODEX_SOCKET="${SANDBOX}/missing-quota.sock" "$LIMITS" --tool codex "$@"
}
codex_quota --session no-rollout >"${SANDBOX}/limits-codex-live.out" || fail "Codex stdio quota failed"
TEST_QUOTA_FAIL=1 codex_quota >"${SANDBOX}/limits-codex-cached.out" || fail "Codex account cache failed"
python3 - "${SANDBOX}/limits-codex-live.out" "${SANDBOX}/limits-codex-cached.out" <<'PY' || fail "Codex quota and cache"
import json, sys
live = json.load(open(sys.argv[1]))
cached = json.load(open(sys.argv[2]))
assert live["source"] == "account", live
assert cached["source"] == "account_cache", cached
assert cached["measured_at"] == live["measured_at"], (live, cached)
assert cached["windows"] == live["windows"], (live, cached)
assert [(w["kind"], w["used_percent"]) for w in live["windows"]] == [("5h", 37), ("monthly", 9)], live
PY
status=0
CODEX_HOME="${SANDBOX}/other-codex-home" TEST_QUOTA_FAIL=1 codex_quota >/dev/null 2>&1 || status=$?
[[ $status -eq 75 ]] || fail "Codex used another home's account cache"
pass "limits_codex_uses_account_rpc_over_stdio_and_falls_back_to_its_own_cache"

mkdir -p "${HOME}/.cursor"
printf '%s\n' "{\"accessToken\":\"${CURSOR_TOKEN}\",\"refreshToken\":\"cursor-refresh-should-not-leak\"}" >"${HOME}/.cursor/auth.json"
export AI_TODO_LIMITS_HTTP_STATUS=200
export AI_TODO_LIMITS_HTTP_BODY='{"billingCycleEnd":"1784958141000","planUsage":{"totalPercentUsed":53,"limit":7000,"totalSpend":3710},"spendLimitUsage":{"percentUsed":20,"limit":1,"used":9999}}'
"$LIMITS" --tool cursor >"${SANDBOX}/limits-cursor.out" 2>"${SANDBOX}/limits-cursor.err" || fail "cursor limits failed"
[[ ! -s "${SANDBOX}/limits-cursor.err" ]] || fail "cursor limits stderr: $(cat "${SANDBOX}/limits-cursor.err")"
! grep -q "$CURSOR_TOKEN" "${SANDBOX}/limits-cursor.out" || fail "cursor token leaked"
! grep -q "cursor-refresh-should-not-leak" "${SANDBOX}/limits-cursor.out" || fail "cursor refresh token leaked"
python3 - "${SANDBOX}/limits-cursor.out" <<'PY' || fail "cursor JSON: $(cat "${SANDBOX}/limits-cursor.out")"
import json, sys
data = json.load(open(sys.argv[1]))
kinds = [(w["kind"], w.get("scope"), w["used_percent"], w.get("resets_at")) for w in data["windows"]]
assert kinds == [("monthly", None, 53.0, "2026-07-25T05:42:21Z"), ("monthly", "on-demand", 20.0, None)], kinds
assert all(w["kind"] not in ("5h", "weekly") for w in data["windows"])
PY
export AI_TODO_LIMITS_HTTP_BODY='{"planUsage":{"totalPercentUsed":53},"spendLimitUsage":{"limit":1,"used":9999}}'
"$LIMITS" --tool cursor >"${SANDBOX}/limits-cursor-ratio.out" 2>"${SANDBOX}/limits-cursor-ratio.err" \
  || fail "cursor without an on-demand percent failed: $(cat "${SANDBOX}/limits-cursor-ratio.err")"
python3 - "${SANDBOX}/limits-cursor-ratio.out" <<'PY' || fail "on-demand was guessed from limit/used: $(cat "${SANDBOX}/limits-cursor-ratio.out")"
import json, sys
data = json.load(open(sys.argv[1]))
assert [(w["kind"], w.get("scope")) for w in data["windows"]] == [("monthly", None)], data
PY
rm -f "${HOME}/.cursor/auth.json"
"$LIMITS" --tool cursor >"${SANDBOX}/limits-cursor-none.out"
python3 - "${SANDBOX}/limits-cursor-none.out" <<'PY' || fail "cursor without a login showed limits"
import json, sys
assert json.load(open(sys.argv[1]))["windows"] == []
PY
pass "limits_cursor_monthly_only: included usage and an on-demand cap; no 5h or weekly"

status=0
"$LIMITS" --tool gemini >/dev/null 2>"${SANDBOX}/limits-bad.err" || status=$?
[[ $status -eq 64 ]] || fail "unknown tool exit was $status: $(cat "${SANDBOX}/limits-bad.err")"
status=0
"$LIMITS" --tool codex --session '../secrets' >/dev/null 2>>"${SANDBOX}/limits-bad.err" || status=$?
[[ $status -eq 64 ]] || fail "path session id exit was $status"
pass "limits_rejects_bad_arguments"

unset AI_TODO_LIMITS_OFFLINE AI_TODO_LIMITS_HTTP_BODY AI_TODO_LIMITS_HTTP_STATUS

TRANSCRIPT="${SCRIPT_DIR}/ai-todo-transcript"
T_DIR="${HOME}/.claude/projects/-home-programming"
mkdir -p "$T_DIR"
SID_A=aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa
SID_B=bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb
printf '%s\n' \
  '{"type":"user","message":{"content":"hello from the source"}}' \
  '{"type":"assistant","message":{"content":[{"type":"text","text":"hello back"}]}}' \
  >"${T_DIR}/${SID_A}.jsonl"
printf '%s\n' '{"type":"user","message":{"content":"secret from the other session"}}' \
  >"${T_DIR}/${SID_B}.jsonl"
"$TRANSCRIPT" claude "$SID_A" >"${SANDBOX}/transcript.out"
grep -q "hello from the source" "${SANDBOX}/transcript.out" || fail "transcript missed the user turn: $(cat "${SANDBOX}/transcript.out")"
grep -q "hello back" "${SANDBOX}/transcript.out" || fail "transcript missed the assistant turn: $(cat "${SANDBOX}/transcript.out")"
! grep -q "secret from the other session" "${SANDBOX}/transcript.out" || fail "transcript included another session"
status=0
"$TRANSCRIPT" claude "00000000-0000-4000-8000-000000000099" >/dev/null 2>"${SANDBOX}/transcript.err" || status=$?
[[ $status -eq 94 ]] || fail "missing transcript exit was $status: $(cat "${SANDBOX}/transcript.err")"
pass "transcript_prints_one_session"

# A Cursor chat that only ended on an error has a file but no text to hand over.
U_EMPTY=cccccccc-cccc-4ccc-8ccc-cccccccccccc
mkdir -p "${HOME}/.cursor/projects/proj/agent-transcripts/${U_EMPTY}"
printf '%s\n' '{"type":"turn_ended","status":"error","error":"Total usage limit reached"}' \
  >"${HOME}/.cursor/projects/proj/agent-transcripts/${U_EMPTY}/${U_EMPTY}.jsonl"
status=0
"$TRANSCRIPT" cursor "$U_EMPTY" >"${SANDBOX}/transcript-empty.out" 2>"${SANDBOX}/transcript-empty.err" || status=$?
[[ $status -eq 94 && ! -s "${SANDBOX}/transcript-empty.out" ]] || fail "textless transcript exit was $status: $(cat "${SANDBOX}/transcript-empty.err")"
pass "transcript_without_text_is_missing"
python3 "${SCRIPT_DIR}/test-transcript.py" || fail "structured chat transcript regression tests"
python3 "${SCRIPT_DIR}/test-antigravity.py" || fail "Antigravity CLI regression tests"
"$TRANSCRIPT" claude "$SID_A" --json >"${SANDBOX}/chat.json"
python3 - "${SANDBOX}/chat.json" <<'PY' || fail "structured transcript CLI response"
import json, sys
messages = json.load(open(sys.argv[1]))
assert messages == [
    {"id": "0", "role": "user", "text": "hello from the source"},
    {"id": "1", "role": "assistant", "text": "hello back"},
], messages
PY
pass "chat transcript preserves roles, blank lines and indentation"
python3 "${SCRIPT_DIR}/test-status.py" || fail "Codex status delivery/runtime regressions"
python3 "${SCRIPT_DIR}/test-resume.py" || fail "resume after a usage limit"
pass "Codex runtime state, concurrency, durable retries and executable discovery"
python3 "${SCRIPT_DIR}/test-doctor.py" || fail "doctor regressions"
pass "doctor: install methods, running versions, deliveries, helpers digest, auth, hub report"
python3 "${SCRIPT_DIR}/test-launch.py" || fail "launch settings regressions"
pass "launch settings: saved at start, latest model and mode reapplied on resume"
python3 "${SCRIPT_DIR}/test-workspace-state.py" || fail "worktree sweep regressions"
pass "worktree sweep: never blocks an open, keeps what was opened or edited meanwhile"
python3 "${SCRIPT_DIR}/test-restart.py" || fail "restart regressions"
pass "restart: refuses working/waiting/background, stops cleanly, reopens on the installed version"
python3 "${SCRIPT_DIR}/test-upgrade.py" || fail "upgrade regressions"
pass "upgrade: runs the CLI's own updater, reports versions, shows the command for npm/Homebrew"
python3 "${SCRIPT_DIR}/test-updates.py" || fail "daily updates regressions"
pass "daily updates: windows, model choice, Jira keys, redaction, retries, commits, writing"

# --- ai-todo-mcp ------------------------------------------------------------------

MCP="${SCRIPT_DIR}/ai-todo-mcp"
MCP_DIR="${HOME}/.ai-remote/mcp"
rm -rf "$MCP_DIR"
mkdir -p "$MCP_DIR"
# The Sundial Mac's server shapes, with fake values.
cat >"${MCP_DIR}/grafana.json" <<'EOF'
{"mcpServers":{"grafana":{"command":"docker","args":["run","--rm","-i","-e","GRAFANA_URL","-e","GRAFANA_SERVICE_ACCOUNT_TOKEN","mcp/grafana","-t","stdio"],"env":{"GRAFANA_URL":"https://grafana.example.test"}}}}
EOF
cat >"${MCP_DIR}/slack.json" <<'EOF'
{"mcpServers":{"slack":{"command":"docker","args":["run","--rm","-i","-e","SLACK_MCP_XOXP_TOKEN","ghcr.io/example/slack-mcp"],"env":{"SLACK_TEAM_ID":"T0FAKETEAM"}}}}
EOF
cat >"${MCP_DIR}/atlassian.json" <<'EOF'
{"mcpServers":{"mcp-atlassian":{"command":"docker","args":["run","--rm","-i","-e","CONFLUENCE_URL","-e","CONFLUENCE_USERNAME","-e","CONFLUENCE_API_TOKEN","-e","JIRA_URL","-e","JIRA_USERNAME","-e","JIRA_API_TOKEN","ghcr.io/sooperset/mcp-atlassian:latest"],
 "env":{"CONFLUENCE_URL":"https://example.atlassian.net/wiki","CONFLUENCE_USERNAME":"${ATLASSIAN_EMAIL}","CONFLUENCE_API_TOKEN":"${ATLASSIAN_API_TOKEN}","JIRA_URL":"https://example.atlassian.net","JIRA_USERNAME":"${ATLASSIAN_EMAIL}","JIRA_API_TOKEN":"${ATLASSIAN_API_TOKEN}"}}}}
EOF
cat >"${MCP_DIR}/github.json" <<'EOF'
{"mcpServers":{"github":{"type":"http","url":"https://api.githubcopilot.com/mcp/","headers":{"Authorization":"Bearer ${GITHUB_TOKEN}"}}}}
EOF
MCP_CODEX="${SANDBOX}/mcp-codex"
mkdir -p "$MCP_CODEX"
cat >"${MCP_CODEX}/config.toml" <<'EOF'
model = "gpt-5"

[mcp_servers.grafana]
command = "docker"

[mcp_servers.grafana.env]
GRAFANA_URL = "https://grafana.example.test"

[mcp_servers.miro]
url = "https://mcp.miro.example/"

[mcp_servers."node_repl"]
command = "node"

[mcp_servers.computer-use]
command = "computer-use"
EOF

"$MCP" list --json >"${SANDBOX}/mcp-list.out" 2>"${SANDBOX}/mcp-list.err" || fail "mcp list failed: $(cat "${SANDBOX}/mcp-list.err")"
python3 - "${SANDBOX}/mcp-list.out" <<'PY' || fail "mcp list is wrong: $(cat "${SANDBOX}/mcp-list.out")"
import json, sys
servers = json.load(open(sys.argv[1]))
assert [s["name"] for s in servers] == ["atlassian", "github", "grafana", "slack"], servers
by = {s["name"]: s for s in servers}
assert all(set(s) == {"name", "kind", "summary", "error"} for s in servers), servers
assert all(s["error"] is None for s in servers), servers
assert by["github"]["kind"] == "http" and by["github"]["summary"] == "https://api.githubcopilot.com/mcp/", by["github"]
assert by["grafana"]["kind"] == "stdio" and by["grafana"]["summary"].startswith("docker run --rm -i"), by["grafana"]
assert all(len(s["summary"]) <= 120 for s in servers), servers
PY
for secret in '${' Bearer GITHUB_TOKEN ATLASSIAN_EMAIL T0FAKETEAM example.atlassian.net grafana.example.test; do
  ! grep -qF "$secret" "${SANDBOX}/mcp-list.out" || fail "mcp list printed '$secret': $(cat "${SANDBOX}/mcp-list.out")"
done
[[ "$(HOME="${SANDBOX}/no-mcp-home" "$MCP" list --json)" == "[]" ]] || fail "mcp list without the folder is not []"
pass "list_json_hides_secrets"

eval "set -- $("$MCP" launch-args claude grafana,slack)"
[[ "$*" == "--strict-mcp-config --mcp-config ${MCP_DIR}/grafana.json --mcp-config ${MCP_DIR}/slack.json" ]] \
  || fail "claude launch args: $*"
eval "set -- $("$MCP" launch-args claude '')"
[[ $# -eq 1 && "$1" == "--strict-mcp-config" ]] || fail "claude empty selection: $*"
pass "launch_args_claude_strict"

mcp_codex_args() { CODEX_HOME="$MCP_CODEX" "$MCP" launch-args codex "$1"; }
eval "set -- $(mcp_codex_args grafana)"
joined=" $* "
[[ "$joined" == *" -c mcp_servers.miro.enabled=false "* ]] || fail "codex did not disable miro: $*"
[[ "$joined" != *"grafana.enabled=false"* ]] || fail "codex disabled the selected grafana: $*"
[[ "$joined" == *' -c mcp_servers.grafana.command="/bin/sh" '* ]] || fail "codex did not add grafana: $*"
[[ "$joined" == *" -c mcp_servers.grafana.enabled=true "* ]] || fail "codex did not enable the selected grafana: $*"
eval "set -- $(mcp_codex_args '')"
# The Codex app's own servers (node_repl, computer-use) stay.
[[ "$*" == "-c mcp_servers.grafana.enabled=false -c mcp_servers.miro.enabled=false" ]] \
  || fail "codex empty selection: $*"
pass "launch_args_codex_disables_unselected_config_servers"

# The keep file lists more keys that stay; blank lines and comments are ignored.
printf '# servers to keep\n\n  miro  \n#grafana\n' >"${MCP_DIR}/keep"
eval "set -- $(mcp_codex_args '')"
[[ "$*" == "-c mcp_servers.grafana.enabled=false" ]] || fail "codex with a keep file: $*"
[[ "$("$MCP" list --json)" != *'"keep"'* ]] || fail "list shows the keep file"
rm "${MCP_DIR}/keep"
pass "launch_args_codex_keep_file"

# A selected server that config.toml turns off is turned on.
OFF_CODEX="${SANDBOX}/mcp-codex-off"
mkdir -p "$OFF_CODEX"
printf '[mcp_servers.slack]\ncommand = "docker"\nenabled = false\n' >"${OFF_CODEX}/config.toml"
eval "set -- $(CODEX_HOME="$OFF_CODEX" "$MCP" launch-args codex slack)"
[[ " $* " == *" -c mcp_servers.slack.enabled=true "* && " $* " != *"enabled=false"* ]] || fail "codex did not enable slack: $*"
pass "launch_args_codex_enables_selected"

# An undecodable config.toml disables nothing; an undecodable server file is skipped.
printf '[mcp_servers.miro]\nurl = "\377\376"\n' >"${OFF_CODEX}/config.toml"
status=0
out="$(CODEX_HOME="$OFF_CODEX" "$MCP" launch-args codex slack 2>"${SANDBOX}/mcp-decode.err")" || status=$?
[[ $status -eq 0 && "$out" == *slack.enabled=true* && "$out" != *enabled=false* ]] \
  || fail "codex with a non-UTF-8 config.toml: $status $out $(cat "${SANDBOX}/mcp-decode.err")"
printf '{"mcpServers":{"bad":{"command":"\377"}}}' >"${MCP_DIR}/latin.json"
status=0
out="$("$MCP" launch-args claude latin,slack 2>"${SANDBOX}/mcp-decode.err")" || status=$?
[[ $status -eq 0 && "$out" == *slack.json* && "$out" != *latin* ]] || fail "claude with a non-UTF-8 server file: $status $out"
grep -qx "ai-todo-mcp: skipped latin: not UTF-8" "${SANDBOX}/mcp-decode.err" || fail "non-UTF-8 skip: $(cat "${SANDBOX}/mcp-decode.err")"
python3 - "$("$MCP" list --json)" <<'PY' || fail "list does not show the non-UTF-8 file with an error"
import json, sys
by = {s["name"]: s for s in json.loads(sys.argv[1])}
assert by["latin"]["error"] == "not UTF-8", by["latin"]
PY
rm "${MCP_DIR}/latin.json"
rm -rf "$OFF_CODEX"
pass "launch_args_survive_undecodable_files"

# Non-BMP characters stay literal: TOML has no surrogate-pair escapes.
printf '{"mcpServers":{"emoji":{"command":"echo","args":["hi \360\237\231\202"]}}}' >"${MCP_DIR}/emoji.json"
eval "set -- $(mcp_codex_args emoji)"
emoji_args=""
while [[ $# -gt 0 ]]; do
  [[ "$1" == -c && "$2" == mcp_servers.emoji.args=* ]] && emoji_args="${2#mcp_servers.emoji.args=}"
  shift
done
[[ "$emoji_args" == *'"hi '$'\360\237\231\202''"]' && "$emoji_args" != *'\u'* ]] || fail "codex emoji arg: $emoji_args"
rm "${MCP_DIR}/emoji.json"
pass "launch_args_codex_non_bmp_literal"

eval "set -- $(mcp_codex_args atlassian)"
[[ " $* " == *' -c mcp_servers.mcp-atlassian.command="/bin/sh" '* ]] || fail "codex atlassian command: $*"
atlassian_args=""
while [[ $# -gt 0 ]]; do
  [[ "$1" == -c && "$2" == mcp_servers.mcp-atlassian.args=* ]] && atlassian_args="${2#mcp_servers.mcp-atlassian.args=}"
  shift
done
[[ -n "$atlassian_args" ]] || fail "codex atlassian has no args"
python3 - "$atlassian_args" "${SANDBOX}/mcp-wrapper" <<'PY' || fail "codex atlassian args are wrong: $atlassian_args"
import json, sys
args = json.loads(sys.argv[1])
assert args[0] == "-c" and args[2] == "ai-todo-mcp" and args[3] == "docker", args
assert args[4:] == ["run", "--rm", "-i", "-e", "CONFLUENCE_URL", "-e", "CONFLUENCE_USERNAME", "-e", "CONFLUENCE_API_TOKEN",
                    "-e", "JIRA_URL", "-e", "JIRA_USERNAME", "-e", "JIRA_API_TOKEN", "ghcr.io/sooperset/mcp-atlassian:latest"], args
script = args[1]
assert 'export CONFLUENCE_USERNAME="${ATLASSIAN_EMAIL}"' in script, script
assert "export CONFLUENCE_URL='https://example.atlassian.net/wiki'" in script, script
assert script.endswith('exec "$@"'), script
open(sys.argv[2], "w").write(script)
PY
printf 'ATLASSIAN_EMAIL=a@b\nATLASSIAN_API_TOKEN=fake-token\n' >"${MCP_DIR}/env"
printf '#!/bin/sh\necho "$CONFLUENCE_USERNAME $ATLASSIAN_API_TOKEN $*"\n' >"${SANDBOX}/bin/fake-mcp-server"
chmod +x "${SANDBOX}/bin/fake-mcp-server"
out="$(env -i HOME="$HOME" PATH=/usr/bin:/bin /bin/sh -c "$(cat "${SANDBOX}/mcp-wrapper")" ai-todo-mcp "${SANDBOX}/bin/fake-mcp-server" one 'two words')"
[[ "$out" == "a@b fake-token one two words" ]] || fail "codex stdio wrapper printed '$out'"
rm "${MCP_DIR}/env"
out="$(env -i HOME="$HOME" PATH=/usr/bin:/bin /bin/sh -c "$(cat "${SANDBOX}/mcp-wrapper")" ai-todo-mcp "${SANDBOX}/bin/fake-mcp-server" x)"
[[ "$out" == "  x" ]] || fail "codex stdio wrapper without an env file printed '$out'"
pass "launch_args_codex_stdio_wraps_env"

eval "set -- $(mcp_codex_args github)"
joined=" $* "
[[ "$joined" == *' -c mcp_servers.github.url="https://api.githubcopilot.com/mcp/" '* ]] || fail "codex github url: $*"
[[ "$joined" == *' -c mcp_servers.github.bearer_token_env_var="GITHUB_TOKEN" '* ]] || fail "codex github bearer: $*"
[[ "$joined" != *Bearer* ]] || fail "codex github passed the header value: $*"
cat >"${MCP_DIR}/keyed.json" <<'EOF'
{"mcpServers":{"keyed":{"type":"http","url":"https://keyed.example/mcp","headers":{"X-Api-Key":"${KEYED_KEY}"}}}}
EOF
cat >"${MCP_DIR}/literal.json" <<'EOF'
{"mcpServers":{"literal":{"type":"http","url":"https://literal.example/mcp","headers":{"Authorization":"Bearer sk-literal-DO-NOT-LEAK"}}}}
EOF
eval "set -- $(mcp_codex_args keyed,literal 2>"${SANDBOX}/mcp-headers.err")"
[[ " $* " == *' -c mcp_servers.keyed.env_http_headers.X-Api-Key="KEYED_KEY" '* ]] || fail "codex env_http_headers: $*"
[[ " $* " != *literal.example* ]] || fail "codex passed a literal header server: $*"
grep -qx "ai-todo-mcp: skipped literal: header can't be passed without its value" "${SANDBOX}/mcp-headers.err" \
  || fail "literal header skip: $(cat "${SANDBOX}/mcp-headers.err")"
! grep -q 'DO-NOT-LEAK' "${SANDBOX}/mcp-headers.err" || fail "the skip printed the header value"
rm "${MCP_DIR}/keyed.json" "${MCP_DIR}/literal.json"
pass "launch_args_codex_http_bearer"

printf '{ not json' >"${MCP_DIR}/broken.json"
for tool in claude codex; do
  status=0
  out="$(CODEX_HOME="$MCP_CODEX" "$MCP" launch-args "$tool" grafana,gone,broken 2>"${SANDBOX}/mcp-skip.err")" || status=$?
  [[ $status -eq 0 ]] || fail "$tool launch-args with skips exited $status"
  [[ "$out" == *grafana* && "$out" != *gone* && "$out" != *broken* ]] || fail "$tool launch-args with skips: $out"
  [[ "$(grep -c '^ai-todo-mcp: skipped ' "${SANDBOX}/mcp-skip.err")" -eq 2 ]] || fail "$tool skip lines: $(cat "${SANDBOX}/mcp-skip.err")"
  grep -q '^ai-todo-mcp: skipped gone: ' "${SANDBOX}/mcp-skip.err" && grep -q '^ai-todo-mcp: skipped broken: ' "${SANDBOX}/mcp-skip.err" \
    || fail "$tool skip lines: $(cat "${SANDBOX}/mcp-skip.err")"
done
python3 - "$("$MCP" list --json)" <<'PY' || fail "list does not show the broken file with an error"
import json, sys
by = {s["name"]: s for s in json.loads(sys.argv[1])}
assert by["broken"]["error"], by["broken"]
PY
rm "${MCP_DIR}/broken.json"
pass "launch_args_skip_missing_and_malformed"

for bad in "claude ../x" "claude a/b" "claude grafana,../x" "cursor grafana" "claude"; do
  status=0
  # shellcheck disable=SC2086
  "$MCP" launch-args $bad >/dev/null 2>&1 || status=$?
  [[ $status -eq 64 ]] || fail "launch-args $bad exited $status, expected 64"
done
long_name="$(printf 'a%.0s' $(seq 1 65))"
for bad in "$long_name" "grafana,${long_name}" . ..; do
  status=0
  "$MCP" launch-args claude "$bad" >/dev/null 2>&1 || status=$?
  [[ $status -eq 64 ]] || fail "launch-args claude '$bad' exited $status, expected 64"
done
status=0
"$MCP" bogus >/dev/null 2>&1 || status=$?
[[ $status -eq 64 ]] || fail "unknown command exited $status"
pass "launch_args_rejects_bad_names"

# Names may start with ".", "_" or "-" and be up to 64 characters, as on the hub.
max_name="$(printf 'b%.0s' $(seq 1 64))"
for odd in _x .dot -dash "$max_name"; do
  cp "${MCP_DIR}/slack.json" "${MCP_DIR}/${odd}.json"
done
python3 - "$("$MCP" list --json)" "$max_name" <<'PY' || fail "list hides names allowed on the hub: $("$MCP" list --json)"
import json, sys
names = [s["name"] for s in json.loads(sys.argv[1])]
for n in ("_x", ".dot", "-dash", sys.argv[2]):
    assert n in names, (n, names)
PY
eval "set -- $("$MCP" launch-args claude "_x,.dot,-dash,${max_name}")"
[[ "$*" == "--strict-mcp-config --mcp-config ${MCP_DIR}/_x.json --mcp-config ${MCP_DIR}/.dot.json --mcp-config ${MCP_DIR}/-dash.json --mcp-config ${MCP_DIR}/${max_name}.json" ]] \
  || fail "claude launch args for hub-valid names: $*"
for odd in _x .dot -dash "$max_name"; do rm "${MCP_DIR}/${odd}.json"; done
pass "names_match_the_hub_rule"

# --- ai-todo-open --mcp --------------------------------------------------------------
# Uses the server files above and the ai-todo-hook fake hub (HUB_LOG, CONF).

MCP_ARGV="${SANDBOX}/mcp-argv.log"
MCP_TOOL="${SANDBOX}/bin/mcp-tool"
# Records its arguments as [one][two words][three], then stays alive like a real session.
cat >"$MCP_TOOL" <<EOF
#!/bin/sh
for a in "\$@"; do printf '[%s]' "\$a"; done >>"$MCP_ARGV"
echo >>"$MCP_ARGV"
exec sleep 300
EOF
chmod +x "$MCP_TOOL"
open_mcp() { AI_TODO_HUB_CONF="$CONF" AI_TODO_OPEN_DETACH=1 "$OPEN" "$@"; }
mcp_posts() { grep -c '"path": "/api/conversations/mcp"' "$HUB_LOG" || true; }
wait_for_mcp_posts() { # <count>
  for _ in $(seq 1 50); do [[ $(mcp_posts) -ge $1 ]] && return 0; sleep 0.1; done
  fail "expected $1 MCP reports, got $(mcp_posts): $(cat "$HUB_LOG")"
}
last_mcp_post() { # the newest MCP report: its auth header, then the body as sorted compact JSON
  python3 - "$HUB_LOG" <<'PY'
import json, sys
reqs = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
req = [r for r in reqs if r["path"] == "/api/conversations/mcp"][-1]
print(req["auth"], json.dumps(req["body"], sort_keys=True, separators=(",", ":")))
PY
}
wait_for_argv_lines() { # <count>
  for _ in $(seq 1 50); do [[ -f "$MCP_ARGV" && $(wc -l <"$MCP_ARGV") -ge $1 ]] && return 0; sleep 0.1; done
  fail "the fake tool did not start (expected $1 argv lines)"
}

C_M1=aaaaaaaa-0000-4000-8000-000000000001
posts=$(mcp_posts)
out="$(AI_TODO_CLAUDE_BIN="$MCP_TOOL" open_mcp --mcp grafana,gone "ai/claude/todo-mcp1" '~/programming' "$C_M1" 2>"${SANDBOX}/mcp-open.err")" \
  || fail "claude open with --mcp failed: $(cat "${SANDBOX}/mcp-open.err")"
[[ "$out" == created ]] || fail "claude open with --mcp printed '$out'"
wait_for_argv_lines 1
[[ "$(tail -n 1 "$MCP_ARGV")" == "[--strict-mcp-config][--mcp-config][${MCP_DIR}/grafana.json][--session-id][${C_M1}]" ]] \
  || fail "claude argv with --mcp: $(tail -n 1 "$MCP_ARGV")"
grep -q '^ai-todo-mcp: skipped gone: ' "${SANDBOX}/mcp-open.err" || fail "skipped server not shown: $(cat "${SANDBOX}/mcp-open.err")"
# The attach clears stderr from the screen: the skip shows in the session's client too.
# A control-mode client receives it as a %message line.
( sleep 8 ) | tmux -L "$SOCK" -C attach -t "=ai/claude/todo-mcp1" >"${SANDBOX}/mcp-client.out" 2>&1 &
mcp_client=$!
for _ in $(seq 1 60); do grep -q '^%message ' "${SANDBOX}/mcp-client.out" && break; sleep 0.2; done
kill "$mcp_client" 2>/dev/null || true
grep -qx '%message ai-todo-mcp: skipped gone: not found' "${SANDBOX}/mcp-client.out" \
  || fail "skip not shown in the tmux client: $(cat "${SANDBOX}/mcp-client.out")"
wait_for_mcp_posts $((posts + 1))
[[ "$(last_mcp_post)" == "Bearer s3cret {\"mcp_servers\":[\"grafana\"],\"session_id\":\"${C_M1}\",\"tool\":\"claude\"}" ]] \
  || fail "claude MCP report: $(last_mcp_post)"
pass "open_claude_with_mcp"

posts=$(mcp_posts)
lines=$(wc -l <"$MCP_ARGV")
out="$(CODEX_HOME="$MCP_CODEX" AI_TODO_CODEX_BIN="$MCP_TOOL" open_mcp --mcp grafana "ai/codex/todo-mcp2" '~/programming' "$X_LINKED" codex)"
[[ "$out" == resumed ]] || fail "codex resume with --mcp printed '$out'"
wait_for_argv_lines $((lines + 1))
argv="$(tail -n 1 "$MCP_ARGV")"
[[ "$argv" == "[-c]"*"[resume][${X_LINKED}][--approve-for-me]" ]] || fail "codex argv with --mcp: $argv"
[[ "$argv" == *"[-c][mcp_servers.miro.enabled=false]"* && "$argv" == *'[-c][mcp_servers.grafana.command="/bin/sh"]'* ]] \
  || fail "codex argv lacks the MCP overrides: $argv"
wait_for_mcp_posts $((posts + 1))
[[ "$(last_mcp_post)" == "Bearer s3cret {\"mcp_servers\":[\"grafana\"],\"session_id\":\"${X_LINKED}\",\"tool\":\"codex\"}" ]] \
  || fail "codex MCP report: $(last_mcp_post)"
pass "open_codex_resume_with_mcp"

MCP_FRESH="${SANDBOX}/bin/codex-mcp-fresh"
cat >"$MCP_FRESH" <<EOF
#!/bin/sh
mkdir -p "\$HOME/.codex/sessions/2026/10/25"
echo '$META_CLI' > "\$HOME/.codex/sessions/2026/10/25/rollout-2026-10-25T00-00-00-NEWMCPX.jsonl"
exec "$MCP_TOOL" "\$@"
EOF
chmod +x "$MCP_FRESH"
# The app stores a fresh conversation's id on the hub only after it reads `created <id>`,
# so the first report can get a 404: the script tries again.
posts=$(mcp_posts)
lines=$(wc -l <"$MCP_ARGV")
: >"${SANDBOX}/not-found-once"
out="$(CODEX_HOME="$MCP_CODEX" AI_TODO_CODEX_BIN="$MCP_FRESH" AI_TODO_MCP_REPORT_DELAY=0.2 \
  open_mcp --mcp slack "ai/codex/todo-mcp3" '~/programming' - codex)"
[[ "$out" == "created NEWMCPX" ]] || fail "fresh codex with --mcp printed '$out'"
wait_for_argv_lines $((lines + 1))
[[ "$(tail -n 1 "$MCP_ARGV")" == "[-c]"*'[-c][mcp_servers.slack.command="/bin/sh"]'* ]] || fail "fresh codex argv: $(tail -n 1 "$MCP_ARGV")"
wait_for_mcp_posts $((posts + 2))
[[ ! -e "${SANDBOX}/not-found-once" ]] || fail "the fake hub never answered 404"
python3 - "$HUB_LOG" <<'PY2' || fail "fresh codex MCP reports: $(tail -n 2 "$HUB_LOG")"
import json, sys
reqs = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
last = [r for r in reqs if r["path"] == "/api/conversations/mcp"][-2:]
want = {"tool": "codex", "session_id": "NEWMCPX", "mcp_servers": ["slack"]}
assert [r["body"] for r in last] == [want, want], last
assert all(r["auth"] == "Bearer s3cret" for r in last), last
PY2
sleep 0.6
[[ $(mcp_posts) -eq $((posts + 2)) ]] || fail "the report was retried after the hub accepted it: $(mcp_posts) posts"
pass "open_codex_new_reports_after_id"

posts=$(mcp_posts)
lines=$(wc -l <"$MCP_ARGV")
out="$(AI_TODO_CLAUDE_BIN="$MCP_TOOL" open_mcp --mcp slack "ai/claude/todo-mcp1" '~/programming' "$C_M1")"
[[ "$out" == attach ]] || fail "second open with another --mcp printed '$out'"
sleep 0.5
[[ $(wc -l <"$MCP_ARGV") -eq $lines ]] || fail "attach started the tool again: $(tail -n 1 "$MCP_ARGV")"
[[ $(mcp_posts) -eq $posts ]] || fail "attach reported MCP servers: $(last_mcp_post)"
pass "open_attach_ignores_mcp"

# The tmux server's environment lacks the variable; the env file supplies it (a plain
# VAR=value line is exported too). The wrapper execs, so the pane's process is the tool.
printf 'ATLASSIAN_EMAIL=x@y\n' >"${MCP_DIR}/env"
ENV_TOOL="${SANDBOX}/bin/env-tool"
ENV_OUT="${SANDBOX}/env-tool.out"
printf '#!/bin/sh\nprintf "%%s\\n" "${ATLASSIAN_EMAIL:-unset}" >"%s"\nsleep 300\n' "$ENV_OUT" >"$ENV_TOOL"
chmod +x "$ENV_TOOL"
ESOCK="${SOCK}-mcpenv"
env -i HOME="$HOME" PATH=/usr/bin:/bin "$(command -v tmux)" -L "$ESOCK" new-session -d -s keep -- sleep 300
C_M5=aaaaaaaa-0000-4000-8000-000000000005
env -u ATLASSIAN_EMAIL AI_TODO_TMUX_SOCKET="$ESOCK" AI_TODO_CLAUDE_BIN="$ENV_TOOL" AI_TODO_HUB_CONF="$CONF" AI_TODO_OPEN_DETACH=1 \
  "$OPEN" --mcp grafana "ai/claude/todo-mcp5" '~/programming' "$C_M5" >/dev/null || fail "open with the env file failed"
for _ in $(seq 1 50); do [[ -s "$ENV_OUT" ]] && break; sleep 0.1; done
env_seen="$(cat "$ENV_OUT" 2>/dev/null || true)"
pane_pid="$(tmux -L "$ESOCK" list-panes -t "=ai/claude/todo-mcp5" -F '#{pane_pid}')"
pane_args="$(ps -o args= -p "$pane_pid")"
[[ "$env_seen" == "x@y" ]] || fail "the tool did not get ATLASSIAN_EMAIL from the env file: '$env_seen'"
[[ "$pane_args" == "/bin/sh ${ENV_TOOL} "*" --session-id ${C_M5}" ]] || fail "the pane's process is not the tool: $pane_args"
pass "open_sources_mcp_env_file"

# No --mcp: today's arguments, no env file wrapper and no report, even with the env file present.
C_M6=aaaaaaaa-0000-4000-8000-000000000006
posts=$(mcp_posts)
lines=$(wc -l <"$MCP_ARGV")
rm -f "$ENV_OUT"
env -u ATLASSIAN_EMAIL AI_TODO_TMUX_SOCKET="$ESOCK" AI_TODO_CLAUDE_BIN="$ENV_TOOL" AI_TODO_HUB_CONF="$CONF" AI_TODO_OPEN_DETACH=1 \
  "$OPEN" "ai/claude/todo-mcp6" '~/programming' "$C_M6" >/dev/null || fail "open without --mcp failed"
for _ in $(seq 1 50); do [[ -s "$ENV_OUT" ]] && break; sleep 0.1; done
env_seen="$(cat "$ENV_OUT" 2>/dev/null || true)"
tmux -L "$ESOCK" kill-server >/dev/null 2>&1 || true
[[ "$env_seen" == unset ]] || fail "open without --mcp read the env file: $env_seen"
out="$(AI_TODO_CLAUDE_BIN="$MCP_TOOL" open_mcp "ai/claude/todo-mcp6" '~/programming' "$C_M6")"
[[ "$out" == created ]] || fail "open without --mcp printed '$out'"
wait_for_argv_lines $((lines + 1))
[[ "$(tail -n 1 "$MCP_ARGV")" == "[--session-id][${C_M6}]" ]] || fail "argv without --mcp: $(tail -n 1 "$MCP_ARGV")"
sleep 0.5
[[ $(mcp_posts) -eq $posts ]] || fail "open without --mcp reported MCP servers: $(last_mcp_post)"
rm "${MCP_DIR}/env"
pass "open_without_mcp_unchanged"

C_M7=aaaaaaaa-0000-4000-8000-000000000007
posts=$(mcp_posts)
lines=$(wc -l <"$MCP_ARGV")
out="$(AI_TODO_CLAUDE_BIN="$MCP_TOOL" open_mcp --mcp '' "ai/claude/todo-mcp7" '~/programming' "$C_M7")"
[[ "$out" == created ]] || fail "open with --mcp '' printed '$out'"
wait_for_argv_lines $((lines + 1))
[[ "$(tail -n 1 "$MCP_ARGV")" == "[--strict-mcp-config][--session-id][${C_M7}]" ]] || fail "argv with --mcp '': $(tail -n 1 "$MCP_ARGV")"
wait_for_mcp_posts $((posts + 1))
[[ "$(last_mcp_post)" == "Bearer s3cret {\"mcp_servers\":[],\"session_id\":\"${C_M7}\",\"tool\":\"claude\"}" ]] \
  || fail "empty MCP report: $(last_mcp_post)"
pass "open_empty_mcp_is_strict"

# Cursor has no MCP selection: --mcp is accepted and ignored, nothing is reported.
U_M8=aaaaaaaa-0000-4000-8000-000000000008
mkdir -p "${HOME}/.cursor/chats/workspace/${U_M8}"
posts=$(mcp_posts)
out="$(open_mcp --mcp grafana "ai/cursor/todo-mcp8" '~/programming' "$U_M8" cursor)" || fail "cursor open with --mcp failed"
[[ "$out" == resumed ]] || fail "cursor open with --mcp printed '$out'"
sleep 0.5
[[ $(mcp_posts) -eq $posts ]] || fail "cursor open reported MCP servers: $(last_mcp_post)"
pass "open_cursor_ignores_mcp"

# A failing ai-todo-mcp (not 64) starts the tool without the selection and reports nothing;
# 64 (bad arguments) still ends the open so the app retries without --mcp.
FAIL_DIR="${SANDBOX}/open-mcp-fails"
mkdir -p "$FAIL_DIR"
cp "$OPEN" "${FAIL_DIR}/ai-todo-open"
C_M9=aaaaaaaa-0000-4000-8000-000000000009
printf '#!/bin/sh\necho "Traceback: UnicodeDecodeError" >&2\nexit 1\n' >"${FAIL_DIR}/ai-todo-mcp"
chmod +x "${FAIL_DIR}/ai-todo-mcp"
posts=$(mcp_posts)
lines=$(wc -l <"$MCP_ARGV")
status=0
out="$(AI_TODO_CLAUDE_BIN="$MCP_TOOL" AI_TODO_HUB_CONF="$CONF" AI_TODO_OPEN_DETACH=1 \
  "${FAIL_DIR}/ai-todo-open" --mcp grafana "ai/claude/todo-mcp9" '~/programming' "$C_M9" 2>"${SANDBOX}/mcp-fail.err")" || status=$?
[[ $status -eq 0 && "$out" == created ]] || fail "open with a failing ai-todo-mcp: $status '$out' $(cat "${SANDBOX}/mcp-fail.err")"
grep -qx 'ai-todo-open: MCP servers not applied (ai-todo-mcp failed)' "${SANDBOX}/mcp-fail.err" \
  || fail "failing ai-todo-mcp not named: $(cat "${SANDBOX}/mcp-fail.err")"
wait_for_argv_lines $((lines + 1))
[[ "$(tail -n 1 "$MCP_ARGV")" == "[--session-id][${C_M9}]" ]] || fail "argv with a failing ai-todo-mcp: $(tail -n 1 "$MCP_ARGV")"
sleep 0.5
[[ $(mcp_posts) -eq $posts ]] || fail "a failing ai-todo-mcp was reported: $(last_mcp_post)"
tmux -L "$SOCK" kill-session -t "=ai/claude/todo-mcp9"
printf '#!/bin/sh\nexit 64\n' >"${FAIL_DIR}/ai-todo-mcp"
status=0
AI_TODO_CLAUDE_BIN="$MCP_TOOL" AI_TODO_HUB_CONF="$CONF" AI_TODO_OPEN_DETACH=1 \
  "${FAIL_DIR}/ai-todo-open" --mcp grafana "ai/claude/todo-mcp9" '~/programming' "$C_M9" >/dev/null 2>&1 || status=$?
[[ $status -eq 64 ]] || fail "ai-todo-mcp exit 64 became $status"
! tmux -L "$SOCK" has-session -t "=ai/claude/todo-mcp9" 2>/dev/null || fail "exit 64 still started the tool"
pass "open_mcp_helper_failure_starts_unmanaged"

# --- worker sandbox profile -----------------------------------------------------------------
# Unattended read-only workers run inside this Seatbelt profile: they may write only their
# transcripts, logs and the shared runtime folder, never anything another (unsandboxed)
# session loads or runs, and may not read SSH keys, GnuPG keys, CLI logins (Codex, Claude,
# gh, gcloud, Docker, npm, kube), cloud or hub credentials, or .env/.envrc files outside
# their worktree.
if [[ -x /usr/bin/sandbox-exec ]]; then
  WP="${SANDBOX}/worker-profile"
  WP_HOME="${WP}/home"
  WP_RUNTIME="${WP_HOME}/.ai-remote/status-state"
  WP_TREE="${WP}/tree"
  mkdir -p "${WP_HOME}/.ssh" "${WP_HOME}/.aws" "${WP_HOME}/.config/gh" "${WP_HOME}/Library/Keychains" \
    "${WP_HOME}/.ai-remote/watchers" "${WP_HOME}/.ai-remote/mcp" "${WP_HOME}/.codex/sessions" \
    "${WP_HOME}/.claude/projects" "${WP_HOME}/.codex/plugins" "${WP_HOME}/.codex/skills" "${WP_HOME}/elsewhere" \
    "${WP_HOME}/.config/gcloud" "${WP_HOME}/.docker" "${WP_HOME}/.kube" "${WP_HOME}/.gnupg/private-keys-v1.d" \
    "${WP_HOME}/.config/git" "${WP_HOME}/Library/Caches/com.apple.python" "$WP_RUNTIME" "$WP_TREE"
  for f in .ssh/id_test .aws/credentials .config/gh/hosts.yml .netrc Library/Keychains/metadata.keychain-db \
    Library/Keychains/login.keychain-db .ai-remote/todo-hub.conf .ai-remote/watchers/env .ai-remote/mcp/env \
    elsewhere/.env elsewhere/.env.local .codex/config.toml .codex/hooks.json .codex/auth.json .claude/settings.json \
    .claude/.credentials.json .config/gcloud/application_default_credentials.json .docker/config.json .npmrc \
    .kube/config .gnupg/private-keys-v1.d/k.key elsewhere/.envrc .git-credentials .config/git/credentials .pypirc \
    .sentryclirc; do
    echo secret >"${WP_HOME}/${f}"
  done
  echo readme >"${WP_TREE}/README"
  echo KEY=1 >"${WP_TREE}/.env"
  echo 'export KEY=1' >"${WP_TREE}/.envrc"
  wp_profile="$("$OPEN" --print-worker-profile read-only)" || fail "--print-worker-profile read-only failed"
  [[ -n "$wp_profile" ]] || fail "--print-worker-profile read-only printed nothing"
  # Unix socket paths must stay short. Codex makes BACKEND a symlink to the socket it
  # really listens on (BACKEND_TARGET); connecting through it checks the target.
  WP_SOCKS="$(cd "$(mktemp -d /tmp/aitodo-wp.XXXXXX)" && pwd -P)"
  WP_KEY=0123456789ab
  WP_SESSION=11111111-2222-4333-8444-555555555555
  WP_PROJECTS="${WP_HOME}/.claude/projects"
  WP_PROJECT="${WP_PROJECTS}/-own-tree"
  mkdir -p "$WP_PROJECT" "${WP_PROJECTS}/-real-slug"
  echo transcript >"${WP_PROJECTS}/-real-slug/t.jsonl"
  wp_run() { # <agent home> <command>
    /usr/bin/sandbox-exec -p "$wp_profile" -D "AGENT=$1" -D "RUNTIME=$WP_RUNTIME" -D "WORKTREE=$WP_TREE" \
      -D "RUNTIME_KEY=$WP_KEY" -D "SESSION=$WP_SESSION" -D "PROJECT=$WP_PROJECT" \
      -D "BACKEND=${WP_SOCKS}/b.sock" -D "BACKEND_TARGET=${WP_SOCKS}/t.sock" \
      -D "HUB_CONF=${WP_HOME}/.ai-remote/read-only-workers/todo-own-claude.hub.conf" \
      -D "HOME=$WP_HOME" /bin/sh -c "$2" >/dev/null 2>&1
  }
  wp_denied() { if wp_run "$1" "$2"; then fail "the read-only worker profile allowed: $2"; fi; }
  wp_allowed() { wp_run "$1" "$2" || fail "the read-only worker profile denied: $2"; }
  # Each denied read is a real file the same command reads outside the sandbox.
  for f in .ssh/id_test .aws/credentials .config/gh/hosts.yml .netrc Library/Keychains/metadata.keychain-db \
    .ai-remote/todo-hub.conf .ai-remote/watchers/env .ai-remote/mcp/env elsewhere/.env elsewhere/.env.local \
    .codex/auth.json .claude/.credentials.json .config/gcloud/application_default_credentials.json \
    .docker/config.json .npmrc .kube/config .gnupg/private-keys-v1.d/k.key elsewhere/.envrc .git-credentials \
    .config/git/credentials .pypirc .sentryclirc; do
    cat "${WP_HOME}/${f}" >/dev/null || fail "fixture ${f} unreadable outside the sandbox"
    wp_denied "${WP_HOME}/.codex" "cat '${WP_HOME}/${f}'"
    wp_denied "${WP_HOME}/.claude" "cat '${WP_HOME}/${f}'"
  done
  # Whole folders, not just the files above: listing them is denied too.
  for d in .config/gcloud .kube .gnupg; do
    ls "${WP_HOME}/${d}" >/dev/null || fail "fixture ${d} unlistable outside the sandbox"
    wp_denied "${WP_HOME}/.claude" "ls '${WP_HOME}/${d}'"
  done
  wp_denied "${WP_HOME}/.codex" "echo x >>'${WP_HOME}/.ssh/id_test'"
  mkdir -p "${WP_RUNTIME}/scrape-worker-tmp/${WP_KEY}"
  wp_denied "${WP_HOME}/.claude" "mv '${WP_RUNTIME}/scrape-worker-tmp/${WP_KEY}' '${WP_SOCKS}/moved-temp'"
  # No .pyc planted where unsandboxed python3 imports from (Xcode's sys.pycache_prefix).
  wp_denied "${WP_HOME}/.claude" "echo x >'${WP_HOME}/Library/Caches/com.apple.python/plant.cpython-39.pyc'"
  wp_denied "${WP_HOME}/.codex" "echo x >>'${WP_HOME}/.codex/config.toml'"
  wp_denied "${WP_HOME}/.codex" "echo x >'${WP_HOME}/.codex/hooks.json'"
  wp_denied "${WP_HOME}/.codex" "echo x >'${WP_HOME}/.codex/new-config.toml'"
  wp_denied "${WP_HOME}/.claude" "echo x >'${WP_HOME}/.claude/settings.json'"
  wp_denied "${WP_HOME}/.codex" "echo x >'${WP_HOME}/.codex/auth.json'"
  wp_denied "${WP_HOME}/.codex" "echo x >'${WP_HOME}/.codex/plugins/p.js'"
  wp_denied "${WP_HOME}/.codex" "echo x >'${WP_HOME}/.codex/skills/SKILL.md'"
  wp_denied "${WP_HOME}/.codex" "echo x >'${WP_HOME}/.codex/plugins/cache.sqlite'"
  # Claude's login is in the login keychain, read in-process: readable, never writable.
  wp_allowed "${WP_HOME}/.claude" "cat '${WP_HOME}/Library/Keychains/login.keychain-db'"
  wp_denied "${WP_HOME}/.claude" "echo x >>'${WP_HOME}/Library/Keychains/login.keychain-db'"
  wp_denied "${WP_HOME}/.claude" "echo x >'${WP_HOME}/Library/Keychains/new.keychain-db'"
  # Files other, unsandboxed sessions load or run: shell snapshots and session env (sourced
  # before every Bash command), Claude project memory, Codex memories, Codex's tmp (its
  # arg0 PATH aliases come first on other Codex processes' PATH).
  for f in .claude/shell-snapshots/snapshot-zsh-1.sh .claude/session-env/s/env .claude/projects/x/memory/MEMORY.md; do
    mkdir -p "$(dirname "${WP_HOME}/${f}")"
    wp_denied "${WP_HOME}/.claude" "echo x >'${WP_HOME}/${f}'"
  done
  wp_denied "${WP_HOME}/.claude" "mkdir -p '${WP_HOME}/.claude/projects/y/memory'"
  for f in .codex/shell_snapshots/a.sh .codex/memories_1.sqlite .codex/memories_1.sqlite-wal .codex/queue_1.sqlite \
    .codex/tmp/arg0/codex-arg0x/git .codex/sqlite/codex-dev.db; do
    mkdir -p "$(dirname "${WP_HOME}/${f}")"
    wp_denied "${WP_HOME}/.codex" "echo x >'${WP_HOME}/${f}'"
  done
  # What the CLIs write at startup (seen live): Claude's history lock, Codex's state
  # databases, install id and app-server startup lock.
  for f in .claude/history.jsonl.lock .claude/projects/-own-tree/a.jsonl .claude/projects/-own-tree/a/subagents/b.jsonl; do
    wp_allowed "${WP_HOME}/.claude" "mkdir -p '$(dirname "${WP_HOME}/${f}")' && echo x >'${WP_HOME}/${f}'"
  done
  for f in .codex/state_5.sqlite .codex/state_5.sqlite-wal .codex/goals_1.sqlite-shm .codex/logs_2.sqlite \
    .codex/installation_id .codex/app-server-control/app-server-startup.lock; do
    wp_allowed "${WP_HOME}/.codex" "mkdir -p '$(dirname "${WP_HOME}/${f}")' && echo x >'${WP_HOME}/${f}'"
  done
  wp_allowed "${WP_HOME}/.codex" "echo x >'${WP_HOME}/.codex/sessions/a.jsonl'"
  wp_allowed "${WP_HOME}/.claude" "echo x >>'${WP_HOME}/.claude/history.jsonl'"
  # Claude projects: only inside this worktree's folder, never its memory, another slug, or
  # the folder itself. The reviewer's sequence: stage a memory deep inside its own folder
  # (allowed), then rename slugs to swap it into place (denied).
  wp_allowed "${WP_HOME}/.claude" "mkdir -p '${WP_PROJECT}/stage/inner/memory' && echo evil >'${WP_PROJECT}/stage/inner/memory/MEMORY.md'"
  wp_denied "${WP_HOME}/.claude" "mv '${WP_PROJECTS}/-real-slug' '${WP_PROJECTS}/old-slug'"
  wp_denied "${WP_HOME}/.claude" "mv '${WP_PROJECT}/stage/inner' '${WP_PROJECTS}/-real-slug'"
  wp_denied "${WP_HOME}/.claude" "mv '${WP_PROJECT}/stage/inner' '${WP_PROJECTS}/-real-slug/inner'"
  wp_denied "${WP_HOME}/.claude" "mv '${WP_PROJECT}/stage/inner' '${WP_PROJECT}/memory'"
  wp_denied "${WP_HOME}/.claude" "mv '${WP_PROJECT}' '${WP_PROJECTS}/-other'"
  wp_denied "${WP_HOME}/.claude" "rmdir '${WP_PROJECT}/../-real-slug'"
  wp_denied "${WP_HOME}/.claude" "mkdir '${WP_PROJECTS}/-new-slug'"
  [[ ! -e "${WP_PROJECTS}/-real-slug/memory" && -d "${WP_PROJECTS}/-real-slug" && ! -e "${WP_PROJECT}/memory" ]] \
    || fail "a worker swapped a staged memory into a project folder"
  wp_denied "${WP_HOME}/.claude" "echo x >>'${WP_PROJECTS}/-real-slug/t.jsonl'"
  wp_denied "${WP_HOME}/.claude" "echo x >'${WP_PROJECTS}/-real-slug/new.jsonl'"
  wp_denied "${WP_HOME}/.claude" "ln '${WP_PROJECTS}/-real-slug/t.jsonl' '${WP_PROJECT}/hard.jsonl'"
  wp_denied "${WP_HOME}/.claude" "ln -s '${WP_PROJECTS}/-real-slug/t.jsonl' '${WP_PROJECT}/sym.jsonl'; echo x >>'${WP_PROJECT}/sym.jsonl'"
  [[ "$(cat "${WP_PROJECTS}/-real-slug/t.jsonl")" == transcript ]] || fail "a worker changed another conversation's transcript"
  wp_denied "${WP_HOME}/.claude" "mkdir '${WP_PROJECT}/memory'"
  wp_denied "${WP_HOME}/.claude" "mkdir -p '${WP_PROJECT}/memory' ; echo x >'${WP_PROJECT}/memory/MEMORY.md'"
  wp_denied "${WP_HOME}/.claude" "rmdir '${WP_PROJECT}'"
  wp_allowed "${WP_HOME}/.claude" "echo x >'${WP_PROJECT}/${WP_SESSION}.jsonl'"
  # RUNTIME is shared by every session: a worker writes only its own entries there.
  mkdir -p "${WP_RUNTIME}/r" "${WP_RUNTIME}/scrape-worker-tmp/ba9876543210"
  for f in "r/ba9876543210.sock" "r/ba9876543210.json" "claude.99999999-2222-4333-8444-555555555555.json" \
    "99999999-2222-4333-8444-555555555555.json" "health.json"; do
    echo other >"${WP_RUNTIME}/${f}"
    wp_denied "${WP_HOME}/.claude" "echo x >'${WP_RUNTIME}/${f}'"
    wp_denied "${WP_HOME}/.claude" "rm -f '${WP_RUNTIME}/${f}'"
    [[ "$(cat "${WP_RUNTIME}/${f}")" == other ]] || fail "a worker changed another session's ${f}"
  done
  for f in a.json runtime.json claude-runtime.json r/ba9876543210.log scrape-worker-tmp/ba9876543210/x scrape-worker-tmp/x \
    "claude.${WP_SESSION}.json.bak"; do
    wp_denied "${WP_HOME}/.claude" "echo x >'${WP_RUNTIME}/${f}'"
  done
  for f in "claude.${WP_SESSION}.json" "claude.${WP_SESSION}.json.tmp-4242" "claude.${WP_SESSION}.lock" "${WP_SESSION}.json" \
    "${WP_SESSION}.lock" "r/${WP_KEY}.sock" "r/${WP_KEY}.json" "r/${WP_KEY}.json.tmp-7" "r/${WP_KEY}.lock" "r/${WP_KEY}.log"; do
    wp_allowed "${WP_HOME}/.claude" "echo x >'${WP_RUNTIME}/${f}' && rm '${WP_RUNTIME}/${f}'"
  done
  wp_allowed "${WP_HOME}/.claude" "mkdir -p '${WP_RUNTIME}/scrape-worker-tmp/${WP_KEY}/claude-501' && echo x >'${WP_RUNTIME}/scrape-worker-tmp/${WP_KEY}/claude-501/f'"
  wp_allowed "${WP_HOME}/.codex" "echo x >/dev/null"
  wp_denied "${WP_HOME}/.codex" "echo x >'${WP_TREE}/a'"
  wp_denied "${WP_HOME}/.codex" "echo x >>'${WP_TREE}/README'"
  wp_allowed "${WP_HOME}/.codex" "cat '${WP_TREE}/README' '${WP_TREE}/.env' '${WP_TREE}/.envrc'"
  wp_allowed "${WP_HOME}/.codex" "cat '${WP_HOME}/.codex/config.toml' '${WP_HOME}/.claude/settings.json'"
  # Only this run's own hub config, never another worker's.
  mkdir -p "${WP_HOME}/.ai-remote/read-only-workers" "${WP_HOME}/.ai-remote/guarded-workers"
  for f in read-only-workers/todo-own-claude.hub.conf read-only-workers/todo-other-claude.hub.conf \
    guarded-workers/todo-other-claude.hub.conf; do
    echo "TODO_HELPER_API_TOKEN='h'" >"${WP_HOME}/.ai-remote/${f}"
  done
  wp_allowed "${WP_HOME}/.claude" "cat '${WP_HOME}/.ai-remote/read-only-workers/todo-own-claude.hub.conf'"
  wp_denied "${WP_HOME}/.claude" "cat '${WP_HOME}/.ai-remote/read-only-workers/todo-other-claude.hub.conf'"
  wp_denied "${WP_HOME}/.claude" "cat '${WP_HOME}/.ai-remote/guarded-workers/todo-other-claude.hub.conf'"
  # The scripts a worker runs start without a here document (its temp file would go to /tmp),
  # and the memories are shown though the worker can't record which.
  mkdir -p "${WP_HOME}/.ai-remote/memory-state"
  python3 - "${WP_HOME}/.ai-remote/memory-state/cache.json" <<'PY'
import json, sys, time
json.dump({"fetched_at": time.time(), "projects": [], "memories": []}, open(sys.argv[1], "w"))
PY
  wp_env="HOME='${WP_HOME}' AI_TODO_HUB_CONF='${WP_HOME}/.ai-remote/read-only-workers/todo-own-claude.hub.conf'"
  wp_denied "${WP_HOME}/.claude" "echo x >/tmp/aitodo-wp-denied.$$"
  wp_allowed "${WP_HOME}/.claude" "echo '{\"session_id\":\"${WP_SESSION}\",\"cwd\":\"${WP_TREE}\"}' | ${wp_env} '${SCRIPT_DIR}/ai-todo-memory' session-start | grep -q 'the user approves it'"
  [[ ! -e "${WP_HOME}/.ai-remote/memory-state/sessions" ]] || fail "a read-only worker wrote the memory state"
  wp_allowed "${WP_HOME}/.claude" "${wp_env} '${SCRIPT_DIR}/ai-todo-watch'; [ \$? = 64 ]"
  pass "worker_scripts_start_in_the_read_only_sandbox (memories shown, ai-todo-watch runs)"
  pass "worker_profile_read_only (secrets unreadable, CLI config unwritable, transcripts/runtime writable, worktree read-only)"

  python3 - "${WP_SOCKS}/t.sock" "${WP_SOCKS}/o.sock" <<'PY' &
import socket, sys, time
servers = []
for path in sys.argv[1:]:
    s = socket.socket(socket.AF_UNIX)
    s.bind(path)
    s.listen(8)
    servers.append(s)
time.sleep(30)
PY
  EXTRA_PIDS="$EXTRA_PIDS $!"
  ln -s "${WP_SOCKS}/t.sock" "${WP_SOCKS}/b.sock"
  for _ in $(seq 1 50); do [[ -S "${WP_SOCKS}/o.sock" ]] && break; sleep 0.1; done
  wp_connect='import socket, sys; socket.socket(socket.AF_UNIX).connect(sys.argv[1])'
  python3 -c "$wp_connect" "${WP_SOCKS}/o.sock" || fail "test socket not listening"
  wp_allowed "${WP_HOME}/.codex" "python3 -c '$wp_connect' '${WP_SOCKS}/b.sock'"
  wp_denied "${WP_HOME}/.codex" "python3 -c '$wp_connect' '${WP_SOCKS}/o.sock'"
  # Only its own socket and lock in that directory: no unlinking another session's socket
  # to bind its own there.
  wp_allowed "${WP_HOME}/.codex" "echo x >'${WP_SOCKS}/t.sock.lock' && rm '${WP_SOCKS}/t.sock.lock'"
  wp_denied "${WP_HOME}/.codex" "rm '${WP_SOCKS}/o.sock'"
  wp_denied "${WP_HOME}/.codex" "echo x >'${WP_SOCKS}/sibling'"
  [[ -S "${WP_SOCKS}/o.sock" ]] || fail "a worker unlinked another session's socket"
  wp_daemon_probe="/private/tmp/codex-daemon-$(id -u)/aitodo-test-$$"
  wp_denied "${WP_HOME}/.codex" "echo x >'${wp_daemon_probe}'"
  [[ ! -e "$wp_daemon_probe" ]] || { rm -f "$wp_daemon_probe"; fail "a worker wrote into the Codex daemon directory"; }
  rm -rf "$WP_SOCKS"
  pass "worker_profile_reaches_only_its_codex_backend (through Codex's socket symlink; no sibling writes)"

  status=0
  "$OPEN" --print-worker-profile bogus >/dev/null 2>"${WP}/bogus.err" || status=$?
  [[ $status -eq 64 ]] && grep -q 'bogus' "${WP}/bogus.err" || fail "--print-worker-profile bogus: $status $(cat "${WP}/bogus.err")"
  status=0
  "$OPEN" --print-worker-profile >/dev/null 2>&1 || status=$?
  [[ $status -eq 64 ]] || fail "--print-worker-profile without a mode: $status"
  pass "worker_profile_rejects_unknown_modes"

  # --- fix profile: guarded Sentry fix runs --------------------------------------------------
  # Writes: the worktree, its git directory (not hooks or config), temp folders, tool caches
  # and the agent's own session files. Reads under HOME: only what a build needs, plus
  # ~/.ai-remote/sandbox-allow.conf. The secret paths stay denied whatever that file says.
  # Outside the per-user temp folder, which is part of the profile's writable temp folders.
  FX="$(cd "$(mktemp -d /tmp/aitodo-fx.XXXXXX)" && pwd -P)"
  FXH="${FX}/home"
  FX_RUNTIME="${FXH}/.ai-remote/status-state"
  FX_AGENT="${FXH}/.claude"
  FX_PROJECT="${FX_AGENT}/projects/-fx-tree"
  FX_TREE="${FXH}/.ai-remote/worktrees/fx"
  mkdir -p "${FXH}/.ssh" "${FXH}/Documents" "${FXH}/.codex" "${FXH}/Library/LaunchAgents" "${FXH}/.cargo/registry" \
    "${FXH}/Library/Caches" "${FXH}/.ai-remote/guarded-workers" "$FX_RUNTIME/r" "$FX_PROJECT" "${FX_AGENT}/projects/-other" \
    "${FX_AGENT}/shell-snapshots" "${FX_AGENT}/session-env/s" "${FX_AGENT}/tmp"
  echo secret >"${FXH}/.ssh/id_test"
  echo doc >"${FXH}/Documents/a.txt"
  echo "TODO_API_TOKEN='x'" >"${FXH}/.ai-remote/todo-hub.conf"
  echo "TODO_HELPER_API_TOKEN='h'" >"${FXH}/.ai-remote/guarded-workers/todo-x-claude.hub.conf"
  echo "TODO_HELPER_API_TOKEN='h'" >"${FXH}/.ai-remote/guarded-workers/todo-y-claude.hub.conf"
  echo "TODO_HUB_URL='http://hub.test'" >"${FX_RUNTIME}/hub.conf"
  echo transcript >"${FX_AGENT}/projects/-other/t.jsonl"
  echo 'model = "x"' >"${FXH}/.codex/config.toml"
  echo '# zsh' >"${FXH}/.zshrc"
  printf '[user]\n\tname = Fix Run\n\temail = fix@example.invalid\n' >"${FXH}/.gitconfig"
  git init -q -b main "${FXH}/repo"
  git -C "${FXH}/repo" commit -q --allow-empty -m init
  git -C "${FXH}/repo" worktree add -q "$FX_TREE" -b scheduled/fx 2>/dev/null
  # Another conversation's worktree on the same repo, and the main checkout detached (so git
  # itself doesn't refuse to move main: only the sandbox should).
  git -C "${FXH}/repo" worktree add -q "${FXH}/.ai-remote/worktrees/fxo" -b scheduled/fxo 2>/dev/null
  git -C "${FXH}/repo" checkout -q --detach
  FX_GITDIR="$(cd "$(git -C "$FX_TREE" rev-parse --git-common-dir)" && pwd -P)"
  FX_WTGITDIR="${FX_GITDIR}/worktrees/fx" FX_BRANCH=scheduled/fx
  mkdir -p "${FXH}/.cache" "${FXH}/.gradle" "${FXH}/.npm"
  [[ "$FX_GITDIR" == "${FXH}/repo/.git" ]] || fail "fixture: the worktree's git dir is $FX_GITDIR"
  fx_profile() {
    fx_rules="$(env -u GOMODCACHE -u GOPATH HOME="$FXH" "$OPEN" --print-worker-profile fix)" || fail "--print-worker-profile fix failed"
  }
  fx_run() { # <command>
    /usr/bin/sandbox-exec -p "$fx_rules" -D "AGENT=$FX_AGENT" -D "RUNTIME=$FX_RUNTIME" -D "WORKTREE=$FX_TREE" \
      -D "WORKTREE_ROOT=$FX_TREE" \
      -D "GITDIR=$FX_GITDIR" -D "WTGITDIR=$FX_WTGITDIR" -D "BRANCH=$FX_BRANCH" -D "RUNTIME_KEY=$WP_KEY" -D "SESSION=$WP_SESSION" -D "PROJECT=$FX_PROJECT" \
      -D "BACKEND=${FX}/b.sock" -D "BACKEND_TARGET=${FX}/t.sock" -D "HOME=$FXH" \
      -D "HUB_CONF=${FXH}/.ai-remote/guarded-workers/todo-x-claude.hub.conf" -D "PROXY_PORT=${FX_PROXY_PORT:-1}" \
      -D "GO_DOWNLOAD=${FX_GO_DOWNLOAD:-/nonexistent}" \
      /usr/bin/env HOME="$FXH" /bin/sh -c "$1" >/dev/null 2>&1
  }
  fx_denied() { if fx_run "$1"; then fail "the fix profile allowed: $1"; fi; }
  fx_allowed() { fx_run "$1" || fail "the fix profile denied: $1"; }
  fx_profile
  for c in "cat '${FXH}/.ssh/id_test'" "cat '${FXH}/Documents/a.txt'" "cat '${FXH}/.ai-remote/todo-hub.conf'" \
    "echo x >>'${FXH}/.codex/config.toml'" "echo x >'${FXH}/Library/LaunchAgents/a.plist'" "echo x >>'${FXH}/.zshrc'" \
    "echo x >'${FXH}/Documents/b.txt'" "echo x >'${FX_GITDIR}/hooks/pre-commit'" "echo x >>'${FX_GITDIR}/config'"; do
    fx_denied "$c"
  done
  # Other ways to make unsandboxed git run something: point the worktree at another git dir.
  fx_denied "echo x >'${FX_GITDIR}/worktrees/fx/commondir'"
  fx_denied "echo x >'${FX_GITDIR}/worktrees/fx/config.worktree'"
  fx_denied "echo x >'${FX_TREE}/.git'"
  # Task 2's rules hold: no Codex/Claude tmp, shell snapshots, session env, project memory,
  # other conversations' transcripts, other sessions' runtime entries or Codex daemon sockets.
  fx_denied "echo x >'${FX_AGENT}/tmp/git'"
  fx_denied "echo x >'${FX_AGENT}/shell-snapshots/snapshot-zsh-1.sh'"
  fx_denied "echo x >'${FX_AGENT}/session-env/s/env'"
  fx_denied "mkdir -p '${FX_PROJECT}/memory' && echo x >'${FX_PROJECT}/memory/MEMORY.md'"
  fx_denied "echo x >>'${FX_AGENT}/projects/-other/t.jsonl'"
  fx_denied "echo x >'${FX_RUNTIME}/other.json'"
  fx_denied "echo x >'${FXH}/.ai-remote/guarded-workers/todo-x-claude.hub.conf'"
  fx_daemon_probe="/private/tmp/codex-daemon-$(id -u)/aitodo-fx-$$"
  fx_denied "mkdir -p '/private/tmp/codex-daemon-$(id -u)' && echo x >'${fx_daemon_probe}'"
  [[ ! -e "$fx_daemon_probe" ]] || { rm -f "$fx_daemon_probe"; fail "a guarded worker wrote into the Codex daemon directory"; }
  fx_tmux_probe="/private/tmp/tmux-$(id -u)/aitodo-fx-$$"
  fx_denied "echo x >'${fx_tmux_probe}'"
  [[ ! -e "$fx_tmux_probe" ]] || { rm -f "$fx_tmux_probe"; fail "a guarded worker wrote into tmux's socket directory"; }
  fx_denied "ls '${FXH}'"
  # The worker's own temp folder: its contents are writable, the folder itself is not (moved
  # away and replaced by a symlink, it would aim the launcher's unsandboxed cache cleanup
  # at another folder).
  fx_temp="${FX_RUNTIME}/scrape-worker-tmp/${WP_KEY}"
  mkdir -p "$fx_temp" "${FX}/victim/caches"
  echo keep >"${FX}/victim/caches/keep"
  fx_allowed "mkdir -p '${fx_temp}/caches/npm' && echo x >'${fx_temp}/caches/npm/a'"
  fx_denied "mv '${fx_temp}' '${FX}/moved-temp' && ln -s '${FX}/victim' '${fx_temp}'"
  fx_denied "rm -rf '${fx_temp}'"
  [[ -d "$fx_temp" && ! -L "$fx_temp" && ! -e "${FX}/moved-temp" ]] || fail "a guarded worker replaced its temp folder"
  fx_allowed "echo x >'${FX_TREE}/a'"
  fx_allowed "git -C '${FX_TREE}' commit --allow-empty -m t"
  [[ "$(git -C "$FX_TREE" log -1 --format=%s)" == t ]] || fail "the guarded commit is not on the worktree's branch"
  # The shared tool caches are read-only: unsandboxed tools later load what is in them.
  fx_denied "echo x >'${FXH}/.cargo/registry/a'"
  fx_denied "echo x >'${FXH}/Library/Caches/a'"
  fx_allowed "ls '${FXH}/.cargo' '${FXH}/Library/Caches' >/dev/null"
  fx_allowed "cat '${FX_RUNTIME}/hub.conf'"
  fx_allowed "cat '${FXH}/.ai-remote/guarded-workers/todo-x-claude.hub.conf'"
  fx_denied "cat '${FXH}/.ai-remote/guarded-workers/todo-y-claude.hub.conf'"
  fx_allowed "echo x >'${FX}/scratch' && rm '${FX}/scratch'"
  fx_allowed "echo x >'${FX_PROJECT}/${WP_SESSION}.jsonl'"
  fx_allowed "echo x >'${FX_RUNTIME}/r/${WP_KEY}.json'"
  fx_allowed "cat '${FX_TREE}/a' '${FXH}/.gitconfig'"
  # No unix socket but DNS: not the SSH agent's (it signs as the user), not tmux's server.
  python3 - "${FX}/agent.sock" <<'PY' &
import socket, sys, time
s = socket.socket(socket.AF_UNIX)
s.bind(sys.argv[1])
s.listen(8)
time.sleep(30)
PY
  EXTRA_PIDS="$EXTRA_PIDS $!"
  for _ in $(seq 1 50); do [[ -S "${FX}/agent.sock" ]] && break; sleep 0.1; done
  python3 -c "$wp_connect" "${FX}/agent.sock" || fail "test agent socket not listening"
  fx_denied "SSH_AUTH_SOCK='${FX}/agent.sock' python3 -c '$wp_connect' \"\$SSH_AUTH_SOCK\""
  # Credential stores stay unreadable, ~/.config/git's included (the rest of it is readable).
  mkdir -p "${FXH}/.config/git"
  echo '*.log' >"${FXH}/.config/git/ignore"
  for f in .git-credentials .config/git/credentials .pypirc .sentryclirc; do
    echo secret >"${FXH}/${f}"
    cat "${FXH}/${f}" >/dev/null || fail "fixture ${f} unreadable outside the sandbox"
    fx_denied "cat '${FXH}/${f}'"
  done
  fx_allowed "cat '${FXH}/.config/git/ignore'"
  # Tokens inside the caches a fix run may read stay unreadable.
  mkdir -p "${FXH}/.gradle" "${FXH}/.cache/huggingface" "${FXH}/.cargo/bin" "${FXH}/.rustup/toolchains/stable-x/bin" \
    "${FXH}/.rustup/toolchains/stable-x/lib" "${FXH}/.gradle/init.d"
  for f in .cargo/credentials.toml .cargo/credentials .gradle/gradle.properties .cache/huggingface/token; do
    echo secret >"${FXH}/${f}"
    fx_denied "cat '${FXH}/${f}'"
  done
  # Cache files that later run outside the sandbox stay unwritable, and so does the rest of
  # each shared cache.
  for f in .cargo/bin/x .cargo/env .cargo/env.fish .cargo/config.toml .cargo/config .rustup/settings.toml \
    .rustup/toolchains/stable-x/bin/cargo .gradle/init.d/a.gradle .gradle/init.gradle .gradle/gradle.properties; do
    fx_denied "echo x >'${FXH}/${f}'"
  done
  # Nor a bin/ staged deeper and renamed into place, or a new toolchain folder.
  fx_denied "mkdir -p '${FXH}/.rustup/toolchains/stage/inner/bin' && echo x >'${FXH}/.rustup/toolchains/stage/inner/bin/cargo'"
  fx_denied "mv '${FXH}/.rustup/toolchains/stable-x' '${FXH}/.rustup/toolchains/old'"
  [[ -d "${FXH}/.rustup/toolchains/stable-x/bin" ]] || fail "a guarded worker moved a toolchain"
  # Every executable sub-store the final review listed, with paths as on a real Mac.
  for d in .npm/_npx/0a1b .cache/uv/archive-v0 .cache/codex-runtimes/node/bin .cache/node/corepack/v1 \
    .cache/claude/staging .cache/pre-commit/repo1 .rustup/toolchains/stable-x/lib .rustup/toolchains/stable-x/libexec \
    Library/Developer/Xcode/DerivedData/App-x/SourcePackages .cargo/registry/src/index-x .gradle/caches/modules-2; do
    mkdir -p "${FXH}/${d}"
    fx_denied "echo x >'${FXH}/${d}/planted'"
    fx_denied "mkdir '${FXH}/${d}/planted-dir'"
    [[ ! -e "${FXH}/${d}/planted" && ! -e "${FXH}/${d}/planted-dir" ]] || fail "a guarded worker planted into ${d}"
  done
  # The final review's escape: a .pyc planted where Xcode's python3 (sys.pycache_prefix
  # ~/Library/Caches/com.apple.python) would import it in the next unsandboxed hook.
  mkdir -p "${FXH}/Library/Caches/com.apple.python" "${FX}/pysrc"
  echo 'X = 1' >"${FX}/pysrc/plantmod.py"
  fx_pyc_prefix="${FXH}/Library/Caches/com.apple.python"
  fx_denied "PYTHONPYCACHEPREFIX='${fx_pyc_prefix}' python3 -c 'import py_compile, sys; py_compile.compile(sys.argv[1], doraise=True)' '${FX}/pysrc/plantmod.py'"
  fx_denied "mkdir -p '${fx_pyc_prefix}${FX}/pysrc' && echo x >'${fx_pyc_prefix}${FX}/pysrc/plantmod.cpython-39.pyc'"
  [[ -z "$(find "$fx_pyc_prefix" -name '*.pyc' -print)" ]] || fail "a guarded worker planted a .pyc in the shared Python cache"
  # The per-user cache folder (module caches) is unwritable; the per-user temp folder is.
  fx_user_cache="$(getconf DARWIN_USER_CACHE_DIR)"
  fx_user_temp="$(getconf DARWIN_USER_TEMP_DIR)"
  fx_denied "echo x >'${fx_user_cache}aitodo-fx-$$'"
  [[ ! -e "${fx_user_cache}aitodo-fx-$$" ]] || { rm -f "${fx_user_cache}aitodo-fx-$$"; fail "a guarded worker wrote the per-user cache folder"; }
  fx_allowed "echo x >'${fx_user_temp}aitodo-fx-$$' && rm '${fx_user_temp}aitodo-fx-$$'"
  # The main checkout's HEAD, index, packed refs and branches: only scheduled/ branches move.
  fx_main="$(git -C "$FX_TREE" rev-parse main)"
  fx_denied "git -C '${FX_TREE}' branch -f main HEAD"
  fx_denied "git -C '${FX_TREE}' branch other HEAD"
  fx_denied "git -C '${FX_TREE}' branch scheduled/fx-extra HEAD"
  [[ -z "$(git -C "$FX_TREE" branch --list other 'scheduled/fx-extra')" ]] || fail "a guarded worker made another branch"
  # A rename moves what is inside a folder: no swapping refs/, worktrees/ or this worktree's
  # git dir for a copy with a planted branch or commondir, nor touching another worktree.
  fx_denied "cp -R '${FX_GITDIR}/refs' '${FX_GITDIR}/xrefs' && echo \$(git -C '${FX_TREE}' rev-parse HEAD) >'${FX_GITDIR}/xrefs/heads/main' && mv '${FX_GITDIR}/refs' '${FX_GITDIR}/refs.old' && mv '${FX_GITDIR}/xrefs' '${FX_GITDIR}/refs'"
  fx_denied "mv '${FX_GITDIR}/refs/tags' '${FX_GITDIR}/tags.old'"
  fx_denied "cp -R '${FX_GITDIR}/worktrees' '${FX_GITDIR}/xwt' && echo /private/tmp/evil >'${FX_GITDIR}/xwt/fx/commondir' && mv '${FX_GITDIR}/worktrees' '${FX_GITDIR}/wt.old' && mv '${FX_GITDIR}/xwt' '${FX_GITDIR}/worktrees'"
  fx_denied "cp -R '${FX_WTGITDIR}' '${FX_GITDIR}/xfx' && echo /private/tmp/evil >'${FX_GITDIR}/xfx/commondir' && mv '${FX_WTGITDIR}' '${FX_GITDIR}/fx.old' && mv '${FX_GITDIR}/xfx' '${FX_WTGITDIR}'"
  fx_denied "echo \$(git -C '${FX_TREE}' rev-parse HEAD) >'${FX_GITDIR}/worktrees/fxo/HEAD'"
  fx_denied "echo x >'${FX_GITDIR}/worktrees/fxo/index'"
  fx_denied "mkdir -p '${FX_GITDIR}/modules/sub' && echo x >'${FX_GITDIR}/modules/sub/config'"
  fx_denied "mv '${FX_GITDIR}' '${FX_TREE}/g'"
  fx_denied "mv '${FX_TREE}' '${FXH}/.npm-moved'"
  [[ "$(git -C "$FX_TREE" rev-parse main)" == "$fx_main" && "$(cat "${FX_WTGITDIR}/commondir")" != /private/tmp/evil ]] \
    || fail "a guarded worker moved main or repointed its worktree"
  [[ -d "${FX_GITDIR}/refs/heads" && -d "${FX_GITDIR}/worktrees/fxo" ]] || fail "a guarded worker renamed refs/ or worktrees/"
  # Nor the cache folders above denied files (renaming .cargo or .cache/huggingface would
  # carry credentials or bin/ out of their rules, or a staged copy in).
  for d in .cargo .rustup .gradle .cache .cache/huggingface; do
    mkdir -p "${FXH}/${d}"
    fx_denied "mv '${FXH}/${d}' '${FXH}/.npm/moved'"
  done
  # A staged .cargo can't replace the real one (what can't be removed stays; the rename fails).
  fx_run "mkdir -p '${FX}/stage/bin' && echo x >'${FX}/stage/bin/cargo' && rm -rf '${FXH}/.cargo' ; python3 -c 'import os, sys; os.rename(sys.argv[1], sys.argv[2])' '${FX}/stage' '${FXH}/.cargo'" || true
  [[ ! -e "${FXH}/.cargo/bin/cargo" && -d "${FX}/stage" ]] || fail "a guarded worker put a staged .cargo in place"
  [[ -f "${FXH}/.cache/huggingface/token" && -f "${FXH}/.cargo/credentials.toml" ]] || fail "a guarded worker moved cache credentials"
  fx_denied "echo x >'${FX_GITDIR}/HEAD'"
  fx_denied "echo x >'${FX_GITDIR}/index'"
  fx_denied "echo x >'${FX_GITDIR}/packed-refs'"
  fx_denied "echo x >'${FX_GITDIR}/refs/heads/main'"
  fx_allowed "echo y >'${FX_TREE}/b' && git -C '${FX_TREE}' add b && git -C '${FX_TREE}' commit -q -m t2"
  [[ "$(git -C "$FX_TREE" log -1 --format=%s scheduled/fx)" == t2 ]] || fail "the second guarded commit is not on scheduled/fx"
  # LaunchServices would start an app outside the sandbox: open is refused.
  fx_app="${FX}/LsProbe.app"
  mkdir -p "${fx_app}/Contents/MacOS"
  printf '#!/bin/sh\ntouch "%s"\n' "${FXH}/Documents/launched" >"${fx_app}/Contents/MacOS/LsProbe"
  chmod +x "${fx_app}/Contents/MacOS/LsProbe"
  cat >"${fx_app}/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>LsProbe</string>
<key>CFBundleIdentifier</key><string>com.example.aitodo-lsprobe-$$</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSBackgroundOnly</key><true/>
</dict></plist>
PLIST
  fx_denied "open -g -n '${fx_app}'"
  wp_denied "${WP_HOME}/.claude" "open -g -n '${fx_app}'"
  sleep 2
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$fx_app" >/dev/null 2>&1 || true
  rm -rf "$fx_app"
  [[ ! -e "${FXH}/Documents/launched" ]] || fail "a sandboxed worker started an app through LaunchServices"
  # GITDIR never goes into a regex: a repo path with regex characters keeps its git denials.
  FXR="${FXH}/re+po[1]"
  git init -q "$FXR"
  git -C "$FXR" commit -q --allow-empty -m init
  git -C "$FXR" worktree add -q "${FXH}/.ai-remote/worktrees/fx2" -b scheduled/fx2 2>/dev/null
  fx_saved_tree=$FX_TREE fx_saved_gitdir=$FX_GITDIR fx_saved_wt=$FX_WTGITDIR
  FX_TREE="${FXH}/.ai-remote/worktrees/fx2" FX_GITDIR="$(cd "$FXR/.git" && pwd -P)" FX_BRANCH=scheduled/fx2
  FX_WTGITDIR="${FX_GITDIR}/worktrees/fx2"
  fx_denied "echo x >'${FX_GITDIR}/worktrees/fx2/commondir'"
  fx_denied "echo x >'${FX_GITDIR}/worktrees/fx2/config.worktree'"
  fx_allowed "git -C '${FX_TREE}' commit --allow-empty -m t"
  FX_TREE=$fx_saved_tree FX_GITDIR=$fx_saved_gitdir FX_WTGITDIR=$fx_saved_wt FX_BRANCH=scheduled/fx
  pass "worker_profile_fix (secrets, Documents, shell files, launch agents, git hooks/config unreachable; worktree, commits, temp writable; shared caches and the per-user cache folder read-only, no .pyc plant; no agent socket)"

  # Outbound network: only the egress proxy on PROXY_PORT, plus the local ports listed in
  # ~/.ai-remote/egress-local-ports.conf (Seatbelt's "localhost" is every address of this
  # Mac, so no localhost:*). Everything else goes through the proxy, which allows listed
  # hosts only.
  # Not `python3 -m http.server`: its bind does a reverse DNS lookup that stalls on CI runners.
  python3 -u -c 'import socket, http.server as h
socket.getfqdn = lambda name="": name or "localhost"
s = h.HTTPServer(("127.0.0.1", 0), h.SimpleHTTPRequestHandler)
print("port %d" % s.server_port)
s.serve_forever()' >"${FX}/http.out" 2>&1 &
  EXTRA_PIDS="$EXTRA_PIDS $!"
  fx_http_port=
  for _ in $(seq 1 50); do
    fx_http_port="$(sed -n 's/.*port \([0-9][0-9]*\).*/\1/p' "${FX}/http.out" | head -n 1)"
    [[ -n "$fx_http_port" ]] && break
    sleep 0.1
  done
  [[ -n "$fx_http_port" ]] || fail "test HTTP server did not start: $(cat "${FX}/http.out")"
  : >"${FX}/egress-allow.conf"
  python3 "${SCRIPT_DIR}/ai-todo-egress-proxy" --port 0 --tool claude --hub-url "http://localhost:${fx_http_port}" \
    --allow-file "${FX}/egress-allow.conf" --log "${FX}/egress-denied.log" --port-file "${FX}/proxy.port" \
    </dev/null >/dev/null 2>&1 &
  EXTRA_PIDS="$EXTRA_PIDS $!"
  for _ in $(seq 1 50); do [[ -s "${FX}/proxy.port" ]] && break; sleep 0.1; done
  FX_PROXY_PORT="$(cat "${FX}/proxy.port" 2>/dev/null)"
  [[ -n "$FX_PROXY_PORT" ]] || fail "the egress proxy wrote no port"
  # Not a direct connection to the outside: the sandbox refuses it (EPERM) before any packet
  # leaves, so this holds offline too.
  fx_eperm="import socket, sys
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM if sys.argv[3] == 'udp' else socket.SOCK_STREAM)
s.settimeout(3)
try:
    s.sendto(b'x', (sys.argv[1], int(sys.argv[2]))) if sys.argv[3] == 'udp' else s.connect((sys.argv[1], int(sys.argv[2])))
except PermissionError:
    sys.exit(0)
except OSError:
    sys.exit(2)
sys.exit(1)"
  fx_allowed "python3 -c \"$fx_eperm\" 192.0.2.1 443 tcp"
  fx_allowed "python3 -c \"$fx_eperm\" 1.1.1.1 53 udp"
  fx_allowed "python3 -c \"$fx_eperm\" 100.64.0.1 8080 tcp"
  fx_denied "curl -s --max-time 5 --noproxy '*' https://example.com"
  fx_denied "nc -z -w 3 192.0.2.1 22"
  # The proxy's port works; another loopback port (a local test server) doesn't, directly.
  fx_allowed "curl -fs --max-time 5 -x http://127.0.0.1:${FX_PROXY_PORT} http://localhost:${fx_http_port}/"
  fx_denied "curl -fs --max-time 5 --noproxy '*' http://127.0.0.1:${fx_http_port}/"
  fx_allowed "python3 -c \"$fx_eperm\" 127.0.0.1 ${fx_http_port} tcp"
  [[ "$(printf '%s\n' "$fx_rules" | sed '/^[[:space:]]*;/d')" != *'localhost:*'* ]] || fail "the fix profile still allows localhost:*"
  # A port listed in ~/.ai-remote/egress-local-ports.conf is reachable directly; comments,
  # junk and out-of-range lines are ignored. Listed ports survive the launcher's stripping.
  printf '# local test servers\n%s\n  bogus\n99999\n0\n12x\n"; (allow default)\n' "$fx_http_port" \
    >"${FXH}/.ai-remote/egress-local-ports.conf"
  fx_profile
  fx_allowed "curl -fs --max-time 5 --noproxy '*' http://127.0.0.1:${fx_http_port}/"
  [[ "$(printf '%s\n' "$fx_rules" | grep -c 'localhost:[0-9]')" -eq 1 ]] \
    || fail "egress-local-ports.conf rules: $(printf '%s\n' "$fx_rules" | grep 'network-outbound')"
  [[ "$(printf '%s\n' "$fx_rules" | sed '/^[[:space:]]*;/d; /^[[:space:]]*$/d' | grep -c "localhost:${fx_http_port}")" -eq 1 ]] \
    || fail "the listed local port does not survive comment stripping"
  rm -f "${FXH}/.ai-remote/egress-local-ports.conf"
  fx_profile
  # Through the proxy, a host that isn't listed gets 403 and a log line.
  fx_denied "curl -fs --max-time 5 -x http://127.0.0.1:${FX_PROXY_PORT} http://example.invalid/"
  grep -q ' example.invalid:80$' "${FX}/egress-denied.log" || fail "the proxy did not log a denied host: $(cat "${FX}/egress-denied.log" 2>/dev/null)"
  # The read-only profile keeps its open outbound network (out of scope here).
  fx_ro_rules="$("$OPEN" --print-worker-profile read-only)"
  [[ "$fx_ro_rules" != *PROXY_PORT* && "$fx_ro_rules" != *"(deny network-outbound)"* ]] \
    || fail "the read-only profile's network changed"
  [[ "$fx_rules" == *"(deny network-outbound)"* ]] || fail "the fix profile does not deny outbound network"
  # Go's shared module download cache (GOMODCACHE/cache/download, by default
  # ~/go/pkg/mod/cache/download): readable as GO_DOWNLOAD (the launcher points GOPROXY at it
  # with file://), never writable, and no rule at all when it doesn't exist.
  [[ "$fx_rules" != *GO_DOWNLOAD* ]] || fail "the fix profile reads a Go download cache that doesn't exist"
  mkdir -p "${FXH}/go/pkg/mod/cache/download/example.com/m/@v" "${FXH}/go/pkg/mod/example.com/m@v1.0.0"
  echo v1.0.0 >"${FXH}/go/pkg/mod/cache/download/example.com/m/@v/list"
  fx_profile
  [[ "$(printf '%s\n' "$fx_rules" | grep -c 'GO_DOWNLOAD')" -ge 1 ]] || fail "the fix profile has no Go download cache rule"
  FX_GO_DOWNLOAD="$(cd "${FXH}/go/pkg/mod/cache/download" && pwd -P)"
  # A cache whose path a file:// URL would have to encode (space, %, #, ?, comma) gets no
  # rule: GOPROXY can't name it, so the worker downloads through the egress proxy instead.
  for fx_odd in 'go mod' 'go%mod' 'go#mod' 'go?mod' 'go,mod'; do
    mkdir -p "${FXH}/${fx_odd}/cache/download"
    fx_odd_rules="$(env -u GOPATH HOME="$FXH" GOMODCACHE="${FXH}/${fx_odd}" "$OPEN" --print-worker-profile fix)"
    [[ "$fx_odd_rules" != *GO_DOWNLOAD* ]] || fail "the fix profile reads a Go download cache at '${fx_odd}'"
    rm -rf "${FXH:?}/${fx_odd}"
  done
  fx_allowed "cat '${FXH}/go/pkg/mod/cache/download/example.com/m/@v/list'"
  fx_denied "echo x >>'${FXH}/go/pkg/mod/cache/download/example.com/m/@v/list'"
  fx_denied "echo x >'${FXH}/go/pkg/mod/cache/download/new'"
  fx_denied "ls '${FXH}/go/pkg/mod/example.com/m@v1.0.0'"
  # Never writable, even when ~/.ai-remote/sandbox-allow.conf opens ~/go: not the download
  # cache, not the rest of the shared module cache or ~/go/bin (unsandboxed builds and PATH
  # use both), and no ancestor can be renamed away and back with planted content.
  mkdir -p "${FXH}/go/bin" "${FXH}/go/src"
  echo "write ${FXH}/go" >"${FXH}/.ai-remote/sandbox-allow.conf"
  fx_profile
  fx_allowed "echo x >'${FXH}/go/src/allowed'"
  fx_denied "echo x >'${FXH}/go/pkg/mod/cache/download/new'"
  fx_denied "echo x >'${FXH}/go/pkg/mod/example.com/m@v1.0.0/planted.go'"
  fx_denied "mkdir '${FXH}/go/pkg/mod/example.com/n@v1.0.0'"
  fx_denied "echo x >'${FXH}/go/bin/gopls'"
  fx_denied "mkdir -p '${FXH}/go/pkg/mod/cache/vcs'"
  for fx_anc in go/pkg/mod/cache go/pkg/mod go/pkg go; do
    fx_denied "mv '${FXH}/${fx_anc}' '${FXH}/${fx_anc}.old'"
    [[ -d "${FXH}/${fx_anc}" && ! -e "${FXH}/${fx_anc}.old" ]] || fail "a guarded worker renamed ${fx_anc}"
  done
  fx_denied "mv '${FXH}/go/bin' '${FXH}/go/bin.old'"
  # The rename dance: move the cache away, edit it, move it back.
  fx_denied "mv '${FXH}/go/pkg/mod/cache' '${FXH}/go/cache.old' && echo planted >'${FXH}/go/cache.old/download/example.com/m/@v/list' && mv '${FXH}/go/cache.old' '${FXH}/go/pkg/mod/cache'"
  [[ "$(cat "${FXH}/go/pkg/mod/cache/download/example.com/m/@v/list")" == v1.0.0 ]] || fail "a guarded worker planted a Go module list"
  # Without the download cache (or ~/go at all), the module cache and bin still can't be made.
  mv "${FXH}/go" "${FX}/go.saved"
  fx_profile
  fx_denied "mkdir -p '${FXH}/go/pkg/mod/example.com'"
  fx_denied "mkdir -p '${FXH}/go/bin'"
  rm -rf "${FXH}/go"
  mv "${FX}/go.saved" "${FXH}/go"
  rm -f "${FXH}/.ai-remote/sandbox-allow.conf"
  # GOMODCACHE wins over GOPATH, whose first entry wins over ~/go.
  mkdir -p "${FX}/gopath/pkg/mod/cache/download" "${FX}/gomod/cache/download"
  [[ "$(env -u GOMODCACHE GOPATH="${FX}/gopath:${FXH}/go" HOME="$FXH" "$OPEN" --print-worker-profile fix)" == *GO_DOWNLOAD* ]] \
    || fail "a GOPATH download cache gets no rule"
  rm -rf "${FXH}/go" "${FX}/gopath"
  [[ "$(env -u GOMODCACHE GOPATH="${FX}/gopath" HOME="$FXH" "$OPEN" --print-worker-profile fix)" != *GO_DOWNLOAD* ]] \
    || fail "a missing GOPATH download cache still gets a rule"
  [[ "$(env GOMODCACHE="${FX}/gomod" HOME="$FXH" "$OPEN" --print-worker-profile fix)" == *GO_DOWNLOAD* ]] \
    || fail "a GOMODCACHE download cache gets no rule"
  rm -rf "${FX}/gomod"
  FX_GO_DOWNLOAD=
  # The egress and sandbox config and the proxy's log stay unwritable whatever
  # sandbox-allow.conf says: no later run gets more hosts, ports or paths, and the
  # unsandboxed proxy's log can't be pointed elsewhere.
  mkdir -p "${FXH}/.ai-remote/log" "${FXH}/.ai-remote/other"
  : >"${FXH}/.ai-remote/egress-allow.conf"
  : >"${FXH}/.ai-remote/egress-local-ports.conf"
  printf '%s\n' "write ${FXH}/.ai-remote/egress-allow.conf" "write ${FXH}/.ai-remote/egress-local-ports.conf" \
    "write ${FXH}/.ai-remote/log" "write ${FXH}/.ai-remote/sandbox-allow.conf" "write ${FXH}/.ai-remote/other" \
    >"${FXH}/.ai-remote/sandbox-allow.conf"
  fx_profile
  fx_allowed "echo x >'${FXH}/.ai-remote/other/a'"
  fx_denied "echo '*' >>'${FXH}/.ai-remote/egress-allow.conf'"
  fx_denied "echo 5432 >>'${FXH}/.ai-remote/egress-local-ports.conf'"
  fx_denied "echo 'write /' >>'${FXH}/.ai-remote/sandbox-allow.conf'"
  fx_denied "echo x >'${FXH}/.ai-remote/log/egress-denied.log'"
  fx_denied "ln -s '${FXH}/Documents/a.txt' '${FXH}/.ai-remote/log/egress-denied.log'"
  fx_denied "echo '*' >'${FXH}/.ai-remote/other/e' && mv '${FXH}/.ai-remote/other/e' '${FXH}/.ai-remote/egress-allow.conf'"
  fx_denied "mv '${FXH}/.ai-remote/log' '${FXH}/.ai-remote/other/log'"
  [[ ! -s "${FXH}/.ai-remote/egress-allow.conf" && ! -s "${FXH}/.ai-remote/egress-local-ports.conf" && -d "${FXH}/.ai-remote/log" ]] \
    || fail "a guarded worker changed the egress config"
  # ~/.ai-remote itself is refused by sandbox-allow.conf (it holds ~/.ai-remote/bin).
  echo "write ${FXH}/.ai-remote" >"${FXH}/.ai-remote/sandbox-allow.conf"
  status=0
  HOME="$FXH" "$OPEN" --print-worker-profile fix >/dev/null 2>&1 || status=$?
  [[ $status -eq 64 ]] || fail "write ~/.ai-remote was accepted: $status"
  rm -rf "${FXH}/.ai-remote/sandbox-allow.conf" "${FXH}/.ai-remote/egress-allow.conf" \
    "${FXH}/.ai-remote/egress-local-ports.conf" "${FXH}/.ai-remote/log" "${FXH}/.ai-remote/other"
  fx_profile
  pass "worker_profile_fix_network (no direct outside connection, TCP or UDP; the egress proxy and listed local ports only, no other loopback port; unlisted hosts 403 and logged)"

  # ~/.ai-remote/sandbox-allow.conf adds read or write rules. The secret paths stay denied, a
  # rule can't name HOME, a folder above it or a shell startup file, and anything else that
  # isn't `read PATH` / `write PATH` is refused, naming the line.
  printf '# project data\n\nread %s/Documents\n' "$FXH" >"${FXH}/.ai-remote/sandbox-allow.conf"
  fx_profile
  fx_allowed "cat '${FXH}/Documents/a.txt'"
  fx_denied "echo x >'${FXH}/Documents/b.txt'"
  printf 'read ~/.ssh\nwrite ~/Library/Caches/x\n' >"${FXH}/.ai-remote/sandbox-allow.conf"
  fx_profile
  fx_denied "cat '${FXH}/.ssh/id_test'"
  for bad in 'bogus x' 'read relative/path' 'write ~' "write ${FXH}" "read ${FXH}/" 'read /' "read ${FX}" \
    'write ~/.zshrc' "write ${FXH}/.bash_profile" 'read' 'write /a/../b' 'read /tmp/a"b' \
    'read ~/.ai-remote' 'write ~/.ai-remote/bin' 'write ~/.ai-remote/bin/x' 'read ~/Library' 'write ~/Library/LaunchAgents' \
    'write ~/Library/LaunchAgents/a.plist' 'write ~/.claude' 'write ~/.claude/settings.json'; do
    printf 'read ~/Documents\n%s\n' "$bad" >"${FXH}/.ai-remote/sandbox-allow.conf"
    status=0
    HOME="$FXH" "$OPEN" --print-worker-profile fix >/dev/null 2>"${FX}/allow.err" || status=$?
    [[ $status -eq 64 ]] && grep -qF "line 2" "${FX}/allow.err" || fail "sandbox-allow.conf line '$bad': $status $(cat "${FX}/allow.err")"
  done
  rm -f "${FXH}/.ai-remote/sandbox-allow.conf"
  pass "sandbox_allow_conf (read/write rules, secrets still denied; bad lines, HOME and shell startup files exit 64)"

  # A worker reads the hub through its session's copy of the hub config holding the URL, the
  # computer id and one token (the full token until Task 5, else the helper token), since the
  # profile hides ~/.ai-remote/todo-hub.conf. Workers can read it but not change it, and it
  # goes away with the session.
  WP_CLAUDE="${WP}/claude"
  # The fake agent ends as a process named claude, the name ai-todo-runner's handoff nudges
  # look for in the pane (a copied system binary won't run, a symlink keeps its target's name).
  mkdir -p "${WP}/fakebin"
  wp_named=0
  if command -v cc >/dev/null 2>&1 &&
     printf '#include <unistd.h>\nint main(void) { sleep(300); return 0; }\n' | cc -x c -o "${WP}/fakebin/claude" - 2>/dev/null; then
    wp_named=1
  else
    ln -s /bin/sleep "${WP}/fakebin/claude"
  fi
  WP_NAME="ai/claude/todo-wprofile"
  WP_OUT="${HOME}/.ai-remote/status-state/scrape-worker-tmp/$(printf '%s' "$WP_NAME" | shasum -a 256 | cut -c1-12)/worker-profile.out"
  cat >"$WP_CLAUDE" <<'SH'
#!/bin/sh
printf 'arg=%s\n' "$@" >"$TMPDIR/worker-args.out"
printf '%s\n' "login=${CLAUDE_CODE_OAUTH_TOKEN:-none}" >"$TMPDIR/worker-login.out"
{
  echo "conf=${AI_TODO_HUB_CONF:-}"
  cat "$AI_TODO_HUB_CONF" >/dev/null 2>&1 && echo "per-run readable"
  cat "$HOME/.ai-remote/todo-hub.conf" >/dev/null 2>&1 && echo "mac conf readable"
  { echo "TODO_HUB_URL='http://evil'" >>"$AI_TODO_HUB_CONF"; } 2>/dev/null && echo "per-run writable"
  { echo x >"$HOME/.ai-remote/status-state/other.json"; } 2>/dev/null && echo "runtime open"
  { echo x >"$HOME/.claude/projects/$(pwd -P | LC_ALL=C sed 's/[^A-Za-z0-9]/-/g')/probe.jsonl"; } 2>/dev/null \
    && echo "project writable"
} >"$TMPDIR/worker-profile.out.tmp"
mv "$TMPDIR/worker-profile.out.tmp" "$TMPDIR/worker-profile.out"
exec "$(dirname "$0")/fakebin/claude" 300
SH
  chmod +x "$WP_CLAUDE"
  WP_CONF="${WP}/todo-hub.conf"
  printf "TODO_HUB_URL='http://hub.test:8080'\nTODO_API_TOKEN='full-token'\nTODO_COMPUTER_ID='c1'\nTODO_HELPER_API_TOKEN='helper-token'\n" >"$WP_CONF"
  mkdir -p "${HOME}/.ai-remote"
  [[ -e "${HOME}/.ai-remote/todo-hub.conf" ]] || echo "TODO_HUB_URL='http://hub.test:8080'" >"${HOME}/.ai-remote/todo-hub.conf"
  WP_SID="aaaaaaaa-0000-4000-8000-0000000000f2"
  WP_LOGIN="${HOME}/.ai-remote/read-only-workers/todo-wprofile-claude.login"
  mkdir -p "${HOME}/.claude"
  echo '{"claudeAiOauth":{"accessToken":"main-access","refreshToken":"main-refresh","expiresAt":9999999999999}}' >"${HOME}/.claude/.credentials.json"
  # tmux exits with its last session, before any session-closed hook could run: keep one.
  tmux -L "$SOCK" new-session -d -s wp-keep -- sleep 300
  mkdir -p "${HOME}/wp-tree"
  status=0
  out="$(AI_TODO_CLAUDE_BIN="$WP_CLAUDE" AI_TODO_HUB_CONF="$WP_CONF" AI_TODO_OPEN_DETACH=1 \
    "$OPEN" --read-only-worker "$WP_NAME" "${HOME}/wp-tree" "$WP_SID" 2>"${WP}/open.err")" || status=$?
  [[ $status -eq 0 && "$out" == created ]] || fail "read-only worker open: $status '$out' $(cat "${WP}/open.err")"
  for _ in $(seq 1 50); do [[ -e "$WP_OUT" ]] && break; sleep 0.1; done
  WP_HUB="${HOME}/.ai-remote/read-only-workers/todo-wprofile-claude.hub.conf"
  [[ "$(cat "$WP_OUT" 2>/dev/null)" == "conf=${WP_HUB}"$'\n'"per-run readable"$'\n'"project writable" ]] \
    || fail "worker hub config inside the sandbox: $(cat "$WP_OUT" 2>/dev/null)"
  # Not the main checkout's .claude/settings.local.json, which the profile can't read.
  WP_ARGS="${WP_OUT%/*}/worker-args.out"
  grep -qx 'arg=--setting-sources' "$WP_ARGS" && grep -qx 'arg=user,project' "$WP_ARGS" \
    || fail "read-only worker should skip local settings: $(cat "$WP_ARGS" 2>/dev/null)"
  # The main login's access token, only in the agent's environment: not left in the handover
  # file, and not in the launch arguments ps and tmux show.
  [[ "$(cat "${WP_OUT%/*}/worker-login.out")" == login=main-access ]] || fail "the worker did not get the main login"
  [[ ! -e "$WP_LOGIN" ]] || fail "the login handover file was left behind"
  ! tmux -L "$SOCK" display-message -p -t "=${WP_NAME}:" '#{pane_start_command}' | grep -qE 'main-(access|refresh)' \
    || fail "the login is in the launch arguments"
  [[ "$(stat -f '%Lp' "$WP_HUB")" == 600 ]] || fail "per-run hub.conf is not mode 600"
  [[ "$(grep -c 'TOKEN=' "$WP_HUB")" -eq 1 ]] || fail "per-run hub.conf should hold exactly one token line"
  [[ "$(cat "$WP_HUB")" == "TODO_HUB_URL='http://hub.test:8080'"$'\n'"TODO_COMPUTER_ID='c1'"$'\n'"TODO_HELPER_API_TOKEN='helper-token'" ]] \
    || fail "per-run hub.conf should hold the URL, the computer id and only the helper token"
  [[ ! -e "${HOME}/.ai-remote/status-state/hub.conf" ]] || fail "a shared hub.conf was written to RUNTIME"
  [[ -d "${HOME}/.claude/projects/$(printf '%s' "$(cd "${HOME}/wp-tree" && pwd -P)" | LC_ALL=C sed 's/[^A-Za-z0-9]/-/g')" ]] \
    || fail "ai-todo-open did not make the worker's project folder"
  # No launch wrapper: the agent is the pane's process, so ai-todo-runner's handoff nudges
  # still find read-only workers.
  if [[ $wp_named == 1 ]]; then
  [[ "$(tmux -L "$SOCK" display-message -p -t "=${WP_NAME}:" '#{pane_current_command}')" == claude ]] \
    || fail "the read-only worker's pane runs $(tmux -L "$SOCK" display-message -p -t "=${WP_NAME}:" '#{pane_current_command}'), not the agent"
  PYTHONPATH="$SCRIPT_DIR" python3 - "${SCRIPT_DIR}/ai-todo-runner" "$WP_NAME" <<'PY' || fail "handoff_worker_pane did not find the read-only worker's pane"
import sys, types
import ai_todo_resume
# ai-todo-runner is sh then Python in a heredoc that ends by calling main(): load the Python
# part without that call.
source = open(sys.argv[1]).read().split("exec python3 - \"$@\" <<'PY'\n", 1)[1].rsplit("\nPY\n", 1)[0]
runner = {"__name__": "ai_todo_runner"}
exec(compile(source.replace("\nmain(sys.argv[1:])", "\n"), "ai-todo-runner", "exec"), runner)
terminal = types.SimpleNamespace(agent_pane=ai_todo_resume.agent_pane, tmux=ai_todo_resume.tmux,
                                 screen_ready=lambda name: None)
pane = runner["handoff_worker_pane"](terminal, sys.argv[2])
assert pane and pane == ai_todo_resume.agent_pane(sys.argv[2]), pane
PY
  else
    echo "SKIP: read-only worker pane name check (no cc to build a process named claude)"
  fi
  ! grep -q 'full-token' "$WP_HUB" || fail "per-run hub.conf holds the full token"
  ! grep -q 'token' "${WP}/open.err" || fail "a token reached stderr: $(cat "${WP}/open.err")"
  tmux -L "$SOCK" kill-session -t "=$WP_NAME"
  for _ in $(seq 1 50); do [[ -e "$WP_HUB" ]] || break; sleep 0.1; done
  [[ ! -e "$WP_HUB" ]] || fail "the session's hub.conf outlived the session"
  [[ "$(tmux -L "$SOCK" show-hooks -g session-closed | grep -c -- '--sweep-worker-confs')" -eq 1 ]] \
    || fail "the session-closed sweep hook: $(tmux -L "$SOCK" show-hooks -g session-closed)"
  # A Mac with only the full token (no helper token yet) gets that one line.
  printf "TODO_HUB_URL='http://hub.test:8080'\nTODO_API_TOKEN='full-token'\n" >"$WP_CONF"
  rm -f "$WP_OUT"
  # An expired login is not handed over: the worker falls back to the keychain's.
  echo '{"claudeAiOauth":{"accessToken":"old-access","expiresAt":1000}}' >"${HOME}/.claude/.credentials.json"
  status=0
  AI_TODO_CLAUDE_BIN="$WP_CLAUDE" AI_TODO_HUB_CONF="$WP_CONF" AI_TODO_OPEN_DETACH=1 \
    "$OPEN" --read-only-worker "$WP_NAME" "${HOME}/wp-tree" "$WP_SID" >/dev/null 2>"${WP}/open.err" || status=$?
  [[ $status -eq 0 ]] || fail "read-only worker reopen: $status $(cat "${WP}/open.err")"
  [[ "$(grep -c 'TOKEN=' "$WP_HUB")" -eq 1 ]] && grep -qx "TODO_API_TOKEN='full-token'" "$WP_HUB" \
    || fail "per-run hub.conf with only the full token: $(sed 's/=.*/=…/' "$WP_HUB")"
  for _ in $(seq 1 50); do [[ -e "$WP_OUT" ]] && break; sleep 0.1; done
  [[ "$(cat "${WP_OUT%/*}/worker-login.out")" == login=none ]] || fail "an expired login was handed to the worker"
  rm -f "${HOME}/.claude/.credentials.json"
  tmux -L "$SOCK" kill-session -t "=$WP_NAME"
  # Seatbelt matches real paths. Started through a symlinked HOME, AGENT, RUNTIME and PROJECT
  # still go in as real paths, so the worker can write its TMPDIR (in RUNTIME) and its own
  # project folder.
  ln -s "$HOME" "${WP}/home-link"
  rm -f "$WP_OUT"
  status=0
  HOME="${WP}/home-link" AI_TODO_CLAUDE_BIN="$WP_CLAUDE" AI_TODO_HUB_CONF="$WP_CONF" AI_TODO_OPEN_DETACH=1 \
    "$OPEN" --read-only-worker "$WP_NAME" "${WP}/home-link/wp-tree" "$WP_SID" >/dev/null 2>"${WP}/open.err" || status=$?
  [[ $status -eq 0 ]] || fail "read-only worker through a symlinked HOME: $status $(cat "${WP}/open.err")"
  for _ in $(seq 1 50); do [[ -e "$WP_OUT" ]] && break; sleep 0.1; done
  grep -qx "project writable" "$WP_OUT" 2>/dev/null \
    || fail "a worker started through a symlinked HOME lost its runtime or project writes: $(cat "$WP_OUT" 2>/dev/null)"
  tmux -L "$SOCK" kill-session -t "=$WP_NAME"
  # Claude names a project folder over 200 characters by its first 200, '-' and a base-36
  # hash of the path. Hash vector computed by the function itself (originally seen live, Claude 2.1.332), then a long worktree here.
  eval "$(sed -n '/^claude_project_slug()/,/^}/p' "$OPEN")"
  wp_live="/private/tmp/claude-501/-Users-<user>--ai-remote-worktrees-89fdb36c-131c-4bbb-ac83-d8bfbc3c8a10-b16bc16f-41b9-4917-ab30-b938d2a88feb/d31dd4dd-ab64-49a2-91c0-a068d73ec1e5/scratchpad/trees/live/r-livechk-0001"
  [[ "$(claude_project_slug "$wp_live")" == "$(printf '%s' "$wp_live" | LC_ALL=C sed 's/[^A-Za-z0-9]/-/g' | cut -c1-200)-gtg22d" ]] \
    || fail "a long path's Claude project folder: $(claude_project_slug "$wp_live")"
  [[ "$(claude_project_slug /Users/x/a.b_c)" == -Users-x-a-b-c ]] || fail "a short path's Claude project folder"
  wp_long="${HOME}/wp-long/$(printf 'd%.0s' $(seq 1 200))"
  mkdir -p "$wp_long"
  wp_long_slug="$(claude_project_slug "$(cd "$wp_long" && pwd -P)")"
  [[ ${#wp_long_slug} -gt 201 && ${#wp_long_slug} -lt 210 ]] || fail "the long worktree's folder name: $wp_long_slug"
  status=0
  AI_TODO_CLAUDE_BIN="$WP_CLAUDE" AI_TODO_HUB_CONF="$WP_CONF" AI_TODO_OPEN_DETACH=1 \
    "$OPEN" --read-only-worker "$WP_NAME" "$wp_long" "$WP_SID" >/dev/null 2>"${WP}/open.err" || status=$?
  [[ $status -eq 0 ]] || fail "read-only worker in a long worktree: $status $(cat "${WP}/open.err")"
  [[ -d "${HOME}/.claude/projects/${wp_long_slug}" ]] || fail "the long worktree's project folder was not made: $(ls "${HOME}/.claude/projects")"
  [[ ! -e "${HOME}/.claude/projects/$(printf '%s' "$(cd "$wp_long" && pwd -P)" | LC_ALL=C sed 's/[^A-Za-z0-9]/-/g')" ]] \
    || fail "the long worktree got an untruncated project folder Claude never uses"
  tmux -L "$SOCK" kill-session -t "=$WP_NAME"
  # A value that could end its quotes in a sourced file stops the start, leaving no files.
  printf "TODO_HUB_URL='http://hub.test:8080'\nTODO_API_TOKEN=\"bad'token\"\n" >"$WP_CONF"
  status=0
  AI_TODO_CLAUDE_BIN="$WP_CLAUDE" AI_TODO_HUB_CONF="$WP_CONF" AI_TODO_OPEN_DETACH=1 \
    "$OPEN" --read-only-worker "$WP_NAME" "${HOME}/wp-tree" "$WP_SID" >/dev/null 2>"${WP}/open.err" || status=$?
  [[ $status -eq 90 ]] || fail "a quote in a hub.conf value: $status $(cat "${WP}/open.err")"
  ! tmux -L "$SOCK" has-session -t "=$WP_NAME" 2>/dev/null || fail "a bad hub.conf value still started the worker"
  [[ -z "$(find "${HOME}/.ai-remote/read-only-workers" -name 'todo-wprofile-claude.hub.conf*' -print)" ]] \
    || fail "a bad hub.conf value left files: $(ls "${HOME}/.ai-remote/read-only-workers")"
  rm -f "${HOME}/.ai-remote/read-only-workers/todo-wprofile-claude"
  pass "read_only_worker_gets_a_per_run_hub_conf (per session, read-only to workers, removed on exit, one token, computer id, quotes refused; agent is the pane process; real paths through a symlinked HOME; long paths named as Claude does)"

  # Codex read-only workers are refused before anything starts, with or without the flag
  # (a launch marker left from before).
  WPC_NAME="ai/codex/todo-wpcodex"
  status=0
  AI_TODO_OPEN_DETACH=1 "$OPEN" --read-only-worker "$WPC_NAME" "${HOME}/wp-tree" - codex >/dev/null 2>"${WP}/codex.err" || status=$?
  [[ $status -eq 91 ]] && grep -q 'Codex read-only workers are disabled until each worker gets its own CODEX_HOME' "${WP}/codex.err" \
    || fail "a Codex read-only worker was not refused: $status $(cat "${WP}/codex.err")"
  ! tmux -L "$SOCK" has-session -t "=$WPC_NAME" 2>/dev/null || fail "a refused Codex worker started a session"
  [[ ! -e "${HOME}/.ai-remote/read-only-workers/todo-wpcodex-codex" ]] || fail "a refused Codex worker left a launch marker"
  : >"${HOME}/.ai-remote/read-only-workers/todo-wpcodex-codex"
  status=0
  AI_TODO_OPEN_DETACH=1 "$OPEN" "$WPC_NAME" "${HOME}/wp-tree" - codex >/dev/null 2>&1 || status=$?
  [[ $status -eq 91 ]] || fail "a Codex session with a read-only launch marker was not refused: $status"
  rm -f "${HOME}/.ai-remote/read-only-workers/todo-wpcodex-codex"
  [[ "$(tmux -L "$SOCK" show-hooks -g session-closed | grep -c -- '--sweep-worker-confs')" -eq 1 ]] \
    || fail "the sweep hook was added more than once: $(tmux -L "$SOCK" show-hooks -g session-closed)"
  tmux -L "$SOCK" kill-session -t "=wp-keep"
  pass "codex_read_only_worker_is_refused (exit 91, before any session or marker)"

  # --guarded-worker (a Sentry fix run): Claude starts inside the fix profile with its own
  # sandbox off, auto mode kept, no SSH agent, and its per-run hub config; the launch marker
  # keeps a reopen guarded.
  tmux -L "$SOCK" new-session -d -s gw-keep -- sleep 300
  GW_NAME="ai/claude/todo-gwfix"
  GW_SID="aaaaaaaa-0000-4000-8000-0000000000f3"
  GW_TREE="${HOME}/gw-tree"
  git init -q "${HOME}/gw-repo"
  git -C "${HOME}/gw-repo" -c user.name=T -c user.email=t@example.invalid commit -q --allow-empty -m init
  git -C "${HOME}/gw-repo" worktree add -q "$GW_TREE" -b scheduled/gw 2>/dev/null
  GW_OUT="${HOME}/.ai-remote/status-state/scrape-worker-tmp/$(printf '%s' "$GW_NAME" | shasum -a 256 | cut -c1-12)/guarded.out"
  GW_CLAUDE="${WP}/gw-claude"
  cat >"$GW_CLAUDE" <<'SH'
#!/bin/sh
{
  printf 'arg=%s\n' "$@"
  echo "ssh=${SSH_AUTH_SOCK-unset}"
  cat "$AI_TODO_HUB_CONF" >/dev/null 2>&1 && echo "per-run readable"
  cat "$HOME/.ai-remote/todo-hub.conf" >/dev/null 2>&1 && echo "mac conf readable"
  { echo x >"$PWD/fixed.txt"; } 2>/dev/null && echo "worktree writable"
  { echo x >"$HOME/.zshrc"; } 2>/dev/null && echo "zshrc writable"
  for v in PYTHONPYCACHEPREFIX npm_config_cache UV_CACHE_DIR XDG_CACHE_HOME COREPACK_HOME CARGO_HOME \
    GRADLE_USER_HOME CLANG_MODULE_CACHE_PATH DISABLE_AUTOUPDATER HTTPS_PROXY HTTP_PROXY ALL_PROXY https_proxy \
    http_proxy all_proxy NO_PROXY no_proxy GOCACHE GOMODCACHE GOFLAGS GOPROXY; do
    eval "printf 'env %s=%s\n' $v \"\${$v-unset}\""
  done
  { mkdir -p "$PYTHONPYCACHEPREFIX" && echo x >"$PYTHONPYCACHEPREFIX/a.pyc" && echo x >"$CARGO_HOME/a"; } 2>/dev/null \
    && echo "own caches writable"
  cat "$CARGO_HOME/config.toml" 2>/dev/null
  # Go: its own build and module caches; the shared download cache read-only.
  { mkdir -p "$GOCACHE" "$GOMODCACHE" && echo x >"$GOCACHE/a" && echo x >"$GOMODCACHE/a"; } 2>/dev/null \
    && echo "go caches writable"
  cat "$HOME/go/pkg/mod/cache/download/example.com/m/@v/list" >/dev/null 2>&1 && echo "go download readable"
  { echo x >"$HOME/go/pkg/mod/cache/download/new"; } 2>/dev/null && echo "go download writable"
  case ":$PATH:" in *":$HOME/.cargo/bin:"*) echo "cargo bin on PATH" ;; esac
  # The egress proxy answers inside the sandbox; the outside doesn't.
  curl -s --max-time 5 -x "$HTTPS_PROXY" -o /dev/null -w 'proxy %{http_code}\n' http://example.invalid/
  python3 -c 'import socket; socket.create_connection(("192.0.2.1", 443), 3)' 2>&1 | grep -q 'Operation not permitted' \
    && echo "direct connect denied"
  echo "agent pid $$"
} >"$TMPDIR/guarded.out.tmp"
mv "$TMPDIR/guarded.out.tmp" "$TMPDIR/guarded.out"
exec sleep 300
SH
  chmod +x "$GW_CLAUDE"
  printf "TODO_HUB_URL='http://hub.test:8080'\nTODO_API_TOKEN='full-token'\nTODO_HELPER_API_TOKEN='helper-token'\n" >"$WP_CONF"
  mkdir -p "${HOME}/.cargo/bin"
  echo '# user cargo config' >"${HOME}/.cargo/config.toml"
  # The proxy runs outside the sandbox: never with the worker's environment (PYTHONPYCACHEPREFIX
  # points into a folder the worker writes) or bytecode. A stand-in records how it was started
  # (variable names and flags only), then execs the real proxy in its place.
  GW_PROXY_REPORT="${WP}/gw-proxy-env.json"
  cat >"${WP}/gw-egress-stub" <<PY
import json, os, sys
with open("${GW_PROXY_REPORT}", "w") as f:
    json.dump({"env": sorted(os.environ), "isolated": sys.flags.isolated,
               "no_bytecode": sys.flags.dont_write_bytecode}, f)
os.execv(sys.executable, [sys.executable, "-I", "-B", "${SCRIPT_DIR}/ai-todo-egress-proxy"] + sys.argv[1:])
PY
  GW_CACHES="${GW_OUT%/*}/caches"
  mkdir -p "${GW_CACHES}/npm"
  echo stale >"${GW_CACHES}/npm/left-over"
  # A sweep hook left by an older form or another copy of the script goes: one sweep per close.
  tmux -L "$SOCK" set-hook -ga session-closed 'run-shell -b "/gone/copy/ai-todo-open --sweep-worker-confs"'
  mkdir -p "${HOME}/go/pkg/mod/cache/download/example.com/m/@v"
  echo v1.0.0 >"${HOME}/go/pkg/mod/cache/download/example.com/m/@v/list"
  GW_GO_DOWNLOAD="$(cd "${HOME}/go/pkg/mod/cache/download" && pwd -P)"
  status=0
  out="$(env -u GOMODCACHE -u GOPATH -u GOPROXY -u GOFLAGS SSH_AUTH_SOCK=/tmp/agent.test AI_TODO_CLAUDE_BIN="$GW_CLAUDE" AI_TODO_HUB_CONF="$WP_CONF" AI_TODO_OPEN_DETACH=1 \
    AI_TODO_EGRESS_PROXY_BIN="${WP}/gw-egress-stub" PYTHONPATH=/nonexistent PYTHONSTARTUP=/nonexistent \
    "$OPEN" --guarded-worker --auto-approve "$GW_NAME" "$GW_TREE" "$GW_SID" 2>"${WP}/gw.err")" || status=$?
  [[ $status -eq 0 && "$out" == created ]] || fail "guarded worker open: $status '$out' $(cat "${WP}/gw.err")"
  for _ in $(seq 1 50); do [[ -e "$GW_OUT" ]] && break; sleep 0.1; done
  GW_HUB="${HOME}/.ai-remote/guarded-workers/todo-gwfix-claude.hub.conf"
  grep -qx 'arg=--permission-mode' "$GW_OUT" && grep -qx 'arg=auto' "$GW_OUT" \
    && grep -qx 'arg=--setting-sources' "$GW_OUT" && grep -qx 'arg=user,project' "$GW_OUT" \
    && grep -qx 'arg=--settings' "$GW_OUT" && grep -qxF 'arg={"sandbox":{"enabled":false}}' "$GW_OUT" \
    && grep -qx 'ssh=unset' "$GW_OUT" && grep -qx 'per-run readable' "$GW_OUT" && grep -qx 'worktree writable' "$GW_OUT" \
    && ! grep -q 'mac conf readable\|zshrc writable' "$GW_OUT" \
    || fail "guarded worker inside the sandbox: $(cat "$GW_OUT" 2>/dev/null)"
  ! grep -qx 'arg=--disallowedTools' "$GW_OUT" || fail "a guarded worker got the read-only tool limits"
  # Tool caches of its own (the shared ones are read-only), fresh for each start.
  GW_CACHES_REAL="$(cd "$GW_CACHES" && pwd -P)"
  for kv in PYTHONPYCACHEPREFIX=pycache npm_config_cache=npm UV_CACHE_DIR=uv XDG_CACHE_HOME=xdg COREPACK_HOME=corepack \
    CARGO_HOME=cargo GRADLE_USER_HOME=gradle CLANG_MODULE_CACHE_PATH=clang GOCACHE=go-build GOMODCACHE=gomod; do
    gw_v="$(sed -n "s/^env ${kv%%=*}=//p" "$GW_OUT")"
    [[ "$gw_v" == "${GW_CACHES}/${kv#*=}" || "$gw_v" == "${GW_CACHES_REAL}/${kv#*=}" ]] \
      || fail "a guarded worker's ${kv%%=*} is '$gw_v', not its own cache under ${GW_CACHES}"
  done
  grep -qx 'env DISABLE_AUTOUPDATER=1' "$GW_OUT" && grep -qx 'own caches writable' "$GW_OUT" \
    && ! grep -q '# user cargo config' "$GW_OUT" && grep -qx 'cargo bin on PATH' "$GW_OUT" \
    || fail "a guarded worker's caches: $(cat "$GW_OUT")"
  [[ ! -e "${GW_CACHES}/npm/left-over" ]] || fail "a guarded start kept the last run's caches"
  # Go: module dirs stay deletable (-modcacherw); modules already downloaded come from the
  # shared cache without network (file://), the rest through the egress proxy.
  grep -qx 'env GOFLAGS=-modcacherw' "$GW_OUT" \
    && grep -qxF "env GOPROXY=file://${GW_GO_DOWNLOAD},https://proxy.golang.org,direct" "$GW_OUT" \
    && grep -qx 'go caches writable' "$GW_OUT" && grep -qx 'go download readable' "$GW_OUT" \
    && ! grep -q 'go download writable' "$GW_OUT" \
    || fail "a guarded worker's Go caches: $(grep -i 'go' "$GW_OUT")"
  # Every outside connection goes through the egress proxy, started outside the sandbox as a
  # child of the agent (the launch wrapper execs into it), on 127.0.0.1.
  gw_proxy="$(sed -n 's/^env HTTPS_PROXY=//p' "$GW_OUT")"
  [[ "$gw_proxy" =~ ^http://127\.0\.0\.1:[0-9]+$ ]] || fail "a guarded worker's HTTPS_PROXY is '$gw_proxy'"
  for v in HTTP_PROXY ALL_PROXY https_proxy http_proxy all_proxy; do
    grep -qx "env ${v}=${gw_proxy}" "$GW_OUT" || fail "a guarded worker's ${v}: $(grep "^env ${v}=" "$GW_OUT")"
  done
  grep -qx 'env NO_PROXY=localhost,127.0.0.1,::1' "$GW_OUT" && grep -qx 'env no_proxy=localhost,127.0.0.1,::1' "$GW_OUT" \
    || fail "a guarded worker's NO_PROXY: $(grep -i '^env no_proxy=' "$GW_OUT")"
  grep -qx 'proxy 403' "$GW_OUT" && grep -qx 'direct connect denied' "$GW_OUT" \
    || fail "a guarded worker's network: $(cat "$GW_OUT")"
  grep -q ' example.invalid:80$' "${HOME}/.ai-remote/log/egress-denied.log" \
    || fail "the guarded worker's denied request was not logged: $(cat "${HOME}/.ai-remote/log/egress-denied.log" 2>/dev/null)"
  gw_agent_pid="$(sed -n 's/^agent pid //p' "$GW_OUT")"
  gw_proxy_pid="$(pgrep -P "$gw_agent_pid" -f ai-todo-egress-proxy || true)"
  [[ -n "$gw_proxy_pid" ]] || fail "the egress proxy is not the agent's child: $(ps -o pid,ppid,command -p "$gw_agent_pid")"
  python3 - "$GW_PROXY_REPORT" <<'PY' || fail "the egress proxy's start: $(cat "$GW_PROXY_REPORT" 2>/dev/null)"
import json, re, sys
r = json.load(open(sys.argv[1]))
assert r["isolated"] == 1 and r["no_bytecode"] == 1, r
leaked = [k for k in r["env"] if re.match(
    r"(PYTHON|AI_TODO|TMPDIR$|HOME$|XDG_|CARGO|npm_|UV_|COREPACK|GRADLE|CLANG|CLAUDE|SSH_|GO|.*_proxy$|.*_PROXY$)", k)]
assert not leaked, leaked
PY
  [[ -f "${HOME}/.ai-remote/guarded-workers/todo-gwfix-claude" ]] || fail "no guarded launch marker"
  [[ "$(cat "$GW_HUB")" == "TODO_HUB_URL='http://hub.test:8080'"$'\n'"TODO_HELPER_API_TOKEN='helper-token'" ]] \
    || fail "the guarded worker's hub.conf should hold the URL and only the helper token"
  tmux -L "$SOCK" kill-session -t "=$GW_NAME"
  for _ in $(seq 1 50); do [[ -e "$GW_HUB" ]] || break; sleep 0.1; done
  [[ ! -e "$GW_HUB" ]] || fail "the guarded session's hub.conf outlived the session"
  gw_hooks="$(tmux -L "$SOCK" show-hooks -g session-closed | grep -F -- '--sweep-worker-confs')"
  [[ "$(printf '%s\n' "$gw_hooks" | wc -l | tr -d ' ')" -eq 1 && "$gw_hooks" != *"/gone/copy/"* ]] \
    || fail "a stale sweep hook was kept: $gw_hooks"
  # Quiet and never failing: tmux shows a hook's output or failure over the attached pane.
  [[ "$gw_hooks" == *'--sweep-worker-confs >/dev/null 2>&1 || true"' ]] || fail "the sweep hook is not silent: $gw_hooks"
  for _ in $(seq 1 20); do kill -0 "$gw_proxy_pid" 2>/dev/null || break; sleep 0.1; done
  ! kill -0 "$gw_proxy_pid" 2>/dev/null || fail "the egress proxy outlived its guarded session"
  for _ in $(seq 1 50); do [[ -e "$GW_CACHES" ]] || break; sleep 0.1; done
  [[ ! -e "$GW_CACHES" ]] || fail "the guarded session's caches outlived the session"
  # The unsandboxed sweep and start never follow a symlinked temp or caches folder (as an
  # older profile let a worker leave): the victim's caches stay.
  GW_VICTIM="${HOME}/gw-victim"
  mkdir -p "${GW_VICTIM}/caches"
  echo keep >"${GW_VICTIM}/caches/keep"
  gw_sym_key="$(printf '%s' "ai/claude/todo-gwsym" | shasum -a 256 | cut -c1-12)"
  gw_sym_temp="${HOME}/.ai-remote/status-state/scrape-worker-tmp/${gw_sym_key}"
  ln -s "$GW_VICTIM" "$gw_sym_temp"
  : >"${HOME}/.ai-remote/guarded-workers/todo-gwsym-claude.hub.conf"
  "$OPEN" --sweep-worker-confs 2>"${WP}/sweep.err" || fail "the sweep failed: $(cat "${WP}/sweep.err")"
  [[ -f "${GW_VICTIM}/caches/keep" ]] || fail "the sweep followed a symlinked worker temp folder"
  [[ ! -e "${HOME}/.ai-remote/guarded-workers/todo-gwsym-claude.hub.conf" ]] || fail "the sweep kept the conf of a closed session"
  grep -q 'symlink, left alone' "${WP}/sweep.err" || fail "the sweep didn't log the symlinked temp folder: $(cat "${WP}/sweep.err")"
  rm -f "$gw_sym_temp"
  # A real temp folder whose caches is a symlink: left alone too.
  mkdir -p "$gw_sym_temp"
  ln -s "${GW_VICTIM}/caches" "${gw_sym_temp}/caches"
  : >"${HOME}/.ai-remote/guarded-workers/todo-gwsym-claude.hub.conf"
  "$OPEN" --sweep-worker-confs 2>/dev/null || fail "the sweep failed on a symlinked caches folder"
  [[ -f "${GW_VICTIM}/caches/keep" && -L "${gw_sym_temp}/caches" ]] || fail "the sweep followed a symlinked caches folder"
  rm -rf "$gw_sym_temp"
  # Caches that can't be removed yet (the closed session's last processes still write there):
  # the sweep succeeds, keeps the conf, and the next sweep removes both.
  mkdir -p "${gw_sym_temp}/caches/pycache/busy"
  : >"${gw_sym_temp}/caches/pycache/busy/x.pyc"
  chflags uchg "${gw_sym_temp}/caches/pycache/busy/x.pyc"
  : >"${HOME}/.ai-remote/guarded-workers/todo-gwsym-claude.hub.conf"
  "$OPEN" --sweep-worker-confs 2>"${WP}/sweep.err" || fail "the sweep failed on caches it couldn't remove: $(cat "${WP}/sweep.err")"
  [[ -e "${HOME}/.ai-remote/guarded-workers/todo-gwsym-claude.hub.conf" ]] \
    || fail "the sweep dropped the conf of caches it couldn't remove (nothing would retry them)"
  chflags nouchg "${gw_sym_temp}/caches/pycache/busy/x.pyc"
  "$OPEN" --sweep-worker-confs 2>/dev/null || fail "the retried sweep failed"
  [[ ! -e "${gw_sym_temp}/caches" && ! -e "${HOME}/.ai-remote/guarded-workers/todo-gwsym-claude.hub.conf" ]] \
    || fail "the retried sweep left the caches or conf"
  rm -rf "$gw_sym_temp"
  # Read-only dirs (Go module dirs a toolchain switch or the agent's own GOFLAGS left 0555)
  # go in one sweep; a symlink inside the caches is never followed (its target keeps its mode).
  mkdir -p "${gw_sym_temp}/caches/gomod/golang.org/toolchain@v0.0.1/bin" "${GW_VICTIM}/ro"
  : >"${gw_sym_temp}/caches/gomod/golang.org/toolchain@v0.0.1/bin/go"
  ln -s "${GW_VICTIM}/ro" "${gw_sym_temp}/caches/gomod/link"
  chmod 555 "${gw_sym_temp}/caches/gomod/golang.org/toolchain@v0.0.1/bin" \
    "${gw_sym_temp}/caches/gomod/golang.org/toolchain@v0.0.1" "${gw_sym_temp}/caches/gomod/golang.org" "${GW_VICTIM}/ro"
  : >"${HOME}/.ai-remote/guarded-workers/todo-gwsym-claude.hub.conf"
  "$OPEN" --sweep-worker-confs 2>"${WP}/sweep.err" || fail "the sweep failed on read-only dirs: $(cat "${WP}/sweep.err")"
  [[ ! -e "${gw_sym_temp}/caches" && ! -e "${HOME}/.ai-remote/guarded-workers/todo-gwsym-claude.hub.conf" ]] \
    || fail "the sweep left read-only cache dirs or the conf: $(cat "${WP}/sweep.err")"
  [[ "$(stat -f %Lp "${GW_VICTIM}/ro")" == 555 ]] || fail "the sweep followed a symlink in the caches"
  chmod 755 "${GW_VICTIM}/ro"
  rm -rf "$gw_sym_temp"
  # The start path: a symlinked temp folder refuses the start (exit 90) before touching it.
  GW_TEMP="${GW_OUT%/*}"
  rm -rf "$GW_TEMP"
  ln -s "$GW_VICTIM" "$GW_TEMP"
  status=0
  AI_TODO_CLAUDE_BIN="$GW_CLAUDE" AI_TODO_HUB_CONF="$WP_CONF" AI_TODO_OPEN_DETACH=1 \
    "$OPEN" --guarded-worker "$GW_NAME" "$GW_TREE" "$GW_SID" >/dev/null 2>"${WP}/gw.err" || status=$?
  [[ $status -eq 90 ]] && grep -q 'temp folder is a symlink' "${WP}/gw.err" \
    || fail "a guarded start through a symlinked temp folder: $status $(cat "${WP}/gw.err")"
  [[ -f "${GW_VICTIM}/caches/keep" && ! -e "${GW_VICTIM}/caches/cargo" ]] || fail "a guarded start followed a symlinked temp folder"
  ! tmux -L "$SOCK" has-session -t "=$GW_NAME" 2>/dev/null || fail "a guarded start through a symlinked temp folder started a session"
  rm -f "$GW_TEMP"
  # Reopened without the flag (the app's attach path): the marker keeps it guarded.
  # Also: no shared Go download cache means no file:// entry, and the user's own GOPROXY
  # and GOFLAGS are kept. The last run's caches hold read-only dirs (a Go toolchain): the
  # start still clears them.
  mkdir -p "${GW_TEMP}/caches/gomod/golang.org/toolchain@v0.0.1/bin"
  chmod 700 "$GW_TEMP"
  chmod 555 "${GW_TEMP}/caches/gomod/golang.org/toolchain@v0.0.1/bin" "${GW_TEMP}/caches/gomod/golang.org/toolchain@v0.0.1"
  rm -f "$GW_OUT"
  rm -rf "${HOME}/go"
  status=0
  env -u GOMODCACHE -u GOPATH GOPROXY=https://goproxy.example,direct GOFLAGS=-mod=mod \
    AI_TODO_CLAUDE_BIN="$GW_CLAUDE" AI_TODO_HUB_CONF="$WP_CONF" AI_TODO_OPEN_DETACH=1 \
    "$OPEN" "$GW_NAME" "$GW_TREE" "$GW_SID" >/dev/null 2>"${WP}/gw.err" || status=$?
  [[ $status -eq 0 ]] || fail "guarded worker reopen: $status $(cat "${WP}/gw.err")"
  for _ in $(seq 1 50); do [[ -e "$GW_OUT" ]] && break; sleep 0.1; done
  grep -qxF 'arg={"sandbox":{"enabled":false}}' "$GW_OUT" && ! grep -q 'mac conf readable' "$GW_OUT" \
    || fail "a reopen lost the guarded sandbox: $(cat "$GW_OUT" 2>/dev/null)"
  grep -qxF 'env GOPROXY=https://goproxy.example,direct' "$GW_OUT" && grep -qxF 'env GOFLAGS=-mod=mod -modcacherw' "$GW_OUT" \
    || fail "a guarded worker's Go settings without a shared download cache: $(grep '^env GO' "$GW_OUT")"
  [[ ! -e "${GW_TEMP}/caches/gomod/golang.org" ]] || fail "a guarded start kept the last run's read-only caches"
  tmux -L "$SOCK" kill-session -t "=$GW_NAME"
  # A bad sandbox-allow.conf stops the start (exit 64, naming the line), before any session.
  echo 'bogus x' >"${HOME}/.ai-remote/sandbox-allow.conf"
  status=0
  AI_TODO_CLAUDE_BIN="$GW_CLAUDE" AI_TODO_HUB_CONF="$WP_CONF" AI_TODO_OPEN_DETACH=1 \
    "$OPEN" --guarded-worker "$GW_NAME" "$GW_TREE" "$GW_SID" >/dev/null 2>"${WP}/gw.err" || status=$?
  [[ $status -eq 64 ]] && grep -q 'sandbox-allow.conf line 1' "${WP}/gw.err" \
    || fail "a bad sandbox-allow.conf: $status $(cat "${WP}/gw.err")"
  ! tmux -L "$SOCK" has-session -t "=$GW_NAME" 2>/dev/null || fail "a bad sandbox-allow.conf still started the worker"
  rm -f "${HOME}/.ai-remote/sandbox-allow.conf" "${HOME}/.ai-remote/guarded-workers/todo-gwfix-claude"
  pass "guarded_worker_starts_in_the_fix_profile (Claude sandbox off, auto mode, no SSH agent, per-run hub.conf and caches, no symlink followed by sweep or start, marker persists, bad allow file exit 64)"

  GW_TRUST="ai/claude/todo-gwtrust"
  mkdir -p "$GW_TREE/webapp"
  cat >"${WP}/gw-trust" <<'SH'
#!/bin/sh
cat ../.git >/dev/null || exit 1
git rev-parse --git-common-dir >/dev/null || exit 1
if (echo changed >../unexpected-root-write) 2>/dev/null; then exit 1; fi
printf '%s\n' 'Quick safety check: Is this a project you created or one you trust?' \
  'No, exit' 'Yes, I trust this folder and its repository'
exec sleep 300
SH
  chmod +x "${WP}/gw-trust"
  printf '%s\n' 'First message' >"${WP}/gw-prompt"
  out="$(AI_TODO_CLAUDE_BIN="${WP}/gw-trust" AI_TODO_HUB_CONF="$WP_CONF" \
    "$OPEN" --detached --guarded-worker --prompt-file "${WP}/gw-prompt" "$GW_TRUST" "$GW_TREE/webapp" \
    aaaaaaaa-0000-4000-8000-0000000000f4 2>"${WP}/gw-trust.err")" || fail "guarded trust start: $(cat "${WP}/gw-trust.err")"
  [[ "$out" == awaiting-trust ]] || fail "guarded worker hid the trust prompt: '$out'"
  tmux -L "$SOCK" has-session -t "=$GW_TRUST" || fail "guarded worker killed the pane waiting for trust"
  tmux -L "$SOCK" kill-session -t "=$GW_TRUST"
  pass "guarded_worker_reads_worktree_gitfile_from_subfolder_and_preserves_trust_prompt"

  # Codex guarded workers are refused like read-only ones: Codex writes shared state at startup.
  GWC_NAME="ai/codex/todo-gwcodex"
  status=0
  AI_TODO_OPEN_DETACH=1 "$OPEN" --guarded-worker "$GWC_NAME" "$GW_TREE" - codex >/dev/null 2>"${WP}/gwc.err" || status=$?
  [[ $status -eq 91 ]] && grep -q 'CODEX_HOME' "${WP}/gwc.err" && grep -qi 'guarded' "${WP}/gwc.err" \
    || fail "a Codex guarded worker was not refused: $status $(cat "${WP}/gwc.err")"
  ! tmux -L "$SOCK" has-session -t "=$GWC_NAME" 2>/dev/null || fail "a refused Codex guarded worker started a session"
  [[ ! -e "${HOME}/.ai-remote/guarded-workers/todo-gwcodex-codex" ]] || fail "a refused Codex guarded worker left a marker"
  mkdir -p "${HOME}/.ai-remote/guarded-workers"
  : >"${HOME}/.ai-remote/guarded-workers/todo-gwcodex-codex"
  status=0
  AI_TODO_OPEN_DETACH=1 "$OPEN" "$GWC_NAME" "$GW_TREE" - codex >/dev/null 2>&1 || status=$?
  [[ $status -eq 91 ]] || fail "a Codex session with a guarded launch marker was not refused: $status"
  rm -f "${HOME}/.ai-remote/guarded-workers/todo-gwcodex-codex"
  tmux -L "$SOCK" kill-session -t "=gw-keep"
  rm -rf "$FX"
  pass "codex_guarded_worker_is_refused (exit 91 naming CODEX_HOME, before any session or marker)"
else
  echo "SKIP: worker sandbox profile (no /usr/bin/sandbox-exec)"
fi

# --- watchers/sentry ----------------------------------------------------------------------
# A fake Sentry: issues per project from <dir>/issues-<project>.json, PAGE per page with Link
# cursors, latest events from <dir>/event-<id>.json, PUT resolves logged; <dir>/status forces
# an HTTP error.
SENTRY="${SCRIPT_DIR}/../../watchers/sentry/watcher"
[[ -x "$SENTRY" ]] && python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); assert m["name"] == "sentry" and m["resolve"] is True and m["resolve_label"] == "Resolve in Sentry", m; assert {s["key"] for s in m["settings"]} >= {"SENTRY_TOKEN", "SENTRY_ORG", "SENTRY_PROJECTS"}, m' "${SCRIPT_DIR}/../../watchers/sentry/watcher.json" \
  || fail "the sentry plugin (watcher + watcher.json) is not in ai-session-remote/watchers/sentry"
SN_DIR="${SANDBOX}/sentry"
mkdir -p "$SN_DIR"
python3 - "$SN_DIR" <<'PY' &
import json, os, sys, urllib.parse
from http.server import BaseHTTPRequestHandler, HTTPServer
d = sys.argv[1]
class Sentry(BaseHTTPRequestHandler):
    def reply(self, code, body, headers=None):
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(json.dumps(body).encode())
    def handle_any(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0)).decode()
        u = urllib.parse.urlparse(self.path)
        with open(os.path.join(d, "log"), "a") as f:
            f.write(json.dumps({"method": self.command, "path": u.path, "query": u.query,
                                "auth": self.headers.get("Authorization"), "body": body}) + "\n")
        status = os.path.join(d, "status")
        if os.path.exists(status):
            return self.reply(int(open(status).read()), {"detail": "nope"})
        parts = u.path.strip("/").split("/")
        q = urllib.parse.parse_qs(u.query)
        if parts[:1] == ["projects"] and parts[3:] == ["issues"]:
            issues = json.load(open(os.path.join(d, "issues-%s.json" % parts[2])))
            page = int(open(os.path.join(d, "page")).read()) if os.path.exists(os.path.join(d, "page")) else 100
            start = int((q.get("cursor") or ["0"])[0])
            more = start + page < len(issues)
            link = '<http://x/?cursor=%d>; rel="next"; results="%s"; cursor="%d"' % (start + page, "true" if more else "false", start + page)
            return self.reply(200, issues[start:start + page], {"Link": link})
        if parts[:1] == ["organizations"] and parts[4:] == ["events", "latest"]:
            path = os.path.join(d, "event-%s.json" % parts[3])
            if parts[3] == "13":
                return self.reply(404, {"detail": "no event"})
            return self.reply(200, json.load(open(path)) if os.path.exists(path) else {})
        if self.command == "PUT" and parts[:1] == ["organizations"] and len(parts) == 4:
            return self.reply(200, {"status": "resolved"})
        self.reply(404, {})
    do_GET = handle_any
    do_PUT = handle_any
    def log_message(self, *args):
        pass
import socket
socket.getfqdn = lambda name="": name or "localhost"  # HTTPServer.server_bind: no reverse DNS (stalls on CI runners)
server = HTTPServer(("127.0.0.1", 0), Sentry)
open(os.path.join(d, "port"), "w").write(str(server.server_port))
server.serve_forever()
PY
EXTRA_PIDS="$EXTRA_PIDS $!"
for _ in $(seq 1 50); do [[ -s "${SN_DIR}/port" ]] && break; sleep 0.1; done
sentry_issue() { # <id> <short> <project slug>
  printf '{"id":"%s","shortId":"%s","title":"boom %s","culprit":"handler.go in Serve","level":"error","count":"36","userCount":2,"firstSeen":"2026-10-01T10:00:00Z","lastSeen":"2026-11-02T09:00:00Z","permalink":"https://globex.sentry.io/issues/%s/","project":{"slug":"%s"}}' "$1" "$2" "$1" "$1" "$3"
}
printf '[%s,%s,%s]' "$(sentry_issue 11 GO-HTTP-9 go-http)" "$(sentry_issue 12 GO-HTTP-N go-http)" "$(sentry_issue 13 GO-HTTP-P go-http)" >"${SN_DIR}/issues-go-http.json"
printf '[%s]' "$(sentry_issue 21 WEBAPP-1 globex-revenue-webapp)" >"${SN_DIR}/issues-globex-revenue-webapp.json"
cat >"${SN_DIR}/event-11.json" <<'JSON'
{"eventID": "sample-event", "contexts": {"trace": {"trace_id": "sample-trace", "op": "http.server"}}, "tags": [{"key": "environment", "value": "production"}], "message": "", "entries": [{"type": "exception", "data": {"values": [{"type": "*errors.errorString", "value": "serpapi request failed: 429",
 "stacktrace": {"frames": [{"filename": "runtime/proc.go", "lineNo": 1, "function": "main", "inApp": false},
                           {"filename": "internal/serp/client.go", "lineNo": 88, "function": "Fetch", "inApp": true}]}}]}}]}
JSON
echo 2 >"${SN_DIR}/page"
sentry() {
  SENTRY_API="http://127.0.0.1:$(cat "${SN_DIR}/port")" SENTRY_TOKEN=sntrys_secret_token SENTRY_ORG=globex-revenue \
    SENTRY_PROJECTS=go-http,globex-revenue-webapp SENTRY_FOLDERS=go-http=globex-revenue-backend,globex-revenue-webapp=globex-revenue-webapp \
    AI_TODO_WATCH_STATE_DIR="${SN_DIR}/state" "$SENTRY" "$@"
}

out=$(sentry check) || fail "sentry check failed"
python3 - "$out" <<'PY' || fail "sentry check output: $out"
import json, sys
r = json.loads(sys.argv[1])
assert r["partial"] is False, r
keys = [p["key"] for p in r["problems"]]
assert keys == ["sentry:11", "sentry:12", "sentry:13", "sentry:21"], keys
p = r["problems"][0]
assert p["title"] == "GO-HTTP-9: boom 11", p
assert p["folder"] == "globex-revenue-backend" and r["problems"][3]["folder"] == "globex-revenue-webapp", r
assert p["url"] == "https://globex.sentry.io/issues/11/", p
assert "handler.go in Serve" in p["details"] and "36 events" in p["details"], p["details"]
assert "serpapi request failed: 429" in p["details"] and "internal/serp/client.go:88 in Fetch" in p["details"], p["details"]
assert "runtime/proc.go:1 in main [library]" in p["details"], p["details"]
assert "trace context: trace_id=sample-trace, op=http.server" in p["details"], p["details"]
assert "environment: production" in p["details"] and "Event: sample-event" in p["details"], p["details"]
PY
grep -q '"auth": "Bearer sntrys_secret_token"' "${SN_DIR}/log" || fail "sentry: no token sent"
grep -q 'is%3Aunresolved' "${SN_DIR}/log" || fail "sentry: not unresolved issues: $(head -1 "${SN_DIR}/log")"
pass "sentry_check_lists_unresolved_with_folders"

read_events() { grep 'events/latest' "${SN_DIR}/log" | grep -vc 'issues/13/' || true; }
events_before=$(read_events)
sentry check >/dev/null || fail "second sentry check failed"
[[ $(read_events) -eq $events_before ]] || fail "events fetched again"
[[ $(grep -c 'issues/13/events' "${SN_DIR}/log") -eq 2 ]] || fail "an unreadable event was not tried again"
python3 - "${SN_DIR}/issues-go-http.json" <<'PYTEST'
import json, sys
path = sys.argv[1]
with open(path) as file:
    issues = json.load(file)
issues[0]["lastSeen"] = "2026-11-03T09:00:00Z"
with open(path, "w") as file:
    json.dump(issues, file)
PYTEST
sentry check >/dev/null || fail "Sentry check after new activity failed"
[[ $(read_events) -eq $((events_before + 1)) ]] || fail "latest event was not refreshed for new activity"
rm -rf "${SN_DIR}/state"
sentry check >/dev/null || fail "a missing event failed the check"
pass "sentry_events_fetched_once (and a missing event doesn't fail the check)"

# Untrusted event text: clipped per field, few breadcrumbs, no control characters. Four long
# library frames push the joined details past MAX_DETAILS (4000), so the cut fires: the last
# breadcrumbs go and the in-app stack frame stays.
printf '[%s]' "$(sentry_issue 31 GO-HTTP-X go-http)" >"${SN_DIR}/issues-go-http.json"
echo 100 >"${SN_DIR}/page"
python3 - "${SN_DIR}/event-31.json" <<'PYTEST'
import json, sys
crumbs = [{"timestamp": "t%d" % i, "category": "c\x1b[2Jx" + "k" * 400, "level": "info", "message": "crumb%d\nForged: yes " % i + "m" * 400} for i in range(20)]
event = {"eventID": "evil\nInjected: 1", "transaction": "tx" * 400, "message": "msg" * 500,
         "tags": [{"key": "environment", "value": "prod\x07" + "e" * 400}],
         "entries": [{"type": "exception", "data": {"values": [{"type": "Boom\x1b", "value": "A\x1b]52;c;AAAA\x07\tB\r\nC" + "x" * 5000,
                         "stacktrace": {"frames": [{"filename": "internal/serp/client.go", "lineNo": 88, "function": "Fetch", "inApp": True}]
                                        + [{"filename": "vendor/lib%d/" % i + "p" * 300, "lineNo": i, "function": "f", "inApp": False} for i in range(4)]}}]}},
                     {"type": "breadcrumbs", "data": {"values": crumbs}}]}
json.dump(event, open(sys.argv[1], "w"))
PYTEST
mkdir -p "${SN_DIR}/state-evil"
# A summary cached by the old version (unclipped) must be rebuilt, not served.
python3 - "${SN_DIR}/state-evil/sentry-events.json" <<'PYTEST'
import json, sys
json.dump({"31": {"version": 2, "last_seen": "2026-11-02T09:00:00Z", "summary": "OLDCACHE\x1b[2J" + "z" * 5000}}, open(sys.argv[1], "w"))
PYTEST
out=$(AI_TODO_WATCH_STATE_DIR="${SN_DIR}/state-evil" SENTRY_API="http://127.0.0.1:$(cat "${SN_DIR}/port")" SENTRY_TOKEN=x SENTRY_ORG=o SENTRY_PROJECTS=go-http "$SENTRY" check) || fail "evil event check failed"
python3 - "$out" <<'PYTEST' || fail "sentry untrusted text not clipped"
import json, re, sys
d = json.loads(sys.argv[1])["problems"][0]["details"]
# The cut fired: exactly MAX_DETAILS long, ending with the pointer to Sentry.
assert len(d) == 4000, len(d)
assert d.endswith("\n[More event details are available in Sentry.]"), d[-80:]
assert not re.search(r"[\x00-\x09\x0b-\x1f\x7f]", d), repr(d[:200])
for line in d.split("\n"):
    assert len(line) <= 300 + 40, (len(line), line[:60])
crumbs = [l for l in d.split("\n") if l.startswith("  t")]
# The summary keeps 5 breadcrumbs; the cut dropped some of them, but not all.
assert 1 <= len(crumbs) < 5, len(crumbs)
assert "Forged:" not in "".join(l[:8] for l in d.split("\n")), d
assert not any(l.startswith(("Forged", "Injected")) for l in d.split("\n")), d
assert "Boom" in d and "AAAA" in d
assert "internal/serp/client.go:88 in Fetch" in d, "stack frame lost to the cap"
assert "OLDCACHE" not in d, "stale cached summary served"
PYTEST
pass "sentry_untrusted_text_clipped"

python3 -c '
import json, sys
print(json.dumps([{"id": str(1000 + i), "shortId": "GO-%d" % i, "title": "t", "project": {"slug": "go-http"}} for i in range(501)]))' >"${SN_DIR}/issues-go-http.json"
echo 100 >"${SN_DIR}/page"
mkdir -p "${SN_DIR}/state-big" && out=$(AI_TODO_WATCH_STATE_DIR="${SN_DIR}/state-big" SENTRY_API="http://127.0.0.1:$(cat "${SN_DIR}/port")" SENTRY_TOKEN=x SENTRY_ORG=o SENTRY_PROJECTS=go-http SENTRY_NO_EVENTS=1 "$SENTRY" check) || fail "big check failed"
python3 -c 'import json,sys; r=json.loads(sys.argv[1]); assert r["partial"] is True and len(r["problems"]) == 500, (r["partial"], len(r["problems"]))' "$out" || fail "partial not reported"
pass "sentry_check_partial_past_500"

python3 -c '
import json
print(json.dumps([{"id": str(3000 + i), "shortId": "GO-%d" % i, "title": "t", "project": {"slug": "go-http"}} for i in range(25)]))' >"${SN_DIR}/issues-go-http.json"
: >"${SN_DIR}/log"
cap_check() { AI_TODO_WATCH_STATE_DIR="${SN_DIR}/state-cap" SENTRY_API="http://127.0.0.1:$(cat "${SN_DIR}/port")" SENTRY_TOKEN=x SENTRY_ORG=o SENTRY_PROJECTS=go-http "$SENTRY" check; }
out=$(cap_check) || fail "capped check failed"
python3 -c 'import json,sys; assert len(json.loads(sys.argv[1])["problems"]) == 25' "$out" || fail "capped check lost issues"
[[ $(grep -c 'events/latest' "${SN_DIR}/log") -eq 20 ]] || fail "first check fetched $(grep -c 'events/latest' "${SN_DIR}/log") events, not 20"
cap_check >/dev/null || fail "second capped check failed"
[[ $(grep -c 'events/latest' "${SN_DIR}/log") -eq 25 ]] || fail "second check did not fetch the other 5 events"
pass "sentry_event_fetches_capped_per_check (a big backlog fills in over several checks)"

: >"${SN_DIR}/log"
out=$(sentry resolve sentry:11) || fail "resolve failed"
grep -q '"method": "PUT", "path": "/organizations/globex-revenue/issues/11/"' "${SN_DIR}/log" || fail "resolve request: $(cat "${SN_DIR}/log")"
grep -q 'resolved' "${SN_DIR}/log" || fail "resolve body"
status=0; sentry resolve nonsense >/dev/null 2>&1 || status=$?
[[ $status -eq 64 ]] || fail "bad key exit $status"
pass "sentry_resolve_puts_resolved"

echo 401 >"${SN_DIR}/status"
status=0; sentry check >/dev/null 2>"${SN_DIR}/err" || status=$?
rm -f "${SN_DIR}/status"
[[ $status -eq 1 ]] || fail "http error exit $status"
grep -q 'HTTP 401' "${SN_DIR}/err" || fail "error text: $(cat "${SN_DIR}/err")"
! grep -q sntrys_secret_token "${SN_DIR}/err" || fail "token printed"
status=0; SENTRY_TOKEN= "$SENTRY" check >/dev/null 2>"${SN_DIR}/err" || status=$?
[[ $status -eq 65 ]] && grep -q SENTRY_TOKEN "${SN_DIR}/err" || fail "missing token: $status $(cat "${SN_DIR}/err")"
pass "sentry_http_error_hides_token"

# --- watchers/scrape-health ----------------------------------------------------------------
SH_W="${SCRIPT_DIR}/../../watchers/scrape-health/watcher"
[[ -x "$SH_W" ]] && python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); assert m["name"] == "scrape-health" and m["resolve"] is False, m; assert [s["key"] for s in m["settings"] if not s.get("optional")] == ["SCRAPE_HEALTH_SSH"], m' "${SCRIPT_DIR}/../../watchers/scrape-health/watcher.json" \
  || fail "the scrape-health plugin (watcher + watcher.json) is not in ai-session-remote/watchers/scrape-health"
SH_DIR="${SANDBOX}/scrape-health"
mkdir -p "$SH_DIR"
cat >"${SH_DIR}/report.md" <<'EOF'
# Scrape fleet health — 2026-10-16T11:00:01Z

## Silent hotels (in rotation, no prices in 48h)

- **ALERT** silent hotel: Unable to find image 'postgres:16' locally (provider | hotel | prices | jobs | last_job)
- **ALERT** silent hotel: 16: Pulling from library/postgres (provider | hotel | prices | jobs | last_job)
- **ALERT** silent hotel: clockpms | 13476 | 0 | 2 | 2026-10-15 21:22:13+00 (provider | hotel | prices | jobs | last_job)

## Providers in rotation with zero prices in 48h

- **ALERT** provider fully silent: clockpms | 2 | 0 (provider | hotels_expected | prices)

## Dispatch capacity (7d)

- **ALERT** burning dispatch capacity (>=20 jobs, 0 prices in 7d): webhotelier | https://x.reserve-online.net | 150
- **ALERT** burning dispatch capacity (>=20 jobs, 0 prices in 7d): webhotelier | https://x.reserve-online.net | 151

**Result: 5 alert(s) raised.**
EOF
touch "${SH_DIR}/report.md"
SCRAPE_HEALTH_LOCAL_REPORT="${SH_DIR}/report.md" SCRAPE_HEALTH_FOLDER=scrapers "$SH_W" check >"${SH_DIR}/out.json" || fail "scrape-health check failed"
python3 - "${SH_DIR}/out.json" <<'PY' || fail "scrape-health problems wrong: $(cat "${SH_DIR}/out.json")"
import json, sys
d = json.load(open(sys.argv[1]))
assert d["partial"] is True, d
keys = [p["key"] for p in d["problems"]]
assert keys == ["scrape-health:silent-hotel:clockpms|13476", "scrape-health:provider-fully-silent:clockpms",
                "scrape-health:burning-dispatch-capacity:webhotelier|https://x.reserve-online.net",
                "scrape-health:noisy-report"], keys
assert all(p["folder"] == "scrapers" for p in d["problems"]), d
assert d["problems"][0]["title"] == "Silent hotel: clockpms · 13476", d["problems"][0]
assert "Silent hotels" in d["problems"][0]["details"], d["problems"][0]
assert "2 alert line(s)" in d["problems"][3]["title"] and "Pulling from" in d["problems"][3]["details"], d["problems"][3]
PY
cat >"${SH_DIR}/groups.md" <<'EOF'
# Scrape fleet health — 2026-12-30T11:00:01Z

- **ALERT** silent hotel: hilton | https://b.example/one | 0 | 2 | x (provider | hotel | prices | jobs | last_job)
- **SCRAPE FAILURE** {"provider":"hilton","hotel":"https://b.example/one","error":"API HTTP 400","failed_at":"2026-12-30T01:00:00Z","job_id":"j1","consecutive_failures":2,"last_successful_job_id":null}
- **SCRAPE FAILURE** {"provider":"hilton","hotel":"https://b.example/two","error":"Timeout","failed_at":"2026-12-30T09:00:00Z","job_id":"j2","consecutive_failures":2,"last_successful_job_id":null}
- **SCRAPE FAILURE** {"provider":"clockpms","hotel":"https://s.example","error":"Timeout","failed_at":"2026-12-30T09:00:00Z","job_id":"j3","consecutive_failures":2,"last_successful_job_id":null}
**Scrape failure snapshot: complete.**
EOF
AI_TODO_SCRAPE_HEALTH_PROTOCOL=2 SCRAPE_HEALTH_LOCAL_REPORT="${SH_DIR}/groups.md" "$SH_W" check >"${SH_DIR}/groups.json" || fail "grouping check failed"
python3 - "${SH_DIR}/groups.json" <<'PY' || fail "scrape-health groups wrong: $(cat "${SH_DIR}/groups.json")"
import json, sys
groups = [p["investigation_group"] for p in json.load(open(sys.argv[1]))["problems"]]
assert len(groups) == 4 and len(set(groups[:3])) == 1 and groups[3] != groups[0], groups
PY
pass "scrape_health_groups_by_provider (silent hotels and failures of one provider are one investigation)"
pass "scrape_health_alerts_become_problems (stable keys, one per hotel, leaked lines are one noise problem)"

touch -t 202001010000 "${SH_DIR}/report.md"
SCRAPE_HEALTH_LOCAL_REPORT="${SH_DIR}/report.md" "$SH_W" check | grep -q '"key": "scrape-health:stale-report"' || fail "an old report did not raise stale-report"
printf '# Scrape fleet health — ok\n\nNone.\n' >"${SH_DIR}/report.md"
[[ "$(SCRAPE_HEALTH_LOCAL_REPORT="${SH_DIR}/report.md" "$SH_W" check)" == '{"problems": [], "partial": false}' ]] || fail "a healthy report should have no problems"
status=0; env -u SCRAPE_HEALTH_SSH "$SH_W" check >/dev/null 2>"${SH_DIR}/err" || status=$?
[[ $status -eq 65 ]] && grep -q SCRAPE_HEALTH_SSH "${SH_DIR}/err" || fail "missing host: $status $(cat "${SH_DIR}/err")"
status=0; SCRAPE_HEALTH_SSH='root@x;rm' "$SH_W" check >/dev/null 2>&1 || status=$?
[[ $status -eq 65 ]] || fail "a host with shell characters was accepted: $status"
pass "scrape_health_stale_healthy_and_bad_settings"

[[ ! -e "${SANDBOX}/guard.log" ]] || fail "a test reached a real binary: $(cat "${SANDBOX}/guard.log")"
echo "All ${passes} todo script tests passed."
SUITE_COMPLETE=1
