#!/bin/sh
# build-cli.sh — 打 MyNet Agent 命令行版（CLI Edition）压缩包
#
# 用法：
#   GNB_DIR=/path/to/gnb sh cli/build-cli.sh <agent_dist_dir> <platform> <arch> <version>
#   例：
#     GNB_DIR=/opt/mynet/bin sh cli/build-cli.sh ../mynet_agent/dist/mynet_agent_darwin_arm64_v0.1.3 darwin arm64 v0.1.3
#     GNB_DIR=/opt/mynet-club/mynet_gnb sh cli/build-cli.sh ../mynet_agent/dist/mynet_agent_windows_amd64_v0.1.3 windows amd64 v0.1.3
#
# 产物：
#   darwin / linux: dist/mynet_agent_<platform>_<arch>_<version>.tar.gz
#   windows:        dist/mynet_agent_windows_<arch>_<version>.zip
#
# 内容（无托盘、无桌面壳，纯命令行 + 安装脚本）：
#   bin/{mynet,mynetd,gnb,gnb_ctl,gnb_crypto,gnb_es} (+ wintun.dll on Windows)
#   install.sh (darwin/linux) 或 install.ps1 (windows)
#   SOURCES.txt
set -eu

if [ $# -lt 4 ]; then
  echo "用法: GNB_DIR=... sh build-cli.sh <agent_dist_dir> <platform> <arch> <version>" >&2
  exit 2
fi

SRCDIR=$(cd "$1" && pwd)
PLATFORM=$2
ARCH=$3
VERSION=$4

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
GNB_DIR=${GNB_DIR:-}
MYNETD_SLIM=${MYNETD_SLIM:-}
PRODUCT=${PRODUCT:-mynet_agent}

case "$PRODUCT" in
  mynet_agent|mynet_lite) ;;
  *) echo "✗ 不支持的 PRODUCT: $PRODUCT（仅支持 mynet_agent 或 mynet_lite）" >&2; exit 2 ;;
esac

ext=""
if [ "$PLATFORM" = "windows" ]; then
  ext=".exe"
fi

if [ ! -f "$SRCDIR/mynet${ext}" ]; then
  echo "✗ 缺少 $SRCDIR/mynet${ext}" >&2
  exit 1
fi
MYNETD_SRC="$SRCDIR/mynetd${ext}"
if [ "$PRODUCT" = "mynet_agent" ] && [ -n "$MYNETD_SLIM" ]; then
  if [ ! -f "$MYNETD_SLIM" ]; then
    echo "✗ MYNETD_SLIM 不存在: $MYNETD_SLIM" >&2
    exit 1
  fi
  MYNETD_SRC="$MYNETD_SLIM"
fi
if [ ! -f "$MYNETD_SRC" ]; then
  echo "✗ 缺少 $MYNETD_SRC" >&2
  exit 1
fi
# 变体硬门禁：mynet_lite 必须内嵌 WebUI（-tags=embed），mynet_agent 必须为瘦版（不含 embed）。
# 防止 Makefile 命令行变量导出 MYNETD_SLIM 污染 mynet_lite 归档包（如 v0.5.0-rc.4 7.5MB 缺陷）。
if command -v go >/dev/null 2>&1; then
  _build_tags=$(go version -m "$MYNETD_SRC" 2>/dev/null | awk '$1=="build" && $2 ~ /^-tags=/ { sub(/^-tags=/, "", $2); print $2 }' || true)
  _has_embed=0
  case ",${_build_tags}," in
    *,embed,*) _has_embed=1 ;;
  esac
  if [ "$PRODUCT" = "mynet_lite" ] && [ "$_has_embed" -ne 1 ]; then
    echo "✗ 变体门禁失败: PRODUCT=mynet_lite 但 $MYNETD_SRC 缺少 -tags=embed（实际 tags='${_build_tags}'）" >&2
    exit 1
  fi
  if [ "$PRODUCT" = "mynet_agent" ] && [ "$_has_embed" -eq 1 ]; then
    echo "✗ 变体门禁失败: PRODUCT=mynet_agent 但 $MYNETD_SRC 包含 -tags=embed（应传入 MYNETD_SLIM 瘦版二进制）" >&2
    exit 1
  fi
fi
if [ -z "$GNB_DIR" ] || [ ! -f "$GNB_DIR/gnb${ext}" ]; then
  echo "✗ 请通过 GNB_DIR 指定包含 gnb${ext} 的目录" >&2
  exit 1
fi

NAME="${PRODUCT}_${PLATFORM}_${ARCH}_${VERSION}"
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT INT TERM
PKG_DIR="$STAGE/$NAME"
mkdir -p "$PKG_DIR/bin"

install -m 0755 "$SRCDIR/mynet${ext}" "$PKG_DIR/bin/mynet${ext}"
install -m 0755 "$MYNETD_SRC"         "$PKG_DIR/bin/mynetd${ext}"
for gb in gnb gnb_ctl gnb_crypto gnb_es; do
  if [ -f "$GNB_DIR/${gb}${ext}" ]; then
    install -m 0755 "$GNB_DIR/${gb}${ext}" "$PKG_DIR/bin/${gb}${ext}"
  fi
done

if [ -f "$SRCDIR/SOURCES.txt" ]; then
  cp "$SRCDIR/SOURCES.txt" "$PKG_DIR/SOURCES.txt"
fi

OUT_DIR="$ROOT/dist"
mkdir -p "$OUT_DIR"

if [ "$PLATFORM" = "windows" ]; then
  WINTUN_DLL="$ROOT/nsis/vendor/wintun/wintun.dll"
  if [ ! -f "$WINTUN_DLL" ]; then
    echo "✗ 缺少 $WINTUN_DLL" >&2
    exit 1
  fi
  cp "$WINTUN_DLL" "$PKG_DIR/bin/wintun.dll"
  cp "$SCRIPT_DIR/install.ps1" "$PKG_DIR/install.ps1"
  OUTFILE="$OUT_DIR/${NAME}.zip"
  rm -f "$OUTFILE"
  if command -v zip >/dev/null 2>&1; then
    (cd "$STAGE" && zip -rq "$OUTFILE" "$NAME")
  else
    python3 -c '
import os, sys, zipfile
root, name, out = sys.argv[1], sys.argv[2], sys.argv[3]
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as zf:
    base = os.path.join(root, name)
    for dirpath, _, filenames in os.walk(base):
        for fn in sorted(filenames):
            full = os.path.join(dirpath, fn)
            rel = os.path.relpath(full, root)
            zf.write(full, rel)
' "$STAGE" "$NAME" "$OUTFILE"
  fi
else
  install -m 0755 "$SCRIPT_DIR/install.sh" "$PKG_DIR/install.sh"
  OUTFILE="$OUT_DIR/${NAME}.tar.gz"
  rm -f "$OUTFILE"
  tar -czf "$OUTFILE" -C "$STAGE" "$NAME"
fi

echo "✓ $OUTFILE"
ls -lh "$OUTFILE"
