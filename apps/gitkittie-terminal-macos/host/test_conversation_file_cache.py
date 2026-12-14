import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

import terminal_host


class ConversationFileCacheTests(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.addCleanup(self.folder.cleanup)
        self.transcript = Path(self.folder.name) / "t.jsonl"
        self.transcript.write_text("{}\n")
        self.locate = mock.Mock(return_value=self.transcript)
        self.host = types.SimpleNamespace(CONVERSATION_FILE_TTL=15.0, _locate_conversation_file=self.locate)
        self.session = types.SimpleNamespace(socket="default", id="$1", agent_name="claude", codex_conversation=None)

    def find(self, report=""):
        return terminal_host.Host.conversation_file(self.host, self.session, "42", "/dev/ttys001", report, "/work")

    def test_a_found_transcript_is_remembered(self):
        self.assertEqual(self.find(), self.transcript)
        self.assertEqual(self.find(), self.transcript)
        self.assertEqual(self.locate.call_count, 1)

    def test_a_new_report_looks_again(self):
        self.find()
        self.find(report='{"transcript_path": "/other"}')
        self.assertEqual(self.locate.call_count, 2)

    def test_a_vanished_transcript_looks_again(self):
        self.find()
        self.transcript.unlink()
        self.locate.return_value = None
        self.assertIsNone(self.find())
        self.assertEqual(self.locate.call_count, 2)

    def test_it_expires(self):
        with mock.patch.object(terminal_host.time, "monotonic", side_effect=[100.0, 200.0]):
            self.find()
            self.find()
        self.assertEqual(self.locate.call_count, 2)

    def test_nothing_found_is_not_remembered(self):
        self.locate.return_value = None
        self.find()
        self.find()
        self.assertEqual(self.locate.call_count, 2)


if __name__ == "__main__":
    unittest.main()
