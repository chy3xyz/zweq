#!/usr/bin/env bash
# 端到端闸门：热插拔 App 平台
#   register → plan → trial → proxy 200 → 未订阅 402 → subscribe → proxy 200
# 同时验证：未带 token → 401；取消后立即 402；停机无泄漏。
#
# This entrypoint owns the shared setup/helpers and the shutdown leak gate.
# Sequential assertion blocks live in scripts/gate/NN_*.sh (see gate/README.md)
# and are sourced below in filename order in this same shell.
set -uo pipefail
# Resolve the fragment directory before the cd; BASH_SOURCE is this entrypoint.
_GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/gate"
cd "$(dirname "$0")/.." || exit 1

PORT=${ZWEQ_CHECK_APP_PORT:-8497}
SIDE=${ZWEQ_CHECK_APP_SIDE_PORT:-38511}
EMAIL=app@e2e.test
PASSWORD=secret123
TMP=$(mktemp -d)
DB="$TMP/apps.db"
SRV_LOG="$TMP/srv.log"
SIDE_LOG="$TMP/side.log"
SRV_PID=""
SIDE_PID=""
BASE="http://127.0.0.1:${PORT}"

cleanup() {
  [ -n "$SRV_PID" ] && kill "$SRV_PID" 2>/dev/null
  [ -n "$SIDE_PID" ] && kill "$SIDE_PID" 2>/dev/null
  rm -rf "$TMP"
}
trap cleanup EXIT

fail=0
ok()   { echo "  PASS  $1"; }
bad()  { echo "  FAIL  $1"; fail=1; }

echo "== build =="
zig build || exit 1

echo "== fresh db =="
ZWEQ_SQLITE_PATH="$DB" ./zig-out/bin/zweq >"$TMP/boot.log" 2>&1 &
BOOT=$!
sleep 4
kill $BOOT 2>/dev/null; wait $BOOT 2>/dev/null

ZWEQ_SQLITE_PATH="$DB" ./zig-out/bin/zweq-admin create-admin --email "$EMAIL" --password "$PASSWORD" --name App >/dev/null 2>&1 || { echo "create-admin failed"; exit 1; }

echo "== write sidecar (supervisor will spawn it) =="
cat >"$TMP/side.py" <<'PY'
from http.server import HTTPServer, BaseHTTPRequestHandler
import json, sys

HOOK_LOG = sys.argv[2] if len(sys.argv) > 2 else ""

class H(BaseHTTPRequestHandler):
    def _resp(self):
        import os
        if self.path.startswith("/healthz") and HOOK_LOG and os.path.exists(HOOK_LOG + ".unhealthy"):
            self.send_response(500)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        body = json.dumps({
            "ok": True,
            "method": self.command,
            "path": self.path,
            "tenant": self.headers.get("X-Zweq-Tenant"),
            "user": self.headers.get("X-Zweq-User"),
            "slug": self.headers.get("X-Zweq-Slug"),
            "sig": self.headers.get("X-Zweq-Signature") or "",
        }).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
        if HOOK_LOG and self.path.startswith("/hooks/"):
            with open(HOOK_LOG, "a") as fh:
                fh.write(self.path + " sig=" + (self.headers.get("X-Zweq-Signature") or "") + "\n")
    do_GET = _resp
    do_POST = _resp
    def log_message(self, *a): pass

print("sidecar up", flush=True)
HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY

echo "== start server on $PORT =="
ZWEQ_SQLITE_PATH="$DB" ZWEQ_HTTP_PORT="$PORT" ZWEQ_APPS_ALLOW_PRIVATE_BASE_URL=1 ZWEQ_APPS_HEALTH_INTERVAL_MS=1000 ZWEQ_APPS_INSTALL_DIR="$TMP/apps-install" ZWEQ_REQUEST_LOG=1 ./zig-out/bin/zweq >"$SRV_LOG" 2>&1 &
SRV_PID=$!
for _ in $(seq 1 60); do
  curl -sf -o /dev/null "$BASE/health/live" && break
  sleep 0.5
done

TOKEN=$(curl -s -X POST "$BASE/api/v1/auth/login" -H 'Content-Type: application/json' \
  -d "{\"email\":\"$EMAIL\",\"password\":\"$PASSWORD\"}" |
  python3 -c 'import json,sys; print(json.load(sys.stdin)["data"]["token"])')
[ -n "$TOKEN" ] || { echo "login failed"; tail -20 "$SRV_LOG"; exit 1; }
AUTH="Authorization: Bearer $TOKEN"

code() { curl -s -o "$TMP/out.json" -w '%{http_code}' -H "$AUTH" "$@"; }

# 等 App 的 sidecar 就绪：安装/启动是异步的（supervisor spawn + 探针），慢机立刻打代理会偶发 502。
# 轮询 /apps/<slug>/runtime 直到 running=true（最多 tries × 0.25s）。
wait_runtime_running() {
  local slug=$1 tries=${2:-80} rc=1
  for _ in $(seq 1 "$tries"); do
    code "$BASE/api/v1/apps/$slug/runtime" >/dev/null 2>&1 || true
    if python3 -c 'import json,sys
try:
    d = json.load(open(sys.argv[1]))["data"]
except Exception:
    sys.exit(1)
sys.exit(0 if d.get("running") is True else 1)' "$TMP/out.json" 2>/dev/null; then
      rc=0
      break
    fi
    sleep 0.25
  done
  return "$rc"
}

# Sequential assertion fragments, sourced in filename order in THIS shell.
# They rely on the globals/helpers above; do not reorder or run them directly.
for _gate_fragment in "$_GATE_DIR"/[0-9][0-9]_*.sh; do
  # shellcheck disable=SC1090
  source "$_gate_fragment"
done
unset _gate_fragment _GATE_DIR

echo "== shutdown leak gate =="
kill -TERM "$SRV_PID" 2>/dev/null
for _ in $(seq 1 20); do kill -0 "$SRV_PID" 2>/dev/null || break; sleep 1; done
wait "$SRV_PID" 2>/dev/null; SRV_PID=""
cp "$SRV_LOG" /tmp/zweq_app_gate_srv.log 2>/dev/null || true
if grep -qi "leaked\|panic" "$SRV_LOG" 2>/dev/null; then
  bad "停机日志有 leaked/panic"; grep -ni "leaked\|panic" "$SRV_LOG" | head -5
  echo "--- panic context（CI 排障用；下一轮可删）---"
  PANIC_LINE=$(grep -n -i 'panic_hook\.zig' "$SRV_LOG" | head -1 | cut -d: -f1)
  if [ -n "$PANIC_LINE" ]; then
    # 不要再 tail：真正的 panic 消息 + 最深调用帧在窗口最前面，tail 会把它们截掉。
    sed -n "$((PANIC_LINE - 150)),$((PANIC_LINE + 25))p" "$SRV_LOG" | cut -c1-300
  fi
  echo "--- panic message lines ---"
  grep -n -i 'panic' "$SRV_LOG" | head -20 | cut -c1-300
else
  ok "停机无泄漏 / panic"
fi

if [ "$fail" -eq 0 ]; then echo "APP PLATFORM OK"; else echo "APP PLATFORM FAILED"; fi
exit "$fail"
