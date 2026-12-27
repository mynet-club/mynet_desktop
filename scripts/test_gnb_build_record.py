import subprocess
import tempfile
import unittest
from pathlib import Path
from gnb_build_record import main


class RecordTest(unittest.TestCase):
    def test_staging(self):
        for os in ("darwin", "windows", "linux"):
            with self.subTest(os=os), tempfile.TemporaryDirectory() as temp:
                root = Path(temp)
                repo = root / "repo"
                subprocess.run(["git", "init", "-q", repo], check=True)
                subprocess.run(["git", "-C", repo, "-c", "user.name=test", "-c",
                                "user.email=test@example.org", "commit", "-q",
                                "--allow-empty", "-m", "fixture"], check=True)
                for name in ("gnb", "gnb_ctl", "gnb_es", "gnb_crypto"):
                    path = root / (name + (".exe" if os == "windows" else ""))
                    path.write_bytes(b"fixture")
                args = [root, os, "amd64", "a"*40, repo, repo]
                self.assertRaises(FileNotFoundError, main, "verify", *args)
                main("write", *args)
                main("verify", *args)
                for index, changed in [(2, "arm64"), (3, "b"*40)]:
                    other = args.copy()
                    other[index] = changed
                    self.assertRaises(ValueError, main, "verify", *other)
                dirty = repo / "local.go"
                dirty.touch()
                self.assertRaises(ValueError, main, "verify", *args)
                dirty.unlink()
                path.write_bytes(b"old build")
                self.assertRaises(ValueError, main, "verify", *args)


if __name__ == "__main__":
    unittest.main()
