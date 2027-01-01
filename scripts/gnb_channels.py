"""Resolve the Desktop v2 matrix independently of the historical installer lock."""
import json
import os
from pathlib import Path
import re
import subprocess

LOCK = Path(__file__).resolve().parents[1] / "release-lock.json"


def resolve(workspace, channel, requested, plan, *, pins=None):
    if pins is None:
        pins = json.loads(LOCK.read_text())["gnb_channels"]
    if channel != "beta" or set(pins) != {"beta"}:
        raise SystemExit(f"GNB {channel} requires an active pin; only public beta is enabled")
    pin = pins[channel]
    version, source = pin["version"], pin["source"]
    if not all(re.fullmatch("[0-9a-f]{40}", pin[k]) for k in ("checkout", "source")):
        raise SystemExit("GNB checkout and source require full commit IDs")
    # Match the exact release pairs accepted by package-release-v2.check_public_beta.
    approved = {
        "1.7.0-beta-rc.2": ("79865671550522ca7d29cdda3c60c3098207924a", "ad853e98f7b28eeff2dc7707d35869ce17aef383"),
        "1.7.0-beta-rc.3": ("657942cda18466daf0eb1a93af47d28cd2bc374a", "4626e8ae702ceaecd11e17d23dda8180eccdb877"),
        "1.7.0-beta-rc.4": ("45b3607510540cc704ef288d38c0e8452133ccc0", "c92422874fac6d0087640e836042dbce90ed516d"),
        "1.7.0-beta-rc.5": ("f52186e2110581038d11ade38cc573f45bce9bf0", "1dd0a257834eb6c027b931f35a4feaf855147553"),
    }
    if (pin.get("scope") != "public-beta" or pin.get("repo") != "mynet_gnb_main"
            or approved.get(version) != (pin["checkout"], source)):
        raise SystemExit("Unapproved public beta GNB checkout or source")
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
    for key, expected in (("release_source_commit", source), ("publish", "public-beta"),
                          ("src_version", version)):
        if read("sh", "scripts/release-sources.sh", "require", channel, key) != expected:
            raise SystemExit(f"GNB {channel} lock mismatch: {key}")
    if read("git", "show", f"{source}:version") != version:
        raise SystemExit("GNB source version mismatch")
    read("sh", "scripts/release-sources.sh", "verify", channel, "v" + version)
    return repo, version, source

if __name__ == "__main__":
    import contextlib
    import sys

    with contextlib.redirect_stdout(sys.stderr):
        _, version, source = resolve(LOCK.parent.parent, sys.argv[1], sys.argv[2], False)
    print(version, source)
