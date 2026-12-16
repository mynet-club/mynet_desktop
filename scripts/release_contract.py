"""Offline checks shared by the CTL and GitHub publish steps."""
import hashlib
import json
from pathlib import Path
import re
import sys
import tarfile
import gzip
import zipfile


def require(valid, message):
    if not valid:
        raise SystemExit(message)


def digest(path):
    with path.open("rb") as stream:
        h = hashlib.sha256()
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            h.update(chunk)
        return h.hexdigest()


# Public installer/archive matrix. Tauri updater payloads live under updater/.
TARGETS = {
    "darwin": (("arm64",), "tgz", "pkg"),
    "windows": (("amd64",), "zip", "exe"),
    "linux": (("amd64", "arm64"), "tgz", None),
}


def validate_stage(stage, version, target="all", completeness="exact"):
    require(re.fullmatch(r"v[0-9]+[.][0-9]+[.][0-9]+(?:-[A-Za-z0-9.-]+)?", version),
            "Invalid release version: " + version)
    require(target == "all" or target in TARGETS, "Unknown target: " + target)
    expected = set()
    for platform, (arches, archive, installer) in TARGETS.items():
        if target not in ("all", platform):
            continue
        for arch in arches:
            suffix = f"{platform}_{arch}_{version}"
            for product in ("mynet-cli", "mynet-lite"):
                expected.add(f"{product}_{suffix}.{archive}")
            if installer:
                for product in ("mynet-lite", "mynet"):
                    expected.add(f"{product}_{suffix}.{installer}")
    actual = set()
    for pattern in ("mynet_*", "mynet-lite_*", "mynet-cli_*"):
        for path in Path(stage).glob(pattern):
            require(path.is_file() and path.stat().st_size > 0, "Empty or invalid artifact: " + path.name)
            actual.add(path.name)
    require(actual, "No MyNet release artifacts")
    require(not actual - expected, "Unexpected artifacts: " + ", ".join(sorted(actual - expected)))
    if completeness == "exact":
        require(not expected - actual, "Missing artifacts: " + ", ".join(sorted(expected - actual)))


def query(body, code, product, version, filename, channel, signature, updater, updater_sig):
    doc = json.loads(Path(body).read_text())
    require(isinstance(doc, dict), "Invalid CTL response")
    if code == "404":
        require(doc.get("message") == "No releases found for product: " + product,
                "Unrecognized CTL 404")
        return "ABSENT"
    require(code == "200" and doc.get("project") == product and
            isinstance(doc.get("versions"), dict), "Invalid CTL manifest")
    if version not in doc["versions"]:
        return "ABSENT"
    entry = doc["versions"][version]
    require(entry["channel"] == channel and isinstance(entry["checksums"], dict)
            and isinstance(entry["artifacts"], list) and entry["artifacts"],
            "Invalid CTL version or channel")
    artifacts = {a["file"]: a for a in entry["artifacts"]}
    require(len(artifacts) == len(entry["artifacts"]) and
            artifacts.keys() == entry["checksums"].keys(), "Inconsistent CTL file set")
    for name, item in artifacts.items():
        require(re.fullmatch("[0-9a-f]{64}", item["sha256"]) and
                item["sha256"] == entry["checksums"][name] and
                item.get("channel", entry["channel"]) == channel, "Invalid artifact metadata")
    if filename not in artifacts:
        return "ABSENT"
    item = artifacts[filename]
    require(item["signature"] == signature, "CTL signature mismatch")
    if updater:
        require(item["updater_sha256"] == digest(Path(updater)) and
                item["updater_signature"] == updater_sig, "CTL updater mismatch")
    return "PRESENT\t" + item["sha256"]


def package(source, out):
    src = Path(source)
    dst = Path(out)
    dst.parent.mkdir(exist_ok=True)
    if src.is_dir() and src.suffix == ".app":
        def normalize(info):
            info.uid = info.gid = info.mtime = 0
            info.uname = info.gname = ""
            return info
        with dst.open("wb") as stream, gzip.GzipFile(filename="", fileobj=stream,
                mode="wb", mtime=0) as gz, tarfile.open(fileobj=gz, mode="w") as archive:
            archive.add(src, arcname=src.name, filter=normalize)
    else:
        require(src.is_file() and src.suffix == ".exe", "Missing updater source")
        with zipfile.ZipFile(dst, "w") as archive:
            archive.writestr(zipfile.ZipInfo(src.name), src.read_bytes(), zipfile.ZIP_DEFLATED)


def github(stage, channel, assets):
    root = Path(stage)
    files = {
        p.name: p
        for pattern in ("mynet_*", "mynet-lite_*", "mynet-cli_*")
        for p in root.glob(pattern)
        if p.is_file()
    }
    confirmed = {}
    for line in (root / "ctl_confirmed.tsv").read_text().splitlines():
        name, sha, sig, ch = line.split("\t")
        require(name in files and name not in confirmed and ch == channel and
                sha == digest(files[name]), "CTL confirmation mismatch: " + name)
        confirmed[name] = sig
    require(files and files.keys() == confirmed.keys(), "Incomplete CTL confirmation")
    manifest_files = {}
    for extra in ("release-manifest.json", "release-manifest.json.sig"):
        p = root / extra
        if p.is_file():
            manifest_files[extra] = p
    require(len(manifest_files) in (0, 2), "release-manifest.json and release-manifest.json.sig must be paired")
    expected_checksums = {name: digest(path) for name, path in files.items()} | {
        "signatures.txt": digest(root / "signatures.txt"),
        **{name: digest(path) for name, path in manifest_files.items()},
    }
    for manifest, expected in [
        ("signatures.txt", confirmed),
        ("checksums.txt", expected_checksums),
    ]:
        rows = [line.split() for line in (root / manifest).read_text().splitlines()]
        require(len(rows) == len(expected) and {n: v for v, n in rows} == expected,
                "Inconsistent " + manifest)
        files[manifest] = root / manifest
    files.update(manifest_files)
    remote = json.loads(Path(assets).read_text())
    seen = set()
    for asset in remote:
        name = asset["name"]
        require(name in files and name not in seen and
                asset["digest"] == "sha256:" + digest(files[name]),
                "Unknown or conflicting GitHub asset: " + name)
        seen.add(name)
    for name in sorted(files.keys() - seen):
        print(files[name])


if __name__ == "__main__":
    action, *args = sys.argv[1:]
    if action == "stage":
        validate_stage(*args)
    elif action == "query":
        print(query(*args) + "\t" + args[5])
    elif action == "package":
        package(*args)
    elif action == "github":
        github(*args)
    else:
        raise SystemExit("Unknown operation")
