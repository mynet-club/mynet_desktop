"""Resolve the Desktop v2 matrix independently of the historical installer lock."""
import json
import os
from pathlib import Path
import re
import subprocess

LOCK = Path(__file__).resolve().parents[1] / "release-lock.json"


def resolve(workspace, channel, requested, plan):
    pins = json.loads(LOCK.read_text())["gnb_channels"]
    if channel not in ("beta", "stable"):
        raise SystemExit(f"Unsupported GNB channel: {channel}")
    pin = pins[channel]
    version, source = pin["version"], pin["source"]
    if not all(re.fullmatch("[0-9a-f]{40}", pin[k]) for k in ("checkout", "source")):
        raise SystemExit("GNB checkout and source require full commit IDs")
    if requested and requested.removeprefix("v") != version:
        raise SystemExit(f"GNB {channel} requires {version}, got {requested}")
    override = os.environ.get("MYNET_GNB_ROOT")
    repo = Path(override or workspace / pin["repo"]).resolve()
    print(f"GNB {channel} {version} source={source} checkout={pin['checkout']} root={repo}", flush=True)
    # A plan can be inspected before provisioning the build workspace.
    if plan and not override and not repo.exists():
        print("GNB plan only: checkout absent, source not verified")
        return repo, version, source

    def read(*args):
        return subprocess.check_output(args, cwd=repo, text=True).strip()

    if not (repo / ".git").exists() or read("git", "rev-parse", "HEAD") != pin["checkout"]:
        raise SystemExit(f"GNB {channel} requires checkout {pin['checkout']} in {repo}")
    if read("git", "status", "--porcelain", "--untracked-files=no"):
        raise SystemExit(f"GNB checkout has pending changes: {repo}")
    for key, expected in (("release_source_commit", source), ("publish", "internal"),
                          ("src_version", version.removesuffix("-beta"))):
        if read("sh", "scripts/release-sources.sh", "require", channel, key) != expected:
            raise SystemExit(f"GNB {channel} lock mismatch: {key}")
    if read("git", "show", f"{source}:version") != version.removesuffix("-beta"):
        raise SystemExit("GNB source version mismatch")
    if channel == "stable":
        read("sh", "scripts/release-sources.sh", "verify", channel, "v" + version)
    return repo, version, source
