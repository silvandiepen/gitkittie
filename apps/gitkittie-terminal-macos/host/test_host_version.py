"""The version a host reports to the client's device info."""

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import host_version

HOST = Path(host_version.__file__).resolve().parent


class VersionReportTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="gkt-version-")
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()

    def test_the_committed_version_file_matches_project_yml(self):
        stored = json.loads((HOST / host_version.VERSION_FILE).read_text())
        self.assertEqual(stored, host_version.project_versions(),
                         "run `python3 host/host_version.py --write` after changing the version in project.yml")

    def test_write_reads_project_yml(self):
        project = self.root / "project.yml"
        project.write_text('settings:\n  base:\n    MARKETING_VERSION: "1.2.3"\n    CURRENT_PROJECT_VERSION: "45"\n')
        path = host_version.write(self.root, project)
        self.assertEqual(json.loads(path.read_text()), {"version": "1.2.3", "build": "45"})
        project.write_text("settings: {}\n")
        with self.assertRaises(ValueError):
            host_version.project_versions(project)

    def test_a_host_without_a_version_file_reports_none_but_its_protocol(self):
        record = host_version.report(self.root)
        self.assertEqual((record["version"], record["build"], record["protocol"]), (None, None, host_version.PROTOCOL))

    def test_unusable_version_values_are_dropped(self):
        (self.root / "version.json").write_text(json.dumps({"version": "1.0\nx", "build": 7}))
        record = host_version.report(self.root)
        self.assertEqual((record["version"], record["build"]), (None, None))
        (self.root / "version.json").write_text("[1]")
        self.assertIsNone(host_version.report(self.root)["version"])

    def test_a_git_checkout_reports_its_last_commit_for_the_folder(self):
        host = self.root / "host"
        host.mkdir()
        (host / "version.json").write_text(json.dumps({"version": "0.1.0", "build": "30"}))
        git = ["git", "-c", "user.name=t", "-c", "user.email=t@example.com", "-C", str(self.root)]
        subprocess.run([*git, "init", "-q"], check=True)
        subprocess.run([*git, "add", "."], check=True)
        subprocess.run([*git, "commit", "-q", "-m", "x"], check=True)
        record = host_version.report(host)
        self.assertRegex(record["commit"], r"^[0-9a-f]{4,}$")
        self.assertGreater(record["committed_at"], 1_700_000_000)
        self.assertEqual((record["version"], record["build"]), ("0.1.0", "30"))

    def test_outside_a_checkout_there_is_no_commit(self):
        (self.root / "version.json").write_text(json.dumps({"version": "0.1.0", "build": "30"}))
        record = host_version.report(self.root)
        self.assertEqual((record["commit"], record["committed_at"]), (None, None))

    def test_the_bundled_helper_never_reports_a_commit(self):
        with patch.object(sys, "_MEIPASS", str(HOST), create=True):
            record = host_version.report()
        self.assertIsNone(record["commit"])
        self.assertEqual(record["version"], host_version.project_versions()["version"])


if __name__ == "__main__":
    unittest.main()
