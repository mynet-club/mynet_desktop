#!/bin/sh
# publish-ctl-release.sh — 两阶段 CTL 发布决策、验签、预检与幂等回读上传脚本 (D01–D04, D06, Manifest Schema 2)
set -eu

if [ "${1:-}" = "--package-v2" ]; then
  shift
  exec python3 "$(dirname "$0")/package-release-v2.py" publish "$@"
fi

STAGE=""
VER=""
CHANNEL=""
IS_STABLE=""
CTL_URL=""
CTL_TOKEN="${CTL_TOKEN:-}"
SKIP_EXISTING="false"
PUB_KEY=""
VERIFIER=""
MAX_RETRIES=3
RETRY_DELAY=2
MAX_TIME=300
CONFIRMED_MANIFEST=""

while [ $# -gt 0 ]; do
  case "$1" in
    --stage)              STAGE="$2"; shift 2 ;;
    --version)            VER="$2"; shift 2 ;;
    --channel)            CHANNEL="$2"; shift 2 ;;
    --is-stable)          IS_STABLE="$2"; shift 2 ;;
    --ctl-url)            CTL_URL="$2"; shift 2 ;;
    --ctl-token)          CTL_TOKEN="$2"; shift 2 ;;
    --skip-existing)      SKIP_EXISTING="$2"; shift 2 ;;
    --pub)                PUB_KEY="$2"; shift 2 ;;
    --verifier)           VERIFIER="$2"; shift 2 ;;
    --max-retries)        MAX_RETRIES="$2"; shift 2 ;;
    --retry-delay)        RETRY_DELAY="$2"; shift 2 ;;
    --max-time)           MAX_TIME="$2"; shift 2 ;;
    --confirmed-manifest) CONFIRMED_MANIFEST="$2"; shift 2 ;;
    *) echo "✗ 未知参数: $1" >&2; exit 2 ;;
  esac
done

if [ -z "$STAGE" ] || [ -z "$VER" ] || [ -z "$CHANNEL" ] || [ -z "$IS_STABLE" ] || [ -z "$CTL_URL" ] || [ -z "$CTL_TOKEN" ]; then
  echo "✗ 缺少必要参数 (--stage/--version/--channel/--is-stable/--ctl-url/--ctl-token)" >&2
  exit 2
fi

if [ ! -d "$STAGE" ] || [ ! -f "$STAGE/signatures.txt" ]; then
  echo "✗ 缺少阶段目录或 signatures.txt: $STAGE" >&2
  exit 1
fi

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

CONTRACT="$(dirname "$0")/release_contract.py"
[ -x "$VERIFIER" ] || { echo "Missing verifier" >&2; exit 1; }

# load_updater <basename>
# 输出全局变量：
#   updater_hash_file  — 用于校验 CTL updater_sha256 的本地文件
#   updater_upload_file — 若非空则作为 -F tauri_updater_file=@... 上传；为空表示复用主 .pkg
#   updater_sig        — Tauri minisign 签名（非 v1:）
load_updater() {
  updater_hash_file=""
  updater_upload_file=""
  updater_sig=""
  case "$1" in
    mynet_darwin_*.pkg)
      if [ -s "$STAGE/updater/$1.sig" ]; then
        # RC13 主路径：macOS 整包 .pkg 自身作为 Tauri updater 交付件（无需重复上传 .app.tar.gz）
        updater_hash_file="$STAGE/$1"
        updater_upload_file=""
        updater_sig=$(cat "$STAGE/updater/$1.sig")
      elif [ -s "$STAGE/updater/$1.app.tar.gz" ] && [ -s "$STAGE/updater/$1.app.tar.gz.sig" ]; then
        updater_hash_file="$STAGE/updater/$1.app.tar.gz"
        updater_upload_file="$STAGE/updater/$1.app.tar.gz"
        updater_sig=$(cat "$STAGE/updater/$1.app.tar.gz.sig")
      else
        echo "Missing signed updater: $1" >&2
        exit 1
      fi
      ;;
    mynet_windows_*.exe)
      updater_hash_file="$STAGE/updater/$1.zip"
      updater_upload_file="$STAGE/updater/$1.zip"
      [ -s "$updater_hash_file" ] && [ -s "$updater_hash_file.sig" ] || { echo "Missing signed updater: $1" >&2; exit 1; }
      updater_sig=$(cat "$updater_hash_file.sig")
      ;;
    mynet_*) exit 1 ;;
    *) return 0 ;;
  esac
  case "$updater_sig" in ""|v1:*|*[!A-Za-z0-9+/=]*) exit 1 ;; esac
}

WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT INT TERM

# 查询远端清单状态：
#   输出格式: "<state>\t<remote_sha>\t<remote_channel>"
#   state ∈ { PRESENT, ABSENT }
query_remote_artifact() {
  _prod="$1"
  _file="$2"
  _body="$WORK_DIR/manifest_${_prod}.json"
  _meta="$WORK_DIR/manifest_${_prod}.meta"

  if ! curl --http1.1 --connect-timeout 30 --max-time "$MAX_TIME" -sS \
    -o "$_body" -w '%{http_code}' \
    "$CTL_URL/d/${_prod}/manifest.json?channel=${CHANNEL}" > "$_meta"; then
    echo "✗ 查询 CTL 清单失败（网络/超时）: product=${_prod} channel=${CHANNEL}" >&2
    return 1
  fi

  _code=$(cat "$_meta")
  python3 "$CONTRACT" query "$_body" "$_code" "$_prod" "$VER" "$_file" "$CHANNEL" "$sig" "$updater_hash_file" "$updater_sig" || return 1
}

PLAN_FILE="$WORK_DIR/upload_plan.tsv"
: > "$PLAN_FILE"
ARTIFACT_COUNT=0
# Partial batches are allowed for retries. No foreign names or versions.
python3 "$CONTRACT" stage "$STAGE" "$VER" all subset

# ── 阶段 1：全部产物本地校验 + 验签 + 远端预检（零上传） ──
if [ "$PUB_KEY" != "@embedded" ] && [ ! -s "$PUB_KEY" ]; then
  echo "✗ 缺少验签公钥文件 (--pub): ${PUB_KEY:-<empty>}" >&2
  exit 1
fi

HAS_RELEASE_MANIFEST=0
RELEASE_MANIFEST_FILE="$STAGE/release-manifest.json"
RELEASE_MANIFEST_SIG_FILE="$STAGE/release-manifest.json.sig"
RELEASE_MANIFEST_SIG=""
if [ -f "$RELEASE_MANIFEST_FILE" ] || [ -f "$RELEASE_MANIFEST_SIG_FILE" ]; then
  if [ ! -s "$RELEASE_MANIFEST_FILE" ] || [ ! -s "$RELEASE_MANIFEST_SIG_FILE" ]; then
    echo "✗ release-manifest.json 与 release-manifest.json.sig 必须成对存在" >&2
    exit 1
  fi
  RELEASE_MANIFEST_SIG=$(tr -d '\r\n' < "$RELEASE_MANIFEST_SIG_FILE")
  "$VERIFIER" release-sign verify-file \
    --pub "$PUB_KEY" \
    --file "$RELEASE_MANIFEST_FILE" \
    --sig "$RELEASE_MANIFEST_SIG" || {
    echo "✗ release-manifest.json Ed25519 验签失败，中止发布" >&2
    exit 1
  }
  HAS_RELEASE_MANIFEST=1
fi

for f in "$STAGE"/mynet_* "$STAGE"/mynet-lite_* "$STAGE"/mynet-cli_*; do
  [ -f "$f" ] || continue
  b=$(basename "$f")
  case "$b" in
    mynet-cli_*)  prod=mynet-cli ;;
    mynet-lite_*) prod=mynet-lite ;;
    mynet_*)      prod=mynet ;;
    *) echo "✗ 未知产物前缀: $b" >&2; exit 1 ;;
  esac

  ARTIFACT_COUNT=$((ARTIFACT_COUNT + 1))

  rest=${b#"${prod}_"}
  case "$b" in
    *.tar.gz) rest=${rest%.tar.gz} ;;
    *)        rest=${rest%.*} ;;
  esac
  plat=${rest%%_*}
  tail=${rest#*_}
  arch=${tail%%_*}

  sig=$(awk -v f="$b" '$2 == f { print $1; n++ } END { if (n != 1) exit 1 }' "$STAGE/signatures.txt") || {
    echo "✗ signatures.txt 中未找到唯一签名: $b" >&2
    exit 1
  }

  "$VERIFIER" release-sign verify-artifact \
    --pub "$PUB_KEY" \
    --product "$prod" --version "$VER" \
    --platform "$plat" --arch "$arch" --file "$f" --sig "$sig" || {
    echo "✗ Ed25519 验签失败，中止发布: $b" >&2
    exit 1
  }

  load_updater "$b"
  local_sha=$(sha256_of "$f")
  _qres=$(query_remote_artifact "$prod" "$b") || exit 1
  _state=$(printf '%s' "$_qres" | awk -F '\t' '{print $1}')
  _rsha=$(printf '%s' "$_qres" | awk -F '\t' '{print $2}')
  _rch=$(printf '%s' "$_qres" | awk -F '\t' '{print $3}')

  if [ "$_state" = "PRESENT" ]; then
    if [ "$_rsha" != "$local_sha" ]; then
      echo "✗ CTL 已存在 $b 但 SHA256 不一致（远端=$_rsha 本地=${local_sha}）；禁止 skip_existing 覆盖" >&2
      exit 1
    fi
    action="SKIP"
  else
    action="UPLOAD"
  fi

  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$action" "$b" "$prod" "$plat" "$arch" "$local_sha" "$sig" "$_rch" >> "$PLAN_FILE"
done

if [ "$ARTIFACT_COUNT" -eq 0 ]; then
  echo "✗ 阶段目录中未找到任何 mynet_* 产物: $STAGE" >&2
  exit 1
fi

echo "✓ 预检完成（共 ${ARTIFACT_COUNT} 件产物，零冲突，开始执行上传计划）"

# ── 阶段 2：仅当全部预检无冲突后才开始上传 + 幂等回读确认 ──
CONFIRMED_TMP="$WORK_DIR/confirmed.tsv"
: > "$CONFIRMED_TMP"

while IFS="$(printf '\t')" read -r action b prod plat arch local_sha sig rch; do
  f="$STAGE/$b"
  load_updater "$b"
  set --
  if [ -n "$updater_upload_file" ]; then
    set -- -F "tauri_updater_file=@$updater_upload_file" -F "tauri_updater_signature=$updater_sig"
  elif [ -n "$updater_sig" ]; then
    set -- -F "tauri_updater_signature=$updater_sig"
  fi
  if [ "$action" = "SKIP" ]; then
    echo "SKIP: $b 已在 CTL (channel=$rch) 且 SHA256 一致 (skip_existing=$SKIP_EXISTING)"
    printf '%s\t%s\t%s\t%s\n' "$b" "$local_sha" "$sig" "$rch" >> "$CONFIRMED_TMP"
    continue
  fi

  attempt=1
  uploaded=0
  while [ "$attempt" -le "$MAX_RETRIES" ]; do
    echo "→ Publishing $b (attempt=$attempt/$MAX_RETRIES product=$prod platform=$plat arch=$arch channel=$CHANNEL is_stable=$IS_STABLE)"
    _resp="$WORK_DIR/post_resp.json"
    _code_file="$WORK_DIR/post_code.txt"
    _post_ok=0
    if curl --http1.1 --connect-timeout 30 --max-time "$MAX_TIME" -sS \
      -o "$_resp" -w '%{http_code}' \
      "$CTL_URL/api/v2/releases" \
      -H "Authorization: Bearer $CTL_TOKEN" \
      -F "product=$prod" \
      -F "version=$VER" \
      -F "platform=$plat" \
      -F "arch=$arch" \
      -F "channel=$CHANNEL" \
      -F "is_stable=$IS_STABLE" \
      -F "rollout_percent=100" \
      -F "signature=$sig" \
      -F "file=@$f" "$@" > "$_code_file"; then
      _pcode=$(cat "$_code_file")
      case "$_pcode" in
        2*) _post_ok=1 ;;
        *)  _post_ok=0 ;;
      esac
    else
      _pcode="ERR"
      _post_ok=0
    fi

    if [ "$_post_ok" -eq 1 ]; then
      _v_res=$(query_remote_artifact "$prod" "$b") || {
        echo "✗ 上传后回读 CTL 清单失败（状态未知），停止重试: $b" >&2
        exit 1
      }
      _v_state=$(printf '%s' "$_v_res" | awk -F '\t' '{print $1}')
      _v_sha=$(printf '%s' "$_v_res" | awk -F '\t' '{print $2}')
      if [ "$_v_state" = "PRESENT" ] && [ "$_v_sha" = "$local_sha" ]; then
        echo "✓ 已上传并回读确认: $b (sha256=$local_sha)"
        uploaded=1
        break
      fi
      echo "✗ 上传后回读校验不一致: $b (state=$_v_state remote_sha=$_v_sha local_sha=$local_sha)" >&2
      exit 1
    fi

    echo "⚠ POST 异常 (status=$_pcode)，回读远端清单确认状态: $b" >&2
    _rb_res=$(query_remote_artifact "$prod" "$b") || {
      echo "✗ 回读远端状态失败（状态未知），停止重试以防重复副作用: $b" >&2
      exit 1
    }
    _rb_state=$(printf '%s' "$_rb_res" | awk -F '\t' '{print $1}')
    _rb_sha=$(printf '%s' "$_rb_res" | awk -F '\t' '{print $2}')

    if [ "$_rb_state" = "PRESENT" ]; then
      if [ "$_rb_sha" = "$local_sha" ]; then
        echo "✓ 幂等恢复成功：$b 已在远端登记且 SHA256 一致"
        uploaded=1
        break
      fi
      echo "✗ 远端存在同名产物但 SHA256 冲突（远端=$_rb_sha 本地=${local_sha}），停止发布" >&2
      exit 1
    fi

    if [ "$attempt" -lt "$MAX_RETRIES" ]; then
      sleep "$RETRY_DELAY"
    fi
    attempt=$((attempt + 1))
  done

  if [ "$uploaded" -ne 1 ]; then
    echo "✗ 上传失败且超过最大重试次数 ($MAX_RETRIES): $b" >&2
    exit 1
  fi

  printf '%s\t%s\t%s\t%s\n' "$b" "$local_sha" "$sig" "$CHANNEL" >> "$CONFIRMED_TMP"
done < "$PLAN_FILE"

# ── 阶段 3：上传并回读 release-manifest.json（若阶段目录包含） ──
if [ "$HAS_RELEASE_MANIFEST" -eq 1 ]; then
  _local_msha=$(sha256_of "$RELEASE_MANIFEST_FILE")
  _mresp="$WORK_DIR/manifest_post_resp.json"
  _mcode_file="$WORK_DIR/manifest_post_code.txt"
  echo "→ Publishing release-manifest.json (version=$VER channel=$CHANNEL)"
  if ! curl --http1.1 --connect-timeout 30 --max-time "$MAX_TIME" -sS \
    -o "$_mresp" -w '%{http_code}' \
    "$CTL_URL/api/v2/release-manifests" \
    -H "Authorization: Bearer $CTL_TOKEN" \
    -F "product=mynet" \
    -F "version=$VER" \
    -F "channel=$CHANNEL" \
    -F "is_stable=$IS_STABLE" \
    -F "manifest=@$RELEASE_MANIFEST_FILE" \
    -F "signature=$RELEASE_MANIFEST_SIG" > "$_mcode_file"; then
    echo "✗ 上传 release-manifest.json 失败（网络/超时）" >&2
    exit 1
  fi
  _mcode=$(cat "$_mcode_file")
  case "$_mcode" in
    200|201) ;;
    *)
      echo "✗ 上传 release-manifest.json 失败 (HTTP $_mcode): $(cat "$_mresp" 2>/dev/null || true)" >&2
      exit 1
      ;;
  esac

  _mrb="$WORK_DIR/manifest_readback.json"
  _mrb_code_file="$WORK_DIR/manifest_readback_code.txt"
  if ! curl --http1.1 --connect-timeout 30 --max-time "$MAX_TIME" -sS \
    -o "$_mrb" -w '%{http_code}' \
    "$CTL_URL/d/mynet/releases/${VER}/release-manifest.json" > "$_mrb_code_file"; then
    echo "✗ 回读 release-manifest.json 失败" >&2
    exit 1
  fi
  _mrb_code=$(cat "$_mrb_code_file")
  _mrb_sha=$(sha256_of "$_mrb")
  if [ "$_mrb_code" != "200" ] || [ "$_mrb_sha" != "$_local_msha" ]; then
    echo "✗ 回读 release-manifest.json 校验失败 (HTTP $_mrb_code remote=$_mrb_sha local=$_local_msha)" >&2
    exit 1
  fi
  echo "✓ release-manifest.json 已发布并回读确认 (sha256=$_local_msha)"
fi

if [ -n "$CONFIRMED_MANIFEST" ]; then
  cp "$CONFIRMED_TMP" "$CONFIRMED_MANIFEST"
fi

echo "✓ CTL 发布与回读确认全部完成（共 ${ARTIFACT_COUNT} 件）"
