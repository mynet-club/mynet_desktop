#!/bin/sh
# prepare-v2-installer-packages.sh — 为原生安装器（macOS .pkg / Windows NSIS）生成按目标隔离的已签名 v2 小包目录
#
# 产物（平铺在 --out 目录，供 build-pkg.sh / build-nsis.sh 的 V2_PACKAGES_DIR 消费）：
#   mynet-agent.{tgz|zip} + .sig
#   gnb.{tgz|zip}         + .sig
#   mynet-updater.{tgz|zip} + .sig
set -eu

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$SCRIPT_DIR/.." && pwd)

OS=""
ARCH=""
VERSION=""
GNB_VERSION=""
GNB_BASELINE=""
UPDATER_VERSION="${UPDATER_VERSION:-}"
CHANNEL="${PACKAGE_CHANNEL:-}"
AGENT_DIR="${AGENT_DIR:-$ROOT/../mynet_agent}"
GUI_DIR="${GUI_DIR:-$ROOT/../mynet_gui}"
GNB_DIR_SRC="${GNB_DIR_SRC:-${MYNET_GNB_ROOT:-}}"
GNB_BIN_DIR=""
STAGE_DIR=""
OUT_DIR=""
SIGN_KEY="${MYNET_SIGN_KEY:-/opt/secrets/mynet-release-signing/ed25519.key}"
SIGN_PUB="${MYNET_SIGN_PUB:-/opt/secrets/mynet-release-signing/ed25519.pub}"
WINTUN_DLL="${WINTUN_DLL:-$ROOT/nsis/vendor/wintun/wintun.dll}"

while [ $# -gt 0 ]; do
  case "$1" in
    --os)              OS="$2"; shift 2 ;;
    --arch)            ARCH="$2"; shift 2 ;;
    --version)         VERSION="$2"; shift 2 ;;
    --gnb-version)     GNB_VERSION="$2"; shift 2 ;;
    --gnb-baseline)    GNB_BASELINE="$2"; shift 2 ;;
    --updater-version) UPDATER_VERSION="$2"; shift 2 ;;
    --channel)         CHANNEL="$2"; shift 2 ;;
    --agent-dir)       AGENT_DIR="$2"; shift 2 ;;
    --gui-dir)         GUI_DIR="$2"; shift 2 ;;
    --gnb-src-dir)     GNB_DIR_SRC="$2"; shift 2 ;;
    --gnb-dir)         GNB_BIN_DIR="$2"; shift 2 ;;
    --stage-dir)       STAGE_DIR="$2"; shift 2 ;;
    --out)             OUT_DIR="$2"; shift 2 ;;
    --key)             SIGN_KEY="$2"; shift 2 ;;
    --pub)             SIGN_PUB="$2"; shift 2 ;;
    --wintun-dll)      WINTUN_DLL="$2"; shift 2 ;;
    *) echo "✗ 未知参数: $1" >&2; exit 2 ;;
  esac
done

case "$OS" in
  darwin)  LIBC="darwin"; EXT=""; ARC_EXT=".tgz" ;;
  windows) LIBC="msvc";   EXT=".exe"; ARC_EXT=".zip" ;;
  *) echo "✗ prepare-v2-installer-packages 仅支持 darwin 或 windows，收到: ${OS:-<empty>}" >&2; exit 2 ;;
esac

[ -n "$ARCH" ] || { echo "✗ 缺少 --arch" >&2; exit 2; }
[ -n "$VERSION" ] || { echo "✗ 缺少 --version" >&2; exit 2; }
if [ -z "$GNB_BIN_DIR" ] || [ ! -d "$GNB_BIN_DIR" ]; then
  echo "✗ 缺少有效 --gnb-dir: ${GNB_BIN_DIR:-<empty>}" >&2
  exit 1
fi
[ -n "$OUT_DIR" ] || { echo "✗ 缺少 --out" >&2; exit 2; }
[ -f "$SIGN_KEY" ] || { echo "✗ 缺少签名私钥: $SIGN_KEY" >&2; exit 1; }
[ -f "$SIGN_PUB" ] || { echo "✗ 缺少签名公钥: $SIGN_PUB" >&2; exit 1; }

VER_BARE="${VERSION#v}"
GUI_VER_BARE=$VER_BARE
if [ -z "$CHANNEL" ]; then
  case "$VER_BARE" in
    *-*) CHANNEL="beta" ;;
    *)   CHANNEL="stable" ;;
  esac
fi

if [ "$CHANNEL" = beta ]; then
  GNB_DIR_SRC=${GNB_DIR_SRC:-$ROOT/../mynet_gnb_main}
  pin=$(MYNET_GNB_ROOT="$GNB_DIR_SRC" python3 -B "$SCRIPT_DIR/gnb_channels.py" beta "$GNB_VERSION")
  GNB_VERSION=${pin%% *}
  GNB_COMMIT=${pin#* }
else
  GNB_DIR_SRC=${GNB_DIR_SRC:-$ROOT/../mynet_gnb}
  GNB_VERSION=${GNB_VERSION:-$(jq -er '(.legacy_gnb // .gnb).version' "$ROOT/release-lock.json")}
  case "${GNB_VERSION#v}" in 1.6.9|1.6.9.*) ;; *) echo "Inactive GNB channel/version" >&2; exit 1 ;; esac
  GNB_COMMIT=$(git -C "$GNB_DIR_SRC" rev-parse HEAD)
fi
GNB_VER_BARE="${GNB_VERSION#v}"
if [ -z "$GNB_VER_BARE" ] || [ "$GNB_VER_BARE" = "unknown" ]; then
  echo "✗ 缺少有效的 --gnb-version" >&2
  exit 1
fi

actual_updater=$(awk -F'"' '/^const UpdaterVersionV2 = / {print $2}' "$AGENT_DIR/mynet/upgrade/generation_v2.go")
UPDATER_VER_BARE="${UPDATER_VERSION#v}"
[ -n "$UPDATER_VER_BARE" ] || UPDATER_VER_BARE=$actual_updater
[ -n "$actual_updater" ] && [ "$UPDATER_VER_BARE" = "$actual_updater" ] || { echo "UpdaterVersionV2 mismatch" >&2; exit 1; }
AGENT_DIR=$(cd "$AGENT_DIR" && pwd)
GUI_DIR=$(cd "$GUI_DIR" && pwd)
GNB_BIN_DIR=$(cd "$GNB_BIN_DIR" && pwd)
if [ "$CHANNEL" = beta ]; then
  input_lock="$ROOT/release-lock.json"
  [ "$VER_BARE" = "$(jq -er .agent.version "$input_lock")" ] &&
    [ "$UPDATER_VER_BARE" = "$(jq -er .updater.version "$input_lock")" ] ||
    { echo "Installer Agent or Updater version differs from release-lock.json" >&2; exit 1; }
  GUI_VER_BARE=$(jq -er .gui.version "$input_lock")
  XFER_COMMIT=$(jq -er .xfer.commit "$input_lock")
  XFER_VERSION=$(jq -er .xfer.version "$input_lock")
  export XFER_COMMIT XFER_VERSION
  python3 -B "$SCRIPT_DIR/frozen_inputs.py" agent "$AGENT_DIR"
  python3 -B "$SCRIPT_DIR/frozen_inputs.py" gui "$GUI_DIR"
  python3 -B "$SCRIPT_DIR/gnb_build_record.py" verify "$GNB_BIN_DIR" "$OS" "$ARCH" "$GNB_COMMIT" "$AGENT_DIR" "$GUI_DIR"
fi

AGENT_COMMIT=$(git -C "$AGENT_DIR" rev-parse HEAD 2>/dev/null || printf '%040d' 0)
GUI_COMMIT=$(git -C "$GUI_DIR" rev-parse HEAD 2>/dev/null || printf '%s' "$AGENT_COMMIT")

[ -n "$GNB_BASELINE" ] || GNB_BASELINE="${GNB_VER_BARE}-$(printf '%s' "$GNB_COMMIT" | cut -c1-7)"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/mynet-v2-inst.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
trap 'exit 1' HUP INT TERM

echo "▸ [v2-pkg] 构建 mynet-pack 工具" >&2
(cd "$AGENT_DIR" && go build -o "$WORK/mynet-pack" ./cmd/mynet-pack)

gen_build_id() {
  _hex=$(openssl rand -hex 8)
  printf '%s-%s-%s-%s-%s' "${GITHUB_RUN_ID:-local}" "${GITHUB_RUN_ATTEMPT:-1}" "$OS" "$ARCH" "$_hex"
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

MODULE="github.com/mynet-club/mynet_agent"

# 1) mynet-agent
echo "▸ [v2-pkg] 构建并签名 mynet-agent (${OS}/${ARCH} ${VER_BARE})" >&2
AGENT_BID=$(gen_build_id)
AGENT_PAYLOAD="$WORK/payload-agent"
mkdir -p "$AGENT_PAYLOAD/bin"
AGENT_LDFLAGS="-s -w -X $MODULE/shared/utils.AppVersion=$VER_BARE -X $MODULE/shared/utils.GnbBaseline=$GNB_BASELINE -X $MODULE/shared/utils.GnbPatchStack=release -X $MODULE/shared/utils.BuildStamp=$AGENT_BID@$AGENT_COMMIT -X $MODULE/mynet.Version=$VER_BARE"
case "$VER_BARE" in
  *-rc.*|*-beta.*)
    AGENT_LDFLAGS="$AGENT_LDFLAGS -X $MODULE/mynet/upgrade.DefaultChannel=beta -X $MODULE/mynet/upgrade.DefaultMode=notify" ;;
esac
(
  cd "$AGENT_DIR"
  GOOS="$OS" GOARCH="$ARCH" CGO_ENABLED=0 go build -buildvcs=true -tags embed -ldflags "$AGENT_LDFLAGS" -o "$AGENT_PAYLOAD/bin/mynet${EXT}" ./cmd/mynet
  if [ "$CHANNEL" = beta ]; then
    sh "$SCRIPT_DIR/build-installer-daemon.sh" "$OS" "$ARCH" "$AGENT_PAYLOAD/bin/mynetd${EXT}" "$AGENT_LDFLAGS"
  else
    GOOS="$OS" GOARCH="$ARCH" CGO_ENABLED=0 go build -buildvcs=true -tags embed -ldflags "$AGENT_LDFLAGS" -o "$AGENT_PAYLOAD/bin/mynetd${EXT}" ./cmd/mynetd
  fi
)
if [ "$OS" = "darwin" ]; then
  sh "$SCRIPT_DIR/sign-release.sh" darwin-bin "$AGENT_PAYLOAD/bin" >&2
fi
"$WORK/mynet-pack" \
  -package mynet-agent -version "$VER_BARE" -build-id "$AGENT_BID" -commit "$AGENT_COMMIT" \
  -os "$OS" -arch "$ARCH" -libc "$LIBC" -channel "$CHANNEL" \
  -gui-commit "$GUI_COMMIT" -payload "$AGENT_PAYLOAD" -out "$WORK/out-agent" -key-file "$SIGN_KEY"

# 2) mynet-updater
echo "▸ [v2-pkg] 构建并签名 mynet-updater (${OS}/${ARCH} ${UPDATER_VER_BARE})" >&2
UPDATER_BID=$(gen_build_id)
UPDATER_PAYLOAD="$WORK/payload-updater"
mkdir -p "$UPDATER_PAYLOAD/bin"
UPDATER_LDFLAGS="-s -w -X $MODULE/shared/utils.AppVersion=$UPDATER_VER_BARE -X $MODULE/shared/utils.BuildStamp=$UPDATER_BID@$AGENT_COMMIT -X main.version=$UPDATER_VER_BARE"
(
  cd "$AGENT_DIR"
  GOOS="$OS" GOARCH="$ARCH" CGO_ENABLED=0 go build -buildvcs=true -ldflags "$UPDATER_LDFLAGS" -o "$UPDATER_PAYLOAD/bin/mynet-updater${EXT}" ./cmd/mynet-updater
)
if [ "$OS" = "darwin" ]; then
  sh "$SCRIPT_DIR/sign-release.sh" darwin-bin "$UPDATER_PAYLOAD/bin" >&2
fi
if [ -n "$STAGE_DIR" ] && [ -d "$STAGE_DIR" ]; then
  install -m 0755 "$UPDATER_PAYLOAD/bin/mynet-updater${EXT}" "$STAGE_DIR/mynet-updater${EXT}"
fi
"$WORK/mynet-pack" \
  -package mynet-updater -version "$UPDATER_VER_BARE" -build-id "$UPDATER_BID" -commit "$AGENT_COMMIT" \
  -os "$OS" -arch "$ARCH" -libc "$LIBC" -channel "$CHANNEL" \
  -payload "$UPDATER_PAYLOAD" -out "$WORK/out-updater" -key-file "$SIGN_KEY"

# 3) gnb
echo "▸ [v2-pkg] 打包并签名 gnb (${OS}/${ARCH} ${GNB_VER_BARE})" >&2
GNB_BID=$(gen_build_id)
GNB_PAYLOAD="$WORK/payload-gnb"
mkdir -p "$GNB_PAYLOAD/bin"
: > "$WORK/gnb.SHA256SUMS"
for _gb in gnb gnb_ctl gnb_es gnb_crypto; do
  [ -f "$GNB_BIN_DIR/${_gb}${EXT}" ] || { echo "✗ GNB 目录缺少 ${_gb}${EXT}: $GNB_BIN_DIR" >&2; exit 1; }
  install -m 0755 "$GNB_BIN_DIR/${_gb}${EXT}" "$GNB_PAYLOAD/bin/${_gb}${EXT}"
  printf '%s  %s\n' "$(sha256_of "$GNB_PAYLOAD/bin/${_gb}${EXT}")" "${_gb}${EXT}" >> "$WORK/gnb.SHA256SUMS"
done
if [ "$OS" = "windows" ]; then
  [ -f "$WINTUN_DLL" ] || { echo "✗ Windows gnb v2 小包缺少 wintun.dll: $WINTUN_DLL" >&2; exit 1; }
  install -m 0644 "$WINTUN_DLL" "$GNB_PAYLOAD/bin/wintun.dll"
fi
"$WORK/mynet-pack" \
  -package gnb -version "$GNB_VER_BARE" -build-id "$GNB_BID" -commit "$GNB_COMMIT" \
  -os "$OS" -arch "$ARCH" -libc "$LIBC" -channel "$CHANNEL" \
  -gnb-checksums "$WORK/gnb.SHA256SUMS" -payload "$GNB_PAYLOAD" -out "$WORK/out-gnb" -key-file "$SIGN_KEY"

# Managed installations serve GUI assets from the active generation.
sh "$AGENT_DIR/scripts/prepare-gui.sh" "$GUI_DIR/dist/spa" "$WORK/payload-gui/gui"
"$WORK/mynet-pack" \
  -package mynet-gui -version "$GUI_VER_BARE" -build-id "$(gen_build_id)" -commit "$GUI_COMMIT" \
  -os "$OS" -arch "$ARCH" -channel "$CHANNEL" \
  -payload "$WORK/payload-gui" -out "$WORK/out-gui" -key-file "$SIGN_KEY"

# Check the frozen raw input before signing the staged copy.
lock=${UTC_LOCK_FILE:-$ROOT/release-lock.json}
utc_commit=$(jq -er '.utcd.commit' "$lock")
utc_version=$(jq -er --arg os "$OS" '.utcd.platform_versions[$os] // .utcd.version' "$lock")
utc_set=$(jq -r '.utcd.artifact_set // empty' "$lock")
utc_dir="${UTC_BIN_ROOT:-/opt/mynet-club/artifacts/utcd/$utc_commit${utc_set:+/$utc_set}}/${OS}_${ARCH}"
mkdir -p "$WORK/payload-utc/bin"
for name in utcd utc-edge; do
  field=sha256
  [ "$name" != utc-edge ] || field=edge_sha256
  expected=$(jq -er --arg field "$field" --arg target "${OS}_${ARCH}" '.utcd[$field][$target]' "$lock")
  install -m 0755 "$utc_dir/$name$EXT" "$WORK/payload-utc/bin/$name$EXT"
  printf '%s  %s\n' "$expected" "$WORK/payload-utc/bin/$name$EXT" | sha256sum -c - >&2
done
if [ "$OS" = darwin ]; then
  sh "$SCRIPT_DIR/sign-release.sh" darwin-bin "$WORK/payload-utc/bin" >&2
fi
"$WORK/mynet-pack" \
  -package utc-client -version "$utc_version" -build-id "$(gen_build_id)" -commit "$utc_commit" \
  -os "$OS" -arch "$ARCH" -libc "$LIBC" -channel "$CHANNEL" \
  -payload "$WORK/payload-utc" -out "$WORK/out-utc" -key-file "$SIGN_KEY"

# 4) 组装平铺 V2_PACKAGES_DIR 并强制验签
rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"
cp "$WORK/out-utc/pkg$ARC_EXT" "$OUT_DIR/utc-client$ARC_EXT"
cp "$WORK/out-utc/pkg$ARC_EXT.sig" "$OUT_DIR/utc-client$ARC_EXT.sig"
cp "$WORK/out-gui/pkg.tgz" "$OUT_DIR/mynet-gui.tgz"
cp "$WORK/out-gui/pkg.tgz.sig" "$OUT_DIR/mynet-gui.tgz.sig"
cp "$WORK/out-agent/pkg${ARC_EXT}"       "$OUT_DIR/mynet-agent${ARC_EXT}"
cp "$WORK/out-agent/pkg${ARC_EXT}.sig"   "$OUT_DIR/mynet-agent${ARC_EXT}.sig"
cp "$WORK/out-updater/pkg${ARC_EXT}"     "$OUT_DIR/mynet-updater${ARC_EXT}"
cp "$WORK/out-updater/pkg${ARC_EXT}.sig" "$OUT_DIR/mynet-updater${ARC_EXT}.sig"
cp "$WORK/out-gnb/pkg${ARC_EXT}"         "$OUT_DIR/gnb${ARC_EXT}"
cp "$WORK/out-gnb/pkg${ARC_EXT}.sig"     "$OUT_DIR/gnb${ARC_EXT}.sig"

set --
if [ "$CHANNEL" = beta ]; then set -- --lock "$input_lock"; fi
python3 "$ROOT/scripts/package-release-v2.py" check-payload "$@" \
  --directory "$OUT_DIR" --pub "$SIGN_PUB" --os "$OS" --arch "$ARCH"

echo "✓ [v2-pkg] 已生成并通过验签: $OUT_DIR (${OS}/${ARCH})" >&2
