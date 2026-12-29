#!/bin/sh
# Run from the Agent checkout. Both native and V2 installers need the same Xfer ABI.
set -eu
os=${1:?platform}
arch=${2:?arch}
output=${3:?output}
flags=${4:?ldflags}
tags=${5:-embed,mynet_xfer}
root=$(cd "$(dirname "$0")/.." && pwd)
case "$os/$arch" in
  darwin/amd64|darwin/arm64)
    export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-13.0}"
    if [ "$(uname -s)" = Darwin ]; then
      CC=${XFER_CC:-clang}
    else
      export PATH="/opt/osxcross/bin:$PATH"
      export SDKROOT="${SDKROOT:-/opt/osxcross/SDK/MacOSX26.5.sdk}"
      cpu=x86_64
      [ "$arch" != arm64 ] || cpu=aarch64
      CC=${XFER_CC:-$cpu-apple-darwin25.5-clang}
      export AR="${XFER_AR:-$cpu-apple-darwin25.5-ar}"
      export CARGO_TARGET_AARCH64_APPLE_DARWIN_LINKER="$CC"
      export CARGO_TARGET_X86_64_APPLE_DARWIN_LINKER="$CC"
    fi ;;
  linux/amd64|linux/arm64)
    : "${XFER_SYSROOT:?prepare the pinned glibc 2.31 sysroots first}"
    export XFER_LINUX_ARCH="$arch"
    CC="$PWD/scripts/xfer-linux-cc"
    tags="$tags,netgo,osusergo"
    flags="$flags -linkmode=external" ;;
  windows/amd64) CC=${XFER_CC:-x86_64-w64-mingw32-gcc} ;;
  *) echo "Unsupported installer daemon target: $os/$arch" >&2; exit 1 ;;
esac
export CC
export XFER_SOURCE="${XFER_SOURCE:-$root/../mynet_xfer}"
check_xfer() {
  python3 -B "$root/scripts/frozen_inputs.py" xfer "$XFER_SOURCE"
}
check_xfer
libdir=$(sh scripts/build-xfer.sh "$os" "$arch")
check_xfer
export CGO_LDFLAGS="-L$libdir ${CGO_LDFLAGS:-}"
GOOS=$os GOARCH=$arch CGO_ENABLED=1 go build -buildvcs=true -tags "$tags" -ldflags "$flags" -o "$output" ./cmd/mynetd
if [ "$os" = linux ]; then
  sh scripts/check-xfer-linux.sh "$output" "$arch"
fi
