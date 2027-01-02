#!/bin/sh
# Run from the source checkout. Test signed GUI packages locally before remote publication.
set -eu
host=root@192.168.100.20
case "${1:-}" in
  verify|publish) action=$1 ;;
  *) echo "usage: $0 verify|publish <remote-stage-directory>" >&2; exit 2 ;;
esac
stage=${2:-}
lock="$(dirname "$0")/../release-lock.json"
case "${3:-}" in
  "") ;;
  gui-rc30) lock="$(dirname "$0")/../releases/gui-rc30/release-lock.json" ;;
  gui-rc34) lock="$(dirname "$0")/../releases/gui-rc34/release-lock.json" ;;
  native-rc31) lock="$(dirname "$0")/../releases/native-rc31/release-lock.json" ;;
  online-rc35) lock="$(dirname "$0")/../releases/online-rc35/release-lock.json" ;;
  online-rc36) lock="$(dirname "$0")/../releases/online-rc36/release-lock.json" ;;
  online-beta1) lock="$(dirname "$0")/../releases/online-beta1/release-lock.json" ;;
  online-beta2) lock="$(dirname "$0")/../releases/online-beta2/release-lock.json" ;;
  native-rc32) lock="$(dirname "$0")/../releases/native-rc32/release-lock.json" ;;
  updater-1.1.8) lock="$(dirname "$0")/../releases/updater-1.1.8/release-lock.json" ;;
  *) echo "Unknown release lock" >&2; exit 2 ;;
esac
case "$stage" in
  *[!A-Za-z0-9_./-]*|*/../*|*/..) echo "Invalid stage path" >&2; exit 2 ;;
  /opt/mynet-club/artifacts/*) ;;
  *) echo "Expected a stage under /opt/mynet-club/artifacts/" >&2; exit 2 ;;
esac
if [ "$action" = publish ]; then
  : "${CTL_TOKEN:?Set CTL_TOKEN to publish}"
  flag=
else
  flag=--verify-only
  unset CTL_TOKEN
fi
dir=$(ssh "$host" 'mktemp -d /opt/mynet-club/.publish-v2.XXXXXXXX')
case "$dir" in /opt/mynet-club/.publish-v2.????????) ;; *) exit 1 ;; esac
tmp=$(mktemp -d)
cleanup() {
  rm -rf "$tmp"
  ssh -n "$host" "rm -f '$dir/platform-matrix.json' '$dir/gui-regressions.json' '$dir'/gui-tested-*.json '$dir'/installer-tested-*.sha256 '$dir/package-release-v2.py' '$dir/release-lock.json'; rmdir '$dir'" || :
}
trap cleanup EXIT
rsync -az "$(dirname "$0")/package-release-v2.py" "$(dirname "$0")/platform-matrix.json" "$lock" "$host:$dir/"
if [ "$action" = publish ]; then
  # An Ed25519 sidecar cannot substitute for the Apple installer signature.
  if ssh -n "$host" "test -d '$stage/installers'"; then
    rsync -az --include='*.pkg' --exclude='*' "$host:$stage/installers/" "$tmp/installers/"
    for pkg in "$tmp"/installers/*.pkg; do
      [ -f "$pkg" ] || continue
      [ ! -L "$pkg" ] || exit 1
      LC_ALL=C /usr/sbin/pkgutil --check-signature "$pkg" > "$tmp/pkg-status"
      grep -Eq '^[[:space:]]*1[.] Developer ID Installer:' "$tmp/pkg-status" || exit 1
      digest=$(shasum -a 256 "$pkg" | awk '{print $1}')
      printf '%s\n' "$digest" > "$tmp/installer-tested-$digest.sha256"
      rsync -az "$tmp/installer-tested-$digest.sha256" "$host:$dir/"
    done
  fi
fi
if [ "$action" = publish ] && ssh -n "$host" "test -d '$stage/packages/mynet-gui'"; then
  scripts=$(dirname "$0")
  rsync -az "$host:$stage/packages/mynet-gui/" "$tmp/packages/"
  rsync -az "$host:/opt/secrets/mynet-release-signing/ed25519.pub" "$tmp/pub"
  for pkg in "$tmp"/packages/*; do
    PATH="/opt/homebrew/opt/openssl@3/bin:$PATH" env -u CTL_TOKEN python3 "$scripts/gui-regression.py" \
      "$pkg" --pub "$tmp/pub" --receipt "$tmp/result.json"
    digest=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["sha256"])' "$tmp/result.json")
    mv "$tmp/result.json" "$tmp/gui-tested-$digest.json"
  done
  rsync -az "$scripts/gui-regressions.json" "$tmp"/gui-tested-*.json "$host:$dir/"
fi
# Pass the token only via SSH stdin. The remote script and build tree never store it.
printf '%s' "${CTL_TOKEN:-}" | ssh -o ServerAliveInterval=15 "$host" \
  "CTL_TOKEN=\$(cat) python3 '$dir/package-release-v2.py' publish ${flag:-} \
   --lock '$dir/release-lock.json' --stage '$stage' --ctl https://ctl.mynet.club \
   --pub /opt/secrets/mynet-release-signing/ed25519.pub"
