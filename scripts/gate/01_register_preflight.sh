# gate fragment 01 - register app -> manifest.permissions -> preflight
# Sourced by scripts/check_app_platform.sh; shares its shell, globals and helpers.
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

