#!/usr/bin/env python3
"""Schema 2 release-lock validator and release-manifest.json generator."""

import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys


SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
COMMIT40_RE = re.compile(r"^[0-9a-f]{40}$")
VERSION_RE = re.compile(r"^v[0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9.-]+)?$")


def fail(msg: str) -> None:
    print(f"✗ {msg}", file=sys.stderr)
    raise SystemExit(1)


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def compute_gui_tree_sha256(gui_dist_dir: Path) -> str:
    """Matches mynet_agent/scripts/build-sources.sh: sha256sum of sorted relative paths, hashed again."""
    if not gui_dist_dir.is_dir():
        fail(f"GUI dist directory not found: {gui_dist_dir}")
    entries = []
    for root, _, files in os.walk(gui_dist_dir):
        for name in files:
            full = Path(root) / name
            if not full.is_file():
                continue
            rel = full.relative_to(gui_dist_dir).as_posix()
            entries.append((rel, sha256_file(full)))
    if not entries:
        fail(f"GUI dist directory is empty: {gui_dist_dir}")
    # LC_ALL=C byte-order sort by relative path
    entries.sort(key=lambda item: item[0].encode("utf-8"))
    manifest_text = "".join(f"{digest}  ./{rel}\n" for rel, digest in entries)
    return hashlib.sha256(manifest_text.encode("utf-8")).hexdigest()


def git_head(repo_dir: Path) -> str:
    res = subprocess.run(
        ["git", "-C", str(repo_dir), "rev-parse", "HEAD"],
        capture_output=True,
        text=True,
        check=False,
    )
    if res.returncode != 0:
        fail(f"Cannot read git HEAD in {repo_dir}: {res.stderr.strip()}")
    return res.stdout.strip()


def load_lock(lock_path: Path) -> dict:
    if not lock_path.is_file():
        fail(f"release-lock.json not found: {lock_path}")
    try:
        doc = json.loads(lock_path.read_text(encoding="utf-8"))
    except Exception as exc:
        fail(f"Invalid JSON in {lock_path}: {exc}")
    if not isinstance(doc, dict) or doc.get("schema") != 2:
        fail("release-lock.json must have schema == 2")

    prod_ver = doc.get("product_version", "")
    if not isinstance(prod_ver, str) or not VERSION_RE.fullmatch(prod_ver):
        fail(f"release-lock.json invalid product_version: {prod_ver!r}")

    for key in ("agent", "gui"):
        commit = (doc.get(key) or {}).get("commit", "")
        if not isinstance(commit, str) or not COMMIT40_RE.fullmatch(commit):
            fail(f"release-lock.json {key}.commit must be 40-hex SHA, got: {commit!r}")

    gnb = doc.get("gnb") or {}
    if not isinstance(gnb.get("version"), str) or not gnb["version"]:
        fail("release-lock.json gnb.version missing")
    gnb_ref = gnb.get("ref", "")
    if not isinstance(gnb_ref, str) or not COMMIT40_RE.fullmatch(gnb_ref):
        fail(f"release-lock.json gnb.ref must be 40-hex SHA, got: {gnb_ref!r}")
    if gnb.get("commit") and not gnb_ref.startswith(str(gnb["commit"])):
        fail(f"release-lock.json gnb.commit ({gnb['commit']}) does not match gnb.ref ({gnb_ref})")

    beta = doc.get("gnb_channels", {}).get("beta")
    if beta and (gnb_ref != beta.get("checkout") or gnb["version"] != beta.get("version")
                 or not COMMIT40_RE.fullmatch(beta.get("source", ""))):
        fail("GNB beta pin does not match the Desktop lock")

    if beta:
        for key in ("agent", "desktop", "tray", "updater", "gui", "utcd", "xfer"):
            component = doc.get(key, {}).get("version")
            if not isinstance(component, str) or not VERSION_RE.fullmatch("v" + component):
                fail(f"release-lock.json {key}.version invalid")
            if key in ("agent", "desktop", "tray") and "v" + component != prod_ver:
                fail(f"{key} must use the native product version")
        if not COMMIT40_RE.fullmatch(doc["xfer"].get("commit", "")):
            fail("Invalid Xfer source pin")
        ow = doc.get("openwrt", {})
        if (not VERSION_RE.fullmatch("v" + ow.get("luci_version", ""))
                or not isinstance(ow.get("pkg_release"), int) or ow["pkg_release"] < 1000):
            fail("Invalid native LuCI version or revision")
    utcd = doc.get("utcd") or {}
    utcd_commit = utcd.get("commit", "")
    if not isinstance(utcd_commit, str) or not COMMIT40_RE.fullmatch(utcd_commit):
        fail(f"release-lock.json utcd.commit must be 40-hex SHA, got: {utcd_commit!r}")
    utcd_shas = utcd.get("sha256") or {}
    if not isinstance(utcd_shas, dict) or not utcd_shas:
        fail("release-lock.json utcd.sha256 missing")
    for plat, digest in utcd_shas.items():
        if not isinstance(digest, str) or not SHA256_RE.fullmatch(digest):
            fail(f"release-lock.json utcd.sha256.{plat} invalid: {digest!r}")

    kb = doc.get("tips_kb") or {}
    if not isinstance(kb.get("version"), str) or not kb["version"].startswith("v"):
        fail(f"release-lock.json tips_kb.version invalid: {kb.get('version')!r}")
    if not isinstance(kb.get("sha256"), str) or not SHA256_RE.fullmatch(kb["sha256"]):
        fail(f"release-lock.json tips_kb.sha256 invalid: {kb.get('sha256')!r}")

    return doc


def cmd_verify_lock(args: argparse.Namespace) -> None:
    lock = load_lock(Path(args.lock))

    if args.version and not args.allow_version_mismatch:
        if lock["product_version"] != args.version:
            fail(
                f"release-lock.json product_version ({lock['product_version']}) != target version ({args.version})"
            )

    repo_checks = [
        ("agent", args.agent_dir, lock["agent"]["commit"]),
        ("gui", args.gui_dir, lock["gui"]["commit"]),
        ("gnb", args.gnb_dir, lock["gnb"]["ref"]),
    ]
    for name, repo_dir, expected_commit in repo_checks:
        if not repo_dir:
            continue
        actual = git_head(Path(repo_dir))
        if actual != expected_commit:
            fail(f"{name} HEAD ({actual}) != release-lock.json ({expected_commit})")

    if args.tips_kb_file:
        kb_path = Path(args.tips_kb_file)
        if not kb_path.is_file():
            fail(f"tips-kb file not found: {kb_path}")
        actual_sha = sha256_file(kb_path)
        if actual_sha != lock["tips_kb"]["sha256"]:
            fail(f"tips-kb sha256 ({actual_sha}) != release-lock.json ({lock['tips_kb']['sha256']})")
        kb_doc = json.loads(kb_path.read_text(encoding="utf-8"))
        actual_ver = kb_doc.get("version", "")
        if actual_ver != lock["tips_kb"]["version"]:
            fail(f"tips-kb version ({actual_ver}) != release-lock.json ({lock['tips_kb']['version']})")

    print(f"✓ release-lock.json schema 2 校验通过 ({lock['product_version']})")


def cmd_generate(args: argparse.Namespace) -> None:
    lock = load_lock(Path(args.lock))
    version = args.version
    if not VERSION_RE.fullmatch(version):
        fail(f"Invalid version: {version}")
    if args.channel not in ("stable", "beta", "dev"):
        fail(f"Invalid channel: {args.channel}")
    if "-" in version and args.channel == "stable":
        fail(f"Prerelease {version} cannot use stable channel")

    semver = version.lstrip("v")
    stage = Path(args.stage)
    agent_dist = Path(args.agent_dist) if args.agent_dist else None
    gnb_dir = Path(args.gnb_dir) if args.gnb_dir else None
    utc_root = Path(args.utc_root) if args.utc_root else None

    desktop_commit = args.desktop_commit or (git_head(Path(args.desktop_dir)) if args.desktop_dir else "0" * 40)
    agent_commit = args.agent_commit or (git_head(Path(args.agent_dir)) if args.agent_dir else lock["agent"]["commit"])
    gui_commit = args.gui_commit or (git_head(Path(args.gui_dir)) if args.gui_dir else lock["gui"]["commit"])
    gnb_commit = args.gnb_commit or (git_head(Path(args.gnb_dir)) if args.gnb_dir else lock["gnb"]["ref"])
    beta = lock.get("gnb_channels", {}).get("beta")
    if args.channel == "beta" and beta:
        if gnb_commit != beta["checkout"] or lock["gnb"]["version"] != beta["version"]:
            fail("GNB beta checkout or version mismatch")
        gnb_commit = beta["source"]
    if beta and (version != lock["product_version"] or agent_commit != lock["agent"]["commit"]
                 or gui_commit != lock["gui"]["commit"]):
        fail("Release inputs differ from pinned product, Agent or GUI")
    gui_version = lock["gui"].get("version", semver)
    utcd_commit = lock["utcd"]["commit"]

    gui_tree_sha = args.gui_tree_sha256 or (
        compute_gui_tree_sha256(Path(args.gui_dist)) if args.gui_dist else ""
    )
    if not SHA256_RE.fullmatch(gui_tree_sha):
        fail(f"Missing or invalid gui_tree_sha256: {gui_tree_sha!r}")

    mcp_digest = args.mcp_tools_digest or ""
    if not SHA256_RE.fullmatch(mcp_digest):
        fail(f"Missing or invalid --mcp-tools-digest: {mcp_digest!r}")

    kb_version = lock["tips_kb"]["version"]
    kb_sha = lock["tips_kb"]["sha256"]
    if args.tips_kb_file:
        kb_path = Path(args.tips_kb_file)
        if not kb_path.is_file():
            fail(f"tips-kb file not found: {kb_path}")
        actual_kb_sha = sha256_file(kb_path)
        actual_kb_ver = json.loads(kb_path.read_text(encoding="utf-8")).get("version", "")
        if actual_kb_sha != kb_sha or actual_kb_ver != kb_version:
            fail(f"tips-kb mismatch: file=({actual_kb_ver},{actual_kb_sha}) lock=({kb_version},{kb_sha})")

    # 1. Desktop shell platforms from stage installers + optional shell executables
    desktop_platforms = {}
    darwin_pkg = stage / f"mynet_darwin_arm64_{version}.pkg"
    if darwin_pkg.is_file():
        entry = {
            "installer_file": darwin_pkg.name,
            "installer_sha256": sha256_file(darwin_pkg),
            "executable_relpath": "/Applications/MyNet Desktop.app/Contents/MacOS/mynet-desktop",
        }
        if args.darwin_app:
            exe = Path(args.darwin_app) / "Contents" / "MacOS" / "mynet-desktop"
            if not exe.is_file():
                fail(f"macOS desktop executable not found: {exe}")
            entry["executable_sha256"] = sha256_file(exe)
        desktop_platforms["darwin_arm64"] = entry

    intel_pkg = stage / f"mynet_darwin_amd64_{version}.pkg"
    if intel_pkg.is_file():
        desktop_platforms["darwin_amd64"] = {
            "installer_file": intel_pkg.name, "installer_sha256": sha256_file(intel_pkg),
            "executable_relpath": "/Applications/MyNet Desktop.app/Contents/MacOS/mynet-desktop",
        }

    win_exe = stage / f"mynet_windows_amd64_{version}.exe"
    if win_exe.is_file():
        entry = {
            "installer_file": win_exe.name,
            "installer_sha256": sha256_file(win_exe),
            "executable_relpath": "mynet-desktop.exe",
        }
        if args.windows_exe:
            exe = Path(args.windows_exe)
            if not exe.is_file():
                fail(f"Windows desktop executable not found: {exe}")
            entry["executable_sha256"] = sha256_file(exe)
        desktop_platforms["windows_amd64"] = entry

    if not desktop_platforms:
        fail(f"No desktop installer (.pkg/.exe) found in stage: {stage}")

    # 2. Agent & Lite tray platforms from agent_dist
    agent_platforms = {}
    tray_platforms = {}
    if agent_dist and agent_dist.is_dir():
        for plat_arch, ext in [
            ("darwin_arm64", ""),
            ("darwin_amd64", ""),
            ("windows_amd64", ".exe"),
            ("linux_amd64", ""),
            ("linux_arm64", ""),
        ]:
            d = agent_dist / f"mynet-cli_{plat_arch}_{version}"
            if not d.is_dir():
                continue
            item = {}
            mynet_bin = d / f"mynet{ext}"
            mynetd_bin = d / f"mynetd{ext}"
            slim_bin = agent_dist / f"mynetd-slim_{plat_arch}_{version}{ext}"
            if mynetd_bin.is_file():
                item["mynetd_embed_sha256"] = sha256_file(mynetd_bin)
            if slim_bin.is_file():
                item["mynetd_slim_sha256"] = sha256_file(slim_bin)
            if mynet_bin.is_file():
                item["mynet_sha256"] = sha256_file(mynet_bin)
            if item:
                agent_platforms[plat_arch] = item

            tray_bin = d / f"mynet_tray{ext}"
            if tray_bin.is_file():
                tray_platforms[plat_arch] = {
                    "binary": tray_bin.name,
                    "sha256": sha256_file(tray_bin),
                }

    # 3. GNB platforms
    gnb_platforms = {}
    if gnb_dir and gnb_dir.is_dir():
        for plat_arch, sub, ext in [
            ("darwin_arm64", "bin/darwin_arm64", ""),
            ("darwin_amd64", "bin/darwin_amd64", ""),
            ("windows_amd64", "bin/windows_amd64", ".exe"),
            ("linux_amd64", "bin/linux_amd64", ""),
            ("linux_arm64", "bin/linux_arm64", ""),
        ]:
            bdir = gnb_dir / sub
            if not bdir.is_dir():
                continue
            g_item = {}
            for name in ("gnb", "gnb_ctl", "gnb_crypto", "gnb_es"):
                p = bdir / f"{name}{ext}"
                if p.is_file():
                    g_item[p.name] = sha256_file(p)
            if g_item:
                gnb_platforms[plat_arch] = g_item

    # 4. UTC platforms (from lock + optional live disk check)
    utc_platforms = {}
    for plat_arch, expected_sha in lock["utcd"]["sha256"].items():
        bin_name = "utcd.exe" if plat_arch.startswith("windows") else "utcd"
        actual_sha = expected_sha
        if utc_root:
            cand = utc_root / plat_arch / bin_name
            if not cand.is_file() and lock["utcd"].get("artifact_set"):
                fail(f"missing locked UTC binary: {cand}")
            edge_sha = lock["utcd"].get("edge_sha256", {}).get(plat_arch)
            if edge_sha:
                edge = cand.with_name(bin_name.replace("utcd", "utc-edge"))
                if not edge.is_file() or sha256_file(edge) != edge_sha:
                    fail(f"utc-edge {plat_arch} does not match release-lock.json")
            if cand.is_file():
                actual_sha = sha256_file(cand)
                if actual_sha != expected_sha:
                    fail(f"utcd {plat_arch} sha256 ({actual_sha}) != release-lock.json ({expected_sha})")
        utc_platforms[plat_arch] = {"binary": bin_name, "sha256": actual_sha}
        if beta:
            utc_platforms[plat_arch]["version"] = lock["utcd"].get("platform_versions", {}).get(
                plat_arch.split("_")[0], lock["utcd"]["version"])
        edge = lock["utcd"].get("edge_sha256", {}).get(plat_arch)
        if edge:
            utc_platforms[plat_arch]["edge_sha256"] = edge

    released_at = args.released_at or datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

    manifest = {
        "schema": 2,
        "product_version": version,
        "semver": semver,
        "channel": args.channel,
        "released_at": released_at,
        "sources": {
            "desktop": {"commit": desktop_commit, "version": semver},
            "agent": {"commit": agent_commit, "version": semver},
            "gui": {"commit": gui_commit, "version": gui_version, "gui_tree_sha256": gui_tree_sha},
            "gnb": {"commit": gnb_commit, "version": lock["gnb"]["version"]},
            "utcd": {"commit": utcd_commit, "version": lock["utcd"].get("version", utcd_commit[:7])},
            "tips_kb": {"version": kb_version, "sha256": kb_sha},
        },
        "components": {
            "desktop_shell": {
                "version_mode": "product",
                "version": semver,
                "delivery": "installer_bundle",
                "platforms": desktop_platforms,
            },
            "agent": {
                "version_mode": "product",
                "version": semver,
                "commit": agent_commit,
                "delivery": "installer_bundle_and_archive",
                "platforms": agent_platforms,
            },
            "embedded_gui": {
                "version_mode": "semver",
                "version": gui_version,
                "commit": gui_commit,
                "gui_tree_sha256": gui_tree_sha,
                "delivery": "embedded_and_managed_gui",
            },
            "tray": {
                "version_mode": "product",
                "version": semver,
                "desktop_delivery": "bundled_in_desktop_shell",
                "lite_delivery": "mynet_tray_binary",
                "lite_platforms": tray_platforms,
            },
            "gnb": {
                "version_mode": "semver",
                "version": lock["gnb"]["version"],
                "commit": gnb_commit,
                "delivery": "installer_bundle_and_archive",
                "platforms": gnb_platforms,
            },
            "utc": {
                "version_mode": "semver" if "version" in lock["utcd"] else "commit",
                "version": lock["utcd"].get("version", utcd_commit[:7]),
                "commit": utcd_commit,
                "delivery": "installer_bundle_and_archive",
                "platforms": utc_platforms,
            },
            "mcp": {
                "version_mode": "derived_from_agent",
                "version": semver,
                "protocol_version": args.mcp_protocol_version,
                "tools_digest": mcp_digest,
                "agent_commit": agent_commit,
                "delivery": "embedded_in_mynetd",
            },
            "tips_kb": {
                "version_mode": "content_version",
                "version": kb_version,
                "sha256": kb_sha,
                "delivery": "bundled_baseline_plus_ctl_sync",
                "bundled_relpath": "share/tips-kb.json",
                "runtime_relpath": "conf/local/tips_kb.json",
                "ctl_path": lock["tips_kb"].get("source_path", "/d/kb/tips-kb.json"),
            },
        },
    }

    if beta:
        manifest["sources"]["xfer"] = {key: lock["xfer"][key] for key in ("commit", "version")}
        manifest["components"]["xfer"] = {
            **manifest["sources"]["xfer"], "version_mode": "semver",
            "delivery": "static_in_agent", "upgrade_with": "mynet-agent",
        }
        manifest["components"]["updater"] = {
            "version": lock["updater"]["version"], "version_mode": "semver",
            "commit": agent_commit, "delivery": "installer_bundle_and_archive",
        }
        # Other targets are release inputs, not files inside the desktop installer.
        manifest["native_targets"] = {
            "luci-app-mynet": {"version": lock["openwrt"]["luci_version"],
                               "revision": lock["openwrt"]["pkg_release"],
                               "commit": lock["openwrt"]["commit"]},
            **{platform: {"version": lock[platform]["app_version"],
                          "build": lock[platform]["build"], "commit": lock[platform]["commit"]}
               for platform in ("android", "ios")},
        }
    out_path = Path(args.out)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    rendered = json.dumps(manifest, indent=2, ensure_ascii=False) + "\n"
    out_path.write_text(rendered, encoding="utf-8")

    if args.signer and args.sign_key:
        res = subprocess.run(
            [args.signer, "release-sign", "sign-file", "--key", args.sign_key, "--file", str(out_path)],
            capture_output=True,
            text=True,
            check=False,
        )
        if res.returncode != 0:
            fail(f"Ed25519 sign-file failed: {res.stderr.strip()}")
        sig = res.stdout.strip()
        if not sig.startswith("v1:"):
            fail(f"Unexpected signature format: {sig!r}")
        sig_path = Path(str(out_path) + ".sig")
        sig_path.write_text(sig + "\n", encoding="utf-8")

    print(f"✓ 生成 release-manifest.json: {out_path} (sha256={sha256_file(out_path)})")


def main() -> None:
    parser = argparse.ArgumentParser(description="MyNet release-lock validator & release-manifest generator")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_verify = sub.add_parser("verify-lock", help="Validate release-lock.json schema 2 & repo HEADs")
    p_verify.add_argument("--lock", required=True)
    p_verify.add_argument("--version", default="")
    p_verify.add_argument("--allow-version-mismatch", action="store_true")
    p_verify.add_argument("--agent-dir", default="")
    p_verify.add_argument("--gui-dir", default="")
    p_verify.add_argument("--gnb-dir", default="")
    p_verify.add_argument("--tips-kb-file", default="")

    p_gen = sub.add_parser("generate", help="Generate schema 2 release-manifest.json")
    p_gen.add_argument("--lock", required=True)
    p_gen.add_argument("--stage", required=True)
    p_gen.add_argument("--version", required=True)
    p_gen.add_argument("--channel", required=True)
    p_gen.add_argument("--out", required=True)
    p_gen.add_argument("--agent-dist", default="")
    p_gen.add_argument("--desktop-dir", default="")
    p_gen.add_argument("--agent-dir", default="")
    p_gen.add_argument("--gui-dir", default="")
    p_gen.add_argument("--gnb-dir", default="")
    p_gen.add_argument("--utc-root", default="")
    p_gen.add_argument("--gui-dist", default="")
    p_gen.add_argument("--gui-tree-sha256", default="")
    p_gen.add_argument("--darwin-app", default="")
    p_gen.add_argument("--windows-exe", default="")
    p_gen.add_argument("--tips-kb-file", default="")
    p_gen.add_argument("--mcp-tools-digest", required=True)
    p_gen.add_argument("--mcp-protocol-version", default="2024-11-05")
    p_gen.add_argument("--desktop-commit", default="")
    p_gen.add_argument("--agent-commit", default="")
    p_gen.add_argument("--gui-commit", default="")
    p_gen.add_argument("--gnb-commit", default="")
    p_gen.add_argument("--released-at", default="")
    p_gen.add_argument("--signer", default="")
    p_gen.add_argument("--sign-key", default="")

    args = parser.parse_args()
    if args.cmd == "verify-lock":
        cmd_verify_lock(args)
    elif args.cmd == "generate":
        cmd_generate(args)


if __name__ == "__main__":
    main()
