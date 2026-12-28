#!/usr/bin/env python3
"""零依赖负载基线：分阶段并发压测 + 延迟分位 + 池/DB 指标增量。

为什么自己写：CI 跑在共享 runner 上，任何"绝对延迟阈值"都会误报；这里只做
**同机对比**（改动前后、SQLite vs PG），并把 /metrics 的增量一起记下来，让
"慢了"能落到具体是池等待、DB 错误还是限流上。

两个必须知道的口径：

1. **只用 Release 构建**。Debug 构建下同一端点实测只有 ~150 rps（DebugAllocator
   的安全检查 + 无优化会主导耗时），ReleaseSmall 是 ~9 000 rps——差 60 倍，
   拿 Debug 数字做基线等于量编译器。
2. **单进程生成器大约 8 000 rps 封顶**（Python 单线程事件循环）。要量服务端
   上限用 --procs N 起多个进程；单进程时两条完全不同的路由（/health/live 与
   数据库查询）会给出同样的 rps 和分位，那就是压到了生成器。

用法：
  zig build -Doptimize=ReleaseSmall --prefix /tmp/zweq-rel
  ZWEQ_TOKEN=$(...) python3 scripts/load_test.py --stages 8:10,32:10 --procs 4

  # 只压无鉴权的健康检查（不触库，用来量纯 HTTP 吞吐上限）
  python3 scripts/load_test.py --no-token --paths /health/live

注意：仓库的 per-IP 限流（auth 20/min、shop 30/min）会把压测打成 429——脚本
把 429 列为 throttled 而不是错误，但**压测请选未挂限流的路由**（默认的
/api/v1/users 就是），否则量到的是限流器不是服务器。
"""

from __future__ import annotations

import argparse
import asyncio
import http.client
import json
import os
import sys
import time
from collections import Counter
from urllib.parse import urlsplit

DEFAULT_PATHS = ["/api/v1/users?page=1&page_size=10"]


def parse_stages(spec: str) -> list[tuple[int, float]]:
    stages = []
    for part in spec.split(","):
        part = part.strip()
        if not part:
            continue
        conc, _, secs = part.partition(":")
        stages.append((int(conc), float(secs or 5)))
    if not stages:
        raise SystemExit("--stages 不能为空，形如 4:5,16:5,48:10")
    return stages


def split_base(base: str) -> tuple[str, int]:
    u = urlsplit(base)
    if u.scheme not in ("http", "https"):
        raise SystemExit(f"--base 需要 http(s)://，收到 {base!r}")
    return u.hostname or "127.0.0.1", u.port or (443 if u.scheme == "https" else 80)


def scrape_metrics(base: str) -> dict[str, float]:
    """把 /metrics 拉平成 {name{labels}: value}，只保留关心的前缀。"""
    host, port = split_base(base)
    keep = ("zent_pool_", "zweq_db_errors_total", "zweq_rate_limit_rejections_total",
            "zweq_rate_limit_backend_errors_total", "zweq_storage_errors_total", "zweq_http_requests_total",
            "zweq_wechat_errors_total")
    out: dict[str, float] = {}
    try:
        conn = http.client.HTTPConnection(host, port, timeout=5)
        conn.request("GET", "/metrics")
        body = conn.getresponse().read().decode("utf-8", "replace")
        conn.close()
    except Exception:
        return out
    for line in body.splitlines():
        line = line.strip()
        if not line or line.startswith("#") or not line.startswith(keep):
            continue
        name, _, value = line.rpartition(" ")
        try:
            out[name] = float(value)
        except ValueError:
            continue
    return out


def host_load() -> dict:
    """本机 load average（1/5/15 分钟）——压测时同机别的任务会污染绝对值，记下来便于判读。"""
    try:
        return {"load1": round(os.getloadavg()[0], 2), "load5": round(os.getloadavg()[1], 2), "load15": round(os.getloadavg()[2], 2)}
    except OSError:
        return {}

def summarize(latencies: list[float], statuses: Counter, errors: Counter,
              concurrency: int, duration: float) -> dict:
    lat = sorted(latencies)
    n = len(lat)

    def pct(p: float) -> float:
        if n == 0:
            return 0.0
        return lat[min(n - 1, int(round(p / 100.0 * (n - 1))))]

    return {
        "concurrency": concurrency,
        "duration_s": duration,
        "requests": n + sum(errors.values()),
        "rps": round(n / duration, 1) if duration else 0.0,
        "p50_ms": round(pct(50) * 1000, 2),
        "p90_ms": round(pct(90) * 1000, 2),
        "p99_ms": round(pct(99) * 1000, 2),
        "max_ms": round((lat[-1] * 1000) if lat else 0.0, 2),
        "statuses": {str(k): v for k, v in sorted(statuses.items())},
        "throttled": statuses.get(429, 0),
        "failed_5xx": sum(c for s, c in statuses.items() if s >= 500),
        "conn_errors": dict(errors),
        "conn_error_rate": round(sum(errors.values()) / max(1, n + sum(errors.values())), 4),
        "ok_rate": round(n / max(1, n + sum(errors.values())), 4),
    }


async def _read_response(reader: asyncio.StreamReader) -> int:
    status_line = await reader.readline()
    if not status_line:
        raise ConnectionResetError("eof")
    status = int(status_line.split(b" ", 2)[1])
    length = 0
    chunked = False
    while True:
        line = await reader.readline()
        if not line or line == b"\r\n":
            break
        name, _, value = line.decode("latin-1").partition(":")
        lname = name.strip().lower()
        if lname == "content-length":
            length = int(value.strip())
        elif lname == "transfer-encoding" and "chunked" in value.lower():
            chunked = True
    if chunked:
        while True:
            size_line = await reader.readline()
            if not size_line:
                break
            size = int(size_line.split(b";")[0].strip() or b"0", 16)
            if size == 0:
                await reader.readline()
                break
            await reader.readexactly(size)
            await reader.readline()
    elif length:
        await reader.readexactly(length)
    return status


async def _worker(host: str, port: int, paths: list[str], headers: list[tuple[str, str]],
                  start: float, duration: float, lat: list[float], statuses: Counter,
                  errors: Counter, offset: int, stop: asyncio.Event) -> None:
    reader = writer = None
    i = offset

    async def connect() -> None:
        nonlocal reader, writer
        reader, writer = await asyncio.open_connection(host, port)
        health = f"GET /health/live HTTP/1.1\r\nHost: {host}:{port}\r\n\r\n".encode()
        writer.write(health)
        await writer.drain()
        await _read_response(reader)

    try:
        await connect()
        while True:
            if time.monotonic() >= start + duration or stop.is_set():
                break
            path = paths[i % len(paths)]
            i += 1
            req = [f"GET {path} HTTP/1.1", f"Host: {host}:{port}"]
            req += [f"{k}: {v}" for k, v in headers]
            req.append("Connection: keep-alive")
            payload = ("\r\n".join(req) + "\r\n\r\n").encode()
            t0 = time.perf_counter()
            try:
                writer.write(payload)
                await writer.drain()
                status = await _read_response(reader)
                lat.append(time.perf_counter() - t0)
                statuses[status] += 1
            except Exception as exc:
                errors[type(exc).__name__] += 1
                try:
                    writer.close()
                except Exception:
                    pass
                await asyncio.sleep(0.01)
                await connect()
    except Exception as exc:
        errors[type(exc).__name__] += 2  # worker 没跑起来：用偶数区分于单次重连失败
    finally:
        if writer is not None:
            try:
                writer.close()
            except Exception:
                pass


async def run_stage(host: str, port: int, paths: list[str], token: str | None,
                    concurrency: int, duration: float) -> tuple[list[float], Counter, Counter]:
    lat: list[float] = []
    statuses: Counter = Counter()
    errors: Counter = Counter()
    headers = [("Authorization", "Bearer " + token)] if token else []
    start = time.monotonic()
    stop = asyncio.Event()
    tasks = [asyncio.create_task(_worker(host, port, paths, headers, start, duration,
                                         lat, statuses, errors, n, stop))
             for n in range(concurrency)]
    await asyncio.sleep(duration)
    stop.set()
    for t in tasks:
        t.cancel()
    await asyncio.gather(*tasks, return_exceptions=True)
    return lat, statuses, errors


def _mp_child(spec: tuple, queue) -> None:
    host, port, paths, token, conc, duration = spec
    queue.put(asyncio.run(run_stage(host, port, paths, token, conc, duration)))


def run_stage_mp(host: str, port: int, paths: list[str], token: str | None,
                 concurrency: int, duration: float, procs: int) -> dict:
    if procs <= 1:
        lat, statuses, errors = asyncio.run(run_stage(host, port, paths, token, concurrency, duration))
        return summarize(lat, statuses, errors, concurrency, duration)

    import multiprocessing as mp

    nprocs = max(1, min(procs, concurrency))
    per = max(1, concurrency // nprocs)
    ctx = mp.get_context("spawn")
    queue = ctx.Queue()
    workers = [ctx.Process(target=_mp_child, args=((host, port, paths, token, per, duration), queue))
               for _ in range(nprocs)]
    for w in workers:
        w.start()
    parts = [queue.get(timeout=duration + 120) for _ in range(nprocs)]
    for w in workers:
        w.join(timeout=15)
    lat = [x for part in parts for x in part[0]]
    statuses: Counter = Counter()
    errors: Counter = Counter()
    for part in parts:
        statuses.update(part[1])
        errors.update(part[2])
    return summarize(lat, statuses, errors, per * nprocs, duration)


def fmt_stage(s: dict) -> str:
    statuses = " ".join(f"{k}={v}" for k, v in s["statuses"].items())
    errs = f" conn_errs={s['conn_errors']}" if s["conn_errors"] else ""
    return (
        f"  c={s['concurrency']:<3} {s['rps']:>8.1f} rps  "
        f"p50={s['p50_ms']:>7.2f}ms p90={s['p90_ms']:>7.2f}ms p99={s['p99_ms']:>7.2f}ms "
        f"max={s['max_ms']:>7.2f}ms  [{statuses}]{errs} conn_err_rate={s.get('conn_error_rate', 0.0):.2%}"
    )


def main() -> int:
    ap = argparse.ArgumentParser(description="zweq 负载基线（零依赖，asyncio）")
    ap.add_argument("--base", default=os.environ.get("ZWEQ_LOAD_BASE", "http://127.0.0.1:8499"))
    ap.add_argument("--stages", default="8:10,32:10", help="并发:秒，逗号分隔")
    ap.add_argument("--paths", default=",".join(DEFAULT_PATHS))
    ap.add_argument("--token", default=os.environ.get("ZWEQ_TOKEN"))
    ap.add_argument("--no-token", action="store_true", help="不带 Authorization（只压无鉴权路由）")
    ap.add_argument("--procs", type=int, default=1, help="生成器进程数（单进程约 8k rps 封顶）")
    ap.add_argument("--json", default="")
    ap.add_argument("--strict-conn-errors", action="store_true", help="conn_errors>0 也按失败返回 1（默认只看 5xx）")
    args = ap.parse_args()

    paths = [p.strip() for p in args.paths.split(",") if p.strip()]
    token = None if args.no_token else args.token
    if token is None and not args.no_token:
        print("warn: 没有 ZWEQ_TOKEN / --token，按无鉴权请求发送（受保护路由会 401）", file=sys.stderr)

    host, port = split_base(args.base)
    stages = parse_stages(args.stages)
    before = scrape_metrics(args.base)
    load_before = host_load()
    print(f"load: base={args.base} paths={paths} stages={stages} procs={args.procs} host_load={load_before}")

    results = []
    for conc, secs in stages:
        snap = run_stage_mp(host, port, paths, token, conc, secs, args.procs)
        results.append(snap)
        print(fmt_stage(snap))

    after = scrape_metrics(args.base)
    load_after = host_load()
    print(f"host_load after: {load_after}")
    deltas = {}
    for key, val in sorted(after.items()):
        d = val - before.get(key, 0.0)
        if abs(d) > 1e-9:
            deltas[key] = round(d, 3)
    if deltas:
        print("metrics delta:")
        for key, d in deltas.items():
            print(f"  {key} +{d}")

    worst = max(results, key=lambda s: s["p99_ms"]) if results else None
    summary = {
        "base": args.base,
        "paths": paths,
        "procs": args.procs,
        "stages": results,
        "metrics_delta": deltas,
        "host_load_before": load_before,
        "host_load_after": load_after,
        "peak_rps": max((s["rps"] for s in results), default=0.0),
        "worst_p99_ms": worst["p99_ms"] if worst else 0.0,
    }
    if args.json:
        with open(args.json, "w", encoding="utf-8") as fh:
            json.dump(summary, fh, ensure_ascii=False, indent=2)
        print(f"json: {args.json}")

    if sum(s["failed_5xx"] for s in results):
        return 1
    if args.strict_conn_errors and sum(sum(s["conn_errors"].values()) for s in results):
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
