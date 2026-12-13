#!/bin/sh
# sign-release.sh — 构建机（192.168.100.20）产物签名与公证辅助脚本
#
# 子命令：
#   sh scripts/sign-release.sh darwin-bin <dir_or_file>   使用 rcodesign + devid.{pem,key} 签 macOS Mach-O
#   sh scripts/sign-release.sh darwin-pkg <pkg_path>      若存在 devid-installer.{pem,key} 则签 .pkg（并按 APPLE_NOTARIZE=1 公证）
#   sh scripts/sign-release.sh ed25519    <dist_dir> <agent_dir>  使用 mynet release-sign 为 dist 产物生成 signatures.txt
#   sh scripts/sign-release.sh tauri-sign <artifact_path>         使用 cargo-tauri signer 为 Desktop 更新包生成 .sig
set -eu

APPLE_SIGN_DIR="${APPLE_SIGN_DIR:-/opt/secrets/apple-signing}"
RCODESIGN_BIN="${RCODESIGN_BIN:-$(command -v rcodesign 2>/dev/null || ([ -x /usr/local/bin/rcodesign ] && echo /usr/local/bin/rcodesign) || true)}"
MYNET_SIGN_KEY="${MYNET_SIGN_KEY:-/opt/secrets/mynet-release-signing/ed25519.key}"
APPLE_NOTARIZE="${APPLE_NOTARIZE:-0}"

sign_one_macho() {
  _f=$1
  [ -f "$_f" ] || return 0
  _tsa="${APPLE_TIMESTAMP_URL:-http://timestamp.apple.com/ts01}"
  if [ "$_tsa" != "none" ]; then
    if "$RCODESIGN_BIN" sign \
      --pem-file "$APPLE_SIGN_DIR/devid.pem" \
      --pem-file "$APPLE_SIGN_DIR/devid.key" \
      --code-signature-flags runtime \
      --timestamp-url "$_tsa" \
      "$_f"; then
      return 0
    fi
    echo "  ⚠ Apple 时间戳服务 ($_tsa) 访问失败，降级为无外部时间戳的 Developer ID 签名：$(basename "$_f")" >&2
  fi
  "$RCODESIGN_BIN" sign \
    --pem-file "$APPLE_SIGN_DIR/devid.pem" \
    --pem-file "$APPLE_SIGN_DIR/devid.key" \
    --code-signature-flags runtime \
    "$_f"
}

cmd_darwin_bin() {
  _target=$1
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
    for _b in mynet mynetd mynet_tray mynet_gateway gnb gnb_ctl gnb_crypto gnb_es utcd; do
      if [ -f "$_target/$_b" ]; then
        sign_one_macho "$_target/$_b"
      fi
    done
  fi
}

cmd_darwin_pkg() {
  _pkg=$1
  [ -f "$_pkg" ] || return 0
  [ -n "$RCODESIGN_BIN" ] || return 0
  if [ ! -f "$APPLE_SIGN_DIR/devid-installer.pem" ] || [ ! -f "$APPLE_SIGN_DIR/devid-installer.key" ]; then
    echo "  ℹ 未检测到 devid-installer.{pem,key}，跳过 .pkg 外壳签名（小范围发布不阻塞）"
    return 0
  fi
  echo "▸ rcodesign 签名 .pkg：$(basename "$_pkg")"
  _signed="${_pkg}.signed"
  "$RCODESIGN_BIN" sign \
    --pem-file "$APPLE_SIGN_DIR/devid-installer.pem" \
    --pem-file "$APPLE_SIGN_DIR/devid-installer.key" \
    --timestamp-url http://timestamp.apple.com/ts01 \
    "$_pkg" "$_signed"
  mv "$_signed" "$_pkg"

  if [ "$APPLE_NOTARIZE" = "1" ] && [ -f "$APPLE_SIGN_DIR/asc-key.json" ]; then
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
  for _f in "$_dist"/mynet_agent_* "$_dist"/mynet_lite_* "$_dist"/mynet_desktop_* "$_dist"/gnb_* "$_dist"/utc_*; do
    [ -f "$_f" ] || continue
    _base=$(basename "$_f")
    case "$_base" in *.SOURCES.txt) continue ;; esac
    case "$_base" in
      *.tar.gz) _ext="tar.gz" ;;
      *)        _ext="${_base##*.}" ;;
    esac
    _prod=""
    for _cand in mynet_agent mynet_lite mynet_desktop gnb utc; do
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
