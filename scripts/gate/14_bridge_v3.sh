# gate fragment 14 - G2 App Bridge v3 read-only capabilities + cursor paging
# Sourced by scripts/check_app_platform.sh; shares its shell, globals and helpers.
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

