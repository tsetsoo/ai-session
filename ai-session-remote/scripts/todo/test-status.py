#!/usr/bin/env python3
"""Offline status regressions: no accounts, real homes or production hub requests."""
import concurrent.futures
import hashlib
import json
import os
from pathlib import Path
import tempfile
import subprocess
import sys
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from unittest.mock import patch

import ai_todo_status as status


class StatusTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.home = Path(self.temp.name)
        self.environment = patch.dict(os.environ, {"HOME": str(self.home), "AI_TODO_STATUS_DIR": str(self.home / "queue")})
        self.environment.start()
        self.requests = []
        self.approval_requests = []
        self.approval_response = {"approved": False}
        self.http_status = 204
        self.conversations = []
        self.links = []
        owner = self

        class Hub(BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(200)
                self.end_headers()
                self.wfile.write(json.dumps(owner.conversations).encode())

            def do_PUT(self):
                owner.links.append((self.path, json.loads(self.rfile.read(int(self.headers["Content-Length"])))))
                self.send_response(getattr(owner, "put_status", 200))
                self.end_headers()

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                if self.path == "/api/conversations/approve":
                    owner.approval_requests.append(body)
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.end_headers()
                    self.wfile.write(json.dumps(getattr(owner, "approval_response", {"approved": False})).encode())
                    return
                owner.requests.append(body)
                self.send_response(owner.http_status)
                self.end_headers()

            def log_message(self, *args):
                pass

        self.hub = ThreadingHTTPServer(("127.0.0.1", 0), Hub)
        self.thread = threading.Thread(target=self.hub.serve_forever, daemon=True)
        self.thread.start()
        conf = self.home / "hub.conf"
        conf.write_text("TODO_HUB_URL='http://127.0.0.1:%s'\nTODO_API_TOKEN='not-a-real-token'\n" % self.hub.server_port)
        os.environ["AI_TODO_HUB_CONF"] = str(conf)

    def tearDown(self):
        self.hub.shutdown()
        self.hub.server_close()
        self.thread.join()
        self.environment.stop()
        self.temp.cleanup()

    def body(self, state, sid="thread-1"):
        return {"session_id": sid, "status": state, "attended": False}

    def record(self, sid="thread-1"):
        return status.read_json(status.root() / (sid + ".json"))

    def test_records_and_locks_never_written_through_a_planted_symlink(self):
        # Sandboxed workers can write their own records' temp names and locks: a symlink left
        # there must not make an unsandboxed writer clobber or create the file it points at.
        root = status.root()
        root.mkdir(parents=True)
        victim = self.home / "victim"
        victim.write_text("keep")
        path = root / "claude.11111111-2222-4333-8444-555555555555.json"
        path.with_name(path.name + ".tmp-" + str(os.getpid())).symlink_to(victim)
        status.atomic_json(path, {"ok": 1})
        self.assertEqual(victim.read_text(), "keep")
        self.assertFalse(path.is_symlink())
        self.assertEqual(json.loads(path.read_text()), {"ok": 1})
        missing = self.home / "created-by-lock"
        (root / "claude.11111111-2222-4333-8444-555555555555.lock").symlink_to(missing)
        with self.assertRaises(OSError):
            with status.session_lock("11111111-2222-4333-8444-555555555555", tool="claude"):
                pass
        self.assertFalse(missing.exists())

    def test_runtime_distinguishes_work_approval_question_and_disconnected(self):
        self.assertEqual(status.runtime_status({"type": "active", "activeFlags": []}), ("busy", None))
        self.assertEqual(status.runtime_status({"type": "active", "activeFlags": ["waitingOnApproval"]})[0], "waiting")
        self.assertEqual(status.runtime_status({"type": "active", "activeFlags": ["waitingOnUserInput"]})[0], "waiting")
        self.assertEqual(status.runtime_status({"type": "idle"}), ("idle", None))
        self.assertIsNone(status.runtime_status({"type": "notLoaded"}))

    def permission_report(self):
        return {"session_id": "thread-wait", "status": "waiting", "tool": "claude",
                "message": "Claude needs approval: Bash", "prompt_id": "new-tool",
                "_hook_event": "PermissionRequest"}

    def test_check_approvals_dispatches_keys_to_bound_pane(self):
        pane = ["ai/claude/task", "%7", "100", "90", "0"]
        with patch.object(status, "pane_identity", return_value=pane):
            status.publish(self.permission_report(), 100, try_send=False)
        self.approval_response = {"approved": True, "tmux_name": pane[0], "key": "1", "prompt_id": "new-tool"}
        with patch.object(status, "send_approval_keys") as dispatched:
            status.check_approvals()
        dispatched.assert_called_once_with(pane[0], "1", "claude", pane)
        self.assertEqual(len(self.approval_requests), 1)
        self.assertTrue(self.approval_requests[0]["pane_bound"])
        self.assertEqual(self.approval_requests[0]["prompt_id"], "new-tool")

    def test_relay_releases_when_prompt_changes_or_send_fails(self):
        pane = ["ai/claude/task", "%7", "100", "90", "0"]
        for changed, window in ((False, 10), (True, 10), (False, 0)):
            with self.subTest(changed=changed, window=window), patch.object(status, "pane_identity", return_value=pane):
                body = self.permission_report()
                status.publish(body, try_send=False)
                actions = []

                def claim(tool, sid, *, claim_id, prompt_id, action="claim"):
                    actions.append(action)
                    if action != "claim":
                        return {}
                    if changed:
                        status.publish(dict(body, prompt_id="replacement"), try_send=False)
                    return {"approved": True, "tmux_name": pane[0], "key": "Escape",
                            "status_revision": 1, "prompt_id": prompt_id, "claim_id": claim_id,
                            "delivery_window_seconds": window}

                with patch.object(status, "claim_approval", side_effect=claim), \
                        patch.object(status, "send_approval_keys", return_value="release") as dispatch:
                    status.check_approvals()
                    self.assertEqual(dispatch.call_count, 1 if not changed and window else 0)
                self.assertEqual(actions, ["claim", "release"])

    def test_permission_identity_survives_only_an_unchanged_heartbeat(self):
        pane = ["ai/claude/task", "%7", "100", "90", "0"]
        with patch.object(status, "pane_identity", return_value=pane):
            status.publish(self.permission_report(), 100, try_send=False)
        report = {"session_id": "thread-wait", "status": "waiting",
                  "tool": "claude", "message": "Claude needs approval"}
        path = status.root() / "claude.thread-wait.json"
        status.publish(dict(report, _runtime_heartbeat=True), 200, source="runtime", try_send=False)
        saved = status.read_json(path)
        self.assertEqual(saved["body"]["prompt_id"], "new-tool")
        self.assertEqual(saved["prompt_pane"], pane)
        status.publish(report, 300, source="runtime", try_send=False)
        self.assertNotIn("prompt_id", status.read_json(path)["body"])

    def test_approval_keys_follow_each_tools_prompt(self):
        for tool, key, keys in (("claude", "1", ["1", "Enter"]), ("codex", "y", ["y"]),
                                ("claude", "Escape", ["Escape"])):
            pane = ["ai/task", "%7", "100", "90", "0"]
            with self.subTest(tool=tool, key=key), patch.object(status, "pane_identity", return_value=pane), \
                    patch.object(status.subprocess, "run") as run:
                status.send_approval_keys(pane[0], key, tool, pane)
                run.assert_called_once_with(
                    ["tmux", "send-keys", "-t", "%7", "--", *keys], timeout=2, check=False,
                )
        with patch.object(status, "pane_identity", return_value=["ai/task", "%7", "101", "90", "0"]), \
                patch.object(status.subprocess, "run") as run:
            self.assertEqual(status.send_approval_keys(pane[0], "1", "claude", pane), "release")
            run.assert_not_called()

    def test_send_approval_keys_refuses_unknown_key(self):
        pane = ["ai/task", "%7", "100", "90", "0"]
        with patch.object(status, "pane_identity", return_value=pane), \
                patch.object(status.subprocess, "run") as run:
            self.assertEqual(status.send_approval_keys(pane[0], "rm -rf ~", "claude", pane), "release")
            run.assert_not_called()

    def test_stale_hook_cannot_replace_newer_completion(self):
        status.publish(self.body("busy"), 100, try_send=False)
        status.publish(self.body("idle"), 300, try_send=False)
        status.publish(self.body("waiting"), 200)
        self.assertEqual(self.record()["body"]["status"], "idle")
        self.assertEqual(self.requests, [])
        status.retry_pending()
        self.assertEqual(self.requests[-1]["event_timestamp_ns"], 300)

    def test_automatic_review_is_work_but_user_questions_still_need_an_answer(self):
        for reviewer in ("auto_review", "guardian_subagent"):
            with self.subTest(reviewer=reviewer):
                self.assertEqual(status.runtime_status(
                    {"type": "active", "activeFlags": ["waitingOnApproval"]}, reviewer), ("busy", None))
                self.assertEqual(status.runtime_status(
                    {"type": "active", "activeFlags": ["waitingOnApproval", "waitingOnUserInput"]}, reviewer),
                    ("waiting", "Codex needs your answer"))

    def test_runtime_uses_effective_reviewer_and_reconciles_false_waiting(self):
        client = object.__new__(status.RuntimeSocket)
        raw = {"type": "active", "activeFlags": ["waitingOnApproval"]}
        reviewer = "auto_review"
        calls = []

        def call(method, params):
            calls.append((method, params))
            if method == "thread/loaded/list":
                return {"data": ["thread-1"]}
            if method == "thread/read":
                return {"thread": {"status": raw, "cwd": "/project"}}
            if method == "config/read":
                if reviewer == "unavailable":
                    raise status.RuntimeRPCError("config/read failed")
                return {"config": {"approvals_reviewer": reviewer}}
            self.fail(method)

        client.call = call
        previous = {}
        status.publish(self.body("waiting"), source="runtime")
        status.poll_runtime(client, previous)
        self.assertEqual(self.requests[-1]["status"], "busy")
        self.assertIsNone(self.requests[-1].get("message"))
        self.assertIn(("config/read", {"cwd": "/project"}), calls)
        # Hooks also use this snapshot, so they cannot resurrect the false prompt.
        status.publish(dict(self.body("waiting"), _hook_event="PermissionRequest"))
        self.assertEqual(self.record()["body"]["status"], "busy")
        for reviewer in ("user", None, "unavailable"):
            with self.subTest(reviewer=reviewer):
                self.assertEqual(client.states()["thread-1"], ("waiting", "Codex needs approval"))
        raw["activeFlags"] = ["waitingOnUserInput"]
        calls.clear()
        self.assertEqual(client.states()["thread-1"], ("waiting", "Codex needs your answer"))
        raw.update(type="idle", activeFlags=[])
        calls.clear()
        self.assertEqual(client.states()["thread-1"], ("idle", None))
        self.assertNotIn("config/read", [method for method, _ in calls])

    def test_approval_hook_uses_review_routing_when_activity_snapshot_is_stale(self):
        for reviewer, expected in (("auto_review", "busy"), ("guardian_subagent", "busy"),
                                   ("user", "waiting"), (None, "waiting")):
            with self.subTest(reviewer=reviewer):
                status.atomic_json(status.root() / "runtime.json", {
                    "observed_ns": time.time_ns() - 10_000_000_000,
                    "threads": {"thread-1": ["busy", None]},
                    "approvals_reviewers": {"thread-1": reviewer},
                })
                status.publish(dict(self.body("waiting"), _hook_event="PermissionRequest",
                                    message="Codex needs your permission to use Bash"))
                self.assertEqual(self.record()["body"]["status"], expected)
                if expected == "busy":
                    self.assertNotIn("message", self.record()["body"])
                # The same policy must never suppress an actual user question.
                status.publish(dict(self.body("waiting"), _hook_event="Notification",
                                    message="Codex needs your answer"))
                self.assertEqual(self.record()["body"]["status"], "waiting")

    def test_codex_turn_reviewer_overrides_directory_defaults_for_approval(self):
        sid = "thread-1"
        path = self.codex_rollout(sid)
        client = object.__new__(status.RuntimeSocket)

        def call(method, params):
            if method == "thread/loaded/list":
                return {"data": [sid]}
            if method == "thread/read":
                return {"thread": {"cwd": "/project", "status": {
                    "type": "active", "activeFlags": ["waitingOnApproval"]}}}
            if method == "config/read":
                return {"config": {"approvals_reviewer": directory_reviewer}}
            self.fail(method)

        client.call = call
        previous = {}
        for reviewer, directory_reviewer, expected in (
            ("user", "auto_review", "waiting"),
            ("auto_review", "user", "busy"),
        ):
            with self.subTest(reviewer=reviewer):
                path.write_text(json.dumps({"type": "turn_context", "payload": {
                    "approvals_reviewer": reviewer}}) + "\n")
                status.atomic_json(status.root() / "runtime.json", {
                    "observed_ns": time.time_ns() - 10_000_000_000,
                    "approvals_reviewers": {sid: directory_reviewer},
                })
                status.publish(dict(self.body("waiting"), _hook_event="PermissionRequest"))
                self.assertEqual(self.record()["body"]["status"], expected)
                status.poll_runtime(client, previous)
                self.assertEqual(self.requests[-1]["status"], expected)
                self.assertEqual(client.approvals_reviewers[sid], reviewer)

    def test_unchanged_runtime_corrects_conflicting_hook_on_the_next_poll(self):
        class Client:
            def states(self):
                return {"thread-1": ("busy", None)}

        client, previous = Client(), {}
        status.poll_runtime(client, previous)
        # Reproduce a hook landing while the monitor's activity snapshot is stale.
        snapshot = status.read_json(status.root() / "runtime.json")
        snapshot["observed_ns"] -= 10_000_000_000
        status.atomic_json(status.root() / "runtime.json", snapshot)
        status.publish(dict(self.body("waiting"), _hook_event="PermissionRequest"))
        self.assertEqual(self.record()["body"]["status"], "waiting")
        status.poll_runtime(client, previous)
        self.assertEqual(self.requests[-1]["status"], "busy")
        count = len(self.requests)
        status.poll_runtime(client, previous)
        self.assertEqual(len(self.requests), count, "matching reports still coalesce")

    def test_legacy_approval_notify_uses_the_same_automatic_review_policy(self):
        status.atomic_json(status.root() / "runtime.json", {
            "observed_ns": time.time_ns() - 10_000_000_000,
            "threads": {"thread-1": ["busy", None]},
            "approvals_reviewers": {"thread-1": "auto_review"},
        })
        notify = str(Path(__file__).with_name("ai-todo-codex-notify"))
        environment = dict(os.environ, AI_TODO_HOOK_SYNC="1", TMUX="", AI_TODO_TMUX_SESSION="")
        subprocess.run([notify, json.dumps({"thread-id": "thread-1", "type": "approval-requested"})],
                       env=environment, check=True, timeout=10, capture_output=True)
        self.assertEqual(self.requests[-1]["status"], "busy")
        self.assertNotIn("_hook_event", self.requests[-1])

    def test_standalone_codex_approval_hook_reads_its_own_turn_policy(self):
        sid = "standalone-thread"
        path = self.codex_rollout(sid)
        hook = str(Path(__file__).with_name("ai-todo-hook"))
        environment = dict(os.environ, CODEX_HOME=str(self.home / ".codex"),
                           AI_TODO_HOOK_SYNC="1", AI_TODO_TMUX_SESSION="other", TMUX="")
        payload = {"session_id": sid, "hook_event_name": "PermissionRequest", "tool_name": "Bash"}
        for reviewer, expected in (("auto_review", "busy"), ("user", "waiting"), (None, "waiting")):
            with self.subTest(reviewer=reviewer):
                path.write_text(json.dumps({"type": "turn_context", "payload": {
                    "approvals_reviewer": reviewer, "model": "gpt-test"}}) + "\n")
                subprocess.run([hook, "--codex", "waiting"], input=json.dumps(payload), env=environment,
                               text=True, capture_output=True, check=True, timeout=10)
                self.assertEqual(self.requests[-1]["status"], expected)
                self.assertNotIn("_hook_event", self.requests[-1])

    def test_claude_permission_alert_distinguishes_denial_from_a_live_prompt(self):
        hook = str(Path(__file__).with_name("ai-todo-hook"))
        environment = dict(os.environ, AI_TODO_HOOK_SYNC="1", AI_TODO_TMUX_SESSION="other", TMUX="")
        payload = {"session_id": "11111111-2222-4333-8444-555555555555"}

        def run(mode, **event):
            subprocess.run([hook, mode], input=json.dumps(dict(payload, **event)), env=environment,
                           text=True, capture_output=True, check=True, timeout=10)

        run("busy", hook_event_name="PermissionDenied", tool_name="Bash")
        self.assertEqual(self.requests, [])
        run("idle", hook_event_name="Stop")
        self.assertEqual(self.requests[-1]["status"], "idle")
        run("waiting", hook_event_name="Notification", notification_type="permission_prompt",
            message="Claude is waiting for your input")
        self.assertEqual(self.requests[-1]["status"], "waiting")
        self.assertEqual(self.requests[-1]["message"], "Claude needs approval")
        self.assertIsNone(self.requests[-1].get("prompt_id"))
        run("tool", hook_event_name="PostToolUse", tool_name="Bash")
        self.assertEqual(self.requests[-1]["status"], "busy")

    def test_claude_permission_reminder_keeps_the_existing_pane_binding(self):
        sid = "11111111-2222-4333-8444-555555555555"
        pane = {"pane": "%1"}
        approval = {"session_id": sid, "tool": "claude", "status": "waiting",
                    "message": "Claude needs approval: Bash", "prompt_id": "approval-1",
                    "_hook_event": "PermissionRequest"}
        reminder = {"session_id": sid, "tool": "claude", "status": "waiting",
                    "message": "Claude needs approval", "_hook_event": "Notification",
                    "_claude": {"waiting": True, "permission_notification": True}}
        with patch.object(status, "pane_identity", return_value=pane):
            status.publish(approval, 10)
            status.publish(reminder, 20)
        record = self.record("claude." + sid)
        self.assertEqual(record["prompt_pane"], pane)
        self.assertEqual(self.requests[-1]["prompt_id"], "approval-1")
        self.assertEqual(self.requests[-1]["message"], "Claude needs approval: Bash")

    def test_standalone_reviewer_finds_context_before_large_output_and_uses_latest_turn(self):
        sid = "long-turn"
        path = self.codex_rollout(sid)
        context = {"type": "turn_context", "payload": {"approvals_reviewer": "auto_review"}}
        output = {"type": "response_item", "payload": {"output": "x" * 300000}}
        path.write_text(json.dumps(context) + "\n" + json.dumps(output) + "\n")
        self.assertEqual(status.codex_approvals_reviewer(sid), "auto_review")
        # Latest settings win, including a newer context with no known policy.
        for reviewer in ("user", None):
            context["payload"]["approvals_reviewer"] = reviewer
            with path.open("a") as handle:
                handle.write(json.dumps(context) + "\n{partial")
            self.assertEqual(status.codex_approvals_reviewer(sid), reviewer)
            with path.open("a") as handle:
                handle.write("\n")
        self.assertIsNone(status.codex_approvals_reviewer("missing-thread"))

    def test_failed_final_event_survives_until_an_independent_retry(self):
        self.http_status = 503
        self.assertFalse(status.publish(self.body("idle"), 100))
        self.assertTrue(self.record()["pending"])
        self.assertEqual(self.record()["last_error"], "HTTP 503")
        self.assertNotIn("not-a-real-token", json.dumps(self.record()))
        self.http_status = 204
        self.assertEqual(status.retry_pending(), {"delivered": 1, "pending": 0})
        self.assertFalse(self.record()["pending"])
        self.assertEqual((self.home / ".ai-remote/hook-state/codex-thread-1.sent").read_text().strip(), "idle")

    def test_newer_offline_event_coalesces_an_older_queued_prompt(self):
        self.http_status = 500
        status.publish(self.body("waiting"), 100)
        status.publish(self.body("busy"), 200)
        status.publish(self.body("idle"), 300)
        self.http_status = 204
        status.retry_pending()
        self.assertEqual(self.requests[-1]["status"], "idle")
        self.assertEqual(self.requests[-1]["event_timestamp_ns"], 300)

    def test_a_new_process_retries_an_event_left_by_an_exited_hook(self):
        self.http_status = 503
        helper = str(Path(__file__).with_name("ai-todo-status"))
        failed = subprocess.run([sys.executable, helper, "publish", "--time", "100"],
                                input=json.dumps(self.body("idle")), capture_output=True, text=True)
        self.assertEqual(failed.returncode, 1)
        self.http_status = 204
        retried = subprocess.run([sys.executable, helper, "retry"], capture_output=True, text=True, check=True)
        self.assertEqual(json.loads(retried.stdout), {"delivered": 1, "pending": 0})
        self.assertEqual(self.requests[-1]["status"], "idle")

    def test_runtime_clears_waiting_immediately_after_approval(self):
        observed = time.time_ns()
        status.atomic_json(status.root() / "runtime.json", {"observed_ns": observed, "threads": {"thread-1": ["busy", None]}})
        status.publish(self.body("waiting"), observed + 10)
        self.assertEqual(self.requests[-1]["status"], "busy")
        self.assertNotIn("message", self.requests[-1])

    def test_parallel_tool_completion_cannot_clear_another_pending_prompt(self):
        observed = time.time_ns()
        status.atomic_json(status.root() / "runtime.json", {"observed_ns": observed, "threads": {"thread-1": ["waiting", "Codex needs your answer"]}})
        status.publish(self.body("busy"), observed + 10)
        self.assertEqual(self.requests[-1]["status"], "waiting")
        self.assertEqual(self.requests[-1]["message"], "Codex needs your answer")

    def test_stale_runtime_snapshot_does_not_override_live_hooks(self):
        observed = time.time_ns() - 10_000_000_000
        status.atomic_json(status.root() / "runtime.json", {"observed_ns": observed, "threads": {"thread-1": ["waiting", "old"]}})
        status.publish(self.body("idle"))
        self.assertEqual(self.requests[-1]["status"], "idle")

    def test_concurrent_events_finish_with_the_latest_observation(self):
        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
            list(pool.map(lambda n: status.publish(self.body("busy" if n < 30 else "idle"), n, try_send=False), range(1, 31)))
        self.assertEqual(self.record()["body"]["event_timestamp_ns"], 30)
        self.assertEqual(self.record()["body"]["status"], "idle")

    def test_two_threads_have_independent_queues(self):
        status.publish(self.body("waiting", "a"), 100, try_send=False)
        status.publish(self.body("idle", "b"), 200, try_send=False)
        self.assertEqual(self.record("a")["body"]["status"], "waiting")
        self.assertEqual(self.record("b")["body"]["status"], "idle")

    def test_runtime_poll_reconciles_but_does_not_guess_an_unloaded_thread(self):
        class Client:
            def states(self):
                return {"a": ("busy", None), "b": ("waiting", "Codex needs approval")}

        previous = {}
        self.assertEqual(status.poll_runtime(Client(), previous), 2)
        self.assertEqual(status.read_json(status.root() / "runtime.json")["threads"]["b"][0], "waiting")
        self.assertEqual(len(self.requests), 2)
        status.poll_runtime(Client(), previous)
        self.assertEqual(len(self.requests), 2, "unchanged polling must not flood the hub")

    def test_recent_attendance_survives_runtime_heartbeats(self):
        body = dict(self.body("busy"), attended=True)
        status.publish(body, source="hook")
        status.publish(self.body("waiting"), source="runtime")
        self.assertTrue(self.requests[-1]["attended"])

    def test_turn_start_idle_gap_does_not_emit_a_false_completion(self):
        class Client:
            value = ("idle", None)
            def states(self):
                return {"a": self.value}

        client = Client()
        previous = {}
        status.poll_runtime(client, previous)
        self.assertEqual(self.requests, [])
        client.value = ("busy", None)
        status.poll_runtime(client, previous)
        self.assertEqual(self.requests[-1]["status"], "busy")
        client.value = ("idle", None)
        status.poll_runtime(client, previous)
        self.assertEqual(self.requests[-1]["status"], "busy")
        with patch.object(status.time, "time_ns", return_value=time.time_ns() + 2_000_000_000):
            status.poll_runtime(client, previous)
        self.assertEqual(self.requests[-1]["status"], "idle")

    def test_bad_session_id_does_not_write_outside_queue(self):
        with self.assertRaises(ValueError):
            status.publish(self.body("idle", "../../secrets"))

    def test_corrupt_outbox_records_do_not_stop_retries_for_other_threads(self):
        status.root().mkdir()
        (status.root() / "broken.json").write_text('{"pending":true}')
        (status.root() / "array.json").write_text('[]')
        status.publish(self.body("idle", "healthy"), 100, try_send=False)
        status.retry_pending()
        self.assertFalse(self.record("healthy")["pending"])
        self.assertEqual(self.record("broken")["last_error"], "InvalidOutboxRecord")

    def test_documented_prefixed_thread_ids_are_supported(self):
        status.publish(self.body("idle", "thr_123"), 100)
        self.assertEqual(self.requests[-1]["session_id"], "thr_123")

    def test_nvm_fallback_skips_a_broken_codex_shim(self):
        broken = self.home / "broken-codex"
        broken.write_text("#!/bin/sh\nexit 1\n")
        broken.chmod(0o755)
        good = self.home / ".nvm/versions/node/v99/bin/codex"
        good.parent.mkdir(parents=True)
        good.write_text("#!/bin/sh\necho codex-cli-test\n")
        good.chmod(0o755)
        with patch.dict(os.environ, {"AI_TODO_CODEX_BIN": str(broken)}), patch.object(status.shutil, "which", return_value=None):
            self.assertEqual(status.find_codex(), str(good))

    def test_remote_terminal_keeps_mcp_and_permissions_on_the_backend(self):
        backend, terminal = status.terminal_arguments(
            ["/codex", "-c", 'mcp_servers.probe.enabled=true', "--cd", "/project",
             "resume", "thread-1", "--approve-for-me"], "unix:///runtime.sock")
        self.assertIn('mcp_servers.probe.enabled=true', backend)
        self.assertIn('approvals_reviewer="auto_review"', backend)
        self.assertIn('sandbox_mode="workspace-write"', backend)
        self.assertNotIn("--approve-for-me", terminal)
        self.assertNotIn('mcp_servers.probe.enabled=true', terminal)
        self.assertEqual(terminal[-4:], ["--cd", "/project", "resume", "thread-1"])

    def test_remote_terminal_cannot_start_other_threads_from_the_command_center(self):
        backend, terminal = status.terminal_arguments(["/codex", "resume", "thread-1"], "unix:///runtime.sock")
        for action in ("new_task", "new_worktree", "fork", "resume", "archive", "delete"):
            self.assertIn("tui.keymap.agents.%s=[]" % action, terminal)
            self.assertNotIn("tui.keymap.agents.%s=[]" % action, backend)
        self.assertEqual(terminal[-2:], ["resume", "thread-1"])

    def test_remote_terminal_applies_reasoning_effort_itself(self):
        # A remote TUI honours the effort (checked with Codex 0.173). On the backend it
        # changed the backend's settings, so a resume with another effort could not open
        # while any thread there was busy or waiting for an approval.
        backend, terminal = status.terminal_arguments(
            ["/codex", "--cd", "/project", "resume", "thread-1", "-m", "gpt-x",
             "-c", 'model_reasoning_effort="high"'], "unix:///runtime.sock")
        self.assertNotIn('model_reasoning_effort="high"', backend)
        self.assertEqual(terminal[-2:], ["-c", 'model_reasoning_effort="high"'])
        plain, _ = status.terminal_arguments(["/codex", "resume", "thread-1"], "unix:///runtime.sock")
        self.assertEqual(backend, plain)
        backend, terminal = status.terminal_arguments(
            ["/codex", "resume", "thread-1", "--config", 'model_reasoning_effort="low"'], "unix:///runtime.sock")
        self.assertEqual(backend, plain)
        self.assertEqual(terminal[-2:], ["--config", 'model_reasoning_effort="low"'])

    def test_monitor_combines_shared_and_per_terminal_runtimes(self):
        path = status.root() / "r/test.json"
        status.atomic_json(path, {"pid": 123})
        class Client:
            def __init__(self, endpoint):
                self.endpoint = endpoint
            def states(self):
                sid = "own" if self.endpoint == path.with_suffix(".sock") else "shared"
                self.approvals_reviewers = {sid: "auto_review" if sid == "own" else "user"}
                return {sid: ("busy", None)}
            def close(self):
                pass
        with patch.object(status, "RuntimeSocket", Client):
            pool = status.RuntimePool()
            self.assertEqual(set(pool.states()), {"own", "shared"})
            self.assertEqual(pool.approvals_reviewers, {"own": "auto_review", "shared": "user"})
            pool.close()

    def test_monitor_closes_connections_when_backend_registry_is_removed(self):
        path = status.root() / "r/test.json"
        status.atomic_json(path, {"pid": 123})
        class Client:
            def __init__(self, endpoint):
                self.closed = False
            def states(self):
                return {}
            def close(self):
                self.closed = True
        with patch.object(status, "RuntimeSocket", Client):
            pool = status.RuntimePool()
            pool.states()
            removed = pool.clients[path.with_suffix(".sock")]
            path.unlink()
            pool.states()
            self.assertTrue(removed.closed)
            self.assertNotIn(path.with_suffix(".sock"), pool.clients)
            pool.close()

    def test_terminal_approval_wins_over_auto_review_and_an_idle_runtime_copy(self):
        name = "ai/codex/thread-1"
        terminal = status.terminal_socket(name)
        status.atomic_json(terminal.with_suffix(".json"), {"pid": 123})
        screen = [
            "  Would you like to run the following command?",
            "",
            "› 1. Yes, proceed (y)",
            "  2. No, and tell Codex what to do differently (esc)",
            "",
            "  Press enter to confirm or esc to",
            "  cancel",
            "",
        ]

        class Client:
            def __init__(self, path):
                self.path = path
                self.approvals_reviewers = {"thread-1": "auto_review"}
                self.automatic_approvals = {"thread-1"} if path == terminal else set()

            def states(self):
                return {"thread-1": ("busy" if self.path == terminal else "idle", None)}

            def close(self):
                pass

        with patch.object(status, "RuntimeSocket", Client), patch.object(status, "tmux_sessions", return_value={name}), \
                patch("ai_todo_resume.capture", side_effect=lambda _: screen):
            pool = status.RuntimePool()
            previous = {}
            status.poll_runtime(pool, previous)
            self.assertEqual(self.requests[-1]["status"], "waiting")
            self.assertEqual(self.requests[-1]["message"], "Codex needs approval")
            screen[:] = ["• Reviewing the command", "", "› Ask Codex to do anything"]
            status.poll_runtime(pool, previous)
            self.assertEqual(self.requests[-1]["status"], "busy")
            pool.close()

    def test_pruning_records_keeps_the_shared_lock_inode(self):
        now = time.time_ns()
        status.publish(self.body("idle"), now - status.PRUNE_SETTLED_NS - 10**9, try_send=False)
        path = status.root() / "thread-1.json"
        lock = path.with_suffix(".lock")
        inode = lock.stat().st_ino
        record = status.read_json(path)
        record["pending"] = False
        status.atomic_json(path, record)
        status.retry_pending()
        self.assertFalse(path.exists())
        self.assertTrue(lock.exists(), "waiting publishers must keep locking the same inode")
        self.assertEqual(lock.stat().st_ino, inode)
        status.publish(self.body("busy"), now, try_send=False)
        self.assertEqual(lock.stat().st_ino, inode)
        self.assertEqual(self.record()["body"]["status"], "busy")

    def test_one_unloaded_thread_does_not_hide_other_runtime_threads(self):
        client = object.__new__(status.RuntimeSocket)
        def call(method, params):
            if method == "thread/loaded/list":
                return {"data": ["gone", "working"]}
            if method == "config/read":
                return {"config": {"approvals_reviewer": "auto_review"}}
            if params["threadId"] == "gone":
                raise status.RuntimeRPCError("thread/read failed")
            return {"thread": {"status": {"type": "active", "activeFlags": []}}}
        client.call = call
        self.assertEqual(client.states(), {"working": ("busy", None)})

    def backend(self, name, argv_endpoint=True):
        """A process started like terminal()'s backends: own session, endpoint in its argv."""
        path = status.terminal_socket(name)
        path.parent.mkdir(parents=True, exist_ok=True)
        argv = [sys.executable, "-c", "import time; time.sleep(300)"] + (["--listen", "unix://" + str(path)] if argv_endpoint else [])
        process = subprocess.Popen(argv, start_new_session=True)
        self.addCleanup(lambda: (process.poll() is None and process.kill(), process.wait()))
        status.atomic_json(path.with_suffix(".json"), {"pid": process.pid, "digest": "d"})
        path.with_suffix(".log").write_text("log")
        return process, path

    def reap(self, sessions, states=None):
        class Client:
            def __init__(self, endpoint):
                self.endpoint = endpoint
            def states(self):
                return (states or {}).get(self.endpoint, {})
            def close(self):
                pass
        with patch.object(status, "tmux_sessions", lambda: sessions), patch.object(status, "RuntimeSocket", Client):
            return status.reap_backends()

    def test_reaper_stops_idle_backends_whose_tmux_session_has_gone(self):
        gone, gone_path = self.backend("ai/codex/todo-gone")
        kept, _ = self.backend("ai/codex/todo-open")
        busy, busy_path = self.backend("ai/codex/todo-busy")
        stranger, _ = self.backend("ai/codex/todo-stranger", argv_endpoint=False)
        stopped = self.reap({"ai/codex/todo-open", "other"}, {busy_path: {"t": ("busy", None)}, gone_path: {"u": ("idle", None)}})
        self.assertEqual(stopped, [gone.pid])
        self.assertIsNotNone(gone.wait(timeout=5))
        self.assertFalse(gone_path.with_suffix(".json").exists() or gone_path.with_suffix(".log").exists())
        # Its session is open, a turn is running, or the pid is not the one on that socket.
        self.assertTrue(all(p.poll() is None for p in (kept, busy, stranger)))
        self.assertTrue(busy_path.with_suffix(".json").exists())

    def test_reaper_does_nothing_without_an_answer_from_tmux_or_while_terminal_holds_the_lock(self):
        process, path = self.backend("ai/codex/todo-gone")
        self.assertEqual(self.reap(None), [])
        with open(path.with_suffix(".lock"), "a") as lock:
            status.fcntl.flock(lock, status.fcntl.LOCK_EX)
            self.assertEqual(self.reap(set()), [])
        self.assertIsNone(process.poll())
        self.assertEqual(self.reap(set()), [process.pid])

    def test_reaper_clears_the_record_of_a_backend_that_already_exited(self):
        process, path = self.backend("ai/codex/todo-dead")
        process.kill()
        process.wait()
        self.assertEqual(self.reap(set()), [])
        self.assertFalse(path.with_suffix(".json").exists())

    def test_reaper_survives_tmux_failure_between_records_and_retries_next_pass(self):
        for name in ("first", "second"):
            status.atomic_json(status.root() / "r" / (name + ".json"), {})
        with patch.object(status, "tmux_sessions", side_effect=[set(), None]), \
                patch.object(status, "reap_backend") as reap:
            self.assertEqual(status.reap_backends(), [])
            reap.assert_not_called()
        with patch.object(status, "tmux_sessions", return_value=set()), \
                patch.object(status, "reap_backend", return_value=None) as reap:
            self.assertEqual(status.reap_backends(), [])
            self.assertEqual(reap.call_count, 2)

    def test_backend_is_replaced_after_an_update_only_when_idle_and_ours(self):
        decide = status.backend_decision
        self.assertEqual(decide(False, False, True, False), "keep", "nothing changed")
        # A newer Codex: replace an idle, verified backend; otherwise open on the old one.
        self.assertEqual(decide(False, True, False, True), "replace")
        self.assertEqual(decide(False, True, True, False), "keep", "a turn is running")
        self.assertEqual(decide(False, True, False, False), "keep", "not provably ours")
        # Changed settings still need a new backend, as before.
        self.assertEqual(decide(True, False, False, True), "replace")
        self.assertEqual(decide(True, True, False, True), "replace")
        # A busy backend is never stopped: the conversation opens on it rather than not at
        # all (one thread left waiting for an approval used to block the others for good).
        self.assertEqual(decide(True, True, True, False), "keep")
        self.assertEqual(decide(True, False, True, True), "keep")
        with self.assertRaisesRegex(ValueError, "could not verify"):
            decide(True, False, False, False)

    def test_shown_thread_is_matched_from_the_wrapped_footer(self):
        names = {"t-model": "Model and effort selection", "t-mac": "Fix MacBook Pro todo removal",
                 "t-new": None}
        class Client:
            def __init__(self, path, timeout=2, experimental=False):
                pass
            def call(self, method, params):
                if method == "thread/loaded/list":
                    return {"data": list(names)}
                return {"thread": {"name": names[params["threadId"]]}}
            def close(self):
                pass
        footer = ["› Ask Codex to do anything",
                  "GPT-6.2-Sol low · /Users/me/.ai-remote/worktrees/89fdb36c-131c-",
                  "4bbb-ac83/28bda458 · Model and effort",
                  "selection",
                  "← for agents · ? for shortcuts      ⚠ 2 warnings · f2 to view"]
        with patch.object(status, "RuntimeSocket", Client):
            self.assertEqual(status.shown_thread("s", footer), "t-model")
            names["t-model"] = "Fix MacBook Pro todo removal"  # two threads, one name
            self.assertIsNone(status.shown_thread("s", footer[:2] + ["4bbb · Fix MacBook Pro todo removal", footer[-1]]))
            names["t-model"] = "Model and effort selection"
            # An approval prompt hides the footer.
            self.assertIsNone(status.shown_thread("s", ["› 1. Yes, proceed (y)", "Press enter to confirm or esc to cancel"]))
            # A new thread with no name yet.
            self.assertIsNone(status.shown_thread("s", ["GPT-6.2-Sol low · /w", "← for agents · ? for shortcuts"]))

    def test_clear_moves_the_windows_todo_to_the_new_session_and_keeps_auto_review(self):
        conf = Path(os.environ["AI_TODO_HUB_CONF"])
        conf.write_text(conf.read_text() + "TODO_COMPUTER_ID='mac-1'\n")
        name = "ai/codex/todo-c8db9f90"
        loaded, settings = ["old-thread", "new-thread"], []
        class Client:
            def __init__(self, path, timeout=2, experimental=False):
                self.experimental = experimental
            def call(self, method, params):
                if method == "thread/loaded/list":
                    return {"data": list(loaded)}
                settings.append((method, params, self.experimental))
                return {}
            def close(self):
                pass
        mine = {"id": "conv-1", "tool": "codex", "tmux_name": name, "status": "waiting",
                "session_id": "old-thread", "computer": {"id": "mac-1"}}
        self.conversations = [mine, dict(mine, id="conv-2", computer={"id": "other-mac"}),
                              dict(mine, id="conv-3", tmux_name="ai/codex/todo-other")]
        with patch.object(status, "RuntimeSocket", Client):
            self.assertEqual(status.follow_clear("codex", name, "new-thread"), "moved")
            self.assertEqual(self.links, [("/api/conversations/conv-1/session",
                                           {"session_id": "new-thread", "expected_session_id": "old-thread"})])
            self.assertEqual(settings, [("thread/settings/update",
                                         {"threadId": "new-thread", "approvalsReviewer": "auto_review"}, True)])
            # A session this window's backend doesn't run (a stray hook) changes nothing.
            self.links.clear()
            self.assertEqual(status.follow_clear("codex", name, "elsewhere"), "skipped")
            # Already linked: no PUT. A link that moved meanwhile (409) stays.
            mine["session_id"] = "new-thread"
            self.assertEqual(status.follow_clear("codex", name, "new-thread"), "linked")
            mine["session_id"] = "old-thread"
            for self.put_status in (404, 409):
                self.assertEqual(status.follow_clear("codex", name, "new-thread"), "skipped")
            # A read-only worker's backend keeps its own reviewer.
            self.put_status, settings[:] = 200, []
            status.terminal_socket(name).parent.mkdir(parents=True, exist_ok=True)
            status.terminal_socket(name).with_suffix(".json").write_text('{"read_only_worker": true}')
            self.assertEqual(status.follow_clear("codex", name, "new-thread"), "moved")
            self.assertEqual(settings, [])
        # Claude: no backend to ask; the hub's window name and computer decide.
        self.links.clear()
        self.conversations = [dict(mine, tool="claude", tmux_name="ai/claude/todo-1", session_id="a")]
        self.assertEqual(status.follow_clear("claude", "ai/claude/todo-1", "b"), "moved")
        self.assertEqual(self.links[0][1], {"session_id": "b", "expected_session_id": "a"})
        with self.assertRaises(ValueError):
            status.follow_clear("codex", "ai/claude/todo-1", "b")

    def test_threads_without_turns_in_a_conversation_backend_get_auto_review_once(self):
        calls = []
        own = status.root() / "r" / "own.json"
        worker = status.root() / "r" / "worker.json"
        status.atomic_json(own, {"pid": 1})
        status.atomic_json(worker, {"pid": 2, "read_only_worker": True})
        class Client:
            def __init__(self, path, timeout=2, experimental=False):
                self.path, self.experimental = path, experimental
            def call(self, method, params):
                calls.append((self.path.stem, self.experimental, method, params))
                return {}
            def close(self):
                pass
        reviewers = {"new-thread": None, "used-thread": "user"}
        pool = status.RuntimePool()
        with patch.object(status, "RuntimeSocket", Client), \
                patch.object(status, "codex_approvals_reviewer", side_effect=reviewers.get):
            pool.keep_auto_review(own.with_suffix(".sock"), ["new-thread", "used-thread"])
            pool.keep_auto_review(own.with_suffix(".sock"), ["new-thread", "used-thread"])
            pool.keep_auto_review(worker.with_suffix(".sock"), ["new-thread"])
        self.assertEqual(calls, [("own", True, "thread/settings/update",
                                  {"threadId": "new-thread", "approvalsReviewer": "auto_review"})])

    def test_terminal_opens_on_a_busy_backend_but_never_crosses_worker_modes(self):
        name, cwd = "ai/codex/todo-busy", str(self.home)
        class Busy:
            def __init__(self, path):
                pass
            def states(self):
                return {"other-thread": ("waiting", "Codex needs approval")}
            def call(self, method, params):
                return {"config": {"projects": {cwd: {"trust_level": "trusted"}}}}
            def close(self):
                pass
        record = status.terminal_socket(name).with_suffix(".json")
        args = ["/bin/echo", "resume", "thread-1", "-c", 'mcp_servers.new.enabled=true']
        backend, _ = status.terminal_arguments(args, "unix://" + str(status.terminal_socket(name)))
        same = hashlib.sha256(json.dumps([backend, cwd, 0]).encode()).hexdigest()
        # (record digest, backend is a worker, open as a worker, opens, notice shown)
        cases = (("old", False, False, True, True),    # settings changed: kept, with a notice
                 (same, False, False, True, False),    # only a newer Codex: kept quietly
                 ("old", True, False, False, False),   # a worker's backend for a normal open
                 (same, True, False, False, False),
                 ("old", False, True, False, False))   # a normal backend for a worker
        for digest, worker_backend, worker_open, opens, notice in cases:
            status.atomic_json(record, {"pid": 1, "digest": digest, "binary": "/old/codex",
                                        "read_only_worker": worker_backend})
            env = {"AI_TODO_READ_ONLY_WORKER": "1"} if worker_open else {}
            with patch.object(status, "RuntimeSocket", Busy), patch.object(status.os, "execv") as execv, \
                    patch.object(status.os, "chdir"), patch.dict(os.environ, env), \
                    patch.object(status, "show_in_client") as shown, \
                    patch.object(status, "stop_process_group") as stop:
                if opens:
                    status.terminal(name, cwd, args)
                    self.assertEqual(execv.call_args[0][1][-2:], ["resume", "thread-1"])
                else:
                    with self.assertRaises(OSError):
                        status.terminal(name, cwd, args)
                    execv.assert_not_called()
                stop.assert_not_called()
                self.assertEqual(shown.called, notice, (digest, worker_backend, worker_open))

    def test_terminal_saves_the_folder_as_trusted_once(self):
        class Client:
            def __init__(self, projects):
                self.projects, self.calls = projects, []
            def call(self, method, params):
                self.calls.append((method, params))
                return {"config": {"projects": self.projects}} if method == "config/read" else {}
        fresh = Client({"/other": {"trust_level": "trusted"}})
        status.trust_folder(fresh, "/work/a.b")
        self.assertEqual(fresh.calls[-1], ("config/value/write", {"keyPath": "projects", "mergeStrategy": "upsert",
                                                                 "value": {"/work/a.b": {"trust_level": "trusted"}}}))
        trusted = Client({"/work/a.b": {"trust_level": "trusted"}})
        status.trust_folder(trusted, "/work/a.b")
        self.assertEqual([method for method, _ in trusted.calls], ["config/read"])

    def test_unknown_conversation_is_retried_for_a_day_then_given_up(self):
        self.http_status = 404
        day = status.GIVE_UP_404_NS
        now = time.time_ns()
        for sid, observed in (("thread-old", now - day - 10**9), ("thread-new", now - day + 60 * 10**9)):
            self.assertFalse(status.publish(self.body("idle", sid), observed))
        self.requests.clear()
        status.retry_pending()
        self.assertEqual([r["session_id"] for r in self.requests], ["thread-new"])
        self.assertFalse(self.record("thread-old")["pending"])
        self.assertTrue(self.record("thread-new")["pending"])
        self.assertEqual(status.retry_pending()["pending"], 1)

    def test_pending_user_prompts_are_delivered_before_newer_idle_reports(self):
        status.publish(self.body("waiting", "prompt"), 100, try_send=False)
        status.publish(self.body("idle", "idle"), 200, try_send=False)
        status.retry_pending()
        self.assertEqual([body["session_id"] for body in self.requests], ["prompt", "idle"])

    def test_settled_records_are_removed_after_a_week(self):
        week = status.PRUNE_SETTLED_NS
        now = time.time_ns()
        old, recent = status.root() / "thread-old.json", status.root() / "thread-recent.json"
        for path, age in ((old, week + 10**9), (recent, week - 60 * 10**9)):
            status.publish(self.body("idle", path.stem), now - age)
            record = status.read_json(path)
            record.update(delivered_ns=now - age, attempted_ns=now - age)
            status.atomic_json(path, record)
        self.assertFalse(self.record("thread-old")["pending"])
        status.retry_pending()
        self.assertFalse(old.exists())
        self.assertTrue(old.with_suffix(".lock").exists())
        self.assertTrue(recent.exists())

    def test_claude_and_codex_with_the_same_id_have_separate_outboxes(self):
        status.publish(self.body("busy"), 100, try_send=False)
        status.publish(dict(self.body("idle"), tool="claude"), 200, try_send=False)
        self.assertEqual(self.record()["body"]["tool"], "codex")
        claude = status.read_json(status.root() / "claude.thread-1.json")
        self.assertEqual(claude["body"]["tool"], "claude")
        self.assertEqual(status.retry_pending(), {"delivered": 2, "pending": 0})
        self.assertEqual({body["tool"] for body in self.requests}, {"claude", "codex"})

    def test_claude_legacy_hook_is_durable_and_ordered(self):
        self.http_status = 503
        status.publish({"claude_session_id": "thread-1", "status": "idle"}, 300)
        status.publish({"claude_session_id": "thread-1", "status": "waiting"}, 200)
        self.http_status = 204
        status.retry_pending()
        self.assertEqual(self.requests[-1]["status"], "idle")
        self.assertEqual(self.requests[-1]["event_timestamp_ns"], 300)
        self.assertEqual((self.home / ".ai-remote/hook-state/thread-1.sent").read_text().strip(), "idle")

    def test_claude_runtime_wins_over_an_incomplete_hook(self):
        observed = time.time_ns()
        status.atomic_json(status.root() / "claude-runtime.json", {
            "observed_ns": observed, "threads": {"thread-1": ["waiting", "Claude needs your answer"]}})
        status.publish(dict(self.body("busy"), tool="claude"), observed + 10)
        self.assertEqual(self.requests[-1]["status"], "waiting")
        self.assertEqual(self.requests[-1]["message"], "Claude needs your answer")
        self.assertFalse((status.root() / "runtime.json").exists())

    def test_claude_background_work_and_blocked_errors_are_distinct(self):
        self.assertEqual(status.claude_status({"status": "idle", "state": "working"}), ("busy", None))
        self.assertEqual(status.claude_status({"state": "blocked"})[0], "waiting")
        self.assertEqual(status.claude_status({"status": "waiting", "waitingFor": "permission prompt"}), ("waiting", "Claude needs approval"))
        self.assertEqual(status.claude_status({"status": "waiting", "waitingFor": "input needed"}), ("waiting", "Claude needs your answer"))
        self.assertEqual(status.claude_status({"state": "done"}), ("idle", None))
        self.assertEqual(status.claude_status({"state": "stopped"}), ("idle", None))
        self.assertEqual(status.claude_status({"state": "failed"})[0], "waiting")
        self.assertIsNone(status.claude_status({"status": "new-unknown-state"}))

    def test_claude_status_command_uses_full_ids_and_metadata_only(self):
        rows = [{"id": "short", "sessionId": "full-id", "state": "done", "name": "private text"},
                {"id": "not-a-full-id", "state": "working"}, {"sessionId": "../bad", "status": "busy"}]
        with patch.object(status, "find_claude", return_value="/claude"), patch.object(status, "run_group") as command:
            command.return_value = subprocess.CompletedProcess([], 0, json.dumps(rows), "")
            self.assertEqual(status.ClaudeRuntime().states(), {"full-id": ("idle", None)})
            self.assertEqual(command.call_args.args[0], ["/claude", "agents", "--json", "--all"])

    def claude_identity_fixture(self):
        conf = Path(os.environ["AI_TODO_HUB_CONF"])
        conf.write_text(conf.read_text() + "TODO_COMPUTER_ID=computer-1\n")
        row = {"sessionId": "current-id", "pid": 42, "kind": "interactive", "startedAt": 100}
        local = dict(row, tmux="ai/claude/todo-example:@1.%1")
        status.atomic_json(self.home / ".claude/sessions/42.json", local)
        self.conversations = [{"id": "conversation-1", "session_id": "previous-id", "tool": "claude",
                               "status": "idle", "computer": {"id": "computer-1"},
                               "tmux_name": "ai/claude/todo-example"}]
        return row, local

    def test_claude_session_change_relinks_the_exact_terminal_before_reporting(self):
        row, _ = self.claude_identity_fixture()
        with patch.object(status, "find_claude", return_value="/claude"), patch.object(status, "run_group") as command:
            command.return_value = subprocess.CompletedProcess([], 0, json.dumps([dict(row, status="busy")]), "")
            runtime = status.ClaudeRuntime()
            self.assertEqual(runtime.states(), {"current-id": ("busy", None)})
            self.assertEqual(self.links, [("/api/conversations/conversation-1/session", {"session_id": "current-id"})])
            runtime.states()
            self.assertEqual(len(self.links), 1, "reconciliation is throttled")

    def test_claude_live_shell_registry_requires_matching_process_identity(self):
        for change in (None, "pid", "sessionId", "startedAt", "status"):
            with self.subTest(change=change):
                row, local = self.claude_identity_fixture()
                local["status"] = "shell"
                if change:
                    local[change] = {"pid": 99, "sessionId": "another-session", "startedAt": 99,
                                     "status": "idle"}[change]
                status.atomic_json(self.home / ".claude/sessions/42.json", local)
                with patch.dict(os.environ, {"CLAUDE_CONFIG_DIR": str(self.home / ".claude")}), \
                        patch.object(status, "find_claude", return_value="/claude"), \
                        patch.object(status, "run_group") as command:
                    command.return_value = subprocess.CompletedProcess([], 0, json.dumps([dict(row, status="busy")]), "")
                    state = status.ClaudeRuntime().states()["current-id"]
                self.assertEqual(state, ("busy", status.CLAUDE_BACKGROUND_MESSAGE if change is None else None))

    def test_claude_session_relink_requires_same_host_terminal_and_live_instance(self):
        for change in ("host", "terminal", "closed", "already-linked", "background", "stale-registry", "ambiguous"):
            with self.subTest(change=change):
                row, local = self.claude_identity_fixture()
                rows = [row]
                if change == "host": self.conversations[0]["computer"]["id"] = "other-computer"
                if change == "terminal": self.conversations[0]["tmux_name"] += "-other"
                if change == "closed": self.conversations[0]["status"] = "closed"
                if change == "already-linked": self.conversations[0]["session_id"] = "current-id"
                if change == "background": row["kind"] = "background"
                if change == "stale-registry":
                    status.atomic_json(self.home / ".claude/sessions/42.json", dict(local, startedAt=99))
                if change == "ambiguous":
                    rows.append(dict(row, pid=43, sessionId="another-id"))
                    status.atomic_json(self.home / ".claude/sessions/43.json", dict(local, pid=43, sessionId="another-id"))
                status.reconcile_claude_sessions(rows)
                self.assertEqual(self.links, [])

    def test_claude_hub_failure_does_not_interrupt_status_collection(self):
        row, _ = self.claude_identity_fixture()
        with patch.object(status, "find_claude", return_value="/claude"), patch.object(status, "run_group") as command, \
                patch.object(status, "reconcile_claude_sessions", side_effect=OSError("offline")):
            command.return_value = subprocess.CompletedProcess([], 0, json.dumps([dict(row, status="busy")]), "")
            self.assertEqual(status.ClaudeRuntime().states(), {"current-id": ("busy", None)})

    def test_timed_out_command_takes_its_children_with_it(self):
        # `claude agents` starts keychain lookups; killing only claude left them running.
        marker = self.home / "grandchild.pid"
        script = f"sleep 30 & echo $! > {marker}; wait"
        with self.assertRaises(subprocess.TimeoutExpired):
            status.run_group(["/bin/sh", "-c", script], timeout=0.5)
        grandchild = int(marker.read_text())
        for _ in range(20):
            try:
                os.kill(grandchild, 0)
            except ProcessLookupError:
                break
            time.sleep(0.05)
        else:
            os.kill(grandchild, 9)
            self.fail("the timed-out command's child was left running")

    def test_run_group_returns_output_and_exit_code(self):
        result = status.run_group(["/bin/sh", "-c", "echo out; exit 3"], timeout=5)
        self.assertEqual((result.returncode, result.stdout), (3, "out\n"))

    def claude_rows(self, rows):
        with patch.object(status, "find_claude", return_value="/claude"), patch.object(status, "run_group") as command:
            command.return_value = subprocess.CompletedProcess([], 0, json.dumps(rows), "")
            runtime = status.ClaudeRuntime()
            return runtime.states(), runtime.listed

    def test_claude_duplicate_rows_keep_the_copy_started_last(self):
        # --all keeps a finished background copy beside the terminal that resumed it.
        states, _ = self.claude_rows([
            {"sessionId": "old-bg", "state": "blocked", "kind": "background", "startedAt": 100},
            {"sessionId": "old-bg", "status": "idle", "kind": "interactive", "startedAt": 200},
            {"sessionId": "new-bg", "status": "idle", "kind": "interactive", "startedAt": 100},
            {"sessionId": "new-bg", "state": "blocked", "kind": "background", "startedAt": 200}])
        self.assertEqual(states["old-bg"], ("idle", None))
        self.assertEqual(states["new-bg"][0], "waiting")

    def test_claude_unreadable_status_is_listed_but_not_reported(self):
        states, listed = self.claude_rows([{"sessionId": "a", "status": "compacting"}])
        self.assertEqual(states, {})
        self.assertEqual(listed, {"a"})

    class Listing:
        """A Claude runtime stand-in: `value` is what it reports, `extra` is listed but unreadable."""
        def __init__(self, value, extra=("other",)):
            self.value, self.extra = value, set(extra)
        def states(self):
            self.listed = set(self.value) | self.extra
            return dict(self.value)

    def poll_at(self, client, previous, now, seconds, tool="claude"):
        with patch.object(status.time, "time_ns", return_value=now + int(seconds * 1_000_000_000)):
            status.poll_runtime(client, previous, tool=tool)

    def test_vanished_claude_conversation_is_settled_once_confirmed(self):
        client, previous, now = self.Listing({"a": ("busy", None), "b": ("idle", None)}), {}, time.time_ns()
        self.poll_at(client, previous, now, 0)
        self.assertEqual(self.requests[-1]["status"], "busy")
        client.value = {}
        self.poll_at(client, previous, now, 1)
        self.assertEqual(self.requests[-1]["status"], "busy", "one missing poll is not proof the process ended")
        sent = len(self.requests)
        self.poll_at(client, previous, now, 5)
        self.assertEqual([r["status"] for r in self.requests[sent:] if r["session_id"] == "a"], ["idle"])
        self.assertFalse([r for r in self.requests[sent:] if r["session_id"] == "b"], "an idle conversation needs no report")
        self.poll_at(client, previous, now, 9)
        self.assertEqual(len(self.requests), sent + 1)
        self.assertEqual(previous, {})

    def test_vanished_claude_conversation_that_returns_is_not_settled(self):
        client, previous, now = self.Listing({"a": ("busy", None)}), {}, time.time_ns()
        self.poll_at(client, previous, now, 0)
        client.value = {}
        self.poll_at(client, previous, now, 1)
        client.value = {"a": ("busy", None)}
        self.poll_at(client, previous, now, 5)
        self.assertNotIn("idle", [r["status"] for r in self.requests])

    def test_claude_listed_with_unreadable_status_is_not_settled(self):
        client, previous, now = self.Listing({"a": ("busy", None)}), {}, time.time_ns()
        self.poll_at(client, previous, now, 0)
        client.value, client.extra = {}, {"a"}
        for step in (1, 5, 9):
            self.poll_at(client, previous, now, step)
        self.assertNotIn("idle", [r["status"] for r in self.requests])

    def test_empty_claude_listing_settles_nothing(self):
        client, previous, now = self.Listing({"a": ("busy", None)}), {}, time.time_ns()
        self.poll_at(client, previous, now, 0)
        client.value, client.extra = {}, set()
        for step in (1, 5, 9):
            self.poll_at(client, previous, now, step)
        self.assertNotIn("idle", [r["status"] for r in self.requests], "Claude restarting lists nobody for a moment")

    def test_hook_report_after_vanishing_is_not_overwritten(self):
        client, previous, now = self.Listing({"a": ("busy", None)}), {}, time.time_ns()
        self.poll_at(client, previous, now, 0)
        client.value = {}
        self.poll_at(client, previous, now, 1)
        status.publish({"session_id": "a", "tool": "claude", "status": "waiting", "message": "Claude needs approval"},
                       now + 2_000_000_000)
        self.poll_at(client, previous, now, 5)
        self.assertEqual(self.requests[-1]["status"], "waiting")
        self.assertEqual(status.read_json(status.root() / "claude.a.json")["body"]["status"], "waiting")

    def test_unloaded_codex_thread_is_never_settled(self):
        client, previous, now = self.Listing({"a": ("busy", None)}), {}, time.time_ns()
        self.poll_at(client, previous, now, 0, tool="codex")
        client.value = {}
        for step in (1, 5, 9):
            self.poll_at(client, previous, now, step, tool="codex")
        self.assertNotIn("idle", [r["status"] for r in self.requests], "another Codex runtime may own it")

    def test_runtime_waiting_keeps_the_hooks_prompt_identity(self):
        legacy = self.home / ".ai-remote/hook-state/thread-1"
        legacy.parent.mkdir(parents=True)
        legacy.write_text("waiting 123.456\n")
        status.sync_legacy_state("thread-1", "waiting", tool="claude")
        self.assertEqual(legacy.read_text(), "waiting 123.456\n")
        status.sync_legacy_state("thread-1", "busy", tool="claude")
        self.assertEqual(legacy.read_text(), "busy\n")

    def test_idle_snapshot_cannot_hide_a_fast_new_turn(self):
        observed = time.time_ns()
        for tool in ("claude", "codex"):
            with self.subTest(tool=tool):
                filename = "claude-runtime.json" if tool == "claude" else "runtime.json"
                status.atomic_json(status.root() / filename, {"observed_ns": observed, "threads": {tool: ["idle", None]}})
                status.publish({"tool": tool, "session_id": tool, "status": "busy", "_hook_event": "UserPromptSubmit"}, observed + 10)
                self.assertEqual(self.requests[-1]["status"], "busy")
                self.assertNotIn("_hook_event", self.requests[-1])
                status.publish({"tool": tool, "session_id": tool, "status": "idle", "_hook_event": "Stop"}, observed + 20)
                self.assertEqual(self.requests[-1]["status"], "idle")
                self.assertEqual(self.requests[-1]["turn_started_ns"], observed + 10)

    def test_overtaking_heartbeat_does_not_erase_a_new_turn_identity(self):
        status.publish(self.body("idle"), 300, source="runtime")
        status.publish(dict(self.body("busy"), _hook_event="UserPromptSubmit"), 200)
        self.assertEqual(self.requests[-1]["status"], "idle")
        self.assertEqual(self.requests[-1]["event_timestamp_ns"], 300)
        self.assertEqual(self.requests[-1]["turn_started_ns"], 200)

    def test_offline_coalescing_and_heartbeats_retain_the_latest_turn(self):
        self.http_status = 503
        status.publish(dict(self.body("busy"), _hook_event="UserPromptSubmit"), 100)
        status.publish(dict(self.body("idle"), _hook_event="Stop"), 200)
        status.publish(self.body("idle"), 300, source="runtime")
        self.http_status = 204
        status.retry_pending()
        self.assertEqual(self.requests[-1]["status"], "idle")
        self.assertEqual(self.requests[-1]["turn_started_ns"], 100)

    def claude_completion_fixture(self, tasks=()):
        self.claude_sid = "87e18b12-badf-4b18-ae34-0ea53567be87"
        (status.root() / ("claude." + self.claude_sid + ".json")).unlink(missing_ok=True)
        self.claude_now = time.time_ns()
        self.claude_transcript = self.home / (self.claude_sid + ".jsonl")
        self.claude_transcript.touch()
        client = self.Listing({self.claude_sid: ("busy", None)})
        client.instances = {self.claude_sid: {"kind": "interactive", "pid": 42, "startedAt": 100}}
        previous = {}
        self.poll_at(client, previous, self.claude_now, 0)
        self.claude_hook("UserPromptSubmit", "busy", 1)
        self.poll_at(client, previous, self.claude_now, 1.5)
        self.claude_hook("Stop", "idle", 2, background_tasks=list(tasks),
                         transcript_path=str(self.claude_transcript))
        return client, previous

    def claude_hook(self, event, state, seconds, **metadata):
        observed = self.claude_now + int(seconds * 1_000_000_000)
        with patch.object(status.time, "time_ns", return_value=observed):
            status.publish({"session_id": self.claude_sid, "tool": "claude", "status": state,
                            "_hook_event": event, "_claude": metadata}, observed)

    def claude_transcript_row(self, seconds=3, **extra):
        from datetime import datetime, timezone
        stamp = datetime.fromtimestamp(self.claude_now / 1e9 + seconds, timezone.utc).isoformat()
        row = {"type": "system", "subtype": "stop_hook_summary", "sessionId": self.claude_sid,
               "isSidechain": False, "timestamp": stamp, "preventedContinuation": False,
               "hookErrors": [], "hookAdditionalContext": [], **extra}
        with self.claude_transcript.open("a") as handle:
            handle.write(json.dumps(row) + "\n")

    def test_completed_main_turn_settles_despite_persistent_runtime_busy_and_shell(self):
        client, previous = self.claude_completion_fixture([{"id": "vite", "type": "shell"}])
        self.assertEqual(self.requests[-1]["status"], "busy", "Stop must finish successfully first")
        self.claude_transcript_row()
        for seconds in (4, 35, 70):
            self.poll_at(client, previous, self.claude_now, seconds)
            self.assertEqual(self.requests[-1]["status"], "idle")
        self.assertEqual(client.value[self.claude_sid][0], "busy", "the upstream runtime is unchanged")
        previous.clear()  # Service restart retains the completion fence on disk.
        self.poll_at(client, previous, self.claude_now, 100)
        self.assertEqual(self.requests[-1]["status"], "idle")
        self.assertEqual(self.requests[-1]["turn_started_ns"], self.claude_now + 1_000_000_000)
        self.assertFalse(any(k.startswith("_") for k in self.requests[-1]))

    def test_new_prompt_and_main_tool_continuation_retire_completion(self):
        for event in ("UserPromptSubmit", "PreToolUse"):
            with self.subTest(event=event):
                client, previous = self.claude_completion_fixture()
                self.claude_transcript_row()
                self.poll_at(client, previous, self.claude_now, 4)
                # A heartbeat overtakes a hook started earlier; it must still become busy.
                self.poll_at(client, previous, self.claude_now, 40)
                self.claude_hook(event, "busy", 39)
                self.assertEqual(self.requests[-1]["status"], "busy")
                self.poll_at(client, previous, self.claude_now, 80)
                self.assertEqual(self.requests[-1]["status"], "busy")

    def test_late_stop_cannot_settle_a_new_turn(self):
        client, previous = self.claude_completion_fixture()
        self.claude_transcript_row()
        self.claude_hook("UserPromptSubmit", "busy", 5)
        self.claude_hook("Stop", "idle", 2, background_tasks=[], transcript_path=str(self.claude_transcript))
        self.poll_at(client, previous, self.claude_now, 40)
        self.assertEqual(self.requests[-1]["status"], "busy")

    def test_background_agents_keep_working_until_the_last_one_finishes(self):
        tasks = [{"id": "a", "type": "subagent"}, {"id": "b", "type": "subagent"}, {"id": "vite", "type": "shell"}]
        client, previous = self.claude_completion_fixture(tasks)
        self.claude_transcript_row()
        self.poll_at(client, previous, self.claude_now, 4)
        self.assertEqual(self.requests[-1]["status"], "busy")
        self.claude_hook("SubagentStop", "busy", 5, agent_id="a", background_tasks=tasks[1:])
        self.poll_at(client, previous, self.claude_now, 6)
        self.assertEqual(self.requests[-1]["status"], "busy")
        # The stopping agent may still be in the registry while its hook executes.
        self.claude_hook("SubagentStop", "busy", 7, agent_id="b", background_tasks=tasks[1:])
        self.poll_at(client, previous, self.claude_now, 8)
        self.assertEqual(self.requests[-1]["status"], "idle")
        self.claude_hook("SubagentStart", "busy", 9, agent_id="c")
        self.poll_at(client, previous, self.claude_now, 10)
        self.assertEqual(self.requests[-1]["status"], "busy")

    def test_workers_report_working_needs_you_and_done(self):
        client, previous = self.claude_completion_fixture([{"id": "a", "type": "subagent"}])
        self.claude_hook("SubagentStart", "busy", 3, agent_id="b")
        self.assertEqual(self.requests[-1]["workers"], [{"id": "b", "state": "working"}])
        self.claude_hook("PreToolUse", "busy", 4, agent_id="a", prompt_id="t1")
        self.claude_hook("PermissionRequest", "waiting", 5, agent_id="a", prompt_id="t1", waiting=True)
        self.assertEqual(self.requests[-1]["status"], "waiting")
        self.assertEqual(self.requests[-1]["workers"], [
            {"id": "b", "state": "working"},
            {"id": "a", "state": "working", "needs_you": True, "message": "Claude needs your attention"}])
        # A worker silent for a long tool call is still working: no hook said otherwise.
        self.poll_at(client, previous, self.claude_now, 900)
        self.assertEqual([w["state"] for w in self.requests[-1]["workers"]], ["working", "working"])
        self.claude_hook("PostToolUse", "busy", 901, agent_id="a", prompt_id="t1")
        self.claude_hook("SubagentStop", "busy", 902, agent_id="a", background_tasks=[{"id": "b", "type": "subagent"}])
        self.assertEqual(self.requests[-1]["workers"], [{"id": "b", "state": "working"}, {"id": "a", "state": "done"}])
        # The main Stop's registry no longer lists b: it finished without its own hook.
        self.claude_hook("Stop", "idle", 903, background_tasks=[], transcript_path=str(self.claude_transcript))
        self.assertEqual([w["state"] for w in self.requests[-1]["workers"]], ["done", "done"])
        self.claude_hook("UserPromptSubmit", "busy", 904)
        self.assertNotIn("workers", self.requests[-1], "a new turn starts without finished workers")

    def test_a_spawned_codex_agent_reports_into_its_parent(self):
        sessions = self.home / ".codex/sessions/2026/11/07"
        sessions.mkdir(parents=True)
        meta = {"type": "session_meta", "payload": {"id": "child-1", "source": {"subagent": {"thread_spawn": {
            "parent_thread_id": "parent-1", "agent_path": "/root/reviewer"}}}}}
        (sessions / "rollout-2026-11-07T10-00-00-child-1.jsonl").write_text(json.dumps(meta) + "\n")
        status.publish({"tool": "codex", "session_id": "parent-1", "status": "busy"}, 100)
        status.publish({"tool": "codex", "session_id": "child-1", "status": "waiting", "message": "Codex needs your permission to use shell"}, 200)
        parent = [r for r in self.requests if r["session_id"] == "parent-1"]
        self.assertEqual(parent[-1]["workers"], [{"id": "child-1", "state": "working", "needs_you": True,
                                                 "message": "Codex needs your permission to use shell"}])
        self.assertEqual(parent[-1]["event_timestamp_ns"], 100, "the parent's own status is unchanged")
        status.publish({"tool": "codex", "session_id": "child-1", "status": "idle"}, 300)
        self.assertEqual([r for r in self.requests if r["session_id"] == "parent-1"][-1]["workers"],
                         [{"id": "child-1", "state": "done"}])
        status.publish({"tool": "codex", "session_id": "parent-1", "status": "busy", "turn_started_ns": 400}, 400)
        self.assertEqual(self.requests[-1]["workers"], [{"id": "child-1", "state": "done"}], "kept within the turn")
        status.publish({"tool": "codex", "session_id": "parent-1", "status": "busy", "_hook_event": "UserPromptSubmit"}, 500)
        self.assertNotIn("workers", self.requests[-1])

    def spawned_codex_child(self, child="child-1", parent="parent-1"):
        sessions = self.home / ".codex/sessions/2026/11/07"
        sessions.mkdir(parents=True, exist_ok=True)
        meta = {"type": "session_meta", "payload": {"id": child, "source": {"subagent": {"thread_spawn": {
            "parent_thread_id": parent, "agent_path": "/root/reviewer"}}}}}
        (sessions / ("rollout-2026-11-07T10-00-00-" + child + ".jsonl")).write_text(json.dumps(meta) + "\n")

    def parent_workers(self, parent="parent-1"):
        return [r for r in self.requests if r["session_id"] == parent][-1].get("workers")

    def test_a_codex_agent_whose_thread_unloads_is_done(self):
        self.spawned_codex_child()
        now = time.time_ns()
        status.publish({"tool": "codex", "session_id": "parent-1", "status": "busy"}, now)
        client, previous = self.Listing({"child-1": ("busy", None)}, extra=()), {}
        self.poll_at(client, previous, now, 1, tool="codex")
        self.assertEqual(self.parent_workers(), [{"id": "child-1", "state": "working"}])
        # One poll without it (a runtime reconnecting) is not an ending.
        client.value = {}
        self.poll_at(client, previous, now, 2, tool="codex")
        client.value = {"child-1": ("busy", None)}
        self.poll_at(client, previous, now, 3, tool="codex")
        client.value = {}
        self.poll_at(client, previous, now, 4, tool="codex")
        self.poll_at(client, previous, now, 40, tool="codex")
        self.assertEqual(self.parent_workers(), [{"id": "child-1", "state": "working"}])
        self.poll_at(client, previous, now, 65, tool="codex")
        self.assertEqual(self.parent_workers(), [{"id": "child-1", "state": "done"}])
        self.assertNotIn("child-1", previous)

    def test_a_codex_agent_unheard_of_for_30_minutes_leaves_the_next_turn(self):
        self.spawned_codex_child()
        self.spawned_codex_child("child-2")
        minute = 60 * 1_000_000_000
        status.publish({"tool": "codex", "session_id": "parent-1", "status": "busy"}, minute)
        status.publish({"tool": "codex", "session_id": "child-1", "status": "busy"}, 2 * minute)
        status.publish({"tool": "codex", "session_id": "child-2", "status": "busy"}, 25 * minute)
        status.publish({"tool": "codex", "session_id": "parent-1", "status": "busy", "_hook_event": "UserPromptSubmit"}, 40 * minute)
        self.assertEqual(self.requests[-1]["workers"], [{"id": "child-2", "state": "working"}])

    def test_parent_runtime_idle_does_not_finish_active_background_agents(self):
        client, previous = self.claude_completion_fixture([{"id": "a", "type": "subagent"}])
        self.claude_transcript_row()
        client.value[self.claude_sid] = ("idle", None)
        self.poll_at(client, previous, self.claude_now, 4)
        self.poll_at(client, previous, self.claude_now, 6)
        self.assertEqual(self.requests[-1]["status"], "busy")

    def test_runtime_approval_survives_stop_and_parallel_agent_completion(self):
        client, previous = self.claude_completion_fixture([{"id": "a", "type": "subagent"}])
        self.claude_transcript_row()
        client.value[self.claude_sid] = ("waiting", "Claude needs approval")
        self.poll_at(client, previous, self.claude_now, 4)
        self.claude_hook("SubagentStop", "busy", 5, agent_id="a", background_tasks=[])
        self.assertEqual(self.requests[-1]["status"], "waiting")
        self.poll_at(client, previous, self.claude_now, 40)
        self.assertEqual(self.requests[-1]["status"], "waiting")
        # Answering the approval resumes main work and discards the completion.
        client.value[self.claude_sid] = ("busy", None)
        self.claude_hook("PostToolUse", "busy", 41)
        self.poll_at(client, previous, self.claude_now, 42)
        self.assertEqual(self.requests[-1]["status"], "busy")

    def test_delayed_main_stop_keeps_a_later_agent_completion(self):
        client, previous = self.claude_completion_fixture([{"id": "agent", "type": "subagent"}])
        # Publish a later agent result first, before the main Stop reaches the lock.
        self.claude_hook("SubagentStop", "busy", 4, agent_id="agent", background_tasks=[])
        self.claude_hook("Stop", "idle", 3, background_tasks=[{"id": "agent", "type": "subagent"}],
                         transcript_path=str(self.claude_transcript))
        self.claude_transcript_row(3.5)
        self.poll_at(client, previous, self.claude_now, 5)
        self.assertEqual(self.requests[-1]["status"], "idle")

    def test_later_stop_listing_a_finished_agent_does_not_resurrect_it(self):
        client, previous = self.claude_completion_fixture([{"id": "agent", "type": "subagent"}])
        self.claude_hook("SubagentStop", "busy", 3, agent_id="agent", background_tasks=[])
        # The racing Stop's registry still lists the agent that has just finished.
        self.claude_hook("Stop", "idle", 4, background_tasks=[{"id": "agent", "type": "subagent"}],
                         transcript_path=str(self.claude_transcript))
        self.claude_transcript_row(4.5)
        self.poll_at(client, previous, self.claude_now, 5)
        self.assertEqual(self.requests[-1]["status"], "idle")
        # A resumed agent runs again.
        self.claude_hook("PreToolUse", "busy", 6, agent_id="agent")
        self.poll_at(client, previous, self.claude_now, 7)
        self.assertEqual(self.requests[-1]["status"], "busy")

    def test_permission_hook_beats_stale_busy_and_unrelated_tool_completion(self):
        client, previous = self.claude_completion_fixture([{"id": "agent", "type": "subagent"}])
        self.claude_transcript_row()
        self.claude_hook("PermissionRequest", "waiting", 3.5, agent_id="agent", prompt_id="approval", waiting=True)
        self.assertEqual(self.requests[-1]["status"], "waiting")
        self.poll_at(client, previous, self.claude_now, 4)
        self.claude_hook("PostToolUse", "busy", 5, agent_id="agent", prompt_id="different-tool")
        self.assertEqual(self.requests[-1]["status"], "waiting")
        self.claude_hook("SubagentStop", "busy", 6, agent_id="other-agent", background_tasks=[])
        self.poll_at(client, previous, self.claude_now, 40)
        self.assertEqual(self.requests[-1]["status"], "waiting")
        self.claude_hook("PostToolUse", "busy", 41, agent_id="agent", prompt_id="approval")
        self.assertNotEqual(self.requests[-1]["status"], "waiting")

    def test_runtime_approval_answer_without_tool_hook_requires_new_completion(self):
        client, previous = self.claude_completion_fixture()
        self.claude_transcript_row()
        client.value[self.claude_sid] = ("waiting", "Claude needs approval")
        self.poll_at(client, previous, self.claude_now, 4)
        client.value[self.claude_sid] = ("busy", None)
        self.poll_at(client, previous, self.claude_now, 5)
        self.assertEqual(self.requests[-1]["status"], "busy")

    def test_denied_permission_clears_when_runtime_confirms_idle(self):
        client, previous = self.claude_completion_fixture()
        self.claude_hook("PermissionRequest", "waiting", 3, prompt_id="approval", waiting=True)
        client.value[self.claude_sid] = ("waiting", "Claude needs approval")
        self.poll_at(client, previous, self.claude_now, 4)
        client.value[self.claude_sid] = ("idle", None)
        self.poll_at(client, previous, self.claude_now, 5)
        self.poll_at(client, previous, self.claude_now, 7)
        self.assertEqual(self.requests[-1]["status"], "idle")

    def test_blocked_failed_or_unconfirmed_stop_never_settles_runtime_busy(self):
        for summary in (None, {"preventedContinuation": True}, {"hookErrors": ["blocked"]},
                        {"hookAdditionalContext": ["keep working"]}):
            with self.subTest(summary=summary):
                client, previous = self.claude_completion_fixture()
                if summary is not None:
                    self.claude_transcript_row(**summary)
                self.poll_at(client, previous, self.claude_now, 40)
                self.assertEqual(self.requests[-1]["status"], "busy")

    def test_unknown_task_registry_and_non_shell_work_remain_busy(self):
        for tasks in (None, [None], [{"type": "new-task-kind"}], [{"type": "MCP task"}]):
            with self.subTest(tasks=tasks):
                client, previous = self.claude_completion_fixture()
                self.claude_hook("Stop", "idle", 2.5, background_tasks=tasks, transcript_path=str(self.claude_transcript))
                self.claude_transcript_row()
                self.poll_at(client, previous, self.claude_now, 40)
                self.assertEqual(self.requests[-1]["status"], "busy")

    def test_confirmed_runtime_idle_overrides_stale_monitors(self):
        for tasks in ([{"id": "old-monitor", "type": "monitor"}],
                      [{"id": "old-monitor", "type": "monitor"}, {"id": "shell", "type": "shell"}]):
            with self.subTest(tasks=tasks):
                client, previous = self.claude_completion_fixture(tasks)
                self.claude_transcript_row()
                self.poll_at(client, previous, self.claude_now, 4)
                self.assertEqual(self.requests[-1]["status"], "busy")
                client.value[self.claude_sid] = ("idle", None)
                self.poll_at(client, previous, self.claude_now, 5)
                self.assertEqual(self.requests[-1]["status"], "busy", "confirm idle before settling")
                self.poll_at(client, previous, self.claude_now, 7)
                self.assertEqual(self.requests[-1]["status"], "idle")
                previous.clear()  # A monitor restart must not resurrect the old task.
                self.poll_at(client, previous, self.claude_now, 40)
                self.poll_at(client, previous, self.claude_now, 42)
                self.assertEqual(self.requests[-1]["status"], "idle")

    def test_live_runtime_shell_keeps_monitor_working_after_main_stop(self):
        # Claude reports Monitor as a shell in both its process status and Stop tasks.
        client, previous = self.claude_completion_fixture([{"id": "watch", "type": "shell"}])
        self.claude_transcript_row()
        client.value[self.claude_sid] = status.claude_status({"status": "shell"})
        self.poll_at(client, previous, self.claude_now, 4)
        self.assertEqual(self.requests[-1]["status"], "busy")
        self.assertEqual(self.requests[-1]["message"], status.CLAUDE_BACKGROUND_MESSAGE)
        # A hook and a service restart cannot mistake the completed main turn for
        # completion of the runtime's still-live background work.
        self.claude_hook("PostToolUse", "idle", 5)
        self.assertEqual(self.requests[-1]["status"], "busy")
        previous.clear()
        self.poll_at(client, previous, self.claude_now, 6)
        self.assertEqual(self.requests[-1]["status"], "busy")
        client.value[self.claude_sid] = status.claude_status({"status": "idle"})
        self.poll_at(client, previous, self.claude_now, 7)
        self.assertEqual(self.requests[-1]["status"], "busy")
        self.poll_at(client, previous, self.claude_now, 9)
        self.assertEqual(self.requests[-1]["status"], "idle")

    def test_new_runtime_instance_and_background_job_are_never_settled_by_old_stop(self):
        for change in ({"pid": 43}, {"startedAt": 200}, {"kind": "background"}):
            with self.subTest(change=change):
                client, previous = self.claude_completion_fixture()
                self.claude_transcript_row()
                client.instances[self.claude_sid] = dict(client.instances[self.claude_sid], **change)
                self.poll_at(client, previous, self.claude_now, 40)
                self.assertEqual(self.requests[-1]["status"], "busy")

    def test_a_replacement_runtime_does_not_inherit_an_old_permission_prompt(self):
        client, previous = self.claude_completion_fixture()
        self.claude_hook("PermissionRequest", "waiting", 3, prompt_id="approval", waiting=True)
        self.poll_at(client, previous, self.claude_now, 4)
        self.assertEqual(self.requests[-1]["status"], "waiting")
        client.instances[self.claude_sid] = dict(client.instances[self.claude_sid], pid=999)
        self.poll_at(client, previous, self.claude_now, 5)
        self.assertEqual(self.requests[-1]["status"], "busy")

    def test_transcript_activity_after_successful_stop_invalidates_it_without_hook(self):
        client, previous = self.claude_completion_fixture()
        self.claude_transcript_row()
        self.poll_at(client, previous, self.claude_now, 4)
        self.assertEqual(self.requests[-1]["status"], "idle")
        self.claude_transcript_row(5, type="assistant", subtype=None)
        self.poll_at(client, previous, self.claude_now, 40)
        self.assertEqual(self.requests[-1]["status"], "busy")

    def test_completion_evidence_is_local_and_survives_offline_delivery(self):
        client, previous = self.claude_completion_fixture([{"id": "vite", "type": "shell", "command": "secret", "description": "secret"}])
        self.claude_transcript_row()
        self.http_status = 503
        self.poll_at(client, previous, self.claude_now, 4)
        record = status.read_json(status.root() / ("claude." + self.claude_sid + ".json"))
        self.assertNotIn("secret", json.dumps(record))
        self.assertTrue(record["pending"])
        self.assertNotIn("transcript_path", json.dumps(record["body"]))
        self.http_status = 204
        status.retry_pending()
        self.assertEqual(self.requests[-1]["status"], "idle")

    def test_real_claude_hook_keeps_agent_approval_until_its_own_tool_finishes(self):
        sid = "87e18b12-badf-4b18-ae34-0ea53567be87"
        hook = str(Path(__file__).with_name("ai-todo-hook"))
        env = dict(os.environ, AI_TODO_HOOK_SYNC="1", AI_TODO_TMUX_SESSION="other",
                   AI_TODO_MEMORY_BIN=str(self.home / "no-memory-helper"))
        def call(event, state, tool_id):
            subprocess.run([hook, state], input=json.dumps({"session_id": sid, "hook_event_name": event,
                           "agent_id": "agent", "tool_use_id": tool_id, "tool_name": "Bash"}),
                           env=env, capture_output=True, text=True, check=True)
            return self.requests[-1]["status"]
        self.assertEqual(call("PermissionRequest", "waiting", "approval"), "waiting")
        self.assertEqual(call("PostToolUse", "tool", "other-tool"), "waiting")
        self.assertEqual(call("PostToolUse", "tool", "approval"), "busy")

    def test_unknown_claude_wait_reason_shape_does_not_crash_monitor(self):
        self.assertEqual(status.claude_status({"status": "waiting", "waitingFor": {"new": "shape"}}),
                         ("waiting", "Claude needs your attention"))

    def test_invalid_event_timestamp_is_rejected_before_queueing(self):
        for value in (-1, 2**63):
            with self.assertRaises(ValueError):
                status.publish(self.body("busy"), value)

    # --- Usage-limit pauses ---------------------------------------------------------

    def sofia(self, *args):
        from datetime import datetime
        from zoneinfo import ZoneInfo
        return datetime(*args, tzinfo=ZoneInfo("Europe/Sofia"))

    def test_limit_reset_times_from_real_messages(self):
        now = self.sofia(2026, 10, 16, 19, 20)  # A Friday
        cases = {
            "You've hit your session limit · resets 12:40am (Europe/Sofia)": "2026-10-16T21:40:00Z",
            "You've hit your session limit · resets 6:50pm (Europe/Sofia)": "2026-10-17T15:50:00Z",
            "You've hit your weekly limit · resets Mon 12:00am (Europe/Sofia)": "2026-10-18T21:00:00Z",
            "You've hit your limit · resets 1:40pm (America/New_York)": "2026-10-16T17:40:00Z",
            "You’ve hit your usage limit. Upgrade to Pro (https://chatgpt.com/explore/pro), visit "
            "https://chatgpt.com/settings/usage to purchase more credits or try again at Nov 5th, 2026 1:47 AM.":
                None,  # local time: checked below
            "Claude AI usage limit reached|1793836048": "2026-11-04T23:47:28Z",
        }
        for text, expected in cases.items():
            reset = status.limit_reset_time(text, now)
            self.assertIsNotNone(reset, text)
            if expected:
                self.assertEqual(status._utc_iso(reset), expected, text)
        codex = status.limit_reset_time("try again at Nov 5th, 2026 1:47 AM.", now)
        self.assertEqual((codex.year, codex.month, codex.day, codex.hour, codex.minute), (2026, 11, 5, 1, 47))
        self.assertIsNone(status.limit_reset_time("API Error: Rate limit reached", now))
        self.assertEqual(status.limit_kind("You've hit your weekly limit · resets 1am"), "weekly")
        self.assertEqual(status.limit_kind("5-hour limit reached ∙ resets 8pm"), "session")
        self.assertEqual(status.limit_kind("API Error: Rate limit reached"), "limit")

    def run_claude_hook(self, payload, state="waiting"):
        hook = str(Path(__file__).with_name("ai-todo-hook"))
        env = dict(os.environ, AI_TODO_HOOK_SYNC="1", AI_TODO_TMUX_SESSION="other",
                   AI_TODO_MEMORY_BIN=str(self.home / "no-memory-helper"))
        subprocess.run([hook, state], input=json.dumps(payload), env=env, capture_output=True, text=True, check=True)
        return self.requests[-1]

    def test_claude_usage_limit_is_a_quiet_pause_not_an_error(self):
        sid = "5a1c0b5e-0000-4000-8000-00000000c1a0"
        sent = self.run_claude_hook({
            "session_id": sid, "hook_event_name": "StopFailure", "error": "rate_limit",
            "last_assistant_message": "You've hit your session limit · resets 12:40am (Europe/Sofia)"})
        self.assertEqual(sent["status"], "idle")
        self.assertEqual(sent["paused"]["kind"], "session")
        self.assertRegex(sent["paused"]["resets_at"], r"^\d{4}-\d\d-\d\dT2[12]:40:00Z$")
        self.assertEqual(sent["message"], "Session limit reached")
        self.assertNotIn("_limit", sent)
        # Any other API error still needs you.
        other = self.run_claude_hook({"session_id": sid, "hook_event_name": "StopFailure", "error": "server_error"})
        self.assertEqual(other["status"], "waiting")
        self.assertNotIn("paused", other)

    def test_claude_usage_limit_text_comes_from_the_transcript_when_the_hook_has_none(self):
        sid = "5a1c0b5e-0000-4000-8000-00000000c1a1"
        transcript = self.home / "t.jsonl"
        rows = [
            {"type": "user", "message": {"role": "user", "content": "go"}},
            {"type": "assistant", "error": "rate_limit", "isApiErrorMessage": True, "message": {
                "role": "assistant", "content": [{"type": "text", "text": "You've hit your weekly limit · resets 1am (Europe/Sofia)"}]}},
            {"type": "system", "subtype": "turn_duration"},
        ]
        transcript.write_text("".join(json.dumps(r) + "\n" for r in rows))
        sent = self.run_claude_hook({
            "session_id": sid, "hook_event_name": "StopFailure", "error": "rate_limit",
            "last_assistant_message": "API Error: Rate limit reached", "transcript_path": str(transcript)})
        self.assertEqual((sent["status"], sent["paused"]["kind"]), ("idle", "weekly"))
        self.assertRegex(sent["paused"]["resets_at"], r"T2[23]:00:00Z$")
        # A plain rate limit with no reset anywhere is still a pause, of unknown length.
        transcript.write_text(json.dumps({"type": "user", "message": {"content": "later"}}) + "\n")
        sent = self.run_claude_hook({
            "session_id": sid, "hook_event_name": "StopFailure", "error": "rate_limit",
            "last_assistant_message": "API Error: Rate limit reached", "transcript_path": str(transcript)})
        self.assertEqual(sent["paused"], {"kind": "limit"})
        self.assertEqual(sent["message"], "Usage limit reached")

    def codex_rollout(self, sid, *rows):
        folder = self.home / ".codex/sessions/2026/11/04"
        folder.mkdir(parents=True, exist_ok=True)
        path = folder / ("rollout-2026-11-04T11-51-07-" + sid + ".jsonl")
        path.write_text("".join(json.dumps({"type": "event_msg", "payload": r}) + "\n" for r in rows))
        return path

    def test_codex_usage_limit_pause_uses_the_exhausted_window(self):
        sid = "01a1a5f8-2c43-7a41-9833-5ae1e4f32a22"
        limits = {"limit_id": "codex", "primary": {"used_percent": 100.0, "window_minutes": 300, "resets_at": 1793836048},
                  "secondary": {"used_percent": 19.0, "window_minutes": 10080, "resets_at": 1794404625}}
        error = {"message": "You’ve hit your usage limit. ... try again at Nov 5th, 2026 1:47 AM.",
                 "codex_error_info": "usage_limit_exceeded"}
        self.codex_rollout(sid, {"type": "task_started"}, {"type": "token_count", "rate_limits": limits},
                           {"type": "token_count", "rate_limits": {"limit_id": "premium", "primary": None}},
                           {"type": "task_complete", "error": error})
        status.publish({"tool": "codex", "session_id": sid, "status": "idle", "_hook_event": "Stop"}, 100)
        sent = self.requests[-1]
        self.assertEqual(sent["paused"], {"kind": "session", "resets_at": "2026-11-04T23:47:28Z"})
        self.assertEqual(sent["message"], "Session limit reached")
        # The next turn ran normally: no pause.
        self.codex_rollout(sid, {"type": "task_started"}, {"type": "task_complete", "last_agent_message": "done"})
        status.publish({"tool": "codex", "session_id": sid, "status": "busy", "_hook_event": "UserPromptSubmit"}, 200)
        status.publish({"tool": "codex", "session_id": sid, "status": "idle", "_hook_event": "Stop"}, 300)
        self.assertNotIn("paused", self.requests[-1])

    def test_a_pause_is_never_copied_into_a_later_report(self):
        sid = "5a1c0b5e-0000-4000-8000-00000000c1a2"
        status.publish({"tool": "claude", "session_id": sid, "status": "idle", "_hook_event": "StopFailure",
                        "_limit": {"message": "You've hit your session limit · resets 2am (Europe/Sofia)"}}, 100)
        self.assertIn("paused", self.requests[-1])
        status.publish({"tool": "claude", "session_id": sid, "status": "idle", "paused": {"kind": "weekly"}}, 200,
                       source="runtime")
        self.assertNotIn("paused", self.requests[-1])


if __name__ == "__main__":
    unittest.main()
