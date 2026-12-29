#!/bin/sh
# Preserve signed bundles. Only a local bundle without a resource seal
# or an existing signing identity may receive an ad-hoc signature.
set -eu
app=${1:?app}
if codesign --verify --strict --deep "$app" 2>/dev/null; then
    exit 0
fi
if [ -e "$app/Contents/_CodeSignature" ] ||
   codesign -dv --verbose=4 "$app" 2>&1 | grep -q '^Authority='; then
    echo "Existing macOS application signature is invalid" >&2
    exit 1
fi
codesign --force --deep --sign - "$app"
codesign --verify --strict --deep "$app"
