# gate fragment 08 - package upgrade (new migrations only) / DELETE install dir + AppMigration
# Sourced by scripts/check_app_platform.sh; shares its shell, globals and helpers.
echo "== 包升级：新版本 zip → 目录切换 → 只跑新增迁移 → 重启 sidecar =="
python3 - "$TMP" "$SIDE2" <<'PY'
import json, zipfile, sys
tmp, sideport = sys.argv[1], sys.argv[2]
install_dir = f"{tmp}/apps-install"
manifest = {
    "slug": "pkgapp", "name": "包安装 App", "version": "2.0.0", "description": "zip 升级测试",
    "trial_days": 7, "base_url": f"http://127.0.0.1:{sideport}", "secret": "s4",
    "permissions": ["pkgdemo:read"],
    "menus": [{"label": "包安装菜单", "href": "/apps/pkgapp", "permission": "pkgdemo:read"}],
    "settings": [{"key": "token", "label": "Token", "type": "secret"}],
    "server": {"cmd": f"python3 {install_dir}/pkgapp/side.py {sideport}", "health": "/healthz"},
}
side = '''from http.server import HTTPServer, BaseHTTPRequestHandler
import json, sys
class H(BaseHTTPRequestHandler):
    def do_GET(self):
        body = json.dumps({"ok": True, "pkg": True, "v": 2}).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    do_POST = do_GET
    def log_message(self, *a): pass
HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
'''
migration = "ALTER TABLE pkgapp_demo ADD COLUMN note TEXT DEFAULT '';\n"
with zipfile.ZipFile(f"{tmp}/pkg2.zip", "w") as z:
    z.writestr("manifest.json", json.dumps(manifest))
    z.writestr("side.py", side)
    z.writestr("migrations/002_alter.sql", migration)
bad = dict(manifest, slug="other")
with zipfile.ZipFile(f"{tmp}/pkg2-bad.zip", "w") as z:
    z.writestr("manifest.json", json.dumps(bad))
PY

c=$(code -X POST "$BASE/api/v1/apps/pkgapp/upgrade" -H 'Content-Type: application/zip' --data-binary @"$TMP/pkg2.zip")
[ "$c" = "200" ] && ok "POST /apps/pkgapp/upgrade → 200" || bad "POST upgrade → $c ($(cat "$TMP/out.json"))"
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["slug"] == "pkgapp" and d["migrations"] == 1, d
PY2
[ $? = 0 ] && ok "upgrade：只跑了新增的 1 个迁移" || bad "upgrade migrations 不对"

c=$(code "$BASE/api/v1/apps/pkgapp")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["version"] == "2.0.0" and d["install_state"] == "installed", d
PY2
[ $? = 0 ] && ok "upgrade 后 version=2.0.0 / installed" || bad "upgrade 后 detail 不对"

python3 - "$TMP/apps-install/.data/pkgapp.db" <<'PY2'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
cols = [r[1] for r in con.execute("pragma table_info(pkgapp_demo)").fetchall()]
assert "note" in cols, cols
n = con.execute("select count(*) from pkgapp_demo").fetchone()[0]
assert n == 1, n
PY2
[ $? = 0 ] && ok "002_alter.sql 已执行，001 未重跑（行数仍 1）" || bad "upgrade 迁移不对"

c=$(code "$BASE/api/v1/apps/pkgapp/x/ping")
[ "$c" = "200" ] && ok "upgrade 后代理 → 200" || bad "upgrade 后代理 → $c"
c=$(code -X POST "$BASE/api/v1/apps/pkgapp/upgrade" -H 'Content-Type: application/zip' --data-binary @"$TMP/pkg2-bad.zip")
[ "$c" = "400" ] && ok "upgrade slug 不匹配 → 400" || bad "upgrade slug 不匹配 → $c"

c=$(code -X POST "$BASE/api/v1/apps/pkgapp/upgrade" -H 'Content-Type: application/zip' --data-binary @"$TMP/pkg2.zip")
[ "$c" = "409" ] && ok "同版本 upgrade → 409（需 force=1）" || bad "同版本 upgrade → $c"
c=$(code -X POST "$BASE/api/v1/apps/pkgapp/upgrade?force=1" -H 'Content-Type: application/zip' --data-binary @"$TMP/pkg2.zip")
[ "$c" = "200" ] && ok "同版本 upgrade?force=1 → 200" || bad "force upgrade → $c"
c=$(code -X POST "$BASE/api/v1/apps/pkgapp/upgrade" -H 'Content-Type: application/zip' --data-binary @"$TMP/pkg.zip")
[ "$c" = "400" ] && ok "降级 upgrade → 400" || bad "降级 upgrade → $c"

echo "== DELETE 也删安装目录 + AppMigration =="
c=$(code -X DELETE "$BASE/api/v1/apps/pkgapp")
[ "$c" = "200" ] && ok "DELETE pkgapp → 200" || bad "DELETE pkgapp → $c"
[ ! -d "$TMP/apps-install/pkgapp" ] && ok "DELETE 后安装目录已删" || bad "DELETE 后安装目录仍在"
python3 - "$DB" <<'PY2'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
n = con.execute("select count(*) from app_migration where slug='pkgapp'").fetchone()[0]
assert n == 0, n
PY2
[ $? = 0 ] && ok "DELETE 后 AppMigration 已清" || bad "DELETE 后 AppMigration 残留"

