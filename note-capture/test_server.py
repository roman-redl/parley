import os
import tempfile
import unittest
import uuid
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from pathlib import Path
from threading import Barrier, local
from unittest.mock import patch

import server


class CaptureTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.source = root / "source"
        self.source.mkdir()
        self.remote = root / "remote"
        identity = patch.dict(os.environ, {
            "GIT_AUTHOR_NAME": "Capture Test",
            "GIT_AUTHOR_EMAIL": "capture@example.test",
            "GIT_COMMITTER_NAME": "Capture Test",
            "GIT_COMMITTER_EMAIL": "capture@example.test",
            "NOTE_CAPTURE_TEST_REMOTE": str(self.remote),
        })
        identity.start()
        self.addCleanup(identity.stop)
        server.git("init", "--bare", str(self.remote), cwd=root)
        server.git("init", "--initial-branch=main", cwd=self.source)
        (self.source / "inbox.md").write_bytes(b"---\r\ntest: true\r\n---\r\nold\r\n")
        server.git("add", "inbox.md", cwd=self.source)
        server.git("commit", "-qm", "initial", cwd=self.source)
        server.git("remote", "add", "origin", str(self.remote), cwd=self.source)
        server.git("push", "-u", "origin", "main", cwd=self.source)
        self.initial = self.read("inbox.md")

    def read(self, path):
        return server.git("show", f"main:{path}", cwd=self.remote).stdout

    def capture(self, text, request_id=None):
        return server.capture(
            self.source, "inbox.md", "transcripts", datetime(2026, 12, 18, 9, 8),
            request_id or str(uuid.uuid4()), text, test=True,
        )

    def test_inbox_and_repeated_delivery(self):
        request_id = str(uuid.uuid4())
        text = "  first\nsecond — для блога  "
        self.assertEqual(self.capture(text, request_id), "Записано")
        self.assertEqual(self.capture("different payload, same delivery", request_id), "Записано")
        expected = ("---\r\ntest: true\r\n---\r\n"
                    "  first\nsecond — для блога  \r\n18.12.2026 09:08\r\n\r\nold\r\n")
        self.assertEqual(self.read("inbox.md"), expected.encode())
        self.assertEqual((self.source / "inbox.md").read_bytes(), self.initial)
        self.assertEqual(server.git_line("status", "--porcelain", cwd=self.source), "")
        self.assertEqual(server.git_line("rev-list", "--count", "main", cwd=self.remote), "2")

    def test_blog_boundaries_and_same_minute_names(self):
        self.assertEqual(self.capture("Для блога\r\nfirst\r\nsecond"), "Записано: 2026-12-18 09-08")
        self.assertEqual(self.capture("A thought... Это в блог"), "Записано: 2026-12-18 09-08 2")
        properties = b"---\ncreated: 2026-12-18\nmodified:\n---\n"
        stem = "transcripts/2026-12-18 09-08"
        self.assertEqual(self.read(stem + ".md"), properties + b"first\r\nsecond")
        self.assertEqual(self.read(stem + " 2.md"), properties + b"A thought...")

    def test_wrong_test_remote_is_rejected(self):
        with patch.dict(os.environ, {"NOTE_CAPTURE_TEST_REMOTE": "/somewhere-else"}):
            with self.assertRaisesRegex(server.CaptureError, "Тестовая запись"):
                self.capture("must not be written")
        self.assertEqual(self.read("inbox.md"), self.initial)

    def test_concurrent_updates_are_reapplied(self):
        barrier = Barrier(2)
        thread = local()
        original_git = server.git

        def simultaneous_push(*args, **options):
            if args[0] == "push" and not getattr(thread, "pushed", False):
                thread.pushed = True
                barrier.wait(timeout=15)
            return original_git(*args, **options)

        with patch.object(server, "git", simultaneous_push), ThreadPoolExecutor(2) as executor:
            replies = list(executor.map(self.capture, ["thread one", "thread two"]))
        self.assertEqual(replies, ["Записано", "Записано"])
        contents = self.read("inbox.md")
        self.assertEqual(contents.count(b"thread one"), 1)
        self.assertEqual(contents.count(b"thread two"), 1)
        self.assertTrue(contents.endswith(b"old\r\n"))


if __name__ == "__main__":
    unittest.main()
