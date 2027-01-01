#!/bin/sh
# sign-release.sh — 构建机（192.168.100.20）产物签名与公证辅助脚本
#
# 子命令：
#   sh scripts/sign-release.sh darwin-bin <dir_or_file>   使用 rcodesign + devid.{pem,key} 签 macOS Mach-O
#   sh scripts/sign-release.sh darwin-pkg <pkg_path>      必须使用 Developer ID Installer 签 .pkg（并按 APPLE_NOTARIZE=1 公证）
#   sh scripts/sign-release.sh ed25519    <dist_dir> <agent_dir>  使用 mynet release-sign 为 dist 产物生成 signatures.txt
#   sh scripts/sign-release.sh tauri-sign <artifact_path>         使用 cargo-tauri signer 为 Desktop 更新包生成 .sig
set -eu

APPLE_SIGN_DIR="${APPLE_SIGN_DIR:-/opt/secrets/apple-signing}"
RCODESIGN_BIN="${RCODESIGN_BIN:-$(command -v rcodesign 2>/dev/null || ([ -x /usr/local/bin/rcodesign ] && echo /usr/local/bin/rcodesign) || true)}"
MYNET_SIGN_KEY="${MYNET_SIGN_KEY:-/opt/secrets/mynet-release-signing/ed25519.key}"
APPLE_NOTARIZE="${APPLE_NOTARIZE:-0}"

sign_apple() {
  python3 "$(dirname "$0")/sign-apple.py" "$RCODESIGN_BIN" sign \
    --timestamp-url "${APPLE_TIMESTAMP_URL:-http://timestamp.apple.com/ts01}" "$@"
}

sign_one_macho() {
  [ -f "$1" ] || return 0
  sign_apple \
    --pem-file "$APPLE_SIGN_DIR/devid.pem" \
    --pem-file "$APPLE_SIGN_DIR/devid.key" \
    --code-signature-flags runtime "$1"
}

cmd_darwin_bin() {
  _target=$1
  # Standalone signing after bundle signing invalidates the resource seal.
  _resolved=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$_target")
  case "$_target/|$_resolved/" in
    *.[aA][pP][pP]/*) echo "拒绝单独签名 App 包内文件，请签整个 .app" >&2; return 1 ;;
  esac
  if [ -z "$RCODESIGN_BIN" ]; then
    echo "  ℹ 未找到 rcodesign，跳过 macOS 二进制签名"
    return 0
  fi
  if [ ! -f "$APPLE_SIGN_DIR/devid.pem" ] || [ ! -f "$APPLE_SIGN_DIR/devid.key" ]; then
    echo "  ℹ 未检测到 $APPLE_SIGN_DIR/devid.{pem,key}，跳过 macOS 二进制签名"
    return 0
  fi
  if [ -f "$_target" ]; then
    echo "▸ rcodesign 签名 macOS 二进制：$(basename "$_target")"
    sign_one_macho "$_target"
    return 0
  fi
  if [ -d "$_target" ]; then
    echo "▸ rcodesign 签名 macOS 二进制目录：$_target"
    for _b in mynet mynetd mynet-updater mynet_tray mynet_gateway gnb gnb_ctl gnb_crypto gnb_es utcd utc-edge; do
      if [ -f "$_target/$_b" ]; then
        sign_one_macho "$_target/$_b"
      fi
    done
  fi
}

cmd_darwin_pkg() {
  _pkg=$1
  [ -s "$_pkg" ] || { echo "缺少有效的 .pkg" >&2; return 1; }
  [ -n "$RCODESIGN_BIN" ] || { echo "缺少 rcodesign，禁止分发未签名 .pkg" >&2; return 1; }
  if [ ! -f "$APPLE_SIGN_DIR/devid-installer.pem" ] || [ ! -f "$APPLE_SIGN_DIR/devid-installer.key" ]; then
    echo "缺少 Developer ID Installer 签名材料，停止 .pkg 签名" >&2
    return 1
  fi
  echo "▸ rcodesign 签名 .pkg：$(basename "$_pkg")"
  sign_apple \
    --pem-file "$APPLE_SIGN_DIR/devid-installer.pem" \
    --pem-file "$APPLE_SIGN_DIR/devid-installer.key" "$_pkg"

  if [ "$APPLE_NOTARIZE" = "1" ]; then
    [ -f "$APPLE_SIGN_DIR/asc-key.json" ] || { echo "缺少公证配置" >&2; return 1; }
    echo "▸ 提交 Apple 公证并装订票据：$(basename "$_pkg")"
    "$RCODESIGN_BIN" notary-submit \
      --api-key-path "$APPLE_SIGN_DIR/asc-key.json" \
      --staple \
      "$_pkg"
  fi
}

cmd_ed25519() {
  _dist=$1
  _agent=$2
  if [ ! -f "$MYNET_SIGN_KEY" ]; then
    echo "  ℹ 未找到 ${MYNET_SIGN_KEY}，跳过 Ed25519 产物签名"
    return 0
  fi
  echo "▸ 生成 $_dist/signatures.txt（Ed25519 产物签名）"
  _tmp=$(mktemp -d)
  trap 'rm -rf "$_tmp"' EXIT INT TERM
  _signer="$_tmp/mynet_signer"
  (cd "$_agent" && go build -o "$_signer" ./cmd/mynet)

  : > "$_dist/signatures.txt"
  for _f in "$_dist"/mynet-cli_* "$_dist"/mynet-lite_* "$_dist"/mynet_* "$_dist"/gnb_* "$_dist"/utc_*; do
    [ -f "$_f" ] || continue
    _base=$(basename "$_f")
    case "$_base" in *.SOURCES.txt) continue ;; esac
    case "$_base" in
      *.tar.gz) _ext="tar.gz" ;;
      *)        _ext="${_base##*.}" ;;
    esac
    _prod=""
    for _cand in mynet-cli mynet-lite mynet gnb utc; do
      case "$_base" in "${_cand}_"*) _prod="$_cand"; break ;; esac
    done
    [ -n "$_prod" ] || continue
    _rest=${_base#"${_prod}_"}
    _rest=${_rest%."$_ext"}
    _plat=${_rest%%_*}
    _tail=${_rest#*_}
    _arch=${_tail%%_*}
    _ver=${_tail#*_}
    _sig=$("$_signer" release-sign sign-artifact \
      --key "$MYNET_SIGN_KEY" \
      --product "$_prod" --version "$_ver" \
      --platform "$_plat" --arch "$_arch" --file "$_f")
    printf '%s  %s\n' "$_sig" "$_base" >> "$_dist/signatures.txt"
  done
  [ -s "$_dist/signatures.txt" ] && cat "$_dist/signatures.txt"
}

cmd_tauri_sign() {
  _file=$1
  _tauri_key="${TAURI_SIGNING_PRIVATE_KEY_PATH:-/opt/secrets/mynet-release-signing/tauri.key}"
  _cargo_tauri="${CARGO_TAURI_BIN:-$(command -v cargo-tauri 2>/dev/null || ([ -x /root/.cargo/bin/cargo-tauri ] && echo /root/.cargo/bin/cargo-tauri) || true)}"
  [ -f "$_file" ] || { echo "✗ 文件不存在: $_file" >&2; exit 1; }
  if [ -z "$_cargo_tauri" ] || [ ! -f "$_tauri_key" ]; then
    echo "  ℹ 未检测到 cargo-tauri 或 $_tauri_key，跳过 Tauri updater 签名"
    return 0
  fi
  echo "▸ Tauri updater 签名：$(basename "$_file")"
  "$_cargo_tauri" signer sign --private-key-path "$_tauri_key" "$_file"
}

case "${1:-}" in
  darwin-bin) shift; cmd_darwin_bin "$@" ;;
  darwin-pkg) shift; cmd_darwin_pkg "$@" ;;
  ed25519)    shift; cmd_ed25519 "$@" ;;
  tauri-sign) shift; cmd_tauri_sign "$@" ;;
  *)
    echo "用法: sh sign-release.sh <darwin-bin|darwin-pkg|ed25519|tauri-sign> ..." >&2
    exit 2
    ;;
esac
