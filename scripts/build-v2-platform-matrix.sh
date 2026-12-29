#!/usr/bin/env sh
# build-v2-platform-matrix.sh — 统一全平台（linux/openwrt/darwin/windows × amd64/arm64）v2.1 分包矩阵编排入口
#
# 基于 scripts/platform-matrix.json 单一事实源：
#   - OpenWrt 委派给 build-v2-openwrt-matrix.sh（按 sdk_series 与 ABI 细分）；
#   - 其他平台按 (os, arch, package) 调用 mynet_agent/scripts/package-v2.sh。
#
# 用法：
#   sh scripts/build-v2-platform-matrix.sh --plan
#   sh scripts/build-v2-platform-matrix.sh --plan --os linux --arch arm64
#   sh scripts/build-v2-platform-matrix.sh --version 0.5.0-rc.16 --os linux --arch "amd64 arm64" --packages "mynet-agent mynet-updater gnb" --out /tmp/plat-out --key /path/to/key
set -eu

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname "$0")" && pwd)
MATRIX_JSON="$SCRIPT_DIR/platform-matrix.json"
WORKSPACE_ROOT=$(CDPATH='' cd -- "$SCRIPT_DIR/../.." && pwd)

VERSION=""
UPDATER_VERSION=""
GNB_VERSION=""
UTC_VERSION=""
CHANNEL="beta"
OS_FILTER=""
ARCH_FILTER=""
PKG_FILTER=""
OUT_DIR=""
KEY_FILE=""
PLAN_ONLY=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --version) VERSION="$2"; shift 2 ;;
    --updater-version) UPDATER_VERSION="$2"; shift 2 ;;
    --gnb-version) GNB_VERSION="$2"; shift 2 ;;
    --utc-version) UTC_VERSION="$2"; shift 2 ;;
    --channel) CHANNEL="$2"; shift 2 ;;
    --os) OS_FILTER="$2"; shift 2 ;;
    --arch|--arches) ARCH_FILTER="$2"; shift 2 ;;
    --packages|--pkg) PKG_FILTER="$2"; shift 2 ;;
    --out) OUT_DIR="$2"; shift 2 ;;
    --key) KEY_FILE="$2"; shift 2 ;;
    --workspace) WORKSPACE_ROOT="$2"; shift 2 ;;
    --plan) PLAN_ONLY=1; shift ;;
    -h|--help)
      sed -n '2,12p' "$0"
      exit 0
      ;;
    *)
      echo "✗ 未知参数: $1" >&2
      exit 1
      ;;
  esac
done

[ -f "$MATRIX_JSON" ] || { echo "✗ 缺少矩阵定义文件: $MATRIX_JSON" >&2; exit 1; }

if [ "$PLAN_ONLY" = "0" ]; then
  [ -n "$VERSION" ] || { echo "✗ 必须指定 --version（例如 0.5.0-rc.16）" >&2; exit 1; }
  [ -n "$OUT_DIR" ] || { echo "✗ 必须指定 --out 输出目录" >&2; exit 1; }
  [ -n "$KEY_FILE" ] && [ -f "$KEY_FILE" ] || { echo "✗ 必须指定有效签名私钥 --key" >&2; exit 1; }
else
  VERSION="${VERSION:-$(jq -er .product_version "$SCRIPT_DIR/../release-lock.json")}"
fi
VERSION="${VERSION#v}"

export MATRIX_JSON SCRIPT_DIR WORKSPACE_ROOT VERSION UPDATER_VERSION GNB_VERSION UTC_VERSION CHANNEL OS_FILTER ARCH_FILTER PKG_FILTER OUT_DIR KEY_FILE PLAN_ONLY

exec python3 -B - << 'PYEOF'
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(os.environ["MATRIX_JSON"]).parent))
from gnb_channels import resolve
from frozen_inputs import LOCK, check_source, utc_version

matrix = json.loads(Path(os.environ["MATRIX_JSON"]).read_text(encoding="utf-8"))
script_dir = Path(os.environ["SCRIPT_DIR"])
workspace = Path(os.environ["WORKSPACE_ROOT"])
version = os.environ["VERSION"]
channel = os.environ["CHANNEL"]

def resolve_component_versions(ws: Path, gnb_ver: str) -> dict:
    gen_go = (ws / "mynet_agent/mynet/upgrade/generation_v2.go").read_text(encoding="utf-8")
    m = re.search(r'^const\s+UpdaterVersionV2\s*=\s*"([^"]+)"', gen_go, re.M)
    if not m:
        sys.exit("✗ 无法从 mynet_agent/mynet/upgrade/generation_v2.go 解析 UpdaterVersionV2")
    updater_ver = os.environ.get("UPDATER_VERSION", "").lstrip("v") or m.group(1)
    utc_ver = utc_version("linux")
    return {
        "mynet-agent": version if plan_only else LOCK["agent"]["version"],
        "mynet-gui": LOCK["gui"]["version"],
        "mynet-updater": updater_ver,
        "gnb": gnb_ver,
        "utc-client": utc_ver,
    }

os_filter = [x for x in os.environ["OS_FILTER"].replace(",", " ").split() if x]
arch_filter = [x for x in os.environ["ARCH_FILTER"].replace(",", " ").split() if x]
pkg_filter = [x for x in os.environ["PKG_FILTER"].replace(",", " ").split() if x]
plan_only = os.environ["PLAN_ONLY"] == "1"

allowed_arches = set(matrix["arches"])
for a in arch_filter:
    if a not in allowed_arches:
        sys.exit(f"✗ 当前阶段仅支持架构 {', '.join(matrix['arches'])}，收到: {a}")

targets = []
for t in matrix["targets"]:
    if os_filter and t["os"] not in os_filter:
        continue
    if arch_filter and t["arch"] not in arch_filter:
        continue
    pkgs = [p for p in t["packages"] if (not pkg_filter or p in pkg_filter)]
    if not pkgs:
        continue
    targets.append((t, pkgs))

if not targets:
    sys.exit("✗ 过滤条件未匹配任何平台/架构/分包组合")

# OpenWrt delegates the complete component set. A standalone GUI or
# updater build should not require a provisioned GNB working tree.
needs_gnb = any(t["os"] == "openwrt" or "gnb" in pkgs for t, pkgs in targets)
gnb_ver = ""
if needs_gnb:
    gnb_repo, gnb_ver, gnb_source = resolve(workspace, channel, os.environ["GNB_VERSION"], plan_only)
utc_targets = {t["os"] for t, pkgs in targets if "utc-client" in pkgs or t["os"] == "openwrt"}
utc_versions = {os_name: utc_version(os_name, os.environ["UTC_VERSION"]) for os_name in sorted(utc_targets)}
component_versions = resolve_component_versions(workspace, gnb_ver)
if len(utc_versions) == 1:
    component_versions["utc-client"] = next(iter(utc_versions.values()))
if not needs_gnb:
    component_versions.pop("gnb")

def tool_status(name: str) -> str:
    return "OK" if shutil.which(name) else "MISSING"

if plan_only:
    if utc_versions:
        print("UTC targets:", utc_versions)
    cv = ", ".join(f"{k}={v}" for k, v in component_versions.items())
    print(f"MyNet 全平台 AMD64/ARM64 构建矩阵计划 (bundle={version}, channel={channel}, components: {cv})")
    print("-" * 110)
    print(f"{'OS':<9} {'ARCH':<7} {'LIBC':<8} {'C_GNB':<30} {'C_UTC':<30} {'PACKAGES'}")
    print("-" * 110)
    for t, pkgs in targets:
        tc = t["toolchain"]
        if sys.platform == "darwin" and t["os"] == "darwin":
            cpu = {"amd64": "x86_64", "arm64": "arm64"}[t["arch"]]
            cg = f"clang -arch {cpu}({tool_status('clang')})"
        else:
            cg = f"{tc['c_gnb']}({tool_status(tc['c_gnb'])})"
        cu = f"{tc['c_utc']}({tool_status(tc['c_utc'])})" if "utc-client" in pkgs else "-"
        print(f"{t['os']:<9} {t['arch']:<7} {t['libc']:<8} {cg:<30} {cu:<30} {','.join(pkgs)}")
    print("-" * 110)
    print("提示: OpenWrt 按 sdk_series 与 ABI 细分，请使用 build-v2-openwrt-matrix.sh --plan 查看。")
    sys.exit(0)

out_dir = Path(os.environ["OUT_DIR"]).resolve()
key_file = Path(os.environ["KEY_FILE"]).resolve()
agent_repo = workspace / "mynet_agent"
if (version != LOCK["product_version"].removeprefix("v")
        or version != component_versions["mynet-agent"]
        or component_versions["mynet-updater"] != LOCK["updater"]["version"]):
    sys.exit("Build versions differ from release-lock.json")
check_source(agent_repo, "agent")
if any(t["os"] != "openwrt" and {"mynet-agent", "mynet-gui"}.intersection(pkgs) for t, pkgs in targets):
    check_source(workspace / "mynet_gui", "gui")
if any(t["os"] != "openwrt" and "mynet-agent" in pkgs for t, pkgs in targets):
    check_source(workspace / "mynet_xfer", "xfer")
    os.environ["XFER_SOURCE"] = str((workspace / "mynet_xfer").resolve())
    os.environ["XFER_COMMIT"] = LOCK["xfer"]["commit"]
    os.environ["XFER_VERSION"] = LOCK["xfer"]["version"]
if utc_targets:
    check_source(workspace / "mynet_utc", "utcd")
package_v2 = agent_repo / "scripts/package-v2.sh"
if not package_v2.is_file():
    sys.exit(f"✗ 缺少打包脚本: {package_v2}")

out_dir.mkdir(parents=True, exist_ok=True)
built_packages = []
openwrt_delegated = []

for t, pkgs in targets:
    if t["os"] == "openwrt":
        openwrt_delegated.append(t["arch"])
        continue
    for pkg in pkgs:
        pmeta = matrix["packages"][pkg]
        repo = workspace / pmeta["repo"]
        if pkg == "gnb":
            repo = gnb_repo
        if not repo.is_dir():
            sys.exit(f"✗ 缺少源码仓库: {repo}")
        # One platform-independent GUI build ID is shared by every target.
        if pkg == "mynet-gui" and "any_all/mynet-gui" in built_packages:
            continue
        cell = "any_all" if pkg == "mynet-gui" else f"{t['os']}_{t['arch']}"
        pout = out_dir / cell / pkg
        if pout.exists():
            shutil.rmtree(pout)
        pout.parent.mkdir(parents=True, exist_ok=True)
        pkg_ver = component_versions[pkg]
        if pkg == "utc-client":
            pkg_ver = utc_versions[t["os"]]
        env = os.environ | {
            "VERSION": pkg_ver,
            "PACKAGE_PLATFORM": t["os"],
            "PACKAGE_ARCH": t["arch"],
            "PACKAGE_LIBC": t["libc"],
            "PACKAGE_CHANNEL": channel,
            "PACKAGE_OUTPUT": str(pout),
            "PACKAGE_KEY_FILE": str(key_file),
        }
        if pkg == "mynet-agent":
            env["GUI_SOURCE"] = str((workspace / "mynet_gui").resolve())
        if needs_gnb and pkg == "mynet-agent":
            env["GNB_BASELINE"] = f"{gnb_ver}-{gnb_source[:7]}"
        if pkg == "gnb" and t["os"] == "darwin" and os.getenv("MYNET_GNB_TEST_ADHOC") == "1":
            if channel != "beta" or sys.platform not in ("linux", "darwin"):
                sys.exit("Ad hoc GNB signing requires an internal Linux or Darwin beta build")
            env["PACKAGE_STRIP"] = str(script_dir / "gnb-test-strip.sh")
            env["GNB_TEST_ARCH"] = t["arch"]
        cmd = ["sh", str(package_v2), pkg]
        print(f"+ ({repo}) {' '.join(cmd)} [{t['os']}/{t['arch']} version={pkg_ver}]", flush=True)
        # Makefile.Darwin invokes literal strip. Keep the wrapper private to this build.
        if sys.platform == "darwin" and env.get("PACKAGE_STRIP") == str(script_dir / "gnb-test-strip.sh"):
            with tempfile.TemporaryDirectory(prefix="gnb-test-tools-") as tools:
                (Path(tools) / "strip").symlink_to(script_dir / "gnb-test-strip.sh")
                env["PATH"] = tools + os.pathsep + env["PATH"]
                subprocess.run(cmd, cwd=str(repo), env=env, check=True)
        else:
            subprocess.run(cmd, cwd=str(repo), env=env, check=True)
        built_packages.append(str(pout.relative_to(out_dir)))

if openwrt_delegated:
    owrt_arches = " ".join(sorted(set(openwrt_delegated)))
    owrt_out = out_dir / "openwrt"
    cmd = [
        "sh", str(script_dir / "build-v2-openwrt-matrix.sh"),
        "--version", version,
        "--updater-version", component_versions["mynet-updater"],
        "--gnb-version", component_versions["gnb"],
        "--channel", channel,
        "--arch", owrt_arches,
        "--priority", "P0",
        "--utc-version", component_versions["utc-client"],
        "--workspace", str(workspace),
        "--out", str(owrt_out),
        "--key", str(key_file),
    ]
    print(f"+ (delegate) {' '.join(cmd)}", flush=True)
    child_env = os.environ.copy()
    if child_env.get("MYNET_OPENWRT_GNB_ROOT"):
        child_env["MYNET_GNB_ROOT"] = child_env["MYNET_OPENWRT_GNB_ROOT"]
    subprocess.run(cmd, env=child_env, check=True)

summary = {
    "schema": 1,
    "version": version,
    "channel": channel,
    "packages": built_packages,
    "component_versions": component_versions,
    "openwrt_delegated_arches": sorted(set(openwrt_delegated)),
}
summary_path = out_dir / "platform-matrix-summary.json"
summary_path.write_text(json.dumps(summary, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
print(f"✓ 全平台构建完成: {summary_path} (packages={len(built_packages)})")
PYEOF
