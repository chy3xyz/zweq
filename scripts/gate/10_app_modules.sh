# gate fragment 10 - App modules list/toggle/proxy gate / webview_url / plan.modules / upgrade reconcile
# Sourced by scripts/check_app_platform.sh; shares its shell, globals and helpers.
echo "== App modules（manifest.modules[]）：列表 / 启停 / 代理 gate =="
python3 - "$TMP" <<'PY'
import json, zipfile, sys
tmp = sys.argv[1]
port = 38514
install_dir = f"{tmp}/apps-install"
manifest = {
    "slug": "modapp", "name": "模块化 App", "version": "1.0.0", "trial_days": 3,
    "base_url": f"http://127.0.0.1:{port}", "secret": "s6",
    "modules": [
        {"name": "alpha", "title": "Alpha", "menus": [{"label": "Alpha 菜单", "href": "/apps/modapp/alpha", "permission": "read"}],
         "permissions": ["read"], "events": ["alpha.created"], "webview_url": "https://h5.example/modapp/alpha"},
        {"name": "beta", "title": "Beta"},
        {"name": "gamma", "title": "Gamma", "depends_on": ["beta"], "access": "public"},
    ],
    "server": {"cmd": f"python3 {install_dir}/modapp/side.py {port}", "health": "/healthz"},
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
with zipfile.ZipFile(f"{tmp}/modapp.zip", "w") as z:
    z.writestr("manifest.json", json.dumps(manifest))
    z.writestr("side.py", side)
    z.writestr("migrations/alpha/001_alpha.sql", "CREATE TABLE IF NOT EXISTS modapp_alpha (id INTEGER PRIMARY KEY, name TEXT);\nINSERT INTO modapp_alpha (name) VALUES ('a');\n")
PY
c=$(code -X POST "$BASE/api/v1/apps/install" -H 'Content-Type: application/zip' --data-binary @"$TMP/modapp.zip")
[ "$c" = "200" ] && ok "安装模块化 App → 200" || bad "安装模块化 App → $c ($(cat "$TMP/out.json"))"
python3 - "$DB" "$TMP/apps-install/.data/modapp.db" <<'PY2'
import sqlite3, sys
host = sqlite3.connect(sys.argv[1])
app = sqlite3.connect(sys.argv[2])
rows = app.execute("select name from sqlite_master where type='table' and name='modapp_alpha'").fetchall()
assert rows, 'module migration table missing in app db'
mods = [r[0] for r in host.execute("select module from app_migration where slug='modapp'").fetchall()]
assert 'alpha' in mods, mods
PY2
[ $? = 0 ] && ok "模块迁移 migrations/alpha/*.sql 执行（app 私有库）+ AppMigration.module=alpha" || bad "模块迁移未执行/未记 module"
c=$(code "$BASE/api/v1/apps/modapp/modules")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["modular"] is True and len(d["items"]) == 3, d
assert [i["name"] for i in d["items"]] == ["alpha", "beta", "gamma"], d
assert all(i["enabled"] for i in d["items"]), d
PY2
[ $? = 0 ] && ok "GET modules → alpha/beta enabled，modular=true" || bad "modules 列表不对"

c=$(code -X POST "$BASE/api/v1/apps/modapp/trial")
wait_runtime_running modapp || true
c=$(code "$BASE/api/v1/apps/modapp/x/alpha/ping")
[ "$c" = "200" ] && ok "alpha 代理 → 200" || bad "alpha 代理 → $c"
c=$(code "$BASE/api/v1/apps/modapp/x/beta/ping")
[ "$c" = "200" ] && ok "beta 代理 → 200" || bad "beta 代理 → $c"
c=$(code "$BASE/api/v1/apps/modapp/x/nosuch/ping")
[ "$c" = "404" ] && ok "未声明的 module → 404 未知模块" || bad "未声明 module → $c"

c=$(code -X POST "$BASE/api/v1/apps/modapp/modules/alpha" -H 'Content-Type: application/json' -d '{"enabled":false}')
[ "$c" = "200" ] && ok "停用 module alpha → 200" || bad "停用 module alpha → $c ($(cat "$TMP/out.json"))"
c=$(code "$BASE/api/v1/apps/modapp/x/alpha/ping")
[ "$c" = "403" ] && ok "停用后 alpha 代理 → 403" || bad "停用后 alpha 代理 → $c"
c=$(code "$BASE/api/v1/apps/modapp/x/beta/ping")
[ "$c" = "200" ] && ok "beta 不受影响 → 200" || bad "beta 受影响 → $c"
c=$(code "$BASE/api/v1/apps/modapp/modules")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
st = {i["name"]: i["enabled"] for i in d["items"]}
assert st["alpha"] is False and st["beta"] is True, st
PY2
[ $? = 0 ] && ok "GET modules → alpha=false / beta=true" || bad "modules 状态不对"
c=$(code -X POST "$BASE/api/v1/apps/modapp/modules/alpha" -H 'Content-Type: application/json' -d '{"enabled":true}')
c=$(code "$BASE/api/v1/apps/modapp/x/alpha/ping")
[ "$c" = "200" ] && ok "重新启用 alpha → 代理 200" || bad "重新启用 alpha → $c"
c=$(code "$BASE/api/v1/apps/modapp/x/gamma/ping")
[ "$c" = "200" ] && ok "gamma（depends_on beta）→ 200" || bad "gamma → $c"
c=$(code -X POST "$BASE/api/v1/apps/modapp/modules/beta" -H 'Content-Type: application/json' -d '{"enabled":false}')
c=$(code "$BASE/api/v1/apps/modapp/x/gamma/ping")
[ "$c" = "403" ] && ok "beta 停用 → gamma（依赖）403" || bad "gamma 依赖检查 → $c"
c=$(code -X POST "$BASE/api/v1/apps/modapp/modules/beta" -H 'Content-Type: application/json' -d '{"enabled":true}')
c=$(code "$BASE/api/v1/apps/modapp/x/gamma/ping")
[ "$c" = "200" ] && ok "启用 beta → gamma 200" || bad "启用 beta 后 gamma → $c"
c=$(curl -s -o "$TMP/out.json" -w '%{http_code}' "$BASE/api/v1/apps/modapp/x/gamma/ping")
[ "$c" = "200" ] && ok "access=public 的 gamma 匿名可调 → 200" || bad "public module 匿名 → $c"
c=$(curl -s -o "$TMP/out.json" -w '%{http_code}' "$BASE/api/v1/apps/modapp/x/alpha/ping")
[ "$c" = "401" ] && ok "access=tenant 的 alpha 匿名 → 401（需登录）" || bad "tenant module 匿名 → $c"
c=$(code -X POST "$BASE/api/v1/apps/modapp/modules/nope" -H 'Content-Type: application/json' -d '{"enabled":false}')
[ "$c" = "404" ] && ok "启停未声明 module → 404" || bad "启停未声明 module → $c"
c=$(code "$BASE/api/v1/admin/nav")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
items = json.load(open(sys.argv[1]))["data"]["items"]
m = [i for i in items if i["label"] == "Alpha 菜单"]
assert m and m[0]["href"] == "/apps/modapp/alpha", m
assert m[0].get("module") == "apps", m[0]
assert m[0].get("permission") == "modapp:alpha:read", m[0]
PY2
[ $? = 0 ] && ok "modular manifest 的 menus 归一化后进 nav" || bad "modular menus 未进 nav"

echo "== module 级 webview_url =="
c=$(code "$BASE/api/v1/apps/modapp/webview")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["url"] == "https://h5.example/modapp/alpha", d
PY2
[ $? = 0 ] && ok "webview（无 module）→ 第一个 module 的 webview_url" || bad "webview fallback 不对"
c=$(code "$BASE/api/v1/apps/modapp/webview?module=alpha")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["url"] == "https://h5.example/modapp/alpha" and d.get("module") == "alpha", d
PY2
[ $? = 0 ] && ok "webview?module=alpha → 该 module 的 url" || bad "module webview 不对"
c=$(code "$BASE/api/v1/apps/modapp/webview?module=beta")
[ "$c" = "400" ] && ok "module 无 webview_url → 400" || bad "无 webview → $c"
c=$(code "$BASE/api/v1/apps/modapp/webview?module=nope")
[ "$c" = "404" ] && ok "webview 未知 module → 404" || bad "webview 未知 module → $c"
c=$(code "$BASE/api/v1/app-webviews")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
items = json.load(open(sys.argv[1]))["data"]["items"]
m = [i for i in items if i.get("module") == "alpha"]
assert m and m[0]["slug"] == "modapp", items
PY2
[ $? = 0 ] && ok "app-webviews 列表含 module=alpha 条目" || bad "app-webviews 缺 module 条目"
c=$(code -X POST "$BASE/api/v1/apps/modapp/modules/alpha" -H 'Content-Type: application/json' -d '{"enabled":false}')
c=$(code "$BASE/api/v1/apps/modapp/webview?module=alpha")
[ "$c" = "403" ] && ok "module 停用 → webview 403" || bad "module 停用 webview → $c"
c=$(code -X POST "$BASE/api/v1/apps/modapp/modules/alpha" -H 'Content-Type: application/json' -d '{"enabled":true}')

echo "== 套餐按 module 授权（plan.modules） =="
c=$(code -X POST "$BASE/api/v1/apps/modapp/plans" -H 'Content-Type: application/json' -d '{"code":"alpha-only","title":"仅 Alpha","price_cents":0,"days":30,"modules":"alpha"}')
[ "$c" = "200" ] && ok "建 plan modules=alpha → 200" || bad "建 plan → $c"
c=$(code "$BASE/api/v1/apps/modapp/plans")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
items = json.load(open(sys.argv[1]))["data"]["items"]
p = [i for i in items if i["code"] == "alpha-only"]
assert p and p[0].get("modules") == "alpha", p
PY2
[ $? = 0 ] && ok "plans 列表带 modules=alpha" || bad "plans modules 字段不对"
c=$(code -X POST "$BASE/api/v1/apps/modapp/subscribe" -H 'Content-Type: application/json' -d '{"plan_code":"alpha-only","note":"gate"}')
[ "$c" = "200" ] && ok "订阅 alpha-only → 200" || bad "订阅 alpha-only → $c"
c=$(code "$BASE/api/v1/apps/modapp/x/alpha/ping")
[ "$c" = "200" ] && ok "alpha 在套餐内 → 200" || bad "alpha 套餐内 → $c"
c=$(code "$BASE/api/v1/apps/modapp/x/beta/ping")
[ "$c" = "403" ] && ok "beta 不在套餐 → 403" || bad "beta 不在套餐 → $c"
c=$(code -X POST "$BASE/api/v1/apps/modapp/plans" -H 'Content-Type: application/json' -d '{"code":"all","title":"全部","price_cents":0,"days":30,"modules":""}')
c=$(code -X POST "$BASE/api/v1/apps/modapp/subscribe" -H 'Content-Type: application/json' -d '{"plan_code":"all","note":"gate"}')
c=$(code "$BASE/api/v1/apps/modapp/x/beta/ping")
[ "$c" = "200" ] && ok "换成 modules 空（全部）的套餐 → beta 200" || bad "全 module 套餐 → $c"

echo "== 升级后 module 集 reconcile（删掉的 module 状态行清掉） =="
python3 - "$TMP" <<'PY'
import json, zipfile, sys
tmp = sys.argv[1]
port = 38514
install_dir = f"{tmp}/apps-install"
manifest = {
    "slug": "modapp", "name": "模块化 App", "version": "2.0.0", "trial_days": 3,
    "base_url": f"http://127.0.0.1:{port}", "secret": "s6",
    "modules": [{"name": "beta", "title": "Beta"}],
    "server": {"cmd": f"python3 {install_dir}/modapp/side.py {port}", "health": "/healthz"},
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
with zipfile.ZipFile(f"{tmp}/modapp2.zip", "w") as z:
    z.writestr("manifest.json", json.dumps(manifest))
    z.writestr("side.py", side)
PY
c=$(code -X POST "$BASE/api/v1/apps/modapp/upgrade" -H 'Content-Type: application/zip' --data-binary @"$TMP/modapp2.zip")
[ "$c" = "200" ] && ok "modapp 升级到 2.0.0（modules 只剩 beta）→ 200" || bad "modapp 升级 → $c ($(cat "$TMP/out.json"))"
c=$(code "$BASE/api/v1/apps/modapp/modules")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert [i["name"] for i in d["items"]] == ["beta"], d
assert d["items"][0]["enabled"] is True, d
PY2
[ $? = 0 ] && ok "升级后 modules=[beta]（alpha 的 AppModuleState 被清）" || bad "reconcile 不对"
c=$(code "$BASE/api/v1/apps/modapp/x/beta/ping")
[ "$c" = "200" ] && ok "升级后 beta 代理 → 200" || bad "升级后 beta 代理 → $c"








