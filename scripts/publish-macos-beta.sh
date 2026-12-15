#!/bin/sh
# publish-macos-beta.sh — 本地一键构建、签名、创建 GitHub Draft prerelease 并触发 beta.yml 发布
#
# 用法：
#   sh scripts/publish-macos-beta.sh --version vX.Y.Z-rc.N [--arch arm64] [--skip-gui] [--skip-build]
#
# 依赖环境变量（可选）：
#   MYNET_SIGN_KEY  Ed25519 签名私钥路径（默认 /opt/secrets/mynet-release-signing/ed25519.key）
#   GH_REPO         目标仓库（默认 mynet-club/mynet_desktop）
set -eu

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
DIST_DIR="$ROOT/dist"

VERSION=""
ARCH="arm64"
SKIP_GUI=0
SKIP_BUILD=0
GH_REPO="${GH_REPO:-mynet-club/mynet_desktop}"
MYNET_SIGN_KEY="${MYNET_SIGN_KEY:-/opt/secrets/mynet-release-signing/ed25519.key}"

while [ $# -gt 0 ]; do
  case "$1" in
    --version)    VERSION="$2"; shift 2 ;;
    --arch)       ARCH="$2"; shift 2 ;;
    --skip-gui)   SKIP_GUI=1; shift ;;
    --skip-build) SKIP_BUILD=1; shift ;;
    -h|--help)    sed -n '2,9p' "$0"; exit 0 ;;
    *) echo "✗ 未知参数: $1" >&2; exit 2 ;;
  esac
done

if [ -z "$VERSION" ]; then
  echo "✗ 必须显式指定 --version vX.Y.Z-rc.N（禁止隐式默认版本号）" >&2
  exit 2
fi

case "$VERSION" in
  v*-rc.*|v*-beta.*) ;;
  *)
    echo "✗ beta.yml 仅接受 vX.Y.Z-beta.N 或 vX.Y.Z-rc.N 格式版本号，当前: $VERSION" >&2
    exit 2
    ;;
esac

[ "$ARCH" = arm64 ] || { echo "beta.yml supports arm64 only" >&2; exit 2; }
for _cmd in gh jq shasum python3; do
  if ! command -v "$_cmd" >/dev/null 2>&1; then
    echo "✗ 缺少必要命令: $_cmd" >&2
    exit 1
  fi
done

if ! gh auth status >/dev/null 2>&1; then
  echo "✗ gh 未登录，请先执行: gh auth login" >&2
  exit 1
fi

if [ "$SKIP_BUILD" -eq 0 ] && [ ! -f "$MYNET_SIGN_KEY" ]; then
  echo "✗ 未找到 Ed25519 签名私钥: $MYNET_SIGN_KEY" >&2
  echo "  请通过 MYNET_SIGN_KEY=/path/to/ed25519.key 指定，或在已有签名产物时加 --skip-build" >&2
  exit 1
fi

echo "▸ [1/4] 准备 macOS ${ARCH} 产物 (${VERSION})"
if [ "$SKIP_BUILD" -eq 0 ]; then
  if [ "$SKIP_GUI" -eq 1 ]; then
    MYNET_SIGN_KEY="$MYNET_SIGN_KEY" sh "$SCRIPT_DIR/release.sh" \
      --target darwin --arch "$ARCH" --version "$VERSION" --skip-gui
  else
    MYNET_SIGN_KEY="$MYNET_SIGN_KEY" sh "$SCRIPT_DIR/release.sh" \
      --target darwin --arch "$ARCH" --version "$VERSION"
  fi
else
  echo "  ℹ 已指定 --skip-build，复用 $DIST_DIR 现有产物"
fi

F_AGENT="mynet-cli_darwin_${ARCH}_${VERSION}.tgz"
F_LITE_TAR="mynet-lite_darwin_${ARCH}_${VERSION}.tgz"
F_LITE_PKG="mynet-lite_darwin_${ARCH}_${VERSION}.pkg"
F_DESKTOP_PKG="mynet_darwin_${ARCH}_${VERSION}.pkg"

for _f in "$F_AGENT" "$F_LITE_TAR" "$F_LITE_PKG" "$F_DESKTOP_PKG"; do
  if [ ! -f "$DIST_DIR/$_f" ]; then
    echo "✗ 缺少发布产物: $DIST_DIR/$_f" >&2
    exit 1
  fi
done

if [ ! -s "$DIST_DIR/signatures.txt" ]; then
  echo "✗ 缺少 Ed25519 签名文件: $DIST_DIR/signatures.txt" >&2
  exit 1
fi

STAGE_DIR=$(mktemp -d)
trap 'rm -rf "$STAGE_DIR"' EXIT INT TERM

APP="$ROOT/app/src-tauri/target/release/bundle/macos/MyNet Desktop.app"
sh "$SCRIPT_DIR/verify-release-versions.sh" --version "$VERSION" --app "$APP" --repo-root "$ROOT"
UPDATE="updater-$F_DESKTOP_PKG.app.tar.gz"
python3 "$SCRIPT_DIR/release_contract.py" package "$APP" "$STAGE_DIR/$UPDATE"
sh "$SCRIPT_DIR/sign-release.sh" tauri-sign "$STAGE_DIR/$UPDATE"
test -s "$STAGE_DIR/$UPDATE.sig"

echo "▸ [2/4] 整理本次发布清单（4 个产物 + signatures.txt + checksums.txt）"
: > "$STAGE_DIR/signatures.txt"
for _f in "$F_AGENT" "$F_LITE_TAR" "$F_LITE_PKG" "$F_DESKTOP_PKG"; do
  cp "$DIST_DIR/$_f" "$STAGE_DIR/$_f"
  _sig_line=$(awk -v f="$_f" '$2 == f { print $0 }' "$DIST_DIR/signatures.txt")
  if [ -z "$_sig_line" ]; then
    echo "✗ signatures.txt 中缺少 $_f 的签名" >&2
    exit 1
  fi
  printf '%s\n' "$_sig_line" >> "$STAGE_DIR/signatures.txt"
done

(
  cd "$STAGE_DIR"
  shasum -a 256 \
    "$F_AGENT" \
    "$F_LITE_TAR" \
    "$F_LITE_PKG" \
    "$F_DESKTOP_PKG" \
    "$UPDATE" "$UPDATE.sig" signatures.txt > checksums.txt
)

DIGEST=$(shasum -a 256 "$STAGE_DIR/checksums.txt" | awk '{print $1}')
echo "  checksums.txt SHA256: $DIGEST"
ls -lh "$STAGE_DIR/$F_AGENT" "$STAGE_DIR/$F_LITE_TAR" "$STAGE_DIR/$F_LITE_PKG" "$STAGE_DIR/$F_DESKTOP_PKG"

echo "▸ [3/4] 创建 GitHub Draft prerelease (${GH_REPO} @ ${VERSION})"
if gh release view "$VERSION" -R "$GH_REPO" >/dev/null 2>&1; then
  echo "✗ Release ${VERSION} 已存在，请先确认或删除旧 Draft 后再重试" >&2
  exit 1
fi

gh release create "$VERSION" \
  -R "$GH_REPO" \
  --draft \
  --prerelease \
  --title "MyNet ${VERSION} (macOS ${ARCH} beta)" \
  --notes "Automated macOS ${ARCH} beta prerelease (${VERSION})." \
  "$STAGE_DIR/$F_AGENT" \
  "$STAGE_DIR/$F_LITE_TAR" \
  "$STAGE_DIR/$F_LITE_PKG" \
  "$STAGE_DIR/$F_DESKTOP_PKG" \
  "$STAGE_DIR/signatures.txt" \
  "$STAGE_DIR/$UPDATE" "$STAGE_DIR/$UPDATE.sig" \
  "$STAGE_DIR/checksums.txt"

RELEASE_ID=$(gh api "repos/${GH_REPO}/releases" --jq \
  ".[] | select(.tag_name == \"${VERSION}\" and .draft == true) | .id" | head -n 1)

if [ -z "$RELEASE_ID" ]; then
  echo "✗ 未能从 GitHub API 获取 ${VERSION} 的 draft release_id" >&2
  exit 1
fi
echo "  draft release_id: $RELEASE_ID"

echo "▸ [4/4] 触发 beta.yml 验签、变体门禁与 CTL beta 发布"
gh workflow run beta.yml \
  -R "$GH_REPO" \
  -f "release_id=${RELEASE_ID}" \
  -f "digest=${DIGEST}"

echo "✓ 已触发 beta.yml！可用以下命令查看流水线进度："
echo "  gh run list -R ${GH_REPO} --workflow beta.yml --limit 3"
echo "  gh run watch -R ${GH_REPO}"
