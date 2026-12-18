#!/bin/sh
# 隔离 Laravel CTL 发布与回读演练脚本（使用独立临时 SQLite 与存储目录，绝不触碰正式 CTL）
# 用法：
#   sh scripts/dryrun-ctl-v2-release.sh \
#     [--baseline /path/to/0.5.0-rc.15] \
#     --stage /path/to/0.5.0-rc.16 \
#     [--seed-dir /path/to/0.5.0-rc.14] \
#     [--ctl-repo /opt/mynet-club/mynet_ctl] \
#     [--pub /opt/secrets/mynet-release-signing/ed25519.pub] \
#     [--vendor-dir /path/to/vendor]
set -eu

BASELINE_STAGE=""
CANDIDATE_STAGE=""
SEED_DIR=""
CTL_REPO="${CTL_REPO:-/opt/mynet-club/mynet_ctl}"
PUB_KEY="${PUB_KEY:-/opt/secrets/mynet-release-signing/ed25519.pub}"
VENDOR_DIR="${VENDOR_DIR:-}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PUB_SCRIPT="${PUB_SCRIPT:-$SCRIPT_DIR/package-release-v2.py}"

while [ $# -gt 0 ]; do
  case "$1" in
    --baseline) BASELINE_STAGE="$2"; shift 2 ;;
    --stage) CANDIDATE_STAGE="$2"; shift 2 ;;
    --seed-dir) SEED_DIR="$2"; shift 2 ;;
    --ctl-repo) CTL_REPO="$2"; shift 2 ;;
    --pub) PUB_KEY="$2"; shift 2 ;;
    --vendor-dir) VENDOR_DIR="$2"; shift 2 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done

if [ -z "$CANDIDATE_STAGE" ]; then
  echo "Usage: $0 --stage <candidate-stage-dir> [--baseline <prev-stage-dir>] [--seed-dir <older-stage-dir>] [--ctl-repo <path>] [--pub <pub-key-path>] [--vendor-dir <path>]" >&2
  exit 2
fi

if [ ! -f "$PUB_KEY" ]; then
  echo "Public key not found: $PUB_KEY" >&2
  exit 2
fi

CTL_COPY="$(mktemp -d /tmp/ctl-dryrun-app.XXXXXX)"
SCRATCH="$(mktemp -d /tmp/ctl-dryrun-data.XXXXXX)"
PHP_PID=""
cleanup() {
  [ -n "$PHP_PID" ] && kill "$PHP_PID" 2>/dev/null || true
  rm -rf "$CTL_COPY" "$SCRATCH"
}
trap cleanup EXIT

cp -a "$CTL_REPO/." "$CTL_COPY/"
rm -rf "$CTL_COPY/.git"
if [ -n "$VENDOR_DIR" ] && [ -d "$VENDOR_DIR" ]; then
  cp -a "$VENDOR_DIR" "$CTL_COPY/vendor"
elif [ ! -d "$CTL_COPY/vendor" ]; then
  echo "ERROR: vendor/ not found in $CTL_REPO and --vendor-dir not provided." >&2
  exit 2
fi

mkdir -p \
  "$SCRATCH/storage/app/private/package-artifacts" \
  "$SCRATCH/storage/framework/cache" \
  "$SCRATCH/storage/framework/sessions" \
  "$SCRATCH/storage/framework/views" \
  "$SCRATCH/storage/logs"
: > "$SCRATCH/ctl.sqlite"

# 如提供 --seed-dir 且其中包含归档制品，则预置到隔离存储目录以满足历史索引引用
if [ -n "$SEED_DIR" ] && [ -d "$SEED_DIR/packages" ]; then
  python3 - "$SEED_DIR" "$SCRATCH/storage/app/private/package-artifacts" << 'PYEOF'
import pathlib, shutil, sys
seed_pkgs = pathlib.Path(sys.argv[1]) / "packages"
dst_root = pathlib.Path(sys.argv[2])
for prod_dir in sorted(seed_pkgs.iterdir()):
    if not prod_dir.is_dir():
        continue
    for bid_dir in sorted(prod_dir.iterdir()):
        if not bid_dir.is_dir():
            continue
        tgz, sig = bid_dir / "pkg.tgz", bid_dir / "pkg.tgz.sig"
        if tgz.is_file() and sig.is_file():
            dst = dst_root / prod_dir.name / bid_dir.name
            dst.mkdir(parents=True, exist_ok=True)
            shutil.copy2(tgz, dst / "pkg.tgz")
            shutil.copy2(sig, dst / "pkg.tgz.sig")
PYEOF
fi

# 每次演练生成随机临时 token 与临时 APP_KEY（避免硬编码凭据）
CTL_TOKEN="$(python3 -c 'import secrets; print(secrets.token_urlsafe(24))')"
APP_KEY_VALUE="base64:$(python3 -c 'import base64, os; print(base64.b64encode(os.urandom(32)).decode())')"

cat > "$SCRATCH/router.php" << 'PHP'
<?php
define('LARAVEL_START', microtime(true));
$repo = getenv('DRYRUN_CTL_REPO');
require "$repo/vendor/autoload.php";
$app = require "$repo/bootstrap/app.php";
$app->useStoragePath(getenv('DRYRUN_CTL_SCRATCH').'/storage');
$app->afterBootstrapping(Illuminate\Foundation\Bootstrap\LoadConfiguration::class, function ($app) {
    $pub = trim(file_get_contents(getenv('DRYRUN_CTL_PUB')));
    $app['config']->set('mynet.release_public_keys', [substr(hash('sha256', base64_decode($pub)), 0, 8) => $pub]);
});
if (PHP_SAPI === 'cli') {
    $app->handleCommand(new Symfony\Component\Console\Input\ArrayInput(['command' => 'migrate', '--force' => true]));
    App\Models\ApiToken::create([
        'token_id' => 9701,
        'name' => 'dryrun-release-token',
        'token_hash' => hash('sha256', getenv('CTL_TOKEN')),
        'abilities' => ['release:upload'],
        'status' => 1,
    ]);
    exit;
}
$app->handleRequest(Illuminate\Http\Request::capture());
PHP

export DRYRUN_CTL_REPO="$CTL_COPY" DRYRUN_CTL_SCRATCH="$SCRATCH" DRYRUN_CTL_PUB="$PUB_KEY"
export CTL_TOKEN APP_ENV=testing APP_KEY="$APP_KEY_VALUE"
export DB_CONNECTION=sqlite DB_DATABASE="$SCRATCH/ctl.sqlite"
export APP_CONFIG_CACHE="$SCRATCH/config-cache.php" APP_ROUTES_CACHE="$SCRATCH/routes-cache.php"
export CACHE_STORE=array SESSION_DRIVER=array QUEUE_CONNECTION=sync LOG_CHANNEL=stderr

php "$SCRATCH/router.php" > "$SCRATCH/migrate.log" 2>&1

PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
php -d upload_max_filesize=256M -d post_max_size=260M -d memory_limit=512M \
  -S "127.0.0.1:$PORT" "$SCRATCH/router.php" > "$SCRATCH/php.log" 2>&1 &
PHP_PID=$!
sleep 2

BASE_URL="http://127.0.0.1:$PORT"

if [ -n "$BASELINE_STAGE" ]; then
  echo "=== Step 1: Publish baseline stage ($BASELINE_STAGE) ==="
  python3 "$PUB_SCRIPT" publish --stage "$BASELINE_STAGE" --ctl "$BASE_URL" --pub "$PUB_KEY"
  echo "OK: baseline published"
fi

echo "=== Step 2: Publish candidate stage ($CANDIDATE_STAGE) ==="
python3 "$PUB_SCRIPT" publish --stage "$CANDIDATE_STAGE" --ctl "$BASE_URL" --pub "$PUB_KEY"
echo "OK: candidate published"

echo "=== Step 3: Idempotent re-publish candidate stage ==="
python3 "$PUB_SCRIPT" publish --stage "$CANDIDATE_STAGE" --ctl "$BASE_URL" --pub "$PUB_KEY"
echo "OK: idempotent re-publish"

echo "=== Step 4: Verify HTTP readback & Ed25519 signatures ==="
python3 - "$PORT" "$PUB_KEY" "$CANDIDATE_STAGE" "$PUB_SCRIPT" << 'PYEOF'
import importlib.util, json, pathlib, sys, urllib.request

port, pub_path, stage_path, pub_script = sys.argv[1], pathlib.Path(sys.argv[2]), pathlib.Path(sys.argv[3]), sys.argv[4]
base = f"http://127.0.0.1:{port}"
spec = importlib.util.spec_from_file_location("rel", pub_script)
rel = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rel)

def get(path):
    with urllib.request.urlopen(base + path, timeout=15) as r:
        assert r.status == 200, (path, r.status)
        return r.read()

meta = json.loads((stage_path / "release-stage.json").read_bytes())
channel = meta["channel"]
rel_ver = meta["release_version"]
pub = rel.decode_key(pub_path.read_text())

with rel.signing(public_key=pub) as (_, verify):
    for b in meta["bundles"]:
        t = {k: v for k, v in b["target"].items() if k in ("os", "arch", "libc", "sdk_series", "abi")}
        qs = rel.urlencode({"channel": channel, **t})
        ep = f"/d/v2/{b['edition']}/bundle-manifest.json?{qs}"
        braw = get(ep)
        bsig = get(f"/d/v2/{b['edition']}/bundle-manifest.json.sig?{qs}").decode()
        verify(rel.domain_payload(rel.BUNDLE, braw), bsig)
        bdoc = json.loads(braw)
        assert bdoc["release_version"] == rel_ver, (ep, bdoc["release_version"], rel_ver)
    print(f"PASS [All {len(meta['bundles'])} bundles]: HTTP 200 + Ed25519 verified")

    cat = json.loads(get(f"/d/v2/bundles.json?channel={channel}"))
    entries = cat.get("bundles", cat.get("data", []))
    matched = [e for e in entries if e.get("release_version") == rel_ver]
    print(f"PASS [/d/v2/bundles.json]: total={len(entries)} {rel_ver}={len(matched)}")

    for prod in sorted(meta["indexes"]):
        iraw = get(f"/d/v2/{prod}/manifest.json?channel={channel}")
        isig = get(f"/d/v2/{prod}/manifest.json.sig?channel={channel}").decode()
        verify(rel.domain_payload(rel.INDEX, iraw), isig)
        idoc = json.loads(iraw)
        vers = sorted({c["version"] for c in idoc["candidates"]})
        print(f"PASS [index {prod:14s}]: seq={idoc['sequence']} candidates={len(idoc['candidates'])} versions={vers}")

print("ALL_DRYRUN_ASSERTIONS_PASSED")
PYEOF
