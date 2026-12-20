# gate fragment 05 - manifest.events / online subscription v3 / order cancel
# Sourced by scripts/check_app_platform.sh; shares its shell, globals and helpers.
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

