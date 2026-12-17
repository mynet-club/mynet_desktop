#!/usr/bin/env python3
"""PU01 cross-language contract verification for mynet_desktop packaging scripts."""

import hashlib
import tarfile
import tempfile
import json
import os
from pathlib import Path
import re
import sys

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))

import release_contract  # noqa: E402

RE_SEMVER_STRICT = re.compile(
    r"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:-([0-9A-Za-z.-]+))?$"
)
RE_BUILD_META = re.compile(r"^[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*$")
RE_PRE_IDENT = re.compile(r"^[0-9A-Za-z-]+$")
RE_LEGACY_GNB = re.compile(
    r"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.([A-Za-z][A-Za-z0-9]*)$"
)
RE_LEGACY_FOUR = re.compile(
    r"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$"
)
RE_LEGACY_TWO = re.compile(r"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$")
RE_RANGE_CLAUSE = re.compile(r"^(>=|<=|==|!=|>|<|=)(.+)$")
RE_COMMIT40 = re.compile(r"^[0-9a-f]{40}$")
RE_SHA256 = re.compile(r"^[0-9a-f]{64}$")

LOGICAL_PACKAGES = {
    "mynet-updater",
    "mynet-desktop",
    "mynet-tray",
    "luci-app-mynet",
    "mynet-agent",
    "mynet-gui",
    "gnb",
    "utc-client",
}
ALLOWED_RESTART = {
    "mynetd",
    "gnb",
    "utcd",
    "utc-edge",
    "mynet-tray",
    "mynet-desktop",
    "rpcd",
}


def loads_no_dup(raw: str):
    def hook(pairs):
        obj = {}
        for k, v in pairs:
            if k in obj:
                raise ValueError(f"Duplicate JSON key: {k}")
            obj[k] = v
        return obj

    return json.loads(raw, object_pairs_hook=hook)


def parse_version(raw: str, allow_legacy: bool = True) -> dict:
    s = raw.strip()
    if not s or "_" in s:
        raise ValueError(f"Invalid version: {raw!r}")
    if s[0] in ("v", "V"):
        s = s[1:]
        if not s or s[0] in ("v", "V"):
            raise ValueError(f"Invalid leading v: {raw!r}")
    build = ""
    if "+" in s:
        s, build = s.split("+", 1)
        if not build or not RE_BUILD_META.fullmatch(build):
            raise ValueError(f"Invalid build metadata: {raw!r}")

    for field in s.partition("-")[0].split("."):
        if field.isdigit() and int(field) > 2**63 - 1:
            raise ValueError("Core version number out of range")
    m = RE_SEMVER_STRICT.fullmatch(s)
    if m:
        pre = []
        if m.group(4) is not None:
            for part in m.group(4).split("."):
                if not part or not RE_PRE_IDENT.fullmatch(part):
                    raise ValueError(f"Invalid prerelease: {raw!r}")
                if part.isdigit() and len(part) > 1 and part.startswith("0"):
                    raise ValueError(f"Leading zero in numeric prerelease: {raw!r}")
                pre.append(part)
        return {
            "major": int(m.group(1)),
            "minor": int(m.group(2)),
            "patch": int(m.group(3)),
            "fourth": 0,
            "pre": pre,
            "build": build,
        }

    if not allow_legacy:
        raise ValueError(f"Non-strict SemVer: {raw!r}")

    m = RE_LEGACY_GNB.fullmatch(s)
    if m:
        return {
            "major": int(m.group(1)),
            "minor": int(m.group(2)),
            "patch": int(m.group(3)),
            "fourth": 0,
            "pre": [m.group(4)],
            "build": build,
        }
    m = RE_LEGACY_FOUR.fullmatch(s)
    if m:
        return {
            "major": int(m.group(1)),
            "minor": int(m.group(2)),
            "patch": int(m.group(3)),
            "fourth": int(m.group(4)),
            "pre": [],
            "build": build,
        }
    m = RE_LEGACY_TWO.fullmatch(s)
    if m:
        return {
            "major": int(m.group(1)),
            "minor": int(m.group(2)),
            "patch": 0,
            "fourth": 0,
            "pre": [],
            "build": build,
        }
    raise ValueError(f"Uncomparable version: {raw!r}")


def compare_versions(a: str, b: str) -> int:
    va, vb = parse_version(a, True), parse_version(b, True)
    for k in ("major", "minor", "patch", "fourth"):
        if va[k] != vb[k]:
            return -1 if va[k] < vb[k] else 1
    pa, pb = va["pre"], vb["pre"]
    if not pa and not pb:
        return 0
    if not pa:
        return 1
    if not pb:
        return -1
    for i in range(max(len(pa), len(pb))):
        if i >= len(pa):
            return -1
        if i >= len(pb):
            return 1
        x, y = pa[i], pb[i]
        xn, yn = x.isdigit(), y.isdigit()
        if xn and yn:
            xi, yi = (len(x), x), (len(y), y)
            if xi != yi:
                return -1 if xi < yi else 1
        elif xn and not yn:
            return -1
        elif not xn and yn:
            return 1
        elif x != y:
            return -1 if x < y else 1
    return 0


def match_range(ver: str, expr: str) -> bool:
    v = parse_version(ver, True)
    if not expr.strip():
        raise ValueError("Empty range")
    clauses = []
    has_pre_opt_in = False
    for raw_clause in expr.split(","):
        c = raw_clause.strip()
        m = RE_RANGE_CLAUSE.fullmatch(c)
        if not m:
            raise ValueError(f"Invalid range clause: {expr!r}")
        bound = parse_version(m.group(2), False)
        if bound["pre"]:
            has_pre_opt_in = True
        clauses.append((m.group(1), m.group(2)))
    if v["pre"] and not has_pre_opt_in:
        return False
    for op, b_raw in clauses:
        cmp = compare_versions(ver, b_raw)
        ok = {
            "=": cmp == 0,
            "==": cmp == 0,
            "!=": cmp != 0,
            ">": cmp > 0,
            ">=": cmp >= 0,
            "<": cmp < 0,
            "<=": cmp <= 0,
        }[op]
        if not ok:
            return False
    return True


def validate_package_manifest(raw: str) -> dict:
    doc = loads_no_dup(raw)
    if not isinstance(doc, dict):
        raise ValueError("Manifest root must be object")
    if doc.get("schema") != 2:
        raise ValueError("Unsupported schema")
    allowed_top = {
        "schema",
        "package",
        "version",
        "build_id",
        "git_commit",
        "target",
        "provides",
        "requires",
        "install",
        "files",
        "external_assets",
        "sources",
    }
    if not (allowed_top - {"external_assets", "sources"}) <= doc.keys():
        raise ValueError("Missing mandatory field")
    if not isinstance(doc["build_id"], str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{3,127}", doc["build_id"]):
        raise ValueError("Invalid build ID")
    target = doc["target"]
    if not isinstance(target, dict) or not target.get("arch") or not target.get("os"):
        raise ValueError("Invalid target")
    if target["os"] == "any" and (target["arch"] != "all" or target.get("platform_independent") is not True):
        raise ValueError("Invalid independent target")
    if set(doc.keys()) - allowed_top:
        raise ValueError("Unknown top-level field")
    if doc.get("package") not in LOGICAL_PACKAGES:
        raise ValueError("Unknown package")
    parse_version(doc["version"], False)
    if not RE_COMMIT40.fullmatch(doc.get("git_commit", "")):
        raise ValueError("Invalid git_commit")
    install = doc.get("install")
    if not isinstance(install, dict) or set(install.keys()) != {
        "restart",
        "min_updater_version",
        "reboot_required",
    }:
        raise ValueError("Invalid install directive")
    if not isinstance(install["reboot_required"], bool) or not isinstance(install["restart"], list):
        raise ValueError("Invalid install types")
    for svc in install["restart"]:
        if svc not in ALLOWED_RESTART:
            raise ValueError(f"Unknown restart service: {svc}")
    parse_version(install["min_updater_version"], False)
    files = doc.get("files")
    if not isinstance(files, dict) or not files:
        raise ValueError("files must be non-empty")
    lower_seen = set()
    for p, sha in files.items():
        if (
            not re.fullmatch(r"[A-Za-z0-9._/-]+", p)
            or p.startswith("/")
            or "\\" in p
            or p.lower() in ("manifest.json", "manifest.json.sig")
            or any(seg in ("", ".", "..") for seg in p.split("/"))
        ):
            raise ValueError(f"Unsafe path: {p}")
        lp = p.lower()
        if lp in lower_seen:
            raise ValueError(f"Case collision: {p}")
        lower_seen.add(lp)
        if not isinstance(sha, str) or not RE_SHA256.fullmatch(sha):
            raise ValueError(f"Invalid sha256 for {p}")
    return doc


def build_signing_payload(domain: str, raw: bytes) -> bytes:
    if domain == "mynet-release-file-v1":
        h = hashlib.sha256(raw).hexdigest()
        return f"mynet-release-file-v1\nsize={len(raw)}\nsha256={h}\n".encode("utf-8")
    if domain in ("mynet-pkg-manifest-v2", "mynet-index-v2", "mynet-bundle-manifest-v2"):
        return (domain + "\n").encode("utf-8") + raw
    raise ValueError(f"Unknown domain: {domain}")


def locate_ctl_spec_dir() -> Path:
    env = os.environ.get("MYNET_PU01_SPEC_DIR")
    if env:
        return Path(env)
    return SCRIPT_DIR.parent.parent / "mynet_ctl" / "docs" / "knowledge-base" / "spec"


def main() -> None:
    spec_dir = locate_ctl_spec_dir()
    fix_dir = spec_dir / "fixtures" / "package-upgrade-v2.1"
    assert (fix_dir / "version-vectors.json").is_file(), f"Missing fixtures at {fix_dir}"

    # 1. Registry vs release_contract.TARGETS alignment
    registry = loads_no_dup((spec_dir / "schemas" / "package-contracts-v2.1.json").read_text("utf-8"))
    matrix = registry["target_matrix"]["valid_combinations"]
    for plat, (arches, _archive, _inst) in release_contract.TARGETS.items():
        assert plat in matrix, f"Missing platform {plat} in target_matrix"
        for arch in arches:
            assert arch in matrix[plat], f"Missing {plat}/{arch} in target_matrix"

    # 2. Version & range vectors
    vec = loads_no_dup((fix_dir / "version-vectors.json").read_text("utf-8"))
    for c in vec["compare_cases"]:
        assert compare_versions(c["a"], c["b"]) == c["want"], f"compare failed: {c['id']}"
        assert compare_versions(c["b"], c["a"]) == -c["want"], f"antisymmetry failed: {c['id']}"
    for c in vec["invalid_versions"]:
        try:
            parse_version(c["input"], True)
            raise AssertionError(f"invalid version accepted: {c['id']}")
        except ValueError:
            pass
    for c in vec["range_cases"]:
        assert match_range(c["version"], c["range"]) == c["want"], f"range failed: {c['id']}"
    for c in vec["invalid_ranges"]:
        try:
            match_range("1.6.0", c["range"])
            raise AssertionError(f"invalid range accepted: {c['id']}")
        except ValueError:
            pass
    for c in vec["capability_cases"]:
        got = set(c["required"]).issubset(set(c["provided"]))
        assert got == c["want"], f"capability failed: {c['id']}"

    # 3. Positive & negative manifest fixtures
    for name in ("package-manifest-agent.json", "package-manifest-gui.json"):
        doc = validate_package_manifest((fix_dir / "valid" / name).read_text("utf-8"))
        assert doc["schema"] == 2
    for name in (
        "unknown-schema.json",
        "duplicate-keys.json",
        "path-traversal.json",
        "unknown-install-action.json",
        "case-collision-files.json",
        "missing-target.json", "missing-reboot.json", "windows-drive.json", "invalid-build.json", "case-alias.json",
    ):
        try:
            validate_package_manifest((fix_dir / "invalid" / name).read_text("utf-8"))
            raise AssertionError(f"invalid fixture accepted: {name}")
        except ValueError:
            pass

    # 4. Signing payload byte identity across languages
    sv = loads_no_dup((fix_dir / "signing-vectors.json").read_text("utf-8"))
    for v in sv["valid_vectors"]:
        raw = (fix_dir / v["file"]).read_bytes()
        assert len(raw) == v["raw_size"]
        assert hashlib.sha256(raw).hexdigest() == v["raw_sha256"]
        payload = build_signing_payload(v["domain"], raw)
        assert hashlib.sha256(payload).hexdigest() == v["signing_payload_sha256"]
    # Exercise the real packaging path, including preservation of signed bytes.
    with tempfile.TemporaryDirectory() as tmp:
        app = Path(tmp) / "Sample.app"
        app.mkdir()
        archive = Path(tmp) / "sample.tar.gz"
        for path in (fix_dir / "valid").iterdir():
            (app / path.name).write_bytes(path.read_bytes())
        release_contract.package(app, archive)
        with tarfile.open(archive) as packed:
            for path in (fix_dir / "valid").iterdir():
                assert packed.extractfile(f"Sample.app/{path.name}").read() == path.read_bytes()
    lv = sv["legacy_file_v1_vector"]
    assert build_signing_payload(lv["domain"], lv["raw_utf8"].encode("utf-8")).decode("utf-8") == lv["signing_payload_utf8"]

    print(
        f"✓ PU01 desktop/Python 契约一致性测试通过: "
        f"{len(vec['compare_cases'])} 版本比较 / {len(vec['invalid_versions'])} 非法版本 / "
        f"{len(vec['range_cases'])} 区间边界 / {len(sv['valid_vectors'])} 签名字节向量"
    )


if __name__ == "__main__":
    main()
