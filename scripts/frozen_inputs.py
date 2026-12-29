"""Resolve independent UTC versions and check the source pins before packaging."""
import json
from pathlib import Path
import subprocess

LOCK = json.loads(Path(__file__).resolve().parents[1].joinpath("release-lock.json").read_text())


def utc_version(os_name, requested=""):
    utc = LOCK["utcd"]
    version = utc["platform_versions"].get(os_name, utc["version"])
    if requested and requested.removeprefix("v") != version:
        raise SystemExit(f"UTC {os_name} requires {version}, got {requested}")
    return version


def check_source(repo, key):
    expected = LOCK[key]["commit"]

    def git(*args):
        return subprocess.check_output(["git", *args], cwd=repo, text=True).strip()

    if git("rev-parse", "HEAD") != expected or git("status", "--porcelain"):
        raise SystemExit(f"{repo} requires clean checkout {expected}")
    if key == "xfer":
        import tomllib
        with (repo / "Cargo.toml").open("rb") as stream:
            version = tomllib.load(stream)["workspace"]["package"]["version"]
        if version != LOCK[key]["version"]:
            raise SystemExit(f"Xfer {version} differs from the frozen component version")


if __name__ == "__main__":
    import sys
    key, repo = sys.argv[1:]
    check_source(Path(repo), key)
