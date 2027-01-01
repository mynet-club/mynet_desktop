"""Emit a detached inventory for signed files from one frozen multi-repo release."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1]


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT, text=True).strip()


def digest(path):
    with path.open("rb") as stream:
        h = hashlib.sha256()
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            h.update(chunk)
        return h.hexdigest()


def inventory(repo, files):
    # Build from a clean checkout. Never derive ordering from Git or the digest.
    if git("status", "--porcelain", "--untracked-files=no"):
        raise SystemExit("Tracked changes in release checkout")
    commit = git("rev-parse", "HEAD")
    native = ROOT / "release-lock.json"
    lock = json.loads(native.read_bytes())
    # The anchor predates stamping. HEAD identifies the final, stamped inputs.
    anchor = lock["build_anchor"]
    if len(anchor) != 40 or git("rev-parse", "--verify", anchor + "^{commit}") != anchor:
        raise SystemExit("Invalid MyNet build anchor")
    git("merge-base", "--is-ancestor", anchor, commit)
    if json.loads(git("show", anchor + ":release-lock.json"))["product_version"] != lock["product_version"]:
        raise SystemExit("Build anchor belongs to a different product version")
    candidates = [p for p in (ROOT / "releases").glob("online-*/release-lock.json")
                  if json.loads(p.read_bytes()).get("product_version") == lock["product_version"]]
    if len(candidates) != 1:
        raise SystemExit("Expected one matching online release lock")
    online = candidates[0]
    overlay = json.loads(online.read_bytes())
    for key in ("desktop", "tray"):
        expected = dict(lock[key], delivery="online_shell", version=lock[key]["version"] + "+online.1")
        if overlay.get(key) != expected:
            raise SystemExit("Unexpected online shell: " + key)
        overlay[key] = lock[key]
    if overlay != lock:
        raise SystemExit("Native and online inputs differ")
    hashes = {}
    for name in files:
        path = (repo / name).resolve(strict=True)
        key = path.relative_to(repo).as_posix()
        if key in hashes or not path.is_file():
            raise SystemExit("Invalid or duplicate artifact: " + key)
        hashes[key] = digest(path)
    return dict(product=lock["display_name"], version=lock["product_version"],
                build=anchor[:8], build_anchor=anchor, release_commit=commit,
                locks={str(p.relative_to(ROOT)): digest(p)
                for p in (native, online)}, sha256=hashes)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("files", nargs="+", help="paths relative to directory")
    args = parser.parse_args()
    print(json.dumps(inventory(args.directory.resolve(), args.files), indent=2, sort_keys=True))
