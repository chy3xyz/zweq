# gate fragment 12 - G2 App Bridge: manifest.bridge whitelist + sidecar->host HMAC
# Sourced by scripts/check_app_platform.sh; shares its shell, globals and helpers.
# ================= G2 App Bridge（manifest.bridge 白名单 + sidecar→host HMAC） =================
# 追加到 scripts/check_app_platform.sh 的 shutdown leak gate 之前。
# 依赖该脚本已有：$BASE $AUTH $TMP $DB、code()/ok()/bad()。
echo "== G2 App Bridge（manifest.bridge + HMAC） =="
BRIDGE_SLUG=bridgegate
BRIDGE_SECRET=bridge-s3cret
BRIDGE_TENANT=1
cat >"$TMP/bridge_sign.py" <<'PY'
import hashlib, hmac, sys
secret, method, path, ts, tenant = sys.argv[1:6]
msg = "\n".join([method, path, ts, tenant])
print(hmac.new(secret.encode(), msg.encode(), hashlib.sha256).hexdigest())
PY
cat >"$TMP/bridge_app.json" <<'JSON'
{"slug":"bridgegate","name":"Bridge Gate","version":"1.0.0","secret":"bridge-s3cret","manifest":"{\"bridge\":[\"audit.log\",\"setting.get\"]}"}
JSON
c=$(code -X POST "$BASE/api/v1/apps" -H 'Content-Type: application/json' --data-binary @"$TMP/bridge_app.json")
[ "$c" = "200" ] && ok "bridge: 带 manifest.bridge 的 App 注册 → 200" || bad "bridge: 注册 → $c ($(cat "$TMP/out.json"))"

BRIDGE_PATH="/api/v1/apps/$BRIDGE_SLUG/bridge/audit.log"
BRIDGE_TS=$(date +%s)
BRIDGE_SIG=$(python3 "$TMP/bridge_sign.py" "$BRIDGE_SECRET" POST "$BRIDGE_PATH" "$BRIDGE_TS" "$BRIDGE_TENANT")
c=$(code -X POST "$BASE$BRIDGE_PATH" \
  -H "X-Zweq-App-Slug: $BRIDGE_SLUG" -H "X-Zweq-Tenant: $BRIDGE_TENANT" \
  -H "X-Zweq-Ts: $BRIDGE_TS" -H "X-Zweq-Signature: $BRIDGE_SIG" \
  -H 'Content-Type: application/json' -d '{"action":"bridge.gate","detail":"bridge gate"}')
[ "$c" = "200" ] && ok "bridge audit.log 有效 HMAC → 200" || bad "bridge audit.log → $c ($(cat "$TMP/out.json"))"

BRIDGE_BADSIG=$(python3 "$TMP/bridge_sign.py" "wrong-secret" POST "$BRIDGE_PATH" "$BRIDGE_TS" "$BRIDGE_TENANT")
c=$(code -X POST "$BASE$BRIDGE_PATH" \
  -H "X-Zweq-App-Slug: $BRIDGE_SLUG" -H "X-Zweq-Tenant: $BRIDGE_TENANT" \
  -H "X-Zweq-Ts: $BRIDGE_TS" -H "X-Zweq-Signature: $BRIDGE_BADSIG" \
  -H 'Content-Type: application/json' -d '{"action":"bridge.gate","detail":"bad"}')
[ "$c" = "401" ] && ok "bridge 错误签名 → 401" || bad "bridge 错误签名 → $c"

BRIDGE_UPATH="/api/v1/apps/$BRIDGE_SLUG/bridge/setting.set"
BRIDGE_UTS=$(date +%s)
BRIDGE_USIG=$(python3 "$TMP/bridge_sign.py" "$BRIDGE_SECRET" POST "$BRIDGE_UPATH" "$BRIDGE_UTS" "$BRIDGE_TENANT")
c=$(code -X POST "$BASE$BRIDGE_UPATH" \
  -H "X-Zweq-App-Slug: $BRIDGE_SLUG" -H "X-Zweq-Tenant: $BRIDGE_TENANT" \
  -H "X-Zweq-Ts: $BRIDGE_UTS" -H "X-Zweq-Signature: $BRIDGE_USIG" \
  -H 'Content-Type: application/json' -d '{"key":"x","value":"y"}')
[ "$c" = "403" ] && ok "bridge 未在 manifest.bridge 声明的能力 → 403" || bad "bridge 未声明能力 → $c ($(cat "$TMP/out.json"))"

# setting.get：先经普通 setting API 写一个可见值（admin 超级权限）
c=$(code -X PUT "$BASE/api/v1/settings/bridge_gate_probe" -H 'Content-Type: application/json' -d '{"value":"bridge-get-ok"}')
BRIDGE_SPATH="/api/v1/apps/$BRIDGE_SLUG/bridge/setting.get"
BRIDGE_STS=$(date +%s)
BRIDGE_SSIG=$(python3 "$TMP/bridge_sign.py" "$BRIDGE_SECRET" GET "$BRIDGE_SPATH" "$BRIDGE_STS" "$BRIDGE_TENANT")
c=$(code "$BASE$BRIDGE_SPATH?key=bridge_gate_probe" \
  -H "X-Zweq-App-Slug: $BRIDGE_SLUG" -H "X-Zweq-Tenant: $BRIDGE_TENANT" \
  -H "X-Zweq-Ts: $BRIDGE_STS" -H "X-Zweq-Signature: $BRIDGE_SSIG")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["value"] == "bridge-get-ok", d
PY2
[ $? = 0 ] && ok "bridge setting.get 有效 HMAC → 200 + value" || bad "bridge setting.get 值不符 ($(cat "$TMP/out.json"))"

# secret 类 key 不返回（拒绝读取）
c=$(code -X PUT "$BASE/api/v1/settings/bridge_gate_probe_secret" -H 'Content-Type: application/json' -d '{"value":"do-not-leak"}')
BRIDGE_KTS=$(date +%s)
BRIDGE_KSIG=$(python3 "$TMP/bridge_sign.py" "$BRIDGE_SECRET" GET "$BRIDGE_SPATH" "$BRIDGE_KTS" "$BRIDGE_TENANT")
c=$(code "$BASE$BRIDGE_SPATH?key=bridge_gate_probe_secret" \
  -H "X-Zweq-App-Slug: $BRIDGE_SLUG" -H "X-Zweq-Tenant: $BRIDGE_TENANT" \
  -H "X-Zweq-Ts: $BRIDGE_KTS" -H "X-Zweq-Signature: $BRIDGE_KSIG")
[ "$c" = "403" ] && ok "bridge setting.get secret 类 key → 403（不返回明文）" || bad "bridge setting.get secret key → $c"

