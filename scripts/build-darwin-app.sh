#!/bin/sh
# Build the darwin Tauri shell on the Linux signing runner (default: arm64, supports ARCH=amd64|arm64).
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root/app/src-tauri"
arch=${ARCH:-arm64}
export PATH="/opt/osxcross/bin:$PATH"
case "$arch" in
  arm64)
    target=aarch64-apple-darwin
    export CC_aarch64_apple_darwin=oa64-clang CXX_aarch64_apple_darwin=oa64-clang++
    AR_aarch64_apple_darwin=$(command -v aarch64-apple-darwin25.5-ar)
    export AR_aarch64_apple_darwin
    export CARGO_TARGET_AARCH64_APPLE_DARWIN_LINKER=oa64-clang ;;
  amd64)
    target=x86_64-apple-darwin
    export CC_x86_64_apple_darwin=o64-clang CXX_x86_64_apple_darwin=o64-clang++
    AR_x86_64_apple_darwin=$(command -v x86_64-apple-darwin25.5-ar)
    export AR_x86_64_apple_darwin
    export CARGO_TARGET_X86_64_APPLE_DARWIN_LINKER=o64-clang ;;
  *)
    echo "✗ 不支持的 macOS 架构: $arch（支持 arm64|amd64）" >&2
    exit 2 ;;
esac
export SDKROOT=/opt/osxcross/SDK/MacOSX26.5.sdk MACOSX_DEPLOYMENT_TARGET=13.0
rustup target add "$target"
cargo build --locked --release --target "$target" -j4
dest="$PWD/target/release/bundle/macos/MyNet Desktop.app"
mkdir -p "$dest/Contents/MacOS" "$dest/Contents/Resources"
install -m 755 "target/$target/release/mynet-desktop" "$dest/Contents/MacOS/"
# Build the same unprivileged Xfer receiver for the selected architecture.
workspace=$(dirname "$root")
ffi="$workspace/mynet_xfer"
cargo build --locked --manifest-path "$ffi/Cargo.toml" --target-dir "$ffi/target" --target "$target" --release -p xfer-ffi
case "$arch" in
  arm64) cc=oa64-clang ;;
  amd64) cc=o64-clang ;;
esac
(cd "$workspace/mynet_agent" && CGO_ENABLED=1 CC="$cc" GOOS=darwin GOARCH="$arch" \
  CGO_LDFLAGS="-L$ffi/target/$target/release" go build -tags mynet_xfer -trimpath \
  -o "$dest/Contents/MacOS/mynet-xfer-panel" ./cmd/mynet-xfer-panel)
# Swift companion is built on a Mac with scripts/build-album-macos.sh.
# Cross-builds without it retain the ordinary receiver.
album="$dest/Contents/Helpers/MyNet Album.app"
if [ -n "${MYNET_ALBUM_APP:-}" ]; then
  test -x "$MYNET_ALBUM_APP/Contents/MacOS/MyNetAlbum"
  mkdir -p "$dest/Contents/Helpers"
  rm -rf "$album"
  cp -R "$MYNET_ALBUM_APP" "$album"
elif [ -d "$album" ]; then
  rm -rf "$album"
fi
install -m 644 "$root/assets/AppIcon.icns" "$dest/Contents/Resources/"
if [ -s "$root/assets/Assets.car" ]; then
  install -m 644 "$root/assets/Assets.car" "$dest/Contents/Resources/"
fi
python3 - "$dest" <<'PY'
import json, os, pathlib, plistlib, sys
cfg = json.loads(pathlib.Path('tauri.conf.json').read_text())
info = dict(CFBundleIdentifier=cfg['identifier'], CFBundleExecutable='mynet-desktop',
            CFBundleName=cfg['productName'], CFBundleDisplayName=cfg['productName'],
            CFBundleVersion=cfg['version'], CFBundleShortVersionString=cfg['version'],
            CFBundleIconFile='AppIcon', CFBundleIconName='AppIcon', CFBundlePackageType='APPL',
            LSMinimumSystemVersion=os.environ['MACOSX_DEPLOYMENT_TARGET'],
            NSHighResolutionCapable=True, CFBundleInfoDictionaryVersion='6.0')
pathlib.Path(sys.argv[1], 'Contents', 'Info.plist').write_bytes(plistlib.dumps(info))
PY
apple=${APPLE_SIGN_DIR:-/opt/secrets/apple-signing}
rcodesign sign --timestamp-url "${APPLE_TIMESTAMP_URL:-http://timestamp.apple.com/ts01}" \
  --pem-file "$apple/devid.pem" --pem-file "$apple/devid.key" --code-signature-flags runtime "$dest"
