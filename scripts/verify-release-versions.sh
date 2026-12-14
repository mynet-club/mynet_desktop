#!/bin/sh
# verify-release-versions.sh — 校验发布标签与各版本文件、预构建 App 及目标平台预期产物一致性 (D05)
set -eu

VERSION=""
REPO_ROOT=""
APP_PATH=""
STAGE_DIR=""
TARGETS=""

while [ $# -gt 0 ]; do
  case "$1" in
    --version)   VERSION="$2"; shift 2 ;;
    --repo-root) REPO_ROOT="$2"; shift 2 ;;
    --app)       APP_PATH="$2"; shift 2 ;;
    --stage)     STAGE_DIR="$2"; shift 2 ;;
    --targets)   TARGETS="$2"; shift 2 ;;
    *) echo "✗ 未知参数: $1" >&2; exit 2 ;;
  esac
done

if [ -z "$VERSION" ] || [ -z "$REPO_ROOT" ]; then
  echo "用法: sh scripts/verify-release-versions.sh --version vX.Y.Z --repo-root <dir> [--app <App>] [--stage <dir> --targets <darwin|windows|linux|all>]" >&2
  exit 2
fi

case "$VERSION" in
  v*) EXPECTED_PLAIN="${VERSION#v}" ;;
  *)  echo "✗ 版本号必须以 v 开头: $VERSION" >&2; exit 1 ;;
esac

TAURI_CONF="$REPO_ROOT/app/src-tauri/tauri.conf.json"
CARGO_TOML="$REPO_ROOT/app/src-tauri/Cargo.toml"
CARGO_LOCK="$REPO_ROOT/app/src-tauri/Cargo.lock"

for _f in "$TAURI_CONF" "$CARGO_TOML" "$CARGO_LOCK"; do
  if [ ! -f "$_f" ]; then
    echo "✗ 缺少版本声明文件: $_f" >&2
    exit 1
  fi
done

TAURI_VER=$(jq -r '.version // empty' "$TAURI_CONF")
PKG_NAME=$(awk -F'"' '/^name = "/{print $2; exit}' "$CARGO_TOML")
CARGO_VER=$(awk -F'"' '/^version = "/{print $2; exit}' "$CARGO_TOML")
LOCK_VER=$(awk -v pkg="$PKG_NAME" '
  /^\[\[package\]\]/ { in_pkg = 0; next }
  $0 == "name = \"" pkg "\"" { in_pkg = 1; next }
  in_pkg && /^version = "/ {
    gsub(/^version = "|".*$/, "", $0)
    print $0
    exit
  }
' "$CARGO_LOCK")

if [ "$TAURI_VER" != "$EXPECTED_PLAIN" ] || [ "$CARGO_VER" != "$EXPECTED_PLAIN" ] || [ "$LOCK_VER" != "$EXPECTED_PLAIN" ]; then
  echo "✗ 版本不一致: tag=$EXPECTED_PLAIN tauri.conf=$TAURI_VER Cargo.toml=$CARGO_VER Cargo.lock($PKG_NAME)=$LOCK_VER" >&2
  exit 1
fi

if [ -n "$APP_PATH" ]; then
  PLIST="$APP_PATH/Contents/Info.plist"
  if [ ! -f "$PLIST" ]; then
    echo "✗ 缺少预构建 App Info.plist: $PLIST" >&2
    exit 1
  fi
  APP_VER=$(python3 -c 'import plistlib, sys; print(plistlib.load(open(sys.argv[1], "rb")).get("CFBundleShortVersionString", ""))' "$PLIST")
  if [ "$APP_VER" != "$EXPECTED_PLAIN" ]; then
    echo "✗ 预构建 App 版本不一致: tag=$EXPECTED_PLAIN App=$APP_VER" >&2
    exit 1
  fi
fi

# 若提供 --stage 与 --targets，按目标平台逐件核对预期产物完整性
if [ -n "$STAGE_DIR" ] && [ -n "$TARGETS" ]; then
  _expected=""
  case "$TARGETS" in
    darwin)
      _expected="mynet_agent_darwin_arm64_${VERSION}.tar.gz mynet_lite_darwin_arm64_${VERSION}.tar.gz mynet_lite_darwin_arm64_${VERSION}.pkg mynet_desktop_darwin_arm64_${VERSION}.pkg"
      ;;
    windows)
      _expected="mynet_agent_windows_amd64_${VERSION}.zip mynet_lite_windows_amd64_${VERSION}.zip mynet_lite_windows_amd64_${VERSION}.exe mynet_desktop_windows_amd64_${VERSION}.exe"
      ;;
    linux)
      _expected="mynet_agent_linux_amd64_${VERSION}.tar.gz mynet_lite_linux_amd64_${VERSION}.tar.gz mynet_agent_linux_arm64_${VERSION}.tar.gz mynet_lite_linux_arm64_${VERSION}.tar.gz"
      ;;
    all)
      _expected="mynet_agent_darwin_arm64_${VERSION}.tar.gz mynet_lite_darwin_arm64_${VERSION}.tar.gz mynet_lite_darwin_arm64_${VERSION}.pkg mynet_desktop_darwin_arm64_${VERSION}.pkg mynet_agent_windows_amd64_${VERSION}.zip mynet_lite_windows_amd64_${VERSION}.zip mynet_lite_windows_amd64_${VERSION}.exe mynet_desktop_windows_amd64_${VERSION}.exe mynet_agent_linux_amd64_${VERSION}.tar.gz mynet_lite_linux_amd64_${VERSION}.tar.gz mynet_agent_linux_arm64_${VERSION}.tar.gz mynet_lite_linux_arm64_${VERSION}.tar.gz"
      ;;
    *)
      echo "✗ 不支持的 targets: $TARGETS" >&2
      exit 1
      ;;
  esac

  _missing=0
  for _art in $_expected; do
    if [ ! -f "$STAGE_DIR/$_art" ]; then
      echo "✗ 缺少预期产物 ($TARGETS): $_art" >&2
      _missing=$((_missing + 1))
    fi
  done
  if [ "$_missing" -gt 0 ]; then
    echo "✗ 共缺少 ${_missing} 件预期产物，中止发布" >&2
    exit 1
  fi
fi

echo "✓ 版本与产物完整性校验通过: $EXPECTED_PLAIN (Cargo.toml/Cargo.lock/tauri.conf${APP_PATH:+/App}${TARGETS:+/$TARGETS})"
