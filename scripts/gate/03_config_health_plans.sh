# gate fragment 03 - config settings whitelist / health probe / initial plan
# Sourced by scripts/check_app_platform.sh; shares its shell, globals and helpers.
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

