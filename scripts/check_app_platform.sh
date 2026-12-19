#!/usr/bin/env bash
# 端到端闸门：热插拔 App 平台
#   register → plan → trial → proxy 200 → 未订阅 402 → subscribe → proxy 200
# 同时验证：未带 token → 401；取消后立即 402；停机无泄漏。
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

PORT=${ZWEQ_CHECK_APP_PORT:-8497}
SIDE=${ZWEQ_CHECK_APP_SIDE_PORT:-38511}
EMAIL=app@e2e.test
PASSWORD=secret123
TMP=$(mktemp -d)
DB="$TMP/apps.db"
SRV_LOG="$TMP/srv.log"
SIDE_LOG="$TMP/side.log"
SRV_PID=""
SIDE_PID=""
BASE="http://127.0.0.1:${PORT}"

cleanup() {
  [ -n "$SRV_PID" ] && kill "$SRV_PID" 2>/dev/null
  [ -n "$SIDE_PID" ] && kill "$SIDE_PID" 2>/dev/null
  rm -rf "$TMP"
}
trap cleanup EXIT

fail=0
ok()   { echo "  PASS  $1"; }
bad()  { echo "  FAIL  $1"; fail=1; }

echo "== build =="
zig build || exit 1

echo "== fresh db =="
ZWEQ_SQLITE_PATH="$DB" ./zig-out/bin/zweq >"$TMP/boot.log" 2>&1 &
BOOT=$!
sleep 4
kill $BOOT 2>/dev/null; wait $BOOT 2>/dev/null

ZWEQ_SQLITE_PATH="$DB" ./zig-out/bin/zweq-admin create-admin --email "$EMAIL" --password "$PASSWORD" --name App >/dev/null 2>&1 || { echo "create-admin failed"; exit 1; }

echo "== write sidecar (supervisor will spawn it) =="
cat >"$TMP/side.py" <<'PY'
from http.server import HTTPServer, BaseHTTPRequestHandler
import json, sys

HOOK_LOG = sys.argv[2] if len(sys.argv) > 2 else ""

class H(BaseHTTPRequestHandler):
    def _resp(self):
        import os
        if self.path.startswith("/healthz") and HOOK_LOG and os.path.exists(HOOK_LOG + ".unhealthy"):
            self.send_response(500)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        body = json.dumps({
            "ok": True,
            "method": self.command,
            "path": self.path,
            "tenant": self.headers.get("X-Zweq-Tenant"),
            "user": self.headers.get("X-Zweq-User"),
            "slug": self.headers.get("X-Zweq-Slug"),
            "sig": self.headers.get("X-Zweq-Signature") or "",
        }).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
        if HOOK_LOG and self.path.startswith("/hooks/"):
            with open(HOOK_LOG, "a") as fh:
                fh.write(self.path + " sig=" + (self.headers.get("X-Zweq-Signature") or "") + "\n")
    do_GET = _resp
    do_POST = _resp
    def log_message(self, *a): pass

print("sidecar up", flush=True)
HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY

echo "== start server on $PORT =="
ZWEQ_SQLITE_PATH="$DB" ZWEQ_HTTP_PORT="$PORT" ZWEQ_APPS_ALLOW_PRIVATE_BASE_URL=1 ZWEQ_APPS_HEALTH_INTERVAL_MS=1000 ZWEQ_APPS_INSTALL_DIR="$TMP/apps-install" ./zig-out/bin/zweq >"$SRV_LOG" 2>&1 &
SRV_PID=$!
for _ in $(seq 1 60); do
  curl -sf -o /dev/null "$BASE/health/live" && break
  sleep 0.5
done

TOKEN=$(curl -s -X POST "$BASE/api/v1/auth/login" -H 'Content-Type: application/json' \
  -d "{\"email\":\"$EMAIL\",\"password\":\"$PASSWORD\"}" |
  python3 -c 'import json,sys; print(json.load(sys.stdin)["data"]["token"])')
[ -n "$TOKEN" ] || { echo "login failed"; tail -20 "$SRV_LOG"; exit 1; }
AUTH="Authorization: Bearer $TOKEN"

code() { curl -s -o "$TMP/out.json" -w '%{http_code}' -H "$AUTH" "$@"; }

echo "== register app =="
python3 - "$SIDE" "$TMP" >"$TMP/app.json" <<'PY'
import json, sys
payload = {
    "slug": "sanyuan-healing", "name": "三源疗愈", "version": "1.0.0",
    "base_url": f"http://127.0.0.1:{sys.argv[1]}", "secret": "s3cret", "trial_days": 7,
    "manifest": json.dumps({
        "permissions": ["sanyuan:session:read"],
        "menus": [{"group": "应用", "label": "三源疗愈", "href": "/apps/sanyuan-healing",
                   "permission": "sanyuan:session:read"}],
        "events": ["order.paid", "subscription.changed"],
        "settings": [{"key": "api_key", "label": "外部密钥", "type": "secret"}],
        "server": {"cmd": f"python3 {sys.argv[2]}/side.py {sys.argv[1]} {sys.argv[2]}/hooks.log", "health": "/healthz"},
    }),
}
print(json.dumps(payload, ensure_ascii=False))
PY
c=$(code -X POST "$BASE/api/v1/apps" -H 'Content-Type: application/json' --data-binary @"$TMP/app.json")
[ "$c" = "200" ] && ok "POST /apps → 200（带 manifest）" || bad "POST /apps → $c ($(cat "$TMP/out.json"))"

echo "== manifest.permissions → RBAC =="
c=$(code "$BASE/api/v1/permissions?page=1&page_size=100")
cp "$TMP/out.json" "$TMP/perms1.json"
c=$(code "$BASE/api/v1/permissions?page=2&page_size=100")
cp "$TMP/out.json" "$TMP/perms2.json"
python3 - "$TMP/perms1.json" "$TMP/perms2.json" <<'PY2'
import json, sys
items = []
for f in sys.argv[1:]:
    items += json.load(open(f))["data"].get("list", [])
assert any(i.get("module") == "sanyuan" and i.get("action") == "session:read" for i in items), len(items)
PY2
[ $? = 0 ] && ok "manifest.permissions 进 RBAC 权限表" || bad "manifest.permissions 未进权限表"

echo "== preflight（安装前检查） =="
c=$(code "$BASE/api/v1/apps/sanyuan-healing/preflight")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
names = {c["name"]: c["ok"] for c in d["checks"]}
assert names.get("manifest") is True and names.get("server.cmd") is True, names
assert names.get("health") is False and d["ok"] is False, names
PY2
[ $? = 0 ] && ok "preflight 初态：manifest ok / health 未起 → ok=false" || bad "preflight 初态不对"

c=$(code -X POST "$BASE/api/v1/apps" -H 'Content-Type: application/json' -d '{"slug":"badcmd","name":"badcmd","manifest":"{\"server\":{\"cmd\":\"/nonexistent/xyz.py 1234\",\"health\":\"/healthz\"}}"}')
c=$(code "$BASE/api/v1/apps/badcmd/preflight")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
names = {c["name"]: c["ok"] for c in d["checks"]}
assert names.get("server.cmd.exec") is False and d["ok"] is False, names
PY2
[ $? = 0 ] && ok "preflight: 不存在的 server.cmd → server.cmd.exec=false" || bad "server.cmd.exec 检查不对"
c=$(code -X POST "$BASE/api/v1/apps" -H 'Content-Type: application/json' -d '{"slug":"bad-manifest","name":"x","manifest":"{\"menus\":[{\"label\":\"x\",\"href\":\"nope\"}]}"}')
[ "$c" = "400" ] && ok "坏 manifest → 400" || bad "坏 manifest → $c"
c=$(code -X POST "$BASE/api/v1/apps" -H 'Content-Type: application/json' -d '{"slug":"bad-url","name":"x","base_url":"ftp://evil/x"}')
[ "$c" = "400" ] && ok "非法 base_url → 400" || bad "非法 base_url → $c"

echo "== supervisor: start → running → kill -9 自动重启 → stop =="
c=$(code -X POST "$BASE/api/v1/apps/sanyuan-healing/start")
[ "$c" = "200" ] && ok "POST start → 200" || bad "POST start → $c"
for _ in $(seq 1 60); do curl -sf -o /dev/null "http://127.0.0.1:$SIDE/" && break; sleep 0.25; done
c=$(code "$BASE/api/v1/apps/sanyuan-healing/runtime")
PID=$(python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["running"] is True and d["pid"] > 0, d
print(d["pid"])
PY2
)
[ -n "$PID" ] && ok "runtime running pid=$PID" || bad "runtime 未 running"
c=$(code "$BASE/api/v1/apps/sanyuan-healing/logs")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert "sidecar up" in d["log"], d
PY2
[ $? = 0 ] && ok "sidecar stdout 日志采集（logs 含 sidecar up）" || bad "sidecar 日志为空"
kill -9 "$PID" 2>/dev/null
sleep 5
c=$(code "$BASE/api/v1/apps/sanyuan-healing/runtime")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["running"] is True and d["restarts"] >= 1, d
PY2
[ $? = 0 ] && ok "kill -9 后自动重启（restarts>=1）" || bad "自动重启失败"
echo "== health probe: /healthz 500 → 连续 3 次失败 → 重启 =="
BEFORE_RESTARTS=$(python3 - "$TMP/out.json" <<'PY2'
import json, sys
print(json.load(open(sys.argv[1]))["data"]["restarts"])
PY2
)
touch "$TMP/hooks.log.unhealthy"
for _ in $(seq 1 60); do
  c=$(code "$BASE/api/v1/apps/sanyuan-healing/runtime")
  NOW_RESTARTS=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["data"]["restarts"])' "$TMP/out.json")
  [ "$NOW_RESTARTS" -gt "$BEFORE_RESTARTS" ] && break
  sleep 0.5
done
rm -f "$TMP/hooks.log.unhealthy"
[ "$NOW_RESTARTS" -gt "$BEFORE_RESTARTS" ] && ok "healthz 500 → 自动重启（restarts ${BEFORE_RESTARTS} → ${NOW_RESTARTS}）" || bad "healthz 失败未触发重启"
c=$(code -X POST "$BASE/api/v1/apps/sanyuan-healing/stop")
[ "$c" = "200" ] && ok "POST stop → 200" || bad "POST stop → $c"
sleep 1
c=$(code "$BASE/api/v1/apps/sanyuan-healing/runtime")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["running"] is False, d
PY2
[ $? = 0 ] && ok "stop 后 runtime running=false" || bad "stop 后仍 running"
c=$(code -X POST "$BASE/api/v1/apps/sanyuan-healing/start")
[ "$c" = "200" ] && ok "再次 start → 200" || bad "再次 start → $c"
for _ in $(seq 1 60); do curl -sf -o /dev/null "http://127.0.0.1:$SIDE/" && break; sleep 0.25; done


echo "== config（manifest.settings 白名单） =="
c=$(code "$BASE/api/v1/apps/sanyuan-healing/config")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert any(s["key"] == "api_key" for s in d["settings"]), d
PY2
[ $? = 0 ] && ok "GET config 返回 settings 声明" || bad "GET config 无 settings"
c=$(code -X PUT "$BASE/api/v1/apps/sanyuan-healing/config" -H 'Content-Type: application/json' -d '{"key":"api_key","value":"sk-123"}')
[ "$c" = "200" ] && ok "PUT config 已声明 key → 200" || bad "PUT config → $c"
c=$(code "$BASE/api/v1/apps/sanyuan-healing/config")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
vals = {v["key"]: v["value"] for v in d["values"]}
assert vals.get("api_key") == "********", vals
PY2
[ $? = 0 ] && ok "GET config secret 掩码（不回明文）" || bad "GET config secret 未掩码"
c=$(code -X PUT "$BASE/api/v1/apps/sanyuan-healing/config" -H 'Content-Type: application/json' -d '{"key":"api_key","value":"********"}')
[ "$c" = "200" ] && ok "PUT 占位符 = 不修改 → 200" || bad "PUT 占位符 → $c"
c=$(code -X PUT "$BASE/api/v1/apps/sanyuan-healing/config" -H 'Content-Type: application/json' -d '{"key":"not_declared","value":"x"}')
[ "$c" = "400" ] && ok "未声明 key → 400" || bad "未声明 key → $c"

echo "== health probe =="
c=$(code "$BASE/api/v1/apps/sanyuan-healing/health")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["ok"] is True and d["status"] == 200, d
PY2
[ $? = 0 ] && ok "health probe ok" || bad "health probe 失败"

c=$(code -X POST "$BASE/api/v1/apps/sanyuan-healing/plans" -H 'Content-Type: application/json' -d '{"code":"month","title":"月付","price_cents":9900,"days":30}')
[ "$c" = "200" ] && ok "POST plans → 200" || bad "POST plans → $c"

echo "== 未订阅时调代理 → 402 =="
c=$(code "$BASE/api/v1/apps/sanyuan-healing/x/ping")
[ "$c" = "402" ] && ok "未订阅代理 → 402" || bad "未订阅代理 → $c ($(cat "$TMP/out.json"))"

echo "== 未订阅时导航里没有该 App 菜单 =="
c=$(code "$BASE/api/v1/admin/nav")
python3 - "$TMP/out.json" <<'PY'
import json, sys
items = json.load(open(sys.argv[1]))["data"]["items"]
assert not any(i["label"] == "三源疗愈" for i in items)
PY
[ $? = 0 ] && ok "未订阅 → nav 无三源疗愈" || bad "未订阅 → nav 已出现三源疗愈"

echo "== 无 token 调代理 → 401 =="
c=$(curl -s -o /dev/null -w '%{http_code}' "$BASE/api/v1/apps/sanyuan-healing/x/ping")
[ "$c" = "401" ] && ok "无 token → 401" || bad "无 token → $c"

echo "== trial → 代理 200 =="
c=$(code -X POST "$BASE/api/v1/apps/sanyuan-healing/trial")
[ "$c" = "200" ] && ok "trial → 200" || bad "trial → $c ($(cat "$TMP/out.json"))"

c=$(code "$BASE/api/v1/admin/nav")
python3 - "$TMP/out.json" <<'PY'
import json, sys
items = json.load(open(sys.argv[1]))["data"]["items"]
m = [i for i in items if i["label"] == "三源疗愈"]
assert m and m[0]["href"] == "/apps/sanyuan-healing", m
PY
[ $? = 0 ] && ok "试用后 nav 出现三源疗愈菜单" || bad "试用后 nav 无三源疗愈菜单"

c=$(code "$BASE/api/v1/apps/sanyuan-healing/x/ping?a=1")
[ "$c" = "200" ] && ok "代理 → 200" || bad "代理 → $c ($(cat "$TMP/out.json"))"
curl -s "$BASE/metrics" -o "$TMP/metrics.txt"
python3 - "$TMP/metrics.txt" <<'PY2'
import re, sys
text = open(sys.argv[1]).read()
m = re.search(r"^zweq_app_proxy_requests_total (\d+)$", text, re.M)
assert m and int(m.group(1)) >= 1, text[:200]
PY2
[ $? = 0 ] && ok "app proxy metrics 导出" || bad "app proxy metrics 缺失"
python3 - "$TMP/out.json" <<'PY' && ok "代理透传身份头 + HMAC" || bad "代理响应缺字段"
import json, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is True and d["path"] == "/ping?a=1", d
assert d["slug"] == "sanyuan-healing" and d["tenant"] == "1", d
assert d["user"] and d["sig"], d
PY

c=$(code "$BASE/api/v1/apps/sanyuan-healing/preflight")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
names = {c["name"]: c["ok"] for c in d["checks"]}
assert d["ok"] is True and names.get("health") is True and names.get("subscription") is True, names
PY2
[ $? = 0 ] && ok "preflight 全绿（health + subscription）" || bad "preflight 未全绿"

echo "== cancel → 402 =="
c=$(code -X POST "$BASE/api/v1/apps/sanyuan-healing/cancel")
[ "$c" = "200" ] && ok "cancel → 200" || bad "cancel → $c"
c=$(code "$BASE/api/v1/apps/sanyuan-healing/x/ping")
[ "$c" = "402" ] && ok "取消后代理 → 402" || bad "取消后代理 → $c"

echo "== subscribe → 代理 200 + 两张凭证 =="
c=$(code -X POST "$BASE/api/v1/apps/sanyuan-healing/subscribe" -H 'Content-Type: application/json' -d '{"plan_code":"month","note":"e2e"}')
[ "$c" = "200" ] && ok "subscribe → 200" || bad "subscribe → $c ($(cat "$TMP/out.json"))"
c=$(code "$BASE/api/v1/apps/sanyuan-healing/x/ping")
[ "$c" = "200" ] && ok "订阅后代理 → 200" || bad "订阅后代理 → $c"
c=$(code "$BASE/api/v1/apps/sanyuan-healing/receipts")
python3 - "$TMP/out.json" <<'PY' && ok "receipts 有 trial + month" || bad "receipts 不符"
import json, sys
items = json.load(open(sys.argv[1]))["data"]["items"]
codes = sorted(r["plan_code"] for r in items)
assert codes == ["month", "trial"], codes
PY

echo "== manifest.events → apps.event.deliver =="
for _ in $(seq 1 40); do grep -q "subscription.changed" "$TMP/hooks.log" 2>/dev/null && break; sleep 0.5; done
grep -q "subscription.changed" "$TMP/hooks.log" 2>/dev/null && ok "subscription.changed 投递到 sidecar" || bad "subscription.changed 未投递"
grep "subscription.changed" "$TMP/hooks.log" 2>/dev/null | grep -q "sig=" && ok "hook 带 HMAC 签名" || bad "hook 无签名"

c=$(code "$BASE/api/v1/audit-logs?page=1&page_size=50")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
items = d.get("list") or d.get("items") or d.get("rows") or d
assert any(i.get("action") == "apps.subscribe" for i in items), [i.get("action") for i in items][:20]
PY2
[ $? = 0 ] && ok "audit 日志有 apps.subscribe" || bad "audit 日志无 apps.subscribe"

echo "== 在线订阅 v3（未配微信支付 → mock 订单） =="
c=$(code -X POST "$BASE/api/v1/apps/sanyuan-healing/subscribe/v3" -H 'Content-Type: application/json' -d '{"plan_code":"month","openid":"o_test"}')
[ "$c" = "200" ] && ok "subscribe/v3 → 200" || bad "subscribe/v3 → $c ($(cat "$TMP/out.json"))"
ORDER_NO=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["data"].get("order_no",""))' "$TMP/out.json")
MODE=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["data"].get("mode",""))' "$TMP/out.json")
[ -n "$ORDER_NO" ] && [ "$MODE" = "mock" ] && ok "mock 订单 order_no=$ORDER_NO" || bad "subscribe/v3 返回异常 mode=$MODE"
c=$(code "$BASE/api/v1/apps/sanyuan-healing/orders")
python3 - "$TMP/out.json" "$ORDER_NO" <<'PY2'
import json, sys
items = json.load(open(sys.argv[1]))["data"]["items"]
assert any(i["order_no"] == sys.argv[2] and i["status"] == "pending" for i in items), items
PY2
[ $? = 0 ] && ok "orders 列出 pending 订单" || bad "orders 无 pending 订单"
c=$(code -X POST "$BASE/api/v1/apps/sanyuan-healing/orders/$ORDER_NO/complete")
[ "$c" = "200" ] && ok "complete → 200（mock 支付完成）" || bad "complete → $c"
c=$(code -X POST "$BASE/api/v1/apps/sanyuan-healing/orders/$ORDER_NO/complete")
[ "$c" = "409" ] && ok "重复 complete → 409（幂等）" || bad "重复 complete → $c"
c=$(code "$BASE/api/v1/apps/sanyuan-healing/subscription")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
sub = json.load(open(sys.argv[1]))["data"]["subscription"]
assert sub["active"] is True and sub["expires_at"] > 0, sub
PY2
[ $? = 0 ] && ok "订阅激活" || bad "订阅未激活"
c=$(code "$BASE/api/v1/apps/sanyuan-healing/receipts")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
items = json.load(open(sys.argv[1]))["data"]["items"]
assert any(r["note"].startswith("online:") for r in items), [r["note"] for r in items]
PY2
[ $? = 0 ] && ok "receipt 记录 online:<order_no>" || bad "receipt 无 online 记录"

echo "== 订单取消（pending → closed） =="
c=$(code -X POST "$BASE/api/v1/apps/sanyuan-healing/subscribe/v3" -H 'Content-Type: application/json' -d '{"plan_code":"month","openid":"o_test"}')
ORDER2=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["data"]["order_no"])' "$TMP/out.json")
c=$(code -X POST "$BASE/api/v1/apps/sanyuan-healing/orders/$ORDER2/close")
[ "$c" = "200" ] && ok "close pending 订单 → 200" || bad "close 订单 → $c"
c=$(code -X POST "$BASE/api/v1/apps/sanyuan-healing/orders/$ORDER2/complete")
[ "$c" = "409" ] && ok "closed 订单 complete → 409" || bad "closed 订单 complete → $c"

echo "== module gate: 停用 coupon → 403，重新启用 → 200 =="
c=$(code -X POST "$BASE/api/v1/modules" -H 'Content-Type: application/json' -d '{"name":"coupon","title":"优惠券","version":"1.0.0"}')
[ "$c" = "200" ] && ok "注册 module 行 → 200" || bad "注册 module 行 → $c"
MOD_ID=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["data"]["id"])' "$TMP/out.json")
c=$(code -X PUT "$BASE/api/v1/modules/$MOD_ID" -H 'Content-Type: application/json' -d '{"title":"优惠券","version":"1.0.0","status":"disabled"}')
[ "$c" = "200" ] && ok "停用 coupon → 200" || bad "停用 coupon → $c"
c=$(code "$BASE/api/v1/coupons")
[ "$c" = "403" ] && ok "停用后 /coupons → 403（module gate 生效）" || bad "停用后 /coupons → $c"
c=$(code -X PUT "$BASE/api/v1/modules/$MOD_ID" -H 'Content-Type: application/json' -d '{"title":"优惠券","version":"1.0.0","status":"active"}')
c=$(code "$BASE/api/v1/coupons")
[ "$c" = "200" ] && ok "重新启用后 /coupons → 200" || bad "重新启用后 /coupons → $c"

echo "== shop 子模块 gate（RouteMeta.module = shop.<domain>，父 module 级联） =="
c=$(code "$BASE/api/v1/shop/products")
[ "$c" = "200" ] && ok "shop.products 默认 → 200" || bad "shop.products 默认 → $c"
c=$(code "$BASE/api/v1/shop/articles")
[ "$c" = "200" ] && ok "shop.articles 默认 → 200" || bad "shop.articles 默认 → $c"
c=$(code -X POST "$BASE/api/v1/modules" -H 'Content-Type: application/json' -d '{"name":"shop.catalog","title":"商城-商品","version":"1.0.0"}')
CAT_ID=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["data"]["id"])' "$TMP/out.json")
c=$(code -X PUT "$BASE/api/v1/modules/$CAT_ID" -H 'Content-Type: application/json' -d '{"title":"商城-商品","version":"1.0.0","status":"disabled"}')
c=$(code "$BASE/api/v1/shop/products")
[ "$c" = "403" ] && ok "停用 shop.catalog → /shop/products 403" || bad "停用 shop.catalog → $c"
c=$(code "$BASE/api/v1/shop/articles")
[ "$c" = "200" ] && ok "shop.content 不受影响 → 200" || bad "shop.content 受影响 → $c"
c=$(code -X PUT "$BASE/api/v1/modules/$CAT_ID" -H 'Content-Type: application/json' -d '{"title":"商城-商品","version":"1.0.0","status":"active"}')
c=$(code "$BASE/api/v1/shop/products")
[ "$c" = "200" ] && ok "重新启用 shop.catalog → 200" || bad "重新启用 shop.catalog → $c"
c=$(code -X POST "$BASE/api/v1/modules" -H 'Content-Type: application/json' -d '{"name":"shop","title":"商城","version":"1.0.0"}')
SHOP_MOD_ID=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["data"]["id"])' "$TMP/out.json")
c=$(code -X PUT "$BASE/api/v1/modules/$SHOP_MOD_ID" -H 'Content-Type: application/json' -d '{"title":"商城","version":"1.0.0","status":"disabled"}')
c=$(code "$BASE/api/v1/shop/products")
[ "$c" = "403" ] && ok "停用父 module shop → /shop/products 403" || bad "停用父 module shop → $c"
c=$(code "$BASE/api/v1/shop/articles")
[ "$c" = "403" ] && ok "停用父 module shop → /shop/articles 403" || bad "停用父 module shop → $c"
c=$(code -X PUT "$BASE/api/v1/modules/$SHOP_MOD_ID" -H 'Content-Type: application/json' -d '{"title":"商城","version":"1.0.0","status":"active"}')
c=$(code "$BASE/api/v1/shop/products")
[ "$c" = "200" ] && ok "父 module 重新启用 → 200" || bad "父 module 重新启用 → $c"



echo "== 停用 → sidecar 停；删除 → 停进程 + 清从属数据 =="
c=$(code -X POST "$BASE/api/v1/apps/sanyuan-healing/status" -H 'Content-Type: application/json' -d '{"status":"disabled"}')
[ "$c" = "200" ] && ok "status disabled → 200" || bad "status disabled → $c"
sleep 1
c=$(code "$BASE/api/v1/apps/sanyuan-healing/runtime")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["running"] is False, d
PY2
[ $? = 0 ] && ok "disabled → sidecar 已停" || bad "disabled 后 sidecar 仍在跑"
c=$(code -X POST "$BASE/api/v1/apps/sanyuan-healing/status" -H 'Content-Type: application/json' -d '{"status":"active"}')
[ "$c" = "200" ] && ok "status active → 200" || bad "status active → $c"
c=$(code -X DELETE "$BASE/api/v1/apps/sanyuan-healing")
[ "$c" = "200" ] && ok "DELETE app → 200" || bad "DELETE app → $c"
sleep 1
c=$(code "$BASE/api/v1/apps/sanyuan-healing/runtime")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["running"] is False, d
PY2
[ $? = 0 ] && ok "DELETE → sidecar 已停" || bad "DELETE 后 sidecar 仍在跑"
c=$(code "$BASE/api/v1/apps/sanyuan-healing/receipts")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert len(d.get("items", [])) == 0, d
PY2
[ $? = 0 ] && ok "DELETE → 从属数据已清（receipts 空）" || bad "DELETE 后 receipts 仍有数据"

echo "== 包安装：zip 上传 → 解压 → 迁移 → 起 sidecar =="
SIDE2=38512
python3 - "$TMP" "$SIDE2" <<'PY'
import json, zipfile, sys
tmp, sideport = sys.argv[1], sys.argv[2]
install_dir = f"{tmp}/apps-install"
manifest = {
    "slug": "pkgapp", "name": "包安装 App", "version": "1.0.0", "description": "zip 安装测试",
    "trial_days": 7, "base_url": f"http://127.0.0.1:{sideport}", "secret": "s4",
    "permissions": ["pkgdemo:read"],
    "menus": [{"label": "包安装菜单", "href": "/apps/pkgapp", "permission": "pkgdemo:read"}],
    "settings": [{"key": "token", "label": "Token", "type": "secret"}],
    "server": {"cmd": f"python3 {install_dir}/pkgapp/side.py {sideport}", "health": "/healthz"},
}
side = '''from http.server import HTTPServer, BaseHTTPRequestHandler
import json, sys
class H(BaseHTTPRequestHandler):
    def do_GET(self):
        body = json.dumps({"ok": True, "pkg": True}).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    do_POST = do_GET
    def log_message(self, *a): pass
HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
'''
migration = "CREATE TABLE IF NOT EXISTS pkgapp_demo (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT);\nINSERT INTO pkgapp_demo (name) VALUES ('hello');\n"
with zipfile.ZipFile(f"{tmp}/pkg.zip", "w") as z:
    z.writestr("manifest.json", json.dumps(manifest))
    z.writestr("side.py", side)
    z.writestr("migrations/001_init.sql", migration)
with zipfile.ZipFile(f"{tmp}/pkg-bad.zip", "w") as z:
    z.writestr("manifest.json", json.dumps(manifest))
    z.writestr("../evil.txt", "x")
PY

c=$(code -X POST "$BASE/api/v1/apps/install" -H 'Content-Type: application/zip' --data-binary @"$TMP/pkg.zip")
[ "$c" = "200" ] && ok "POST /apps/install → 200" || bad "POST /apps/install → $c ($(cat "$TMP/out.json"))"
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["slug"] == "pkgapp" and d["migrations"] == 1 and d["install_state"] == "installed", d
PY2
[ $? = 0 ] && ok "install 结果：slug=pkgapp / migrations=1 / installed" || bad "install 结果不对"

c=$(code "$BASE/api/v1/apps/pkgapp")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["install_state"] == "installed" and d["status"] == "active", d
PY2
[ $? = 0 ] && ok "detail: install_state=installed / status=active" || bad "detail 状态不对"

python3 - "$TMP/apps-install/.data/pkgapp.db" <<'PY2'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
rows = con.execute("select name from pkgapp_demo").fetchall()
assert rows == [("hello",)], rows
PY2
[ $? = 0 ] && ok "migration 001_init.sql 已执行（app 私有库）" || bad "migration 未执行"

c=$(code -X POST "$BASE/api/v1/apps/install" -H 'Content-Type: application/zip' --data-binary @"$TMP/pkg.zip")
[ "$c" = "409" ] && ok "重复安装 → 409" || bad "重复安装 → $c"
c=$(code -X POST "$BASE/api/v1/apps/install" -H 'Content-Type: application/zip' --data-binary @"$TMP/pkg-bad.zip")
[ "$c" = "400" ] && ok "zip-slip（../evil.txt）→ 400" || bad "zip-slip → $c"

c=$(code "$BASE/api/v1/apps/pkgapp/runtime")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["running"] is True, d
PY2
[ $? = 0 ] && ok "install 后 sidecar 已起（runtime running）" || bad "install 后 sidecar 未跑"

c=$(code -X POST "$BASE/api/v1/apps/pkgapp/trial")
c=$(code "$BASE/api/v1/apps/pkgapp/x/ping")
[ "$c" = "200" ] && ok "包安装 App trial 后代理 → 200" || bad "包安装 App 代理 → $c"


echo "== 包升级：新版本 zip → 目录切换 → 只跑新增迁移 → 重启 sidecar =="
python3 - "$TMP" "$SIDE2" <<'PY'
import json, zipfile, sys
tmp, sideport = sys.argv[1], sys.argv[2]
install_dir = f"{tmp}/apps-install"
manifest = {
    "slug": "pkgapp", "name": "包安装 App", "version": "2.0.0", "description": "zip 升级测试",
    "trial_days": 7, "base_url": f"http://127.0.0.1:{sideport}", "secret": "s4",
    "permissions": ["pkgdemo:read"],
    "menus": [{"label": "包安装菜单", "href": "/apps/pkgapp", "permission": "pkgdemo:read"}],
    "settings": [{"key": "token", "label": "Token", "type": "secret"}],
    "server": {"cmd": f"python3 {install_dir}/pkgapp/side.py {sideport}", "health": "/healthz"},
}
side = '''from http.server import HTTPServer, BaseHTTPRequestHandler
import json, sys
class H(BaseHTTPRequestHandler):
    def do_GET(self):
        body = json.dumps({"ok": True, "pkg": True, "v": 2}).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    do_POST = do_GET
    def log_message(self, *a): pass
HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
'''
migration = "ALTER TABLE pkgapp_demo ADD COLUMN note TEXT DEFAULT '';\n"
with zipfile.ZipFile(f"{tmp}/pkg2.zip", "w") as z:
    z.writestr("manifest.json", json.dumps(manifest))
    z.writestr("side.py", side)
    z.writestr("migrations/002_alter.sql", migration)
bad = dict(manifest, slug="other")
with zipfile.ZipFile(f"{tmp}/pkg2-bad.zip", "w") as z:
    z.writestr("manifest.json", json.dumps(bad))
PY

c=$(code -X POST "$BASE/api/v1/apps/pkgapp/upgrade" -H 'Content-Type: application/zip' --data-binary @"$TMP/pkg2.zip")
[ "$c" = "200" ] && ok "POST /apps/pkgapp/upgrade → 200" || bad "POST upgrade → $c ($(cat "$TMP/out.json"))"
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["slug"] == "pkgapp" and d["migrations"] == 1, d
PY2
[ $? = 0 ] && ok "upgrade：只跑了新增的 1 个迁移" || bad "upgrade migrations 不对"

c=$(code "$BASE/api/v1/apps/pkgapp")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["version"] == "2.0.0" and d["install_state"] == "installed", d
PY2
[ $? = 0 ] && ok "upgrade 后 version=2.0.0 / installed" || bad "upgrade 后 detail 不对"

python3 - "$TMP/apps-install/.data/pkgapp.db" <<'PY2'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
cols = [r[1] for r in con.execute("pragma table_info(pkgapp_demo)").fetchall()]
assert "note" in cols, cols
n = con.execute("select count(*) from pkgapp_demo").fetchone()[0]
assert n == 1, n
PY2
[ $? = 0 ] && ok "002_alter.sql 已执行，001 未重跑（行数仍 1）" || bad "upgrade 迁移不对"

c=$(code "$BASE/api/v1/apps/pkgapp/x/ping")
[ "$c" = "200" ] && ok "upgrade 后代理 → 200" || bad "upgrade 后代理 → $c"
c=$(code -X POST "$BASE/api/v1/apps/pkgapp/upgrade" -H 'Content-Type: application/zip' --data-binary @"$TMP/pkg2-bad.zip")
[ "$c" = "400" ] && ok "upgrade slug 不匹配 → 400" || bad "upgrade slug 不匹配 → $c"

c=$(code -X POST "$BASE/api/v1/apps/pkgapp/upgrade" -H 'Content-Type: application/zip' --data-binary @"$TMP/pkg2.zip")
[ "$c" = "409" ] && ok "同版本 upgrade → 409（需 force=1）" || bad "同版本 upgrade → $c"
c=$(code -X POST "$BASE/api/v1/apps/pkgapp/upgrade?force=1" -H 'Content-Type: application/zip' --data-binary @"$TMP/pkg2.zip")
[ "$c" = "200" ] && ok "同版本 upgrade?force=1 → 200" || bad "force upgrade → $c"
c=$(code -X POST "$BASE/api/v1/apps/pkgapp/upgrade" -H 'Content-Type: application/zip' --data-binary @"$TMP/pkg.zip")
[ "$c" = "400" ] && ok "降级 upgrade → 400" || bad "降级 upgrade → $c"

echo "== DELETE 也删安装目录 + AppMigration =="
c=$(code -X DELETE "$BASE/api/v1/apps/pkgapp")
[ "$c" = "200" ] && ok "DELETE pkgapp → 200" || bad "DELETE pkgapp → $c"
[ ! -d "$TMP/apps-install/pkgapp" ] && ok "DELETE 后安装目录已删" || bad "DELETE 后安装目录仍在"
python3 - "$DB" <<'PY2'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
n = con.execute("select count(*) from app_migration where slug='pkgapp'").fetchone()[0]
assert n == 0, n
PY2
[ $? = 0 ] && ok "DELETE 后 AppMigration 已清" || bad "DELETE 后 AppMigration 残留"

echo "== App 市场：上架 / 搜索 / 评分 / 安装量 =="
c=$(code -X POST "$BASE/api/v1/app-market" -H 'Content-Type: application/json' -d '{"slug":"pkgapp","name":"包安装 App","summary":"zip 安装测试应用","description":"支持 zip 安装的示例 App","category":"工具","author":"zweq","version":"2.0.0"}')
[ "$c" = "200" ] && ok "POST app-market 上架 → 200" || bad "app-market 上架 → $c ($(cat "$TMP/out.json"))"
c=$(code -X POST "$BASE/api/v1/app-market" -H 'Content-Type: application/json' -d '{"slug":"chatbot","name":"聊天机器人","summary":"自动回复小助手","category":"AI","author":"zweq"}')
[ "$c" = "200" ] && ok "上架第二个市场条目 → 200" || bad "上架第二个 → $c"

c=$(code "$BASE/api/v1/app-market?q=%E5%8C%85%E5%AE%89%E8%A3%85")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["total"] >= 1 and d["items"][0]["slug"] == "pkgapp", d
PY2
[ $? = 0 ] && ok "搜索 q=包安装 → pkgapp" || bad "搜索失败"
c=$(code "$BASE/api/v1/app-market?category=AI")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["total"] == 1 and d["items"][0]["slug"] == "chatbot", d
PY2
[ $? = 0 ] && ok "category=AI → chatbot" || bad "category 过滤失败"
c=$(code "$BASE/api/v1/app-market?q=no-such-xyz")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["total"] == 0, d
PY2
[ $? = 0 ] && ok "搜索无结果 → total 0" || bad "空搜索不对"

c=$(code -X POST "$BASE/api/v1/app-market/pkgapp/rate" -H 'Content-Type: application/json' -d '{"stars":5,"comment":"很好用"}')
[ "$c" = "200" ] && ok "评分 → 200" || bad "评分 → $c ($(cat "$TMP/out.json"))"
c=$(code "$BASE/api/v1/app-market/pkgapp")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
it = d["item"]
assert it["rating_count"] == 1 and abs(it["rating"] - 5.0) < 1e-6, it
assert d["my_rating"] and d["my_rating"]["stars"] == 5, d
PY2
[ $? = 0 ] && ok "detail: rating_count=1 / rating=5.0 / my_rating=5" || bad "评分统计不对"
c=$(code -X POST "$BASE/api/v1/app-market/pkgapp/rate" -H 'Content-Type: application/json' -d '{"stars":3,"comment":"改评"}')
c=$(code "$BASE/api/v1/app-market/pkgapp")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
it = json.load(open(sys.argv[1]))["data"]["item"]
assert it["rating_count"] == 1 and abs(it["rating"] - 3.0) < 1e-6, it
PY2
[ $? = 0 ] && ok "改评：count 仍 1 / rating 3.0" || bad "改评统计不对"
c=$(code -X POST "$BASE/api/v1/app-market/pkgapp/rate" -H 'Content-Type: application/json' -d '{"stars":6}')
[ "$c" = "400" ] && ok "stars=6 → 400" || bad "stars=6 → $c"

c=$(code -X POST "$BASE/api/v1/apps/install" -H 'Content-Type: application/zip' --data-binary @"$TMP/pkg.zip")
[ "$c" = "200" ] && ok "重新 install pkgapp（为安装量）→ 200" || bad "重新 install → $c"
c=$(code "$BASE/api/v1/app-market?sort=rating")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["items"][0]["slug"] == "pkgapp" and d["items"][0]["installs"] == 1, d["items"][0]
PY2
[ $? = 0 ] && ok "install 后 installs=1；sort=rating → pkgapp 第一" || bad "安装量/评分排序不对"

echo "== 市场一键安装：上架→上传安装包→install→installed =="
python3 - "$TMP" <<'PY'
import json, zipfile, sys
tmp = sys.argv[1]
port = 38513
install_dir = f"{tmp}/apps-install"
manifest = {
    "slug": "marketapp", "name": "市场安装 App", "version": "1.0.0",
    "trial_days": 3, "base_url": f"http://127.0.0.1:{port}", "secret": "s5",
    "server": {"cmd": f"python3 {install_dir}/marketapp/side.py {port}", "health": "/healthz"},
}
side = '''from http.server import HTTPServer, BaseHTTPRequestHandler
import json, sys
class H(BaseHTTPRequestHandler):
    def do_GET(self):
        body = json.dumps({"ok": True, "market": True}).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    do_POST = do_GET
    def log_message(self, *a): pass
HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
'''
migration = "CREATE TABLE IF NOT EXISTS marketapp_demo (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT);\nINSERT INTO marketapp_demo (name) VALUES ('mkt');\n"
with zipfile.ZipFile(f"{tmp}/marketapp.zip", "w") as z:
    z.writestr("manifest.json", json.dumps(manifest))
    z.writestr("side.py", side)
    z.writestr("migrations/001_init.sql", migration)
PY
c=$(code -X POST "$BASE/api/v1/app-market" -H 'Content-Type: application/json' -d '{"slug":"marketapp","name":"市场安装 App","summary":"一键安装测试","category":"工具"}')
[ "$c" = "200" ] && ok "上架 marketapp → 200" || bad "上架 marketapp → $c"
c=$(code -X POST "$BASE/api/v1/app-market/marketapp/install")
[ "$c" = "400" ] && ok "未上传安装包 → 400" || bad "未上传安装包 → $c"
c=$(code -X POST "$BASE/api/v1/app-market/marketapp/package" -H 'Content-Type: application/zip' --data-binary @"$TMP/marketapp.zip")
[ "$c" = "200" ] && ok "上传市场安装包 → 200" || bad "上传市场安装包 → $c ($(cat "$TMP/out.json"))"
c=$(code -X POST "$BASE/api/v1/app-market/marketapp/install")
[ "$c" = "200" ] && ok "市场一键安装 → 200" || bad "市场一键安装 → $c ($(cat "$TMP/out.json"))"
c=$(code "$BASE/api/v1/app-market/marketapp")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["item"]["installed"] is True and d["item"]["installs"] == 1, d["item"]
PY2
[ $? = 0 ] && ok "市场详情：installed=true / installs=1" || bad "市场详情 installed 不对"
c=$(code "$BASE/api/v1/apps/marketapp/runtime")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["running"] is True, d
PY2
[ $? = 0 ] && ok "市场安装后 sidecar running" || bad "市场安装后 sidecar 没起"
c=$(code -X POST "$BASE/api/v1/apps/marketapp/trial")
c=$(code "$BASE/api/v1/apps/marketapp/x/ping")
[ "$c" = "200" ] && ok "市场安装 App trial 后代理 → 200" || bad "市场安装 App 代理 → $c"
c=$(code -X POST "$BASE/api/v1/app-market/marketapp/install")
[ "$c" = "409" ] && ok "已安装再装 → 409" || bad "已安装再装 → $c"

echo "== 市场审核：下架/上架 + 评分回复/屏蔽/删除 =="
c=$(code -X POST "$BASE/api/v1/app-market/chatbot/status" -H 'Content-Type: application/json' -d '{"published":false}')
[ "$c" = "200" ] && ok "下架 chatbot → 200" || bad "下架 chatbot → $c"
c=$(code "$BASE/api/v1/app-market?category=AI")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["total"] == 0, d["total"]
PY2
[ $? = 0 ] && ok "下架后默认列表看不到 chatbot" || bad "下架后仍可见"
c=$(code "$BASE/api/v1/app-market?category=AI&include_unpublished=1")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["total"] == 1 and d["items"][0]["published"] is False, d["items"][0]
PY2
[ $? = 0 ] && ok "include_unpublished=1 → 能看到（published=false）" || bad "include_unpublished 不生效"
c=$(code -X POST "$BASE/api/v1/app-market/chatbot/status" -H 'Content-Type: application/json' -d '{"published":true}')
c=$(code "$BASE/api/v1/app-market?category=AI")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
assert json.load(open(sys.argv[1]))["data"]["total"] == 1
PY2
[ $? = 0 ] && ok "重新上架后列表恢复" || bad "重新上架失败"

c=$(code "$BASE/api/v1/app-market/pkgapp")
RID=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["data"]["ratings"][0]["id"])' "$TMP/out.json")
c=$(code -X POST "$BASE/api/v1/app-market/pkgapp/ratings/$RID/reply" -H 'Content-Type: application/json' -d '{"reply":"感谢反馈"}')
[ "$c" = "200" ] && ok "回复评分 → 200" || bad "回复评分 → $c"
c=$(code "$BASE/api/v1/app-market/pkgapp")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["ratings"][0]["reply"] == "感谢反馈", d["ratings"][0]
PY2
[ $? = 0 ] && ok "detail 里能看到回复" || bad "回复没保存"
c=$(code -X POST "$BASE/api/v1/app-market/pkgapp/ratings/$RID/hidden" -H 'Content-Type: application/json' -d '{"hidden":true}')
[ "$c" = "200" ] && ok "屏蔽评分 → 200" || bad "屏蔽评分 → $c"
c=$(code "$BASE/api/v1/app-market/pkgapp")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["item"]["rating_count"] == 0 and d["item"]["rating"] == 0, d["item"]
assert d["ratings"][0]["hidden"] is True, d["ratings"][0]
PY2
[ $? = 0 ] && ok "屏蔽后 rating_count=0 / rating=0" || bad "屏蔽后评分统计没变"
c=$(code -X POST "$BASE/api/v1/app-market/pkgapp/ratings/$RID/hidden" -H 'Content-Type: application/json' -d '{"hidden":false}')
c=$(code "$BASE/api/v1/app-market/pkgapp")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
assert json.load(open(sys.argv[1]))["data"]["item"]["rating_count"] == 1
PY2
[ $? = 0 ] && ok "恢复评分 → rating_count 回到 1" || bad "恢复评分失败"
c=$(code -X DELETE "$BASE/api/v1/app-market/pkgapp/rate")
[ "$c" = "200" ] && ok "删除我的评分 → 200" || bad "删除我的评分 → $c"
c=$(code "$BASE/api/v1/app-market/pkgapp")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["item"]["rating_count"] == 0 and d["my_rating"] is None, d
PY2
[ $? = 0 ] && ok "删除后 rating_count=0 / my_rating=null" || bad "删除评分后状态不对"
c=$(code -X DELETE "$BASE/api/v1/app-market/pkgapp/rate")
[ "$c" = "404" ] && ok "再次删除 → 404" || bad "再次删除 → $c"

echo "== App modules（manifest.modules[]）：列表 / 启停 / 代理 gate =="
python3 - "$TMP" <<'PY'
import json, zipfile, sys
tmp = sys.argv[1]
port = 38514
install_dir = f"{tmp}/apps-install"
manifest = {
    "slug": "modapp", "name": "模块化 App", "version": "1.0.0", "trial_days": 3,
    "base_url": f"http://127.0.0.1:{port}", "secret": "s6",
    "modules": [
        {"name": "alpha", "title": "Alpha", "menus": [{"label": "Alpha 菜单", "href": "/apps/modapp/alpha", "permission": "read"}],
         "permissions": ["read"], "events": ["alpha.created"], "webview_url": "https://h5.example/modapp/alpha"},
        {"name": "beta", "title": "Beta"},
        {"name": "gamma", "title": "Gamma", "depends_on": ["beta"], "access": "public"},
    ],
    "server": {"cmd": f"python3 {install_dir}/modapp/side.py {port}", "health": "/healthz"},
}
side = '''from http.server import HTTPServer, BaseHTTPRequestHandler
import json, sys
class H(BaseHTTPRequestHandler):
    def do_GET(self):
        body = json.dumps({"ok": True, "path": self.path}).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    do_POST = do_GET
    def log_message(self, *a): pass
HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
'''
with zipfile.ZipFile(f"{tmp}/modapp.zip", "w") as z:
    z.writestr("manifest.json", json.dumps(manifest))
    z.writestr("side.py", side)
    z.writestr("migrations/alpha/001_alpha.sql", "CREATE TABLE IF NOT EXISTS modapp_alpha (id INTEGER PRIMARY KEY, name TEXT);\nINSERT INTO modapp_alpha (name) VALUES ('a');\n")
PY
c=$(code -X POST "$BASE/api/v1/apps/install" -H 'Content-Type: application/zip' --data-binary @"$TMP/modapp.zip")
[ "$c" = "200" ] && ok "安装模块化 App → 200" || bad "安装模块化 App → $c ($(cat "$TMP/out.json"))"
python3 - "$DB" "$TMP/apps-install/.data/modapp.db" <<'PY2'
import sqlite3, sys
host = sqlite3.connect(sys.argv[1])
app = sqlite3.connect(sys.argv[2])
rows = app.execute("select name from sqlite_master where type='table' and name='modapp_alpha'").fetchall()
assert rows, 'module migration table missing in app db'
mods = [r[0] for r in host.execute("select module from app_migration where slug='modapp'").fetchall()]
assert 'alpha' in mods, mods
PY2
[ $? = 0 ] && ok "模块迁移 migrations/alpha/*.sql 执行（app 私有库）+ AppMigration.module=alpha" || bad "模块迁移未执行/未记 module"
c=$(code "$BASE/api/v1/apps/modapp/modules")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["modular"] is True and len(d["items"]) == 3, d
assert [i["name"] for i in d["items"]] == ["alpha", "beta", "gamma"], d
assert all(i["enabled"] for i in d["items"]), d
PY2
[ $? = 0 ] && ok "GET modules → alpha/beta enabled，modular=true" || bad "modules 列表不对"

c=$(code -X POST "$BASE/api/v1/apps/modapp/trial")
c=$(code "$BASE/api/v1/apps/modapp/x/alpha/ping")
[ "$c" = "200" ] && ok "alpha 代理 → 200" || bad "alpha 代理 → $c"
c=$(code "$BASE/api/v1/apps/modapp/x/beta/ping")
[ "$c" = "200" ] && ok "beta 代理 → 200" || bad "beta 代理 → $c"
c=$(code "$BASE/api/v1/apps/modapp/x/nosuch/ping")
[ "$c" = "404" ] && ok "未声明的 module → 404 未知模块" || bad "未声明 module → $c"

c=$(code -X POST "$BASE/api/v1/apps/modapp/modules/alpha" -H 'Content-Type: application/json' -d '{"enabled":false}')
[ "$c" = "200" ] && ok "停用 module alpha → 200" || bad "停用 module alpha → $c ($(cat "$TMP/out.json"))"
c=$(code "$BASE/api/v1/apps/modapp/x/alpha/ping")
[ "$c" = "403" ] && ok "停用后 alpha 代理 → 403" || bad "停用后 alpha 代理 → $c"
c=$(code "$BASE/api/v1/apps/modapp/x/beta/ping")
[ "$c" = "200" ] && ok "beta 不受影响 → 200" || bad "beta 受影响 → $c"
c=$(code "$BASE/api/v1/apps/modapp/modules")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
st = {i["name"]: i["enabled"] for i in d["items"]}
assert st["alpha"] is False and st["beta"] is True, st
PY2
[ $? = 0 ] && ok "GET modules → alpha=false / beta=true" || bad "modules 状态不对"
c=$(code -X POST "$BASE/api/v1/apps/modapp/modules/alpha" -H 'Content-Type: application/json' -d '{"enabled":true}')
c=$(code "$BASE/api/v1/apps/modapp/x/alpha/ping")
[ "$c" = "200" ] && ok "重新启用 alpha → 代理 200" || bad "重新启用 alpha → $c"
c=$(code "$BASE/api/v1/apps/modapp/x/gamma/ping")
[ "$c" = "200" ] && ok "gamma（depends_on beta）→ 200" || bad "gamma → $c"
c=$(code -X POST "$BASE/api/v1/apps/modapp/modules/beta" -H 'Content-Type: application/json' -d '{"enabled":false}')
c=$(code "$BASE/api/v1/apps/modapp/x/gamma/ping")
[ "$c" = "403" ] && ok "beta 停用 → gamma（依赖）403" || bad "gamma 依赖检查 → $c"
c=$(code -X POST "$BASE/api/v1/apps/modapp/modules/beta" -H 'Content-Type: application/json' -d '{"enabled":true}')
c=$(code "$BASE/api/v1/apps/modapp/x/gamma/ping")
[ "$c" = "200" ] && ok "启用 beta → gamma 200" || bad "启用 beta 后 gamma → $c"
c=$(curl -s -o "$TMP/out.json" -w '%{http_code}' "$BASE/api/v1/apps/modapp/x/gamma/ping")
[ "$c" = "200" ] && ok "access=public 的 gamma 匿名可调 → 200" || bad "public module 匿名 → $c"
c=$(curl -s -o "$TMP/out.json" -w '%{http_code}' "$BASE/api/v1/apps/modapp/x/alpha/ping")
[ "$c" = "401" ] && ok "access=tenant 的 alpha 匿名 → 401（需登录）" || bad "tenant module 匿名 → $c"
c=$(code -X POST "$BASE/api/v1/apps/modapp/modules/nope" -H 'Content-Type: application/json' -d '{"enabled":false}')
[ "$c" = "404" ] && ok "启停未声明 module → 404" || bad "启停未声明 module → $c"
c=$(code "$BASE/api/v1/admin/nav")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
items = json.load(open(sys.argv[1]))["data"]["items"]
m = [i for i in items if i["label"] == "Alpha 菜单"]
assert m and m[0]["href"] == "/apps/modapp/alpha", m
assert m[0].get("module") == "apps", m[0]
assert m[0].get("permission") == "modapp:alpha:read", m[0]
PY2
[ $? = 0 ] && ok "modular manifest 的 menus 归一化后进 nav" || bad "modular menus 未进 nav"

echo "== module 级 webview_url =="
c=$(code "$BASE/api/v1/apps/modapp/webview")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["url"] == "https://h5.example/modapp/alpha", d
PY2
[ $? = 0 ] && ok "webview（无 module）→ 第一个 module 的 webview_url" || bad "webview fallback 不对"
c=$(code "$BASE/api/v1/apps/modapp/webview?module=alpha")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["url"] == "https://h5.example/modapp/alpha" and d.get("module") == "alpha", d
PY2
[ $? = 0 ] && ok "webview?module=alpha → 该 module 的 url" || bad "module webview 不对"
c=$(code "$BASE/api/v1/apps/modapp/webview?module=beta")
[ "$c" = "400" ] && ok "module 无 webview_url → 400" || bad "无 webview → $c"
c=$(code "$BASE/api/v1/apps/modapp/webview?module=nope")
[ "$c" = "404" ] && ok "webview 未知 module → 404" || bad "webview 未知 module → $c"
c=$(code "$BASE/api/v1/app-webviews")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
items = json.load(open(sys.argv[1]))["data"]["items"]
m = [i for i in items if i.get("module") == "alpha"]
assert m and m[0]["slug"] == "modapp", items
PY2
[ $? = 0 ] && ok "app-webviews 列表含 module=alpha 条目" || bad "app-webviews 缺 module 条目"
c=$(code -X POST "$BASE/api/v1/apps/modapp/modules/alpha" -H 'Content-Type: application/json' -d '{"enabled":false}')
c=$(code "$BASE/api/v1/apps/modapp/webview?module=alpha")
[ "$c" = "403" ] && ok "module 停用 → webview 403" || bad "module 停用 webview → $c"
c=$(code -X POST "$BASE/api/v1/apps/modapp/modules/alpha" -H 'Content-Type: application/json' -d '{"enabled":true}')

echo "== 套餐按 module 授权（plan.modules） =="
c=$(code -X POST "$BASE/api/v1/apps/modapp/plans" -H 'Content-Type: application/json' -d '{"code":"alpha-only","title":"仅 Alpha","price_cents":0,"days":30,"modules":"alpha"}')
[ "$c" = "200" ] && ok "建 plan modules=alpha → 200" || bad "建 plan → $c"
c=$(code "$BASE/api/v1/apps/modapp/plans")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
items = json.load(open(sys.argv[1]))["data"]["items"]
p = [i for i in items if i["code"] == "alpha-only"]
assert p and p[0].get("modules") == "alpha", p
PY2
[ $? = 0 ] && ok "plans 列表带 modules=alpha" || bad "plans modules 字段不对"
c=$(code -X POST "$BASE/api/v1/apps/modapp/subscribe" -H 'Content-Type: application/json' -d '{"plan_code":"alpha-only","note":"gate"}')
[ "$c" = "200" ] && ok "订阅 alpha-only → 200" || bad "订阅 alpha-only → $c"
c=$(code "$BASE/api/v1/apps/modapp/x/alpha/ping")
[ "$c" = "200" ] && ok "alpha 在套餐内 → 200" || bad "alpha 套餐内 → $c"
c=$(code "$BASE/api/v1/apps/modapp/x/beta/ping")
[ "$c" = "403" ] && ok "beta 不在套餐 → 403" || bad "beta 不在套餐 → $c"
c=$(code -X POST "$BASE/api/v1/apps/modapp/plans" -H 'Content-Type: application/json' -d '{"code":"all","title":"全部","price_cents":0,"days":30,"modules":""}')
c=$(code -X POST "$BASE/api/v1/apps/modapp/subscribe" -H 'Content-Type: application/json' -d '{"plan_code":"all","note":"gate"}')
c=$(code "$BASE/api/v1/apps/modapp/x/beta/ping")
[ "$c" = "200" ] && ok "换成 modules 空（全部）的套餐 → beta 200" || bad "全 module 套餐 → $c"

echo "== 升级后 module 集 reconcile（删掉的 module 状态行清掉） =="
python3 - "$TMP" <<'PY'
import json, zipfile, sys
tmp = sys.argv[1]
port = 38514
install_dir = f"{tmp}/apps-install"
manifest = {
    "slug": "modapp", "name": "模块化 App", "version": "2.0.0", "trial_days": 3,
    "base_url": f"http://127.0.0.1:{port}", "secret": "s6",
    "modules": [{"name": "beta", "title": "Beta"}],
    "server": {"cmd": f"python3 {install_dir}/modapp/side.py {port}", "health": "/healthz"},
}
side = '''from http.server import HTTPServer, BaseHTTPRequestHandler
import json, sys
class H(BaseHTTPRequestHandler):
    def do_GET(self):
        body = json.dumps({"ok": True, "path": self.path}).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    do_POST = do_GET
    def log_message(self, *a): pass
HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
'''
with zipfile.ZipFile(f"{tmp}/modapp2.zip", "w") as z:
    z.writestr("manifest.json", json.dumps(manifest))
    z.writestr("side.py", side)
PY
c=$(code -X POST "$BASE/api/v1/apps/modapp/upgrade" -H 'Content-Type: application/zip' --data-binary @"$TMP/modapp2.zip")
[ "$c" = "200" ] && ok "modapp 升级到 2.0.0（modules 只剩 beta）→ 200" || bad "modapp 升级 → $c ($(cat "$TMP/out.json"))"
c=$(code "$BASE/api/v1/apps/modapp/modules")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert [i["name"] for i in d["items"]] == ["beta"], d
assert d["items"][0]["enabled"] is True, d
PY2
[ $? = 0 ] && ok "升级后 modules=[beta]（alpha 的 AppModuleState 被清）" || bad "reconcile 不对"
c=$(code "$BASE/api/v1/apps/modapp/x/beta/ping")
[ "$c" = "200" ] && ok "升级后 beta 代理 → 200" || bad "升级后 beta 代理 → $c"








echo "== apps/hello 示例（pack_app.py → install → greet module → 代理） =="
python3 scripts/pack_app.py apps/hello --app-dir "$TMP/apps-install/hello" --out "$TMP/pack" > "$TMP/pack.out" 2>&1
[ -f "$TMP/pack/hello-1.0.0.zip" ] && ok "pack_app.py 打出 hello-1.0.0.zip" || bad "pack_app.py 失败: $(cat "$TMP/pack.out")"
c=$(code -X POST "$BASE/api/v1/apps/install" -H 'Content-Type: application/zip' --data-binary @"$TMP/pack/hello-1.0.0.zip")
[ "$c" = "200" ] && ok "hello 示例安装 → 200" || bad "hello 示例安装 → $c ($(cat "$TMP/out.json"))"
python3 - "$TMP/apps-install/.data/hello.db" <<'PY2'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
assert con.execute("select 1 from sqlite_master where type='table' and name='hello_greet_log'").fetchone(), 'hello_greet_log missing in app db'
PY2
[ $? = 0 ] && ok "hello 的 migrations/greet/*.sql 执行（app 私有库）" || bad "hello 迁移未执行"
c=$(code "$BASE/api/v1/apps/hello")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
sub = d.get("subscription") or {}
assert sub.get("active") is True and sub.get("plan_code") == "auto" and sub.get("expires_at") == 0, sub
PY2
[ $? = 0 ] && ok "manifest.default_plan → 安装即自动订阅（永久 free plan）" || bad "default_plan 未自动订阅"
c=$(code "$BASE/api/v1/apps/hello/x/greet/hi")
[ "$c" = "200" ] && ok "hello /x/greet/hi → 200" || bad "hello 代理 → $c"
c=$(code "$BASE/api/v1/apps/hello/x/greet/db")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))
assert d.get("db") is True and d.get("count") == 0 and d.get("slug") == "hello", d
assert d.get("host_env_leaked") is False, d
PY2
[ $? = 0 ] && ok "sidecar env: ZWEQ_APP_DB 可读自己库 + 宿主 ZWEQ_SQLITE_PATH 已剥离" || bad "ZWEQ_APP_DB 未注入 / 宿主 env 泄漏"
c=$(code -X POST "$BASE/api/v1/apps/hello/modules/greet" -H 'Content-Type: application/json' -d '{"enabled":false}')
c=$(code "$BASE/api/v1/apps/hello/x/greet/hi")
[ "$c" = "403" ] && ok "停用 greet → 403" || bad "停用 greet → $c"
c=$(code -X POST "$BASE/api/v1/apps/hello/modules/greet" -H 'Content-Type: application/json' -d '{"enabled":true}')

echo "== G4 legacy_prefix alias（/api/v1/shop/* → app 的 /x/<module>/*） =="
python3 - "$TMP" <<'PY'
import json, zipfile, sys
tmp = sys.argv[1]
port = 39005
install_dir = f"{tmp}/apps-install"
manifest = {
    "slug": "legacyapp", "name": "旧路径 alias", "version": "1.0.0",
    "base_url": f"http://127.0.0.1:{port}", "secret": "lg", "trial_days": 0,
    "default_plan": "auto",
    "legacy_prefix": "/api/v1/shop",
    "modules": [{"name": "catalog", "title": "商品", "access": "tenant"}],
    "server": {"cmd": f"python3 {install_dir}/legacyapp/side.py {port}", "health": "/healthz"},
}
side = '''from http.server import HTTPServer, BaseHTTPRequestHandler
import json, sys
class H(BaseHTTPRequestHandler):
    def do_GET(self):
        body = json.dumps({"ok": True, "path": self.path}).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    do_POST = do_GET
    def log_message(self, *a): pass
HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
'''
with zipfile.ZipFile(f"{tmp}/legacyapp.zip", "w") as z:
    z.writestr("manifest.json", json.dumps(manifest))
    z.writestr("side.py", side)
PY
c=$(code -X POST "$BASE/api/v1/apps/install" -H 'Content-Type: application/zip' --data-binary @"$TMP/legacyapp.zip")
[ "$c" = "200" ] && ok "安装 legacyapp（legacy_prefix=/api/v1/shop）→ 200" || bad "安装 legacyapp → $c ($(cat "$TMP/out.json"))"
sleep 6  # legacy alias 缓存的 5s TTL
c=$(code "$BASE/api/v1/shop/products?account_id=1")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))
assert str(d.get("path", "")).startswith("/catalog/products"), d
PY2
[ $? = 0 ] && ok "旧路径 /api/v1/shop/products → alias → app /catalog/products" || bad "legacy_prefix alias 未生效"
c=$(code "$BASE/api/v1/shop/articles?account_id=1")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))
assert "path" not in d, d
PY2
[ $? = 0 ] && ok "未声明 module 的旧路由不 alias → 走宿主 shop" || bad "未声明 module 也被 alias"
c=$(code -X DELETE "$BASE/api/v1/apps/legacyapp")
sleep 6
c=$(code "$BASE/api/v1/shop/products?account_id=1")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))
assert "path" not in d, d
PY2
[ $? = 0 ] && ok "删 App + TTL 过期 → alias 注销，旧路由回宿主" || bad "alias 注销失败"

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


# ================= G2 App Bridge v3（只读：payment.wallet / coupon.userlist / member_card.view / distribution.get） =================
# 追加到 scripts/check_app_platform.sh 的 shutdown leak gate 之前。
# 依赖该脚本已有：$BASE $AUTH $TMP $DB、code()/ok()/bad()。
echo "== G2 App Bridge v3（只读：payment.wallet / coupon.userlist / member_card.view / distribution.get） =="
BRIDGE3_SLUG=bridge3gate
BRIDGE3_SECRET=bridge3-s3cret
BRIDGE3_TENANT=1
BRIDGE3_OPENID=bridge3-gate-openid
cat >"$TMP/bridge3_sign.py" <<'PY'
import hashlib, hmac, sys
secret, method, path, ts, tenant = sys.argv[1:6]
msg = "\n".join([method, path, ts, tenant])
print(hmac.new(secret.encode(), msg.encode(), hashlib.sha256).hexdigest())
PY
cat >"$TMP/bridge3_app.json" <<'JSON'
{"slug":"bridge3gate","name":"Bridge3 Gate","version":"1.0.0","secret":"bridge3-s3cret","manifest":"{\"bridge\":[\"payment.wallet\",\"coupon.userlist\",\"member_card.view\",\"distribution.get\"]}"}
JSON
c=$(code -X POST "$BASE/api/v1/apps" -H 'Content-Type: application/json' --data-binary @"$TMP/bridge3_app.json")
[ "$c" = "200" ] && ok "bridge3: 注册带 v3 bridge manifest 的 App → 200" || bad "bridge3: 注册 → $c ($(cat "$TMP/out.json"))"

# 只读夹具：直接 SQLite 播种（tenant 2 的同 openid/account/fan 行是诱饵，验证按签名租户过滤）。
python3 - "$DB" "$BRIDGE3_OPENID" <<'PY2'
import sqlite3, sys, time
con = sqlite3.connect(sys.argv[1], timeout=10)
openid = sys.argv[2]
now = int(time.time())
cur = con.cursor()
cur.execute("INSERT INTO wallet (tenant_id, account_id, fan_id, balance, created_at, updated_at) VALUES (1,1,424242,'15680',?,?)", (now, now))
cur.execute("INSERT INTO wallet (tenant_id, account_id, fan_id, balance, created_at, updated_at) VALUES (2,1,424242,'99999',?,?)", (now, now))
cur.execute("INSERT INTO coupon (tenant_id, account_id, title, amount, min_amount, total, per_user, start_at, end_at, status, created_at, updated_at) VALUES (1,1,'bridge3-gate-coupon','500','1000',10,1,0,?,1,?,?)", (now + 86400, now, now))
coupon_id = cur.lastrowid
cur.execute("INSERT INTO coupon_user (tenant_id, account_id, openid, coupon_id, code, status, used_at, created_at, updated_at) VALUES (1,1,?,?,'CP-BRIDGE3-GATE','unused',0,?,?)", (openid, coupon_id, now, now))
cur.execute("INSERT INTO coupon_user (tenant_id, account_id, openid, coupon_id, code, status, used_at, created_at, updated_at) VALUES (2,1,?,?,'CP-BRIDGE3-GATE-T2','unused',0,?,?)", (openid, coupon_id, now, now))
cur.execute("INSERT INTO member_card_level (tenant_id, account_id, name, level, discount, points_ratio, threshold, status, created_at, updated_at) VALUES (1,1,'bridge3银卡',2,950,120,0,1,?,?)", (now, now))
level_id = cur.lastrowid
cur.execute("INSERT INTO member_account (tenant_id, account_id, openid, level_id, points, total_points, created_at, updated_at) VALUES (1,1,?,?,1280,5000,?,?)", (openid, level_id, now, now))
cur.execute("INSERT INTO member_account (tenant_id, account_id, openid, level_id, points, total_points, created_at, updated_at) VALUES (2,1,?,?,7777,8888,?,?)", (openid, level_id, now, now))
cur.execute("INSERT INTO distributor (tenant_id, account_id, openid, parent_openid, commission_balance, total_commission, status, created_at, updated_at) VALUES (1,1,?,'','5680','12500',1,?,?)", (openid, now, now))
cur.execute("INSERT INTO distributor (tenant_id, account_id, openid, parent_openid, commission_balance, total_commission, status, created_at, updated_at) VALUES (2,1,?,'','1','2',1,?,?)", (openid, now, now))
con.commit()
con.close()
PY2
[ $? = 0 ] && ok "bridge3: 播种 wallet/coupon_user/member_account/distributor（含 tenant 2 诱饵）" || bad "bridge3: 播种失败"

b3_get() {
  local path="$1"; local qs="${2:-}"
  local ts; ts=$(date +%s)
  local sig; sig=$(python3 "$TMP/bridge3_sign.py" "$BRIDGE3_SECRET" GET "$path" "$ts" "$BRIDGE3_TENANT")
  code "$BASE$path$qs" \
    -H "X-Zweq-App-Slug: $BRIDGE3_SLUG" -H "X-Zweq-Tenant: $BRIDGE3_TENANT" \
    -H "X-Zweq-Ts: $ts" -H "X-Zweq-Signature: $sig"
}

# payment.wallet：?account_id=&fan_id= → {account_id,fan_id,balance,updated_at}；无钱包 → balance 0。
BRIDGE3_WALLET_PATH="/api/v1/apps/$BRIDGE3_SLUG/bridge/payment.wallet"
c=$(b3_get "$BRIDGE3_WALLET_PATH" "?account_id=1&fan_id=424242")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["account_id"] == 1 and d["fan_id"] == 424242 and d["balance"] == 15680, d
blob = json.dumps(d).lower()
assert "tenant" not in blob and "secret" not in blob, d
PY2
then
  ok "bridge3 payment.wallet 有效 HMAC → 200 + balance=15680（tenant 2 的 99999 不返回）"
else
  bad "bridge3 payment.wallet → $c ($(cat "$TMP/out.json"))"
fi
c=$(b3_get "$BRIDGE3_WALLET_PATH" "?account_id=1&fan_id=777777")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["balance"] == 0, d
PY2
then
  ok "bridge3 payment.wallet 无钱包 → 200 + balance=0"
else
  bad "bridge3 payment.wallet 无钱包 → $c ($(cat "$TMP/out.json"))"
fi
c=$(b3_get "$BRIDGE3_WALLET_PATH" "?account_id=abc&fan_id=424242")
[ "$c" = "400" ] && ok "bridge3 payment.wallet 非法 account_id → 400" || bad "bridge3 payment.wallet 非法参数 → $c"
c=$(b3_get "$BRIDGE3_WALLET_PATH" "?account_id=1")
[ "$c" = "400" ] && ok "bridge3 payment.wallet 缺 fan_id → 400" || bad "bridge3 payment.wallet 缺参 → $c"

# coupon.userlist：?account_id=&openid=&page?&page_size? → 最小用户券列表（带券模板 title/amount）。
BRIDGE3_COUPON_PATH="/api/v1/apps/$BRIDGE3_SLUG/bridge/coupon.userlist"
c=$(b3_get "$BRIDGE3_COUPON_PATH" "?account_id=1&openid=$BRIDGE3_OPENID")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["total"] == 1 and len(d["list"]) == 1, d
it = d["list"][0]
assert it["title"] == "bridge3-gate-coupon" and it["amount"] == 500 and it["min_amount"] == 1000, it
assert it["status"] == "unused" and it["code"] == "CP-BRIDGE3-GATE", it
assert it["expired"] is False and it["end_at"] > 0 and it["used_at"] == 0, it
assert d["page"] == 1 and d["page_size"] == 20, d
blob = json.dumps(d).lower()
assert "tenant" not in blob and "openid" not in blob, d
assert "CP-BRIDGE3-GATE-T2" not in json.dumps(d), d
PY2
then
  ok "bridge3 coupon.userlist 有效 HMAC → 200 + 最小字段（tenant 2 券不返回）"
else
  bad "bridge3 coupon.userlist → $c ($(cat "$TMP/out.json"))"
fi
c=$(b3_get "$BRIDGE3_COUPON_PATH" "?account_id=1&openid=$BRIDGE3_OPENID&page=2&page_size=1")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["total"] == 1 and d["list"] == [] and d["page"] == 2 and d["page_size"] == 1, d
PY2
then
  ok "bridge3 coupon.userlist 分页 → 200（total=1, page=2 空）"
else
  bad "bridge3 coupon.userlist 分页 → $c ($(cat "$TMP/out.json"))"
fi
c=$(b3_get "$BRIDGE3_COUPON_PATH" "?account_id=1&openid=$BRIDGE3_OPENID&page_size=101")
[ "$c" = "400" ] && ok "bridge3 coupon.userlist page_size>100 → 400" || bad "bridge3 coupon.userlist page_size → $c"

# member_card.view：?account_id=&openid= → {level,level_name,discount,points,total_points,...}。
BRIDGE3_MEMBER_PATH="/api/v1/apps/$BRIDGE3_SLUG/bridge/member_card.view"
c=$(b3_get "$BRIDGE3_MEMBER_PATH" "?account_id=1&openid=$BRIDGE3_OPENID")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["level"] == 2 and d["level_name"] == "bridge3银卡" and d["discount"] == 950, d
assert d["points"] == 1280 and d["total_points"] == 5000 and d["account_id"] == 1, d
blob = json.dumps(d).lower()
assert "tenant" not in blob and "secret" not in blob, d
PY2
then
  ok "bridge3 member_card.view 有效 HMAC → 200 + level/discount/points（tenant 2 不返回）"
else
  bad "bridge3 member_card.view → $c ($(cat "$TMP/out.json"))"
fi
c=$(b3_get "$BRIDGE3_MEMBER_PATH" "?account_id=1&openid=bridge3-gate-no-such")
[ "$c" = "404" ] && ok "bridge3 member_card.view 不存在 → 404" || bad "bridge3 member_card.view 不存在 → $c ($(cat "$TMP/out.json"))"

# distribution.get：?account_id=&openid= → {status,commission_balance,total_commission,...}。
BRIDGE3_DIST_PATH="/api/v1/apps/$BRIDGE3_SLUG/bridge/distribution.get"
c=$(b3_get "$BRIDGE3_DIST_PATH" "?account_id=1&openid=$BRIDGE3_OPENID")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["status"] == 1 and d["commission_balance"] == 5680 and d["total_commission"] == 12500, d
assert d["account_id"] == 1 and d["openid"] == "bridge3-gate-openid", d
blob = json.dumps(d).lower()
assert "tenant" not in blob and "parent_openid" not in blob and "secret" not in blob, d
PY2
then
  ok "bridge3 distribution.get 有效 HMAC → 200 + status/佣金余额（tenant 2 不返回）"
else
  bad "bridge3 distribution.get → $c ($(cat "$TMP/out.json"))"
fi
c=$(b3_get "$BRIDGE3_DIST_PATH" "?account_id=1&openid=bridge3-gate-no-such")
[ "$c" = "404" ] && ok "bridge3 distribution.get 不存在 → 404" || bad "bridge3 distribution.get 不存在 → $c ($(cat "$TMP/out.json"))"

# 非 GET → 405；未声明能力 → 403；错签 → 401。
BRIDGE3_PTS=$(date +%s)
BRIDGE3_PSIG=$(python3 "$TMP/bridge3_sign.py" "$BRIDGE3_SECRET" POST "$BRIDGE3_COUPON_PATH" "$BRIDGE3_PTS" "$BRIDGE3_TENANT")
c=$(code -X POST "$BASE$BRIDGE3_COUPON_PATH?account_id=1&openid=$BRIDGE3_OPENID" \
  -H "X-Zweq-App-Slug: $BRIDGE3_SLUG" -H "X-Zweq-Tenant: $BRIDGE3_TENANT" \
  -H "X-Zweq-Ts: $BRIDGE3_PTS" -H "X-Zweq-Signature: $BRIDGE3_PSIG")
[ "$c" = "405" ] && ok "bridge3 只读能力非 GET → 405" || bad "bridge3 只读能力非 GET → $c ($(cat "$TMP/out.json"))"
BRIDGE3_UPATH="/api/v1/apps/$BRIDGE3_SLUG/bridge/user.get"
BRIDGE3_UTS=$(date +%s)
BRIDGE3_USIG=$(python3 "$TMP/bridge3_sign.py" "$BRIDGE3_SECRET" GET "$BRIDGE3_UPATH" "$BRIDGE3_UTS" "$BRIDGE3_TENANT")
c=$(code "$BASE$BRIDGE3_UPATH?id=1" \
  -H "X-Zweq-App-Slug: $BRIDGE3_SLUG" -H "X-Zweq-Tenant: $BRIDGE3_TENANT" \
  -H "X-Zweq-Ts: $BRIDGE3_UTS" -H "X-Zweq-Signature: $BRIDGE3_USIG")
[ "$c" = "403" ] && ok "bridge3 未在 manifest.bridge 声明的能力 → 403" || bad "bridge3 未声明能力 → $c ($(cat "$TMP/out.json"))"
BRIDGE3_BTS=$(date +%s)
BRIDGE3_BSIG=$(python3 "$TMP/bridge3_sign.py" "wrong-secret" GET "$BRIDGE3_WALLET_PATH" "$BRIDGE3_BTS" "$BRIDGE3_TENANT")
c=$(code "$BASE$BRIDGE3_WALLET_PATH?account_id=1&fan_id=424242" \
  -H "X-Zweq-App-Slug: $BRIDGE3_SLUG" -H "X-Zweq-Tenant: $BRIDGE3_TENANT" \
  -H "X-Zweq-Ts: $BRIDGE3_BTS" -H "X-Zweq-Signature: $BRIDGE3_BSIG")
[ "$c" = "401" ] && ok "bridge3 错误签名 → 401" || bad "bridge3 错误签名 → $c"

echo "== apps/shop 本体（Zig zmodu modulith sidecar；content+catalog 切片，legacy_prefix 接管 /api/v1/shop） =="
( cd apps/shop && zig build ) > "$TMP/shop_zigbuild.out" 2>&1
[ -x apps/shop/zig-out/bin/shop-sidecar ] && ok "apps/shop zig build → zig-out/bin/shop-sidecar" || bad "shop zig build → $(tail -5 "$TMP/shop_zigbuild.out")"
python3 scripts/pack_app.py apps/shop --app-dir "$TMP/apps-install/shop" --out "$TMP/pack" > "$TMP/pack_shop.out" 2>&1
[ -f "$TMP/pack/shop-0.2.0.zip" ] && ok "pack_app.py 打出 shop-0.2.0.zip" || bad "pack shop → $(cat "$TMP/pack_shop.out")"
c=$(code -X POST "$BASE/api/v1/apps/install" -H 'Content-Type: application/zip' --data-binary @"$TMP/pack/shop-0.2.0.zip")
[ "$c" = "200" ] && ok "shop app 安装 → 200" || bad "shop app 安装 → $c ($(cat "$TMP/out.json"))"
c=$(code "$BASE/api/v1/apps/shop")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
sub = d.get("subscription") or {}
assert sub.get("active") is True and sub.get("plan_code") == "legacy" and sub.get("expires_at") == 0, sub
PY2
[ $? = 0 ] && ok "shop default_plan=legacy → 安装即自动订阅（永久）" || bad "shop default_plan 未自动订阅"
sleep 6
c=$(code -X POST "$BASE/api/v1/apps/shop/x/content/admin/articles" -H 'Content-Type: application/json' -d '{"account_id":1,"title":"Shop App 文章","content":"from app sidecar"}')
SHOP_AID=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["data"]["id"])' "$TMP/out.json" 2>/dev/null)
[ "$c" = "200" ] && [ -n "$SHOP_AID" ] && ok "app 路径 post /x/content/admin/articles → 200 (id=$SHOP_AID)" || bad "app 文章创建 → $c ($(cat "$TMP/out.json"))"
c=$(code "$BASE/api/v1/shop/articles?account_id=1")
python3 - "$TMP/out.json" "$SHOP_AID" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert any(a["title"] == "Shop App 文章" for a in d["list"]), d
assert d.get("pageSize") == 20 and d.get("page") == 1, d
PY2
[ $? = 0 ] && ok "旧路径 /api/v1/shop/articles → legacy_prefix alias → app 文章可见" || bad "旧路径未走 app"
c=$(code "$BASE/api/v1/shop/articles/$SHOP_AID")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["title"] == "Shop App 文章" and d["content"] == "from app sidecar", d
PY2
[ $? = 0 ] && ok "旧路径 /api/v1/shop/articles/{id} → app 详情" || bad "旧路径详情不对"
python3 - "$TMP/apps-install/.data/shop.db" <<'PY2'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
con.execute("insert into shop_category (tenant_id, account_id, name, parent_id, sort) values (1,1,'数码',0,0)")
pid = con.execute("insert into shop_product (tenant_id,account_id,category_id,name,image,images,content,price,original_price,stock,sales,status) values (1,1,1,'App 商品','','[]','','1234','2000',5,0,1)").lastrowid
con.execute("insert into shop_product_sku (tenant_id,account_id,product_id,spec_json,image,price,stock) values (1,1,?,'[]','','1234',5)", (pid,))
con.commit()
PY2
SHOP_PID=$(python3 -c 'import sqlite3,sys; print(sqlite3.connect(sys.argv[1]).execute("select id from shop_product where name=?",("App 商品",)).fetchone()[0])' "$TMP/apps-install/.data/shop.db")
c=$(code "$BASE/api/v1/shop/products?account_id=1")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["list"] and d["list"][0]["name"] == "App 商品" and d["list"][0]["price"] == 1234, d
PY2
[ $? = 0 ] && ok "旧路径 /api/v1/shop/products → app 商品列表（price int）" || bad "app 商品列表不对"
c=$(code "$BASE/api/v1/shop/products/$SHOP_PID")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["product"]["name"] == "App 商品" and len(d["skus"]) == 1 and d["skus"][0]["price"] == 1234, d
PY2
[ $? = 0 ] && ok "旧路径 /api/v1/shop/products/{id} → app 详情 + skus" || bad "app 商品详情不对"
c=$(code "$BASE/api/v1/shop/categories?account_id=1")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert isinstance(d, list) and any(c["name"] == "数码" for c in d), d
PY2
[ $? = 0 ] && ok "旧路径 /api/v1/shop/categories → app 分类（data 数组）" || bad "app 分类不对"
c=$(code -X POST "$BASE/api/v1/apps/shop/modules/catalog" -H 'Content-Type: application/json' -d '{"enabled":false}')
c=$(code "$BASE/api/v1/shop/products?account_id=1")
[ "$c" = "403" ] && ok "停 catalog → /shop/products 403（module gate）" || bad "停 catalog → $c"
c=$(code "$BASE/api/v1/shop/articles?account_id=1")
[ "$c" = "200" ] && ok "content 不受影响 → 200" || bad "content 受影响 → $c"
c=$(code -X POST "$BASE/api/v1/apps/shop/modules/catalog" -H 'Content-Type: application/json' -d '{"enabled":true}')
c=$(code "$BASE/api/v1/shop/orders?account_id=1")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))
assert d.get("code") == 400 and "openid" in (d.get("msg") or ""), d
PY2
[ $? = 0 ] && ok "未声明的 trade module 旧路径仍落宿主 shop（400 缺 openid）" || bad "trade 旧路径 → $c ($(cat "$TMP/out.json"))"

c=$(code "$BASE/api/v1/apps/bridgegate/bridge")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
caps = d["capabilities"]
names = [c["name"] for c in caps]
assert len(caps) == 11, names
assert "audit.log" in names and "payment.wallet" in names and "distribution.get" in names
assert all(c.get("version") == 1 and c.get("method") for c in caps), caps[0]
assert d.get("api_version"), d
PY2
[ $? = 0 ] && ok "bridge 契约 discovery → 11 capability + api_version" || bad "bridge contract discovery 不对"

# ================= G2 App Bridge installation token（ZWEQ_APP_TOKEN） =================
# 追加在 G2 App Bridge 块之后：复用已注册的 bridgegate（secret bridge-s3cret，tenant 1，
# manifest.bridge 含 audit.log / setting.get）。
# 依赖该脚本已有：$BASE $AUTH $TMP、code()/ok()/bad()。
echo "== G2 App Bridge installation token（ZWEQ_APP_TOKEN） =="

BT_SLUG=bridgegate
BT_SECRET=bridge-s3cret
BT_TENANT=1
BT_SETTING_KEY=bridge_install_probe

cat >"$TMP/bridge_token.py" <<'PY'
import hashlib, hmac, sys
secret, tenant, slug = sys.argv[1:4]
msg = "zqt\n" + tenant + "\n" + slug
print("zqt." + tenant + "." + slug + "." + hmac.new(secret.encode(), msg.encode(), hashlib.sha256).hexdigest())
PY

BT_TOKEN=$(python3 "$TMP/bridge_token.py" "$BT_SECRET" "$BT_TENANT" "$BT_SLUG")

# token 请求不能带管理端 JWT 的 Authorization（code() 总是带 $AUTH，那会落到 HMAC 路径）。
bt_code() { curl -s -o "$TMP/out.json" -w '%{http_code}' "$@"; }

BT_PATH="/api/v1/apps/$BT_SLUG/bridge/setting.get"
c=$(code -X PUT "$BASE/api/v1/settings/$BT_SETTING_KEY" -H 'Content-Type: application/json' -d '{"value":"bridge-token-ok"}')
[ "$c" = "200" ] && ok "bridge token: 预置 setting → 200" || bad "bridge token: 预置 setting → $c ($(cat "$TMP/out.json"))"

# 有效安装 token → 200 + setting.get 值（跳过 X-Zweq-* 四头）。
c=$(bt_code "$BASE$BT_PATH?key=$BT_SETTING_KEY" -H "Authorization: Bearer $BT_TOKEN")
[ "$c" = "200" ] && ok "bridge token: valid installation token → 200" || bad "bridge token: setting.get → $c ($(cat "$TMP/out.json"))"
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["value"] == "bridge-token-ok", d
PY2
[ $? = 0 ] && ok "bridge token: setting.get 值正确" || bad "bridge token: setting.get 值不符 ($(cat "$TMP/out.json"))"

# 篡改 hex → 401。
BT_BAD_TOKEN="${BT_TOKEN%?}0"
[ "$BT_BAD_TOKEN" = "$BT_TOKEN" ] && BT_BAD_TOKEN="${BT_TOKEN%?}1"
c=$(bt_code "$BASE$BT_PATH?key=$BT_SETTING_KEY" -H "Authorization: Bearer $BT_BAD_TOKEN")
[ "$c" = "401" ] && ok "bridge token: tampered token → 401" || bad "bridge token: tampered token → $c ($(cat "$TMP/out.json"))"

# 错 slug 的 token（同 secret，不同 slug）→ 401。
BT_WRONG_SLUG_TOKEN=$(python3 "$TMP/bridge_token.py" "$BT_SECRET" "$BT_TENANT" "bridgegate-other")
c=$(bt_code "$BASE$BT_PATH?key=$BT_SETTING_KEY" -H "Authorization: Bearer $BT_WRONG_SLUG_TOKEN")
[ "$c" = "401" ] && ok "bridge token: token 的 slug 不符 → 401" || bad "bridge token: wrong slug → $c ($(cat "$TMP/out.json"))"

# 带了有效 zqt. token 后坏 token 不回退 HMAC：坏 token + 合法 HMAC 头 → 401。
BT_TS=$(date +%s)
BT_SIG=$(python3 "$TMP/bridge_sign.py" "$BT_SECRET" GET "$BT_PATH" "$BT_TS" "$BT_TENANT")
c=$(bt_code "$BASE$BT_PATH?key=$BT_SETTING_KEY" \
  -H "Authorization: Bearer $BT_BAD_TOKEN" \
  -H "X-Zweq-App-Slug: $BT_SLUG" -H "X-Zweq-Tenant: $BT_TENANT" \
  -H "X-Zweq-Ts: $BT_TS" -H "X-Zweq-Signature: $BT_SIG")
[ "$c" = "401" ] && ok "bridge token: bad token + valid HMAC → 401（不回退）" || bad "bridge token: bad token 回退了 HMAC → $c ($(cat "$TMP/out.json"))"

# 旧 HMAC 四头仍然可用（code() 还带管理端 JWT 的 Authorization → 不是 zqt. → 回落 HMAC）。
BT_TS=$(date +%s)
BT_SIG=$(python3 "$TMP/bridge_sign.py" "$BT_SECRET" GET "$BT_PATH" "$BT_TS" "$BT_TENANT")
c=$(code "$BASE$BT_PATH?key=$BT_SETTING_KEY" \
  -H "X-Zweq-App-Slug: $BT_SLUG" -H "X-Zweq-Tenant: $BT_TENANT" \
  -H "X-Zweq-Ts: $BT_TS" -H "X-Zweq-Signature: $BT_SIG")
[ "$c" = "200" ] && ok "bridge token: plain HMAC fallback（带 admin Authorization）→ 200" || bad "bridge token: HMAC fallback → $c ($(cat "$TMP/out.json"))"

# token 认证不绕过 manifest.bridge：未声明能力 setting.set 仍 → 403。
BT_UPATH="/api/v1/apps/$BT_SLUG/bridge/setting.set"
c=$(bt_code -X POST "$BASE$BT_UPATH" -H "Authorization: Bearer $BT_TOKEN" -H 'Content-Type: application/json' -d '{"key":"x","value":"y"}')
[ "$c" = "403" ] && ok "bridge token: 未声明能力仍 → 403" || bad "bridge token: 未声明能力 → $c ($(cat "$TMP/out.json"))"

# gate block: outbox admin/replay API + app lifecycle events
# 依赖主闸门已有：$BASE $AUTH $TMP $DB 以及 code() / ok() / bad()。
echo "== outbox admin API（failed / DLQ 可见性 + replay） =="

cat >"$TMP/outbox_gate_app.json" <<'JSON'
{"slug":"outboxgate","name":"Outbox Gate","version":"1.0.0","base_url":"https://example.com/outbox-gate","secret":"outbox-gate-secret","manifest":"{\"events\":[\"gate.outbox.replay\",\"app.enabled\",\"app.disabled\"]}"}
JSON
c=$(code -X POST "$BASE/api/v1/apps" -H 'Content-Type: application/json' --data-binary @"$TMP/outbox_gate_app.json")
[ "$c" = "200" ] && ok "outbox: 注册 outboxgate → 200" || bad "outbox: 注册 → $c ($(cat "$TMP/out.json"))"

# 用 sqlite 直接造 failed 行（attempts=max_attempts=8）；另造 tenant=2 诱饵验证隔离。
OUTBOX_IDS=$(python3 - "$DB" <<'PY'
import sqlite3, sys, time
con = sqlite3.connect(sys.argv[1], timeout=10)
now = int(time.time())
cols = {r[1] for r in con.execute("PRAGMA table_info(app_event_outbox)")}
need = {"event","tenant_id","slug","data_json","status","attempts","max_attempts","available_at","claim_owner","claimed_until","last_error","task_id","created_at","updated_at"}
assert need <= cols, cols
cur = con.cursor()
def ins(tenant):
    cur.execute("INSERT INTO app_event_outbox (event,tenant_id,slug,data_json,status,attempts,max_attempts,available_at,claim_owner,claimed_until,last_error,task_id,created_at,updated_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
        ("gate.outbox.replay", tenant, "outboxgate", '{"slug":"outboxgate"}', "failed", 8, 8, now-10, "", 0, "gate seeded failure", 0, now-10, now-10))
    return cur.lastrowid
row_id = ins(1)
foreign_id = ins(2)
con.commit()
con.close()
print(row_id, foreign_id)
PY
)
OUTBOX_ID=$(echo "$OUTBOX_IDS" | awk '{print $1}')
OUTBOX_FOREIGN_ID=$(echo "$OUTBOX_IDS" | awk '{print $2}')
[ -n "$OUTBOX_ID" ] && ok "outbox: sqlite 造 failed 行 id=$OUTBOX_ID" || bad "outbox: sqlite 造行失败"

c=$(code "$BASE/api/v1/apps/outboxgate/outbox?status=failed&limit=50")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" "$OUTBOX_ID" "$OUTBOX_FOREIGN_ID" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
items = d["items"]
ids = [i["id"] for i in items]
assert int(sys.argv[2]) in ids, ids
assert int(sys.argv[3]) not in ids, ids
it = next(i for i in items if i["id"] == int(sys.argv[2]))
for k in ("id","event","status","attempts","max_attempts","last_error","available_at","created_at","updated_at","task_id"):
    assert k in it, (k, it)
assert it["status"] == "failed" and it["attempts"] == 8 and it["max_attempts"] == 8 and it["last_error"], it
assert it["event"] == "gate.outbox.replay" and it["task_id"] == 0, it
PY2
then ok "outbox: GET ?status=failed → 本租户行 + 全字段，tenant2 诱饵不泄露"
else bad "outbox: GET failed → $c ($(cat "$TMP/out.json"))"
fi

c=$(code "$BASE/api/v1/apps/outboxgate/outbox")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" "$OUTBOX_ID" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["status"] == "failed", d.get("status")
assert int(sys.argv[2]) in [i["id"] for i in d["items"]], d["items"]
PY2
then ok "outbox: 不带 status 默认 failed"
else bad "outbox: 默认 status → $c ($(cat "$TMP/out.json"))"
fi

c=$(code "$BASE/api/v1/apps/outboxgate/outbox?status=bogus")
[ "$c" = "400" ] && ok "outbox: 非法 status → 400" || bad "outbox: 非法 status → $c"

c=$(code "$BASE/api/v1/apps/outboxgate/outbox/stats")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
for k in ("pending","claimed","dispatched","skipped","failed","total"):
    assert k in d, d
assert d["failed"] >= 1 and d["total"] >= 1, d
PY2
then ok "outbox: stats → 各状态计数 + total"
else bad "outbox: stats → $c ($(cat "$TMP/out.json"))"
fi

c=$(code -X POST "$BASE/api/v1/apps/outboxgate/outbox/$OUTBOX_FOREIGN_ID/replay")
[ "$c" = "404" ] && ok "outbox: 跨租户行 replay → 404" || bad "outbox: 跨租户 replay → $c"

c=$(code -X POST "$BASE/api/v1/apps/outboxgate/outbox/$OUTBOX_ID/replay")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" "$OUTBOX_ID" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d.get("ok") is True and d.get("id") == int(sys.argv[2]), d
PY2
then ok "outbox: POST replay failed → 200 {ok:true}"
else bad "outbox: replay → $c ($(cat "$TMP/out.json"))"
fi

# replay 后立即 pollEventOutbox 快路：事件已订阅 → 应立刻 dispatched（attempts 重置后=1）。
c=$(code "$BASE/api/v1/apps/outboxgate/outbox?status=dispatched&limit=50")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" "$OUTBOX_ID" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
hit = [i for i in d["items"] if i["id"] == int(sys.argv[2])]
assert hit, [i["id"] for i in d["items"]]
it = hit[0]
assert it["status"] == "dispatched" and it["attempts"] == 1 and it["task_id"] > 0, it
assert it["last_error"] == "", it
PY2
then ok "outbox: replay → 重置后重投递 dispatched（attempts=1, task_id>0）"
else bad "outbox: replay 后未 dispatched → $c ($(cat "$TMP/out.json"))"
fi

c=$(code "$BASE/api/v1/apps/outboxgate/outbox?status=failed&limit=50")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" "$OUTBOX_ID" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert int(sys.argv[2]) not in [i["id"] for i in d["items"]], d
PY2
then ok "outbox: replay 后不再出现在 failed 列表"
else bad "outbox: replay 后 failed 列表 → $c ($(cat "$TMP/out.json"))"
fi

c=$(code -X POST "$BASE/api/v1/apps/outboxgate/outbox/$OUTBOX_ID/replay")
[ "$c" = "409" ] && ok "outbox: dispatched 再 replay → 409" || bad "outbox: dispatched 再 replay → $c"

echo "== App 生命周期事件（app.installed / app.upgraded / app.disabled / app.enabled） =="
python3 - "$TMP" <<'PY'
import json, zipfile, sys
tmp = sys.argv[1]
def write(path, version):
    manifest = {
        "slug": "outboxlife", "name": "Outbox Life", "version": version,
        "description": "lifecycle gate", "base_url": "https://example.com/outbox-life",
        "secret": "outbox-life-secret",
        "events": ["app.installed", "app.upgraded", "app.enabled", "app.disabled"],
    }
    with zipfile.ZipFile(path, "w") as z:
        z.writestr("manifest.json", json.dumps(manifest))
write(f"{tmp}/outboxlife-1.zip", "1.0.0")
write(f"{tmp}/outboxlife-2.zip", "2.0.0")
PY

c=$(code -X POST "$BASE/api/v1/apps/install" -H 'Content-Type: application/zip' --data-binary @"$TMP/outboxlife-1.zip")
[ "$c" = "200" ] && ok "lifecycle: zip install outboxlife → 200" || bad "lifecycle: install → $c ($(cat "$TMP/out.json"))"
c=$(code "$BASE/api/v1/apps/outboxlife/outbox?status=dispatched&limit=50")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
items = json.load(open(sys.argv[1]))["data"]["items"]
assert any(i["event"] == "app.installed" for i in items), [i["event"] for i in items]
PY2
then ok "lifecycle: install 成功 → app.installed dispatched"
else bad "lifecycle: app.installed → $c ($(cat "$TMP/out.json"))"
fi

c=$(code -X POST "$BASE/api/v1/apps/outboxlife/upgrade" -H 'Content-Type: application/zip' --data-binary @"$TMP/outboxlife-2.zip")
[ "$c" = "200" ] && ok "lifecycle: upgrade outboxlife → 200" || bad "lifecycle: upgrade → $c ($(cat "$TMP/out.json"))"
c=$(code "$BASE/api/v1/apps/outboxlife/outbox?status=dispatched&limit=50")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
items = json.load(open(sys.argv[1]))["data"]["items"]
assert any(i["event"] == "app.upgraded" for i in items), [i["event"] for i in items]
PY2
then ok "lifecycle: upgrade 成功 → app.upgraded dispatched"
else bad "lifecycle: app.upgraded → $c ($(cat "$TMP/out.json"))"
fi

c=$(code -X POST "$BASE/api/v1/apps/outboxlife/status" -H 'Content-Type: application/json' -d '{"status":"disabled"}')
[ "$c" = "200" ] && ok "lifecycle: setStatus disabled → 200" || bad "lifecycle: disable → $c ($(cat "$TMP/out.json"))"
c=$(code "$BASE/api/v1/apps/outboxlife/outbox?status=skipped&limit=50")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
items = json.load(open(sys.argv[1]))["data"]["items"]
assert any(i["event"] == "app.disabled" for i in items), [i["event"] for i in items]
PY2
then ok "lifecycle: disabled 后 app.disabled 落 outbox skipped（active 闸门，按设计）"
else bad "lifecycle: app.disabled outbox → $c ($(cat "$TMP/out.json"))"
fi

c=$(code -X POST "$BASE/api/v1/apps/outboxlife/status" -H 'Content-Type: application/json' -d '{"status":"active"}')
[ "$c" = "200" ] && ok "lifecycle: setStatus active → 200" || bad "lifecycle: enable → $c ($(cat "$TMP/out.json"))"
c=$(code "$BASE/api/v1/apps/outboxlife/outbox?status=dispatched&limit=50")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
items = json.load(open(sys.argv[1]))["data"]["items"]
assert any(i["event"] == "app.enabled" for i in items), [i["event"] for i in items]
PY2
then ok "lifecycle: enabled 后 app.enabled dispatched"
else bad "lifecycle: app.enabled → $c ($(cat "$TMP/out.json"))"
fi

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

# ===== apps/shop second batch: catalog admin CRUD + content outlets/webhooks =====
# Insert this block right BEFORE the shutdown leak gate in scripts/check_app_platform.sh.
# Depends on: $BASE $AUTH $TMP, code()/ok()/bad(), shop app installed + legacy_prefix active.
echo "== apps/shop 第二批：catalog 管理端 CRUD + content outlets/webhooks =="

c=$(code -X POST "$BASE/api/v1/shop/categories" -H 'Content-Type: application/json' -d '{"account_id":1,"name":"CRUD 分类"}')
SHOPCRUD_CAT=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["data"]["id"])' "$TMP/out.json" 2>/dev/null)
if [ "$c" = "200" ] && [ -n "$SHOPCRUD_CAT" ]; then ok "shop CRUD: POST /shop/categories → 200 (id=$SHOPCRUD_CAT)"; else bad "shop CRUD: create category → $c ($(cat "$TMP/out.json"))"; fi

c=$(code -X POST "$BASE/api/v1/shop/products" -H 'Content-Type: application/json' -d "{\"account_id\":1,\"category_id\":$SHOPCRUD_CAT,\"name\":\"CRUD 商品\",\"price\":123,\"stock\":5,\"skus\":[{\"spec_json\":\"[]\",\"image\":\"s.png\",\"price\":100,\"stock\":2}]}")
SHOPCRUD_PID=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["data"]["id"])' "$TMP/out.json" 2>/dev/null)
if [ "$c" = "200" ] && [ -n "$SHOPCRUD_PID" ]; then ok "shop CRUD: POST /shop/products (with sku) → 200 (id=$SHOPCRUD_PID)"; else bad "shop CRUD: create product → $c ($(cat "$TMP/out.json"))"; fi

c=$(code "$BASE/api/v1/shop/products/$SHOPCRUD_PID")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["product"]["name"] == "CRUD 商品" and d["product"]["price"] == 123, d
assert len(d["skus"]) == 1 and d["skus"][0]["price"] == 100 and d["skus"][0]["stock"] == 2, d
PY2
then ok "shop CRUD: GET /shop/products/{id} → product + skus"; else bad "shop CRUD: product detail → $c ($(cat "$TMP/out.json"))"; fi

c=$(code -X PUT "$BASE/api/v1/shop/products/$SHOPCRUD_PID" -H 'Content-Type: application/json' -d '{"account_id":1,"name":"CRUD 商品改名","price":123,"stock":5}')
if [ "$c" = "200" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))
assert d.get("code") == 0 and d.get("data") is None, d
PY2
then ok "shop CRUD: PUT /shop/products/{id} 改名 → 200 data:null"; else bad "shop CRUD: update product → $c ($(cat "$TMP/out.json"))"; fi
c=$(code "$BASE/api/v1/shop/products/$SHOPCRUD_PID")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["product"]["name"] == "CRUD 商品改名", d
assert len(d["skus"]) == 1 and d["skus"][0]["spec_json"] == "[]" and d["skus"][0]["price"] == 123, d
PY2
then ok "shop CRUD: detail name changed + default SKU rebuilt"; else bad "shop CRUD: detail after PUT → $c ($(cat "$TMP/out.json"))"; fi

c=$(code -X DELETE "$BASE/api/v1/shop/products/$SHOPCRUD_PID")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))
assert d.get("code") == 0 and d.get("data") is None, d
PY2
then ok "shop CRUD: DELETE /shop/products/{id} → 200 data:null"; else bad "shop CRUD: delete product → $c ($(cat "$TMP/out.json"))"; fi
c=$(code "$BASE/api/v1/shop/products/$SHOPCRUD_PID")
[ "$c" = "404" ] && ok "shop CRUD: deleted product detail → 404" || bad "shop CRUD: deleted product detail → $c"

c=$(code -X DELETE "$BASE/api/v1/shop/categories/abc")
if [ "$c" = "400" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))
assert d.get("code") == 400 and d.get("msg") == "无效的分类 ID", d
PY2
then ok "shop CRUD: 非法分类 id → 400 无效的分类 ID"; else bad "shop CRUD: bad category id → $c ($(cat "$TMP/out.json"))"; fi
c=$(code -X DELETE "$BASE/api/v1/shop/categories/$SHOPCRUD_CAT")
[ "$c" = "200" ] && ok "shop CRUD: DELETE /shop/categories/{id} → 200" || bad "shop CRUD: delete category → $c ($(cat "$TMP/out.json"))"

c=$(code -X POST "$BASE/api/v1/shop/admin/outlets" -H 'Content-Type: application/json' -d '{"account_id":1,"name":"CRUD 门店","address":"某路 1 号","mobile":"13800000000"}')
SHOPCRUD_OID=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["data"]["id"])' "$TMP/out.json" 2>/dev/null)
if [ "$c" = "200" ] && [ -n "$SHOPCRUD_OID" ]; then ok "shop CRUD: POST /shop/admin/outlets → 200 (id=$SHOPCRUD_OID)"; else bad "shop CRUD: create outlet → $c ($(cat "$TMP/out.json"))"; fi
c=$(code "$BASE/api/v1/shop/outlets?account_id=1")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" "$SHOPCRUD_OID" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
hit = [o for o in d if o["id"] == int(sys.argv[2])]
assert len(hit) == 1 and hit[0]["name"] == "CRUD 门店" and hit[0]["mobile"] == "13800000000" and hit[0]["status"] == 1, d
PY2
then ok "shop CRUD: GET /shop/outlets contains new outlet"; else bad "shop CRUD: outlets list → $c ($(cat "$TMP/out.json"))"; fi
c=$(code -X DELETE "$BASE/api/v1/shop/admin/outlets/$SHOPCRUD_OID")
[ "$c" = "200" ] && ok "shop CRUD: DELETE /shop/admin/outlets/{id} → 200" || bad "shop CRUD: delete outlet → $c ($(cat "$TMP/out.json"))"

c=$(code -X POST "$BASE/api/v1/shop/admin/webhooks" -H 'Content-Type: application/json' -d '{"account_id":1,"url":"https://example.com/shopcrud-hook","events":"order.paid"}')
SHOPCRUD_WID=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["data"]["id"])' "$TMP/out.json" 2>/dev/null)
if [ "$c" = "200" ] && [ -n "$SHOPCRUD_WID" ]; then ok "shop CRUD: POST /shop/admin/webhooks → 200 (id=$SHOPCRUD_WID)"; else bad "shop CRUD: create webhook → $c ($(cat "$TMP/out.json"))"; fi
c=$(code "$BASE/api/v1/shop/admin/webhooks?account_id=1")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" "$SHOPCRUD_WID" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
hit = [w for w in d if w["id"] == int(sys.argv[2])]
assert len(hit) == 1 and hit[0]["url"] == "https://example.com/shopcrud-hook" and hit[0]["events"] == "order.paid" and hit[0]["status"] == 1, d
PY2
then ok "shop CRUD: GET /shop/admin/webhooks contains new webhook"; else bad "shop CRUD: webhooks list → $c ($(cat "$TMP/out.json"))"; fi
c=$(code -X DELETE "$BASE/api/v1/shop/admin/webhooks/$SHOPCRUD_WID")
[ "$c" = "200" ] && ok "shop CRUD: DELETE /shop/admin/webhooks/{id} → 200" || bad "shop CRUD: delete webhook → $c ($(cat "$TMP/out.json"))"

c=$(code -X POST "$BASE/api/v1/shop/admin/webhooks" -H 'Content-Type: application/json' -d '{"account_id":1,"url":"http://127.0.0.1/x"}')
if [ "$c" = "400" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))
assert d.get("code") == 400 and "Webhook 地址不允许" in (d.get("msg") or ""), d
PY2
then ok "shop CRUD: bad webhook url (http://127.0.0.1/x) → 400"; else bad "shop CRUD: bad webhook url → $c ($(cat "$TMP/out.json"))"; fi


# ===== apps/shop content 收尾：ai/assistant + auth/login（swarm/shopc2） =====
# Insert this block right BEFORE the shutdown leak gate in scripts/check_app_platform.sh.
# Depends on: $BASE $AUTH $TMP, code()/ok()/bad(), shop app installed + legacy_prefix active.
# NOTE: bridge discovery is now 11 capabilities → change the earlier `assert len(caps) == 10`
# (scripts/check_app_platform.sh:1505 and :1813) to 11, AND the :1814 `assert names[-1] == "bridge.batch"`
# no longer holds (last is member.fan.login; bridge.batch is index 9) — lead must fix.
echo "== apps/shop content 收尾：ai/assistant + auth/login =="

c=$(code -X POST "$BASE/api/v1/shop/ai/assistant" -H 'Content-Type: application/json' -d '{"account_id":1,"openid":"o_ai","question":"我的订单"}')
if [ "$c" = "200" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))
assert d.get("code") == 0, d
reply = d["data"]["reply"]
assert isinstance(reply, str) and reply, d
# fresh app db → 无订单的固定文案（旧 ShopService.assistant 逐字）
assert reply == "您还没有订单，快去商城逛逛吧～", reply
PY2
then ok "shop ai/assistant: 我的订单 → 200 data.reply（无订单文案）"; else bad "shop ai/assistant → $c ($(cat "$TMP/out.json"))"; fi

c=$(code -X POST "$BASE/api/v1/shop/ai/assistant" -H 'Content-Type: application/json' -d '{"account_id":1,"openid":"o_ai","question":"收藏"}')
if [ "$c" = "200" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))
assert d.get("code") == 0 and d["data"]["reply"] == "您收藏了 0 件商品", d
PY2
then ok "shop ai/assistant: 收藏 → 200 您收藏了 0 件商品"; else bad "shop ai/assistant 收藏 → $c ($(cat "$TMP/out.json"))"; fi

c=$(code -X POST "$BASE/api/v1/shop/ai/assistant" -H 'Content-Type: application/json' -d '{"account_id":1,"openid":"o_ai","question":"物流"}')
if [ "$c" = "200" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))
assert d.get("code") == 0 and d["data"]["reply"] == "您没有已发货的订单", d
PY2
then ok "shop ai/assistant: 物流 → 200 您没有已发货的订单"; else bad "shop ai/assistant 物流 → $c ($(cat "$TMP/out.json"))"; fi

c=$(code -X POST "$BASE/api/v1/shop/ai/assistant" -H 'Content-Type: application/json' -d 'not-json')
if [ "$c" = "400" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))
assert d.get("code") == 400 and d.get("msg") == "请求体格式错误", d
PY2
then ok "shop ai/assistant: bad body → 400 请求体格式错误"; else bad "shop ai/assistant bad body → $c ($(cat "$TMP/out.json"))"; fi

c=$(code -X POST "$BASE/api/v1/shop/auth/login" -H 'Content-Type: application/json' -d '{"account_id":1,"openid":"o_login_1"}')
if [ "$c" = "200" ] && python3 - "$TMP/out.json" <<'PY2'
import base64, json, sys
d = json.load(open(sys.argv[1]))
assert d.get("code") == 0, d
t = d["data"]["token"]
assert isinstance(t, str) and t.count(".") == 2 and all(t.split(".")), t
part = t.split(".")[1]
p = json.loads(base64.urlsafe_b64decode(part + "=" * (-len(part) % 4)))
assert "fan" in p.get("roles", []) and p.get("sub") == "o_login_1" and p.get("aud") == "0", p
PY2
then ok "shop auth/login → 200 data.token（3 段 JWT：fan / sub=openid / aud=0）"; else bad "shop auth/login → $c ($(cat "$TMP/out.json"))"; fi

c=$(code -X POST "$BASE/api/v1/shop/auth/login" -H 'Content-Type: application/json' -d '{"account_id":1,"openid":"o_login_1"}')
if [ "$c" = "200" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))
assert d.get("code") == 0 and isinstance(d["data"]["token"], str) and d["data"]["token"], d
PY2
then ok "shop auth/login: 第二次调用仍 → 200 + 非空 token"; else bad "shop auth/login 第二次 → $c ($(cat "$TMP/out.json"))"; fi

python3 - "$DB" <<'PY2'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1], timeout=10)
row = con.execute("select nickname, subscribed from fan where tenant_id=1 and account_id=1 and openid=?", ("o_login_1",)).fetchone()
assert row is not None and row[0] == "小程序用户" and int(row[1]) == 1, row
PY2
[ $? = 0 ] && ok "shop auth/login: 宿主 fan get-or-create（nickname=小程序用户 / subscribed=1）" || bad "shop auth/login 未建 fan"

c=$(code -X POST "$BASE/api/v1/shop/auth/login" -H 'Content-Type: application/json' -d '{"account_id":1}')
if [ "$c" = "400" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))
assert d.get("code") == 400 and d.get("msg") == "请求体格式错误", d
PY2
then ok "shop auth/login: 缺 openid → 400 请求体格式错误"; else bad "shop auth/login bad body → $c ($(cat "$TMP/out.json"))"; fi

echo "== shutdown leak gate =="
kill -TERM "$SRV_PID" 2>/dev/null
for _ in $(seq 1 20); do kill -0 "$SRV_PID" 2>/dev/null || break; sleep 1; done
wait "$SRV_PID" 2>/dev/null; SRV_PID=""
cp "$SRV_LOG" /tmp/zweq_app_gate_srv.log 2>/dev/null || true
if grep -qi "leaked\|panic" "$SRV_LOG" 2>/dev/null; then
  bad "停机日志有 leaked/panic"; grep -ni "leaked\|panic" "$SRV_LOG" | head -5
else
  ok "停机无泄漏 / panic"
fi

if [ "$fail" -eq 0 ]; then echo "APP PLATFORM OK"; else echo "APP PLATFORM FAILED"; fi
exit "$fail"
