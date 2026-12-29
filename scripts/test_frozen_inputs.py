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
        self.assertEqual(utc_version("darwin"), "1.3.0-rc.18")
        for os_name in ("linux", "windows", "openwrt"):
            self.assertEqual(utc_version(os_name), "1.3.0-rc.18")
        with self.assertRaises(SystemExit):
            utc_version("darwin", "1.3.0-rc.17")
        with self.assertRaises(SystemExit):
            utc_version("linux", "2.0.0")
        self.assertEqual(LOCK["utcd"]["commit"], "0a2ca2a8e517639021c34f9bc228dc1aeedc1d86")
        self.assertEqual(set(LOCK["utcd"]["sha256"]), set(LOCK["utcd"]["edge_sha256"]))

    def test_shared_platform_pins(self):
        pin = LOCK["gnb_channels"]["beta"]
        self.assertEqual(pin["checkout"], LOCK["openwrt"]["gnb_checkout"])
        self.assertEqual(pin["source"], LOCK["openwrt"]["gnb_source"])
        for os_name in ("android", "ios"):
            app = LOCK[os_name]
            self.assertEqual(app["components"]["gnb_revision"], pin["source"])
            self.assertEqual(app["components"]["gnb"], pin["version"])
            self.assertEqual(app["components"]["gnb_protocol"], "1.7.0")
            self.assertNotIn("sha256", app)  # source pins, not historical signed binaries
        for field in ("sha256", "edge_sha256"):
            digests = LOCK["utcd"][field]
            self.assertEqual(set(digests), {"darwin_arm64", "darwin_amd64", "windows_amd64"})
            for digest in digests.values():
                self.assertRegex(digest, r"^[a-f0-9]{64}$")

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
        self.assertEqual(pin["version"], "1.7.1-beta")
        app = json.loads((ROOT / "app/src-tauri/tauri.conf.json").read_text())
        self.assertEqual("v" + app["version"], LOCK["product_version"])


if __name__ == "__main__":
    unittest.main()
