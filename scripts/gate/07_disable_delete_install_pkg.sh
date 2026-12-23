# gate fragment 07 - disable -> delete cleanup / zip package install
# Sourced by scripts/check_app_platform.sh; shares its shell, globals and helpers.
echo "== 停用 → sidecar 停；删除 → 停进程 + 清从属数据 =="
c=$(code -X POST "$BASE/api/v1/apps/sanyuan-healing/status" -H 'Content-Type: application/json' -d '{"status":"disabled"}')
[ "$c" = "200" ] && ok "status disabled → 200" || bad "status disabled → $c"
sleep 1
c=$(code "$BASE/api/v1/apps/sanyuan-healing/runtime")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["running"] is False, d
PY2
[ $? = 0 ] && ok "disabled → sidecar 已停" || bad "disabled 后 sidecar 仍在跑"
c=$(code -X POST "$BASE/api/v1/apps/sanyuan-healing/status" -H 'Content-Type: application/json' -d '{"status":"active"}')
[ "$c" = "200" ] && ok "status active → 200" || bad "status active → $c"
c=$(code -X DELETE "$BASE/api/v1/apps/sanyuan-healing")
[ "$c" = "200" ] && ok "DELETE app → 200" || bad "DELETE app → $c"
sleep 1
c=$(code "$BASE/api/v1/apps/sanyuan-healing/runtime")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["running"] is False, d
PY2
[ $? = 0 ] && ok "DELETE → sidecar 已停" || bad "DELETE 后 sidecar 仍在跑"
c=$(code "$BASE/api/v1/apps/sanyuan-healing/receipts")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert len(d.get("items", [])) == 0, d
PY2
[ $? = 0 ] && ok "DELETE → 从属数据已清（receipts 空）" || bad "DELETE 后 receipts 仍有数据"

echo "== 包安装：zip 上传 → 解压 → 迁移 → 起 sidecar =="
SIDE2=38512
python3 - "$TMP" "$SIDE2" <<'PY'
import json, zipfile, sys
tmp, sideport = sys.argv[1], sys.argv[2]
install_dir = f"{tmp}/apps-install"
manifest = {
    "slug": "pkgapp", "name": "包安装 App", "version": "1.0.0", "description": "zip 安装测试",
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
        body = json.dumps({"ok": True, "pkg": True}).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    do_POST = do_GET
    def log_message(self, *a): pass
HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
'''
migration = "CREATE TABLE IF NOT EXISTS pkgapp_demo (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT);\nINSERT INTO pkgapp_demo (name) VALUES ('hello');\n"
with zipfile.ZipFile(f"{tmp}/pkg.zip", "w") as z:
    z.writestr("manifest.json", json.dumps(manifest))
    z.writestr("side.py", side)
    z.writestr("migrations/001_init.sql", migration)
with zipfile.ZipFile(f"{tmp}/pkg-bad.zip", "w") as z:
    z.writestr("manifest.json", json.dumps(manifest))
    z.writestr("../evil.txt", "x")
PY

c=$(code -X POST "$BASE/api/v1/apps/install" -H 'Content-Type: application/zip' --data-binary @"$TMP/pkg.zip")
[ "$c" = "200" ] && ok "POST /apps/install → 200" || bad "POST /apps/install → $c ($(cat "$TMP/out.json"))"
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["slug"] == "pkgapp" and d["migrations"] == 1 and d["install_state"] == "installed", d
PY2
[ $? = 0 ] && ok "install 结果：slug=pkgapp / migrations=1 / installed" || bad "install 结果不对"

c=$(code "$BASE/api/v1/apps/pkgapp")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["install_state"] == "installed" and d["status"] == "active", d
PY2
[ $? = 0 ] && ok "detail: install_state=installed / status=active" || bad "detail 状态不对"

python3 - "$TMP/apps-install/.data/pkgapp.db" <<'PY2'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
rows = con.execute("select name from pkgapp_demo").fetchall()
assert rows == [("hello",)], rows
PY2
[ $? = 0 ] && ok "migration 001_init.sql 已执行（app 私有库）" || bad "migration 未执行"

c=$(code -X POST "$BASE/api/v1/apps/install" -H 'Content-Type: application/zip' --data-binary @"$TMP/pkg.zip")
[ "$c" = "409" ] && ok "重复安装 → 409" || bad "重复安装 → $c"
c=$(code -X POST "$BASE/api/v1/apps/install" -H 'Content-Type: application/zip' --data-binary @"$TMP/pkg-bad.zip")
[ "$c" = "400" ] && ok "zip-slip（../evil.txt）→ 400" || bad "zip-slip → $c"

wait_runtime_running pkgapp || true
c=$(code "$BASE/api/v1/apps/pkgapp/runtime")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["running"] is True, d
PY2
[ $? = 0 ] && ok "install 后 sidecar 已起（runtime running）" || bad "install 后 sidecar 未跑"

c=$(code -X POST "$BASE/api/v1/apps/pkgapp/trial")
c=$(code "$BASE/api/v1/apps/pkgapp/x/ping")
[ "$c" = "200" ] && ok "包安装 App trial 后代理 → 200" || bad "包安装 App 代理 → $c"


