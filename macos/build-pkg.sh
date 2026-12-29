#!/bin/sh
# build-pkg.sh — 打 macOS 安装包 .pkg（E-7）
#
# 用法：
#   sh scripts/build-pkg.sh <darwin 产物目录> [version]
#   例：sh macos/build-pkg.sh ../mynet_agent/dist/mynet_agent_darwin_arm64_v1.0.0 v1.0.0
#
# 产物：dist/mynet_agent_darwin_<arch>_<version>.pkg
# 布局：
#   /Applications/MyNet.app          ← 启动台图标（托盘 Agent）
#   /opt/mynet/bin/{mynet,mynetd,mynet_gateway,mynet_tray}（WebUI 已 embed 进 mynetd，无 webui.html）
#   /opt/mynet/share/INSTALL.txt
#
# ⚠️ 本 pkg **不装 launchd plist**：服务装配全部委托 `mynet install`
#    （由它写 club.mynet.mynetd.plist 并 bootstrap）。pkg 只落文件 —— 薄壳原则，
#    即合同 §1「系统登记只有一个 owner：mynet install」。
#
# 安装过程（pkg 的 scripts/）：
#   preinstall  — 停旧服务（club.mynet.mynetd + legacy com.mynet.mynetd），避免文件占用/双实例
#   postinstall — 建 /opt/mynet，调 `mynet install` 装配服务并引导打开 WebUI
set -eu

if [ $# -lt 1 ]; then
  echo "用法: sh build-pkg.sh <darwin 产物目录> [version]" >&2
  exit 2
fi

SRCDIR=$1
VERSION=${2:-v0.0.0-dev}
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
AGENT_DIST=$(cd "$SRCDIR" && pwd)

# kind 归属先于内容检查：目录归属错了就别再报「缺 mynet」误导排查
case "$AGENT_DIST" in
  *mynet-cli_darwin_*|*mynet_agent_darwin_*) ;;
  *)
    echo "✗ $AGENT_DIST 不是 darwin 产物目录（build-pkg 只接受 mynet_agent_darwin_*）" >&2
    exit 1
    ;;
esac

for b in mynet mynetd; do
  if [ ! -f "$AGENT_DIST/$b" ]; then
    echo "✗ 缺 $AGENT_DIST/$b —— 先在 mynet_agent 跑 make dist" >&2
    exit 1
  fi
done

# 来源记录（DC-3）：安装器必须携带与 agent dist 同源的 SOURCES.txt。
SOURCES_TXT="$AGENT_DIST/SOURCES.txt"
if [ ! -s "$SOURCES_TXT" ]; then
  echo "✗ 缺 $SOURCES_TXT —— agent dist 必须带 SOURCES.txt（build-sources.sh 产出）" >&2
  exit 1
fi

# 从产物目录名反推 arch：mynet_agent_darwin_<arch>_<ver>
base=$(basename "$AGENT_DIST")
arch=$(printf '%s' "$base" | sed -nE 's/^(mynet-cli|mynet_agent)_darwin_([^_]+)_.*/\2/p')
[ -n "$arch" ] || arch=universal

DESKTOP_APP=${DESKTOP_APP:-}
GNB_DIR=${GNB_DIR:-}
UTC_DIR=${UTC_DIR:-}
UPDATER_BIN=${UPDATER_BIN:-}
V2_PACKAGES_DIR=${V2_PACKAGES_DIR:-}
bootstrap_hash=""
REQUIRE_V2=${REQUIRE_V2:-0}
TIPS_KB_FILE=${TIPS_KB_FILE:-}
RELEASE_MANIFEST_FILE=${RELEASE_MANIFEST_FILE:-}
if [ -z "$UPDATER_BIN" ] && [ -f "$AGENT_DIST/mynet-updater" ]; then
  UPDATER_BIN="$AGENT_DIST/mynet-updater"
fi
if [ -z "$TIPS_KB_FILE" ] && [ -f "$ROOT/../mynet_ctl/scripts/tips-kb/tips-kb.json" ]; then
  TIPS_KB_FILE="$ROOT/../mynet_ctl/scripts/tips-kb/tips-kb.json"
fi
if [ -n "$DESKTOP_APP" ] && [ ! -d "$DESKTOP_APP" ]; then
  echo "✗ DESKTOP_APP 不存在: $DESKTOP_APP" >&2
  exit 1
fi
if [ -n "$GNB_DIR" ] && [ ! -f "$GNB_DIR/gnb" ]; then
  echo "✗ GNB_DIR 缺少 gnb: $GNB_DIR" >&2
  exit 1
fi
if [ "$REQUIRE_V2" = "1" ] || [ -n "$V2_PACKAGES_DIR" ]; then
  if [ -z "$UPDATER_BIN" ] || [ ! -f "$UPDATER_BIN" ]; then
    echo "✗ v2 安装器缺少 mynet-updater（请设置 UPDATER_BIN 或在 agent dist 中提供 mynet-updater）" >&2
    exit 1
  fi
  if [ -z "$V2_PACKAGES_DIR" ] || [ ! -d "$V2_PACKAGES_DIR" ]; then
    echo "✗ v2 安装器缺少 V2_PACKAGES_DIR 目录（拒绝静默回退平铺安装）" >&2
    exit 1
  fi
  set --
  case "$VERSION" in
    *-rc.*|*-beta*)
      [ "${VERSION#v}" = "$(jq -er '.product_version | ltrimstr("v")' "$ROOT/release-lock.json")" ] ||
        { echo "Native installer version differs from release lock" >&2; exit 1; }
      set -- --lock "$ROOT/release-lock.json" ;;
  esac
  python3 "$ROOT/scripts/package-release-v2.py" check-payload "$@" --directory "$V2_PACKAGES_DIR" \
    --pub "${MYNET_SIGN_PUB:-/opt/secrets/mynet-release-signing/ed25519.pub}" --os darwin --arch "$arch" || exit 1
fi
UTC_DIR=$(sh "$ROOT/scripts/resolve-utcd.sh" darwin "$arch" "${UTC_BIN_ROOT:-$ROOT/../mynet_utc/bin}")

PKG_ID=club.mynet.lite
[ -n "$DESKTOP_APP" ] && PKG_ID=club.mynet.desktop
OUT_DIR="$ROOT/dist"
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT INT TERM

# ── 1. 拼 payload ────────────────────────────────────────────
PAYLOAD="$STAGE/payload"
mkdir -p \
  "$PAYLOAD/opt/mynet/bin" \
  "$PAYLOAD/opt/mynet/share" \
  "$PAYLOAD/Applications"

if [ -z "$V2_PACKAGES_DIR" ]; then
  install -m 0755 "$AGENT_DIST/mynet"         "$PAYLOAD/opt/mynet/bin/"
  install -m 0755 "$AGENT_DIST/mynetd"        "$PAYLOAD/opt/mynet/bin/"
fi
if [ -z "$V2_PACKAGES_DIR" ] && [ -n "$UPDATER_BIN" ] && [ -f "$UPDATER_BIN" ]; then
  install -m 0755 "$UPDATER_BIN"            "$PAYLOAD/opt/mynet/bin/mynet-updater"
fi
if [ -n "$V2_PACKAGES_DIR" ] && [ -d "$V2_PACKAGES_DIR" ]; then
  mkdir -p "$PAYLOAD/opt/mynet/share/v2-packages"
  cp -R "$V2_PACKAGES_DIR"/. "$PAYLOAD/opt/mynet/share/v2-packages/"
  # Pin the verified payload's bootstrap executable in the installer script.
  tar -xOzf "$PAYLOAD/opt/mynet/share/v2-packages/mynet-updater.tgz" bin/mynet-updater > "$STAGE/bootstrap"
  if [ ! -s "$STAGE/bootstrap" ] || ! cmp -s "$STAGE/bootstrap" "$UPDATER_BIN"; then
    echo "✗ 签名小包中的 mynet-updater 与指定构建产物不一致" >&2
    exit 1
  fi
  bootstrap_hash=$(/usr/bin/shasum -a 256 < "$STAGE/bootstrap")
  rm -f "$STAGE/bootstrap"
fi
# 来源记录随包落 share/，装完可核对多仓 SHA（DC-3）
install -m 0644 "$SOURCES_TXT"              "$PAYLOAD/opt/mynet/share/SOURCES.txt"
if [ -n "$TIPS_KB_FILE" ] && [ -f "$TIPS_KB_FILE" ]; then
  install -m 0644 "$TIPS_KB_FILE"           "$PAYLOAD/opt/mynet/share/tips-kb.json"
fi
if [ -n "$RELEASE_MANIFEST_FILE" ] && [ -f "$RELEASE_MANIFEST_FILE" ]; then
  install -m 0644 "$RELEASE_MANIFEST_FILE"  "$PAYLOAD/opt/mynet/share/release-manifest.json"
  if [ -f "${RELEASE_MANIFEST_FILE}.sig" ]; then
    install -m 0644 "${RELEASE_MANIFEST_FILE}.sig" "$PAYLOAD/opt/mynet/share/release-manifest.json.sig"
  fi
fi
if [ -f "$AGENT_DIST/mynet_gateway" ]; then
  install -m 0755 "$AGENT_DIST/mynet_gateway" "$PAYLOAD/opt/mynet/bin/"
fi
if [ -z "$V2_PACKAGES_DIR" ] && [ -n "$GNB_DIR" ]; then
  for gb in gnb gnb_ctl gnb_crypto gnb_es; do
    if [ -f "$GNB_DIR/$gb" ]; then
      install -m 0755 "$GNB_DIR/$gb" "$PAYLOAD/opt/mynet/bin/$gb"
    fi
  done
fi
if [ -n "$UTC_DIR" ] && [ -f "$UTC_DIR/utcd" ]; then
  install -m 0755 "$UTC_DIR/utcd" "$PAYLOAD/opt/mynet/bin/utcd"
fi

if [ -n "$DESKTOP_APP" ]; then
  cp -R "$DESKTOP_APP" "$PAYLOAD/Applications/MyNet Desktop.app"
  # Tauri 2.13 只给可执行文件 linker 签名，不生成 bundle 的 _CodeSignature；
  # 直接进 pkg 会得到 "code has no resources but signature indicates they must be present"。
  # 本地分发统一补一次 ad-hoc 签名（有 Developer ID 时可在 CI 覆盖成正式签名）。
  if command -v codesign >/dev/null 2>&1; then
    codesign --force --deep --sign - "$PAYLOAD/Applications/MyNet Desktop.app" >/dev/null 2>&1 \
      || echo "⚠ ad-hoc 签名失败：安装后仍需手动 codesign（不影响文件落地）" >&2
  fi
else
  if [ -f "$AGENT_DIST/mynet_tray" ]; then
    install -m 0755 "$AGENT_DIST/mynet_tray" "$PAYLOAD/opt/mynet/bin/"
  fi
  APP="$PAYLOAD/Applications/MyNet.app/Contents"
  mkdir -p "$APP/MacOS" "$APP/Resources"
  if [ -f "$AGENT_DIST/mynet_tray" ]; then
    install -m 0755 "$AGENT_DIST/mynet_tray" "$APP/MacOS/MyNet"
  fi
# Use the same rounded icon as build-darwin-app.sh. Never fall back to the square PNG.
ICNS_SRC="$SCRIPT_DIR/../assets/AppIcon.icns"
[ -s "$ICNS_SRC" ] || { echo "Missing AppIcon.icns: run node scripts/build-macos-icon.cjs" >&2; exit 1; }
install -m 644 "$ICNS_SRC" "$APP/Resources/AppIcon.icns"
cat > "$APP/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>MyNet</string>
  <key>CFBundleDisplayName</key><string>MyNet</string>
  <key>CFBundleIdentifier</key><string>club.mynet.tray</string>
  <key>CFBundleExecutable</key><string>MyNet</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIconName</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION#v}</string>
  <key>CFBundleVersion</key><string>${VERSION#v}</string>
  <key>LSMinimumSystemVersion</key><string>11.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
fi

cat > "$PAYLOAD/opt/mynet/share/INSTALL.txt" <<EOF
MyNet Agent ${VERSION} (darwin/${arch})

启动台 / 应用程序：
  /Applications/MyNet.app     托盘（菜单栏图标）

命令行 / 服务：
  /opt/mynet/bin/mynet          执行器
  /opt/mynet/bin/mynetd         常驻通信层
  /opt/mynet/bin/mynet_gateway  边缘网关

服务登记位置（由 mynet install 写入，非 pkg）：
  /Library/LaunchDaemons/club.mynet.mynetd.plist

服务管理：
  sudo launchctl kickstart -k system/club.mynet.mynetd
  sudo launchctl bootout    system/club.mynet.mynetd
  tail -f /var/log/mynet/mynetd.log

下一步（节点身份）：
  1) sudo /opt/mynet/bin/mynet setup --local --node-id <id>
  2) open http://127.0.0.1:8096/ui/
EOF

# ── 2. scripts/（preinstall / postinstall）────────────────────
SCRIPTS="$STAGE/scripts"
mkdir -p "$SCRIPTS"
cp "$SCRIPT_DIR/scripts/preinstall"  "$SCRIPTS/preinstall"
cp "$SCRIPT_DIR/scripts/postinstall" "$SCRIPTS/postinstall"
# 注入版本与 v2 门禁标记，确保 postinstall 执行 native-apply 且不静默回退平铺安装。
_is_desktop=0
[ -n "$DESKTOP_APP" ] && _is_desktop=1
_req_v2="$REQUIRE_V2"
[ -n "$V2_PACKAGES_DIR" ] && _req_v2=1
{
  printf '#!/bin/sh\n'
  printf 'MYNET_DESKTOP_PKG=%s\n' "$_is_desktop"
  printf 'MYNET_VERSION=%s\n' "'${VERSION}'"
  printf 'MYNET_REQUIRE_V2=%s\n' "$_req_v2"
  printf 'MYNET_BOOTSTRAP_SHA256=%s\n' "${bootstrap_hash%% *}"
  tail -n +2 "$SCRIPTS/postinstall"
} > "$SCRIPTS/postinstall.meta"
mv "$SCRIPTS/postinstall.meta" "$SCRIPTS/postinstall"
# 安装期托盘互斥清理（Desktop 与 Lite 不共存双托盘）。
#
# ⚠️ 必须插在 postinstall 的 `exit 0` **之前**：直接 `>>` 会追加到 exit 之后，
# 脚本永远不会执行到 —— 2026-12-12 全新安装实测就是这段成了死代码。
if [ -n "$DESKTOP_APP" ]; then
  MUTEX="$SCRIPTS/postinstall.mutex"
  cat > "$MUTEX" <<'MUTEX_EOF'

# Desktop 版安装收尾：再清一次旧 Lite 托盘（启动期可能被 launchd 拉起过），防止双托盘。
# 进程名有两个：/opt/mynet/bin/mynet_tray 与 MyNet.app 里的 MacOS/MyNet；
# 只 pkill 前者会漏掉从启动台打开的旧 Lite。
_cu=$(stat -f%Su /dev/console 2>/dev/null || true)
if [ -n "${_cu:-}" ] && [ "${_cu}" != "root" ]; then
  _uid=$(id -u "$_cu" 2>/dev/null || true)
  if [ -n "${_uid:-}" ]; then
    launchctl bootout "gui/${_uid}/club.mynet.tray" 2>/dev/null || true
  fi
fi
pkill -TERM -x mynet_tray 2>/dev/null || true
pkill -TERM -f "/Applications/MyNet.app/Contents/MacOS/MyNet" 2>/dev/null || true
rm -f /opt/mynet/bin/mynet_tray
rm -rf /Applications/MyNet.app
rm -f /Library/LaunchAgents/club.mynet.tray.plist
MUTEX_EOF
  if [ "$(tail -n 1 "$SCRIPTS/postinstall")" != "exit 0" ]; then
    echo "✗ postinstall 末行不是 exit 0：互斥块会成死代码，拒绝出包" >&2
    exit 1
  fi
  sed '$d' "$SCRIPTS/postinstall" > "$SCRIPTS/postinstall.new"
  cat "$MUTEX" >> "$SCRIPTS/postinstall.new"
  printf '\nexit 0\n' >> "$SCRIPTS/postinstall.new"
  mv "$SCRIPTS/postinstall.new" "$SCRIPTS/postinstall"
  rm -f "$MUTEX"
else
  cat >> "$SCRIPTS/postinstall" <<'MUTEX_EOF'

# Lite 版安装收尾：移除旧 Desktop 应用，防止双托盘
pkill -TERM -x mynet-desktop 2>/dev/null || true
rm -rf "/Applications/MyNet Desktop.app"
MUTEX_EOF
fi
chmod 0755 "$SCRIPTS/preinstall" "$SCRIPTS/postinstall"

# ── 3. pkgbuild（macOS 原生）或 xar + cpio + mkbom（Linux 构建机）──
mkdir -p "$OUT_DIR"
if [ -n "$DESKTOP_APP" ]; then
  PKG="$OUT_DIR/mynet_darwin_${arch}_${VERSION}.pkg"
else
  PKG="$OUT_DIR/mynet-lite_darwin_${arch}_${VERSION}.pkg"
fi

if command -v pkgbuild >/dev/null 2>&1; then
  # 禁止 Installer 的 bundle relocation：机器上若存在同 CFBundleIdentifier 的
  # 其它 .app 副本（开发构建产物、~/Downloads 残留），Installer 会把包内容装到
  # 那个路径，/Applications 反而没有 —— 2026-12-12 本机全新安装实测装进了
  # target/release/bundle/macos/。用 --analyze 生成 component plist，把所有
  # .app 条目的 BundleIsRelocatable 设为 false，强制落到 --install-location。
  COMPONENT_PLIST=""
  if [ -d "$PAYLOAD/Applications/MyNet Desktop.app" ] || [ -d "$PAYLOAD/Applications/MyNet.app" ]; then
    _cp="$STAGE/Components.plist"
    if pkgbuild --root "$PAYLOAD" --analyze "$_cp" >/dev/null 2>&1; then
      _n=$(/usr/libexec/PlistBuddy -c "Print" "$_cp" 2>/dev/null | grep -c "RootRelativeBundlePath" || true)
      _i=0
      while [ "$_i" -lt "$_n" ]; do
        _rel=$(/usr/libexec/PlistBuddy -c "Print :$_i:RootRelativeBundlePath" "$_cp" 2>/dev/null || true)
        case "$_rel" in
          *.app)
            if ! /usr/libexec/PlistBuddy -c "Set :$_i:BundleIsRelocatable false" "$_cp" 2>/dev/null; then
              /usr/libexec/PlistBuddy -c "Add :$_i:BundleIsRelocatable bool false" "$_cp" 2>/dev/null || true
            fi
            ;;
        esac
        _i=$((_i+1))
      done
      COMPONENT_PLIST="$_cp"
    fi
  fi

  # --ownership recommended：root:wheel，与系统目录一致
  set -- --root "$PAYLOAD" \
    --scripts "$SCRIPTS" \
    --identifier "$PKG_ID" \
    --version "${VERSION#v}" \
    --install-location / \
    --ownership recommended
  [ -n "$COMPONENT_PLIST" ] && set -- "$@" --component-plist "$COMPONENT_PLIST"
  pkgbuild "$@" "$PKG"
else
  XAR_BIN=$(command -v xar 2>/dev/null || ([ -x /opt/osxcross/bin/xar ] && echo /opt/osxcross/bin/xar) || true)
  MKBOM_BIN=$(command -v mkbom 2>/dev/null || ([ -x /usr/local/bin/mkbom ] && echo /usr/local/bin/mkbom) || true)
  if [ -z "$XAR_BIN" ] || [ -z "$MKBOM_BIN" ] || ! command -v cpio >/dev/null 2>&1; then
    echo "✗ 无 pkgbuild 且缺少 Linux 组包工具（需要 xar、mkbom、cpio）" >&2
    exit 1
  fi

  FLAT="$STAGE/flat"
  mkdir -p "$FLAT"

  # 1) Payload & Scripts (odc cpio + gzip, owner root:wheel = 0:0)
  (cd "$PAYLOAD" && find . | cpio -o --format odc --owner 0:0 2>/dev/null | gzip -c > "$FLAT/Payload")
  (cd "$SCRIPTS" && find . | cpio -o --format odc --owner 0:0 2>/dev/null | gzip -c > "$FLAT/Scripts")

  # 2) Bom (uid=0, gid=0)
  "$MKBOM_BIN" -u 0 -g 0 "$PAYLOAD" "$FLAT/Bom"

  # 3) PackageInfo
  NUM_FILES=$(find "$PAYLOAD" | wc -l | tr -d ' ')
  INSTALL_KB=$(du -sk "$PAYLOAD" | awk '{print $1}')
  cat > "$FLAT/PackageInfo" <<PKGINFO
<?xml version="1.0" encoding="utf-8"?>
<pkg-info format-version="2" identifier="${PKG_ID}" version="${VERSION#v}" install-location="/" auth="root">
  <payload numberOfFiles="${NUM_FILES}" installKBytes="${INSTALL_KB}"/>
  <scripts>
    <preinstall file="./preinstall"/>
    <postinstall file="./postinstall"/>
  </scripts>
</pkg-info>
PKGINFO

  # 4) xar 封装为标准 macOS flat component .pkg
  rm -f "$PKG"
  (cd "$FLAT" && "$XAR_BIN" --compression none -cf "$PKG" Bom PackageInfo Payload Scripts)
fi

# 来源 sidecar：无 xar/hdiutil 环境下也能复核（check-installer-sources.sh 优先读它）
cp "$SOURCES_TXT" "${PKG}.SOURCES.txt"

echo "✓ $PKG"
echo "✓ ${PKG}.SOURCES.txt（来源 sidecar）"
ls -la "$PKG" "${PKG}.SOURCES.txt"
