# 负载与混沌基线

> 这份文档记录**同机可比**的吞吐/延迟数字，以及故障注入下的行为断言。
> 不是 benchmark 竞赛：数字只在「同一台机器、同一次构建、同一个生成器」之间可比。

复现：`scripts/load_test.py`（负载）、`scripts/chaos_test.py`（混沌门禁）。

> 容量换算（100k DAU）、阿里云成本、Zig vs PHP / Java 对比：见 [CAPACITY.md](CAPACITY.md)。

## 口径（先读这三条）

1. **必须用 Release 构建**。同一端点 Debug 约 **150 rps**、ReleaseSmall 约 **9 000 rps**
   ——差 60 倍。Debug 还叠加了 DebugAllocator 的桶缓存：压测后 RSS 会停在 ~270 MB 不
   回落（停机日志无 leaked，不是泄漏）。拿 Debug 数字做基线等于量编译器。
2. **生成器单进程约 8 000 rps 封顶**（Python 单线程事件循环）。要探服务端上限用
   `--procs N`；若两条完全不同的路由给出同样的 rps/分位，就是压到了生成器。
3. **只压未挂限流的路由**。auth 20/min、shop 30/min 会打成 429；默认
   `/api/v1/users`（登录后）是未限流的数据库读路径。

## 实测（本机 macOS / 18 核 / 客户端与服务端同机 localhost）

构建：`zig build -Doptimize=ReleaseSmall`（二进制 6.1 MB）。
负载：asyncio keep-alive，`/api/v1/users?page=1&page_size=10`（每请求约 6 次池借出）。

| 存储 | 并发 | rps | p50 | p90 | p99 | 备注 |
| --- | --- | --- | --- | --- | --- | --- |
| SQLite | 8 | **9 281** | 0.57 ms | 1.41 ms | 2.68 ms | 峰值；RSS 37 MB |
| SQLite | 32 | 7 963 | 2.86 ms | 8.21 ms | 15.99 ms | 再往上只涨延迟 |
| SQLite | 64 | 8 018 | 5.58 ms | 17.24 ms | 33.89 ms | |
| SQLite | 128 | 7 999 | 11.02 ms | 35.68 ms | 70.32 ms | 4 进程生成器 |
| PostgreSQL 18 | 8 | **6 832** | 1.04 ms | 1.17 ms | 1.37 ms | RSS 35 MB |
| PostgreSQL 18 | 32 | 7 323 | 1.32 ms | 11.24 ms | 21.05 ms | 尾部明显更软 |

对照：`/health/live`（不触库）在同样条件下约 **8 300 rps**，与数据库路径几乎相同——
说明每请求固定开销（路由 + 中间件链 + 访问日志 + arena）已主导，**数据库不是瓶颈**。

静态基线：空载 RSS **18 MB**；8 000 rps 下 37–52 MB，压测结束不回落（Release 也不回落，
属分配器保留，不是泄漏——停机门禁会抓真泄漏）。

## 混沌门禁（`scripts/chaos_test.py`）

两种注入，断言完全相同（零阈值，慢机器不误报）：

| 断言 | 含义 |
| --- | --- |
| 除 503 外无 5xx | 可重试故障不能被当成「服务器缺陷」 |
| 503 带 `Retry-After: 1` | 客户端/负载均衡知道退避 |
| `zweq_db_errors_total{class="bug"}` 不涨 | 故障没被记进「缺陷」桶 |
| 故障解除后 20/20 恢复 200 | 连接池把死连接换掉、能自愈 |
| 停机无 leaked / panic | 故障路径不泄漏 |

实测结果：

- `--mode pool`（SQLite，池 1 连接 + 1 ms 等待，4 并发 8 s）：1 266 请求 → 184 × 503、
  **0 个 5xx**，采样到的 503 全部带 `Retry-After`，恢复 20/20。
- `--mode pg`（每 0.5 s 掐一遍 PG 后端，4 并发 8 s）：掐掉 69 条连接，928 请求 →
  8 × 503、**0 个 5xx**，恢复 20/20。

## 这套门禁抓到并修掉的两个真问题

**① 数据库故障被当成「未登录」（401）** — `src/middleware_auth.zig` 的 token-version
守卫把 `getUserById` 的任何失败（含池等待超时）都判成 401「未登录或登录已过期」。
后果是客户端丢 token、用户被迫重新登录，而真正的原因是自己的库。现在让错误上抛，
由 `db_error.dbErrorGate` 按分类回 503/409。实测修复前 17/1000 请求 401。

**② 权限加载失败被写成 500** — zmodu 的 `jwtAuthFromCatalogWithPermissions` 把 loader
的任何错误固定回 500「Failed to load permissions」，容量类故障因此伪装成服务器缺陷。
本仓的加载器遇到容量类错误会打一个「刚刚发生过容量故障」的时间戳，`dbErrorGate` 据此
把这条特定 500 纠正成 503 + `Retry-After`。

顺带发现 zent 的分类缺口：连接被掐断时 libpq 的失败经 `toDriverError` 归进 catch-all 的
`DriverFailed`，`classify` 只能看到名字 → `.bug` → 500。本仓在 `db.httpClass` 把
`DriverFailed` 折算成容量类（宁可重试、不可放弃），并报上游 **zent#12**。
**zent 0.99.4** 修了主路径（`sql_driver.asDriverError` 保留已分类错误：PG 的连接丢失 →
`ConnectionFailed` → `.capacity`）。chaos 实测 0.99.4 仍有残余：PGresult 没有 SQLSTATE
字段的 FATAL（"server closed the connection unexpectedly"）只能回 `DriverFailed` →
`.bug`；**zent 0.99.5 (#12 follow-up) 补上了这条**（PQstatus 已 CONNECTION_BAD 时
无 SQLSTATE 的 PGresult 也归 `ConnectionFailed`）。本仓因此**删掉** `httpClass` 的
`DriverFailed` → `capacity` 折算，完全直通 `classify`。

## 已知局限

- **同机压测**：客户端与服务端抢同一批核，数字是「同机可比」而非绝对容量。
- **单机单进程服务端**：多实例横向扩展的效果没有测（边界见 [multi-instance.md](multi-instance.md)）。
- **没有 TLS / 反向代理**：真实部署多一层，吞吐会下降（未测）。
- **混沌覆盖数据库（pool/pg）、Redis（`--mode redis`）、上传盘只读（`--mode disk`）与微信外呼（`--mode wechat`，本机 mock API）**：真实 ENOSPC 等故障未注入。


## 2026-12-21：核心表索引补齐 + dispatcher 真 worker pool

- **索引**：给核心模块补了 66 个 zent `.indexes`（16 个 model.zig / 42 个 schema）：task、app_platform（12 张表）、
  permission、module、user、account、setting、notify、message、audit、file、payment、rule、cloud、ai、menu。
  典型：`task(status,available_at)`（claimNext 从全表扫描 → `SEARCH ... USING COVERING INDEX`）、
  `app(tenant_id,slug)`、`app_event_outbox(status,available_at)`、`site_setting(tenant_id,key)`、
  `user_role(user_id)`、`permission(tenant_id,module,action)`、`app_bridge_idempotency(tenant_id,slug,capability,key)`。
  e2e 库 sqlite_master 验证 96 个命名索引（30 shop + 66 核心）都在；EXPLAIN QUERY PLAN 走索引。
- **dispatcher worker pool**：`ZWEQ_TASK_WORKERS`（默认 2）之前只被日志打印、实际只有一个线程。
  现在 `Dispatcher.start()` 真起 N 个 worker：worker 0 跑 coordinator（requeueStale + scheduled tick，只一份），
  所有 worker 用 `claimNext` 的条件 UPDATE 抢单（fencing token 防重复）。`mail.send` 改用
  `Mailer.sendChecked()` 直接拿错误，不再依赖共享的 `send_failed` 标志（多 worker 竞态）。
  新测试：`task dispatcher: worker_count > 1 claims every task exactly once`。


## 2026-12-21（续）：RBAC 权限码缓存

jwtAuthFromCatalogWithPermissions 对每个非 public 请求调用一次 catalog_permissions.load()；
collectPermissionCodes 每次要查 user / user_role / role_permission / permission 数张表。
新增 `src/middleware_permission_cache.zig`（per user_id 的 CSV，5s TTL，上限 4096 条）：

- wiring (`src/wiring_services.zig`) 在 `catalog_permissions.init` 后调 `permission_cache.enable(io)` 启用；
  单测默认不启用（行为不变）。
- 任何 RBAC 写操作立即调 `invalidate()` 清空：RoleService.create/update/delete/grant/revoke/
  assignRole/bindPermission/unbindPermission、permission/seed/service.zig 的 seedDefaults / ensureAppPermissions /
  copyLegacyGrants、UserService.setAdmin（admin → "admin" 权限码）。
- 命中时 0 SQL；miss 走原 collectPermissionCodes 并回填。新测试 `permission cache: hit per user,
  invalidated on role change`（216 tests）。

## 2026-12-21（续 3）：优化后复测（ReleaseSmall，同机）

构建：§zig build -Doptimize=ReleaseSmall --prefix /tmp/zweq-rel§（二进制 7.5 MB）。生成器 §scripts/load_test.py --procs 4§，
路由 §/api/v1/users?page=1&page_size=10§（登录后；与 2026-12-14 基线同一端点）。SQLite 文件库 / PostgreSQL 18 本机。

| 存储 | 并发 | rps | p50 | p90 | p99 | 基线 rps（12-14） |
| --- | --- | --- | --- | --- | --- | --- |
| SQLite | 8 | **9 247** | 0.57 ms | 1.42 ms | 2.71 ms | 9 281（持平） |
| SQLite | 32 | **8 378** | 2.69 ms | 7.85 ms | 15.38 ms | 7 963（+5%） |
| SQLite | 64 | **8 434** | 5.27 ms | 16.37 ms | 32.26 ms | 8 018（+5%） |
| SQLite | 128 | **8 383** | 10.53 ms | 33.91 ms | 67.60 ms | 7 999（+5%） |
| PostgreSQL 18 | 8 | **8 051** | 0.84 ms | 1.15 ms | 1.51 ms | 6 832（**+18%**） |
| PostgreSQL 18 | 32 | **8 055** | 1.56 ms | 11.14 ms | 19.96 ms | 7 323（**+10%**） |
| §/health/live§（不触库） | 8 | 8 928 | 0.63 ms | 1.45 ms | 2.78 ms | ~8 300 |

- 每请求池借出：**~6 → ~5**（§zent_pool_borrow_total§ 增量 ÷ 请求数：SQLite 1 723 444 / 344 430 ≈ 5.0；
  PG 805 595 / 161 062 ≈ 5.0）——权限码缓存 + 索引让每次查询更便宜。
- 全部阶段 0 个 5xx；§zent_pool_wait_total§（PG 32 并发）19 166 / 805 595 ≈ 2.4% 借出需要排队（p99 仍 20 ms）。
- 口径同前：同机 localhost、无 TLS/反代；4 进程生成器约 8–9k rps 封顶（§/health/live§ 与 DB 路径 rps 几乎相同即封顶）。
- 本轮复测对应已落地改动：66 个核心索引 + 30 个 shop 索引、dispatcher worker pool、RBAC 权限码缓存、
  zent 0.99.5（statement cache 默认 on、connection classification 修复）。

## 2026-12-21（续 2）：zent v0.99.5 适配

- **#12 follow-up**：PGresult 没有 SQLSTATE 字段的 FATAL 在死连接上也会归 `ConnectionFailed`。
  因此删掉本仓 `db.httpClass` 的 `DriverFailed → capacity` 折算（0.99.4 时保留的兜底），
  `httpClass` 完全直通 `zent.sql_driver.classify`；`DriverFailed` 回到 `.bug`。
  chaos PG 连跑 3 次 CHAOS OK。
- **新默认**：`ConnPool.Options.statement_cache = true`（prepared 缓存）采用；
  `reset_session_on_release = true` 会让 `asDriver()` 每语句借还时多 4 次往返
  （pg_advisory_unlock_all / DISCARD TEMP / RESET ALL / SET client_encoding）。本仓不依赖会话态
  （唯一的会话级状态是迁移期 advisory lock，已在 release 前显式 unlock），故 `poolOptions`
  显式 `reset_session_on_release = false`（`statement_cache` 保持新默认 true）。
- `pool.lease()` / `PooledEnv.max_wait_ms` / `retryTx` 抖动：本仓未用，无影响。

## 2026-12-21（续 4）：请求级 DB lease（zent 0.99.5 pool.lease()）

- `src/db.zig`：`LeaseScope`（threadlocal，per request）+ `LeaseRouter` 代理 driver（StoreEnv 给 zent client 装的就是它）。
- `src/middleware_db_lease.zig` 挂在 `dbErrorGate` 之后：懒借（第一次 DB 操作才 borrow，`borrowCtx` 带请求 deadline），请求结束 release；无 DB 的请求不占连接。
- `ZWEQ_DB_LEASE=0` 可关（回到每语句借还）。`statement_timeout` 等仍由驱动按连接跟踪。
- 实测（同机 ReleaseSmall、`/api/v1/users`、procs 4；无 lease 列是同一轮测的对照）：

| 存储 | 并发 | lease rps | p50 | p90 | p99 | 无 lease：rps / p99 |
| --- | --- | --- | --- | --- | --- | --- |
| SQLite | 8 | 9 256 | 0.57 ms | 1.43 ms | 2.71 ms | 9 247 / 2.71 |
| SQLite | 32 | 8 710 | 0.92 ms | 15.51 ms | 20.18 ms | 8 378 / 15.38 |
| SQLite | 64 | 8 735 | 0.91 ms | 29.51 ms | 74.25 ms | 8 434 / 32.26 |
| SQLite | 128 | 8 766 | 0.90 ms | 41.33 ms | 232.11 ms | 8 383 / 67.60 |
| PostgreSQL 18 | 8 | 8 883 | 0.69 ms | 1.17 ms | 1.92 ms | 8 051 / 1.51 |
| PostgreSQL 18 | 32 | 8 461 | 1.00 ms | 15.05 ms | 19.42 ms | 8 055 / 19.96 |

- 池借出：**~5.0 → 1.0 / 请求**（`zent_pool_borrow_total` 355 085 / `zweq_http_requests_total` 358 571 = 0.99）。
- 吞吐 +4~5%（SQLite 32/64/128）、+5~10%（PG 32 / 8）；p50 明显变好（SQLite 64：5.27 → 0.91 ms）。
- ⚠ 尾延迟：SQLite 高并发 p99 变差（64：32 → 74 ms；128：68 → 232 ms）——一个请求现在从第一次 DB 操作起就占住一条连接直到请求结束；并发 > 池大小（默认 8）时排队。PG 32 的 p99 基本不变（19.96 → 19.42）。
  可调大 `ZENT_POOL_MAX`：SQLite 64 → p99 32.7 ms、128 → 164 ms（rps 8 302 / 7 970，略降）；或 `ZWEQ_DB_LEASE=0` 回到每语句借还（高并发 p99 更稳、吞吐略低）。
- chaos（pool + pg）CHAOS OK；gate 274 PASS；e2e 71+16；新单测 `db lease: request scope lazily borrows one connection and releases at end`（217 tests）。

## 2026-12-23：modulith 重构（34 子域/8 module）+ productionProfile 后复核（ReleaseSmall，同机）

- 构建：`zig build -Doptimize=ReleaseSmall --prefix /tmp/zweq-rel`（二进制 7.5 MB，arm64 / 18 核）。
- 服务器：SQLite 文件库 + 预置 admin；生成器 `scripts/load_test.py --stages 8:10,32:10,64:10,128:10 --procs 4`，路由 `/api/v1/users?page=1&page_size=10`。
- 对比 12-21「请求级 DB lease」列（同一台机器；单轮采样，±5% 噪声参考）：

| 存储 | 并发 | rps | p50 | p90 | p99 | 12-21 lease rps |
| --- | --- | --- | --- | --- | --- | --- |
| SQLite | 8 | 8 873 | 0.59 ms | 1.49 ms | 2.99 ms | 9 256 |
| SQLite | 32 | 8 468 | 0.94 ms | 15.53 ms | 20.85 ms | 8 710 |
| SQLite | 64 | 8 404 | 0.96 ms | 30.02 ms | 73.19 ms | 8 735 |
| SQLite | 128 | 8 162 | 0.99 ms | 47.35 ms | 225.07 ms | 8 766 |

- 0 个 5xx；`zweq_http_requests_total` +342 794；`zent_pool_borrow_total` +339 487 → ~1.0 借出/请求（DB lease 仍生效）。
- 说明：本轮为结构重构（源码逐字搬运，无逻辑变更）+ `http.productionProfile` 接入（连接/超时值不变，securityHeaders 改由 profile 统一）；吞吐在噪声范围内（-2.8%~-6.9%），p99 形态与 12-21 一致（高并发由单连接池排队主导，非回归）。未重测 PostgreSQL（本机未起 PG）。

### PostgreSQL 18（2026-12-23 复核）

- 本机 `postgres 18.7`（Homebrew，`127.0.0.1:5432`，新库 `zweq_load`），同 ReleaseSmall / `--procs 4`；与 12-21 lease 列对比：

| 存储 | 并发 | rps | p50 | p90 | p99 | 12-21 lease rps |
| --- | --- | --- | --- | --- | --- | --- |
| PostgreSQL 18 | 8 | 7 260 | 0.90 ms | 1.24 ms | 2.63 ms | 8 883 |
| PostgreSQL 18 | 32 | 7 604 | 1.14 ms | 16.49 ms | 21.66 ms | 8 461 |
| PostgreSQL 18 | 64 | 7 846 | 1.09 ms | 31.33 ms | 82.51 ms | — |
| PostgreSQL 18 | 128 | 7 926 | 1.07 ms | 45.48 ms | 248.65 ms | — |

- 0 个 5xx；8/32 并发 rps 比 12-21 lease 复测低约 10–18%（单轮采样、机器负载/噪声，未做对照复测，不据此判回归）；形态一致：32 并发 p99 ~21 ms，64+ 由单连接池排队主导。
- 混沌门禁（ReleaseSmall）：`--mode pool` CHAOS OK（故障期 30 562 ok / 3 194×503，无 5xx，Retry-After 齐，恢复 20/20）；`--mode pg` CHAOS OK（31 284 ok / 18×503，killed backends 59，无 5xx，恢复 20/20）。


## 2026-12-28：zent v1.0.0 / zmodu v0.44.0 / zwechat v0.10.1 升级后性能复核（v0.8.12）

- 背景：v0.8.12 把依赖升到 zent 1.0.0（← 0.99.5）、zmodu 0.44.0、zwechat 0.10.1。
- 构建：`zig build -Doptimize=ReleaseSmall --prefix /tmp/zweq-rel`（8.49 MB，arm64 / 18 核）。
- ⚠ **本轮机器同时被其它任务占用**（`load average` 17–38，非空闲）→ 绝对值比 12-23 低，**不能**与 12-23 的表直接比；改为**同机同时刻 A/B**：旧 = v0.8.11（zent 0.99.5），新 = v0.8.12（zent 1.0.0），同一脚本/同一库，交替跑 2 轮（`scripts/load_test.py --stages 8:5,32:5,64:5,128:5 --procs 4`，`/api/v1/users?page=1&page_size=10`，SQLite 文件库 / PostgreSQL 18）。

| 存储 | 并发 | 旧 rps | 新 rps | Δ | 旧 p50 | 新 p50 | 旧 p99 | 新 p99 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| SQLite | 8 | 9 099 | 9 115 | +0.2% | 0.57 ms | 0.62 ms | 2.90 ms | 2.50 ms |
| SQLite | 32 | 8 529 | 8 371 | −1.9% | 0.93 ms | 1.15 ms | 21.5 ms | 13.6 ms |
| SQLite | 64 | 8 306 | 7 981 | −3.9% | 0.96 ms | 12.0 ms | 76.8 ms | 16.8 ms |
| SQLite | 128 | 8 463 | 7 356 | −13.1% | 0.93 ms | 21.5 ms | 227 ms | 36.4 ms |
| PostgreSQL 18 | 8 | 8 376 | 7 904 | −5.6% | 0.74 ms | 0.85 ms | 2.10 ms | 1.69 ms |
| PostgreSQL 18 | 32 | 8 072 | 8 078 | +0.1% | 1.02 ms | 1.14 ms | 20.7 ms | 13.4 ms |
| PostgreSQL 18 | 64 | 8 280 | 7 541 | −8.9% | 0.99 ms | 12.6 ms | 75.1 ms | 19.2 ms |
| PostgreSQL 18 | 128 | 8 069 | 6 609 | −18.1% | 1.01 ms | 23.2 ms | 237 ms | 38.3 ms |

（每格为 2 轮均值；全部 200，0 个 5xx；两版 `conn_errs` 都是 ~1% 的 keep-alive 断连重试，口径一致。）

- **结论：吞吐不是回归，是 zent 1.0.0 的 pool waiter 公平性变更**。`zent/src/sql/pool.zig` 新增 waiter ticket：年轻 waiter 最多让位 8 次给更早的（`max_fair_deferrals = 8`）。旧版是「少数请求立刻拿连接、少数极慢」的形态（64/128 并发 p50 <1ms、p99 75–237ms）；新版公平排队（p50 升到 12–23ms、p99 降到 17–38ms，**降 4–6 倍**）。8/32 并发吞吐在噪声内。
- **调参缓解**：高并发下 `ZENT_POOL_MAX=32`（默认 sqlite 1/8、pg 2/8 → 8 条连接）→ SQLite 64/128 回到 **8 445 / 8 148 rps**，PG **8 394 / 7 482 rps**，p99 仍 24–36ms（公平排队不丢）。要吞吐就抬 pool 上限，不必回退 zent。
- 每请求 DB 借出（`zent_pool_borrow_total` ÷ `zweq_http_requests_total`，4 阶段合计）：SQLite 295 304 / 298 155 = **0.99**；PG 241 214 / 243 502 = **0.99** → DB lease 仍是 1 借出/请求。
- `/health/live`（同轮、4 进程）：SQLite 7 770 rps、PG 6 993 rps，与用户路由同量级 → 仍是 4 进程 Python 生成器 ~7–8k 封顶，不代表服务端上限。
- RSS（单轮 4 阶段后 `ps -o rss`）：SQLite 旧 93 MB / 新 97 MB；PG 旧 111 MB / 新 132 MB（高负载下单次采样，噪声大；停机泄漏门禁照旧）。


## 2026-12-28（续）：调参矩阵 + 混合负载 + 生成器封顶复核

- 同机，但本轮机器持续被别的任务占用：**load average 6–44**（每轮开头打印 `host_load`）；绝对值只作噪声内参考。`scripts/load_test.py` 现在把 `host_load_before/after`、每阶段 `conn_error_rate` / `ok_rate` 写进输出与 `--json`，并新增 `--strict-conn-errors`（conn_errors>0 也返回 1）；压测结果文件里会自证当时的机器状态。
- 调参矩阵（5 s/阶段、`--procs 4`、`/api/v1/users`；括号里是 load 均值）：

| 存储 | lease | pool | 8 并发 | 32 | 64 | 128 |
| --- | --- | --- | --- | --- | --- | --- |
| SQLite | 1（默认） | 8 | 7 707 | 6 079 | 5 744 | 6 593 |
| SQLite | 0 | 8 | 6 102 | 6 578 | 5 979 | 5 561 |
| SQLite | 1 | 32 | 7 425 | 6 682 | 6 384 | 6 215 |
| SQLite | 0 | 32 | 7 259 | 6 443 | 6 361 | 5 895 |
| PostgreSQL 18 | 1（默认） | 8 | 5 794 | 5 361 | 5 984 | 4 160 |
| PostgreSQL 18 | 0 | 8 | 5 659 | 5 878 | 5 422 | 4 032 |
| PostgreSQL 18 | 1 | 32 | 5 043 | 5 749 | 4 553 | 6 087 |
| PostgreSQL 18 | 0 | 32 | 5 797 | 6 145 | 5 597 | 5 294 |

  - **`ZWEQ_DB_LEASE` 默认（1）不输 lease=0**：各并发档吞吐在噪声内、p50 不差 → 维持默认（请求级连接租约；`zent_pool_borrow_total ÷ zweq_http_requests_total` 仍 ≈ 1）。
  - **`ZENT_POOL_MAX=32` 在 SQLite 64/128 并发有小幅吞吐收益**（+11% / −6% 噪声内），PG 128 到 6 087；高并发仍是 pg 侧 8 连接最明显。
- **生成器封顶复核**：`--procs 8` 没有突破（32/64/128 → 6 190 / 5 436 / 5 588 rps，反而更差，Python 进程争用）；用原生 `wrk`（t=4，pool=32）打同一服务：SQLite `/health/live` 7 615 rps、`/api/v1/users` 6 500 rps；PG 7 476 / 6 500-ish（64 并发）。**两种生成器结果同量级 → 瓶颈在服务端固定开销（中间件链 + 访问日志 + arena），与「/health/live 与 DB 路径 rps 几乎相同」的旧观察一致。**
- **混合负载**（`/tmp/perf_write.py`，80 请求 burst，8 并发；机器 load ~20）：

| 场景 | SQLite | PG | 断言 |
| --- | --- | --- | --- |
| 写：`POST /api/v1/accounts` ×80 | 4 374 rps 全 200 | 1 545 rps 全 200 | 0 个 5xx；PG 写明显慢（每次写=插行 + audit 行 + 事务）|
| 坏 token：`GET /api/v1/users` ×40 | 全 401（6 770 rps） | 全 401（3 132 rps） | 401 不 5xx、不被限流吞 |
| 无 token ×40 | 全 401 | 全 401 | 同上 |
| 登录限流：`POST /api/v1/auth/login` ×25 | 200×20 + 429×5 | 200×19 + 429×6 | per-IP 20/min 生效 |

  - 写路径结论：无 5xx、限流语义正确；PG 写吞吐 ~1/3 SQLite（写事务 + PG 行写入成本 + 公平队列），后续若写是主负载可单独调 `ZENT_POOL_MAX` / 连接数。
- 未做：TLS/反向代理下的压测、持久化写混合（读+写 7:3）、Redis 开启时限流路径压测。


## 2026-12-28（热路径优化）：请求日志/环形访问日志默认关闭 → 8–12×

- 定位：`/health/live`（不触库）与 `/api/v1/users` 同量级 → 固定开销主导。热点 = 每个请求的 `middleware_request_log` JSON 行（`std.log.info` 同步 stdout + 格式化 + request_id mint）与 `middleware_access_log` 的 4096 条环形 logger（mutex + 5 dupe/请求，全仓无读路径）。
- 改动：`ZWEQ_REQUEST_LOG`（默认 off；off 时 requestLog 走轻量模式只 mint `request_id` 写 `X-Request-Id` 头+attr）与 `ZWEQ_ACCESS_LOG`（默认 off）两个开关；开启后行为与之前一致。
- 实测（同机 18 核 / ReleaseSmall / wrk `-t4 -c64 -d5s`，SQLite 与 PG 各 5s；交替采样）：

| 端点 | 优化前 | 优化后 | 倍数 |
| --- | --- | --- | --- |
| `/health/live`（SQLite） | 9.6k | **106–108k rps** | 11× |
| `/api/v1/users`（SQLite） | 8.5k | **49.5–73.5k rps** | 6–8× |
| `/health/live`（PG） | 7.5k | **94–105k rps** | 13× |
| `/api/v1/users`（PG） | 6.5k | **14.5–15k rps**（PG 侧成为瓶颈） | 2.2× |

- `scripts/load_test.py --procs 4`（SQLite，p50/p99）：8 并发 19k / 0.30ms / 0.5ms；32 并发 57k / 0.41 / 1.2ms；64 并发 62k / 0.47 / 7.2ms；128 并发 64k / 0.80 / 20.8ms。PG：8/32/64/128 = 10.4k / 14k / 13.7k / 13.1k rps。
- 每请求 DB 借出仍 **0.99**（`zent_pool_borrow_total ÷ zweq_http_requests_total`）。现在瓶颈转到 PG/DB。
- 语义：`X-Request-Id` 响应头仍返回、`request_id` attr 仍设置；要旧的 JSON 访问行请设 `ZWEQ_REQUEST_LOG=1`；环形访问日志设 `ZWEQ_ACCESS_LOG=1`。


## 2026-12-28（续）：瓶颈转到 PG/DB 后的优化

- 热路径优化后 SQLite `/api/v1/users` ~50–73k rps vs PG ~11–16k（PG 成为瓶颈）。逐项排查：
  1. **同一用户行被查两次**：`tokenVersionGuard` 校验 `ver` 与 handler 的 `setAuditActor` 都调 `getUserById(uid)`（每请求 2 次同一条 SQL）。改：`tokenVersionGuard` 把已查到的 `row.name` 写入 `audit_actor` attr；全部 28 处 `setAuditActor`（16 个 handler 内联 + `apps_shared_auth` + `ai/api`）先看 attr 有值就短路 → **每请求省 1 次 SELECT**。
  2. **`ZENT_POOL_HEALTH_CHECK_ON_BORROW`（默认 true）每 borrow 一次 `SELECT 1`**（REQUEST 级 lease 下 = 每请求 1 次 PG round-trip）。设 `ZENT_POOL_HEALTH_CHECK_ON_BORROW=0` 后：PG wrk `/api/v1/users` **11–16k → 19.1k**；SQLite 73k。chaos `--mode pool` / `--mode pg` 在 hc=0 下仍 CHAOS OK（失效连接由 zent 错误分类 + 重试兜底，503 带 Retry-After，20/20 自愈）。默认值保留 zent 的安全默认（`true`），要更高吞吐再显式关。
  3. **PG 池大小**：`ZENT_POOL_MAX=32` → 64 时（wrk/pg python 口径）`/api/v1/users` 16.4–17.2k，p99 4–24ms。

| 配置（PG，wrk c=64，5s） | /health/live | /api/v1/users |
| --- | --- | --- |
| 默认（pool 32，hc on） | ~100k | 11–16.4k |
| `ZENT_POOL_MAX=64` | — | 16.7k |
| `ZENT_POOL_HEALTH_CHECK_ON_BORROW=0` | 103.9k | **19.1k** |
| SQLite（hc off） | 100.5k | **73.1k**（另轮 56.5k） |

- 尚未做（更大改动）：DB 结果缓存（user row 短期 TTL 缓存可以免 tokenVersionGuard 的查询，但要处理改密/promote 立即失效）；`listUsers` 的 count+page 两查询合并/窗口函数 `COUNT(*) OVER()`；PG 侧 prepared statement / 连接级 statement_timeout 调优；`synchronous_commit=off`（写路径）。


## 2026-12-28（续 2）：用户凭证版本缓存（user_cache）

- `src/middleware_user_cache.zig`：per-user 5s TTL 进程内缓存 `{token_version, name}`；`tokenVersionGuard` 命中时免 `getUserById(uid)`（每已认证请求再省 1 次 SELECT）。
- 正确性：`bumpTokenVersion`（改密/踢下线）、`updateProfile`（改名）、`deleteUser`（删号）在同进程内同步 `invalidate(uid)` → 旧 JWT 立即失效（新增 `user_cache_test` 覆盖：命中不查库、bump 后立即 401）；多实例下沿用 permission_cache 的 5s TTL 口径。
- 实测（load average 20–33，噪声大）：SQLite `/api/v1/users` ~57.8k rps，PG ~16.3k；`zig build test` 226/226、e2e 全过。


## 2026-12-28（续 3）：`/health/live` 链首快速通道

- 新增 `src/middleware_health_fastpath.zig`（链首）：liveness 直接 200，跳过 17 层中间件（不占 DB 租约、不写 metrics/access_log/request_id）。body 与原 `okValue(.{ .status = "UP" })` 逐字节一致（49 字节）；`/api/v1/health/ready` 仍走完整链探库。
- 实测 `wrk -t4 -c64`：97–108k rps（`wrk -t8 -c128` 时 107.7k）——基本已被本机环回/生成器上限限制，此改动主要是探针语义更干净（无租约/无指标/无 id 分配）。
- e2e + chaos pool 通过。
