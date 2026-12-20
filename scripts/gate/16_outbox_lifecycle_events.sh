# gate fragment 16 - outbox admin/replay API + App lifecycle events
# Sourced by scripts/check_app_platform.sh; shares its shell, globals and helpers.
echo "== outbox admin API（failed / DLQ 可见性 + replay） =="

cat >"$TMP/outbox_gate_app.json" <<'JSON'
{"slug":"outboxgate","name":"Outbox Gate","version":"1.0.0","base_url":"https://example.com/outbox-gate","secret":"outbox-gate-secret","manifest":"{\"events\":[\"gate.outbox.replay\",\"app.enabled\",\"app.disabled\"]}"}
JSON
c=$(code -X POST "$BASE/api/v1/apps" -H 'Content-Type: application/json' --data-binary @"$TMP/outbox_gate_app.json")
[ "$c" = "200" ] && ok "outbox: 注册 outboxgate → 200" || bad "outbox: 注册 → $c ($(cat "$TMP/out.json"))"

# 用 sqlite 直接造 failed 行（attempts=max_attempts=8）；另造 tenant=2 诱饵验证隔离。
OUTBOX_IDS=$(python3 - "$DB" <<'PY'
import sqlite3, sys, time
con = sqlite3.connect(sys.argv[1], timeout=10)
now = int(time.time())
cols = {r[1] for r in con.execute("PRAGMA table_info(app_event_outbox)")}
need = {"event","tenant_id","slug","data_json","status","attempts","max_attempts","available_at","claim_owner","claimed_until","last_error","task_id","created_at","updated_at"}
assert need <= cols, cols
cur = con.cursor()
def ins(tenant):
    cur.execute("INSERT INTO app_event_outbox (event,tenant_id,slug,data_json,status,attempts,max_attempts,available_at,claim_owner,claimed_until,last_error,task_id,created_at,updated_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
        ("gate.outbox.replay", tenant, "outboxgate", '{"slug":"outboxgate"}', "failed", 8, 8, now-10, "", 0, "gate seeded failure", 0, now-10, now-10))
    return cur.lastrowid
row_id = ins(1)
foreign_id = ins(2)
con.commit()
con.close()
print(row_id, foreign_id)
PY
)
OUTBOX_ID=$(echo "$OUTBOX_IDS" | awk '{print $1}')
OUTBOX_FOREIGN_ID=$(echo "$OUTBOX_IDS" | awk '{print $2}')
[ -n "$OUTBOX_ID" ] && ok "outbox: sqlite 造 failed 行 id=$OUTBOX_ID" || bad "outbox: sqlite 造行失败"

c=$(code "$BASE/api/v1/apps/outboxgate/outbox?status=failed&limit=50")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" "$OUTBOX_ID" "$OUTBOX_FOREIGN_ID" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
items = d["items"]
ids = [i["id"] for i in items]
assert int(sys.argv[2]) in ids, ids
assert int(sys.argv[3]) not in ids, ids
it = next(i for i in items if i["id"] == int(sys.argv[2]))
for k in ("id","event","status","attempts","max_attempts","last_error","available_at","created_at","updated_at","task_id"):
    assert k in it, (k, it)
assert it["status"] == "failed" and it["attempts"] == 8 and it["max_attempts"] == 8 and it["last_error"], it
assert it["event"] == "gate.outbox.replay" and it["task_id"] == 0, it
PY2
then ok "outbox: GET ?status=failed → 本租户行 + 全字段，tenant2 诱饵不泄露"
else bad "outbox: GET failed → $c ($(cat "$TMP/out.json"))"
fi

c=$(code "$BASE/api/v1/apps/outboxgate/outbox")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" "$OUTBOX_ID" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["status"] == "failed", d.get("status")
assert int(sys.argv[2]) in [i["id"] for i in d["items"]], d["items"]
PY2
then ok "outbox: 不带 status 默认 failed"
else bad "outbox: 默认 status → $c ($(cat "$TMP/out.json"))"
fi

c=$(code "$BASE/api/v1/apps/outboxgate/outbox?status=bogus")
[ "$c" = "400" ] && ok "outbox: 非法 status → 400" || bad "outbox: 非法 status → $c"

c=$(code "$BASE/api/v1/apps/outboxgate/outbox/stats")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
for k in ("pending","claimed","dispatched","skipped","failed","total"):
    assert k in d, d
assert d["failed"] >= 1 and d["total"] >= 1, d
PY2
then ok "outbox: stats → 各状态计数 + total"
else bad "outbox: stats → $c ($(cat "$TMP/out.json"))"
fi

c=$(code -X POST "$BASE/api/v1/apps/outboxgate/outbox/$OUTBOX_FOREIGN_ID/replay")
[ "$c" = "404" ] && ok "outbox: 跨租户行 replay → 404" || bad "outbox: 跨租户 replay → $c"

c=$(code -X POST "$BASE/api/v1/apps/outboxgate/outbox/$OUTBOX_ID/replay")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" "$OUTBOX_ID" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d.get("ok") is True and d.get("id") == int(sys.argv[2]), d
PY2
then ok "outbox: POST replay failed → 200 {ok:true}"
else bad "outbox: replay → $c ($(cat "$TMP/out.json"))"
fi

# replay 后立即 pollEventOutbox 快路：事件已订阅 → 应立刻 dispatched（attempts 重置后=1）。
c=$(code "$BASE/api/v1/apps/outboxgate/outbox?status=dispatched&limit=50")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" "$OUTBOX_ID" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
hit = [i for i in d["items"] if i["id"] == int(sys.argv[2])]
assert hit, [i["id"] for i in d["items"]]
it = hit[0]
assert it["status"] == "dispatched" and it["attempts"] == 1 and it["task_id"] > 0, it
assert it["last_error"] == "", it
PY2
then ok "outbox: replay → 重置后重投递 dispatched（attempts=1, task_id>0）"
else bad "outbox: replay 后未 dispatched → $c ($(cat "$TMP/out.json"))"
fi

c=$(code "$BASE/api/v1/apps/outboxgate/outbox?status=failed&limit=50")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" "$OUTBOX_ID" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert int(sys.argv[2]) not in [i["id"] for i in d["items"]], d
PY2
then ok "outbox: replay 后不再出现在 failed 列表"
else bad "outbox: replay 后 failed 列表 → $c ($(cat "$TMP/out.json"))"
fi

c=$(code -X POST "$BASE/api/v1/apps/outboxgate/outbox/$OUTBOX_ID/replay")
[ "$c" = "409" ] && ok "outbox: dispatched 再 replay → 409" || bad "outbox: dispatched 再 replay → $c"

echo "== App 生命周期事件（app.installed / app.upgraded / app.disabled / app.enabled） =="
python3 - "$TMP" <<'PY'
import json, zipfile, sys
tmp = sys.argv[1]
def write(path, version):
    manifest = {
        "slug": "outboxlife", "name": "Outbox Life", "version": version,
        "description": "lifecycle gate", "base_url": "https://example.com/outbox-life",
        "secret": "outbox-life-secret",
        "events": ["app.installed", "app.upgraded", "app.enabled", "app.disabled"],
    }
    with zipfile.ZipFile(path, "w") as z:
        z.writestr("manifest.json", json.dumps(manifest))
write(f"{tmp}/outboxlife-1.zip", "1.0.0")
write(f"{tmp}/outboxlife-2.zip", "2.0.0")
PY

c=$(code -X POST "$BASE/api/v1/apps/install" -H 'Content-Type: application/zip' --data-binary @"$TMP/outboxlife-1.zip")
[ "$c" = "200" ] && ok "lifecycle: zip install outboxlife → 200" || bad "lifecycle: install → $c ($(cat "$TMP/out.json"))"
c=$(code "$BASE/api/v1/apps/outboxlife/outbox?status=dispatched&limit=50")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
items = json.load(open(sys.argv[1]))["data"]["items"]
assert any(i["event"] == "app.installed" for i in items), [i["event"] for i in items]
PY2
then ok "lifecycle: install 成功 → app.installed dispatched"
else bad "lifecycle: app.installed → $c ($(cat "$TMP/out.json"))"
fi

c=$(code -X POST "$BASE/api/v1/apps/outboxlife/upgrade" -H 'Content-Type: application/zip' --data-binary @"$TMP/outboxlife-2.zip")
[ "$c" = "200" ] && ok "lifecycle: upgrade outboxlife → 200" || bad "lifecycle: upgrade → $c ($(cat "$TMP/out.json"))"
c=$(code "$BASE/api/v1/apps/outboxlife/outbox?status=dispatched&limit=50")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
items = json.load(open(sys.argv[1]))["data"]["items"]
assert any(i["event"] == "app.upgraded" for i in items), [i["event"] for i in items]
PY2
then ok "lifecycle: upgrade 成功 → app.upgraded dispatched"
else bad "lifecycle: app.upgraded → $c ($(cat "$TMP/out.json"))"
fi

c=$(code -X POST "$BASE/api/v1/apps/outboxlife/status" -H 'Content-Type: application/json' -d '{"status":"disabled"}')
[ "$c" = "200" ] && ok "lifecycle: setStatus disabled → 200" || bad "lifecycle: disable → $c ($(cat "$TMP/out.json"))"
c=$(code "$BASE/api/v1/apps/outboxlife/outbox?status=skipped&limit=50")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
items = json.load(open(sys.argv[1]))["data"]["items"]
assert any(i["event"] == "app.disabled" for i in items), [i["event"] for i in items]
PY2
then ok "lifecycle: disabled 后 app.disabled 落 outbox skipped（active 闸门，按设计）"
else bad "lifecycle: app.disabled outbox → $c ($(cat "$TMP/out.json"))"
fi

c=$(code -X POST "$BASE/api/v1/apps/outboxlife/status" -H 'Content-Type: application/json' -d '{"status":"active"}')
[ "$c" = "200" ] && ok "lifecycle: setStatus active → 200" || bad "lifecycle: enable → $c ($(cat "$TMP/out.json"))"
c=$(code "$BASE/api/v1/apps/outboxlife/outbox?status=dispatched&limit=50")
if [ "$c" = "200" ] && python3 - "$TMP/out.json" <<'PY2'
import json, sys
items = json.load(open(sys.argv[1]))["data"]["items"]
assert any(i["event"] == "app.enabled" for i in items), [i["event"] for i in items]
PY2
then ok "lifecycle: enabled 后 app.enabled dispatched"
else bad "lifecycle: app.enabled → $c ($(cat "$TMP/out.json"))"
fi

