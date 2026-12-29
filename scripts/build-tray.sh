#!/bin/sh
# Run from the Agent checkout. Tray has its own main.version.
set -eu
platform=${1:?platform}
arch=${2:?arch}
dest=${3:?output}
version=${4#v}
flags=${5:-}
test -n "$version"
case "$platform" in
    windows) cgo=0; flags="$flags -H=windowsgui" ;;
    darwin)
        cgo=1
        if [ "$(uname -s)" != Darwin ]; then
            case "$arch" in
                arm64) CC=${DARWIN_ARM64_CC:-oa64-clang} ;;
                amd64) CC=${DARWIN_AMD64_CC:-o64-clang} ;;
                *) exit 2 ;;
            esac
            export CC
        fi ;;
    *) exit 2 ;;
esac
GOOS="$platform" GOARCH="$arch" CGO_ENABLED="$cgo" go build \
    -ldflags "$flags -X main.version=$version" -o "$dest" ./cmd/mynet_tray
go version -m "$dest" | grep -F -- "-X main.version=$version" >/dev/null

if [ "$platform" = windows ]; then
    file -b "$dest" | grep -F '(GUI)' >/dev/null || {
        echo "Windows tray must use the GUI subsystem" >&2
        exit 1
    }
fi
