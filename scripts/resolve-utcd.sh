#!/bin/sh
# Print the directory containing a utcd executable for the installer target.
set -eu

platform=$1
arch=$2
root=$3
explicit=${UTC_DIR:-}
case "$platform" in
  darwin) bin=utcd; legacy=macos ;;
  windows) bin=utcd.exe; legacy=windows ;;
  *) exit 2 ;;
esac

if [ -n "$explicit" ]; then
  dir=$explicit
elif [ -e "$root/${platform}_${arch}/$bin" ]; then
  dir="$root/${platform}_${arch}"
else
  dir="$root/$legacy"
fi

if [ ! -s "$dir/$bin" ] || [ ! -f "$dir/$bin" ]; then
  if [ -n "$explicit" ] || [ "${UTC_REQUIRED:-0}" = 1 ]; then
    echo "✗ 缺少 $platform/$arch UTC 可执行文件: $dir/$bin" >&2
    exit 1
  fi
  exit 0
fi

format=$(LC_ALL=C file -Lb "$dir/$bin")
case "$platform/$arch" in
  windows/amd64) pattern='PE32\+ executable.*x86-64' ;;
  windows/arm64) pattern='PE32\+ executable.*(Aarch64|ARM64)' ;;
  darwin/amd64) pattern='Mach-O 64-bit (x86_64 executable|executable x86_64)' ;;
  darwin/arm64) pattern='Mach-O 64-bit (arm64 executable|executable arm64)' ;;
  darwin/universal)
    pattern='Mach-O 64-bit (arm64 executable|executable arm64)'
    if ! printf '%s\n' "$format" | grep -Eq 'Mach-O 64-bit (x86_64 executable|executable x86_64)'; then
      format="wrong architecture ($format)"
      pattern='^$'
    fi
    ;;
  *) echo "✗ 不支持的 UTC 目标: $platform/$arch" >&2; exit 2 ;;
esac
if ! printf '%s\n' "$format" | grep -Eq "$pattern"; then
  echo "✗ $dir/$bin 与 $platform/$arch 不匹配: $format" >&2
  exit 1
fi

(cd "$dir" && pwd)
