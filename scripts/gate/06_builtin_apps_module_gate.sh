# gate fragment 06 - builtin App subscription gate / module gate / shop submodule gate
# Sourced by scripts/check_app_platform.sh; shares its shell, globals and helpers.
echo "== Caddy 式 builtin App（10 个）：未订阅 402 → 订阅 legacy → 200 =="
# 未订阅：module gate 之前的订阅闸门直接 402（不依赖 module gate）。
c=$(code "$BASE/api/v1/shop/products")
[ "$c" = "402" ] && ok "未订阅 → /shop/products 402（builtin 订阅 gate）" || bad "未订阅 /shop/products → $c ($(cat "$TMP/out.json"))"
c=$(code "$BASE/api/v1/coupons")
[ "$c" = "402" ] && ok "未订阅 → /coupons 402（coupon builtin 订阅 gate）" || bad "未订阅 /coupons → $c ($(cat "$TMP/out.json"))"
c=$(code "$BASE/api/v1/apps/shop")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["name"] == "商城" and d["status"] == "active" and d["install_state"] == "installed", d
assert d["base_url"] == "", d
assert any(p["code"] == "legacy" for p in d["plans"]), d["plans"]
assert d.get("subscription") is None, d.get("subscription")
PY2
[ $? = 0 ] && ok "402 请求懒建 App 行（商城/installed）+ legacy plan；未自动订阅" || bad "builtin shop ensure 行/plan 不对"
BUILTIN_SLUGS="shop coupon member_card seckill lucky_draw checkin vote points distribution material"
for bs in $BUILTIN_SLUGS; do
  c=$(code -X POST "$BASE/api/v1/apps/$bs/subscribe" -H 'Content-Type: application/json' -d '{"plan_code":"legacy"}')
  [ "$c" = "200" ] && ok "builtin subscribe $bs → 200" || bad "builtin subscribe $bs → $c ($(cat "$TMP/out.json"))"
done
c=$(code "$BASE/api/v1/shop/products")
[ "$c" = "200" ] && ok "订阅后 /shop/products → 200" || bad "订阅后 /shop/products → $c ($(cat "$TMP/out.json"))"
c=$(code "$BASE/api/v1/coupons")
[ "$c" = "200" ] && ok "订阅后 /coupons → 200" || bad "订阅后 /coupons → $c ($(cat "$TMP/out.json"))"

grep -q '"app":"shop"' "$SRV_LOG" && ok "request_log JSON 带 app=shop 字段（ctx attr → 访问日志）" || bad "request_log 缺 app=shop 字段"
grep -q '"app":"coupon"' "$SRV_LOG" && ok "request_log JSON 带 app=coupon 字段" || bad "request_log 缺 app=coupon 字段"

curl -s "$BASE/metrics" -o "$TMP/metrics.txt"
python3 - "$TMP/metrics.txt" <<'PY2'
import re, sys
text = open(sys.argv[1]).read()
for slug in ("shop", "coupon"):
    m = re.search(r'^zweq_builtin_app_requests_total\{app="%s"\} (\d+)$' % slug, text, re.M)
    assert m and int(m.group(1)) >= 1, slug
PY2
[ $? = 0 ] && ok "metrics: zweq_builtin_app_requests_total{app=shop/coupon} ≥ 1" || bad "builtin app metrics 缺失"

c=$(code "$BASE/api/v1/admin/nav")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
items = json.load(open(sys.argv[1]))["data"]["items"]
labels = [i["label"] for i in items]
assert "优惠券" in labels and "商品管理" in labels, labels
PY2
[ $? = 0 ] && ok "订阅后 admin/nav 含 builtin App 菜单（优惠券 / 商品管理）" || bad "admin/nav 缺 builtin App 菜单"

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



