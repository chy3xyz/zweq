# Troubleshooting（常见问题与坑）

> 先看 [TESTING.md](TESTING.md) 的闸门矩阵与 [CONFIGURATION.md](CONFIGURATION.md) 的变量表。
> 大部分报错都会在日志里给出足够线索；把 **完整错误 + 你改了什么** 贴到 issue。

## 构建

### `zig build` 报版本 / 语法不匹配

- 需要 **Zig 0.17.1**（`build.zig.zon` 的 `minimum_zig_version`）。`zig version` 确认；用 [zigup](https://github.com/tristanisham/zigup) 切版本。
- 依赖在 `build.zig.zon` 里按 git tag 拉取；首次构建需要网络，且 `zig-pkg/` 的 hash 必须与 `build.zig.zon` 一致。升级依赖后跑 `python3 scripts/check_deps_pins.py --offline`。
- Linux 需要系统头/库：`apt-get install -y libsqlite3-dev libpq-dev`（Dockerfile/CI 里有）；macOS：`brew install sqlite libpq`。

### 构建慢 / 第一次很慢

- 首次要下载依赖 + 全量编译；之后有 `.zig-cache` 增量。
- **压测请用 Release**：Debug 约 150 rps，ReleaseSmall 约 9 000 rps（差 60 倍，且 Debug 的分配器桶缓存会让 RSS 停在 ~270MB）。`zig build -Doptimize=ReleaseSmall`。

## 运行 / 配置

### 服务起不来，日志说缺少 secret / CORS

- 生产 fail-closed（`ZWEQ_ENV=production` 或 `ZWEQ_DB_DRIVER=postgres`）：
  必须显式 `ZWEQ_JWT_SECRET`（≥16 字符、不是 `dev-secret-change-me`）和 `ZWEQ_CORS_ORIGINS`（不能是 `*`）。
- 本地开发：`ZWEQ_ENV` 留 `development` 即可。

### `ZWEQ_ENV=production` 下登录 401 / 重启后 token 失效

- `ZWEQ_JWT_SECRET` 变了（或没设被换成了 dev 值）；JWT 用 `aud` 带租户、带凭证版本。
- 改用户密码 / 升级凭证版本后旧 token 会失效（这是特性）。

### 端口被占

- `ZWEQ_HTTP_PORT` 换一个；`EADDRINUSE` 常见是上一次 `zig build run` 没退（SIGINT 会优雅停机）。

### 前端 404 / 白屏 / 登录后没反应

- 二进制只服务 `ZWEQ_STATIC_DIR`（默认 `web/dist`）。要先 `cd web && npm install && npm run build`；开发模式跑 `npm run dev`（:3001，代理 `/api`）。
- 反向代理 / 域名不对 → 看 `ZWEQ_CORS_ORIGINS` 与 `cfg.app_host`。

### Docker Compose 起不来（`must be set`）

- compose 里 `ZWEQ_JWT_SECRET` / `ZWEQ_CORS_ORIGINS` / `ZWEQ_CLOUD_ADMIN_TOKEN` 是必填，缺一个直接退出。
- `.env` 和 `docker compose` 要在同一目录；`docker compose logs zweq` 看启动错误。
- 容器建好之后要 `docker compose exec zweq zweq-admin create-admin ...`（首次）。

### Redis 连不上 / 限流不共享

- `ZWEQ_REDIS_ENABLE=true` 后 `ZWEQ_REDIS_HOST` 必须是 **字面 IP**（如 `127.0.0.1`，客户端不做 DNS 解析）；`ZWEQ_REDIS_PORT` / `USERNAME` / `PASSWORD` / `DB` 按需。
- 多实例下不共享的还有：内存缓存（权限/设置）、微信 token 缓存、抢单防重、指标计数器——见 [multi-instance.md](multi-instance.md)。

## 数据库 / 迁移

### 启动时迁移失败 / 表不存在

- `ZWEQ_DB_DRIVER` 与连接串是否对应（`sqlite` 看 `ZWEQ_SQLITE_PATH`；`postgres` 看 `ZWEQ_PG_CONNINFO`）。
- PostgreSQL 需要建库 + 权限；`zig-pkg` 里 zod 驱动用 `libpq`。
- e2e 的库名必须含 `e2e`（脚本会 `DROP SCHEMA` 重置），别拿生产库名去跑。

### `database is locked` / `SQLITE_BUSY_SNAPSHOT` / 409 Conflict

- 这是 SQLite 的写竞争（WAL 下 deferred tx 先读后写，遇到别人刚提交）。偶发且已有针对性重试（如 `apps subscribe` 整套重试）。
- **生产换 PostgreSQL**；本地偶尔发生重跑一次即可。别用 SQLite 带高并发写。
- 如果是 503 / 池超时：调大 `ZENT_POOL_MAX` / `ZENT_POOL_MAX_WAIT_MS`，先看 `zent_pool_*` 指标（[OBSERVABILITY.md](OBSERVABILITY.md)）。

### 连接池行为不如预期

- 池参数是 `ZENT_POOL_*` 前缀（不是 `ZWEQ_*`），定义看 [CONFIGURATION.md](CONFIGURATION.md) 与 `src/db.zig` 的 `PoolEnv`。
- **池大小只在启动时读一次**，改完要重启。
- 请求级 lease 默认开启（`ZWEQ_DB_LEASE=1`）：一个请求借一条连接直到结束。
  - 高并发 p99 变差：`ZWEQ_DB_LEASE=0` 或 `ZENT_POOL_MAX=16~32`（实测见 [LOAD_BASELINE.md](LOAD_BASELINE.md)）；
  - 后台线程 / 非请求线程 / 单测不经过 lease scope，退回每语句借还。

## 性能

- **压测数据只有 Release 才算数**：`zig build -Doptimize=ReleaseSmall --prefix /tmp/zweq-rel`。
- `scripts/load_test.py` 的 `conn_errs` 是压测器侧 keep-alive 断开，不是 5xx；看响应分布里的 `[200=...]`。
- 单实例约 500 rps/核，8–9k rps 已被 Python 生成器封顶（`/health/live` 也 ~9k）。
- 容量/成本/语言对比见 [CAPACITY.md](CAPACITY.md)。

## 测试 / 闸门

### `zig build test` 首次跑很久 / 想确认真的跑了 220 个

- 缓存命中时摘要可能只显示 `Build Summary: 7/7 steps succeeded`；要强制全量就 `rm -rf .zig-cache` 再跑（~2 分钟）。
- 并行跑多个 `zig build` 会抢 `.zig-cache` 锁；串行执行。

### PG 单测 / e2e 怎么跑

```bash
createdb zweq_e2e
ZWEQ_TEST_PG_CONNINFO="host=127.0.0.1 port=5432 dbname=zweq_pgtest" zig build test
ZWEQ_E2E_PG_CONNINFO="host=127.0.0.1 port=5432 dbname=zweq_e2e" ./scripts/run_e2e.sh
```

- 连不上先确认 `psql` 可连、`pg_hba` 允许本地；脚本自己会准备临时 JWT/CORS。
- `scripts/chaos_test.py --mode pg` 会动 `zweq_e2e` 的 schema；别指生产库。
- 跑 `scripts/run_e2e.sh` / `check_app_platform.sh` 前先 `zig build`（它们用 `zig-out/bin/zweq`）。
- 端口占用：脚本一般用随机端口；失败时看 `/tmp/zweq_app_gate_srv.log` 或临时目录里的 `srv.log`。

### `check_builtin_apps.py` 报错

- 新 App 还带 `.scaffold`：接线完成后要删掉它才会被算进去。
- host_module 在 `api.zig` 路由里找不到：确认 `.module` 字面量 / `module_name` 与 `app.zig` 的 `host_module` 一致。
- `api.zig` 里写了 `.module = "xxx"` 但没有任何 builtin App 认领 → 加进 `app.zig` 的 `modules`。

### 新 App 接完线，`zig build test` 编译失败

对照 [NEW_APP.md](NEW_APP.md) 与 `python3 scripts/new_app.py ...` 结尾 checklist：
registry → schema → main → wiring/services → wiring/http → permission catalog → nav(可选) → gate/docs。
漏了任意一处常见报错是 `undeclared identifier …` 或 `missing struct field …`。
测试里的 `10 个 builtin App` 计数已动态化，不需要改计数。

## 其它

### `check_app_platform.sh` 偶发 `database is locked` → 409

- 与「SQLite 写竞争」同因；重跑一次即过（曾在 gate 里偶发）。生产用 PG。

### 改了 `docs` 之后想确认链接没断

- README 的页内锚点要匹配 heading slug（`#quick-start` 不是 `#-quick-start`）；相对链接要指向真实文件。
- 文档索引在 [DIRECTORY.md](DIRECTORY.md)；新增 docs 记得登记。

### 想去掉/改掉品牌名

- 见 [START_NEW_PROJECT.md](START_NEW_PROJECT.md) `2「品牌」，注意 `build.zig` 的 exe 名与 `Dockerfile` / 脚本里的 `zig-out/bin/zweq` 路径要一起改。

### 找人 / 反馈

- bug / 功能请求开 issue；安全问题走 [SECURITY.md](../SECURITY.md)；贡献流程见 [CONTRIBUTING.md](../CONTRIBUTING.md)。
