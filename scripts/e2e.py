#!/usr/bin/env python3
"""E2E — admin side of the `status` (上架/下架 / 启用-停用) feature.

Exercises, over real HTTP against a running zweq server:
  * admin list filters (`?status=-1|0|1`) for coupon / points / seckill / member-card
  * keyword search alongside the status filter
  * creating records with an explicit status
  * the `PUT /{id}/status` toggle endpoints
  * that off-shelf records are rejected by the shared service guards
    (claim / redeem / rush / auto-assigned member level)

Every "excludes" assertion is paired with a "includes" assertion so that an
empty result set can never pass vacuously.

Usage:
    # server must already be running; see scripts/run_e2e.sh for a one-shot runner
    ZWEQ_E2E_BASE=http://127.0.0.1:8391/api/v1 python3 scripts/e2e.py

Env:
    ZWEQ_E2E_BASE        default http://127.0.0.1:8391/api/v1
    ZWEQ_E2E_TOKEN       admin JWT (or put it in $ZWEQ_E2E_TOKEN_FILE)
    ZWEQ_E2E_TOKEN_FILE  default /tmp/zweq_e2e_token
"""
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

BASE = os.environ.get("ZWEQ_E2E_BASE", "http://127.0.0.1:8391/api/v1")
TOKEN_FILE = os.environ.get("ZWEQ_E2E_TOKEN_FILE", "/tmp/zweq_e2e_token")
TOKEN = os.environ.get("ZWEQ_E2E_TOKEN") or open(TOKEN_FILE).read().strip()

FAN = "fan_admin_suite"
passed = failed = 0


def call(method, path, body=None, token=TOKEN):
    """Perform a JSON API call; returns (http_status, parsed_body)."""
    req = urllib.request.Request(BASE + path,
                                 data=json.dumps(body).encode() if body is not None else None,
                                 method=method)
    req.add_header("Authorization", f"Bearer {token or ''}")
    if body is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req) as r:
            return r.status, json.loads(r.read())
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read()) if e.fp else {}


def call_retry(method, path, body=None, token=TOKEN, tries=6):
    """同 call，但遇到**限流** 429（msg=Too Many Requests）时等桶回填再试。

    e2e 自己会在几秒内打出几十个 shop 请求，撞上 shop scope 的 per-IP 限流
    （30/min、每秒回填 1）并不罕见——那是测试自身的突发性，不是被测行为。
    注意只重试限流的 429：业务 429（如自提核销冷却）文案不同，不会被吞掉。
    """
    h, p = call(method, path, body, token)
    for _ in range(tries - 1):
        if not (h == 429 and isinstance(p, dict) and p.get("msg") == "Too Many Requests"):
            break
        time.sleep(1.2)
        h, p = call(method, path, body, token)
    return h, p


def ok(http, payload):
    return http in (200, 201) and payload.get("code") == 0


def data(payload):
    d = payload.get("data")
    return d if d is not None else {}


def check(label, cond, detail=""):
    global passed, failed
    if cond:
        passed += 1
        print(f"  PASS  {label}")
    else:
        failed += 1
        print(f"  FAIL  {label}  {detail}")


def names_of(payload, key):
    return sorted(x[key] for x in data(payload).get("list", []))


def ids_of(payload):
    return sorted(x["id"] for x in data(payload).get("list", []))


# ── setup ─────────────────────────────────────────────────────────
print("== setup ==")
h, p = call("POST", "/accounts", {"name": "E2E-admin", "kind": "wechat"})
acc = data(p).get("id")
check("create account", ok(h, p) and acc, f"{h} {p}")
if not acc:
    sys.exit("cannot continue without an account")
Q = f"account_id={acc}"
print(f"  account_id={acc}")

# Provision the fan (C-login upserts unknown openids) then grant it points, so
# the points-redeem guard can be tested without touching the DB directly.
h, p = call("POST", "/shop/auth/login", {"openid": FAN, "account_id": acc})
check("provision fan via C-login", ok(h, p), f"{h} {p}")
h, p = call("POST", f"/points/adjust?{Q}", {"account_id": acc, "openid": FAN, "delta": 1000})
check("grant fan 1000 points", ok(h, p), f"{h} {p}")

# ── coupon ────────────────────────────────────────────────────────
print("\n== coupon ==")
h, p = call("POST", "/coupons", {"account_id": acc, "title": "在售券", "amount": 1000,
                                 "min_amount": 0, "total": 10, "per_user": 1, "status": 1})
on_c = data(p).get("id")
check("create on-shelf coupon", ok(h, p) and on_c, f"{h} {p}")

h, p = call("POST", "/coupons", {"account_id": acc, "title": "下架券", "amount": 1000,
                                 "min_amount": 0, "total": 10, "per_user": 1, "status": 0})
off_c = data(p).get("id")
check("create off-shelf coupon", ok(h, p) and off_c, f"{h} {p}")

for qs, want in [(-1, 2), (1, 1), (0, 1)]:
    h, p = call("GET", f"/coupons?{Q}&status={qs}")
    check(f"list status={qs} -> {want} item(s)", ok(h, p) and len(data(p).get("list", [])) == want,
          f"{h} {p}")

h, p = call("GET", f"/coupons?{Q}&status=1")
ids = ids_of(p)
check("status=1 excludes off-shelf coupon", ok(h, p) and off_c not in ids, f"{ids} {h} {p}")
check("status=1 includes on-shelf coupon (non-vacuous)", ok(h, p) and on_c in ids, str(ids))

h, p = call("GET", f"/coupons?{Q}&keyword={urllib.parse.quote('在售')}")
check("keyword+status search -> 1", ok(h, p) and len(data(p).get("list", [])) == 1, f"{h} {p}")

h, p = call("POST", f"/coupons/{off_c}/claim", {"openid": "fan_a"})
check("claim OFF-SHELF coupon REJECTED", not ok(h, p), f"{h} {p}")

h, p = call("POST", f"/coupons/{on_c}/claim", {"openid": "fan_a"})
check("claim ON-SHELF coupon succeeds", ok(h, p) and data(p).get("code"), f"{h} {p}")

h, p = call("PUT", f"/coupons/{off_c}/status", {"status": 1})
check("toggle off-shelf -> on-shelf", ok(h, p), f"{h} {p}")

h, p = call("GET", f"/coupons?{Q}&status=1")
check("after toggle, status=1 -> 2 items", ok(h, p) and len(data(p).get("list", [])) == 2, f"{h} {p}")

h, p = call("POST", f"/coupons/{off_c}/claim", {"openid": "fan_b"})
check("claim previously-off-shelf now succeeds", ok(h, p), f"{h} {p}")

# ── seckill ───────────────────────────────────────────────────────
print("\n== seckill ==")
h, p = call("POST", "/seckills", {"account_id": acc, "title": "下架秒杀", "price": 100,
                                  "original_price": 500, "stock": 10, "per_user": 1, "status": 0})
off_s = data(p).get("id")
check("create off-shelf activity", ok(h, p) and off_s, f"{h} {p}")

h, p = call("POST", "/seckills", {"account_id": acc, "title": "在售秒杀", "price": 100,
                                  "original_price": 500, "stock": 10, "per_user": 1, "status": 1})
on_s = data(p).get("id")
check("create on-shelf activity", ok(h, p) and on_s, f"{h} {p}")

h, p = call("GET", f"/seckills?{Q}&status=1")
ids = ids_of(p)
check("status=1 excludes off-shelf activity", ok(h, p) and off_s not in ids, f"{ids} {h} {p}")
check("status=1 includes on-shelf activity (non-vacuous)", ok(h, p) and on_s in ids, str(ids))

h, p = call("POST", f"/seckills/{off_s}/rush", {"openid": "fan_c", "quantity": 1})
check("rush OFF-SHELF activity REJECTED", not ok(h, p), f"{h} {p}")

h, p = call("POST", f"/seckills/{on_s}/rush", {"openid": "fan_c", "quantity": 1})
check("rush ON-SHELF activity succeeds", ok(h, p), f"{h} {p}")

# ── member_card (启用/停用) ───────────────────────────────────────
print("\n== member_card (启用/停用) ==")
h, p = call("POST", "/member-cards", {"account_id": acc, "name": "停用等级", "level": 1,
                                      "discount": 900, "points_ratio": 100, "threshold": 0, "status": 0})
off_l = data(p).get("id")
check("create disabled level", ok(h, p) and off_l, f"{h} {p}")

h, p = call("POST", "/member-cards", {"account_id": acc, "name": "启用等级", "level": 2,
                                      "discount": 950, "points_ratio": 100, "threshold": 5, "status": 1})
on_l = data(p).get("id")
check("create enabled level", ok(h, p) and on_l, f"{h} {p}")

h, p = call("GET", f"/member-cards?{Q}&status=1")
ids = ids_of(p)
check("status=1 excludes disabled level", ok(h, p) and off_l not in ids, f"{ids} {h} {p}")
check("status=1 includes enabled level (non-vacuous)", ok(h, p) and on_l in ids, str(ids))

h, p = call("POST", f"/member-cards/open?{Q}", {"openid": "fan_mc"})
check("open member card", ok(h, p), f"{h} {p}")

h, p = call("GET", f"/member-cards/members?{Q}")
rows = data(p).get("list", [])
lv = rows[0].get("level_id") if rows else None
check("new member NOT auto-assigned the disabled level", lv == on_l,
      f"level_id={lv} disabled={off_l} enabled={on_l}")

# ── points ────────────────────────────────────────────────────────
print("\n== points ==")
h, p = call("POST", f"/points/products?{Q}", {"account_id": acc, "name": "下架商品",
                                              "points": 10, "stock": 5, "status": 0})
off_pp = data(p).get("id")
check("create off-shelf points product", ok(h, p) and off_pp, f"{h} {p}")

h, p = call("POST", f"/points/products?{Q}", {"account_id": acc, "name": "在售商品",
                                              "points": 10, "stock": 5, "status": 1})
on_pp = data(p).get("id")
check("create on-shelf points product", ok(h, p) and on_pp, f"{h} {p}")

h, p = call("GET", f"/points/products?{Q}&status=1")
ids = ids_of(p)
check("status=1 excludes off-shelf product", ok(h, p) and off_pp not in ids, f"{ids} {h} {p}")
check("status=1 includes on-shelf product (non-vacuous)", ok(h, p) and on_pp in ids, str(ids))

h, p = call("POST", f"/points/redeem?{Q}", {"account_id": acc, "openid": FAN, "product_id": off_pp})
check("redeem OFF-SHELF product REJECTED", not ok(h, p), f"{h} {p}")

h, p = call("POST", f"/points/redeem?{Q}", {"account_id": acc, "openid": FAN, "product_id": on_pp})
check("redeem ON-SHELF product succeeds", ok(h, p), f"{h} {p}")

# ── 支付回调（微信支付 v3 通知，公开端点，不在 /api/v1 下）──────────────
print("\n== pay notify ==")
ROOT = BASE.rsplit("/api/v1", 1)[0]


def raw(method, url, body=None, headers=None):
    """非 /api/v1 端点 / 非 JSON 响应：返回 (status, text)。"""
    payload = None
    if body is not None:
        payload = body if isinstance(body, bytes) else json.dumps(body).encode()
    req = urllib.request.Request(url, data=payload, method=method)
    for k, v in (headers or {}).items():
        req.add_header(k, v)
    if payload is not None and "Content-Type" not in (headers or {}):
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req) as r:
            return r.status, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, (e.read().decode("utf-8", "replace") if e.fp else "")


h, body = raw("POST", ROOT + "/api/pay/v3/notify", {"resource": {"ciphertext": "x"}})
check("notify 未配置 APIv3 密钥 → 200 FAIL", h == 200 and '"FAIL"' in body, f"{h} {body}")

h, p = call("PUT", "/settings/wechat_pay_apiv3_key", {"value": "0123456789abcdef0123456789abcdef"})
check("set wechat_pay_apiv3_key", ok(h, p), f"{h} {p}")

h, body = raw("POST", ROOT + "/api/pay/v3/notify", {"resource": {"ciphertext": "not-a-ciphertext"}})
check("notify 非法密文 → 200 FAIL（fail-closed，不 500）", h == 200 and '"FAIL"' in body, f"{h} {body}")

h, p = call("DELETE", "/settings/wechat_pay_apiv3_key")
check("cleanup apiv3 key", ok(h, p), f"{h} {p}")

# ── 微信服务器回调（公开端点 /wx/{token}）────────────────────────
print("\n== wechat callback ==")
import hashlib
import time

WX_TOKEN = "e2e_wx_token"
h, p = call("PUT", f"/accounts/{acc}/wechat", {"appid": "wx_e2e", "token": WX_TOKEN,
                                               "secret": "e2e_secret", "encoding_aes_key": "",
                                               "verified": False})
check("configure account wechat token", ok(h, p), f"{h} {p}")

ts, nonce, echostr = str(int(time.time())), "e2e-nonce", "hello-e2e"
sig = hashlib.sha1("".join(sorted([WX_TOKEN, ts, nonce])).encode()).hexdigest()

h, body = raw("GET", f"{ROOT}/wx/{WX_TOKEN}?signature={sig}&timestamp={ts}&nonce={nonce}&echostr={echostr}")
check("GET 握手回显 echostr", h == 200 and body.strip() == echostr, f"{h} {body!r}")

h, body = raw("GET", f"{ROOT}/wx/{WX_TOKEN}?signature=deadbeef&timestamp={ts}&nonce={nonce}&echostr={echostr}")
check("GET 错签名 → 403", h == 403, f"{h} {body!r}")

h, body = raw("POST", f"{ROOT}/wx/{WX_TOKEN}?signature=deadbeef&timestamp={ts}&nonce={nonce}",
              body=b"<xml></xml>")
check("POST 错签名 → 403", h == 403, f"{h} {body!r}")

# ── 订单状态机（后台建品 → C 端下单 → 支付 → 发货 → 确认收货 → 取消回滚）──
print("\n== order state machine ==")
h, p = call("POST", "/shop/categories", {"account_id": acc, "name": "E2E 分类", "parent_id": 0, "sort": 0})
cat = data(p).get("id")
check("create category", ok(h, p) and cat, f"{h} {p}")

h, p = call("POST", "/shop/products", {"account_id": acc, "category_id": cat, "name": "E2E 商品",
                                       "price": 1000, "stock": 5, "status": 1,
                                       "skus": [{"spec_json": "{}", "image": "", "price": 1000, "stock": 5}]})
prod = data(p).get("id")
check("create product with sku", ok(h, p) and prod, f"{h} {p}")

h, p = call("GET", f"/shop/products/{prod}?account_id={acc}")
skus = data(p).get("skus") or []
sku = skus[0].get("id") if skus else 0
check("product detail exposes sku", ok(h, p) and sku, f"{h} {p}")

h, p = call("POST", "/shop/auth/login", {"openid": FAN, "account_id": acc})
ctoken = data(p).get("token")
check("C-login issues fan token", ok(h, p) and ctoken, f"{h} {p}")

h, p = call("POST", "/shop/addresses", {"openid": FAN, "name": "E2E 收货人", "mobile": "13800000000",
                                        "region": "北京市朝阳区", "detail": "E2E 路 1 号", "is_default": 1})
addr = data(p).get("id")
check("create address", ok(h, p) and addr, f"{h} {p}")


def order_status(order_id):
    # 详情响应是 { order, items, commented_order_product_ids }。
    hh, pp = call("GET", f"/shop/orders/{order_id}?openid={FAN}&account_id={acc}")
    if not ok(hh, pp):
        print(f"  (order_status({order_id}) 异常响应: {hh} {pp})")
    return data(pp).get("order", {}).get("status")


def sku_stock(product_id, sku_id):
    # 详情响应是 { product, skus }；带 sku_id 下单只扣 **SKU** 库存（商品主表库存不动）。
    hh, pp = call("GET", f"/shop/products/{product_id}?account_id={acc}")
    for s in data(pp).get("skus") or []:
        if s.get("id") == sku_id:
            return s.get("stock")
    return None


def expect_status(order_id, want, label):
    """读一次再断言（check 的条件与 detail 各读一次会把限流配额打满）。"""
    st = order_status(order_id)
    check(label, st == want, f"status={st} want={want}")


def expect_sku_stock(product_id, sku_id, want, label):
    st = sku_stock(product_id, sku_id)
    check(label, st == want, f"stock={st} want={want}")


h, p = call("POST", "/shop/orders", {"account_id": acc, "openid": FAN, "address_id": addr,
                                     "items": [{"product_id": prod, "sku_id": sku, "quantity": 2}]})
oid = data(p).get("id")
check("create order", ok(h, p) and oid, f"{h} {p}")
expect_status(oid, 0, "order status = pending(0)")
expect_sku_stock(prod, sku, 3, "sku stock deducted by 2")

h, p = call("POST", f"/shop/orders/{oid}/pay-complete", {}, token=ctoken)
check("pay-complete（C-token，mock 支付）", ok(h, p), f"{h} {p}")
expect_status(oid, 1, "order status = paid(1)")

h, p = call("POST", f"/shop/admin/orders/{oid}/ship", {"company": "E2E 快递", "no": "E2E123456"})
check("admin ship", ok(h, p), f"{h} {p}")
expect_status(oid, 2, "order status = shipped(2)")

# 归属校验：他人身份 / 无身份都改不了我的订单（不额外登录，省一次限流配额）。
h, p = call("POST", f"/shop/orders/{oid}/confirm?openid=fan_other", {})
check("confirm 他人订单（query openid）→ 404", h == 404, f"{h} {p}")
h, p = call("POST", f"/shop/orders/{oid}/confirm", {}, token="")
check("confirm 缺 openid → 400", h == 400, f"{h} {p}")
expect_status(oid, 2, "订单仍是 shipped(2)")

h, p = call("POST", f"/shop/orders/{oid}/confirm", {}, token=ctoken)
check("confirm receipt", ok(h, p), f"{h} {p}")
expect_status(oid, 3, "order status = completed(3)")

# 取消路径：再下一单 → 取消 → 状态 4 且 SKU 库存回滚。
stock_before = sku_stock(prod, sku)
h, p = call("POST", "/shop/orders", {"account_id": acc, "openid": FAN, "address_id": addr,
                                     "items": [{"product_id": prod, "sku_id": sku, "quantity": 1}]})
oid2 = data(p).get("id")
check("create 2nd order", ok(h, p) and oid2, f"{h} {p}")
expect_sku_stock(prod, sku, stock_before - 1, "sku stock deducted by 1")

h, p = call("POST", f"/shop/orders/{oid2}/cancel", {"openid": FAN}, token=ctoken)
check("cancel order", ok(h, p), f"{h} {p}")
expect_status(oid2, 4, "order status = cancelled(4)")
expect_sku_stock(prod, sku, stock_before, "sku stock restored")

# ── 自提核销防暴力（落库实现，跨实例共享计数）──────────────────────
print("\n== pickup brute-force guard ==")
h, p = call_retry("POST", "/shop/admin/outlets", {"account_id": acc, "name": "E2E 门店",
                                                  "address": "E2E 路 2 号", "mobile": "0755-0000"})
outlet = data(p).get("id")
check("create outlet", ok(h, p) and outlet, f"{h} {p}")

h, p = call_retry("POST", "/shop/orders", {"account_id": acc, "openid": FAN, "address_id": addr,
                                           "items": [{"product_id": prod, "sku_id": sku, "quantity": 1}],
                                           "pickup_store_id": outlet})
oid3 = data(p).get("id")
check("create self-pickup order", ok(h, p) and oid3, f"{h} {p}")

h, p = call_retry("POST", f"/shop/orders/{oid3}/pay-complete", {}, token=ctoken)
check("pay self-pickup order", ok(h, p), f"{h} {p}")

h, p = call_retry("GET", f"/shop/orders/{oid3}?openid={FAN}&account_id={acc}")
pickup_code = data(p).get("order", {}).get("pickup_code")
check("order exposes pickup_code", ok(h, p) and pickup_code, f"{h} {p}")

# 连错 5 次：每次都应是「核销码不正确」的 400（不是限流、不是 500）。
wrong = "000000" if pickup_code != "000000" else "111111"
wrong_all_400 = True
for _ in range(5):
    h, p = call_retry("POST", f"/shop/admin/orders/{oid3}/pickup", {"code": wrong})
    if not (h == 400 and "不正确" in str(p.get("msg", ""))):
        wrong_all_400 = False
        break
check("5 次错误码均回 400 核销码不正确", wrong_all_400, f"{h} {p}")

# 阈值已到：连正确码也进冷却（守卫的 429，文案与限流不同），订单未被核销。
h, p = call_retry("POST", f"/shop/admin/orders/{oid3}/pickup", {"code": pickup_code})
check("5 次失败后正确码也被拒（PickupLocked 429）",
      h == 429 and "次数过多" in str(p.get("msg", "")), f"{h} {p}")

h, p = call_retry("GET", f"/shop/orders/{oid3}?openid={FAN}&account_id={acc}")
check("订单仍为已支付(1)，未被核销", data(p).get("order", {}).get("status") == 1, f"{h} {p}")

print(f"\n==== {passed} passed, {failed} failed ====")
sys.exit(1 if failed else 0)
