#!/bin/sh
set -eu

script_dir=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
root="$tmp/artifacts"
mkdir -p "$tmp/bin" "$root/macos" "$root/darwin_amd64" "$root/windows"
cat > "$tmp/bin/file" <<'STUB'
#!/bin/sh
test "$1" = -Lb
cat "$2"
STUB
chmod +x "$tmp/bin/file"
export PATH="$tmp/bin:$PATH"
export UTC_REQUIRED=1
export UTC_DIR=
printf '%s\n' 'Mach-O 64-bit arm64 executable' > "$root/macos/utcd"
printf '%s\n' 'Mach-O 64-bit x86_64 executable' > "$root/darwin_amd64/utcd"
printf '%s\n' 'PE32+ executable (console), x86-64, for MS Windows' > "$root/windows/utcd.exe"

resolve() {
  sh "$script_dir/resolve-utcd.sh" "$@"
}

test "$(resolve darwin arm64 "$root")" = "$root/macos"
test "$(resolve darwin amd64 "$root")" = "$root/darwin_amd64"
test "$(resolve windows amd64 "$root")" = "$root/windows"

expect_failure() {
  expected=$1
  shift
  if resolve "$@" > "$tmp/output" 2>&1; then
    echo "Expected failure for $*" >&2
    exit 1
  fi
  grep -F "$expected" "$tmp/output" >/dev/null
}

expect_failure '缺少' windows amd64 "$tmp/missing"
expect_failure '不匹配' windows arm64 "$root"
rm "$root/darwin_amd64/utcd"
expect_failure '不匹配' darwin amd64 "$root"
test -z "$(UTC_REQUIRED=0 resolve darwin arm64 "$tmp/missing")"
echo 'utcd resolution tests passed'
