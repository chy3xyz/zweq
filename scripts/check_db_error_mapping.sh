#!/usr/bin/env bash
# 回归闸门：DB 错误分类必须**真的**生效。
#
# 背景：handler 侧的四分类改判上线后曾静默失效——各 service 一律
# catch error.Unexpected，容量类错误在进 handler 之前就被抹平，池饱和时
# 13/13 个失败请求全是 500 且计入 bug。单测抓不到这类「链路中间层丢信息」的
# 回归，所以这里起一个真进程做端到端断言。
#
# 做法：池只有 1 条连接、等待上限 1ms（ZENT_POOL_MAX=1 / ZENT_POOL_MAX_WAIT_MS=1），
# 并发 N 个 **正确凭据的登录**（POST /api/v1/auth/login）——登录在请求级 DB lease
# 持有期间做慢 password 哈希，必然让其余请求排队超时（不依赖线程调度时序；
# smp_allocator 下同样稳定复现）。断言：
#   1) 出现 503（容量类被正确分类），且每个 503 都带 Retry-After；
#   2) /metrics 的 zweq_db_errors_total{class="capacity"} 增长；
#   3) class="bug" 不因这批请求增长（被抹成 Unexpected 就会涨）；
#   4) 不出现 401（DB 故障不得被伪装成「邮箱或密码错误」——服务层曾 catch 后 return InvalidCredentials）。
#
# 用法：./scripts/check_db_error_mapping.sh
#       ZWEQ_CHECK_PG_CONNINFO="host=127.0.0.1 dbname=zweq_e2e" ./scripts/check_db_error_mapping.sh
# 覆盖变量：ZWEQ_CHECK_DB / ZWEQ_CHECK_PG_CONNINFO / ZWEQ_CHECK_PORT / ZWEQ_CHECK_CONCURRENCY
set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

DB=${ZWEQ_CHECK_DB:-/tmp/zweq_dberr_check.db}
PORT=${ZWEQ_CHECK_PORT:-8491}
N=${ZWEQ_CHECK_CONCURRENCY:-15}
BASE="http://127.0.0.1:${PORT}"
OUT=$(mktemp -d)
SRV_PID=""
PG_CONNINFO=${ZWEQ_CHECK_PG_CONNINFO:-}

cleanup() {
  [ -n "$SRV_PID" ] && kill "$SRV_PID" 2>/dev/null
  [ -n "$SRV_PID" ] && wait "$SRV_PID" 2>/dev/null
  rm -rf "$OUT"
  # 只清 SQLite 文件；PostgreSQL 模式绝不删库（清 schema 只在启动时、且已被上面的
  # dbname 闸门限制在名字含 e2e 的一次性库上）。
  [ -z "$PG_CONNINFO" ] && rm -f "$DB" "$DB-wal" "$DB-shm"
}
trap cleanup EXIT

echo "== build =="
zig build || exit 1

# ── 数据库选择（与 run_e2e.sh 同款闸门）────────────────────────
# 默认 SQLite。ZWEQ_CHECK_PG_CONNINFO 非空 → 真 PostgreSQL，用于确认容量类
# 错误在 libpq 路径上同样被分成 capacity（而不是 500/bug）。
DB_ENV=()
if [ -n "$PG_CONNINFO" ]; then
  case "$PG_CONNINFO" in
    *dbname=*e2e*) ;;
    *)
      echo "refusing: ZWEQ_CHECK_PG_CONNINFO must name a dbname containing 'e2e' (got: $PG_CONNINFO)" >&2
      exit 2
      ;;
  esac
  command -v psql >/dev/null 2>&1 || { echo "psql not found (needed to reset the PG schema)" >&2; exit 2; }
  psql "$PG_CONNINFO" -v ON_ERROR_STOP=1 -q \
    -c 'drop schema if exists public cascade; create schema public;' || exit 1
  # PostgreSQL = 本仓的「生产形态」，preflight 要求显式密钥；e2e 一次性值。
  DB_ENV=(
    ZWEQ_DB_DRIVER=postgres
    ZWEQ_PG_CONNINFO="$PG_CONNINFO"
    ZWEQ_JWT_SECRET="${ZWEQ_E2E_PG_JWT_SECRET:-zweq-e2e-only-jwt-secret-0123456789}"
    ZWEQ_CORS_ORIGINS="http://127.0.0.1:${PORT}"
  )
else
  DB_ENV=(ZWEQ_SQLITE_PATH="$DB")
  rm -f "$DB" "$DB-wal" "$DB-shm"
fi

echo "== start server (port $PORT, pool max=1 wait=1ms) =="
env "${DB_ENV[@]}" ZWEQ_HTTP_PORT="$PORT" \
  ZENT_POOL_MAX=1 ZENT_POOL_MAX_WAIT_MS=1 \
  ./zig-out/bin/zweq >"$OUT/srv.log" 2>&1 &
SRV_PID=$!

for _ in $(seq 1 60); do
  curl -fsS -o /dev/null "$BASE/health/live" 2>/dev/null && break
  sleep 0.5
done
if ! curl -fsS -o /dev/null "$BASE/health/live" 2>/dev/null; then
  echo "FAIL: 服务没起来" >&2
  tail -20 "$OUT/srv.log" >&2
  exit 1
fi

# 取 zweq_db_errors_total{class="<name>"} 的值（没有该行则留空，调用方兜 0）。
metric() {
  curl -s --max-time 5 "$BASE/metrics" |
    grep "^zweq_db_errors_total{class=\"$1\"} " |
    awk '{print $2}' | head -1
}

bug_before=$(metric bug)
: "${bug_before:=0}"

# 登录 burst 需要真实账号（正确凭据才会走到慢哈希；不存在的账号秒回 401）。
GATE_EMAIL="dberr-gate@e2e.test"
GATE_PASS="Gateloadtest-pass-123"
if ! env "${DB_ENV[@]}" ./zig-out/bin/zweq-admin create-admin --email "$GATE_EMAIL" \
     --password "$GATE_PASS" --name Gate >"$OUT/admin.log" 2>&1; then
  echo "FAIL: create-admin 失败" >&2; tail -5 "$OUT/admin.log" >&2; exit 1
fi
# 登录入口有 per-IP 限流 20/60s（fail-closed 会回 429），N 上限压到 20 以内。
if [ "$N" -gt 20 ]; then N=20; fi
echo "== burst: $N parallel POST /api/v1/auth/login（正确凭据；慢哈希 + 请求级 lease）=="
BODY="{\"email\":\"$GATE_EMAIL\",\"password\":\"$GATE_PASS\"}"
pids=""
for _ in $(seq 1 "$N"); do
  curl -s -o /dev/null -D - -w 'status=%{http_code}\n' -X POST \
    "$BASE/api/v1/auth/login" -H 'Content-Type: application/json' -d "$BODY" >>"$OUT/burst.txt" 2>&1 &
  pids="$pids $!"
done
for p in $pids; do wait "$p" 2>/dev/null || true; done

n503=$(grep -c 'status=503' "$OUT/burst.txt" || true)
n_retry=$(grep -ci 'retry-after' "$OUT/burst.txt" || true)
n401=$(grep -c 'status=401' "$OUT/burst.txt" || true)
cap=$(metric capacity)
bug_after=$(metric bug)
: "${cap:=0}" "${bug_after:=0}"

echo "   503=$n503  Retry-After=$n_retry  401=$n401  capacity=$cap  bug: $bug_before -> $bug_after"
grep -o 'status=[0-9]*' "$OUT/burst.txt" | sort | uniq -c | sed 's/^/   /'

fail=0
[ "$n503" -gt 0 ] || { echo "FAIL: 没有 503 —— 容量类没被判出来（检查服务层是否又把错误抹成 Unexpected）" >&2; fail=1; }
[ "$n_retry" -ge "$n503" ] || { echo "FAIL: 有 503 缺 Retry-After" >&2; fail=1; }
[ "$cap" -gt 0 ] || { echo "FAIL: capacity 计数没涨" >&2; fail=1; }
[ "$bug_after" -eq "$bug_before" ] || { echo "FAIL: bug 计数 $bug_before -> $bug_after（错误被抹平了）" >&2; fail=1; }
[ "$n401" -eq 0 ] || { echo "FAIL: 出现 $n401 个 401 —— DB 故障被伪装成「邮箱或密码错误」" >&2; fail=1; }

if [ "$fail" -eq 0 ]; then
  echo "OK — DB 错误分类端到端生效（503 + Retry-After + capacity 计数）"
fi
exit "$fail"
