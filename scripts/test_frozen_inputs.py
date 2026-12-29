"""Offline consistency checks for the frozen main matrix."""
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
import unittest.mock

from frozen_inputs import LOCK, check_source, utc_version

ROOT = Path(__file__).resolve().parents[1]


class FrozenInputsTest(unittest.TestCase):
    def test_independent_utc_versions(self):
        self.assertEqual(utc_version("darwin"), "1.3.0-rc.17.1")
        for os_name in ("linux", "windows", "openwrt"):
            self.assertEqual(utc_version(os_name), "1.3.0-rc.17")
        with self.assertRaises(SystemExit):
            utc_version("darwin", "1.3.0-rc.17")
        with self.assertRaises(SystemExit):
            utc_version("linux", "2.0.0")
        self.assertEqual(LOCK["utcd"]["commit"], "a9d1be42385159b4ca3988a07576b555e690a81b")
        self.assertEqual(set(LOCK["utcd"]["sha256"]), set(LOCK["utcd"]["edge_sha256"]))

    def test_source_check_rejects_changes_and_wrong_commit(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            def git(*args):
                return subprocess.check_output(["git", *args], cwd=repo, text=True).strip()

            git("init", "-q")
            git("-c", "user.name=test", "-c", "user.email=test@example.invalid",
                "commit", "-qm", "fixture", "--allow-empty")
            with self.assertRaises(SystemExit):
                check_source(repo, "utcd")
            with unittest.mock.patch.dict(LOCK, {"fixture": {"commit": git("rev-parse", "HEAD")}}):
                check_source(repo, "fixture")
                (repo / "extra.go").write_text("package example")
                with self.assertRaises(SystemExit):
                    check_source(repo, "fixture")

    def test_beta_checkout_and_source_are_distinct(self):
        pin = LOCK["gnb_channels"]["beta"]
        self.assertEqual(LOCK["gnb"]["ref"], pin["checkout"])
        self.assertEqual(LOCK["gnb"]["version"], pin["version"])
        self.assertNotEqual(pin["checkout"], pin["source"])
        self.assertEqual(pin["version"], "1.7.0-beta")
        app = json.loads((ROOT / "app/src-tauri/tauri.conf.json").read_text())
        self.assertEqual("v" + app["version"], LOCK["product_version"])


if __name__ == "__main__":
    unittest.main()
