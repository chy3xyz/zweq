# gate fragment 04 - proxy 402 / nav / 401 / trial / cancel / subscribe
# Sourced by scripts/check_app_platform.sh; shares its shell, globals and helpers.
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

