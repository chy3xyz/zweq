# gate fragment 17 - G2 App Bridge bridge.batch + Idempotency-Key
# Sourced by scripts/check_app_platform.sh; shares its shell, globals and helpers.
# ================= G2 App Bridge bridge.batch + Idempotency-Key（swarm/batch） =================
# 追加在 scripts/check_app_platform.sh 的 shutdown leak gate 之前。
# 依赖该脚本已有：$BASE $AUTH $TMP、code()/ok()/bad()（G2 App Bridge 块注册的 bridgegate /
# bridge-s3cret / tenant 1 及其已存 setting bridge_gate_probe="bridge-get-ok"）。
echo "== G2 App Bridge bridge.batch + Idempotency-Key =="

BB_SLUG=bridgegate
BB_SECRET=bridge-s3cret
BB_TENANT=1

cat >"$TMP/batch_sign.py" <<'PY'
import hashlib, hmac, sys
secret, method, path, ts, tenant = sys.argv[1:6]
print(hmac.new(secret.encode(), "\n".join([method, path, ts, tenant]).encode(), hashlib.sha256).hexdigest())
PY

# 带 HMAC 四头的 bridge 调用（body 落 $TMP/out.json；额外 curl 参数追加在后面）。
bb_call() { # METHOD PATH [curl-args...]
  local method="$1" path="$2"; shift 2
  local ts sig
  ts=$(date +%s)
  sig=$(python3 "$TMP/batch_sign.py" "$BB_SECRET" "$method" "$path" "$ts" "$BB_TENANT")
  code -X "$method" "$BASE$path" \
    -H "X-Zweq-App-Slug: $BB_SLUG" -H "X-Zweq-Tenant: $BB_TENANT" \
    -H "X-Zweq-Ts: $ts" -H "X-Zweq-Signature: $sig" "$@"
}

BB_BATCH_PATH="/api/v1/apps/$BB_SLUG/bridge/bridge.batch"
BB_BATCH_GOOD='{"calls":[{"capability":"user.get","query":"id=1"},{"capability":"setting.get","query":"key=bridge_gate_probe"}]}'

# bridgegate 现在的 manifest.bridge 还没有 bridge.batch → 403（manifest 白名单仍生效）。
c=$(bb_call POST "$BB_BATCH_PATH" -H 'Content-Type: application/json' --data-binary "$BB_BATCH_GOOD")
[ "$c" = "403" ] && ok "bridge.batch 未在 manifest.bridge 声明 → 403" || bad "bridge.batch 未声明 → $c ($(cat "$TMP/out.json"))"

# 扩大 bridgegate 的 manifest.bridge（POST /api/v1/apps 是 upsert，PUT 同 handler）。
cat >"$TMP/batch_gate_app.json" <<'JSON'
{"slug":"bridgegate","name":"Bridge Gate","version":"1.0.0","secret":"bridge-s3cret","manifest":"{\"bridge\":[\"audit.log\",\"setting.get\",\"user.get\",\"task.enqueue\",\"bridge.batch\"]}"}
JSON
c=$(code -X PUT "$BASE/api/v1/apps/$BB_SLUG" -H 'Content-Type: application/json' --data-binary @"$TMP/batch_gate_app.json")
[ "$c" = "200" ] && ok "bridge batch: 更新 bridgegate manifest（+bridge.batch）→ 200" || bad "bridge batch: manifest 更新 → $c ($(cat "$TMP/out.json"))"

# discovery 带上 bridge.batch（lead 记得把前文 len(caps)==9 的断言改成 10）。
c=$(code "$BASE/api/v1/apps/$BB_SLUG/bridge")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
names = [c["name"] for c in d["capabilities"]]
assert len(names) == 11, names
assert names[9] == "bridge.batch", names
assert names[10] == "member.fan.login", names
cap = d["capabilities"][9]
assert cap["method"] == "POST" and cap["idempotent"] is False, cap
cap2 = d["capabilities"][10]
assert cap2["method"] == "POST" and cap2["idempotent"] is False, cap2
PY2
then ok "bridge discovery → 11 capability（[9] bridge.batch / [10] member.fan.login，POST 非幂等）"
else bad "bridge discovery（batch）→ $c ($(cat "$TMP/out.json"))"
fi

# 1) batch 2 calls → 200，结果按请求顺序。
c=$(bb_call POST "$BB_BATCH_PATH" -H 'Content-Type: application/json' --data-binary "$BB_BATCH_GOOD")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
r = d["results"]
assert len(r) == 2, r
assert r[0]["capability"] == "user.get" and r[0]["status"] == 200, r[0]
assert r[1]["capability"] == "setting.get" and r[1]["status"] == 200, r[1]
assert isinstance(r[0]["body"], dict) and r[0]["body"].get("data", {}).get("id") == 1, r[0]
assert r[1]["body"].get("data", {}).get("value") == "bridge-get-ok", r[1]
PY2
then ok "bridge.batch 2 calls → 200 + results 顺序/body 正确"
else bad "bridge.batch 2 calls → $c ($(cat "$TMP/out.json"))"
fi

# 2) 坏 capability：整体 200，单条 result 报错（未知 400 / 未声明 403 / 递归 400）。
BB_BATCH_BAD='{"calls":[{"capability":"user.get","query":"id=1"},{"capability":"nope.nope"},{"capability":"payment.wallet","query":"account_id=1&fan_id=1"},{"capability":"bridge.batch"}]}'
c=$(bb_call POST "$BB_BATCH_PATH" -H 'Content-Type: application/json' --data-binary "$BB_BATCH_BAD")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
r = json.load(open(sys.argv[1]))["data"]["results"]
assert len(r) == 4, r
assert r[0]["status"] == 200, r[0]
assert r[1]["status"] == 400 and "\u672a\u77e5" in str(r[1]["body"]), r[1]
assert r[2]["status"] == 403, r[2]
assert r[3]["status"] == 400 and "\u9012\u5f52" in str(r[3]["body"]), r[3]
PY2
then ok "bridge.batch 坏 capability → 整体 200 + 单条 result 错误（400/403/递归 400）"
else bad "bridge.batch 坏 capability → $c ($(cat "$TMP/out.json"))"
fi

# 3) >20 calls → 400（整个 batch 拒绝）。
python3 - "$TMP/batch_21.json" <<'PY'
import json, sys
json.dump({"calls": [{"capability": "user.get", "query": "id=1"}] * 21}, open(sys.argv[1], "w"))
PY
c=$(bb_call POST "$BB_BATCH_PATH" -H 'Content-Type: application/json' --data-binary @"$TMP/batch_21.json")
[ "$c" = "400" ] && ok "bridge.batch 21 calls → 400（上限 20）" || bad "bridge.batch 21 calls → $c ($(cat "$TMP/out.json"))"

# 4) Idempotency-Key：task.enqueue 同 key 两次 → 同 task id，第二次带 replay 头。
BB_TASK_PATH="/api/v1/apps/$BB_SLUG/bridge/task.enqueue"
BB_TASK_BODY='{"name":"app.bridgegate.idem_probe","payload":"{\"n\":1}","delay_seconds":0}'
c=$(bb_call POST "$BB_TASK_PATH" -H 'Content-Type: application/json' -H 'Idempotency-Key: batch-gate-task-1' -D "$TMP/batch_idem1.hdr" --data-binary "$BB_TASK_BODY")
[ "$c" = "200" ] && ok "idempotency: task.enqueue 首次 → 200" || bad "idempotency: task.enqueue 首次 → $c ($(cat "$TMP/out.json"))"
BB_TASK_ID1=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["data"]["id"])' "$TMP/out.json")
c=$(bb_call POST "$BB_TASK_PATH" -H 'Content-Type: application/json' -H 'Idempotency-Key: batch-gate-task-1' -D "$TMP/batch_idem2.hdr" --data-binary "$BB_TASK_BODY")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" "$BB_TASK_ID1" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert str(d["id"]) == sys.argv[2], (d, sys.argv[2])
PY2
then ok "idempotency: task.enqueue 同 key 第二次 → 同 task id"
else bad "idempotency: task.enqueue replay → $c ($(cat "$TMP/out.json"))"
fi
grep -qi '^x-idempotency-replay: 1' "$TMP/batch_idem2.hdr" && ok "idempotency: replay 响应带 X-Idempotency-Replay: 1" || bad "idempotency: 缺 X-Idempotency-Replay 头"
grep -qi '^x-idempotency-replay: 1' "$TMP/batch_idem1.hdr" && bad "idempotency: 首次就带了 replay 头" || ok "idempotency: 首次响应无 replay 头"

# 换 key → 正常新建（不应命中上一个 key）。
c=$(bb_call POST "$BB_TASK_PATH" -H 'Content-Type: application/json' -H 'Idempotency-Key: batch-gate-task-2' --data-binary "$BB_TASK_BODY")
BB_TASK_ID2=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["data"]["id"])' "$TMP/out.json")
if [ "$c" = "200" ] && [ "$BB_TASK_ID1" != "$BB_TASK_ID2" ]; then ok "idempotency: 换 key → 新 task id（${BB_TASK_ID1} → ${BB_TASK_ID2}）"; else bad "idempotency: 换 key 未新建 → $c ($(cat "$TMP/out.json"))"; fi

# 5) Idempotency-Key：audit.log 同 key 两次 → 只落一行。
BB_AUDIT_PATH="/api/v1/apps/$BB_SLUG/bridge/audit.log"
BB_AUDIT_BODY='{"action":"bridge.idem.audit.gate","detail":"idempotency gate"}'
c=$(bb_call POST "$BB_AUDIT_PATH" -H 'Content-Type: application/json' -H 'Idempotency-Key: batch-gate-audit-1' --data-binary "$BB_AUDIT_BODY")
[ "$c" = "200" ] && ok "idempotency: audit.log 首次 → 200" || bad "idempotency: audit.log 首次 → $c ($(cat "$TMP/out.json"))"
c=$(bb_call POST "$BB_AUDIT_PATH" -H 'Content-Type: application/json' -H 'Idempotency-Key: batch-gate-audit-1' --data-binary "$BB_AUDIT_BODY")
[ "$c" = "200" ] && ok "idempotency: audit.log 同 key 第二次 → 200（回放）" || bad "idempotency: audit.log replay → $c ($(cat "$TMP/out.json"))"
c=$(code "$BASE/api/v1/audit-logs?action=bridge.idem.audit.gate&page=1&page_size=50")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
items = d.get("list") or d.get("items") or d.get("rows") or d
hits = [i for i in items if i.get("action") == "bridge.idem.audit.gate"]
assert len(hits) == 1, len(hits)
PY2
then ok "idempotency: audit.log 同 key 两次只落一行"
else bad "idempotency: audit.log 行数 ≠ 1 → $c ($(cat "$TMP/out.json"))"
fi

# 6) coupon.userlist cursor（可选）：插多一条券 → page_size=1 首页带 next_cursor → cursor 翻页；非法 400。
python3 - "$DB" "$BRIDGE3_OPENID" <<'PY'
import sqlite3, sys, time
con = sqlite3.connect(sys.argv[1], timeout=10)
cur = con.cursor()
now = int(time.time())
cid = cur.execute("SELECT id FROM coupon WHERE tenant_id=1 AND title='bridge3-gate-coupon'").fetchone()[0]
cur.execute("INSERT INTO coupon_user (tenant_id, account_id, openid, coupon_id, code, status, used_at, created_at, updated_at) VALUES (1,1,?,?, 'CP-BRIDGE3-GATE-CUR','unused',0,?,?)", (sys.argv[2], cid, now, now))
con.commit()
con.close()
PY
c=$(b3_get "$BRIDGE3_COUPON_PATH" "?account_id=1&openid=$BRIDGE3_OPENID&page_size=1")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["page"] == 1 and d["page_size"] == 1 and len(d["list"]) == 1, d
assert isinstance(d.get("next_cursor"), str) and d["next_cursor"], d
PY2
then ok "coupon.userlist cursor: page_size=1 首页 → next_cursor 非空"
else bad "coupon.userlist cursor 首页 → $c ($(cat "$TMP/out.json"))"
fi
BB_CUR=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["data"]["next_cursor"])' "$TMP/out.json")
c=$(b3_get "$BRIDGE3_COUPON_PATH" "?account_id=1&openid=$BRIDGE3_OPENID&page_size=1&cursor=$BB_CUR")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["page"] == 2 and d["page_size"] == 1 and len(d["list"]) == 1, d
assert d.get("next_cursor") is None, d
PY2
then ok "coupon.userlist cursor: 用 next_cursor 翻到第 2 页（next_cursor=null）"
else bad "coupon.userlist cursor 第 2 页 → $c ($(cat "$TMP/out.json"))"
fi
c=$(b3_get "$BRIDGE3_COUPON_PATH" "?account_id=1&openid=$BRIDGE3_OPENID&cursor=bogus")
[ "$c" = "400" ] && ok "coupon.userlist cursor 非法 → 400" || bad "coupon.userlist cursor 非法 → $c"

