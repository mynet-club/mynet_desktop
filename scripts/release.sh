#!/bin/sh
# release.sh — 跨仓统一编译、出包、生成校验和并对接 ctl 上传的发布编排脚本
#
# 用法：
#   sh scripts/release.sh --target <linux|windows|darwin|all> [--arch <amd64|arm64>] [--version vX.Y.Z] [--skip-gui] [--skip-desktop] [--upload]
# UTC_BIN_ROOT/<platform>_<arch>/utcd[.exe]；单目标可用 UTC_DIR 指定目录。
set -eu

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
AGENT_DIR=$(cd "${AGENT_DIR:-$ROOT/../mynet_agent}" && pwd)
GNB_DIR_SRC="${GNB_DIR_SRC:-${MYNET_GNB_ROOT:-}}"
GUI_DIR=$(cd "${GUI_DIR:-$ROOT/../mynet_gui}" && pwd)
DIST_DIR="$ROOT/dist"

TARGET=linux
ARCH=""
VERSION=""
SKIP_GUI=0
SKIP_DESKTOP=0
DO_UPLOAD=0

while [ $# -gt 0 ]; do
  case "$1" in
    --target)       TARGET="$2"; shift 2 ;;
    --arch)         ARCH="$2"; shift 2 ;;
    --version)      VERSION="$2"; shift 2 ;;
    --skip-gui)     SKIP_GUI=1; shift ;;
    --skip-desktop) SKIP_DESKTOP=1; shift ;;
    --upload)       DO_UPLOAD=1; shift ;;
    -h|--help)      sed -n '2,6p' "$0"; exit 0 ;;
    *) echo "✗ 未知参数: $1" >&2; exit 2 ;;
  esac
done

if [ -z "$VERSION" ]; then
  GIT_DESC=$(git -C "$AGENT_DIR" describe --tags --always --dirty 2>/dev/null || echo "v0.0.0-dev")
  case "$GIT_DESC" in
    v*) VERSION="$GIT_DESC" ;;
    *)  VERSION="v0.0.0-${GIT_DESC}" ;;
  esac
fi

WORK_TMP=$(mktemp -d)
trap 'rm -rf "$WORK_TMP"' EXIT
trap 'exit 1' HUP INT TERM

# The workflow and direct uploads require UTC in both installer variants.
if [ "${REQUIRE_V2:-0}" = 1 ] || [ "$DO_UPLOAD" -eq 1 ]; then
  UTC_REQUIRED=1
  export UTC_LOCK_FILE="$ROOT/release-lock.json"
fi
export UTC_REQUIRED

stage_utcd() {
  platform=$1
  arch=$2
  bin=$3
  source_dir=$(sh "$SCRIPT_DIR/resolve-utcd.sh" "$platform" "$arch" "${UTC_BIN_ROOT:-$ROOT/../mynet_utc/bin}") || return
  [ -n "$source_dir" ] || return 0
  stage_dir="$WORK_TMP/utc_${platform}_${arch}"
  mkdir -p "$stage_dir"
  install -m 0755 "$source_dir/$bin" "$stage_dir/$bin"
  if [ -n "${UTC_LOCK_FILE:-}" ]; then
    expected=$(jq -er --arg key "${platform}_${arch}" '.utcd.sha256[$key]' "$UTC_LOCK_FILE") || return 1
    printf '%s  %s\n' "$expected" "$stage_dir/$bin" | sha256sum -c - >&2 || return 1
  fi
  printf '%s\n' "$stage_dir"
}

case "$TARGET" in
  windows)
    _win_arch="${ARCH:-amd64}"
    case "$_win_arch" in
      amd64|arm64) ;;
      *) echo "✗ 不支持的 Windows 架构: $_win_arch（支持 amd64|arm64）" >&2; exit 2 ;;
    esac
    WINDOWS_UTC=$(stage_utcd windows "$_win_arch" utcd.exe)
    ;;
  darwin) DARWIN_UTC=$(stage_utcd darwin "${ARCH:-arm64}" utcd) ;;
  all)
    WINDOWS_UTC=$(stage_utcd windows "${ARCH:-amd64}" utcd.exe)
    DARWIN_UTC=$(stage_utcd darwin "${ARCH:-arm64}" utcd)
    ;;
esac

# ── GNB 协同版本锁（SSOT: release-lock.json）─────────────────────────────
# The old installer lock is only for historical builds. Never copy a
# working tree into a Beta build or substitute the tooling commit.
case "$VERSION" in
  *-*) : "${PACKAGE_CHANNEL:=beta}" ;;
  *)   : "${PACKAGE_CHANNEL:=stable}" ;;
esac
export PACKAGE_CHANNEL
if [ "$PACKAGE_CHANNEL" = beta ]; then
  [ "${VERSION#v}" = "$(jq -er '.product_version | ltrimstr("v")' "$ROOT/release-lock.json")" ] ||
    { echo "Beta version differs from release lock" >&2; exit 1; }
  python3 -B "$SCRIPT_DIR/frozen_inputs.py" agent "$AGENT_DIR"
  python3 -B "$SCRIPT_DIR/frozen_inputs.py" gui "$GUI_DIR"
  GNB_DIR_SRC=${GNB_DIR_SRC:-$ROOT/../mynet_gnb_main}
  pin=$(MYNET_GNB_ROOT="$GNB_DIR_SRC" python3 -B "$SCRIPT_DIR/gnb_channels.py" beta "${GNB_VERSION:-}")
  GNB_VERSION=${pin%% *}
  GNB_ACTUAL_FULL_COMMIT=${pin#* }
  [ -z "${GNB_DIR:-}" ] || { echo "Beta requires a clean build from its pinned source" >&2; exit 1; }
else
  GNB_DIR_SRC=${GNB_DIR_SRC:-$ROOT/../mynet_gnb}
  GNB_LOCK_FILE="${GNB_LOCK_FILE:-$ROOT/release-lock.json}"
  GNB_LOCK_VERSION=$(jq -er '(.legacy_gnb // .gnb).version' "$GNB_LOCK_FILE")
  GNB_VERSION=${GNB_VERSION:-$GNB_LOCK_VERSION}
  GNB_ACTUAL_FULL_COMMIT=$(jq -er '(.legacy_gnb // .gnb).ref' "$GNB_LOCK_FILE")
  case "$GNB_VERSION" in 1.6.9|1.6.9.*) ;; *) echo "Only historical GNB rollback is available" >&2; exit 1 ;; esac
  [ "$GNB_VERSION" = "$GNB_LOCK_VERSION" ] && [ "$(git -C "$GNB_DIR_SRC" rev-parse HEAD)" = "$GNB_ACTUAL_FULL_COMMIT" ] ||
    { echo "Historical GNB checkout does not match release-lock.json" >&2; exit 1; }
fi
GNB_ACTUAL_COMMIT=$(printf '%.7s' "$GNB_ACTUAL_FULL_COMMIT")
GNB_BASELINE="${GNB_VERSION}-${GNB_ACTUAL_COMMIT}"

echo "▸ MyNet 发布流水线：target=${TARGET} arch=${ARCH:-auto} version=${VERSION} gnb=${GNB_BASELINE}"

prepare_gui() {
  if [ "$SKIP_GUI" -eq 0 ]; then
    echo "▸ [1/4] 构建 mynet_gui"
    (cd "$GUI_DIR" && npm run build:embed)
  else
    echo "▸ [1/4] 跳过 mynet_gui 构建（复用已有产物）"
  fi
  GUI_SPA="$GUI_DIR/dist/spa"
  [ -d "$GUI_SPA" ] || GUI_SPA="$GUI_DIR/dist"
  [ -d "$GUI_SPA" ] || { echo "✗ 缺少 mynet_gui 构建产物" >&2; exit 1; }
  grep -q '/gui/assets/' "$GUI_SPA/index.html" || { echo "Missing embedded GUI assets" >&2; exit 1; }
  (cd "$AGENT_DIR" && sh scripts/prepare-gui.sh "$GUI_SPA" mynetd/localapi/webui/gui)
}

build_gnb_for() {
  _plat=$1
  _arch=$2
  _out="$WORK_TMP/gnb_${_plat}_${_arch}"
  mkdir -p "$_out"

  if [ -n "${GNB_DIR:-}" ] && [ -d "$GNB_DIR" ]; then
    printf '%s' "$GNB_DIR"
    return
  fi

  _src_copy="$WORK_TMP/gnb_src_${_plat}_${_arch}"
  mkdir -p "$_src_copy"
  git -C "$GNB_DIR_SRC" archive -o "$_src_copy.tar" "$GNB_ACTUAL_FULL_COMMIT"
  tar xf "$_src_copy.tar" -C "$_src_copy"

  case "$_plat" in
    linux)
      _cc="${LINUX_CC:-gcc}"
      if [ "$_arch" = "arm64" ] && [ "$(uname -m)" != "aarch64" ]; then
        _cc="${LINUX_ARM64_CC:-aarch64-linux-gnu-gcc}"
      fi
      (cd "$_src_copy" && make -f Makefile.linux CC="$_cc" -j4) >&2
      cp "$_src_copy/gnb" "$_src_copy/gnb_ctl" "$_src_copy/gnb_crypto" "$_src_copy/gnb_es" "$_out/"
      ;;
    windows)
      case "$_arch" in
        amd64)
          _win_cc="${WIN_CC:-x86_64-w64-mingw32-gcc}"
          _win_windres="${WIN_WINDRES:-x86_64-w64-mingw32-windres}" ;;
        arm64)
          _win_cc="${WIN_CC:-aarch64-w64-mingw32-gcc}"
          _win_windres="${WIN_WINDRES:-aarch64-w64-mingw32-windres}" ;;
        *) echo "✗ 不支持的 Windows GNB 架构: $_arch" >&2; exit 2 ;;
      esac
      (cd "$_src_copy" && make -f Makefile.mingw_x86_64 CC="$_win_cc" WINDRES="$_win_windres" CFLAGS="-DSIGALRM=14" -j4) >&2
      cp "$_src_copy/gnb.exe" "$_src_copy/gnb_ctl.exe" "$_src_copy/gnb_crypto.exe" "$_src_copy/gnb_es.exe" "$_out/"
      ;;
    darwin)
      _cc="${DARWIN_ARM64_CC:-oa64-clang}"
      [ "$_arch" = "amd64" ] && _cc="${DARWIN_AMD64_CC:-o64-clang}"
      _path="$PATH"
      if [ "$(uname -s)" != "Darwin" ]; then
        _shim="$WORK_TMP/darwin_bin_shim"
        mkdir -p "$_shim"
        _ostrip=""
        for _candidate in /opt/osxcross/bin/*-apple-darwin*-strip; do
          if [ -x "$_candidate" ]; then _ostrip=$_candidate; break; fi
        done
        if [ -n "$_ostrip" ] && [ -x "$_ostrip" ]; then
          ln -sf "$_ostrip" "$_shim/strip"
        else
          printf '#!/bin/sh\nexit 0\n' > "$_shim/strip"
          chmod +x "$_shim/strip"
        fi
        _path="$_shim:$_path"
      fi
      (cd "$_src_copy" && PATH="$_path" make -f Makefile.Darwin CC="$_cc" -j4) >&2
      cp "$_src_copy/gnb" "$_src_copy/gnb_ctl" "$_src_copy/gnb_crypto" "$_src_copy/gnb_es" "$_out/"
      ;;
  esac
  if [ "$PACKAGE_CHANNEL" = beta ] && [ "$_plat" != darwin ]; then
    python3 -B "$SCRIPT_DIR/gnb_build_record.py" write "$_out" "$_plat" "$_arch" "$GNB_ACTUAL_FULL_COMMIT" "$AGENT_DIR" "$GUI_DIR"
  fi
  printf '%s' "$_out"
}

build_agent_for() {
  _plat=$1
  _arch=$2
  _stage="$AGENT_DIR/dist/mynet-cli_${_plat}_${_arch}_${VERSION}"
  _slim="$WORK_TMP/mynetd_slim_${_plat}_${_arch}"
  _ext=""
  [ "$_plat" = "windows" ] && _ext=".exe"

  _agent_flags="-s -w -X github.com/mynet-club/mynet_agent/mynet.Version=$VERSION -X github.com/mynet-club/mynet_agent/shared/utils.AppVersion=$VERSION -X github.com/mynet-club/mynet_agent/shared/utils.GnbBaseline=$GNB_BASELINE"
  case "$VERSION" in
    *-rc.*|*-beta.*)
      _agent_flags="$_agent_flags -X github.com/mynet-club/mynet_agent/mynet/upgrade.DefaultChannel=beta -X github.com/mynet-club/mynet_agent/mynet/upgrade.DefaultMode=notify" ;;
  esac
  mkdir -p "$_stage"
  echo "▸ [2/4] 编译 mynet_agent (${_plat}/${_arch})"

  (
    cd "$AGENT_DIR"
    GOOS="$_plat" GOARCH="$_arch" CGO_ENABLED=0 go build -ldflags "$_agent_flags" -o "$_stage/mynet${_ext}" ./cmd/mynet
    if [ "$PACKAGE_CHANNEL" = beta ]; then
      sh "$SCRIPT_DIR/build-installer-daemon.sh" "$_plat" "$_arch" "$_stage/mynetd${_ext}" "$_agent_flags"
      sh "$SCRIPT_DIR/build-installer-daemon.sh" "$_plat" "$_arch" "${_slim}${_ext}" "$_agent_flags" mynet_xfer
    else
      GOOS="$_plat" GOARCH="$_arch" CGO_ENABLED=0 go build -ldflags "$_agent_flags" -tags embed -o "$_stage/mynetd${_ext}" ./cmd/mynetd
      GOOS="$_plat" GOARCH="$_arch" CGO_ENABLED=0 go build -ldflags "$_agent_flags" -o "${_slim}${_ext}" ./cmd/mynetd
    fi
    _upd=$(awk -F'"' '/^const UpdaterVersionV2 = / {print $2}' mynet/upgrade/generation_v2.go)
    [ -n "$_upd" ] || { echo "Missing UpdaterVersionV2" >&2; exit 1; }
    if [ "$PACKAGE_CHANNEL" = beta ]; then
      [ "$_upd" = "$(jq -er .updater.version "$ROOT/release-lock.json")" ] ||
        { echo "Updater version differs from release lock" >&2; exit 1; }
    fi
    _upd_flags="-s -w -X main.version=$_upd -X github.com/mynet-club/mynet_agent/shared/utils.AppVersion=$_upd"
    GOOS="$_plat" GOARCH="$_arch" CGO_ENABLED=0 go build -ldflags "$_upd_flags" -o "$_stage/mynet-updater${_ext}" ./cmd/mynet-updater

    if [ "$_plat" = "windows" ]; then
      GOOS=windows GOARCH="$_arch" CGO_ENABLED=0 go build -ldflags "$_agent_flags" -o "$_stage/mynet_tray.exe" ./cmd/mynet_tray
    elif [ "$_plat" = "darwin" ]; then
      _cc="${DARWIN_ARM64_CC:-oa64-clang}"
      [ "$_arch" = "amd64" ] && _cc="${DARWIN_AMD64_CC:-o64-clang}"
      if [ "$(uname -s)" = "Darwin" ]; then
        GOOS=darwin GOARCH="$_arch" CGO_ENABLED=1 go build -ldflags "$_agent_flags" -o "$_stage/mynet_tray" ./cmd/mynet_tray
      elif command -v "$_cc" >/dev/null 2>&1; then
        GOOS=darwin GOARCH="$_arch" CGO_ENABLED=1 CC="$_cc" go build -ldflags "$_agent_flags" -o "$_stage/mynet_tray" ./cmd/mynet_tray
      fi
    fi

    _gui_spa="$GUI_DIR/dist/spa"
    [ -d "$_gui_spa" ] || _gui_spa="$GUI_DIR/dist"
    sh scripts/build-sources.sh . "$GUI_DIR" "$_gui_spa" "$ROOT" "$_stage/SOURCES.txt"
    printf 'gnb_version=%s\ngnb_commit=%s\ngnb_baseline=%s\n' "$GNB_VERSION" "$GNB_ACTUAL_COMMIT" "$GNB_BASELINE" >> "$_stage/SOURCES.txt"
  )
}

release_linux() {
  _a="${1:-amd64}"
  build_agent_for linux "$_a"
  _gnb=$(build_gnb_for linux "$_a")
  _slim="$WORK_TMP/mynetd_slim_linux_${_a}"
  echo "▸ [3/4] 打包 Linux（Agent CLI 瘦版 + Lite WebUI 版）"
  (cd "$ROOT" && make pack-linux-all ARCH="$_a" VERSION="$VERSION" GNB_DIR="$_gnb" MYNETD_SLIM="$_slim")
}

prepare_v2_packages_for() {
  _plat=$1
  _arch=$2
  _gnb_dir=$3
  _stage_dir=$4
  if [ -n "${V2_PACKAGES_DIR:-}" ]; then
    printf '%s' "$V2_PACKAGES_DIR"
    return 0
  fi
  if [ -n "${V2_PACKAGES_ROOT:-}" ] && [ -d "${V2_PACKAGES_ROOT}/${_plat}_${_arch}" ]; then
    printf '%s' "${V2_PACKAGES_ROOT}/${_plat}_${_arch}"
    return 0
  fi
  if [ "${REQUIRE_V2:-0}" != "1" ]; then
    return 0
  fi
  _out="$WORK_TMP/v2_packages_${_plat}_${_arch}"
  sh "$SCRIPT_DIR/prepare-v2-installer-packages.sh" \
    --os "$_plat" \
    --arch "$_arch" \
    --version "$VERSION" \
    --gnb-version "$GNB_VERSION" \
    --gnb-baseline "$GNB_BASELINE" \
    --agent-dir "$AGENT_DIR" \
    --gui-dir "$GUI_DIR" \
    --gnb-src-dir "$GNB_DIR_SRC" \
    --gnb-dir "$_gnb_dir" \
    --stage-dir "$_stage_dir" \
    --out "$_out" \
    --key "${MYNET_SIGN_KEY:-/opt/secrets/mynet-release-signing/ed25519.key}" \
    --pub "${MYNET_SIGN_PUB:-/opt/secrets/mynet-release-signing/ed25519.pub}" >&2
  printf '%s' "$_out"
}

release_windows() {
  _a="${1:-amd64}"
  case "$_a" in
    amd64) _rust_target="x86_64-pc-windows-msvc" ;;
    arm64) _rust_target="aarch64-pc-windows-msvc" ;;
    *) echo "✗ 不支持的 Windows 架构: $_a（支持 amd64|arm64）" >&2; exit 2 ;;
  esac
  build_agent_for windows "$_a"
  _gnb=$(build_gnb_for windows "$_a")
  _utc_dir="$WINDOWS_UTC"
  _slim="$WORK_TMP/mynetd_slim_windows_${_a}.exe"
  _stage="$AGENT_DIR/dist/mynet-cli_windows_${_a}_${VERSION}"
  _v2_dir=$(prepare_v2_packages_for windows "$_a" "$_gnb" "$_stage")

  if [ "$SKIP_DESKTOP" -eq 0 ]; then
    echo "▸ [3/4] 编译 Windows Tauri Desktop (${_a}) 并打包三件套"
    if [ -n "${TAURI_CONFIG:-}" ]; then
      (cd "$ROOT/app/src-tauri" && TAURI_CONFIG="$TAURI_CONFIG" cargo xwin build --release --target "$_rust_target")
    elif [ -f "$ROOT/app/src-tauri/tauri.updater.json" ]; then
      (cd "$ROOT/app/src-tauri" && TAURI_CONFIG="$ROOT/app/src-tauri/tauri.updater.json" cargo xwin build --release --target "$_rust_target")
    else
      (cd "$ROOT/app/src-tauri" && cargo xwin build --release --target "$_rust_target")
    fi
    (cd "$ROOT" && make pack-windows-all ARCH="$_a" VERSION="$VERSION" GNB_DIR="$_gnb" UTC_DIR="$_utc_dir" MYNETD_SLIM="$_slim" UPDATER_EXE="$_stage/mynet-updater.exe" V2_PACKAGES_DIR="$_v2_dir" REQUIRE_V2="${REQUIRE_V2:-0}")
  else
    echo "▸ [3/4] 打包 Windows（Agent + Lite，已跳过 Desktop）"
    (cd "$ROOT" && GNB_DIR="$_gnb" MYNETD_SLIM="$_slim" sh cli/build-cli.sh "$_stage" windows "$_a" "$VERSION")
    (cd "$ROOT" && GNB_DIR="$_gnb" PRODUCT=mynet-lite sh cli/build-cli.sh "$_stage" windows "$_a" "$VERSION")
    (cd "$ROOT" && GNB_DIR="$_gnb" UTC_DIR="$_utc_dir" UPDATER_EXE="$_stage/mynet-updater.exe" V2_PACKAGES_DIR="$_v2_dir" REQUIRE_V2="${REQUIRE_V2:-0}" sh nsis/build-nsis.sh "$_stage" "$VERSION")
  fi
}

release_darwin() {
  _a="${1:-arm64}"
  build_agent_for darwin "$_a"
  _gnb=$(build_gnb_for darwin "$_a")
  _utc_dir="$DARWIN_UTC"
  _slim="$WORK_TMP/mynetd_slim_darwin_${_a}"
  _stage="$AGENT_DIR/dist/mynet-cli_darwin_${_a}_${VERSION}"

  sh "$SCRIPT_DIR/sign-release.sh" darwin-bin "$_stage"
  sh "$SCRIPT_DIR/sign-release.sh" darwin-bin "$_gnb"
  if [ "$PACKAGE_CHANNEL" = beta ]; then
    python3 -B "$SCRIPT_DIR/gnb_build_record.py" write "$_gnb" darwin "$_a" "$GNB_ACTUAL_FULL_COMMIT" "$AGENT_DIR" "$GUI_DIR"
  fi
  [ -n "$_utc_dir" ] && sh "$SCRIPT_DIR/sign-release.sh" darwin-bin "$_utc_dir"
  sh "$SCRIPT_DIR/sign-release.sh" darwin-bin "$_slim"
  _v2_dir=$(prepare_v2_packages_for darwin "$_a" "$_gnb" "$_stage")

  _can_pkg=0
  if command -v pkgbuild >/dev/null 2>&1; then
    _can_pkg=1
  elif command -v cpio >/dev/null 2>&1 \
    && (command -v xar >/dev/null 2>&1 || [ -x /opt/osxcross/bin/xar ]) \
    && (command -v mkbom >/dev/null 2>&1 || [ -x /usr/local/bin/mkbom ]); then
    _can_pkg=1
  fi

  if [ "$_can_pkg" -eq 0 ] && [ "${UTC_REQUIRED:-0}" = 1 ]; then
    echo "✗ 发布 macOS 安装器需要 pkgbuild 或 xar/mkbom/cpio" >&2
    exit 1
  fi

  echo "▸ [3/4] 打包 macOS (${_a})"
  if [ "$_can_pkg" -eq 1 ] && [ "$SKIP_DESKTOP" -eq 0 ]; then
    (cd "$ROOT" && make pack-darwin-all ARCH="$_a" VERSION="$VERSION" GNB_DIR="$_gnb" UTC_DIR="$_utc_dir" MYNETD_SLIM="$_slim" UPDATER_BIN="$_stage/mynet-updater" V2_PACKAGES_DIR="$_v2_dir" REQUIRE_V2="${REQUIRE_V2:-0}")
  elif [ "$_can_pkg" -eq 1 ]; then
    (cd "$ROOT" && GNB_DIR="$_gnb" PRODUCT=mynet-lite sh cli/build-cli.sh "$_stage" darwin "$_a" "$VERSION")
    (cd "$ROOT" && GNB_DIR="$_gnb" MYNETD_SLIM="$_slim" sh cli/build-cli.sh "$_stage" darwin "$_a" "$VERSION")
    (cd "$ROOT" && GNB_DIR="$_gnb" UTC_DIR="$_utc_dir" UPDATER_BIN="$_stage/mynet-updater" V2_PACKAGES_DIR="$_v2_dir" REQUIRE_V2="${REQUIRE_V2:-0}" sh macos/build-pkg.sh "$_stage" "$VERSION")
  else
    (cd "$ROOT" && GNB_DIR="$_gnb" PRODUCT=mynet-lite sh cli/build-cli.sh "$_stage" darwin "$_a" "$VERSION")
    (cd "$ROOT" && GNB_DIR="$_gnb" MYNETD_SLIM="$_slim" sh cli/build-cli.sh "$_stage" darwin "$_a" "$VERSION")
    echo "  ⚠ 当前宿主缺少 pkgbuild 且无完整 xar/mkbom/cpio，已完成 darwin Agent CLI 归档" >&2
  fi

  for _p in "$DIST_DIR"/mynet_darwin_"${_a}"_"${VERSION}".pkg "$DIST_DIR"/mynet-lite_darwin_"${_a}"_"${VERSION}".pkg; do
    [ -f "$_p" ] && sh "$SCRIPT_DIR/sign-release.sh" darwin-pkg "$_p"
  done
}

generate_checksums() {
  echo "▸ [4/4] 生成 dist/checksums.txt"
  mkdir -p "$DIST_DIR"
  (
    cd "$DIST_DIR"
    if command -v sha256sum >/dev/null 2>&1; then
      _sha=sha256sum
    else
      _sha="shasum -a 256"
    fi
    : > checksums.txt
    for f in mynet-cli_* mynet-lite_* mynet_*; do
      [ -f "$f" ] || continue
      case "$f" in *.SOURCES.txt) continue ;; esac
      $_sha "$f" >> checksums.txt
    done
  )
  [ -s "$DIST_DIR/checksums.txt" ] && cat "$DIST_DIR/checksums.txt"
}

prepare_gui

case "$TARGET" in
  linux)
    if [ -n "$ARCH" ]; then
      release_linux "$ARCH"
    else
      release_linux "amd64"
      release_linux "arm64"
    fi
    ;;
  windows) release_windows "${ARCH:-amd64}" ;;
  darwin)  release_darwin "${ARCH:-arm64}" ;;
  all)
    if [ -n "$ARCH" ]; then
      release_linux "$ARCH"
    else
      release_linux "amd64"
      release_linux "arm64"
    fi
    release_windows "${ARCH:-amd64}"
    release_darwin "${ARCH:-arm64}"
    ;;
  *) echo "✗ 不支持的 --target: $TARGET（可选 linux|windows|darwin|all）" >&2; exit 2 ;;
esac

verify_dist_variants() {
  if ! command -v go >/dev/null 2>&1; then
    return 0
  fi
  echo "▸ [3.5/4] 解包复核归档产物变体（mynet_lite=embed, mynet_agent=slim）"
  for _arc in "$DIST_DIR"/mynet-lite_*_"${VERSION}".tgz "$DIST_DIR"/mynet-cli_*_"${VERSION}".tgz "$DIST_DIR"/mynet-lite_*_"${VERSION}".zip "$DIST_DIR"/mynet-cli_*_"${VERSION}".zip; do
    [ -f "$_arc" ] || continue
    _base=$(basename "$_arc")
    _want_embed=0
    case "$_base" in
      mynet-lite_*) _want_embed=1 ;;
    esac
    _vdir=$(mktemp -d)
    case "$_arc" in
      *.zip) unzip -q "$_arc" -d "$_vdir" ;;
      *)     tar -xzf "$_arc" -C "$_vdir" ;;
    esac
    _bin=$(find "$_vdir" -type f \( -name 'mynetd' -o -name 'mynetd.exe' \) | head -n 1)
    if [ -z "$_bin" ]; then
      rm -rf "$_vdir"
      echo "✗ 归档 $_base 内缺少 mynetd" >&2
      exit 1
    fi
    _tags=$(go version -m "$_bin" 2>/dev/null | awk '$1=="build" && $2 ~ /^-tags=/ { sub(/^-tags=/, "", $2); print $2 }' || true)
    _has_embed=0
    case ",${_tags}," in
      *,embed,*) _has_embed=1 ;;
    esac
    rm -rf "$_vdir"
    if [ "$_has_embed" -ne "$_want_embed" ]; then
      echo "✗ 产物变体复核失败: $_base (want_embed=$_want_embed, tags='${_tags}')" >&2
      exit 1
    fi
    echo "  ✓ $_base (embed=$_has_embed)"
  done
}

verify_dist_variants
generate_checksums
sh "$SCRIPT_DIR/sign-release.sh" ed25519 "$DIST_DIR" "$AGENT_DIR"

if [ "$DO_UPLOAD" -eq 1 ]; then
  sh "$AGENT_DIR/scripts/release/upload-to-ctl.sh" --dist "$DIST_DIR" --product all --upload
else
  sh "$AGENT_DIR/scripts/release/upload-to-ctl.sh" --dist "$DIST_DIR" --product all
fi
