#!/bin/sh
# Build the native arm64 Tauri shell on the Linux signing runner.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root/app/src-tauri"
target=aarch64-apple-darwin
export PATH="/opt/osxcross/bin:$PATH"
export CC_aarch64_apple_darwin=oa64-clang CXX_aarch64_apple_darwin=oa64-clang++
AR_aarch64_apple_darwin=$(command -v aarch64-apple-darwin25.5-ar)
export AR_aarch64_apple_darwin
export CARGO_TARGET_AARCH64_APPLE_DARWIN_LINKER=oa64-clang
export SDKROOT=/opt/osxcross/SDK/MacOSX26.5.sdk MACOSX_DEPLOYMENT_TARGET=13.0
rustup target add "$target"
cargo build --locked --release --target "$target" -j4
dest="$PWD/target/release/bundle/macos/MyNet Desktop.app"
mkdir -p "$dest/Contents/MacOS" "$dest/Contents/Resources"
install -m 755 "target/$target/release/mynet-desktop" "$dest/Contents/MacOS/"
install -m 644 "$root/assets/AppIcon.icns" "$dest/Contents/Resources/"
python3 - "$dest" <<'PY'
import json, os, pathlib, plistlib, sys
cfg = json.loads(pathlib.Path('tauri.conf.json').read_text())
info = dict(CFBundleIdentifier=cfg['identifier'], CFBundleExecutable='mynet-desktop',
            CFBundleName=cfg['productName'], CFBundleDisplayName=cfg['productName'],
            CFBundleVersion=cfg['version'], CFBundleShortVersionString=cfg['version'],
            CFBundleIconFile='AppIcon.icns', CFBundlePackageType='APPL',
            LSMinimumSystemVersion=os.environ['MACOSX_DEPLOYMENT_TARGET'],
            NSHighResolutionCapable=True, CFBundleInfoDictionaryVersion='6.0')
pathlib.Path(sys.argv[1], 'Contents', 'Info.plist').write_bytes(plistlib.dumps(info))
PY
apple=${APPLE_SIGN_DIR:-/opt/secrets/apple-signing}
rcodesign sign --timestamp-url "${APPLE_TIMESTAMP_URL:-http://timestamp.apple.com/ts01}" \
  --pem-file "$apple/devid.pem" --pem-file "$apple/devid.key" --code-signature-flags runtime "$dest"
