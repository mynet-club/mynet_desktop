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
if [[ ${1:-} == --resume ]]; then
  [[ $# == 2 && $2 == "$base/"*/stage ]] || usage
  stage=$2
else
  [[ $# == 1 || $# == 3 ]] || usage
  version=${1#v}
  [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+-rc\.[0-9]+\.[0-9]+$ ]] || usage
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  snapshot() {
    local repo=$1 ref=$2 sha
    sha=$(git -C "$root/$repo" rev-parse --verify "$ref^{commit}")
    git clone -q --no-checkout --no-local "$root/$repo" "$work/$repo"
    git -C "$work/$repo" checkout -q --detach "$sha"
    git -C "$work/$repo" remote remove origin
    echo "$repo $sha"
  }
  snapshot mynet_agent "${2:-HEAD}"
  snapshot mynet_gui "${3:-HEAD}"
  cp "$here"/{package-release-v2.py,sign-apple.py,sign-release.sh,build-small-beta.sh} "$work/"
  remote=$(ssh "$host" "mktemp -d '$base/small-$version.XXXXXXXX'")
  [[ $remote == "$base/small-$version."???????? ]] || exit 1
  stage=$remote/stage
  echo "Build: $remote"
  rsync -az "$work/" "$host:$remote/"
  ssh -n -o ServerAliveInterval=15 "$host" "cd '$remote' && bash build-small-beta.sh '$version'"
fi
echo "Resume: $0 --resume $stage"
CTL_TOKEN="$CTL_TOKEN" "$here/publish-v2-10020.sh" publish "$stage"
"$here/publish-v2-10020.sh" verify "$stage"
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
