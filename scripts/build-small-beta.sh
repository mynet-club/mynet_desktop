#!/usr/bin/env bash
# Runs in a fresh rsynced directory on the release builder.
set -euo pipefail
B=$PWD
export VERSION=${1:?version} GUI_SOURCE=$B/mynet_gui GUI_DIST=$B/gui-dist/gui
GUI_VERSION=$(jq -er .gui.version release-lock.json)
XFER_COMMIT=$(jq -er .xfer.commit release-lock.json)
XFER_VERSION=$(jq -er .xfer.version release-lock.json)
export GUI_VERSION XFER_COMMIT XFER_VERSION XFER_SOURCE="$B/mynet_xfer"
export XFER_SYSROOT="$B/xfer-sysroot"
sh mynet_agent/scripts/prepare-xfer-glibc231.sh "$XFER_SYSROOT"
export PACKAGE_KEY_FILE=/opt/secrets/mynet-release-signing/ed25519.key
[[ $B == /opt/mynet-club/artifacts/v2-beta/small-* && ! -e stage && -s $PACKAGE_KEY_FILE ]]
trap 'echo "Build failed at line $LINENO. Logs: $B" >&2' ERR
for product in mynet-agent mynet-gui; do
  for suffix in '' .sig; do
    [[ ! -s "$product.json$suffix" ]] || continue
    curl --fail --silent --show-error --retry 3 --max-time 60 \
      "https://ctl.mynet.club/d/v2/$product/manifest.json$suffix?channel=beta" -o "$product.json$suffix"
  done
done
targets=(darwin-arm64 darwin-amd64 linux-amd64 linux-arm64 windows-amd64)
python3 - "${targets[@]}" <<'PY'
import datetime, json, os, sys
now = datetime.datetime.now(datetime.timezone.utc)
def stamp(days):
    return (now + datetime.timedelta(days=days)).strftime('%Y-%m-%dT%H:%M:%SZ')
previous = {p: p+'.json' for p in ('mynet-agent','mynet-gui')}
seq = {}
for p, path in previous.items():
    with open(path) as f:
        index = json.load(f)
    if index['channel'] != 'beta' or index['package'] != p:
        raise SystemExit('Unexpected index: '+p)
    seq[p] = index['sequence'] + 1
    version = os.environ['GUI_VERSION' if p == 'mynet-gui' else 'VERSION']
    if any(c['version'] == version for c in index['candidates']):
        raise SystemExit('Version exists. Resume the existing stage or use a new version.')
packages = ['mynet-agent-'+target for target in sys.argv[1:]] + ['mynet-gui']
with open('spec.json','x') as f:
    json.dump(dict(channel='beta',sequence=1,issued_at=stamp(0),expires_at=stamp(19),
                   previous_indexes=previous,product_sequences=seq,packages=packages,bundles=[]),f)
PY
(cd mynet_agent && go test ./mynet ./mynetd/localapi ./cmd/mynetd ./shared/domain -run 'Share|GatewayDNS|GatewayDns|Proxy|CIDR' > "$B/agent-test.log" 2>&1)
(
  cd mynet_gui
  npm ci --prefer-offline --no-audit --no-fund > "$B/deps.log" 2>&1
  node_modules/.bin/vue-tsc --noEmit > "$B/types.log" 2>&1
  node_modules/.bin/vitest run src/pages/local/LocalSplitPage.test.ts src/pages/extreme src/services/peer src/services/ai > "$B/gui-test.log" 2>&1
  VERSION="$GUI_VERSION" PACKAGE_OUTPUT=$B/mynet-gui sh ../mynet_agent/scripts/package-v2.sh mynet-gui > "$B/gui.log" 2>&1
)
mkdir gui-dist
tar xzf mynet-gui/pkg.tgz -C gui-dist gui
test -f "$GUI_DIST/index.html"
cd mynet_agent
go build -o "$B/pack" ./cmd/mynet-pack
for target in "${targets[@]}"; do
  os=${target%-*}
  arch=${target#*-}
  export PACKAGE_PLATFORM=$os PACKAGE_ARCH=$arch
  dest=$B/mynet-agent-$target
  export PACKAGE_OUTPUT=$dest
  if [[ $os == darwin ]]; then PACKAGE_OUTPUT=$dest.raw; fi
  sh scripts/package-v2.sh mynet-agent > "$dest.log" 2>&1
  if [[ $os == darwin ]]; then
    mkdir "$dest.payload"
    tar xzf "$PACKAGE_OUTPUT/pkg.tgz" -C "$dest.payload" bin
    sh "$B/sign-release.sh" darwin-bin "$dest.payload/bin" >> "$dest.log" 2>&1
    bid=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["build_id"])' "$PACKAGE_OUTPUT/MANIFEST.json")
    "$B/pack" -package mynet-agent -version "$VERSION" -build-id "$bid" -commit "$(git rev-parse HEAD)" \
      -os darwin -arch "$arch" -libc darwin -payload "$dest.payload" -out "$dest" -channel beta \
      -key-file "$PACKAGE_KEY_FILE" -gui-commit "$(git -C "$GUI_SOURCE" rev-parse HEAD)"
  fi
  echo "Built $target"
done
cd "$B"
python3 package-release-v2.py build --lock release-lock.json --spec spec.json --out stage --key "$PACKAGE_KEY_FILE"
