#!/bin/sh
# build-nsis.sh — 编 Windows 安装向导 .exe（E-7）
#
# 用法：
#   sh scripts/build-nsis.sh <windows 产物目录> [version]
#   例：sh nsis/build-nsis.sh ../mynet_agent/dist/mynet_agent_windows_amd64_v1.0.0 v1.0.0
#
# 产物：dist/mynet_agent_windows_<arch>_<version>.exe
#
# 依赖：makensis（NSIS 3.x）
#   macOS:   brew install makensis
#   Windows: https://nsis.sourceforge.io/Download
#   Linux:   apt install nsis / dnf install mingw32-nsis
set -eu

if [ $# -lt 1 ]; then
  echo "用法: sh build-nsis.sh <windows 产物目录> [version]" >&2
  exit 2
fi

SRCDIR=$1
VERSION=${2:-v0.0.0-dev}
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$SCRIPT_DIR/.." && pwd)

# 接受解压后的目录或直接指向 dist 下的文件夹
if [ -d "$SRCDIR" ]; then
  SRC=$(cd "$SRCDIR" && pwd)
else
  echo "✗ 目录不存在: $SRCDIR" >&2
  exit 1
fi

# kind 归属先于内容检查：目录归属错了就别再报「缺 mynet.exe」误导排查
case "$SRC" in
  *mynet-cli_windows_*|*mynet_agent_windows_*) ;;
  *)
    echo "✗ $SRC 不是 windows 产物目录（build-nsis 只接受 mynet_agent_windows_*）" >&2
    exit 1
    ;;
esac

for b in mynet.exe mynetd.exe; do
  if [ ! -f "$SRC/$b" ]; then
    echo "✗ 缺 $SRC/$b —— 先在 mynet_agent 跑 make dist（含 windows）" >&2
    exit 1
  fi
done

# 来源记录（DC-3）：安装器必须携带与 agent dist 同源的 SOURCES.txt。
# 缺来源记录不产包 —— 否则装出去无法复核多仓 SHA。
SOURCES_TXT="$SRC/SOURCES.txt"
if [ ! -s "$SOURCES_TXT" ]; then
  echo "✗ 缺 $SOURCES_TXT —— agent dist 必须带 SOURCES.txt（build-sources.sh 产出）" >&2
  exit 1
fi

if ! command -v makensis >/dev/null 2>&1; then
  echo "✗ 找不到 makensis。装法见本脚本头注释。" >&2
  exit 1
fi

# 驱动依赖（随包分发）：wintun.dll 在仓内 nsis/vendor/（provenance/SHA 见
# nsis/wintun-provenance.md）。换文件必须同步该文档与本行的固定 SHA。
WINTUN_SHA256=e5da8447dc2c320edc0fc52fa01885c103de8c118481f683643cacc3220dafce
WINTUN_DLL="$SCRIPT_DIR/vendor/wintun/wintun.dll"
if [ ! -f "$WINTUN_DLL" ]; then
  echo "✗ 缺 $WINTUN_DLL（安装器随包分发的驱动依赖）" >&2
  exit 1
fi
if command -v sha256sum >/dev/null 2>&1; then
  got=$(sha256sum "$WINTUN_DLL" | awk '{print $1}')
else
  got=$(shasum -a 256 "$WINTUN_DLL" | awk '{print $1}')
fi
if [ "$got" != "$WINTUN_SHA256" ]; then
  echo "✗ wintun.dll SHA256 不匹配：期望 $WINTUN_SHA256，得到 $got" >&2
  exit 1
fi

base=$(basename "$SRC")
arch=$(printf '%s' "$base" | sed -nE 's/^(mynet-cli|mynet_agent)_windows_([^_]+)_.*/\2/p')
[ -n "$arch" ] || arch=amd64

# .nsi 里有中文（MessageBox / 注释），NSIS 3 只认「带 BOM 的 UTF-8」；
# 缺 BOM 会按 ANSI 解，轻则用户看到乱码弹窗，重则 makensis 直接
# 报 Bad text encoding 中止。这里前置断言，免得又静默漂回去。
NSI="$SCRIPT_DIR/mynet-agent.nsi"
if [ "$(head -c 3 "$NSI" | od -An -tx1 | tr -d ' \n')" != efbbbf ]; then
  echo "✗ $NSI 缺 UTF-8 BOM（含中文的 .nsi 必须带 BOM，否则 NSIS 按 ANSI 解）" >&2
  exit 1
fi

DESKTOP_EXE=${DESKTOP_EXE:-}
GNB_DIR=${GNB_DIR:-}
UTC_DIR=${UTC_DIR:-}
UPDATER_EXE=${UPDATER_EXE:-}
V2_PACKAGES_DIR=${V2_PACKAGES_DIR:-}
REQUIRE_V2=${REQUIRE_V2:-0}
TIPS_KB_FILE=${TIPS_KB_FILE:-}
RELEASE_MANIFEST_FILE=${RELEASE_MANIFEST_FILE:-}
if [ -z "$UPDATER_EXE" ] && [ -f "$SRC/mynet-updater.exe" ]; then
  UPDATER_EXE="$SRC/mynet-updater.exe"
fi
if [ -z "$TIPS_KB_FILE" ] && [ -f "$ROOT/../mynet_ctl/scripts/tips-kb/tips-kb.json" ]; then
  TIPS_KB_FILE="$(cd "$ROOT/../mynet_ctl/scripts/tips-kb" && pwd)/tips-kb.json"
fi
if [ -n "$DESKTOP_EXE" ]; then
  if [ ! -f "$DESKTOP_EXE" ]; then
    echo "✗ DESKTOP_EXE 不存在: $DESKTOP_EXE" >&2
    exit 1
  fi
  DESKTOP_EXE="$(cd "$(dirname "$DESKTOP_EXE")" && pwd)/$(basename "$DESKTOP_EXE")"
fi
if [ -n "$GNB_DIR" ]; then
  if [ ! -f "$GNB_DIR/gnb.exe" ]; then
    echo "✗ GNB_DIR 缺少 gnb.exe: $GNB_DIR" >&2
    exit 1
  fi
  GNB_DIR=$(cd "$GNB_DIR" && pwd)
fi
if [ "$REQUIRE_V2" = "1" ] || [ -n "$V2_PACKAGES_DIR" ]; then
  if [ -z "$UPDATER_EXE" ] || [ ! -f "$UPDATER_EXE" ]; then
    echo "✗ v2 NSIS 安装器缺少 UPDATER_EXE（mynet-updater.exe）" >&2
    exit 1
  fi
  UPDATER_EXE="$(cd "$(dirname "$UPDATER_EXE")" && pwd)/$(basename "$UPDATER_EXE")"
  if [ -z "$V2_PACKAGES_DIR" ] || [ ! -d "$V2_PACKAGES_DIR" ]; then
    echo "✗ v2 NSIS 安装器缺少 V2_PACKAGES_DIR（拒绝静默回退平铺安装）" >&2
    exit 1
  fi
  V2_PACKAGES_DIR=$(cd "$V2_PACKAGES_DIR" && pwd)
  set --
  case "$VERSION" in
    *-rc.*|*-beta*)
      [ "${VERSION#v}" = "$(jq -er '.product_version | ltrimstr("v")' "$ROOT/release-lock.json")" ] ||
        { echo "Native installer version differs from release lock" >&2; exit 1; }
      set -- --lock "$ROOT/release-lock.json" ;;
  esac
  python3 "$ROOT/scripts/package-release-v2.py" check-payload "$@" --directory "$V2_PACKAGES_DIR" \
    --pub "${MYNET_SIGN_PUB:-/opt/secrets/mynet-release-signing/ed25519.pub}" --os windows --arch "$arch" || exit 1
elif [ -n "$UPDATER_EXE" ] && [ -f "$UPDATER_EXE" ]; then
  UPDATER_EXE="$(cd "$(dirname "$UPDATER_EXE")" && pwd)/$(basename "$UPDATER_EXE")"
fi
UTC_DIR=$(sh "$ROOT/scripts/resolve-utcd.sh" windows "$arch" "${UTC_BIN_ROOT:-$ROOT/../mynet_utc/bin}")

OUT_DIR="$ROOT/dist"
mkdir -p "$OUT_DIR"
if [ -n "$DESKTOP_EXE" ]; then
  OUTFILE="$OUT_DIR/mynet_windows_${arch}_${VERSION}.exe"
else
  OUTFILE="$OUT_DIR/mynet-lite_windows_${arch}_${VERSION}.exe"
fi
SIDECAR="${OUTFILE}.SOURCES.txt"

# 先写 sidecar 再编包：任一步失败都不留可发布的半包（半成品 exe 也不留）。
# sidecar 供 check-installer-sources.sh 在无 7z 环境下复核来源。
cp "$SOURCES_TXT" "$SIDECAR"

# CI/无桌面环境下默认 locale 可能是 C/POSIX，makensis 处理带 UTF-8 BOM 的中文 .nsi 会报 Bad text encoding
set -- \
  -DWINTUN_DLL="$WINTUN_DLL" \
  -DVERSION="$VERSION" \
  -DARCH="$arch" \
  -DSRCDIR="$SRC" \
  -DOUTFILE="$OUTFILE"
if [ -n "$DESKTOP_EXE" ]; then
  set -- "$@" -DDESKTOP_EXE="$DESKTOP_EXE"
fi
if [ -n "$GNB_DIR" ]; then
  set -- "$@" -DGNB_DIR="$GNB_DIR"
fi
if [ -n "$UTC_DIR" ]; then
  set -- "$@" -DUTC_DIR="$UTC_DIR"
fi
if [ -n "$TIPS_KB_FILE" ] && [ -f "$TIPS_KB_FILE" ]; then
  set -- "$@" -DTIPS_KB_FILE="$TIPS_KB_FILE"
fi
if [ -n "$RELEASE_MANIFEST_FILE" ] && [ -f "$RELEASE_MANIFEST_FILE" ]; then
  set -- "$@" -DRELEASE_MANIFEST_FILE="$RELEASE_MANIFEST_FILE"
  if [ -f "${RELEASE_MANIFEST_FILE}.sig" ]; then
    set -- "$@" -DRELEASE_MANIFEST_SIG="${RELEASE_MANIFEST_FILE}.sig"
  fi
fi
if [ -n "$UPDATER_EXE" ] && [ -f "$UPDATER_EXE" ]; then
  set -- "$@" -DUPDATER_EXE="$UPDATER_EXE"
fi
if [ -n "$V2_PACKAGES_DIR" ] && [ -d "$V2_PACKAGES_DIR" ]; then
  set -- "$@" -DV2_PACKAGES_DIR="$V2_PACKAGES_DIR"
fi
if [ "$REQUIRE_V2" = "1" ]; then
  set -- "$@" -DREQUIRE_V2=1
fi
LC_ALL="${LC_ALL:-en_US.UTF-8}" LANG="${LANG:-en_US.UTF-8}" makensis "$@" "$NSI"

if [ ! -s "$OUTFILE" ]; then
  echo "✗ makensis 退出成功但没产出 $OUTFILE" >&2
  rm -f "$OUTFILE" "$SIDECAR"
  exit 1
fi

echo "✓ ${OUTFILE}"
echo "✓ ${SIDECAR}（来源 sidecar）"
ls -la "$OUTFILE" "$SIDECAR"
