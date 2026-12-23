#!/usr/bin/env python3
"""多实例分布式限流门禁：两个 zweq 进程共享同一 Redis → 固定窗口跨实例计数。

为什么需要： `docs/multi-instance.md` 承诺 `ZWEQ_REDIS_ENABLE=true` 时限流是
全局的（各实例合计阈值），但此前没有自动化验证——单实例 e2e 即使退化成
进程内限流也照样绿。这里起两个独立实例（各自 SQLite 文件，同一 Redis），
对 auth 登录入口（per-IP 20/60s，fail-closed）打 10+10 次错误登录：
  - 前 20 次跨两个实例都不应 429（不是各算各的 20）；
  - 第 21 次打实例 A → 429；紧接着打实例 B 也 → 429（全局阈值已满）；
  - Redis 中应有该 IP 的固定窗口键（DBSIZE ≥ 1）；
  - 全程无 5xx；两个实例 SIGTERM 后日志无 leaked / panic。

用法：
  python3 scripts/check_distributed_ratelimit.py            # 自动 zig build
  python3 scripts/check_distributed_ratelimit.py --no-build  # CI e2e job
需要本机或 PATH 上有 redis-server（brew install redis / apt-get install redis-server）。
"""

from __future__ import annotations

import argparse
import http.client
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time

BODY = '{"email":"nobody@e2e.test","password":"wrong"}'
LIMIT = 20  # auth per-IP 固定窗口 20/60s（src/wiring_http.zig auth_limiter）


def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def redis_cmd(port: int, *parts: str) -> bytes:
    payload = f"*{len(parts)}\r\n".encode() + b"".join(
        f"${len(p)}\r\n{p}\r\n".encode() for p in parts)
    with socket.create_connection(("127.0.0.1", port), timeout=2) as s:
        s.sendall(payload)
        return s.recv(256)


def wait_redis(port: int, timeout: float = 10.0) -> bool:
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            if redis_cmd(port, "PING").startswith(b"+PONG"):
                return True
        except OSError:
            pass
        time.sleep(0.1)
    return False


def wait_health(port: int, timeout: float = 40.0) -> bool:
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


def login(port: int) -> int:
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    c.request("POST", "/api/v1/auth/login", body=BODY,
              headers={"Content-Type": "application/json"})
    resp = c.getresponse()
    status = resp.status
    resp.read()
    c.close()
    return status


def main() -> int:
    ap = argparse.ArgumentParser(description="zweq 多实例分布式限流门禁")
    ap.add_argument("--bin", default="./zig-out/bin/zweq")
    ap.add_argument("--redis-bin", default="redis-server")
    ap.add_argument("--port-a", type=int, default=8501)
    ap.add_argument("--port-b", type=int, default=8502)
    ap.add_argument("--redis-port", type=int, default=0, help="0 = 自动挑空闲端口")
    ap.add_argument("--no-build", action="store_true")
    args = ap.parse_args()

    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    redis_bin = shutil.which(args.redis_bin) or ""
    if not redis_bin:
        print(f"FAIL: 需要 redis-server（brew install redis / apt-get install redis-server），找不到 {args.redis_bin!r}")
        return 2
    if not args.no_build:
        print("== build ==", flush=True)
        subprocess.run(["zig", "build"], cwd=root, check=True)

    tmp = tempfile.mkdtemp(prefix="zweq_dist_rl_")
    redis_port = args.redis_port or free_port()
    failures: list[str] = []
    procs: list[tuple[str, int, subprocess.Popen, str]] = []
    redis_proc: subprocess.Popen | None = None
    try:
        with open(os.path.join(tmp, "redis.log"), "ab") as rf:
            redis_proc = subprocess.Popen(
                [redis_bin, "--port", str(redis_port), "--bind", "127.0.0.1",
                 "--save", "", "--appendonly", "no"],
                stdout=rf, stderr=subprocess.STDOUT)
        if not wait_redis(redis_port):
            print("FAIL: redis-server 没起来")
            return 1
        print(f"== redis up on 127.0.0.1:{redis_port} ==", flush=True)

        for name, port in (("A", args.port_a), ("B", args.port_b)):
            env = dict(os.environ)
            for k in list(env):
                if k.startswith("ZWEQ_REDIS_"):
                    env.pop(k, None)
            env.pop("ZWEQ_DB_DRIVER", None)
            env.pop("ZWEQ_PG_CONNINFO", None)
            env.update({
                "ZWEQ_SQLITE_PATH": os.path.join(tmp, f"inst_{name}.db"),
                "ZWEQ_HTTP_PORT": str(port),
                "ZWEQ_REDIS_ENABLE": "1",
                "ZWEQ_REDIS_HOST": "127.0.0.1",
                "ZWEQ_REDIS_PORT": str(redis_port),
            })
            log_path = os.path.join(tmp, f"inst_{name}.log")
            lf = open(log_path, "w")
            proc = subprocess.Popen([args.bin], cwd=root, env=env, stdout=lf, stderr=subprocess.STDOUT)
            procs.append((name, port, proc, log_path))

        for name, port, _proc, _log in procs:
            if not wait_health(port):
                failures.append(f"实例 {name}（:{port}）未就绪")
            else:
                print(f"== instance {name} up on :{port} ==", flush=True)
        if failures:
            raise RuntimeError("instances not ready")

        # 前 20 次：10 次打 A + 10 次打 B，跨实例累计同一 IP 的固定窗口。
        first: list[int] = []
        for _ in range(LIMIT // 2):
            first.append(login(args.port_a))
            first.append(login(args.port_b))
        print(f"   前 {LIMIT} 次登录（10×A + 10×B）: {sorted(set(first))}", flush=True)
        if any(s >= 500 for s in first):
            failures.append(f"前 {LIMIT} 次出现 5xx：{first}")
        if 429 in first:
            failures.append(f"第 {LIMIT} 次之前就出现 429（阈值不是跨实例合计 20？）：{first}")

        s_a = login(args.port_a)
        s_b = login(args.port_b)
        print(f"   第 21 次 A → {s_a}；第 22 次 B → {s_b}", flush=True)
        if s_a != 429 or s_b != 429:
            failures.append(f"跨实例固定窗口未生效：第 21 次 A={s_a}（期望 429）、第 22 次 B={s_b}（期望 429）")

        try:
            dbsize = int(redis_cmd(redis_port, "DBSIZE").decode(errors="replace").strip().lstrip(":"))
        except Exception as e:  # noqa: BLE001
            dbsize = -1
            failures.append(f"Redis DBSIZE 读取失败：{e}")
        print(f"   redis DBSIZE={dbsize}", flush=True)
        if dbsize < 1:
            failures.append("Redis 中没有限流键（限流可能仍在进程内 registry）")

        if failures:
            return 1
    finally:
        for name, _port, proc, log_path in procs:
            if proc.poll() is None:
                proc.send_signal(signal.SIGTERM)
                try:
                    proc.wait(timeout=25)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    failures.append(f"实例 {name} SIGTERM 后 25s 未退出")
            try:
                text = open(log_path, "r", errors="replace").read()
            except OSError:
                text = ""
            if "leaked" in text.lower():
                failures.append(f"实例 {name} 停机日志出现 leaked")
            if "panic" in text.lower():
                failures.append(f"实例 {name} 停机日志出现 panic")
            try:
                import re as _re
                if not _re.search(r"\[redis\] connected", text):
                    failures.append(f"实例 {name} 日志没有 [redis] connected（未启用 Redis 后端）")
            except Exception:
                pass
        if redis_proc is not None and redis_proc.poll() is None:
            redis_proc.terminate()
            try:
                redis_proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                redis_proc.kill()
        shutil.rmtree(tmp, ignore_errors=True)

    if failures:
        print("DISTRIBUTED RATE LIMIT FAILED:")
        for f in failures:
            print("  - " + f)
        return 1
    print(f"OK: distributed rate limit — 2 instances share Redis; {LIMIT} requests across A+B pass, #21/#22 both 429, redis key present, clean shutdown")
    return 0


if __name__ == "__main__":
    sys.exit(main())
