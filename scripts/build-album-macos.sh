#!/bin/bash
# Native macOS companion. Can also be built into Contents/Helpers before app signing.
set -eu
cd "$(dirname "$0")/.."
out=${1:?Provide destination .app path}
mkdir -p "$out/Contents/MacOS" "$out/Contents/Resources"
xcrun swiftc -O -target "$(uname -m)-apple-macos13.0" macos/Album/{Archive,Library}.swift -o "$out/Contents/MacOS/MyNetAlbum"
cp assets/AppIcon.icns "$out/Contents/Resources/"
if [ -s assets/Assets.car ]; then
  cp assets/Assets.car "$out/Contents/Resources/"
fi
python3 - "$out/Contents/Info.plist" <<'PY'
import plistlib,sys
with open(sys.argv[1],'wb') as f:
 plistlib.dump(dict(CFBundleIdentifier='club.mynet.album-library',CFBundleName='MyNet 相册备份',
  CFBundleExecutable='MyNetAlbum',CFBundlePackageType='APPL',LSUIElement=True,CFBundleIconFile='AppIcon',
  CFBundleIconName='AppIcon',
  CFBundleShortVersionString='1.0',CFBundleVersion='1',LSMinimumSystemVersion='13.0'),f)
PY
codesign --force --sign "${ALBUM_SIGN_IDENTITY:--}" "$out"
codesign --verify --strict --deep "$out"
