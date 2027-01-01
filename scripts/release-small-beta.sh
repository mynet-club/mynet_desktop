#!/usr/bin/env bash
# Build committed desktop Agent + GUI snapshots. No installation or Git push.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
host=root@192.168.100.20
base=/opt/mynet-club/artifacts/v2-beta
usage() {
  echo "usage: $0 VERSION [AGENT_REF GUI_REF] | --resume /opt/mynet-club/artifacts/v2-beta/.../stage" >&2
  exit 2
}
if [[ -z ${CTL_TOKEN:-} ]]; then
  token_file=${CTL_TOKEN_FILE:-$HOME/.config/ctl/gnb-ci-release-upload.token}
  [[ -s $token_file ]] || { echo 'Missing CTL_TOKEN or CTL_TOKEN_FILE' >&2; exit 1; }
  CTL_TOKEN=$(cat "$token_file")
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
if [[ ${1:-} == --resume ]]; then
  [[ $# == 2 && $2 == "$base/"*/stage ]] || usage
  stage=$2
  [[ $stage =~ ^/opt/mynet-club/artifacts/v2-beta/[a-zA-Z0-9._-]+/stage$ && $stage != *..* ]] || usage
else
  [[ $# == 1 || $# == 3 ]] || usage
  version=${1#v}
  [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+-rc\.[0-9]+(\.[0-9]+)?$ ]] || usage
  snapshot() {
    local repo=$1 ref=$2 sha
    sha=$(git -C "$root/$repo" rev-parse --verify "$ref^{commit}")
    git clone -q --no-checkout --no-local "$root/$repo" "$work/$repo"
    git -C "$work/$repo" checkout -q --detach "$sha"
    git -C "$work/$repo" remote remove origin
    echo "$repo $sha"
  }
  cp "$here/../release-lock.json" "$work/"
  lock="$work/release-lock.json"
  [[ "$version" == "$(jq -er .agent.version "$lock")" ]] || { echo "Agent version mismatch" >&2; exit 1; }
  snapshot mynet_agent "${2:-$(jq -er .agent.commit "$lock")}"
  snapshot mynet_gui "${3:-$(jq -er .gui.commit "$lock")}"
  snapshot mynet_xfer "$(jq -er .xfer.commit "$lock")"
  for repo in agent gui xfer; do
    python3 -B "$here/frozen_inputs.py" "$repo" "$work/mynet_$repo"
  done
  cp "$here"/{package-release-v2.py,platform-matrix.json,sign-apple.py,sign-release.sh,build-small-beta.sh} "$work/"
  # shellcheck disable=SC2029
  remote=$(ssh "$host" "mktemp -d '$base/small-$version.XXXXXXXX'")
  [[ $remote == "$base/small-$version."???????? ]] || exit 1
  stage=$remote/stage
  echo "Build: $remote"
  if [[ ${MYNET_LOCAL_PUBLISH:-0} == 1 ]]; then
    for product in mynet-agent mynet-gui; do
      for suffix in '' .sig; do
        curl -fsS --retry 3 --max-time 60 "https://ctl.mynet.club/d/v2/$product/manifest.json$suffix?channel=beta" -o "$work/$product.json$suffix"
      done
    done
  fi
  rsync -az "$work/" "$host:$remote/"
  ssh -n -o ServerAliveInterval=15 "$host" "cd '$remote' && bash build-small-beta.sh '$version'"
fi
echo "Resume: $0 --resume $stage"
if [[ ${MYNET_LOCAL_PUBLISH:-0} == 1 ]]; then
  export PATH="/opt/homebrew/opt/openssl@3/bin:/usr/local/opt/openssl@3/bin:$PATH"
  rsync -az "$host:$stage/" "$work/stage/"
  rsync -az "$host:/opt/secrets/mynet-release-signing/ed25519.pub" "$work/"
  args=(--lock "$here/../release-lock.json" --stage "$work/stage" --ctl https://ctl.mynet.club --pub "$work/ed25519.pub")
  CTL_TOKEN="$CTL_TOKEN" python3 "$here/package-release-v2.py" publish "${args[@]}"
  python3 "$here/package-release-v2.py" publish --verify-only "${args[@]}"
else
  CTL_TOKEN="$CTL_TOKEN" "$here/publish-v2-10020.sh" publish "$stage"
  "$here/publish-v2-10020.sh" verify "$stage"
fi
echo "Beta verified: $stage"

# A local client is optional. Only read the same plan shown by Update Center.
if plan=$(curl -fsS --max-time 15 'http://127.0.0.1:8096/api/v1/upgrade/plan?channel=beta' 2>/dev/null); then
  printf '%s' "$plan" | python3 -c '
import sys,json
doc=json.load(sys.stdin)
plan=doc.get("data",doc)
print("Local update plan:",plan.get("availability","unknown"))
for item in plan.get("changes") or []:
    print(item["package"],item.get("from","-"),"->",item["to"])
' || echo "Could not read local plan" >&2
fi
