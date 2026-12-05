#!/usr/bin/env python3
import json
import tempfile
import unittest
from pathlib import Path

from ai_todo_sentry_mr import load_config


class PublishingConfigTests(unittest.TestCase):
    def test_accepts_legacy_and_routable_gitlab_tokens(self):
        project = "example/app"
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "publish.json"
            path.touch(mode=0o600)
            for token in ("example-abcdefghijklmnopqrst", "example-abcdefghijklmnopqrstuv.01.abcdefghi"):
                with self.subTest(format=token.count(".")):
                    path.write_text(json.dumps({"project": project, "token": token}))
                    self.assertEqual(load_config(path), (project, token))

            path.write_text(json.dumps({"project": project, "token": "example-abcdefghijk\nInjected: header"}))
            self.assertIsNone(load_config(path))


if __name__ == "__main__":
    unittest.main()
