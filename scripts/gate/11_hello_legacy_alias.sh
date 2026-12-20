# gate fragment 11 - apps/hello sample install -> greet module / G4 legacy_prefix alias
# Sourced by scripts/check_app_platform.sh; shares its shell, globals and helpers.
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

