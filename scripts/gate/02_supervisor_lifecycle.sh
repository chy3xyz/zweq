# gate fragment 02 - supervisor start / kill -9 restart / healthz 500 restart / stop
# Sourced by scripts/check_app_platform.sh; shares its shell, globals and helpers.
echo "== supervisor: start → running → kill -9 自动重启 → stop =="
c=$(code -X POST "$BASE/api/v1/apps/sanyuan-healing/start")
[ "$c" = "200" ] && ok "POST start → 200" || bad "POST start → $c"
for _ in $(seq 1 60); do curl -sf -o /dev/null "http://127.0.0.1:$SIDE/" && break; sleep 0.25; done
c=$(code "$BASE/api/v1/apps/sanyuan-healing/runtime")
PID=$(python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["running"] is True and d["pid"] > 0, d
print(d["pid"])
PY2
)
[ -n "$PID" ] && ok "runtime running pid=$PID" || bad "runtime 未 running"
c=$(code "$BASE/api/v1/apps/sanyuan-healing/logs")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert "sidecar up" in d["log"], d
PY2
[ $? = 0 ] && ok "sidecar stdout 日志采集（logs 含 sidecar up）" || bad "sidecar 日志为空"
kill -9 "$PID" 2>/dev/null
sleep 5
c=$(code "$BASE/api/v1/apps/sanyuan-healing/runtime")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["running"] is True and d["restarts"] >= 1, d
PY2
[ $? = 0 ] && ok "kill -9 后自动重启（restarts>=1）" || bad "自动重启失败"
echo "== health probe: /healthz 500 → 连续 3 次失败 → 重启 =="
BEFORE_RESTARTS=$(python3 - "$TMP/out.json" <<'PY2'
import json, sys
print(json.load(open(sys.argv[1]))["data"]["restarts"])
PY2
)
touch "$TMP/hooks.log.unhealthy"
for _ in $(seq 1 60); do
  c=$(code "$BASE/api/v1/apps/sanyuan-healing/runtime")
  NOW_RESTARTS=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["data"]["restarts"])' "$TMP/out.json")
  [ "$NOW_RESTARTS" -gt "$BEFORE_RESTARTS" ] && break
  sleep 0.5
done
rm -f "$TMP/hooks.log.unhealthy"
[ "$NOW_RESTARTS" -gt "$BEFORE_RESTARTS" ] && ok "healthz 500 → 自动重启（restarts ${BEFORE_RESTARTS} → ${NOW_RESTARTS}）" || bad "healthz 失败未触发重启"
c=$(code -X POST "$BASE/api/v1/apps/sanyuan-healing/stop")
[ "$c" = "200" ] && ok "POST stop → 200" || bad "POST stop → $c"
sleep 1
c=$(code "$BASE/api/v1/apps/sanyuan-healing/runtime")
python3 - "$TMP/out.json" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))["data"]
assert d["running"] is False, d
PY2
[ $? = 0 ] && ok "stop 后 runtime running=false" || bad "stop 后仍 running"
c=$(code -X POST "$BASE/api/v1/apps/sanyuan-healing/start")
[ "$c" = "200" ] && ok "再次 start → 200" || bad "再次 start → $c"
for _ in $(seq 1 60); do curl -sf -o /dev/null "http://127.0.0.1:$SIDE/" && break; sleep 0.25; done


