#!/usr/bin/env python3
"""混沌门禁：注入数据库故障，断言**错误分类与恢复**都正确（零阈值、确定性）。

它回答的是单测和 e2e 都回答不了的两个问题：

1. 数据库连接在请求中途被掐断时，服务端回的是 503/409（可重试）还是 500？
   500 意味着错误被抹成「服务器缺陷」，客户端会放弃重试、告警会指向我们。
2. 故障消失后能否自愈（连接池把死连接换掉、下一次请求 200）。

断言（任何一条不满足即非零退出）：
  - 全程没有任何 5xx；
  - 出现 503 时响应带 Retry-After；
  - /metrics 的 zweq_db_errors_total{class="bug"} 不增长；
  - 故障注入结束后，连续请求全部 200；
  - SIGTERM 停机后日志里没有 leaked / panic。

两种注入方式：
  --mode pg      真 PostgreSQL：周期性 pg_terminate_backend 掐掉应用连接
  --mode pool    连接池饥饿：ZENT_POOL_MAX=1 + 等待 0ms，请求必然排队超时
  --mode redis   Redis 故障：起本机 redis-server（--redis-bin，默认 PATH 上的 redis-server）→ 运行中
                 杀掉 → 重启。断言：fail-open 路由（shop 限流）继续 200 且日志有 warn；
                 fail-closed 入口（auth 登录）429 且日志有 err；全程无 5xx；bug 分类不涨；
                 重启 Redis 后自愈 200；停机无泄漏。（含子断言：启动时 Redis 不可达 → fail-fast 非零退出）
  --mode disk    上传磁盘不可写：跑基线 200 → chmod 0555 上传目录 → 上传应 503 + Retry-After、
                 不记入 DB bug 分类、zweq_storage_errors_total{op="upload"} 增长、日志有存储写入失败；
                 恢复 0755 后上传自愈 200；停机无泄漏。
  --mode wechat  微信外呼故障：ZWEQ_WECHAT_API_BASE 把 api.weixin.qq.com 重写到本机 mock →
                 停掉 mock（连接被拒）应 503 + Retry-After；errcode 45009 应 502；坏 JSON 应 502；
                 zweq_wechat_errors_total{class=transport|api|decode} 增长；bug 不涨；恢复 ok 后 200。

用法：
  python3 scripts/chaos_test.py --mode pool
  python3 scripts/chaos_test.py --mode redis
  python3 scripts/chaos_test.py --mode disk
  python3 scripts/chaos_test.py --mode wechat
  ZWEQ_CHAOS_PG_CONNINFO="host=127.0.0.1 port=5432 dbname=zweq_e2e" python3 scripts/chaos_test.py --mode pg
"""

from __future__ import annotations

import argparse
import asyncio
import http.client
import json
import http.server
import os
import re
import shutil
import socket
import signal
import subprocess
import sys
import tempfile
import threading
import time
from collections import Counter

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import load_test as lt  # noqa: E402

USER_PATH = "/api/v1/users?page=1&page_size=10"
EMAIL = "chaos@e2e.test"
PASSWORD = "chaos-secret-123"


def log(msg: str) -> None:
    print(msg, flush=True)


def reset_pg(conninfo: str) -> None:
    subprocess.run(
        ["psql", conninfo, "-v", "ON_ERROR_STOP=1", "-q", "-c",
         "drop schema if exists public cascade; create schema public;"],
        check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )


def kill_pg_backends(conninfo: str) -> int:
    sql = ("select count(pg_terminate_backend(pid)) from pg_stat_activity "
           "where datname = current_database() and pid <> pg_backend_pid() "
           "and usename = current_user")
    out = subprocess.run(["psql", conninfo, "-tAqc", sql], capture_output=True, text=True)
    return int((out.stdout or "0").strip() or 0)


def wait_health(port: int, timeout: float = 30.0) -> bool:
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            c = http.client.HTTPConnection("127.0.0.1", port, timeout=2)
            c.request("GET", "/health/live")
            ok = c.getresponse().status == 200
            c.close()
            if ok:
                return True
        except Exception:
            pass
        time.sleep(0.2)
    return False


def login(port: int) -> str:
    body = '{"email":"%s","password":"%s"}' % (EMAIL, PASSWORD)
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    c.request("POST", "/api/v1/auth/login", body=body, headers={"Content-Type": "application/json"})
    payload = c.getresponse().read().decode()
    c.close()
    import json

    return json.loads(payload)["data"]["token"]


def get(port: int, path: str, token: str | None = None) -> tuple[int, dict[str, str]]:
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    headers = {"Authorization": "Bearer " + token} if token else {}
    c.request("GET", path, headers=headers)
    resp = c.getresponse()
    status = resp.status
    hdrs = {k.lower(): v for k, v in resp.getheaders()}
    resp.read()
    c.close()
    return status, hdrs


def metric_total(base: str, name: str) -> float:
    return lt.scrape_metrics(base).get(name, 0.0)


def post_json_full(port: int, path: str, token: str, body: str, method: str = "POST") -> tuple[int, dict[str, str], str]:
    """JSON 请求 → (status, lowercase headers, body text)。"""
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    c.request(method, path, body=body, headers={
        "Content-Type": "application/json", "Authorization": "Bearer " + token})
    resp = c.getresponse()
    st = resp.status
    hd = {k.lower(): v for k, v in resp.getheaders()}
    text = resp.read().decode(errors="replace")
    c.close()
    return st, hd, text


class WechatMock:
    """--mode wechat 用的本机假微信 API（ZWEQ_WECHAT_API_BASE 把 api.weixin.qq.com 重写到这里）。

    mode: ok → errcode 0；api_error → errcode 45009；bad_json → 非 JSON。
    stop() 关掉监听 → 下一次请求连接被拒（传输层故障）。
    """

    def __init__(self) -> None:
        self.mode = "ok"
        self.token_calls = 0
        self.template_calls = 0
        self.port = 0
        self._server = None
        self._thread = None

    def start(self, port: int = 0) -> int:
        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_a) -> None:
                pass

            def _send(self, body: bytes) -> None:
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self) -> None:
                if self.path.startswith("/cgi-bin/token"):
                    outer.token_calls += 1
                    self._send(b'{"access_token":"CHAOS_TOKEN","expires_in":7200}')
                    return
                self.send_response(404)
                self.end_headers()

            def do_POST(self) -> None:
                n = int(self.headers.get("Content-Length", "0") or 0)
                self.rfile.read(n)
                if self.path.startswith("/cgi-bin/message/template/send"):
                    outer.template_calls += 1
                    if outer.mode == "api_error":
                        self._send(b'{"errcode":45009,"errmsg":"api freq out of limit"}')
                    elif outer.mode == "bad_json":
                        self._send(b"not-json-at-all")
                    else:
                        self._send(b'{"errcode":0,"errmsg":"ok","msgid":1}')
                    return
                self.send_response(404)
                self.end_headers()

        class Server(http.server.ThreadingHTTPServer):
            allow_reuse_address = True
            daemon_threads = True

        self._server = Server(("127.0.0.1", port), Handler)
        self.port = self._server.server_address[1]
        self._thread = threading.Thread(target=self._server.serve_forever, daemon=True)
        self._thread.start()
        return self.port

    def stop(self) -> None:
        if self._server is not None:
            self._server.shutdown()
            self._server.server_close()
            self._server = None
            self._thread = None


SHOP_PATH = "/api/v1/shop/categories"


def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def redis_ping(port: int, timeout: float = 0.5) -> bool:
    """最小 RESP PING（不依赖 redis-cli；chaos 只用来确认端口是否活着）。"""
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=timeout) as s:
            s.sendall(b"*1\r\n$4\r\nPING\r\n")
            return s.recv(64).startswith(b"+PONG")
    except OSError:
        return False


def start_redis(redis_bin: str, port: int, log_path: str) -> subprocess.Popen:
    fh = open(log_path, "ab")
    return subprocess.Popen(
        [redis_bin, "--port", str(port), "--bind", "127.0.0.1",
         "--save", "", "--appendonly", "no"],
        stdout=fh, stderr=subprocess.STDOUT)


def wait_redis(port: int, timeout: float = 10.0) -> bool:
    deadline = time.time() + timeout
    while time.time() < deadline:
        if redis_ping(port):
            return True
        time.sleep(0.1)
    return False


def post_login(port: int) -> int:
    body = '{"email":"%s","password":"%s"}' % (EMAIL, PASSWORD)
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    c.request("POST", "/api/v1/auth/login", body=body, headers={"Content-Type": "application/json"})
    resp = c.getresponse()
    status = resp.status
    resp.read()
    c.close()
    return status


def post_json(port: int, path: str, token: str, body: str) -> int:
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    c.request("POST", path, body=body, headers={
        "Content-Type": "application/json", "Authorization": "Bearer " + token})
    resp = c.getresponse()
    status = resp.status
    resp.read()
    c.close()
    return status


def stop_proc(proc: subprocess.Popen | None) -> None:
    if proc is not None and proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait(timeout=5)


def main() -> int:
    ap = argparse.ArgumentParser(description="zweq 混沌门禁")
    ap.add_argument("--mode", choices=["pool", "pg", "redis", "disk", "wechat"], default="pool")
    ap.add_argument("--port", type=int, default=8493)
    ap.add_argument("--conc", type=int, default=4, help="混沌期间的并发（Debug 构建别开太大）")
    ap.add_argument("--seconds", type=float, default=6.0)
    ap.add_argument("--bin", default="./zig-out/bin/zweq")
    ap.add_argument("--admin-bin", default="./zig-out/bin/zweq-admin")
    ap.add_argument("--no-build", action="store_true")
    ap.add_argument("--redis-port", type=int, default=0, help="--mode redis 用的 Redis 端口（0 = 自动挑空闲端口）")
    ap.add_argument("--redis-bin", default="redis-server", help="--mode redis 需要本机 redis-server（brew install redis）")
    args = ap.parse_args()

    pg_conninfo = os.environ.get("ZWEQ_CHAOS_PG_CONNINFO", "")
    if args.mode == "pg" and not pg_conninfo:
        log("FAIL: --mode pg 需要 ZWEQ_CHAOS_PG_CONNINFO")
        return 2
    if args.mode == "pg":
        m = re.search(r"dbname=(\S+)", pg_conninfo)
        if not m or "e2e" not in m.group(1):
            log(f"FAIL: PG 库名必须含 'e2e'（会 drop schema），收到 {pg_conninfo!r}")
            return 2

    redis_bin = ""
    if args.mode == "redis":
        redis_bin = shutil.which(args.redis_bin) or ""
        if not redis_bin:
            log(f"FAIL: --mode redis 需要本机 redis-server（brew install redis；或 --redis-bin 指定路径），找不到 {args.redis_bin!r}")
            return 2

    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    if not args.no_build:
        log("== build ==")
        subprocess.run(["zig", "build"], cwd=root, check=True)

    tmp = tempfile.mkdtemp(prefix="zweq_chaos_")
    db = os.path.join(tmp, "chaos.db")
    log_file = os.path.join(tmp, "srv.log")
    env = dict(os.environ)
    env.pop("ZWEQ_DB_DRIVER", None)
    env.pop("ZWEQ_PG_CONNINFO", None)
    for _k in list(env):
        if _k.startswith("ZWEQ_REDIS_"):
            env.pop(_k, None)
    redis_proc: subprocess.Popen | None = None
    redis_port = 0
    upload_dir = ""
    wx: WechatMock | None = None

    if args.mode == "pg":
        reset_pg(pg_conninfo)
        env.update({
            "ZWEQ_DB_DRIVER": "postgres",
            "ZWEQ_PG_CONNINFO": pg_conninfo,
            # postgres 在本仓属「生产形态」：preflight 要显式密钥。
            "ZWEQ_JWT_SECRET": "zweq-chaos-only-jwt-secret-0123456789",
            "ZWEQ_CORS_ORIGINS": f"http://127.0.0.1:{args.port}",
        })
        log(f"== chaos mode: postgres ({pg_conninfo}) ==")
    elif args.mode == "redis":
        redis_port = args.redis_port or free_port()
        redis_proc = start_redis(redis_bin, redis_port, os.path.join(tmp, "redis.log"))
        if not wait_redis(redis_port):
            log("FAIL: 本机 redis-server 没起来（端口 %d）" % redis_port)
            return 1
        env.update({
            "ZWEQ_SQLITE_PATH": db,
            "ZWEQ_REDIS_ENABLE": "1",
            "ZWEQ_REDIS_HOST": "127.0.0.1",
            "ZWEQ_REDIS_PORT": str(redis_port),
        })
        log(f"== chaos mode: redis outage (sqlite {db}, redis 127.0.0.1:{redis_port}) ==")
    elif args.mode == "disk":
        upload_dir = os.path.join(tmp, "uploads")
        os.makedirs(upload_dir, exist_ok=True)
        env["ZWEQ_SQLITE_PATH"] = db
        env["ZWEQ_UPLOAD_DIR"] = upload_dir
        log(f"== chaos mode: upload disk unwritable (sqlite {db}, uploads {upload_dir}) ==")
    elif args.mode == "wechat":
        wx = WechatMock()
        wx_port = wx.start()
        env["ZWEQ_SQLITE_PATH"] = db
        env["ZWEQ_WECHAT_API_BASE"] = f"http://127.0.0.1:{wx_port}"
        log(f"== chaos mode: wechat outbound failure (sqlite {db}, mock 127.0.0.1:{wx_port}) ==")
    else:
        env["ZWEQ_SQLITE_PATH"] = db
        # 池饥饿：1 条连接 + 1ms 等待上限（0 在 zent 里是「无上限」，别用）。
        env["ZENT_POOL_MAX"] = "1"
        env["ZENT_POOL_MAX_WAIT_MS"] = "1"
        # user 凭证缓存命中时 tokenVersionGuard 不查库 → 池饥饿可能一个 503 都不出；
        # 本模式要验证「DB 容量类错误 → 503」，故关掉缓存让每个请求都触库。
        env["ZWEQ_USER_CACHE"] = "0"
        log(f"== chaos mode: pool starvation (sqlite {db}, pool=1, wait=1ms) ==")

    # 首次启动把所有表迁移出来（zweq-admin 只迁 5 组）。
    env["ZWEQ_HTTP_PORT"] = str(args.port)
    boot = subprocess.Popen([args.bin], cwd=root, env=env,
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if not wait_health(args.port):
        boot.terminate()
        stop_proc(redis_proc)
        log("FAIL: 首次启动没就绪")
        return 1
    boot.send_signal(signal.SIGTERM)
    boot.wait(timeout=30)

    subprocess.run([args.admin_bin, "create-admin", "--email", EMAIL, "--password", PASSWORD,
                    "--name", "Chaos"], cwd=root, env=env,
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    logf = open(log_file, "w")
    srv = subprocess.Popen([args.bin], cwd=root, env=env, stdout=logf, stderr=subprocess.STDOUT)
    base = f"http://127.0.0.1:{args.port}"
    failures: list[str] = []
    try:
        if not wait_health(args.port):
            log("FAIL: 服务没起来")
            logf.flush()
            print(open(log_file).read()[-2000:])
            return 1

        token = login(args.port)
        status, _ = get(args.port, USER_PATH, token)
        if status != 200:
            failures.append(f"基线请求没 200（{status}）")

        bug_before = metric_total(base, 'zweq_db_errors_total{class="bug"}')
        if args.mode == "redis":
            # 降级语义用两条真实路径验证：shop 公共路由（per-IP 限流 fail-open）
            # 与 auth 登录（fail-closed → 429）。两条都经过 Redis 固定窗口。
            st_sub = post_json(args.port, "/api/v1/apps/shop/subscribe", token, '{"plan_code":"legacy"}')
            if st_sub != 200:
                failures.append(f"订阅 shop 失败（{st_sub}），无法验证 fail-open 路由")
            # 子断言：Redis 不可达时启动 fail-fast（exit 非 0）——不带着「限流失效」上线。
            bad_env = dict(env)
            bad_env["ZWEQ_REDIS_PORT"] = str(free_port())
            bad_env["ZWEQ_HTTP_PORT"] = str(free_port())
            bad_env["ZWEQ_SQLITE_PATH"] = os.path.join(tmp, "bootfail.db")
            try:
                bad = subprocess.run([args.bin], cwd=root, env=bad_env,
                                     stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=20)
                if bad.returncode == 0:
                    failures.append("Redis 不可达时启动没有失败（应 fail-fast 退出非 0）")
                log(f"   boot with unavailable redis → exit {bad.returncode}（fail-fast）")
            except subprocess.TimeoutExpired:
                failures.append("Redis 不可达时启动未退出（应 fail-fast）")
            rej_before = metric_total(base, "zweq_rate_limit_rejections_total")
            be_open_before = metric_total(base, 'zweq_rate_limit_backend_errors_total{policy="open"}')
            be_closed_before = metric_total(base, 'zweq_rate_limit_backend_errors_total{policy="closed"}')

            log("== phase 1: 基线（shop 200 + Redis 计数键）==")
            base_shop = Counter(get(args.port, SHOP_PATH, token)[0] for _ in range(3))
            if set(base_shop) != {200}:
                failures.append(f"基线 shop 非全 200：{dict(base_shop)}")
            if not redis_ping(redis_port):
                failures.append("基线期 Redis 不可达（注入前置条件不成立）")
            log(f"   shop={dict(base_shop)}  redis=PONG")

            log("== phase 2: 注入故障：运行中杀掉 Redis ==")
            stop_proc(redis_proc)
            if wait_redis(redis_port, 1.0):
                failures.append("Redis 没有真的停掉（注入无效）")
            st_open = Counter(get(args.port, SHOP_PATH, token)[0] for _ in range(3))
            st_closed = Counter(post_login(args.port) for _ in range(2))
            st_health, _ = get(args.port, "/health/live")
            log(f"   fail-open(shop)={dict(st_open)}  fail-closed(login)={dict(st_closed)}  health={st_health}")
            if set(st_open) != {200}:
                failures.append(f"fail-open 路径异常（Redis 故障期 shop 应继续 200）：{dict(st_open)}")
            if st_closed != Counter({429: 2}):
                failures.append(f"fail-closed 路径异常（Redis 故障期 auth 应为 2×429，不得 5xx）：{dict(st_closed)}")
            five_xx = {st: c for st, c in (st_open + st_closed).items() if st >= 500}
            if five_xx:
                failures.append(f"Redis 故障期出现 5xx：{five_xx}（Redis 故障被当成服务器缺陷）")
            rej_after = metric_total(base, "zweq_rate_limit_rejections_total")
            if rej_after < rej_before + 2:
                failures.append(f"fail-closed 拒绝未计入 rate_limit_rejections_total（{rej_before} -> {rej_after}）")
            be_open = metric_total(base, 'zweq_rate_limit_backend_errors_total{policy="open"}')
            be_closed = metric_total(base, 'zweq_rate_limit_backend_errors_total{policy="closed"}')
            if be_open - be_open_before < 3:
                failures.append(f"fail-open 后端错误计数增长不足（{be_open_before} -> {be_open}，期望 +3）")
            if be_closed - be_closed_before < 2:
                failures.append(f"fail-closed 后端错误计数增长不足（{be_closed_before} -> {be_closed}，期望 +2）")
            log(f"   backend_errors: open +{be_open - be_open_before:.0f}  closed +{be_closed - be_closed_before:.0f}")
            bug_after = metric_total(base, 'zweq_db_errors_total{class="bug"}')
            if bug_after > bug_before:
                failures.append(f"bug 分类增长 {bug_before} -> {bug_after}（Redis 故障被记成缺陷）")
            time.sleep(0.2)
            logf.flush()
            text = open(log_file, "r", errors="replace").read()
            if "[rate_limit] redis 错误，按 fail-open 策略放行" not in text:
                failures.append("日志缺少 fail-open 降级 warn（降级路径未被触发）")
            if "[rate_limit] redis 错误，按 fail-closed 策略拒绝" not in text:
                failures.append("日志缺少 fail-closed 拒绝 err")

            log("== phase 3: 恢复（重启 Redis）==")
            redis_proc = start_redis(redis_bin, redis_port, os.path.join(tmp, "redis.log"))
            if not wait_redis(redis_port):
                failures.append("Redis 重启失败")
            else:
                ok_shop = Counter(get(args.port, SHOP_PATH, token)[0] for _ in range(5))
                ok_login = Counter(post_login(args.port) for _ in range(2))
                if set(ok_shop) != {200} or set(ok_login) != {200}:
                    failures.append(f"故障解除后未自愈：shop={dict(ok_shop)} login={dict(ok_login)}")
                else:
                    log("   shop 5/5=200  login 2/2=200（自愈）")
        elif args.mode == "disk":
            # 用「上传目录只读」模拟磁盘不可写（EACCES；ENOSPC 走同一存储错误分支）。
            upload_before = metric_total(base, 'zweq_storage_errors_total{op="upload"}')

            def upload(name: str) -> tuple[int, dict[str, str]]:
                c = http.client.HTTPConnection("127.0.0.1", args.port, timeout=10)
                c.request("POST", "/api/v1/files", body=b"hello disk chaos", headers={
                    "Authorization": "Bearer " + token, "X-File-Name": name,
                    "Content-Type": "text/plain"})
                r = c.getresponse()
                st = r.status
                hd = {k.lower(): v for k, v in r.getheaders()}
                r.read()
                c.close()
                return st, hd

            log("== phase 1: 基线（上传 200）==")
            st1, _hd1 = upload("chaos-hello.txt")
            if st1 != 200:
                failures.append(f"基线上传不是 200（{st1}）")
            log(f"   upload={st1}")

            log("== phase 2: 注入故障：uploads 目录 chmod 0555 ==")
            os.chmod(upload_dir, 0o555)
            st2, hd2 = upload("chaos-readonly-1.txt")
            st3, _hd3 = upload("chaos-readonly-2.txt")
            log(f"   upload(read-only)={st2}/{st3}  Retry-After={hd2.get('retry-after')!r}")
            if st2 != 503 or st3 != 503:
                failures.append(f"磁盘不可写时上传应回 503（容量类），实际 {st2}/{st3}")
            elif hd2.get("retry-after") != "1":
                failures.append(f"503 缺 Retry-After: 1（实际 {hd2.get('retry-after')!r}）")
            bug_after = metric_total(base, 'zweq_db_errors_total{class="bug"}')
            if bug_after > bug_before:
                failures.append(f"磁盘写入失败被记入 DB bug 分类（{bug_before} -> {bug_after}）")
            upload_after = metric_total(base, 'zweq_storage_errors_total{op="upload"}')
            if upload_after - upload_before < 2:
                failures.append(f"zweq_storage_errors_total 未增长（{upload_before} -> {upload_after}）")
            log(f"   storage_errors +{upload_after - upload_before:.0f}  bug {bug_before:.0f} -> {bug_after:.0f}")
            time.sleep(0.2)
            logf.flush()
            text = open(log_file, "r", errors="replace").read()
            if "存储写入失败" not in text:
                failures.append("日志缺少 [file] 存储写入失败告警")

            log("== phase 3: 恢复（chmod 0755）==")
            os.chmod(upload_dir, 0o755)
            ok_up = Counter(upload(f"chaos-after-{i}.txt")[0] for i in range(3))
            if set(ok_up) != {200}:
                failures.append(f"恢复可写后上传仍失败：{dict(ok_up)}")
            else:
                log("   3/3 恢复为 200")
        elif args.mode == "wechat":
            bug_before = metric_total(base, 'zweq_db_errors_total{class="bug"}')
            st, _hd, payload = post_json_full(args.port, "/api/v1/accounts", token,
                                               '{"name":"chaos-wechat","kind":"wechat"}')
            try:
                acct = (json.loads(payload).get("data") or {}).get("id")
            except Exception:
                acct = None
            if st != 200 or not acct:
                failures.append(f"创建 wechat 账号失败：{st} {payload[:200]}")
            else:
                st, _hd, payload = post_json_full(
                    args.port, f"/api/v1/accounts/{acct}/wechat", token,
                    '{"appid":"wx_chaos","token":"chaos_wx_token","secret":"chaos_secret",' +
                    '"encoding_aes_key":"","verified":false}', method="PUT")
                if st != 200:
                    failures.append(f"保存 wechat 配置失败：{st} {payload[:200]}")

            tpl_body = ('{"account_id":%s,"openid":"o_chaos","template_id":"TPL_CHAOS",'
                        '"data":[{"key":"first","value":"x","color":""}]}') % acct
            tpl_path = "/api/v1/messages/template"

            def send_tpl() -> tuple[int, dict[str, str], str]:
                return post_json_full(args.port, tpl_path, token, tpl_body)

            classes = ("transport", "http_status", "decode", "api", "other")
            before = {c: metric_total(base, f'zweq_wechat_errors_total{{class="{c}"}}') for c in classes}

            log("== phase 1: 基线（mock 微信 API ok）==")
            st1, _hd1, p1 = send_tpl()
            if st1 != 200:
                failures.append(f"基线 messages/template 不是 200（{st1} {p1[:200]}）")
            log(f"   template={st1}")

            log("== phase 2: 注入故障：停掉 mock 微信 API（连接被拒）==")
            wx.stop()
            st2, hd2, p2 = send_tpl()
            st3, _hd3, _p3 = send_tpl()
            log(f"   template(transport)={st2}/{st3}  Retry-After={hd2.get('retry-after')!r}")
            if st2 != 503 or st3 != 503:
                failures.append(f"微信不可达时发送模板应回 503（可重试），实际 {st2}/{st3} {p2[:200]}")
            elif hd2.get("retry-after") != "1":
                failures.append(f"503 缺 Retry-After: 1（实际 {hd2.get('retry-after')!r}）")

            log("== phase 3: 注入故障：mock 返回微信 errcode 45009（业务错误）==")
            wx.start(wx.port)
            wx.mode = "api_error"
            st4, _hd4, p4 = send_tpl()
            log(f"   template(api_error)={st4}")
            if st4 != 502:
                failures.append(f"微信 errcode 业务错误应回 502，实际 {st4} {p4[:200]}")

            log("== phase 4: 注入故障：mock 返回非 JSON（解码失败）==")
            wx.mode = "bad_json"
            st5, _hd5, p5 = send_tpl()
            log(f"   template(bad_json)={st5}")
            if st5 != 502:
                failures.append(f"微信响应解码失败应回 502，实际 {st5} {p5[:200]}")

            log("== phase 5: 恢复（mock 回到 ok）==")
            wx.mode = "ok"
            st6, _hd6, p6 = send_tpl()
            if st6 != 200:
                failures.append(f"mock 恢复 ok 后未自愈：{st6} {p6[:200]}")
            else:
                log("   恢复 200")

            after = {c: metric_total(base, f'zweq_wechat_errors_total{{class="{c}"}}') for c in classes}
            log("   wechat_errors: " + ", ".join(f"{c} +{after[c] - before[c]:.0f}" for c in classes))
            if after["transport"] - before["transport"] < 2:
                failures.append(f"transport 分类计数增长不足：+{after['transport'] - before['transport']:.0f}")
            if after["api"] - before["api"] < 1:
                failures.append(f"api 分类计数增长不足：+{after['api'] - before['api']:.0f}")
            if after["decode"] - before["decode"] < 1:
                failures.append(f"decode 分类计数增长不足：+{after['decode'] - before['decode']:.0f}")
            bug_after = metric_total(base, 'zweq_db_errors_total{class="bug"}')
            if bug_after > bug_before:
                failures.append(f"微信外呼故障被记入 DB bug 分类（{bug_before} -> {bug_after}）")
            time.sleep(0.2)
            logf.flush()
            text = open(log_file, "r", errors="replace").read()
            for needle in ("class=transport", "class=api", "class=decode"):
                if needle not in text:
                    failures.append(f"日志缺少 wechat 失败分类 {needle}")
        else:
            bug_before = metric_total(base, 'zweq_db_errors_total{class="bug"}')
            log("== phase 1: 基线负载 ==")
            lat, st1, err1 = asyncio.run(
                lt.run_stage("127.0.0.1", args.port, [USER_PATH], token, 2, 2.0))
            log(f"   {len(lat)} ok / {dict(st1)} / {dict(err1)}")

            log(f"== phase 2: 注入故障 {args.seconds:.0f}s（{args.conc} 并发）==")
            result: dict[str, tuple] = {}

            def load_phase() -> None:
                result["r"] = asyncio.run(
                    lt.run_stage("127.0.0.1", args.port, [USER_PATH], token, args.conc, args.seconds))

            th = threading.Thread(target=load_phase)
            th.start()
            injections = 0
            retry_after_ok = 0
            retry_after_bad = 0
            while th.is_alive():
                time.sleep(0.5)
                if args.mode == "pg":
                    injections += kill_pg_backends(pg_conninfo)
                # 压测进行中就探 503，别等压测结束（那时池已经恢复，抓不到 503）。
                try:
                    st, hdrs = get(args.port, USER_PATH, token)
                except Exception:
                    st, hdrs = 0, {}
                if st == 503:
                    if hdrs.get("retry-after") == "1":
                        retry_after_ok += 1
                    else:
                        retry_after_bad += 1
            th.join()

            lat2, st2, err2 = result["r"]
            log(f"   {len(lat2)} ok / {dict(st2)} / {dict(err2)}  (killed backends: {injections})")

            # ── 断言 ──────────────────────────────────────────────
            all_statuses: Counter = Counter()
            all_statuses.update(st1)
            all_statuses.update(st2)
            # 503 是「可重试」的正确答案，不算 5xx 失败；500/502/504 才算。
            five_xx = {s: c for s, c in all_statuses.items() if s >= 500 and s != 503}
            if five_xx:
                failures.append(f"出现非 503 的 5xx：{five_xx}（错误分类把可重试故障当成了服务器缺陷）")
            if retry_after_bad:
                failures.append(f"{retry_after_bad} 个 503 缺 Retry-After 头")
            elif retry_after_ok:
                log(f"   503 全部带 Retry-After（采样 {retry_after_ok} 次）")
            if args.mode == "pg" and injections == 0:
                failures.append("没有真的掐掉任何连接（注入无效）")
            if args.mode == "pool" and st2.get(503, 0) == 0 and st2.get(429, 0) == 0:
                failures.append(f"池饥饿没有产生任何 503（{dict(st2)}）——注入疑似无效")

            bug_after = metric_total(base, 'zweq_db_errors_total{class="bug"}')
            if bug_after > bug_before:
                failures.append(f"bug 分类增长 {bug_before} -> {bug_after}（故障被记成缺陷）")

            # ── 恢复 ──────────────────────────────────────────────
            log("== phase 3: 恢复 ==")
            time.sleep(1.0)
            bad = [s for s, _ in (get(args.port, USER_PATH, token) for _ in range(20)) if s != 200]
            if bad:
                failures.append(f"故障结束后仍有非 200：{Counter(bad)}")
            else:
                log("   20/20 恢复为 200")


    finally:
        log("== shutdown gate ==")
        srv.send_signal(signal.SIGTERM)
        try:
            srv.wait(timeout=25)
        except subprocess.TimeoutExpired:
            srv.kill()
            failures.append("SIGTERM 后 25s 未退出")
        logf.flush()
        logf.close()
        text = open(log_file, "r", errors="replace").read()
        if re.search(r"leaked", text, re.I):
            failures.append("停机日志出现 leaked（内存泄漏）")
        if re.search(r"panic", text, re.I):
            failures.append("停机日志出现 panic")
        stop_proc(redis_proc)
        if wx is not None:
            wx.stop()
        if upload_dir:
            try:
                os.chmod(upload_dir, 0o755)
            except OSError:
                pass
        shutil.rmtree(tmp, ignore_errors=True)

    if failures:
        log("CHAOS FAILED:")
        for f in failures:
            log("  - " + f)
        return 1
    if args.mode == "redis":
        log("CHAOS OK — Redis 故障期 fail-open 放行 200 / fail-closed 429，无 5xx，bug 不涨，日志有降级告警，重启后自愈，停机无泄漏；不可达启动 fail-fast")
    elif args.mode == "disk":
        log("CHAOS OK — 磁盘不可写时上传 503 + Retry-After（非 500、DB bug 不涨、storage_errors 增长），恢复可写后自愈 200，停机无泄漏")
    elif args.mode == "wechat":
        log("CHAOS OK — 微信不可达 503 + Retry-After、errcode/坏 JSON 502、分类计数增长、bug 不涨、恢复 ok 自愈 200、停机无泄漏")
    else:
        log("CHAOS OK — 故障期间无 5xx，503 带 Retry-After，bug 不涨，故障解除后自愈，停机无泄漏")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
