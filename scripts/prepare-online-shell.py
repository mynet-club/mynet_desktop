"""Export the pinned Desktop source with its independently ordered shell version."""
import argparse
import json
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1]


def prepare(out):
    native = json.loads((ROOT / "release-lock.json").read_bytes())
    online = json.loads((ROOT / "releases/online-beta2/release-lock.json").read_bytes())
    for key in ("desktop", "tray"):
        expected = dict(native[key], delivery="online_shell", version=native[key]["version"] + ".1")
        if online[key] != expected:
            raise SystemExit("Unexpected online shell input: " + key)
    old, new = native["desktop"]["version"], online["desktop"]["version"]
    src = online["desktop"]["commit"]
    out.mkdir(parents=True, exist_ok=False)
    # Only materialize tracked app files, never local build output or uncommitted edits.
    subprocess.run(["git", "archive", "--format=tar", src, "app", "assets"], cwd=ROOT,
                   stdout=(out / "source.tar").open("wb"), check=True)
    subprocess.run(["tar", "-xf", "source.tar"], cwd=out, check=True)
    (out / "source.tar").unlink()
    for name in ("Cargo.toml", "Cargo.lock", "tauri.conf.json"):
        path = out / "app/src-tauri" / name
        text = path.read_text()
        field = '"version": ' if name.endswith(".json") else "version = "
        marker = field + json.dumps(old)
        if text.count(marker) != 1:
            raise SystemExit("Unexpected version field in " + name)
        path.write_text(text.replace(marker, field + json.dumps(new)))
    print(new)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    prepare(parser.parse_args().output)
