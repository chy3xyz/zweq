# gate fragment 15 - G2 App Bridge installation token (ZWEQ_APP_TOKEN)
# Sourced by scripts/check_app_platform.sh; shares its shell, globals and helpers.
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
