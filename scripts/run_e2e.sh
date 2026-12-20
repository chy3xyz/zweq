#!/usr/bin/env bash
# One-shot runner for the E2E suites (scripts/e2e.py + scripts/e2e_c.py).
#
# Brings up a throwaway database and a zweq server, bootstraps an admin,
# runs both suites, then tears everything down. Safe to re-run.
#
#   ./scripts/run_e2e.sh                         # SQLite (default)
#   ZWEQ_E2E_PG_CONNINFO="host=127.0.0.1 dbname=zweq_e2e" ./scripts/run_e2e.sh   # PostgreSQL
#
# Env overrides: ZWEQ_E2E_DB, ZWEQ_E2E_PG_CONNINFO, ZWEQ_E2E_PORT,
#                ZWEQ_E2E_EMAIL, ZWEQ_E2E_PASSWORD, ZWEQ_E2E_TOKEN_FILE,
#                ZWEQ_E2E_TMPDIR (logs/temp files; default a fresh mktemp -d so
#                parallel runs never clobber each other)
set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

DB=${ZWEQ_E2E_DB:-/tmp/zweq_e2e.db}
PORT=${ZWEQ_E2E_PORT:-8391}
EMAIL=${ZWEQ_E2E_EMAIL:-admin@e2e.test}
PASSWORD=${ZWEQ_E2E_PASSWORD:-secret123}
TOKEN_FILE=${ZWEQ_E2E_TOKEN_FILE:-/tmp/zweq_e2e_token}
# 日志与登录应答等临时文件统一进独立临时目录：默认 mktemp -d（每次一个新
# 目录），并行跑多个 e2e 实例互不覆盖；需要固定路径收集产物时用 ZWEQ_E2E_TMPDIR。
E2E_TMP=${ZWEQ_E2E_TMPDIR:-$(mktemp -d)}
mkdir -p "$E2E_TMP"
BOOT_LOG="$E2E_TMP/zweq_e2e_boot.log"
SRV_LOG="$E2E_TMP/zweq_e2e_srv.log"
LOGIN_JSON="$E2E_TMP/zweq_e2e_login.json"
BASE="http://127.0.0.1:${PORT}/api/v1"

export ZWEQ_E2E_BASE="$BASE"
export ZWEQ_E2E_TOKEN_FILE="$TOKEN_FILE"

SRV_PID=""

cleanup() {
  [ -n "$SRV_PID" ] && kill "$SRV_PID" 2>/dev/null
  wait "$SRV_PID" 2>/dev/null
}
trap cleanup EXIT

echo "== build =="
zig build || exit 1

# ── 数据库选择 ────────────────────────────────────────────────
# 默认 SQLite 文件库（快、零依赖）。ZWEQ_E2E_PG_CONNINFO 非空则改用真 PostgreSQL：
# 同一份 HTTP 断言原样跑，只换驱动——覆盖迁移、类型映射、池化与事务语义。
# 安全闸：conninfo 必须**显式**给出，且 dbname 里要含 "e2e"，避免误连生产库被
# 下面的 DROP SCHEMA 清空。默认（不设该变量）永远不碰 PostgreSQL。
PG_CONNINFO=${ZWEQ_E2E_PG_CONNINFO:-}
DB_ENV=()
if [ -n "$PG_CONNINFO" ]; then
  case "$PG_CONNINFO" in
    *dbname=*e2e*) ;;
    *)
      echo "refusing: ZWEQ_E2E_PG_CONNINFO must name a dbname containing 'e2e' (got: $PG_CONNINFO)" >&2
      exit 2
      ;;
  esac
  command -v psql >/dev/null 2>&1 || { echo "psql not found (needed to reset the PG schema)" >&2; exit 2; }
  # PostgreSQL 被本仓当成「生产形态」（main.zig 的 prod_like），preflight 会强制
  # 要求显式 ZWEQ_JWT_SECRET（非占位、≥16）与 ZWEQ_CORS_ORIGINS，否则拒绝启动。
  # e2e 用固定的一次性密钥——只在本机的 throwaway 库里有效，不是可复用凭据。
  DB_ENV=(
    ZWEQ_DB_DRIVER=postgres
    ZWEQ_PG_CONNINFO="$PG_CONNINFO"
    ZWEQ_JWT_SECRET="${ZWEQ_E2E_PG_JWT_SECRET:-zweq-e2e-only-jwt-secret-0123456789}"
    ZWEQ_CORS_ORIGINS="${ZWEQ_CORS_ORIGINS:-http://127.0.0.1:$PORT}"
  )
  echo "== fresh database: PostgreSQL ($PG_CONNINFO) =="
  psql "$PG_CONNINFO" -v ON_ERROR_STOP=1 -q \
    -c 'drop schema if exists public cascade; create schema public;' || exit 1
else
  DB_ENV=(ZWEQ_SQLITE_PATH="$DB")
  echo "== fresh database: SQLite ($DB) =="
  rm -f "$DB" "$DB-wal" "$DB-shm"
fi

# zweq-admin only migrates 5 groups, so the app itself must run once first to
# create every table; otherwise create-admin has nowhere to write.
env "${DB_ENV[@]}" ./zig-out/bin/zweq >"$BOOT_LOG" 2>&1 &
BOOT_PID=$!
sleep 4
kill "$BOOT_PID" 2>/dev/null
wait "$BOOT_PID" 2>/dev/null

echo "== bootstrap admin =="
env "${DB_ENV[@]}" ./zig-out/bin/zweq-admin \
  create-admin --email "$EMAIL" --password "$PASSWORD" --name E2E || exit 1

echo "== start server (port $PORT) =="
env "${DB_ENV[@]}" ZWEQ_HTTP_PORT="$PORT" \
  ./zig-out/bin/zweq >"$SRV_LOG" 2>&1 &
SRV_PID=$!

# Wait for the login endpoint to answer rather than sleeping a fixed amount.
for _ in $(seq 1 30); do
  if curl -sf -X POST "$BASE/auth/login" \
       -H 'Content-Type: application/json' \
       -d "{\"email\":\"$EMAIL\",\"password\":\"$PASSWORD\"}" \
       -o "$LOGIN_JSON" 2>/dev/null; then
    break
  fi
  sleep 1
done

python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["data"]["token"])' "$LOGIN_JSON" \
  > "$TOKEN_FILE" || { echo "login failed; server log:"; cat "$SRV_LOG"; exit 1; }

# ── builtin App（Caddy 式）：10 个内置 App 的订阅 gate ─────────────────────
# 这些 module 的宿主路由（RouteMeta.module = 模块名 / shop.<domain>）在
# app_subscription gate 后要求租户有 AppSubscription。subscribe 会懒建 App 行 +
# legacy plan（0 元 / 0 天）；这里直接给默认租户订阅全部 10 个。
echo "== bootstrap builtin app subscriptions =="
BUILTIN_SLUGS="shop coupon member_card seckill lucky_draw checkin vote points distribution material"
for bs in $BUILTIN_SLUGS; do
  curl -s -X POST "$BASE/apps/$bs/subscribe" \
    -H "Authorization: Bearer $(cat "$TOKEN_FILE")" \
    -H 'Content-Type: application/json' \
    -d '{"plan_code":"legacy"}' > "$E2E_TMP/builtin_sub_$bs.json" \
    || { echo "builtin subscribe failed: $bs"; exit 1; }
done
python3 - "$E2E_TMP" "$BUILTIN_SLUGS" <<'PY'
import json, pathlib, sys
tmp = pathlib.Path(sys.argv[1])
for slug in sys.argv[2].split():
    d = json.loads((tmp / f"builtin_sub_{slug}.json").read_text())
    assert d.get("code") == 0, (slug, d)
PY
[ $? = 0 ] || { echo "builtin subscribe response not ok"; exit 1; }

rc=0
echo
echo "########## admin suite ##########"
python3 scripts/e2e.py || rc=1
echo
echo "########## C-side (fan) suite ##########"
python3 scripts/e2e_c.py || rc=1

echo
echo "########## graceful shutdown + leak gate ##########"
# 优雅停机后扫服务日志：SafeAllocator 会在停机时逐条打印未释放分配（带分配栈），
# `panic` 说明进程异常中止。这一类缺陷编译与单测都拦不住——单测里请求 arena 与
# store 分配器同为 std.testing.allocator，分配器不匹配抓不到（曾因此漏掉 631 条
# 运行期泄漏，靠手工冒烟才发现）。这个门禁就是那次手工流程的固化。
gate_rc=0
if [ -n "$SRV_PID" ]; then
  kill -TERM "$SRV_PID" 2>/dev/null
  for _ in $(seq 1 20); do
    kill -0 "$SRV_PID" 2>/dev/null || break
    sleep 1
  done
  if kill -0 "$SRV_PID" 2>/dev/null; then
    echo "shutdown gate FAILED — server still running 20s after SIGTERM"
    shutdown_stat=""
    kill -9 "$SRV_PID" 2>/dev/null
    gate_rc=1
  fi
  wait "$SRV_PID" 2>/dev/null
  SRV_PID=""
fi
# panic 与泄漏一律判失败。原先为 zigmodu ≤ v0.15.47 的 SecurityModule.base64UrlDecode
# 泄漏留过一段豁免；该 bug 已在上游修复（v0.33.0 的两处 `errdefer allocator.free(decoded)`
# 已在本地检出的源码里确认），故豁免已删除——门禁恢复严格。
if grep -qi "panic" "$SRV_LOG" 2>/dev/null; then
  echo "shutdown gate FAILED — panic in server log:"
  grep -ni "panic" "$SRV_LOG" | head -10
  gate_rc=1
fi
if grep -qi "leaked" "$SRV_LOG" 2>/dev/null; then
  echo "shutdown gate FAILED — leaked allocations in server log:"
  grep -ni "leaked" "$SRV_LOG" | head -10
  gate_rc=1
else
  echo "shutdown gate OK — no leaked allocations, no panic (log: $SRV_LOG)"
fi
[ "$gate_rc" -ne 0 ] && rc=1

echo
if [ "$rc" -eq 0 ]; then
  echo "E2E OK — all suites passed"
else
  echo "E2E FAILED — see output above (server log: $SRV_LOG)"
fi
exit "$rc"
