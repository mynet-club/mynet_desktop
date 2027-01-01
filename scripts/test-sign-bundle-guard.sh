#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")" && pwd)
d=$(mktemp -d)
trap 'rm -f "$d/test.pkg"; unlink "$d/link"; rmdir "$d/Example.app/Contents/MacOS" "$d/Example.app/Contents" "$d/Example.app" "$d"' EXIT
mkdir -p "$d/Example.app/Contents/MacOS"
ln -s "$d/Example.app/Contents/MacOS" "$d/link"
for target in "$d/Example.app" "$d/Example.app/Contents/MacOS/main" "$d/link/main"; do
  if sh "$root/sign-release.sh" darwin-bin "$target"; then exit 1; fi
done
APPLE_SIGN_DIR="$d" sh "$root/sign-release.sh" darwin-bin "$d"
printf fixture > "$d/test.pkg"
if APPLE_SIGN_DIR="$d" RCODESIGN_BIN=/usr/bin/false sh "$root/sign-release.sh" darwin-pkg "$d/test.pkg"; then
  echo "missing installer credentials must block distribution" >&2
  exit 1
fi
