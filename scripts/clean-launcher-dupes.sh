#!/bin/sh
# clean-launcher-dupes.sh — 清掉「启动器 / Spotlight」里重复的 MyNet Desktop
#
# 背景：`cargo tauri build` 把 .app 产在
#   app/src-tauri/target/release/bundle/macos/MyNet Desktop.app
# 这个路径在用户主目录下，会被 Spotlight 索引；同时 pkg 又把安装版放到
# /Applications/MyNet Desktop.app。两处同名同 CFBundleIdentifier，于是
# 启动器里搜 "MyNet Desktop" 会出现两个（点错的那份还可能是不带服务的开发版）。
# 旧 DMG 挂载卷留下的 LaunchServices 登记也会贡献一条失效条目。
#
# 本脚本：
#   1) 列出 LaunchServices 里所有 MyNet Desktop.app 路径；
#   2) 注销 /Applications 以外的登记（含已卸载的 /Volumes/* DMG）；
#   3) 默认 dry-run；`--yes` 才删掉本仓 target 下的构建产物（可 make app-build 重建）。
#
# 用法：
#   sh scripts/clean-launcher-dupes.sh          # 只看会做什么
#   sh scripts/clean-launcher-dupes.sh --yes    # 执行
#
# 注意：不会动 /Applications/MyNet Desktop.app；也不会删用户自己拷到别处的应用
#       （只注销登记，文件保留）。
set -u

APPLY=0
for arg in "$@"; do
  case "$arg" in
    --yes|-y) APPLY=1 ;;
    --dry-run) APPLY=0 ;;
    -h|--help)
      sed -n '2,25p' "$0"
      exit 0
      ;;
    *)
      echo "✗ 未知参数: ${arg}（只支持 --yes / --dry-run）" >&2
      exit 2
      ;;
  esac
done

ROOT=$(cd "$(dirname "$0")/.." && pwd)
LSR=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
CANONICAL="/Applications/MyNet Desktop.app"
APP_BUNDLE="$ROOT/app/src-tauri/target/release/bundle/macos/MyNet Desktop.app"

if [ ! -x "$LSR" ]; then
  echo "✗ 找不到 lsregister: $LSR" >&2
  exit 1
fi

if [ "$APPLY" -eq 1 ]; then
  echo "▸ 模式：执行（--yes）"
else
  echo "▸ 模式：dry-run（只打印；加 --yes 执行）"
fi

# path: ... (0x...) —— lsregister 的稳定行格式
PATHS=$("$LSR" -dump 2>/dev/null \
  | sed -n 's/^path:[[:space:]]*\(.*\) (0x[0-9a-fA-F]*)$/\1/p' \
  | grep -F "MyNet Desktop.app" \
  | sort -u)

printf '%s\n' "$PATHS" | while IFS= read -r p; do
  [ -n "$p" ] || continue
  if [ "$p" = "$CANONICAL" ]; then
    echo "  ✓ 安装版: ${p}（保留）"
    continue
  fi
  echo "  · 重复: $p"
  [ "$APPLY" -eq 1 ] || continue
  "$LSR" -u "$p" 2>/dev/null || true
  if [ "$p" = "$APP_BUNDLE" ] && [ -d "$APP_BUNDLE" ]; then
    echo "    - 删除本仓构建产物（make app-build 可重建）"
    rm -rf "$APP_BUNDLE"
  elif [ "${p#/Volumes/}" != "$p" ]; then
    echo "    - 已注销失效 DMG 登记（卷未挂载，文件无需处理）"
  else
    echo "    - 已注销 LaunchServices 登记（文件保留）"
  fi
done

if [ "$APPLY" -eq 0 ]; then
  echo "▸ Spotlight 命中（kMDItemFSName == 'MyNet Desktop.app'）："
  mdfind "kMDItemFSName == 'MyNet Desktop.app'" 2>/dev/null || true
  echo "（dry-run 结束。执行：sh scripts/clean-launcher-dupes.sh --yes）"
  exit 0
fi

# 只允许删本仓 target 下那一份；loop 在子 shell 里跑过，这里按绝对路径再收一次。
if [ -d "$APP_BUNDLE" ]; then
  case "$APP_BUNDLE" in
    "$ROOT"/app/src-tauri/target/release/bundle/macos/*) rm -rf "$APP_BUNDLE" ;;
    *) echo "✗ 拒绝删除不在本仓构建位的路径: $APP_BUNDLE" >&2; exit 1 ;;
  esac
fi

echo "▸ Spotlight 命中（kMDItemFSName == 'MyNet Desktop.app'）："
HITS=$(mdfind "kMDItemFSName == 'MyNet Desktop.app'" 2>/dev/null || true)
printf '%s\n' "$HITS" | grep -v '^$' || true

count=$(printf '%s\n' "$HITS" | grep -c . || true)
if [ "$count" -le 1 ]; then
  echo "✓ 启动器里应只剩 $CANONICAL"
else
  echo "⚠ Spotlight 仍有多条命中：可能还没重建索引。可重跑本脚本，或在"
  echo "  「系统设置 → Spotlight → 搜索隐私」里临时排除本仓 target/ 目录后重新索引。"
fi
