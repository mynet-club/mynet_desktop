#!/bin/sh
# Internal osxcross validation only. Strip invalidates the linker's signature.
set -eu
test "${MYNET_GNB_TEST_ADHOC:-}" = 1
test "$#" = 1
case "$1" in gnb|gnb_ctl|gnb_es|gnb_crypto) ;; *) exit 2 ;; esac
case "$GNB_TEST_ARCH" in
  arm64) arch=arm64 ;;
  amd64) arch=x86_64 ;;
  *) exit 2 ;;
esac
set -- "${OSXCROSS_BIN:-/opt/osxcross/bin}/$arch"-apple-darwin*-strip "$1"
test "$#" = 2
"$1" "$2"
rcodesign sign --timestamp-url none "$2"
