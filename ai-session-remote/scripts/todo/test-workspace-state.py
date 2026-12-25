#!/usr/bin/env python3
"""Offline checks of the sweep. How it reads a conversation worktree's state: a detached HEAD
is only "dirty" while its commits exist nowhere but there. And that it never makes an open
wait, nor removes a worktree that was opened meanwhile."""
import fcntl
import os
import subprocess
import tempfile
import threading
import time
import unittest
from unittest import mock

import ai_todo_workspace as workspace


def git(cwd, *args):
    env = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t", GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@t")
    return subprocess.run(["git", "-C", cwd, *args], check=True, capture_output=True, text=True, env=env).stdout.strip()


class DetachedHeadTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = os.path.realpath(self.tmp.name)
        self.origin, self.repo, self.wt = (os.path.join(root, n) for n in ("origin.git", "repo", "wt"))
        subprocess.run(["git", "init", "-q", "--bare", "-b", "main", self.origin], check=True)
        subprocess.run(["git", "init", "-q", "-b", "main", self.repo], check=True)
        git(self.repo, "remote", "add", "origin", self.origin)
        git(self.repo, "commit", "-q", "--allow-empty", "-m", "base")
        git(self.repo, "push", "-q", "origin", "main")
        self.base = git(self.repo, "rev-parse", "HEAD")
        git(self.repo, "worktree", "add", "-q", "-b", "ai/x-1", self.wt, self.base)
        self.entry = {"path": self.wt, "folder": self.repo, "branch": "ai/x-1", "base": self.base}

    def tearDown(self):
        self.tmp.cleanup()

    def commit(self):
        git(self.wt, "commit", "-q", "--allow-empty", "-m", "work")

    def test_on_its_branch_is_clean(self):
        self.assertEqual(workspace.state(self.entry), ("clean", 0))

    def test_detached_with_unpushed_commits_is_dirty(self):
        self.commit()
        git(self.wt, "checkout", "-q", "--detach")
        self.assertEqual(workspace.state(self.entry), ("dirty", 0))

    def test_detached_at_branch_tip_not_pushed_is_dirty(self):
        # branch carries a commit HEAD does not, and nothing is on a remote: keep it
        git(self.wt, "checkout", "-q", "ai/x-1")
        self.commit()
        git(self.wt, "checkout", "-q", "--detach", self.base)
        self.assertEqual(workspace.state(self.entry), ("dirty", 0))

    def test_detached_with_pushed_commits_is_not_dirty(self):
        self.commit()
        git(self.wt, "push", "-q", "origin", "ai/x-1")
        git(self.repo, "fetch", "-q", "origin")
        git(self.wt, "checkout", "-q", "--detach")
        kind, ahead = workspace.state(self.entry)
        self.assertEqual((kind, ahead), ("ahead", 1))

    def test_detached_at_base_is_clean(self):
        git(self.wt, "checkout", "-q", "--detach")
        git(self.wt, "push", "-q", "origin", "HEAD:refs/heads/ai/x-1")
        git(self.repo, "fetch", "-q", "origin")
        self.assertEqual(workspace.state(self.entry), ("clean", 0))

    def test_detached_with_uncommitted_changes_is_dirty(self):
        git(self.wt, "checkout", "-q", "--detach")
        git(self.wt, "push", "-q", "origin", "HEAD:refs/heads/ai/x-1")
        git(self.repo, "fetch", "-q", "origin")
        with open(os.path.join(self.wt, "f.txt"), "w") as f:
            f.write("x")
        self.assertEqual(workspace.state(self.entry), ("dirty", 0))

    def test_another_named_branch_is_dirty(self):
        git(self.wt, "checkout", "-q", "-b", "other")
        self.assertEqual(workspace.state(self.entry), ("dirty", 0))


class SweepTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = os.path.realpath(self.tmp.name)
        self.repo, self.reg = os.path.join(root, "repo"), os.path.join(root, "state", "worktrees.json")
        self.wt = os.path.join(root, "trees", "a")
        subprocess.run(["git", "init", "-q", "-b", "main", self.repo], check=True)
        git(self.repo, "commit", "-q", "--allow-empty", "-m", "base")
        workspace.ensure(self.reg, self.wt, self.repo, "ai/a")
        with workspace.locked_registry(self.reg) as registry:
            registry["a"].update(created=1, opened=1)
        panes = mock.patch.object(workspace, "tmux_paths", return_value=[])
        panes.start()
        self.addCleanup(panes.stop)
        self.logged = []

    def sweep(self):
        workspace.sweep(self.reg, 60, lambda event, **k: self.logged.append(event))

    def during(self, name, action):
        """Run action() once, just before the sweep's first call of workspace.<name>."""
        real, ran = getattr(workspace, name), []

        def wrapped(*args, **kwargs):
            if not ran:
                ran.append(1)
                action()
            return real(*args, **kwargs)
        return mock.patch.object(workspace, name, wrapped)

    def assert_registry_free(self):
        with open(self.reg + ".lock", "a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)  # raises when the sweep holds it

    def test_removes_an_old_clean_worktree(self):
        self.sweep()
        self.assertFalse(os.path.exists(self.wt))
        self.assertEqual((workspace.load_registry(self.reg), self.logged), ({}, ["cleaned"]))

    def test_registry_is_not_locked_while_git_runs(self):
        for name in ("state", "remove"):
            with self.subTest(name), self.during(name, self.assert_registry_free):
                workspace.ensure(self.reg, self.wt, self.repo, "ai/a")
                with workspace.locked_registry(self.reg) as registry:
                    registry["a"].update(created=1, opened=1)
                self.sweep()
                self.assertFalse(os.path.exists(self.wt))

    def test_keeps_a_worktree_opened_after_it_was_checked(self):
        with self.during("_remove_unused", lambda: workspace.ensure(self.reg, self.wt, self.repo, "ai/a")):
            self.sweep()
        self.assertTrue(os.path.isdir(self.wt))
        self.assertIn("a", workspace.load_registry(self.reg))

    def test_keeps_a_worktree_that_is_being_opened(self):
        with workspace._locked_path(self.wt):
            self.sweep()
        self.assertTrue(os.path.isdir(self.wt))
        self.assertEqual(self.logged, [])

    def test_keeps_work_added_after_it_was_checked(self):
        def edit():
            with open(os.path.join(self.wt, "new.txt"), "w") as f:
                f.write("x")
        with self.during("_remove_unused", edit):
            self.sweep()
        self.assertTrue(os.path.isfile(os.path.join(self.wt, "new.txt")))

    def test_open_during_a_removal_makes_it_again(self):
        opened = threading.Thread(target=workspace.ensure, args=(self.reg, self.wt, self.repo, "ai/a"))

        def start():
            opened.start()
            time.sleep(0.3)  # let it wait on the lock file that remove() unlinks
        with self.during("remove", start):
            self.sweep()
        opened.join(20)
        self.assertFalse(opened.is_alive())
        self.assertTrue(os.path.isdir(self.wt))
        self.assertGreater(workspace.load_registry(self.reg)["a"]["opened"], 1)

    def test_sync_during_a_removal_does_not_bring_the_folder_back(self):
        source = os.path.join(self.repo, ".env")
        with open(source, "w") as f:
            f.write("new")
        with workspace.locked_registry(self.reg) as registry:
            registry["a"]["copied"] = {".env": "old"}
        result = []
        syncing = threading.Thread(target=lambda: result.append(workspace.sync_registered(self.reg, self.wt)))

        def start():
            syncing.start()
            time.sleep(0.3)
            self.assertFalse(os.path.exists(os.path.join(self.wt, ".env")))
        with self.during("remove", start):
            self.sweep()
        syncing.join(20)
        self.assertEqual(result, [None])
        self.assertFalse(os.path.exists(self.wt))

    def test_sync_updates_an_unedited_copy(self):
        for folder, text in ((self.repo, "new"), (self.wt, "old")):
            with open(os.path.join(folder, ".env"), "w") as f:
                f.write(text)
        with workspace.locked_registry(self.reg) as registry:
            registry["a"]["copied"] = {".env": workspace.sha256(os.path.join(self.wt, ".env"))}
        self.assertEqual(workspace.sync_registered(self.reg, self.wt), ([".env"], []))
        self.assertIsNone(workspace.sync_registered(self.reg, self.repo))

    def test_keeps_the_entry_of_a_conversation_opened_in_another_project(self):
        other = os.path.join(os.path.dirname(os.path.dirname(self.wt)), "other", "a")

        def reopen():
            workspace.ensure(self.reg, other, self.repo, "ai/other")
        with self.during("_forget", reopen):
            self.sweep()
        self.assertEqual(workspace.load_registry(self.reg)["a"]["path"], other)

    def test_a_worktree_that_cannot_be_locked_does_not_stop_the_sweep(self):
        second = os.path.join(os.path.dirname(self.wt), "b")
        workspace.ensure(self.reg, second, self.repo, "ai/b")
        with workspace.locked_registry(self.reg) as registry:
            registry["b"].update(created=1, opened=1)
        os.unlink(workspace._lock_path(self.wt))
        os.mkdir(workspace._lock_path(self.wt))  # opening it raises IsADirectoryError
        self.sweep()
        self.assertEqual(self.logged, ["clean_failed", "cleaned"])
        self.assertTrue(os.path.isdir(self.wt))
        self.assertFalse(os.path.exists(second))

    def test_drops_missing_and_unreadable_entries(self):
        git(self.repo, "worktree", "remove", "--force", self.wt)
        with workspace.locked_registry(self.reg) as registry:
            registry["bad"] = {"created": "soon"}
            registry["worse"] = 3
        self.sweep()
        self.assertEqual(workspace.load_registry(self.reg), {})


if __name__ == "__main__":
    unittest.main()
