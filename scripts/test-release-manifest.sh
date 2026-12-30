#!/bin/sh
# test-release-manifest.sh — schema 2 release-lock 门禁与 release-manifest.json 生成离线测试
set -eu

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
BUILDER="$ROOT/scripts/build-release-manifest.py"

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

make_git_repo() {
  _dir="$1"
  mkdir -p "$_dir"
  git -C "$_dir" init -q
  git -C "$_dir" config user.email "test@mynet.club"
  git -C "$_dir" config user.name "MyNet Test"
  printf 'hello %s\n' "$(basename "$_dir")" > "$_dir/README.md"
  git -C "$_dir" add README.md
  git -C "$_dir" commit -q -m "init"
  git -C "$_dir" rev-parse HEAD
}

# This test creates disposable repositories. A pre-push hook in a linked
# worktree exports GIT_DIR, which otherwise redirects fixture commits into it.
for var in $(git rev-parse --local-env-vars); do unset "$var"; done

AGENT_REPO="$T/mynet_agent"
GUI_REPO="$T/mynet_gui"
GNB_REPO="$T/mynet_gnb"
AGENT_SHA=$(make_git_repo "$AGENT_REPO")
GUI_SHA=$(make_git_repo "$GUI_REPO")
GNB_SHA=$(make_git_repo "$GNB_REPO")
GNB_SHORT=$(printf '%s' "$GNB_SHA" | cut -c1-7)

# Fake tips-kb.json
KB_FILE="$T/tips-kb.json"
printf '{"version":"v20261216.1","lang":"zh-CN","chunks":[]}\n' > "$KB_FILE"
KB_SHA=$(sha256_of "$KB_FILE")

# Fake utcd
UTCD_ROOT="$T/utcd"
mkdir -p "$UTCD_ROOT/darwin_arm64"
printf 'utcd-darwin-bin' > "$UTCD_ROOT/darwin_arm64/utcd"
UTCD_SHA=$(sha256_of "$UTCD_ROOT/darwin_arm64/utcd")
UTCD_COMMIT="be30a6c7232f90909dc37728f4417a92d42685ba"

LOCK="$T/release-lock.json"
cat > "$LOCK" <<JSON
{
  "schema": 2,
  "product_version": "v0.5.0-rc.13",
  "agent": { "commit": "$AGENT_SHA" },
  "gui": { "commit": "$GUI_SHA" },
  "gnb": { "version": "1.6.9", "ref": "$GNB_SHA", "commit": "$GNB_SHORT" },
  "utcd": { "commit": "$UTCD_COMMIT", "sha256": { "darwin_arm64": "$UTCD_SHA" } },
  "tips_kb": { "version": "v20261216.1", "sha256": "$KB_SHA", "source_path": "/d/kb/tips-kb.json" }
}
JSON

# 1. verify-lock passes when all repos & tips-kb match
if python3 "$BUILDER" verify-lock --lock "$LOCK" --version v0.5.0-rc.13 \
  --agent-dir "$AGENT_REPO" --gui-dir "$GUI_REPO" --gnb-dir "$GNB_REPO" \
  --tips-kb-file "$KB_FILE" >/dev/null 2>&1; then
  pass "M01: release-lock schema 2 全部一致时通过"
else
  fail "M01: 合法 release-lock 校验失败"
fi

# 2. verify-lock rejects version mismatch
if ! python3 "$BUILDER" verify-lock --lock "$LOCK" --version v0.5.0-rc.99 >/dev/null 2>&1; then
  pass "M02: version 与 product_version 不一致时拒绝"
else
  fail "M02: 未拦截 product_version 不一致"
fi

# 3. verify-lock rejects repo HEAD drift
printf 'drift\n' >> "$AGENT_REPO/README.md"
git -C "$AGENT_REPO" commit -q -am "drift"
if ! python3 "$BUILDER" verify-lock --lock "$LOCK" --version v0.5.0-rc.13 \
  --agent-dir "$AGENT_REPO" >/dev/null 2>&1; then
  pass "M03: mynet_agent HEAD 漂移时拒绝"
else
  fail "M03: 未拦截 mynet_agent HEAD 漂移"
fi
git -C "$AGENT_REPO" reset -q --hard "$AGENT_SHA"

# 4. verify-lock rejects tips-kb sha256 tampering
printf '{"version":"v20261216.1","lang":"zh-CN","chunks":[1]}\n' > "$T/tips-kb-bad.json"
if ! python3 "$BUILDER" verify-lock --lock "$LOCK" --version v0.5.0-rc.13 \
  --tips-kb-file "$T/tips-kb-bad.json" >/dev/null 2>&1; then
  pass "M04: tips-kb sha256 不匹配时拒绝"
else
  fail "M04: 未拦截 tips-kb sha256 不匹配"
fi

# 5. generate produces full schema 2 manifest + deterministic gui_tree_sha256 + signed .sig
STAGE="$T/stage"
mkdir -p "$STAGE"
printf 'fake-darwin-pkg' > "$STAGE/mynet_darwin_arm64_v0.5.0-rc.13.pkg"

APP="$T/MyNet Desktop.app"
mkdir -p "$APP/Contents/MacOS"
printf 'fake-desktop-bin' > "$APP/Contents/MacOS/mynet-desktop"

AGENT_DIST="$T/agent_dist"
mkdir -p "$AGENT_DIST/mynet-cli_darwin_arm64_v0.5.0-rc.13"
printf 'mynet-bin' > "$AGENT_DIST/mynet-cli_darwin_arm64_v0.5.0-rc.13/mynet"
printf 'mynetd-embed-bin' > "$AGENT_DIST/mynet-cli_darwin_arm64_v0.5.0-rc.13/mynetd"
printf 'mynet-tray-bin' > "$AGENT_DIST/mynet-cli_darwin_arm64_v0.5.0-rc.13/mynet_tray"
printf 'mynetd-slim-bin' > "$AGENT_DIST/mynetd-slim_darwin_arm64_v0.5.0-rc.13"

mkdir -p "$GNB_REPO/bin/darwin_arm64"
for _gb in gnb gnb_ctl gnb_crypto gnb_es; do
  printf '%s-bin' "$_gb" > "$GNB_REPO/bin/darwin_arm64/$_gb"
done

GUI_DIST="$T/gui_dist"
mkdir -p "$GUI_DIST/assets"
printf '<html></html>' > "$GUI_DIST/index.html"
printf 'console.log(1)' > "$GUI_DIST/assets/app.js"

MOCK_SIGNER="$T/mock-signer"
cat > "$MOCK_SIGNER" <<'SH'
#!/usr/bin/env python3
import hashlib, sys
args = sys.argv[1:]
assert args[0] == "release-sign" and args[1] == "sign-file"
f = args[args.index("--file") + 1]
h = hashlib.sha256(open(f, "rb").read()).hexdigest()
print(f"v1:testkey:{h}")
SH
chmod +x "$MOCK_SIGNER"

OUT="$STAGE/release-manifest.json"
MCP_DIGEST=$(printf 'a%.0s' $(seq 1 64))
if python3 "$BUILDER" generate \
  --lock "$LOCK" --stage "$STAGE" --version v0.5.0-rc.13 --channel beta \
  --out "$OUT" --agent-dist "$AGENT_DIST" \
  --agent-dir "$AGENT_REPO" --gui-dir "$GUI_REPO" --gnb-dir "$GNB_REPO" \
  --utc-root "$UTCD_ROOT" --gui-dist "$GUI_DIST" --darwin-app "$APP" \
  --tips-kb-file "$KB_FILE" --mcp-tools-digest "$MCP_DIGEST" \
  --desktop-commit "$(printf 'b%.0s' $(seq 1 40))" \
  --signer "$MOCK_SIGNER" --sign-key "$T/dummy.key" >/dev/null 2>&1; then
  pass "M05: generate 成功生成 schema 2 release-manifest.json 与 .sig"
else
  fail "M05: generate 执行失败"
fi

if python3 - "$OUT" "$MCP_DIGEST" "$KB_SHA" "$UTCD_SHA" <<'PY'
import json, pathlib, sys
doc = json.loads(pathlib.Path(sys.argv[1]).read_text())
assert doc["schema"] == 2
assert doc["product_version"] == "v0.5.0-rc.13"
assert doc["semver"] == "0.5.0-rc.13"
assert doc["channel"] == "beta"
c = doc["components"]
for k in ("desktop_shell", "agent", "embedded_gui", "tray", "gnb", "utc", "mcp", "tips_kb"):
    assert k in c, f"missing {k}"
assert "executable_sha256" in c["desktop_shell"]["platforms"]["darwin_arm64"]
assert "mynetd_embed_sha256" in c["agent"]["platforms"]["darwin_arm64"]
assert "mynetd_slim_sha256" in c["agent"]["platforms"]["darwin_arm64"]
assert "mynet_sha256" in c["agent"]["platforms"]["darwin_arm64"]
assert "darwin_arm64" in c["tray"]["lite_platforms"]
assert set(c["gnb"]["platforms"]["darwin_arm64"].keys()) == {"gnb", "gnb_ctl", "gnb_crypto", "gnb_es"}
assert c["utc"]["platforms"]["darwin_arm64"]["sha256"] == sys.argv[4]
assert c["mcp"]["tools_digest"] == sys.argv[2]
assert c["tips_kb"]["sha256"] == sys.argv[3]
assert len(c["embedded_gui"]["gui_tree_sha256"]) == 64
PY
then
  pass "M06: release-manifest.json 包含全部 8 类组件与每平台 sha256"
else
  fail "M06: release-manifest.json 字段校验失败"
fi

if [ -s "$OUT.sig" ] && grep -q '^v1:testkey:' "$OUT.sig"; then
  pass "M07: release-manifest.json.sig 正确生成"
else
  fail "M07: release-manifest.json.sig 缺失或格式错误"
fi

# 6. Validate current repo release-lock.json itself is valid schema 2
if python3 "$BUILDER" verify-lock --lock "$ROOT/release-lock.json" --allow-version-mismatch >/dev/null 2>&1; then
  pass "M08: 仓库根目录 release-lock.json 符合 schema 2 规范"
else
  fail "M08: 仓库根目录 release-lock.json 校验失败"
fi

echo "release-manifest 离线行为测试: ${PASS} 通过 / ${FAIL} 失败"
[ "$FAIL" -eq 0 ]
