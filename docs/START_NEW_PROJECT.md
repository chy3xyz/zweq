# 基于 zweq 开新项目（Fork 起步指南）

> 适用：把 zweq **fork 成你自己的产品**（改品牌、裁掉不要的内置 App、接自己的业务）。
> 只是给现有 zweq 加一个 App → 看 [NEW_APP.md](NEW_APP.md)；
> 架构与模块边界 → [ARCHITECTURE.md](ARCHITECTURE.md)。

## 0. 先选路线

| 你要做的事 | 走哪条 |
| --- | --- |
| 给现有 zweq 加一个内置 App（菜单、权限、订阅 gate 全自动） | [NEW_APP.md](NEW_APP.md) + `python3 scripts/new_app.py` |
| 做一个 sidecar（独立部署、走 App 平台反向代理） | [APP_PLATFORM.md](APP_PLATFORM.md) |
| **fork 成自己的产品**：改名、裁模块、自己部署 | 本指南 |

## 1. 10 分钟跑起来（照 README）

- Docker：`docker compose up -d --build`（需要 `.env` 里 3 个必填变量，README 有命令）
- 或源码：Zig **0.17.1** + Node 20+ → `zig build` → `zig build run` → `web` 里 `npm run build`
- 建首个管理员：`zweq-admin create-admin --email you@example.com --password '...' --name Boss`
- 打开 <http://localhost:8000> 登录；`curl http://localhost:8000/health/live` 应返回 OK

**先跑通再改** —— 之后每一步改动都要保持 `zig build test` 绿。

## 2. Fork 清单（按顺序，做完打勾）

- [ ] **1) fork + 换 remote**：GitHub 上 Fork；本地 `git remote set-url origin git@github.com:<you>/<repo>.git`。仓库名 / README / 描述随便改。
- [ ] **2) 品牌（可选）**
  - 可执行文件名在 `build.zig`：`.name = "zweq"` / `"zweq-admin"`。要改的话，`Dockerfile`、`scripts/`、`README` 里 `zig-out/bin/zweq` 这样的路径也要同步（`grep -rn 'zig-out/bin/zweq' .`）。
  - 前端品牌：`web/index.html` 的 title、`web/src/config.ts` 的 localStorage 前缀（`zweq.token` / `zweq.user` / `zweq.accountId`）等。`grep -rn zweq web/src | head`。
  - **不建议全仓改 `ZWEQ_` 前缀 / 目录名**：`config.zig`、脚本、文档到处是，收益小、风险大。
- [ ] **3) 裁掉不要的内置 App**（先 `zig build test` 全绿再裁）
  - 一个 App = `src/apps/<slug>/` 一个目录。删除时要同时摘 7 处接线：
    1. `src/apps_registry.zig`（import + `all` 里的 `<slug>.app`）
    2. `src/schema.zig`（`const <slug>_model` + `buildGraph` + `types` 拼接）
    3. `src/main.zig`（`const <slug> = @import("apps/<slug>/root.zig")` + `migrate` 列表里的 `<slug>.persistence.infos` + `module` 列表里的 `<slug>.module`）
    4. `src/wiring_services.zig`（import + `State` 字段 + `init` 构造）
    5. `src/wiring_http.zig`（import + `HttpState` 字段 + `init` 构造 + `v1_scope.mount`）
    6. `src/modules/permission/catalog/catalog.zig`（`{slug}:read` / `write`）+ `src/nav_catalog.zig`（菜单，可选）
    7. `scripts/gate/` 里对应断言 / `scripts/check_app_platform.sh` 相关块
  - 每裁一个跑 `zig build test`、`python3 scripts/check_builtin_apps.py`、`python3 scripts/check_module_deps.py`。
  - **只想关掉、不想删代码**：给默认 plan 配 `plan.modules`（`legacy` 默认全开），或用 module registry / `apps/{slug}/modules/{module}` 停用——两者都是运行时的，不动代码。
- [ ] **4) 默认租户 / 站点**：租户 id 默认 `1`（`wiring` / `middleware` 的 `default_tenant_id`）；租户在 JWT `aud` 里携带，跨租户数据按 `app_id` 隔离。站点名/Logo/公告走站点设置（管理员 UI → 设置）。
- [ ] **5) 生产环境变量**（`ZWEQ_ENV=production` 或 PG 驱动会 **fail-closed**）：
  - `ZWEQ_DB_DRIVER=postgres` + `ZWEQ_PG_CONNINFO`（生产别用 SQLite）
  - `ZWEQ_JWT_SECRET`（≥16 字符、非开发默认值）、`ZWEQ_CORS_ORIGINS`（显式白名单）
  - `ZWEQ_AI_KEY_SECRET`（存 AI provider key 前必须）、`ZWEQ_METRICS_ALLOW_IPS`
  - 多实例：`ZWEQ_REDIS_ENABLE=true` + `ZWEQ_REDIS_*`（`ZWEQ_REDIS_HOST` 要写**字面 IP**，客户端不做 DNS）
  - 完整列表：[CONFIGURATION.md](CONFIGURATION.md)
- [ ] **6) 部署**：`Dockerfile` / `docker-compose.yml` 已含 PG + 主站 + `zweq-cloud`；TLS 在 Nginx/Caddy/LB 端终止；迁移启动自动跑。
  - 容量/成本：100k DAU ≈ 8c16g 起步 → [CAPACITY.md](CAPACITY.md)
  - 备份：[backup.md](backup.md)；多实例：[multi-instance.md](multi-instance.md)
- [ ] **7) CI**：`.github/workflows/ci.yml` 直接复用；打 `v*` tag 会走 `release.yml`（Linux 二进制 + GHCR 镜像）。Fork 仓库先确认 Actions 已启用。
- [ ] **8) 文档/变更**：改 `README.md` / `README.zh-CN.md` / `CHANGELOG.md`；删掉与你无关的 docs（详见 `docs/DIRECTORY.md`）。

## 3. 怎么改动才不跟上游打架

- 新业务优先放进 **`src/apps/<your_app>/`**（或 sidecar）——只动 `registry/schema/main/wiring/permission/nav` 的**追加**行，上游合并冲突小。
- 尽量 **不改 core**（`src/modules/*`）：要复用就走 `src/apps_core.zig` 门面；跨 App 走 `services_wire.zig` 的依赖注入或事件总线。
- 别改 `zig-pkg/`（vendored 依赖快照）和生成文件；依赖升级走 `build.zig.zon` + `scripts/check_deps_pins.py`。
- 每加一个 App，照 [NEW_APP.md](NEW_APP.md)：`python3 scripts/new_app.py <slug> "名字" --wire` 一键生成 + 接线（registry/schema/main/wiring/permission，删 `.scaffold`）→ 自己补 nav/gate/docs → 跑闸门。
- 自己有 fork 专属改造，尽量集中在 `src/apps/<your_app>` + 一个小 `docs/`，方便 `git diff upstream/main`。

## 4. 提交前必跑（建议写进你的本地脚本）

```bash
zig build
zig build test --summary all          # 单元 + 集成（内存 SQLite）
./scripts/run_e2e.sh                  # 真进程 + 真库 + 停机泄漏门禁
bash scripts/check_app_platform.sh    # 274 条 App 平台断言
zig fmt --check src
python3 scripts/check_module_deps.py
python3 scripts/check_builtin_apps.py
python3 scripts/check_alloc_owner.py
bash scripts/check_file_size.sh
```

跑 Tests / 闸门需要什么、各自能抓什么 → [TESTING.md](TESTING.md)。

## 5. 常见首日坑（完整版：[TROUBLESHOOTING.md](TROUBLESHOOTING.md)）

- **Zig 必须是 0.17.1**（`build.zig.zon` 的 `minimum_zig_version`）；`zigup` 可切。
- **Debug 构建只有 ~150 rps**（ReleaseSmall ~9 000）：拿 Debug 数字压测等于量编译器。
- `ZWEQ_ENV=production` 起不来 → 没显式 `ZWEQ_JWT_SECRET`（≥16 字符）或 `ZWEQ_CORS_ORIGINS`。
- `PORT 8000` 被占：换 `ZWEQ_HTTP_PORT`。
- 多实例下 429/限流不共享 → 开 Redis；`ZWEQ_REDIS_HOST` 写 IP 不写域名。
- 高并发 p99 变差 → `ZWEQ_DB_LEASE=0` 或调 `ZENT_POOL_MAX`（见 [LOAD_BASELINE.md](LOAD_BASELINE.md)）。
- SQLite `database is locked`：低概率 `SQLITE_BUSY_SNAPSHOT`，生产换 PostgreSQL。
- 新 App 已建但 `check_builtin_apps.py` 报错 → 还没删 `.scaffold`，或接线没接全（看它打印的 slug / host_module）。
- 前端 404 / 白屏 → 没跑 `cd web && npm run build`（`web/dist` 不存在）。
- `.env` 没设 `ZWEQ_CLOUD_ADMIN_TOKEN` / `ZWEQ_JWT_SECRET` → compose 直接报错退出（必填变量保护）。

## 6. AI 辅助开发

仓库自带项目 skill：`.agents/skills/zweq-new-app/SKILL.md`（DSH 会自动发现）。
在 DSH 里说「新增 app」会命中；也可以直接 `skill zweq-new-app`。
所有校验命令都是脚本：`zig build lint-*`、`python3 scripts/check_*.py`，给 Agent 的反馈闭环很直接。
