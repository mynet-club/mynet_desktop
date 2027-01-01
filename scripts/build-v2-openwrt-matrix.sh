#!/usr/bin/env sh
# build-v2-openwrt-matrix.sh — 统一 OpenWrt 多架构/多系列 v2.1 发行矩阵构建入口
#
# 基于 scripts/openwrt-matrix.json 单一事实源：
#   1. 按 (series, goarch) 复用 ABI 无关的 v2 二进制分包（mynet-agent / mynet-updater / gnb）；
#   2. 按 (series, native_arch) 调用真实目标 SDK 生成原生 .ipk/.apk（严禁篡改 Control/Architecture）；
#   3. 产出供 package-release-v2.py 消费的 openwrt-matrix-fragment.json。
#
# 用法：
#   sh scripts/build-v2-openwrt-matrix.sh --plan
#   sh scripts/build-v2-openwrt-matrix.sh --plan --all
#   sh scripts/build-v2-openwrt-matrix.sh --version 0.5.0-rc.16 --series "24.10" --arches "aarch64_cortex-a53" --out /tmp/owrt-out --key /path/to/key
#   sh scripts/build-v2-openwrt-matrix.sh --version 0.5.0-rc.16 --series "23.05 24.10 25.12" --priority P0 --skip-missing-sdk --out /tmp/owrt-out --key /path/to/key
set -eu

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname "$0")" && pwd)
MATRIX_JSON="$SCRIPT_DIR/openwrt-matrix.json"
WORKSPACE_ROOT=$(CDPATH='' cd -- "$SCRIPT_DIR/../.." && pwd)

VERSION=""
UPDATER_VERSION=""
GNB_VERSION=""
UTC_VERSION="${UTC_VERSION:-}"
CHANNEL="beta"
SERIES_FILTER=""
ARCH_FILTER=""
PRIORITY_FILTER="P0"
OUT_DIR=""
KEY_FILE=""
SDK_ROOT="${SDK_ROOT:-/opt/openwrt-sdk}"
PKG_RELEASE="${MYNET_PKG_RELEASE:-$(jq -er .openwrt.pkg_release "$SCRIPT_DIR/../release-lock.json")}"
PLAN_ONLY=0
SKIP_MISSING_SDK=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --version) VERSION="$2"; shift 2 ;;
    --updater-version) UPDATER_VERSION="$2"; shift 2 ;;
    --gnb-version) GNB_VERSION="$2"; shift 2 ;;
    --utc-version) UTC_VERSION="$2"; shift 2 ;;
    --channel) CHANNEL="$2"; shift 2 ;;
    --series) SERIES_FILTER="$2"; shift 2 ;;
    --arch|--arches) ARCH_FILTER="$2"; shift 2 ;;
    --priority) PRIORITY_FILTER="$2"; shift 2 ;;
    --all) PRIORITY_FILTER="all"; SERIES_FILTER="23.05 24.10 25.12"; shift ;;
    --all-arches) PRIORITY_FILTER="all"; shift ;;
    --out) OUT_DIR="$2"; shift 2 ;;
    --key) KEY_FILE="$2"; shift 2 ;;
    --sdk-root) SDK_ROOT="$2"; shift 2 ;;
    --workspace) WORKSPACE_ROOT="$2"; shift 2 ;;
    --pkg-release) PKG_RELEASE="$2"; shift 2 ;;
    --plan) PLAN_ONLY=1; shift ;;
    --skip-missing-sdk) SKIP_MISSING_SDK=1; shift ;;
    -h|--help)
      sed -n '2,18p' "$0"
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

case "$PKG_RELEASE" in
  ''|*[!0-9]*) echo "✗ --pkg-release 必须为正整数: $PKG_RELEASE" >&2; exit 1 ;;
esac
if [ "$PKG_RELEASE" -lt 1000 ]; then
  echo "✗ --pkg-release=$PKG_RELEASE 小于单调下限 1000（历史旧包为 r420），拒绝执行" >&2
  exit 1
fi

export MATRIX_JSON VERSION UPDATER_VERSION GNB_VERSION UTC_VERSION CHANNEL SERIES_FILTER ARCH_FILTER PRIORITY_FILTER
export OUT_DIR KEY_FILE SDK_ROOT WORKSPACE_ROOT PKG_RELEASE PLAN_ONLY SKIP_MISSING_SDK

exec python3 -B - << 'PYEOF'
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile

sys.path.insert(0, str(Path(os.environ["MATRIX_JSON"]).parent))
from gnb_channels import resolve
from frozen_inputs import LOCK, check_source, utc_version

matrix = json.loads(Path(os.environ["MATRIX_JSON"]).read_text(encoding="utf-8"))
version = os.environ["VERSION"]
channel = os.environ["CHANNEL"]
series_filter = [s for s in os.environ["SERIES_FILTER"].replace(",", " ").split() if s]
arch_filter = [a for a in os.environ["ARCH_FILTER"].replace(",", " ").split() if a]
priority_filter = os.environ["PRIORITY_FILTER"].upper()
sdk_root = Path(os.environ["SDK_ROOT"])
workspace = Path(os.environ["WORKSPACE_ROOT"])
pkg_release = os.environ["PKG_RELEASE"]
plan_only = os.environ["PLAN_ONLY"] == "1"
# The caller supplies the desktop train. OpenWrt bundles follow their Agent
# line (0.5.1), already ahead of the desktop product line (0.5.0).
train = version
if train == LOCK["product_version"].removeprefix("v"):
    version = LOCK["openwrt"]["agent_version"]
skip_missing_sdk = os.environ["SKIP_MISSING_SDK"] == "1"

all_series = list(matrix["series"].keys())
selected_series = series_filter or all_series
for s in selected_series:
    if s not in matrix["series"]:
        sys.exit(f"✗ 未知 OpenWrt 系列: {s}（支持: {', '.join(all_series)}）")

cells = []
for tgt in matrix["targets"]:
    if arch_filter:
        if tgt["id"] not in arch_filter and tgt["goarch"] not in arch_filter and tgt["native_arch"] not in arch_filter:
            continue
    elif priority_filter != "ALL" and tgt["priority"].upper() != priority_filter:
        continue
    for s in selected_series:
        if s not in tgt["series"]:
            continue
        smeta = matrix["series"][s]
        sdk_dir = sdk_root / smeta["sdk_version"] / tgt["sdk_target"]
        abi = tgt["bundle_abi"]
        base_parts = ["mynet-cli", "openwrt", tgt["goarch"], f"sdk-{s}"]
        if abi:
            base_parts.append(abi)
        native_file = f"luci-app-mynet-{LOCK['openwrt']['luci_version']}-r{pkg_release}-sdk{s}-{tgt['native_arch']}.{smeta['native_ext']}"
        tgz_file = f"{'_'.join(base_parts)}_v{version}.tgz"
        cells.append({
            "series": s,
            "sdk_version": smeta["sdk_version"],
            "pkg_manager": smeta["pkg_manager"],
            "native_ext": smeta["native_ext"],
            "priority": tgt["priority"],
            "native_arch": tgt["native_arch"],
            "bundle_abi": abi,
            "goarch": tgt["goarch"],
            "libc": tgt["libc"],
            "sdk_target": tgt["sdk_target"],
            "openwrt_target": tgt["openwrt_target"],
            "cc_glob": tgt["cc_glob"],
            "strip_glob": tgt["strip_glob"],
            "sdk_dir": str(sdk_dir),
            "sdk_present": sdk_dir.is_dir(),
            "native_installer_file": native_file,
            "tgz_installer_file": tgz_file,
        })

if not cells:
    sys.exit("✗ 过滤条件未匹配任何 OpenWrt 矩阵目标")

gen_go = (workspace / "mynet_agent/mynet/upgrade/generation_v2.go").read_text(encoding="utf-8")
m_upd = re.search(r'^const\s+UpdaterVersionV2\s*=\s*"([^"]+)"', gen_go, re.M)
if not m_upd:
    sys.exit("✗ 无法从 mynet_agent/mynet/upgrade/generation_v2.go 解析 UpdaterVersionV2")
prerelease = "-" + version.split("-", 1)[1] if "-" in version else ""
lock = dict(re.findall(r"^MYNET_(\w+):=(\S+)$", (workspace / "mynet_openwrt/versions.mk").read_text(), re.M))
pins = {"beta": {"repo": "mynet_gnb_main", "version": lock["GNB_VERSION"],
                 "scope": lock["GNB_SCOPE"], "source": lock["GNB_REF"], "checkout": lock["GNB_CHECKOUT"]}}
gnb_repo, gnb_ver, gnb_source = resolve(workspace, channel, os.environ["GNB_VERSION"], plan_only, pins=pins)
component_versions = {
    "mynet-agent": lock["AGENT_VERSION"] + prerelease,
    "mynet-updater": os.environ.get("UPDATER_VERSION", "").lstrip("v") or m_upd.group(1),
    "gnb": gnb_ver,
    "utc-client": utc_version("openwrt", os.environ["UTC_VERSION"]),
}

if plan_only:
    cv = ", ".join(f"{k}={v}" for k, v in component_versions.items())
    print(f"OpenWrt 发行矩阵计划 (bundle={version}, channel={channel}, pkg_release=r{pkg_release}, components: {cv}, sdk_root={sdk_root})")
    print(f"总计单元: {len(cells)} | 共享二进制组 (series, goarch): {len({(c['series'], c['goarch']) for c in cells})}")
    print("-" * 116)
    print(f"{'PRI':<4} {'SERIES':<7} {'GOARCH':<7} {'NATIVE_ARCH':<24} {'SDK_TARGET':<20} {'EXT':<4} {'SDK':<7} {'INSTALLER'}")
    print("-" * 116)
    for c in cells:
        status = "READY" if c["sdk_present"] else "MISSING"
        print(f"{c['priority']:<4} {c['series']:<7} {c['goarch']:<7} {c['native_arch']:<24} {c['sdk_target']:<20} {c['native_ext']:<4} {status:<7} {c['native_installer_file']}")
    sys.exit(0)

out_dir = Path(os.environ["OUT_DIR"]).resolve()
key_file = Path(os.environ["KEY_FILE"]).resolve()
agent_repo = workspace / "mynet_agent"
utc_repo = workspace / "mynet_utc"
openwrt_repo = workspace / "mynet_openwrt"
ow = LOCK["openwrt"]
if (lock["UTC_REF"] != LOCK["utcd"]["commit"] or pins["beta"] != LOCK["gnb_channels"]["beta"]
        or lock["GNB_REF"] != ow["gnb_source"] or lock["GNB_CHECKOUT"] != ow["gnb_checkout"]
        or lock["LUCI_VERSION"] != ow["luci_version"] or component_versions["mynet-agent"] != ow["agent_version"]
        or lock["AGENT_V2_VERSION"] != component_versions["mynet-agent"]
        or lock["UPDATER_VERSION"] != component_versions["mynet-updater"]
        or lock["UTC_VERSION"] != component_versions["utc-client"]
        or component_versions["mynet-updater"] != LOCK["updater"]["version"]
        or train != LOCK["product_version"].removeprefix("v") or version != ow["agent_version"] or int(pkg_release) != ow["pkg_release"]):
    sys.exit("OpenWrt build inputs differ from release-lock.json")
check_source(utc_repo, "utcd")
check_source(agent_repo, "agent")
check_source(openwrt_repo, "openwrt")
if subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=agent_repo, text=True).strip() != lock["AGENT_REF"]:
    sys.exit("OpenWrt Agent checkout mismatch")
for r in (agent_repo, gnb_repo, utc_repo, openwrt_repo):
    if not r.is_dir():
        sys.exit(f"✗ 缺少源码仓库目录: {r}")

out_dir.mkdir(parents=True, exist_ok=True)
v2_shared_root = out_dir / "v2-shared"
native_root = out_dir / "native"

def find_tool(sdk_dir: Path, name: str) -> Path:
    matches = sorted(sdk_dir.glob(f"staging_dir/toolchain-*/bin/{name}"))
    if not matches:
        sys.exit(f"✗ 在 {sdk_dir} 未找到工具链程序 {name}")
    return matches[0]

def run_cmd(cmd, cwd, env):
    print(f"+ ({cwd}) {' '.join(str(x) for x in cmd)}", flush=True)
    subprocess.run(cmd, cwd=str(cwd), env=env, check=True)

shared_builds = {}
fragment_packages = []
fragment_bundles = []
skipped = []

for c in cells:
    sdk_dir = Path(c["sdk_dir"])
    if not sdk_dir.is_dir():
        if skip_missing_sdk:
            print(f"⚠ 跳过缺失 SDK 的目标: {c['series']}/{c['native_arch']} ({sdk_dir})", flush=True)
            skipped.append(c)
            continue
        sys.exit(f"✗ 缺少目标 SDK 目录: {sdk_dir}（可先安装 SDK 或传 --skip-missing-sdk）")

    # 1. 按 (series, goarch) 复用 ABI 无关的 v2 二进制分包
    shared_key = (c["series"], c["goarch"])
    if shared_key not in shared_builds:
        sdir = v2_shared_root / f"sdk-{c['series']}_{c['goarch']}"
        if sdir.exists():
            shutil.rmtree(sdir)
        sdir.mkdir(parents=True)
        cc = find_tool(sdk_dir, c["cc_glob"])
        strip = find_tool(sdk_dir, c["strip_glob"])
        staging_dir = str(sdk_dir / "staging_dir")
        base_env = os.environ | {
            "PACKAGE_PLATFORM": "openwrt",
            "PACKAGE_ARCH": c["goarch"],
            "PACKAGE_LIBC": c["libc"],
            "PACKAGE_SDK_SERIES": c["series"],
            "PACKAGE_ABI": "",
            "PACKAGE_CHANNEL": channel,
            "GNB_BASELINE": f"{gnb_ver}-{gnb_source[:7]}",
            "PACKAGE_KEY_FILE": str(key_file),
            "STAGING_DIR": staging_dir,
        }
        pkg_dirs = {}
        for prod, repo in (("mynet-agent", agent_repo), ("mynet-updater", agent_repo), ("gnb", gnb_repo), ("utc-client", utc_repo)):
            pout = sdir / prod
            penv = dict(base_env)
            penv["VERSION"] = component_versions[prod]
            penv["PACKAGE_OUTPUT"] = str(pout)
            if prod == "utc-client":
                penv["OPENWRT_SDK"] = str(sdk_dir)
                penv["PACKAGE_STATIC"] = "0"
            if prod == "gnb":
                penv["PACKAGE_CC"] = str(cc)
                penv["PACKAGE_STRIP"] = str(strip)
                ldflags = ["-static-libgcc"]
                zlib_base = sdk_root / "zlib" / c["sdk_version"]
                for cand_name in (c["native_arch"], c["sdk_target"], "aarch64_generic" if c["goarch"] == "arm64" else c["goarch"]):
                    for sub in ("usr/lib", "lib"):
                        zdir = zlib_base / cand_name / sub
                        if (zdir / "libz.a").is_file():
                            ldflags.append(f"-L{zdir}")
                            break
                    else:
                        continue
                    break
                penv["PACKAGE_LDFLAGS"] = " ".join(ldflags)
            run_cmd(["sh", str(agent_repo / "scripts/package-v2.sh"), prod], repo, penv)
            cand = json.loads((pout / "candidate.json").read_text(encoding="utf-8"))
            pkg_dirs[prod] = {"dir": pout, "build_id": cand["build_id"]}
            fragment_packages.append(str(pout.relative_to(out_dir)))

        # 准备 flat v2-packages 与解包出的 mynet/mynetd/gnb 供 package_sdk.sh 使用
        flat_v2 = sdir / "flat-v2"
        bins_dir = sdir / "bins"
        flat_v2.mkdir()
        bins_dir.mkdir()
        for prod in ("mynet-agent", "mynet-updater", "gnb", "utc-client"):
            pout = pkg_dirs[prod]["dir"]
            shutil.copyfile(pout / "pkg.tgz", flat_v2 / f"{prod}.tgz")
            shutil.copyfile(pout / "pkg.tgz.sig", flat_v2 / f"{prod}.tgz.sig")
        with tarfile.open(flat_v2 / "mynet-agent.tgz") as tar:
            for b in ("mynet", "mynetd"):
                (bins_dir / b).write_bytes(tar.extractfile(f"bin/{b}").read())
                os.chmod(bins_dir / b, 0o755)
        shared_builds[shared_key] = {
            "pkg_dirs": pkg_dirs,
            "flat_v2": flat_v2,
            "bins_dir": bins_dir,
        }

    sb = shared_builds[shared_key]
    cell_out = native_root / f"sdk-{c['series']}_{c['native_arch']}"
    if cell_out.exists():
        shutil.rmtree(cell_out)
    cell_out.mkdir(parents=True)

    sdk_env = os.environ | {
        "SDK_ROOT": str(sdk_root),
        "V2_PACKAGES_DIR": str(sb["flat_v2"]),
        "MYNET_PKG_RELEASE": pkg_release,
    }
    run_cmd([
        "sh", str(openwrt_repo / "scripts/tools/package_sdk.sh"),
        "all", c["sdk_version"], c["sdk_target"], str(cell_out),
        str(sb["bins_dir"] / "mynet"), str(sb["bins_dir"] / "mynetd"),
    ], openwrt_repo, sdk_env)

    luci_pkgs = sorted(cell_out.glob(f"luci-app-mynet*.{c['native_ext']}"))
    if len(luci_pkgs) != 1:
        sys.exit(f"✗ 期望产出 1 个 luci-app-mynet.{c['native_ext']}，实际: {luci_pkgs}")
    luci_src = luci_pkgs[0]

    target_obj = {
        "os": "openwrt",
        "arch": c["goarch"],
        "libc": c["libc"],
        "sdk_series": c["series"],
    }
    if c["bundle_abi"]:
        target_obj["abi"] = c["bundle_abi"]

    fragment_bundles.append({
        "edition": "mynet-cli",
        "target": target_obj,
        "release_version": version,
        "sequence": 1,
        "generate_tgz": False,
        "offline_bundle": False,
        "installers": [
            {
                "src": str(luci_src.relative_to(out_dir)),
                "file": c["native_installer_file"],
            },
        ],
        "recommended": {
            prod: sb["pkg_dirs"][prod]["build_id"]
            for prod in ("mynet-agent", "mynet-updater", "gnb", "utc-client")
        },
    })

fragment = {
    "schema": 1,
    "version": version,
    "channel": channel,
    "pkg_release": int(pkg_release),
    "luci_version": lock["LUCI_VERSION"],
    "component_versions": component_versions,
    "packages": fragment_packages,
    "bundles": fragment_bundles,
    "skipped_missing_sdk": [
        {"series": c["series"], "native_arch": c["native_arch"], "sdk_dir": c["sdk_dir"]}
        for c in skipped
    ],
}
frag_path = out_dir / "openwrt-matrix-fragment.json"
frag_path.write_text(json.dumps(fragment, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
print(f"✓ OpenWrt 矩阵构建完成: {frag_path} (bundles={len(fragment_bundles)}, skipped={len(skipped)})")
PYEOF
