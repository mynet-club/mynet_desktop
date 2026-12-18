#!/bin/sh
# Exercise an existing PU09 stage against a private Laravel/SQLite CTL.
set -eu
stage=$(cd "${1:?usage: test-package-release-ctl.sh STAGE PUBLIC_KEY [CTL_REPO]}" && pwd)
pub=$(realpath "${2:?provide base64 Ed25519 public key file}")
script_dir=$(cd "$(dirname "$0")" && pwd)
ctl=$(cd "${3:-$script_dir/../../mynet_ctl}" && pwd)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/mynet-pu09-ctl.XXXXXX")
server=
cleanup() {
    if [ -n "$server" ]; then kill "$server" 2>/dev/null || true; fi
    if [ "${KEEP_PU09_CTL:-0}" = "1" ]; then
        printf 'Isolated CTL scratch remains at %s\n' "$scratch"
    else
        python3 -c 'import shutil,sys; shutil.rmtree(sys.argv[1])' "$scratch"
    fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

export PU09_CTL_REPO="$ctl" PU09_CTL_SCRATCH="$scratch" PU09_CTL_PUB="$pub"
export APP_ENV=testing APP_KEY CTL_TOKEN
APP_KEY="base64:$(openssl rand -base64 32)"
export APP_CONFIG_CACHE="$scratch/config-cache.php" APP_ROUTES_CACHE="$scratch/routes-cache.php"
export DB_CONNECTION=sqlite DB_DATABASE="$scratch/ctl.sqlite" DB_URL=
export CACHE_STORE=array SESSION_DRIVER=array QUEUE_CONNECTION=sync LOG_CHANNEL=stderr
CTL_TOKEN="$(openssl rand -hex 32)"
touch "$DB_DATABASE"
mkdir -p "$scratch/storage/framework/cache" "$scratch/storage/framework/views" "$scratch/storage/framework/sessions"
cat > "$scratch/router.php" <<'PHP'
<?php
define('LARAVEL_START', microtime(true));
$repo = getenv('PU09_CTL_REPO');
require "$repo/vendor/autoload.php";
$app = require "$repo/bootstrap/app.php";
$app->useStoragePath(getenv('PU09_CTL_SCRATCH').'/storage');
$app->afterBootstrapping(Illuminate\Foundation\Bootstrap\LoadConfiguration::class, function ($app) {
    $pub = trim(file_get_contents(getenv('PU09_CTL_PUB')));
    $app['config']->set('mynet.release_public_keys', [substr(hash('sha256', base64_decode($pub)), 0, 8) => $pub]);
});
if (PHP_SAPI === 'cli') {
    $app->handleCommand(new Symfony\Component\Console\Input\ArrayInput(['command' => 'migrate', '--force' => true]));
    App\Models\ApiToken::create([
        'token_id' => 9701,
        'name' => 'pu09-loopback-test',
        'token_hash' => hash('sha256', getenv('CTL_TOKEN')),
        'abilities' => ['release:upload'],
        'status' => 1,
    ]);
    exit;
}
$app->handleRequest(Illuminate\Http\Request::capture());
PHP
php "$scratch/router.php" > "$scratch/migrate.log" 2>&1 || { cat "$scratch/migrate.log" >&2; exit 1; }
port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
base="http://127.0.0.1:$port"
php -d upload_max_filesize=256M -d post_max_size=300M -d memory_limit=512M \
    -S "127.0.0.1:$port" "$scratch/router.php" > "$scratch/server.log" 2>&1 &
server=$!
i=0
until curl -fsS --max-time 2 "$base/d/v2/bundles.json" >/dev/null 2>&1; do
    i=$((i+1))
    if [ "$i" -eq 30 ]; then tail -n 20 "$scratch/server.log" >&2; exit 1; fi
    sleep 1
done
# A fresh SQLite instance lacks immutable builds retained in a successor index.
if [ -n "${PU09_PREVIOUS_STAGE:-}" ]; then
    sh "$script_dir/publish-ctl-release.sh" --package-v2 --stage "$PU09_PREVIOUS_STAGE" --ctl "$base" --pub "$pub"
fi
for attempt in 1 2; do
    if ! sh "$script_dir/publish-ctl-release.sh" --package-v2 --stage "$stage" --ctl "$base" --pub "$pub"; then
        tail -n 28 "$scratch/server.log" >&2
        exit 1
    fi
    python3 - "$stage" "$base" <<'PY'
import json, pathlib, subprocess, sys
stage, base = pathlib.Path(sys.argv[1]), sys.argv[2]
manifests = []
if (stage / "bundle-manifest.json").exists():
    manifests.append(stage / "bundle-manifest.json")
if (stage / "bundles").is_dir():
    manifests.extend(sorted((stage / "bundles").glob("*/bundle-manifest.json")))
for m in manifests:
    doc = json.loads(m.read_bytes())
    edition = doc["edition"]
    for inst in doc["installers"]:
        for legacy in (f"{edition}/manifest.json", f"{edition}/{inst['file']}"):
            code = subprocess.check_output(
                ["curl", "-sS", "-o", "/dev/null", "-w", "%{http_code}", f"{base}/d/{legacy}"]
            ).decode().strip()
            assert code == "404", f"legacy {legacy} returned {code}"
# Verify stable channel is untouched by beta publish
for idx in sorted((stage / "indexes").glob("*.json")):
    doc = json.loads(idx.read_bytes())
    if doc["channel"] == "beta":
        code = subprocess.check_output(
            ["curl", "-sS", "-o", "/dev/null", "-w", "%{http_code}",
             f"{base}/d/v2/{doc['package']}/manifest.json?channel=stable"]
        ).decode().strip()
        assert code == "404", f"stable index for {doc['package']} unexpectedly returned {code}"
catalog = json.loads(subprocess.check_output(["curl", "-fsS", f"{base}/d/v2/bundles.json"]))
assert catalog["schema"] == 2
PY
    echo "PU09 CTL real HTTP publish/readback passed (run $attempt)"
done
