#!/bin/sh
# test-release-publish.sh — D01–D06 离线可执行行为测试套件（不访问真实 CTL 或 GitHub）
set -eu

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
PUBLISH="$ROOT/scripts/publish-ctl-release.sh"
VERIFY_VER="$ROOT/scripts/verify-release-versions.sh"

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT INT TERM

PASS=0
FAIL=0

pass() { printf '  ✓ %s\n' "$1"; PASS=$((PASS + 1)); }
fail() { printf '  ✗ %s\n' "$1" >&2; FAIL=$((FAIL + 1)); }

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

# 构造离线模拟 curl 和 verify-artifact 工具
BIN="$T/bin"
mkdir -p "$BIN"

cat > "$BIN/curl" <<'MOCKCURL'
#!/usr/bin/env python3
import json, os, sys

args = sys.argv[1:]
state_file = os.environ["MOCK_CTL_STATE"]
log_file = os.environ["MOCK_CTL_LOG"]
mode = os.environ.get("MOCK_CTL_MODE", "normal")

has_http11 = "--http1.1" in args
has_max_time = "--max-time" in args

out_file = None
write_fmt = None
url = None
form_fields = {}
upload_file = None

i = 0
while i < len(args):
    a = args[i]
    if a == "-o" and i + 1 < len(args):
        out_file = args[i + 1]; i += 2
    elif a == "-w" and i + 1 < len(args):
        write_fmt = args[i + 1]; i += 2
    elif a == "-F" and i + 1 < len(args):
        kv = args[i + 1]
        k, v = kv.split("=", 1)
        if k == "file" and v.startswith("@"):
            upload_file = v[1:]
        else:
            form_fields[k] = v
        i += 2
    elif a.startswith("http://") or a.startswith("https://"):
        url = a; i += 1
    else:
        i += 1

with open(state_file, "r", encoding="utf-8") as f:
    state = json.load(f)

method = "POST" if ("/api/v2/releases" in (url or "") or "/api/v2/release-manifests" in (url or "")) else "GET"
with open(log_file, "a", encoding="utf-8") as lf:
    lf.write(json.dumps({
        "method": method,
        "url": url,
        "http11": has_http11,
        "max_time": has_max_time,
        "form": form_fields,
        "file": os.path.basename(upload_file) if upload_file else None,
    }) + "\n")

def respond(code, body_str):
    if out_file:
        with open(out_file, "w", encoding="utf-8") as of:
            of.write(body_str)
    if write_fmt == "%{http_code}":
        sys.stdout.write(str(code))

if method == "GET":
    # mode overrides for D03 / D04
    if mode in ("empty_object", "bad_404", "no_channel", "no_checksums"):
        cases = {"empty_object": (200, "{}"), "bad_404": (404, "<html>404</html>"),
                 "no_channel": (200, '{"versions":{"v0.5.0-rc.6":{"checksums":{}}}}'),
                 "no_checksums": (200, '{"versions":{"v0.5.0-rc.6":{"channel":"beta"}}}')}
        respond(*cases[mode])
        sys.exit(0)
    if mode == "get_timeout":
        sys.exit(28)
    if mode == "get_500":
        respond(500, "internal error")
        sys.exit(0)
    if mode == "get_invalid_json":
        respond(200, "{not-valid-json")
        sys.exit(0)
    if mode == "post_then_get_fail" and state.get("post_attempts", 0) > 0:
        sys.exit(28)
    if "/release-manifest.json" in (url or ""):
        ver_key = url.split("/releases/")[1].split("/")[0]
        saved = state.get("release_manifests", {}).get(ver_key)
        if saved is None:
            respond(404, json.dumps({"message": "Not found"}))
        else:
            respond(200, saved)
        sys.exit(0)
    # Extract product from /d/<prod>/manifest.json
    prod = url.split("/d/")[1].split("/")[0]
    manifest = state.get("manifests", {}).get(prod)
    if manifest is None:
        respond(404, json.dumps({"message": "No releases found for product: " + prod}))
    else:
        respond(200, json.dumps(manifest))
    sys.exit(0)

# POST /api/v2/release-manifests
import hashlib
if "/api/v2/release-manifests" in (url or ""):
    mpath = form_fields["manifest"][1:]
    raw = open(mpath, "r", encoding="utf-8").read()
    state.setdefault("release_manifests", {})[form_fields["version"]] = raw
    with open(state_file, "w", encoding="utf-8") as f:
        json.dump(state, f)
    respond(201, json.dumps({"ok": True}))
    sys.exit(0)

# POST /api/v2/releases
state["post_attempts"] = state.get("post_attempts", 0) + 1
prod = form_fields["product"]
ver = form_fields["version"]
ch = form_fields["channel"]
fname = os.path.basename(upload_file)
with open(upload_file, "rb") as uf:
    fsha = hashlib.sha256(uf.read()).hexdigest()

def register():
    m = state.setdefault("manifests", {}).setdefault(prod, {"project": prod, "channel": ch, "versions": {}})
    v = m.setdefault("versions", {}).setdefault(ver, {"channel": ch, "checksums": {}})
    v.setdefault("checksums", {})[fname] = fsha
    item = {"file": fname, "signature": form_fields["signature"], "sha256": fsha, "channel": ch}
    if "tauri_updater_file" in form_fields:
        with open(form_fields["tauri_updater_file"][1:], "rb") as stream:
            item["updater_sha256"] = hashlib.sha256(stream.read()).hexdigest()
        item["updater_signature"] = form_fields["tauri_updater_signature"]
    elif "tauri_updater_signature" in form_fields:
        item["updater_sha256"] = fsha
        item["updater_signature"] = form_fields["tauri_updater_signature"]
    v.setdefault("artifacts", []).append(item)

if mode == "post_lost_response":
    register()
    with open(state_file, "w", encoding="utf-8") as f:
        json.dump(state, f)
    sys.exit(56)  # recv failure after server committed
elif mode == "post_conflict_diff_sha":
    m = state.setdefault("manifests", {}).setdefault(prod, {"project": prod, "channel": ch, "versions": {}})
    v = m.setdefault("versions", {}).setdefault(ver, {"channel": ch, "checksums": {}})
    register()
    v["checksums"][fname] = "deadbeef" * 8
    v["artifacts"][-1]["sha256"] = "deadbeef" * 8
    with open(state_file, "w", encoding="utf-8") as f:
        json.dump(state, f)
    respond(409, '{"error":"conflict"}')
    sys.exit(0)
elif mode == "post_timeout_then_succeed":
    if state["post_attempts"] == 1:
        with open(state_file, "w", encoding="utf-8") as f:
            json.dump(state, f)
        sys.exit(28)  # timeout, server did NOT register
    register()
    with open(state_file, "w", encoding="utf-8") as f:
        json.dump(state, f)
    respond(200, '{"ok":true}')
    sys.exit(0)
elif mode == "post_then_get_fail":
    with open(state_file, "w", encoding="utf-8") as f:
        json.dump(state, f)
    sys.exit(28)
else:
    register()
    with open(state_file, "w", encoding="utf-8") as f:
        json.dump(state, f)
    respond(200, '{"ok":true}')
    sys.exit(0)
MOCKCURL
chmod +x "$BIN/curl"

cat > "$BIN/mock-verifier" <<'MOCKVER'
#!/usr/bin/env python3
import hashlib, os, sys
args = sys.argv[1:]
if len(args) < 2 or args[0] != "release-sign" or args[1] not in ("verify-artifact", "verify-file"):
    sys.exit(2)
kv = {}
i = 2
while i < len(args):
    if args[i].startswith("--") and i + 1 < len(args):
        kv[args[i]] = args[i + 1]; i += 2
    else:
        i += 1
pub = kv.get("--pub", "")
if pub != "@embedded" and not os.path.isfile(pub):
    sys.stderr.write("missing --pub\n")
    sys.exit(1)
with open(kv["--file"], "rb") as f:
    sha = hashlib.sha256(f.read()).hexdigest()
expected_sig = f"v1:mock:{sha}"
if kv.get("--sig") != expected_sig:
    sys.stderr.write("signature mismatch\n")
    sys.exit(1)
sys.exit(0)
MOCKVER
chmod +x "$BIN/mock-verifier"

PUB="$T/ed25519.pub"
printf 'mock-pub-key\n' > "$PUB"

make_stage() {
  _dir="$1"
  rm -rf "$_dir"
  mkdir -p "$_dir"
  printf 'artifact-a-content' > "$_dir/mynet-cli_darwin_arm64_v0.5.0-rc.6.tgz"
  printf 'artifact-b-content' > "$_dir/mynet-lite_darwin_arm64_v0.5.0-rc.6.tgz"
  _sa=$(sha256_of "$_dir/mynet-cli_darwin_arm64_v0.5.0-rc.6.tgz")
  _sb=$(sha256_of "$_dir/mynet-lite_darwin_arm64_v0.5.0-rc.6.tgz")
  printf 'v1:mock:%s  mynet-cli_darwin_arm64_v0.5.0-rc.6.tgz\n' "$_sa" > "$_dir/signatures.txt"
  printf 'v1:mock:%s  mynet-lite_darwin_arm64_v0.5.0-rc.6.tgz\n' "$_sb" >> "$_dir/signatures.txt"
}

run_publish() {
  _stage="$1"; _state="$2"; _log="$3"; _mode="$4"; _skip="${5:-false}"; _pub="${6:-$PUB}"; _conf="${7:-}"
  : > "$_log"
  PATH="$BIN:$PATH" MOCK_CTL_STATE="$_state" MOCK_CTL_LOG="$_log" MOCK_CTL_MODE="$_mode" \
    sh "$PUBLISH" \
      --stage "$_stage" --version "v0.5.0-rc.6" --channel "beta" --is-stable "0" \
      --ctl-url "https://ctl.mock.test" --ctl-token "tok-dummy" \
      --skip-existing "$_skip" --pub "$_pub" --verifier "$BIN/mock-verifier" \
      --max-retries 3 --retry-delay 0 --max-time 60 \
      ${_conf:+--confirmed-manifest "$_conf"} >/dev/null 2>&1
}

count_posts() {
  grep -c '"method": "POST"' "$1" || true
}

# ── D01: 首次发布 + 幂等重跑 ──
ST1="$T/stage1"; make_stage "$ST1"
STATE1="$T/state1.json"; LOG1="$T/log1.jsonl"; CONF1="$T/conf1.tsv"
printf '{"manifests":{}}' > "$STATE1"
if run_publish "$ST1" "$STATE1" "$LOG1" "normal" "false" "$PUB" "$CONF1" && [ "$(count_posts "$LOG1")" -eq 2 ]; then
  pass "D01a: 首次发布每件产物仅上传一次 (POST=2)"
else
  fail "D01a: 首次发布失败或上传次数异常 (POST=$(count_posts "$LOG1"))"
fi
if run_publish "$ST1" "$STATE1" "$LOG1" "normal" "true" "$PUB" "$CONF1" && [ "$(count_posts "$LOG1")" -eq 0 ] && [ "$(wc -l < "$CONF1" | tr -d ' ')" -eq 2 ]; then
  pass "D01b: 重跑同一批已确认产物零重复上传 (POST=0) 且清单一致"
else
  fail "D01b: 重跑未跳过上传 (POST=$(count_posts "$LOG1"))"
fi

if run_publish "$ST1" "$STATE1" "$LOG1" normal true @embedded "$CONF1" && [ "$(count_posts "$LOG1")" -eq 0 ]; then
  pass "D06: beta uses explicit embedded verifier keys on resume"
else
  fail "D06: embedded verifier key selection"
fi

# GitHub preflight uses exactly the CTL-confirmed set, including both metadata files.
contract="$SCRIPT_DIR/release_contract.py"
cp "$CONF1" "$ST1/ctl_confirmed.tsv"
for asset in "$ST1"/mynet-* "$ST1/signatures.txt"; do
  printf '%s  %s\n' "$(sha256_of "$asset")" "$(basename "$asset")"
done > "$ST1/checksums.txt"
echo '[]' > "$T/gh.json"
python3 "$contract" github "$ST1" beta "$T/gh.json" > "$T/pending"
[ "$(wc -l < "$T/pending")" -eq 4 ] || exit 1
python3 - "$T/pending" "$T/gh.json" "$T/conflict.json" <<'GH'
import hashlib, json, pathlib, sys
paths = [pathlib.Path(s) for s in pathlib.Path(sys.argv[1]).read_text().splitlines()]
assets = [{"name": p.name, "digest": "sha256:" + hashlib.sha256(p.read_bytes()).hexdigest()} for p in paths]
pathlib.Path(sys.argv[2]).write_text(json.dumps(assets))
assets[1]["digest"] = "sha256:" + "0" * 64
pathlib.Path(sys.argv[3]).write_text(json.dumps(assets))
GH
python3 "$contract" github "$ST1" beta "$T/gh.json" > "$T/pending"
if [ ! -s "$T/pending" ] && ! python3 "$contract" github "$ST1" beta "$T/conflict.json" 2>/dev/null; then
  pass "D01c: GitHub identical assets skipped and conflicting digest rejected"
else
  fail "D01c: GitHub digest preflight"
fi

mkdir -p "$T/desktop/updater"
# macOS .pkg 整包直接 minisign（无独立 .app.tar.gz），Windows .exe 保持 updater.zip
for platform in darwin_arm64 windows_amd64; do
  case "$platform" in
    darwin*) ext=pkg ;;
    windows*) ext=exe ;;
  esac
  name="mynet_${platform}_v0.5.0-rc.6.$ext"
  file="$T/desktop/$name"
  printf 'installer-%s' "$platform" > "$file"
  printf 'v1:mock:%s  %s\n' "$(sha256_of "$file")" "$name" >> "$T/desktop/signatures.txt"
  if [ "$ext" = pkg ]; then
    echo VGF1cmk= > "$T/desktop/updater/$name.sig"
  else
    archive="$T/desktop/updater/$name.zip"
    python3 "$contract" package "$file" "$archive"
    echo VGF1cmk= > "$archive.sig"
  fi
done
printf '{"schema":2,"product_version":"v0.5.0-rc.6","channel":"beta"}\n' > "$T/desktop/release-manifest.json"
printf 'v1:mock:%s\n' "$(sha256_of "$T/desktop/release-manifest.json")" > "$T/desktop/release-manifest.json.sig"
echo '{}' > "$T/update.json"
if run_publish "$T/desktop" "$T/update.json" "$T/update.log" normal && [ "$(count_posts "$T/update.log")" -eq 3 ] &&
  run_publish "$T/desktop" "$T/update.json" "$T/update.log" normal && [ "$(count_posts "$T/update.log")" -eq 1 ]; then
  pass "U02: macOS .pkg self-updater + Windows updater.zip + release-manifest.json upload & readback"
else
  fail "U02: updater or release-manifest upload/readback"
fi
printf invalid >> "$archive"
if ! run_publish "$T/desktop" "$T/update.json" "$T/update.log" normal && [ "$(count_posts "$T/update.log")" -eq 0 ]; then
  pass "U03: changed updater archive rejected before resume"
else
  fail "U03: updater mismatch"
fi

# ── D02: 第二个产物 SHA 冲突 -> 第一个产物也不能上传（skip_existing=true & false） ──
ST2="$T/stage2"; make_stage "$ST2"
STATE2="$T/state2.json"; LOG2="$T/log2.jsonl"
python3 - "$STATE1" "$STATE2" <<'PYTEST'
import json, sys
with open(sys.argv[1]) as f:
    data = json.load(f)
del data["manifests"]["mynet-cli"]
v = data["manifests"]["mynet-lite"]["versions"]["v0.5.0-rc.6"]
item = v["artifacts"][0]
item["sha256"] = v["checksums"][item["file"]] = "0" * 64
with open(sys.argv[2], "w") as f:
    json.dump(data, f)
PYTEST
for _sk in true false; do
  if ! run_publish "$ST2" "$STATE2" "$LOG2" "normal" "$_sk" "$PUB" && [ "$(count_posts "$LOG2")" -eq 0 ]; then
    pass "D02 (skip_existing=$_sk): 第2件冲突时非零退出且第1件零上传 (POST=0)"
  else
    fail "D02 (skip_existing=$_sk): 冲突时发生误上传或未退出 (POST=$(count_posts "$LOG2"))"
  fi
done

# ── D03: 清单超时、500、非法 JSON、渠道不匹配均零上传 ──
ST3="$T/stage3"; make_stage "$ST3"
STATE3="$T/state3.json"; LOG3="$T/log3.jsonl"
printf '{"manifests":{}}' > "$STATE3"
for _m in get_timeout get_500 get_invalid_json empty_object bad_404 no_channel no_checksums; do
  if ! run_publish "$ST3" "$STATE3" "$LOG3" "$_m" "true" "$PUB" && [ "$(count_posts "$LOG3")" -eq 0 ]; then
    pass "D03 ($_m): 清单查询异常立即停止且零上传"
  else
    fail "D03 ($_m): 清单异常后仍继续上传"
  fi
done
cat > "$STATE3" <<'JSON'
{"manifests":{"mynet-cli":{"channel":"stable","versions":{"v0.5.0-rc.6":{"channel":"stable","checksums":{}}}}}}
JSON
if ! run_publish "$ST3" "$STATE3" "$LOG3" "normal" "true" "$PUB" && [ "$(count_posts "$LOG3")" -eq 0 ]; then
  pass "D03 (channel_mismatch): 清单实际渠道与目标不符时停止且零上传"
else
  fail "D03 (channel_mismatch): 未拦截实际渠道不匹配"
fi

# ── D04: POST 响应丢失回读恢复、409 冲突停止、超时未登记重试成功、远端未知停止、HTTP/1.1 & max-time ──
ST4="$T/stage4"; make_stage "$ST4"
STATE4="$T/state4.json"; LOG4="$T/log4.jsonl"
printf '{"manifests":{}}' > "$STATE4"
if run_publish "$ST4" "$STATE4" "$LOG4" "post_lost_response" "false" "$PUB" && grep -q '"http11": true' "$LOG4" && grep -q '"max_time": true' "$LOG4"; then
  pass "D04a: POST 响应丢失后回读同 SHA 幂等恢复，且强制 HTTP/1.1 与 max-time"
else
  fail "D04a: POST 响应丢失未能回读恢复"
fi
printf '{"manifests":{}}' > "$STATE4"
if ! run_publish "$ST4" "$STATE4" "$LOG4" "post_conflict_diff_sha" "false" "$PUB"; then
  pass "D04b: POST 409 且远端不同 SHA 时停止"
else
  fail "D04b: POST 409 不同 SHA 未停止"
fi
printf '{"manifests":{}}' > "$STATE4"
if run_publish "$ST4" "$STATE4" "$LOG4" "post_timeout_then_succeed" "false" "$PUB" && [ "$(count_posts "$LOG4")" -eq 3 ]; then
  pass "D04c: POST 超时且远端明确未登记时有界重试成功"
else
  fail "D04c: POST 超时未登记重试行为异常 (POST=$(count_posts "$LOG4"))"
fi
printf '{"manifests":{}}' > "$STATE4"
if ! run_publish "$ST4" "$STATE4" "$LOG4" "post_then_get_fail" "false" "$PUB" && [ "$(count_posts "$LOG4")" -eq 1 ]; then
  pass "D04d: POST 失败且远端状态未知时停止不盲目重试 (POST=1)"
else
  fail "D04d: 状态未知时仍盲目重试 (POST=$(count_posts "$LOG4"))"
fi

# ── D05: 版本与产物完整性校验 + publish-macos-beta.sh 无 rc.5 隐式默认 ──
FAKE_REPO="$T/fake_repo"
mkdir -p "$FAKE_REPO/app/src-tauri" "$T/Fake.app/Contents"
printf '{"version":"0.5.0-rc.6"}\n' > "$FAKE_REPO/app/src-tauri/tauri.conf.json"
printf '[package]\nname = "mynet-desktop"\nversion = "0.5.0-rc.6"\n' > "$FAKE_REPO/app/src-tauri/Cargo.toml"
printf '[[package]]\nname = "mynet-desktop"\nversion = "0.5.0-rc.6"\n' > "$FAKE_REPO/app/src-tauri/Cargo.lock"
cat > "$T/Fake.app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleShortVersionString</key><string>0.5.0-rc.6</string></dict></plist>
PLIST
ST5="$T/stage5"; mkdir -p "$ST5"
for _f in mynet-cli_linux_amd64_v0.5.0-rc.6.tgz mynet-lite_linux_amd64_v0.5.0-rc.6.tgz mynet-cli_linux_arm64_v0.5.0-rc.6.tgz mynet-lite_linux_arm64_v0.5.0-rc.6.tgz; do
  printf 'x' > "$ST5/$_f"
done
if sh "$VERIFY_VER" --version v0.5.0-rc.6 --repo-root "$FAKE_REPO" --app "$T/Fake.app" --stage "$ST5" --targets linux >/dev/null 2>&1; then
  pass "D05a: 版本一致且产物齐全时通过"
else
  fail "D05a: 正常版本校验未通过"
fi
for bad in mynet-cli_linux_amd64_v0.5.0-rc.5.tgz mynet-lite_linux_x86_64_v0.5.0-rc.6.tgz mynet_linux_arm64_v0.5.0-rc.6.pkg; do
  printf 'stale' > "$ST5/$bad"
  if sh "$VERIFY_VER" --version v0.5.0-rc.6 --repo-root "$FAKE_REPO" --stage "$ST5" --targets linux >/dev/null 2>&1; then
    fail "D05: accepted $bad"
  fi
  rm "$ST5/$bad"
done
printf '[[package]]\nname = "mynet-desktop"\nversion = "0.5.0-rc.5"\n' > "$FAKE_REPO/app/src-tauri/Cargo.lock"
if ! sh "$VERIFY_VER" --version v0.5.0-rc.6 --repo-root "$FAKE_REPO" >/dev/null 2>&1; then
  pass "D05b: Cargo.lock 版本不符时拒绝"
else
  fail "D05b: Cargo.lock 版本不符未拦截"
fi
printf '[[package]]\nname = "mynet-desktop"\nversion = "0.5.0-rc.6"\n' > "$FAKE_REPO/app/src-tauri/Cargo.lock"
rm -f "$ST5/mynet-lite_linux_amd64_v0.5.0-rc.6.tgz"
if ! sh "$VERIFY_VER" --version v0.5.0-rc.6 --repo-root "$FAKE_REPO" --stage "$ST5" --targets linux >/dev/null 2>&1; then
  pass "D05c: 缺少任一预期产物时拒绝"
else
  fail "D05c: 缺少预期产物未拦截"
fi
if ! grep -q '^VERSION="v0\.5\.0-rc\.5"' "$ROOT/scripts/publish-macos-beta.sh"; then
  pass "D05d: publish-macos-beta.sh 已移除 rc.5 隐式默认版本"
else
  fail "D05d: publish-macos-beta.sh 仍残留 rc.5 隐式默认"
fi

# ── D06: 缺公钥、无效签名、篡改摘要均不上传 ──
ST6="$T/stage6"; make_stage "$ST6"
STATE6="$T/state6.json"; LOG6="$T/log6.jsonl"
printf '{"manifests":{}}' > "$STATE6"
if ! run_publish "$ST6" "$STATE6" "$LOG6" "normal" "false" "$T/nonexistent.pub" && [ "$(count_posts "$LOG6")" -eq 0 ]; then
  pass "D06a: 缺少 --pub 公钥文件时拒绝且零上传"
else
  fail "D06a: 缺公钥未拦截"
fi
printf 'v1:mock:badbadbad  mynet-cli_darwin_arm64_v0.5.0-rc.6.tgz\n' > "$ST6/signatures.txt"
if ! run_publish "$ST6" "$STATE6" "$LOG6" "normal" "false" "$PUB" && [ "$(count_posts "$LOG6")" -eq 0 ]; then
  pass "D06b: 无效签名时拒绝且零上传"
else
  fail "D06b: 无效签名未拦截"
fi
make_stage "$ST6"
printf 'tampered' >> "$ST6/mynet-cli_darwin_arm64_v0.5.0-rc.6.tgz"
if ! run_publish "$ST6" "$STATE6" "$LOG6" "normal" "false" "$PUB" && [ "$(count_posts "$LOG6")" -eq 0 ]; then
  pass "D06c: 产物摘要变动时验签拒绝且零上传"
else
  fail "D06c: 产物摘要变动未拦截"
fi

# 模拟时间戳失败留下半成品，重试必须使用原输入，普通错误立即失败。
cat > "$BIN/mock-sign" <<'MOCKSIGN'
#!/bin/sh
set -eu
[ "$(cat "$1")" = original ]
echo partial > "$2"
if [ ! -f "$1.attempt" ]; then
  touch "$1.attempt"
  echo "Time-Stamp Protocol error: HTTP error" >&2
  exit 1
fi
echo signed > "$2"
MOCKSIGN
chmod +x "$BIN/mock-sign"
echo original > "$T/sample"
chmod 755 "$T/sample"
if python3 "$SCRIPT_DIR/sign-apple.py" "$BIN/mock-sign" "$T/sample" &&
   [ "$(cat "$T/sample")" = signed ] && [ -x "$T/sample" ] &&
   ! python3 "$SCRIPT_DIR/sign-apple.py" false "$T/sample" &&
   [ "$(cat "$T/sample")" = signed ]; then
  pass "Apple 时间戳重试保留输入和执行权限，普通签名失败不替换产物"
else
  fail "Apple 时间戳重试或失败保护异常"
fi

echo "release-publish 离线行为测试: ${PASS} 通过 / ${FAIL} 失败"
[ "$FAIL" -eq 0 ]
