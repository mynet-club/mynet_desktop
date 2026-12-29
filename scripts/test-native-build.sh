#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export PATH="$tmp:$PATH" CALLS="$tmp/calls"
cat > "$tmp/codesign" <<'MOCK'
#!/bin/sh
echo "$1" >> "$CALLS"
case "$1" in
    --verify) test -f "$CALLS.ok" ;;
    --force) touch "$CALLS.ok" ;;
    -dv) exit 1 ;;
    *) exit 2 ;;
esac
MOCK
cat > "$tmp/go" <<'MOCK'
#!/bin/sh
case "$1" in
    build) printf '%s %s %s\n' "$GOOS" "$GOARCH" "$*" > "$CALLS" ;;
    version) cat "$CALLS" ;;
    *) exit 2 ;;
esac
MOCK
cat > "$tmp/file" <<'MOCK'
#!/bin/sh
echo "PE32+ executable (${SUBSYSTEM:-GUI}) x86-64, for MS Windows"
MOCK
chmod +x "$tmp/file" "$tmp/go" "$tmp/codesign"
test_app() { sh "$root/macos/check-app-signature.sh" "$tmp/Demo.app"; }
mkdir -p "$tmp/Demo.app/Contents/_CodeSignature"
touch "$CALLS.ok"
test_app
test "$(cat "$CALLS")" = --verify
rm "$CALLS.ok"
if test_app 2>/dev/null; then exit 1; fi
if grep -q force "$CALLS"; then exit 1; fi
rmdir "$tmp/Demo.app/Contents/_CodeSignature"
test_app
test "$(tail -1 "$CALLS")" = --verify
test -f "$CALLS.ok"
for platform in darwin windows; do
    for version in v0.5.0-rc.24 0.5.0-rc.24; do
        sh "$root/scripts/build-tray.sh" "$platform" amd64 "$tmp/out" "$version" '-s -w'
        extra=''
        if [ "$platform" = windows ]; then extra=' -H=windowsgui'; fi
        grep -F "$platform amd64 build -ldflags -s -w$extra -X main.version=0.5.0-rc.24 " "$CALLS" >/dev/null
    done
done

if SUBSYSTEM=console sh "$root/scripts/build-tray.sh" windows amd64 "$tmp/out" "$version" 2>/dev/null; then
    echo "accepted a console tray" >&2
    exit 1
fi
