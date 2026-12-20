# gate fragment 18 - builtin shop cancel/resubscribe / plan.modules / unified app-module toggle
# Sourced by scripts/check_app_platform.sh; shares its shell, globals and helpers.
echo "== Caddy 式 builtin App（shop）：cancel → 402 → 重新订阅 → 200 =="
c=$(code -X POST "$BASE/api/v1/apps/shop/cancel")
[ "$c" = "200" ] && ok "取消 builtin shop 订阅 → 200" || bad "取消 builtin shop 订阅 → $c ($(cat "$TMP/out.json"))"
c=$(code "$BASE/api/v1/shop/products")
[ "$c" = "402" ] && ok "取消后 /shop/products → 402" || bad "取消后 /shop/products → $c ($(cat "$TMP/out.json"))"
c=$(code "$BASE/api/v1/shop/articles")
[ "$c" = "402" ] && ok "取消后 /shop/articles → 402" || bad "取消后 /shop/articles → $c"
c=$(code "$BASE/api/v1/admin/nav")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
labels = [i["label"] for i in json.load(open(sys.argv[1]))["data"]["items"]]
assert "商品管理" not in labels and "优惠券" in labels, labels
PY2
[ $? = 0 ] && ok "取消 shop 订阅后 admin/nav 不再含商城菜单（coupon 仍在）" || bad "取消后 nav 仍有商城菜单"
c=$(code -X POST "$BASE/api/v1/apps/shop/subscribe" -H 'Content-Type: application/json' -d '{"plan_code":"legacy"}')
[ "$c" = "200" ] && ok "重新订阅 builtin shop legacy → 200" || bad "重新订阅 builtin shop → $c ($(cat "$TMP/out.json"))"
c=$(code "$BASE/api/v1/shop/products")
[ "$c" = "200" ] && ok "重新订阅后 /shop/products → 200" || bad "重新订阅后 /shop/products → $c"
c=$(code "$BASE/api/v1/admin/nav")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
labels = [i["label"] for i in json.load(open(sys.argv[1]))["data"]["items"]]
assert "商品管理" in labels, labels
PY2
[ $? = 0 ] && ok "重新订阅后 admin/nav 商城菜单回来" || bad "重新订阅后 nav 无商城菜单"
c=$(code "$BASE/api/v1/apps/shop")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
sub = d.get("subscription") or {}
assert sub.get("active") is True and sub.get("plan_code") == "legacy" and sub.get("expires_at") == 0, sub
assert d["name"] == "商城", d
PY2
[ $? = 0 ] && ok "GET /apps/shop → 商城 + legacy 订阅 active（永久）" || bad "builtin shop detail 订阅不对"

echo "== builtin shop：套餐按 module 授权（plan.modules=content） =="
c=$(code -X POST "$BASE/api/v1/apps/shop/plans" -H 'Content-Type: application/json' -d '{"code":"content-only","title":"仅内容","price_cents":0,"days":30,"modules":"content"}')
[ "$c" = "200" ] && ok "建 shop plan content-only（modules=content）→ 200" || bad "建 content-only plan → $c ($(cat "$TMP/out.json"))"
c=$(code -X POST "$BASE/api/v1/apps/shop/subscribe" -H 'Content-Type: application/json' -d '{"plan_code":"content-only"}')
[ "$c" = "200" ] && ok "订阅 content-only → 200" || bad "订阅 content-only → $c ($(cat "$TMP/out.json"))"
c=$(code "$BASE/api/v1/shop/articles")
[ "$c" = "200" ] && ok "content 在套餐 → /shop/articles 200" || bad "content 套餐内 → $c ($(cat "$TMP/out.json"))"
c=$(code "$BASE/api/v1/shop/products")
[ "$c" = "403" ] && ok "catalog 不在套餐 → /shop/products 403（当前套餐未包含该模块）" || bad "catalog 不在套餐 → $c ($(cat "$TMP/out.json"))"
c=$(code -X POST "$BASE/api/v1/apps/shop/subscribe" -H 'Content-Type: application/json' -d '{"plan_code":"legacy"}')
[ "$c" = "200" ] && ok "换回 modules 空 legacy → 200" || bad "换回 legacy → $c"
c=$(code "$BASE/api/v1/shop/products")
[ "$c" = "200" ] && ok "legacy（modules 空=全部）→ /shop/products 200" || bad "legacy 恢复 → $c ($(cat "$TMP/out.json"))"

echo "== builtin app-module 启停统一（apps/modules API ↔ module gate 同一张表） =="
c=$(code -X POST "$BASE/api/v1/apps/shop/modules/catalog" -H 'Content-Type: application/json' -d '{"enabled":false}')
[ "$c" = "200" ] && ok "apps/shop/modules/catalog enabled=false → 200" || bad "停 app module → $c ($(cat "$TMP/out.json"))"
c=$(code "$BASE/api/v1/shop/products")
[ "$c" = "403" ] && ok "app module 停用后 /shop/products → 403（module gate 同一张表）" || bad "app module 停用 → $c"
c=$(code "$BASE/api/v1/shop/articles")
[ "$c" = "200" ] && ok "content 不受影响 → 200" || bad "content 受影响 → $c"
c=$(code "$BASE/api/v1/apps/shop/modules")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d.get("modular") is True, d
items = {x["name"]: x for x in d["items"]}
assert items["catalog"]["enabled"] is False and items["content"]["enabled"] is True, items
PY2
[ $? = 0 ] && ok "GET /apps/shop/modules 反映 catalog=false / content=true（list 也读 module 表）" || bad "app module list 状态不对"
c=$(code -X POST "$BASE/api/v1/apps/shop/modules/catalog" -H 'Content-Type: application/json' -d '{"enabled":true}')
[ "$c" = "200" ] && ok "重新启用 catalog → 200" || bad "启用 app module → $c"
c=$(code "$BASE/api/v1/shop/products")
[ "$c" = "200" ] && ok "重新启用后 /shop/products → 200" || bad "重新启用 → $c"

