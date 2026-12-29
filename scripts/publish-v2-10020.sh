#!/bin/sh
# Run from the source checkout. Only the publisher crosses SSH, never the stage.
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
cleanup() {
  ssh -n "$host" "rm -f '$dir/package-release-v2.py' '$dir/release-lock.json'; rmdir '$dir'" || :
}
trap cleanup EXIT
rsync -az "$(dirname "$0")/package-release-v2.py" "$lock" "$host:$dir/"
# Pass the token only via SSH stdin. The remote script and build tree never store it.
printf '%s' "${CTL_TOKEN:-}" | ssh -o ServerAliveInterval=15 "$host" \
  "CTL_TOKEN=\$(cat) python3 '$dir/package-release-v2.py' publish ${flag:-} \
   --lock '$dir/release-lock.json' --stage '$stage' --ctl https://ctl.mynet.club \
   --pub /opt/secrets/mynet-release-signing/ed25519.pub"
