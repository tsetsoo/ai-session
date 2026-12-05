#!/usr/bin/env python3
import json
import tempfile
import unittest
from pathlib import Path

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


if __name__ == "__main__":
    unittest.main()
