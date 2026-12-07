#!/usr/bin/env python3
import json
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

from ai_todo_sentry_mr import PublishingConfig, PublishError, load_config, ssh_command


class PublishingConfigTests(unittest.TestCase):
    def test_accepts_legacy_and_routable_gitlab_tokens(self):
        project = "example/app"
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "publish.json"
            path.touch(mode=0o600)
            for token in ("example-abcdefghijklmnopqrst", "example-abcdefghijklmnopqrstuv.01.abcdefghi"):
                with self.subTest(format=token.count(".")):
                    path.write_text(json.dumps({"project": project, "token": token}))
                    self.assertEqual(load_config(path), PublishingConfig(project, token, "https"))

            path.write_text(json.dumps({"project": project, "token": "example-abcdefghijk\nInjected: header"}))
            self.assertIsNone(load_config(path))

    def test_ssh_uses_only_the_dedicated_private_key(self):
        project, token = "example/app", "example-abcdefghijklmnopqrst"
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "publish.json"
            path.touch(mode=0o600)
            path.write_text(json.dumps({"project": project, "token": token, "transport": "ssh"}))
            self.assertEqual(load_config(path), PublishingConfig(project, token, "ssh"))
            key = Path(directory) / "runner key"
            key.touch(mode=0o644)
            with self.assertRaises(PublishError):
                ssh_command(key)
            key.chmod(0o600)
            command = ssh_command(key)
            self.assertIn("IdentityAgent=none", command)
            self.assertIn("StrictHostKeyChecking=yes", command)
            self.assertIn(f"-i '{key}'", command)


class SentryWorktreeTests(unittest.TestCase):
    def test_only_configured_sentry_opens_at_root_without_host_local_files(self):
        source = Path(__file__).with_name("ai-todo-runner").read_text()
        python = source.split("exec python3 - \"$@\" <<'PY'\n", 1)[1].rsplit("\nmain(sys.argv[1:])", 1)[0]
        runner = {"__name__": "ai_todo_runner"}
        with patch.dict("os.environ", {"AI_TODO_LIB_DIR": str(Path(__file__).resolve().parent)}):
            exec(compile(python, "ai-todo-runner", "exec"), runner)
        with tempfile.TemporaryDirectory() as directory:
            fixture = Path(directory)
            repo = fixture / "repo"
            component = repo / "webapp"
            component.mkdir(parents=True)

            def git(*args):
                return subprocess.check_output(
                    ["git", "-C", str(repo), "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false", *args],
                    text=True, stderr=subprocess.PIPE,
                ).strip()

            git("init")
            git("remote", "add", "origin", "git@gitlab.com:example/app.git")
            (repo / ".gitignore").write_text(".env\n.worktreeinclude\n")
            (repo / ".worktreeinclude").write_text("/.env\n")
            (repo / ".env").write_text("EXAMPLE=host-only\n")
            (component / "README.md").write_text("Component\n")
            git("add", ".")
            git("-c", "user.name=Test", "-c", "user.email=test@example.test", "commit", "-m", "Fixture")
            base = git("rev-parse", "HEAD")

            settings = fixture / "publish.json"
            settings.touch(mode=0o600)
            launcher = Mock()
            launcher.run.return_value = subprocess.CompletedProcess(args=[], returncode=0, stdout="created")
            runner.update(TREES=str(fixture / "trees"), STATE_DIR=str(fixture / "state"),
                          SENTRY_MR_CONFIG=str(settings), subprocess=launcher)
            for index, (job_name, note, read_only, project, at_root) in enumerate((
                ("Debug · sentry", "watch:webapp", False, "example/app", True),
                ("Debug · scrape-health", "watch:webapp", True, "example/app", False),
                ("Debug · sentry", None, False, "example/app", False),
                ("Debug · sentry", "watch:webapp", False, "example/other", False),
            )):
                with self.subTest(job=job_name, note=note, project=project):
                    settings.write_text(json.dumps({"project": project, "token": "example-abcdefghijklmnop"}))
                    run_id = f"{index:08x}-test"
                    root = fixture / "trees" / "project" / run_id
                    hub = Mock()
                    hub.request.return_value = {
                        "tmux_name": "ai/claude/todo-fixture", "session_id": "id", "tool": "claude",
                        "guarded": bool(note) and not read_only, "read_only_worker": read_only,
                    }
                    runner["start_run"](hub, "mac", {
                        "run": {"id": run_id, "note": note},
                        "job": {"name": job_name, "action": {
                            "project_id": "project", "folder": str(component), "tool": "claude",
                        }},
                        "group": {"base_sha": base},
                    }, {"project": str(repo)})
                    cwd = str(root if at_root else root / "webapp")
                    body = hub.request.call_args.kwargs["body"]
                    self.assertEqual(body["cwd"], cwd)
                    self.assertEqual(body.get("sentry_merge_requests", False), at_root)
                    self.assertEqual(launcher.run.call_args.args[0][-3], cwd)
                    self.assertEqual("--guarded-worker" in launcher.run.call_args.args[0], bool(note) and not read_only)
                    self.assertEqual("--read-only-worker" in launcher.run.call_args.args[0], read_only)
                    self.assertEqual((root / ".env").exists(), not at_root)


if __name__ == "__main__":
    unittest.main()
