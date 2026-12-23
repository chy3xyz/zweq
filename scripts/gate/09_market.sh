# gate fragment 09 - app market listing/search/rating/installs / one-click install / review
# Sourced by scripts/check_app_platform.sh; shares its shell, globals and helpers.
echo "== App 市场：上架 / 搜索 / 评分 / 安装量 =="
c=$(code -X POST "$BASE/api/v1/app-market" -H 'Content-Type: application/json' -d '{"slug":"pkgapp","name":"包安装 App","summary":"zip 安装测试应用","description":"支持 zip 安装的示例 App","category":"工具","author":"zweq","version":"2.0.0"}')
[ "$c" = "200" ] && ok "POST app-market 上架 → 200" || bad "app-market 上架 → $c ($(cat "$TMP/out.json"))"
c=$(code -X POST "$BASE/api/v1/app-market" -H 'Content-Type: application/json' -d '{"slug":"chatbot","name":"聊天机器人","summary":"自动回复小助手","category":"AI","author":"zweq"}')
[ "$c" = "200" ] && ok "上架第二个市场条目 → 200" || bad "上架第二个 → $c"

c=$(code "$BASE/api/v1/app-market?q=%E5%8C%85%E5%AE%89%E8%A3%85")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["total"] >= 1 and d["items"][0]["slug"] == "pkgapp", d
PY2
[ $? = 0 ] && ok "搜索 q=包安装 → pkgapp" || bad "搜索失败"
c=$(code "$BASE/api/v1/app-market?category=AI")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["total"] == 1 and d["items"][0]["slug"] == "chatbot", d
PY2
[ $? = 0 ] && ok "category=AI → chatbot" || bad "category 过滤失败"
c=$(code "$BASE/api/v1/app-market?q=no-such-xyz")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["total"] == 0, d
PY2
[ $? = 0 ] && ok "搜索无结果 → total 0" || bad "空搜索不对"

c=$(code -X POST "$BASE/api/v1/app-market/pkgapp/rate" -H 'Content-Type: application/json' -d '{"stars":5,"comment":"很好用"}')
[ "$c" = "200" ] && ok "评分 → 200" || bad "评分 → $c ($(cat "$TMP/out.json"))"
c=$(code "$BASE/api/v1/app-market/pkgapp")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
it = d["item"]
assert it["rating_count"] == 1 and abs(it["rating"] - 5.0) < 1e-6, it
assert d["my_rating"] and d["my_rating"]["stars"] == 5, d
PY2
[ $? = 0 ] && ok "detail: rating_count=1 / rating=5.0 / my_rating=5" || bad "评分统计不对"
c=$(code -X POST "$BASE/api/v1/app-market/pkgapp/rate" -H 'Content-Type: application/json' -d '{"stars":3,"comment":"改评"}')
c=$(code "$BASE/api/v1/app-market/pkgapp")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
it = json.load(open(sys.argv[1]))["data"]["item"]
assert it["rating_count"] == 1 and abs(it["rating"] - 3.0) < 1e-6, it
PY2
[ $? = 0 ] && ok "改评：count 仍 1 / rating 3.0" || bad "改评统计不对"
c=$(code -X POST "$BASE/api/v1/app-market/pkgapp/rate" -H 'Content-Type: application/json' -d '{"stars":6}')
[ "$c" = "400" ] && ok "stars=6 → 400" || bad "stars=6 → $c"

c=$(code -X POST "$BASE/api/v1/apps/install" -H 'Content-Type: application/zip' --data-binary @"$TMP/pkg.zip")
[ "$c" = "200" ] && ok "重新 install pkgapp（为安装量）→ 200" || bad "重新 install → $c"
c=$(code "$BASE/api/v1/app-market?sort=rating")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["items"][0]["slug"] == "pkgapp" and d["items"][0]["installs"] == 1, d["items"][0]
PY2
[ $? = 0 ] && ok "install 后 installs=1；sort=rating → pkgapp 第一" || bad "安装量/评分排序不对"

echo "== 市场一键安装：上架→上传安装包→install→installed =="
python3 - "$TMP" <<'PY'
import json, zipfile, sys
tmp = sys.argv[1]
port = 38513
install_dir = f"{tmp}/apps-install"
manifest = {
    "slug": "marketapp", "name": "市场安装 App", "version": "1.0.0",
    "trial_days": 3, "base_url": f"http://127.0.0.1:{port}", "secret": "s5",
    "server": {"cmd": f"python3 {install_dir}/marketapp/side.py {port}", "health": "/healthz"},
}
side = '''from http.server import HTTPServer, BaseHTTPRequestHandler
import json, sys
class H(BaseHTTPRequestHandler):
    def do_GET(self):
        body = json.dumps({"ok": True, "market": True}).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    do_POST = do_GET
    def log_message(self, *a): pass
HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
'''
migration = "CREATE TABLE IF NOT EXISTS marketapp_demo (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT);\nINSERT INTO marketapp_demo (name) VALUES ('mkt');\n"
with zipfile.ZipFile(f"{tmp}/marketapp.zip", "w") as z:
    z.writestr("manifest.json", json.dumps(manifest))
    z.writestr("side.py", side)
    z.writestr("migrations/001_init.sql", migration)
PY
c=$(code -X POST "$BASE/api/v1/app-market" -H 'Content-Type: application/json' -d '{"slug":"marketapp","name":"市场安装 App","summary":"一键安装测试","category":"工具"}')
[ "$c" = "200" ] && ok "上架 marketapp → 200" || bad "上架 marketapp → $c"
c=$(code -X POST "$BASE/api/v1/app-market/marketapp/install")
[ "$c" = "400" ] && ok "未上传安装包 → 400" || bad "未上传安装包 → $c"
c=$(code -X POST "$BASE/api/v1/app-market/marketapp/package" -H 'Content-Type: application/zip' --data-binary @"$TMP/marketapp.zip")
[ "$c" = "200" ] && ok "上传市场安装包 → 200" || bad "上传市场安装包 → $c ($(cat "$TMP/out.json"))"
c=$(code -X POST "$BASE/api/v1/app-market/marketapp/install")
[ "$c" = "200" ] && ok "市场一键安装 → 200" || bad "市场一键安装 → $c ($(cat "$TMP/out.json"))"
c=$(code "$BASE/api/v1/app-market/marketapp")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["item"]["installed"] is True and d["item"]["installs"] == 1, d["item"]
PY2
[ $? = 0 ] && ok "市场详情：installed=true / installs=1" || bad "市场详情 installed 不对"
wait_runtime_running marketapp || true
c=$(code "$BASE/api/v1/apps/marketapp/runtime")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["running"] is True, d
PY2
[ $? = 0 ] && ok "市场安装后 sidecar running" || bad "市场安装后 sidecar 没起"
c=$(code -X POST "$BASE/api/v1/apps/marketapp/trial")
c=$(code "$BASE/api/v1/apps/marketapp/x/ping")
[ "$c" = "200" ] && ok "市场安装 App trial 后代理 → 200" || bad "市场安装 App 代理 → $c"
c=$(code -X POST "$BASE/api/v1/app-market/marketapp/install")
[ "$c" = "409" ] && ok "已安装再装 → 409" || bad "已安装再装 → $c"

echo "== 市场审核：下架/上架 + 评分回复/屏蔽/删除 =="
c=$(code -X POST "$BASE/api/v1/app-market/chatbot/status" -H 'Content-Type: application/json' -d '{"published":false}')
[ "$c" = "200" ] && ok "下架 chatbot → 200" || bad "下架 chatbot → $c"
c=$(code "$BASE/api/v1/app-market?category=AI")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["total"] == 0, d["total"]
PY2
[ $? = 0 ] && ok "下架后默认列表看不到 chatbot" || bad "下架后仍可见"
c=$(code "$BASE/api/v1/app-market?category=AI&include_unpublished=1")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["total"] == 1 and d["items"][0]["published"] is False, d["items"][0]
PY2
[ $? = 0 ] && ok "include_unpublished=1 → 能看到（published=false）" || bad "include_unpublished 不生效"
c=$(code -X POST "$BASE/api/v1/app-market/chatbot/status" -H 'Content-Type: application/json' -d '{"published":true}')
c=$(code "$BASE/api/v1/app-market?category=AI")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
assert json.load(open(sys.argv[1]))["data"]["total"] == 1
PY2
[ $? = 0 ] && ok "重新上架后列表恢复" || bad "重新上架失败"

c=$(code "$BASE/api/v1/app-market/pkgapp")
RID=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["data"]["ratings"][0]["id"])' "$TMP/out.json")
c=$(code -X POST "$BASE/api/v1/app-market/pkgapp/ratings/$RID/reply" -H 'Content-Type: application/json' -d '{"reply":"感谢反馈"}')
[ "$c" = "200" ] && ok "回复评分 → 200" || bad "回复评分 → $c"
c=$(code "$BASE/api/v1/app-market/pkgapp")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["ratings"][0]["reply"] == "感谢反馈", d["ratings"][0]
PY2
[ $? = 0 ] && ok "detail 里能看到回复" || bad "回复没保存"
c=$(code -X POST "$BASE/api/v1/app-market/pkgapp/ratings/$RID/hidden" -H 'Content-Type: application/json' -d '{"hidden":true}')
[ "$c" = "200" ] && ok "屏蔽评分 → 200" || bad "屏蔽评分 → $c"
c=$(code "$BASE/api/v1/app-market/pkgapp")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["item"]["rating_count"] == 0 and d["item"]["rating"] == 0, d["item"]
assert d["ratings"][0]["hidden"] is True, d["ratings"][0]
PY2
[ $? = 0 ] && ok "屏蔽后 rating_count=0 / rating=0" || bad "屏蔽后评分统计没变"
c=$(code -X POST "$BASE/api/v1/app-market/pkgapp/ratings/$RID/hidden" -H 'Content-Type: application/json' -d '{"hidden":false}')
c=$(code "$BASE/api/v1/app-market/pkgapp")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
assert json.load(open(sys.argv[1]))["data"]["item"]["rating_count"] == 1
PY2
[ $? = 0 ] && ok "恢复评分 → rating_count 回到 1" || bad "恢复评分失败"
c=$(code -X DELETE "$BASE/api/v1/app-market/pkgapp/rate")
[ "$c" = "200" ] && ok "删除我的评分 → 200" || bad "删除我的评分 → $c"
c=$(code "$BASE/api/v1/app-market/pkgapp")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["item"]["rating_count"] == 0 and d["my_rating"] is None, d
PY2
[ $? = 0 ] && ok "删除后 rating_count=0 / my_rating=null" || bad "删除评分后状态不对"
c=$(code -X DELETE "$BASE/api/v1/app-market/pkgapp/rate")
[ "$c" = "404" ] && ok "再次删除 → 404" || bad "再次删除 → $c"

