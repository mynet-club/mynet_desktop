"""Bind the Beta build output to its inputs before installer staging.

This records local build provenance. It does not authenticate third-party files.
"""
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys


def revision(repo):
    def git(*args):
        return subprocess.check_output(["git", "-C", repo, *args], text=True).strip()
    if git("status", "--porcelain", "--untracked-files=normal"):
        raise ValueError(f"Use an isolated clean checkout: {repo}")
    return git("rev-parse", "HEAD")


def record(directory, platform, arch, source, agent, gui):
    if not re.fullmatch("[0-9a-f]{40}", source):
        raise ValueError("Missing full GNB source revision")
    ext = ".exe" if platform == "windows" else ""
    hashes = {}
    for name in ("gnb", "gnb_ctl", "gnb_es", "gnb_crypto"):
        path = directory / (name + ext)
        if path.is_symlink() or not path.is_file() or not path.stat().st_size:
            raise ValueError(f"Invalid GNB input: {path}")
        hashes[path.name] = hashlib.sha256(path.read_bytes()).hexdigest()
    return dict(schema=1, platform=platform, arch=arch, source=source,
                agent=revision(agent), gui=revision(gui), sha256=hashes)


def main(mode, directory, *args):
    root = Path(directory)
    path = root / ".gnb-build.json"
    expected = record(root, *args)
    if mode == "write":
        with path.open("x") as out:
            json.dump(expected, out, sort_keys=True)
    elif mode != "verify" or json.loads(path.read_text()) != expected:
        raise ValueError("Beta GNB inputs differ from the local build record")


if __name__ == "__main__":
    main(*sys.argv[1:])
