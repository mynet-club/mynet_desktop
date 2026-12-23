#!/usr/bin/env bash
# publish-desktop-installer.sh — 上传已签名的桌面安装器（.exe / .pkg / .dmg）到 CTL v2 安装器存储并回读校验 SHA-256。
#
# 用法：
#   CTL_TOKEN=... scripts/publish-desktop-installer.sh --edition mynet --file /path/to/mynet_windows_amd64_v0.5.0-rc.16.exe --sig /path/to/file.sig
#   （默认 CTL=https://ctl.mynet.club；未设 CTL_TOKEN 时自动读 $HOME/.config/ctl/gnb-ci-release-upload.token）
set -euo pipefail

CTL_URL="${CTL_URL:-https://ctl.mynet.club}"
EDITION=""
FILE=""
SIG=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --ctl) CTL_URL="$2"; shift 2 ;;
    --edition) EDITION="$2"; shift 2 ;;
    --file) FILE="$2"; shift 2 ;;
    --sig) SIG="$2"; shift 2 ;;
    -h|--help)
      sed -n '2,6p' "$0"
      exit 0
      ;;
    *) echo "未知参数: $1" >&2; exit 2 ;;
  esac
done

[ "$EDITION" = "mynet" ] || [ "$EDITION" = "mynet-lite" ] || [ "$EDITION" = "mynet-cli" ] || {
  echo "✗ --edition 必须是 mynet / mynet-lite / mynet-cli" >&2
  exit 2
}
[ -f "$FILE" ] || { echo "✗ 找不到安装器文件: $FILE" >&2; exit 1; }
[ -z "$SIG" ] && SIG="${FILE}.sig"
[ -f "$SIG" ] || { echo "✗ 找不到签名文件: $SIG" >&2; exit 1; }

if [ -z "${CTL_TOKEN:-}" ]; then
  token_file="${CTL_TOKEN_FILE:-$HOME/.config/ctl/gnb-ci-release-upload.token}"
  [ -s "$token_file" ] || { echo "✗ 缺少 CTL_TOKEN 或 $token_file" >&2; exit 1; }
  CTL_TOKEN="$(cat "$token_file")"
fi

BASENAME="$(basename "$FILE")"
SHA256="$(shasum -a 256 "$FILE" | awk '{print $1}')"
SIGNATURE="$(tr -d '[:space:]' < "$SIG")"
CTL_URL="${CTL_URL%/}"

echo "▸ 上传 $EDITION / $BASENAME (sha256=$SHA256)"
code="$(curl -sS --connect-timeout 15 --max-time 300 \
  -o /tmp/publish-installer-resp.$$ -w '%{http_code}' \
  -H "Authorization: Bearer $CTL_TOKEN" \
  -H "Accept: application/json" \
  -F "edition=$EDITION" \
  -F "sha256=$SHA256" \
  -F "signature=$SIGNATURE" \
  -F "file=@$FILE;filename=$BASENAME" \
  "$CTL_URL/api/v2/bundle-installers")"
cat /tmp/publish-installer-resp.$$ || true
echo ""
rm -f /tmp/publish-installer-resp.$$

case "$code" in
  200|201) echo "✓ 上传完成 (HTTP $code)" ;;
  *) echo "✗ 上传失败 (HTTP $code)" >&2; exit 1 ;;
esac

echo "▸ 回读校验 $CTL_URL/d/v2/$EDITION/installers/$BASENAME"
GOT_SHA="$(curl -fsSL --connect-timeout 15 --max-time 300 "$CTL_URL/d/v2/$EDITION/installers/$BASENAME" | shasum -a 256 | awk '{print $1}')"
if [ "$GOT_SHA" != "$SHA256" ]; then
  echo "✗ 回读 SHA-256 不一致: got=$GOT_SHA want=$SHA256" >&2
  exit 1
fi
echo "✓ 回读校验通过: $CTL_URL/d/v2/$EDITION/installers/$BASENAME ($GOT_SHA)"
