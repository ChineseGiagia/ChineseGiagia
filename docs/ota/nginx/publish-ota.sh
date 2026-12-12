#!/usr/bin/env bash
# OTA 发布脚本（Nginx / VPS 版）
# ---------------------------------------------------------------
#   ./publish-ota.sh --device s3 --build 2026121201 --version 1.1.1 \
#                    --file ./firmware.bin --notes "修复录像停止问题" --sig "BASE64..."
#
#   ./publish-ota.sh --device s3 --rollback
#   ./publish-ota.sh --device c3 --build 2026121202 --version 1.1.2 --file ./c3.bin --dry-run
#
# 目录：
#   /srv/ota/www/clock/<dev>/manifest.json
#   /srv/ota/www/clock/<dev>/firmware/<build>.bin
#   /srv/ota/www/clock/<dev>/history/<build>.json
#   /srv/ota/history/<dev>/manifest-<时间戳>.json   旧 manifest 备份（回滚用）
#
# 原子性：所有文件先写 .tmp 再 mv（同一文件系统内 mv 是原子的）。
set -euo pipefail

ROOT="${OTA_ROOT:-/srv/ota/www}"
HIST="${OTA_HISTORY:-/srv/ota/history}"
HOST="${OTA_HOST:-ota.example.com}"
KEEP="${OTA_KEEP:-3}"

DEVICE="" BUILD="" VERSION="" FILE="" NOTES="" SIG="" MIN_BUILD="0" MANDATORY="false"
SHA_EXPECT="" DRY_RUN=0 FORCE=0 ROLLBACK=0 RESTORE=""

die() { echo "错误：$*" >&2; exit 1; }
say() { printf '\033[%sm%s\033[0m\n' "${1:-0}" "${2:-}"; }
step() { echo; say 36 "== $* =="; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --device) DEVICE="$2"; shift 2;;
    --build) BUILD="$2"; shift 2;;
    --version) VERSION="$2"; shift 2;;
    --file) FILE="$2"; shift 2;;
    --notes) NOTES="$2"; shift 2;;
    --sig) SIG="$2"; shift 2;;
    --min-build) MIN_BUILD="$2"; shift 2;;
    --mandatory) MANDATORY="true"; shift;;
    --sha256) SHA_EXPECT="$2"; shift 2;;
    --dry-run) DRY_RUN=1; shift;;
    --force) FORCE=1; shift;;
    --rollback) ROLLBACK=1; shift;;
    --restore) RESTORE="$2"; shift 2;;
    -h|--help) sed -n '2,20p' "$0"; exit 0;;
    *) die "未知参数 $1";;
  esac
done

[[ -n "$DEVICE" ]] || die "缺 --device s3|c3"
[[ "$DEVICE" == "s3" || "$DEVICE" == "c3" ]] || die "--device 只能是 s3 或 c3"

DIR="$ROOT/clock/$DEVICE"
MANIFEST="$DIR/manifest.json"
URL="https://$HOST/clock/$DEVICE"

http_code() { curl -sS --ssl-no-revoke -o /dev/null -w '%{http_code}' "$@" 2>/dev/null || echo "000"; }
header() { curl -sS --ssl-no-revoke -I "$1" 2>/dev/null | tr -d '\r'; }

manifest_put() {  # $1 = 源文件
  if [[ $DRY_RUN -eq 1 ]]; then say 33 "  [dry-run] 写入 $MANIFEST"; return 0; fi
  cp -f "$1" "$MANIFEST.tmp"
  chmod 644 "$MANIFEST.tmp"
  mv -f "$MANIFEST.tmp" "$MANIFEST"     # 同目录 mv = 原子替换
}

if [[ $ROLLBACK -eq 1 ]]; then
  step "回滚 $DEVICE"
  mkdir -p "$HIST/$DEVICE"
  SRC="$RESTORE"
  if [[ -z "$SRC" ]]; then
    SRC="$(ls -1t "$HIST/$DEVICE"/manifest-*.json 2>/dev/null | head -n1 || true)"
  fi
  [[ -n "$SRC" && -f "$SRC" ]] || die "没有可回滚的备份（$HIST/$DEVICE）"
  say 33 "回滚到：$SRC"
  manifest_put "$SRC"
  if [[ $DRY_RUN -eq 0 ]]; then
    GOT="$(curl -sS --ssl-no-revoke "$URL/manifest.json" | python3 -c 'import json,sys;print(json.load(sys.stdin)["build"])')"
    say 32 "回滚成功：线上 build=$GOT"
  fi
  exit 0
fi

[[ -n "$BUILD" && -n "$VERSION" && -n "$FILE" ]] || die "缺 --build / --version / --file"
[[ "$BUILD" =~ ^[0-9]+$ ]] || die "--build 必须是整数"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "--version 建议 x.y.z"
[[ -f "$FILE" ]] || die "固件不存在：$FILE"

SIZE="$(stat -c%s "$FILE")"
SHA="$(sha256sum "$FILE" | awk '{print $1}')"
[[ -z "$SHA_EXPECT" ]] || [[ "${SHA_EXPECT,,}" == "$SHA" ]] || die "sha256 不一致：期望 $SHA_EXPECT，实际 $SHA"

FW_DIR="$DIR/firmware"
FW_PATH="$FW_DIR/$BUILD.bin"
FW_URL="$URL/firmware/$BUILD.bin"

say 36 "环境   : $HOST"
say 0  "设备   : $DEVICE"
say 0  "build  : $BUILD"
say 0  "固件   : $FILE ($SIZE 字节)"
say 0  "sha256 : $SHA"
say 0  "URL    : $FW_URL"
[[ -n "$SIG" ]] || say 33 "注意：没有 --sig，manifest 里签名为空（上线前必须补）"

step "读取线上 manifest 并备份"
mkdir -p "$DIR" "$FW_DIR" "$DIR/history" "$HIST/$DEVICE"
CUR_CODE="$(http_code "$URL/manifest.json")"
BACKUP=""
if [[ "$CUR_CODE" == "200" ]]; then
  BACKUP="$HIST/$DEVICE/manifest-$(date +%Y%m%d-%H%M%S).json"
  curl -sS --ssl-no-revoke -o "$BACKUP" "$URL/manifest.json"
  CUR_BUILD="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["build"])' "$BACKUP")"
  say 0 "当前线上 build=$CUR_BUILD（已备份到 $BACKUP）"
  if [[ $FORCE -eq 0 && "$BUILD" -le "$CUR_BUILD" ]]; then
    die "新 build($BUILD) 必须大于线上 build($CUR_BUILD)；确实要重发加 --force"
  fi
elif [[ "$CUR_CODE" == "404" ]]; then
  say 33 "线上还没有 manifest（首次发布）"
else
  die "读 manifest 失败：HTTP $CUR_CODE（先查域名/证书/缓存）"
fi

step "检查固件 URL 是否已存在（发布后不可覆盖）"
EXIST="$(http_code "$FW_URL")"
if [[ "$EXIST" == "200" && $FORCE -eq 0 ]]; then
  die "固件 URL 已存在：$FW_URL （换 build 号；确实要覆盖加 --force）"
fi

step "写入固件（先写 .tmp 再 rename）"
if [[ $DRY_RUN -eq 1 ]]; then
  say 33 "  [dry-run] cp $FILE -> $FW_PATH"
else
  cp -f "$FILE" "$FW_PATH.tmp" && chmod 644 "$FW_PATH.tmp" && mv -f "$FW_PATH.tmp" "$FW_PATH"
fi

step "校验固件：长度 / Range"
H="$(header "$FW_URL")"
CL="$(awk 'tolower($1)=="content-length:"{print $2}' <<<"$H" | tr -d '\r' | tail -n1)"
AR="$(grep -i '^accept-ranges:' <<<"$H" | tr -d '\r' | awk '{print $2}')"
[[ "${CL:-0}" == "$SIZE" ]] || die "Content-Length=$CL，本地 $SIZE"
[[ "${AR:-}" == *bytes* ]] || die "Accept-Ranges 缺失：$AR"
RANGE_CODE="$(curl -sS --ssl-no-revoke -r 0-255 -o /dev/null -w '%{http_code}' "$FW_URL")"
[[ "$RANGE_CODE" == "206" ]] || die "Range 期望 206，实际 $RANGE_CODE"
say 32 "  Content-Length=$CL  Accept-Ranges=bytes  Range=206"

step "生成 manifest"
TM=$(mktemp)
python3 - "$TM" <<PY
import json, sys
out = sys.argv[1]
m = {
  "schema": 1,
  "device": "$DEVICE",
  "build": int("$BUILD"),
  "version": "$VERSION",
  "url": "$FW_URL",
  "size": int("$SIZE"),
  "sha256": "$SHA",
  "sig": """$SIG""",
  "min_build": int("$MIN_BUILD"),
  "mandatory": "$MANDATORY" == "true",
  "notes": """$NOTES""",
}
with open(out, "w", encoding="utf-8") as f:
    json.dump(m, f, ensure_ascii=False, indent=2)
    f.write("\n")
PY
cat "$TM"

step "原子替换 manifest"
manifest_put "$TM"
cp -f "$TM" "$DIR/history/$BUILD.json"
rm -f "$TM"

step "回读校验"
GOT="$(curl -sS --ssl-no-revoke "$URL/manifest.json")"
python3 - "$GOT" "$BUILD" "$SHA" <<'PY' || die "manifest 回读校验失败"
import json, sys
m = json.loads(sys.argv[1])
assert int(m["build"]) == int(sys.argv[2]), f'build={m["build"]}'
assert m["sha256"] == sys.argv[3], 'sha256 不一致'
assert m["device"] in ("s3", "c3"), 'device 非法'
print("  manifest OK: build=%s version=%s size=%s" % (m["build"], m["version"], m["size"]))
PY
CC="$(header "$URL/manifest.json" | grep -i '^cache-control:' | tr -d '\r')"
[[ "$CC" == *no-store* ]] || say 33 "警告：manifest 缺少 no-store（检查 nginx 配置）"
say 32 "  $CC"

step "清理旧 build（保留最近 $KEEP 个，当前不删）"
mapfile -t OLDS < <(ls -1t "$FW_DIR" 2>/dev/null | grep -E '^[0-9]+\.bin$' | sed 's/\.bin$//' | sed -n "$((KEEP+1)),\$p")
for b in "${OLDS[@]:-}"; do
  [[ -z "$b" || "$b" == "$BUILD" ]] && continue
  if [[ $DRY_RUN -eq 1 ]]; then say 33 "  [dry-run] 删除 build $b"; else rm -f "$FW_DIR/$b.bin"; say 0 "  删除旧 build $b"; fi
done

say 32 ""
say 32 "发布完成 🎉"
say 0  "  manifest : $URL/manifest.json"
say 0  "  firmware : $FW_URL"
say 0  "  验证     : curl -sSI $FW_URL | head -20"
