# gate fragment 13 - G2 App Bridge v2: user.get / member.fan / task.enqueue
# Sourced by scripts/check_app_platform.sh; shares its shell, globals and helpers.
# ================= G2 App Bridge v2（user.get / member.fan / task.enqueue） =================
# 追加到 scripts/check_app_platform.sh 的 shutdown leak gate 之前。
# 依赖该脚本已有：$BASE $AUTH $TMP、code()/ok()/bad()。
echo "== G2 App Bridge v2（user.get / member.fan / task.enqueue） =="
BRIDGE2_SLUG=bridge2gate
BRIDGE2_SECRET=bridge2-s3cret
BRIDGE2_TENANT=1
cat >"$TMP/bridge2_sign.py" <<'PY'
import hashlib, hmac, sys
secret, method, path, ts, tenant = sys.argv[1:6]
msg = "\n".join([method, path, ts, tenant])
print(hmac.new(secret.encode(), msg.encode(), hashlib.sha256).hexdigest())
PY
cat >"$TMP/bridge2_app.json" <<'JSON'
{"slug":"bridge2gate","name":"Bridge2 Gate","version":"1.0.0","secret":"bridge2-s3cret","manifest":"{\"bridge\":[\"user.get\",\"member.fan\",\"task.enqueue\"]}"}
JSON
c=$(code -X POST "$BASE/api/v1/apps" -H 'Content-Type: application/json' --data-binary @"$TMP/bridge2_app.json")
[ "$c" = "200" ] && ok "bridge2: 注册带 v2 bridge manifest 的 App → 200" || bad "bridge2: 注册 → $c ($(cat "$TMP/out.json"))"

# user.get：用户 1 是闸门里 create-admin 建的 admin；有效 HMAC → 200 + 最小安全字段。
BRIDGE2_USER_PATH="/api/v1/apps/$BRIDGE2_SLUG/bridge/user.get"
BRIDGE2_GTS=$(date +%s)
BRIDGE2_GSIG=$(python3 "$TMP/bridge2_sign.py" "$BRIDGE2_SECRET" GET "$BRIDGE2_USER_PATH" "$BRIDGE2_GTS" "$BRIDGE2_TENANT")
c=$(code "$BASE$BRIDGE2_USER_PATH?id=1" \
  -H "X-Zweq-App-Slug: $BRIDGE2_SLUG" -H "X-Zweq-Tenant: $BRIDGE2_TENANT" \
  -H "X-Zweq-Ts: $BRIDGE2_GTS" -H "X-Zweq-Signature: $BRIDGE2_GSIG")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["id"] == 1 and "name" in d and "email" in d and "admin" in d, d
blob = json.dumps(d).lower()
assert "password" not in blob and "token" not in blob, d
PY2
then
  ok "bridge2 user.get 有效 HMAC → 200 + 最小安全字段"
else
  bad "bridge2 user.get → $c ($(cat "$TMP/out.json"))"
fi

# member.fan：不存在 → 404（有效 HMAC，tenant 由签名头决定）。
BRIDGE2_FAN_PATH="/api/v1/apps/$BRIDGE2_SLUG/bridge/member.fan"
BRIDGE2_FTS=$(date +%s)
BRIDGE2_FSIG=$(python3 "$TMP/bridge2_sign.py" "$BRIDGE2_SECRET" GET "$BRIDGE2_FAN_PATH" "$BRIDGE2_FTS" "$BRIDGE2_TENANT")
c=$(code "$BASE$BRIDGE2_FAN_PATH?account_id=1&openid=bridge2-gate-no-such-fan" \
  -H "X-Zweq-App-Slug: $BRIDGE2_SLUG" -H "X-Zweq-Tenant: $BRIDGE2_TENANT" \
  -H "X-Zweq-Ts: $BRIDGE2_FTS" -H "X-Zweq-Signature: $BRIDGE2_FSIG")
[ "$c" = "404" ] && ok "bridge2 member.fan 有效 HMAC + 不存在 → 404" || bad "bridge2 member.fan → $c ($(cat "$TMP/out.json"))"

# task.enqueue：只允许 app.<slug>.* 命名空间；宿主内部任务名 → 400。
BRIDGE2_TASK_PATH="/api/v1/apps/$BRIDGE2_SLUG/bridge/task.enqueue"
BRIDGE2_TTS=$(date +%s)
BRIDGE2_TSIG=$(python3 "$TMP/bridge2_sign.py" "$BRIDGE2_SECRET" POST "$BRIDGE2_TASK_PATH" "$BRIDGE2_TTS" "$BRIDGE2_TENANT")
c=$(code -X POST "$BASE$BRIDGE2_TASK_PATH" \
  -H "X-Zweq-App-Slug: $BRIDGE2_SLUG" -H "X-Zweq-Tenant: $BRIDGE2_TENANT" \
  -H "X-Zweq-Ts: $BRIDGE2_TTS" -H "X-Zweq-Signature: $BRIDGE2_TSIG" \
  -H 'Content-Type: application/json' -d '{"name":"app.bridge2gate.probe","payload":"{}"}')
[ "$c" = "200" ] && ok "bridge2 task.enqueue 自有命名空间 → 200" || bad "bridge2 task.enqueue → $c ($(cat "$TMP/out.json"))"
c=$(code -X POST "$BASE$BRIDGE2_TASK_PATH" \
  -H "X-Zweq-App-Slug: $BRIDGE2_SLUG" -H "X-Zweq-Tenant: $BRIDGE2_TENANT" \
  -H "X-Zweq-Ts: $BRIDGE2_TTS" -H "X-Zweq-Signature: $BRIDGE2_TSIG" \
  -H 'Content-Type: application/json' -d '{"name":"apps.event.deliver","payload":"{}"}')
[ "$c" = "400" ] && ok "bridge2 task.enqueue 宿主内部任务名 → 400" || bad "bridge2 task.enqueue 内部名 → $c ($(cat "$TMP/out.json"))"

# 错误签名 → 401。
BRIDGE2_BTS=$(date +%s)
BRIDGE2_BSIG=$(python3 "$TMP/bridge2_sign.py" "wrong-secret" POST "$BRIDGE2_TASK_PATH" "$BRIDGE2_BTS" "$BRIDGE2_TENANT")
c=$(code -X POST "$BASE$BRIDGE2_TASK_PATH" \
  -H "X-Zweq-App-Slug: $BRIDGE2_SLUG" -H "X-Zweq-Tenant: $BRIDGE2_TENANT" \
  -H "X-Zweq-Ts: $BRIDGE2_BTS" -H "X-Zweq-Signature: $BRIDGE2_BSIG" \
  -H 'Content-Type: application/json' -d '{"name":"app.bridge2gate.probe","payload":"{}"}')
[ "$c" = "401" ] && ok "bridge2 错误签名 → 401" || bad "bridge2 错误签名 → $c"

# 未在 manifest.bridge 声明的能力 → 403（用有效签名，验证的是声明闸门而不是坏签）。
BRIDGE2_UPATH="/api/v1/apps/$BRIDGE2_SLUG/bridge/audit.log"
BRIDGE2_UTS=$(date +%s)
BRIDGE2_USIG=$(python3 "$TMP/bridge2_sign.py" "$BRIDGE2_SECRET" POST "$BRIDGE2_UPATH" "$BRIDGE2_UTS" "$BRIDGE2_TENANT")
c=$(code -X POST "$BASE$BRIDGE2_UPATH" \
  -H "X-Zweq-App-Slug: $BRIDGE2_SLUG" -H "X-Zweq-Tenant: $BRIDGE2_TENANT" \
  -H "X-Zweq-Ts: $BRIDGE2_UTS" -H "X-Zweq-Signature: $BRIDGE2_USIG" \
  -H 'Content-Type: application/json' -d '{"action":"bridge2.gate"}')
[ "$c" = "403" ] && ok "bridge2 未在 manifest.bridge 声明的能力 → 403" || bad "bridge2 未声明能力 → $c ($(cat "$TMP/out.json"))"


