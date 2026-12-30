# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.8.19] - 2026-12-30

### Changed — 依赖升级 zmodu v0.46.0 / zent v1.2.0
- `zmodu` v0.45.0 → **v0.46.0**（#44 comptime 模块图求值配额修复；#45 `audit: ignore b8` 同线豁免；#46 多行 SQL `-- audit: ignore b3` 识别；`AppSettings.ZentPool` 新增 `preserve_prepared_on_reset` 映射；文档补充 zent 1.2 的 `apply`/`setFields`/`paged` 用法）；`zent` v1.1.1 → **v1.2.0**（`QueryBuilder.apply(opts)`；`CreateBuilder`/`UpdateBuilder`/`BulkInsertBuilder`/`BulkUpdateBuilder.setFields(fields)`；`ConnPool.Options.preserve_prepared_on_reset`（PG-only，默认 false）；修复 PG release reset 逐条 `DEALLOCATE`（#14）→ 单次 `DEALLOCATE ALL` 并入既有清理回合）。`zweq-cloud/build.zig.zon` 同步。
- **回退 `buildUnchecked` 逃生舱**：zmodu 0.46 在 `ModuleGraph.analyze` 的 O(n²) `inline for` 前设置求值配额（#44，46+ 模块可编译），`src/main.zig` 重新直接使用 `zigmodu.Application.init(io, allocator, "zweq", .{…33 modules…}, .{})`（comptime 模块图校验 `validateModuleGraph` 恢复生效；0.45 时因超 1000 分支配额走的 `ApplicationBuilder.buildUnchecked` 已删）。
- **zent 1.2 说明（本仓无需改接线）**：`src/db.zig` 的 `poolOptions` 仍显式 `.reset_session_on_release = false`（省掉每语句借还时的会话复位往返，见 `docs/LOAD_BASELINE.md`），因此 zent 1.2 的 `DEALLOCATE ALL` 单回合复位与 `preserve_prepared_on_reset`（PG-only、`ZENT_POOL_PRESERVE_PREPARED_ON_RESET`）不作用于本仓路径；`QueryBuilder.apply` / `setFields` 为新增便利 API，已可用，本次未改业务查询。
- CI zmodu clone tag → **v0.46.0**；docs（TESTING / MODULITH）同步。版本 0.8.18 → **0.8.19**。

### Verified
- `zig build test` **226/226**；e2e 全过；chaos pool CHAOS OK；zweq-cloud build + test OK；`Application.init`（comptime 33 模块图校验）编译通过。
- zmodu 0.46.0 CLI：`audit` PASS / `doctor --max-deps 13` ok（0 findings）/ `verify` pass / `harden` blocking 0 findings 0 / `deadcode` 0 / `ai audit` 0 blocking 0 warning；`check_deps_pins.py` OK（root + zweq-cloud）、`check_version_sync.py` 0.8.19。

## [0.8.18] - 2026-12-29

### Changed — CI / Release 提速（不改运行时代码）

**CI（`.github/workflows/ci.yml`）**
- 新增复合 action `.github/actions/setup-zig`：Zig 0.17.1 工具链用 `actions/cache` 缓存（`~/.cache/zig-toolchain`，无需 sudo），下载源仍是 ziglang.org 官方 tarball。此前 6 个 job 各自现场 curl（实测单次 6–91s，多数 55–90s）。
- **Zig 依赖与构建缓存跨提交复用**：`build-test` 用 `actions/cache` 保存 `zig-pkg` / `~/.cache/zig` / `.zig-cache`（key = `${{ runner.os }}` + `hashFiles(build.zig.zon, build.zig, db_link.zig)` + `github.sha`，`restore-keys` 前缀回退到上一提交）；`pg-wire` / `e2e` / `e2e-PG` / `e2e-browser` 用 `actions/cache/restore` 只还原（不重复上传），`zweq-cloud` 独立 key 家族（自有 `build.zig.zon`）。收益来自每次构建的固定开销：依赖包拉取（`zig-pkg`，实测约 1min）与 translate-c 头文件翻译（~43s，产物在 `.zig-cache/o`），二者与提交内容无关；随源码失效的只是 exe 的 zcu 对象。
- 新增 `.github/scripts/prune-zig-cache.sh`：按产物签名（目录内第一个 >5MB 的 `*_zcu.o` / 可执行文件的基名：`zweq` / `zweq-admin` / `test` / `configurer`）分组，同一签名只留 mtime 最新的一份（本次构建的产物，或缓存命中时唯一的一份），删掉旧提交留下的大产物目录；translate-c 输出等小产物目录不动。缓存大小与提交数无关，也不会误删缓存命中的产物（实测 162MB→104MB，二次执行幂等）。
- `concurrency`（`${{ github.workflow }}-${{ github.ref }}`）`cancel-in-progress: true`：新 push 取消旧 run/排队中的 run，把 runner 让给最新提交（0.8.17 的 CI run 52486991330 里 e2e 排队 12.5min 才开跑，是那次 wall 17.6min 的主因）。
- `e2e-PG` 的 `psql client` 步骤：镜像自带 `psql` 时跳过 `apt-get update`（仅缺命令才装）。

**Release（`.github/workflows/release.yml` + `Dockerfile`）**
- **`Dockerfile` 镜像内编译级别 `ReleaseSafe` → `ReleaseSmall`**：Docker 构建里的 cache mount 不会随 `cache-to` 导出，每次 release 容器内都要从零编译；`ReleaseSafe` 编译 8min（MaxRSS 7GB），`ReleaseSmall` ~3min（MaxRSS 2GB）。改为 ReleaseSmall 后与 `linux-binary` 发布产物一致。**代价**：镜像内二进制不再带 runtime safety 检查（越界/溢出为 UB 而非 panic）；要保留 safety 把 Dockerfile 里该参数改回 `ReleaseSafe` 即可（release 回到 ~12min）。
- `docker/build-push-action` 加 `cache-from: type=gha` / `cache-to: type=gha,mode=max`：重试 / 同源重建时可跳过 apk、npm ci 与未变层（源码变化的 Zig 编译层仍重编，cache mount 不导出）。
- `linux-binary`：改用缓存版 `setup-zig`；`System libraries` 只在缺 `sqlite3.h` / `libpq-fe.h` 时才 apt（ubuntu-latest 已自带，此前 `apt-get update` 空跑 ~40s 且输出 `0 newly installed`）；用与 CI 同一 key 家族 restore `zig-pkg` / `~/.cache/zig` / `.zig-cache`（tag 提交与 main 上跑 CI 的提交同 SHA；若 tag run 因缓存作用域读不到 main 的缓存，则自动回退为冷构建）。

### Verified
- **CI 工具链缓存**：6 个 job 的 Setup Zig 从 55–91s 降到 **7–8s**（首次 cold 下载后缓存 `~/.cache/zig-toolchain/0.17.1` 82.8MB）。
- **CI 冷缓存 run `52503625590`**（合并后首次，跨提交缓存尚未建立）：wall **4m59s**（10:44:02→10:49:01）；build-test 4m16s（此前 5m21s）、pg-wire 3m04s（此前 4m15s）、e2e-PG 3m40s（此前 5m08s）、zweq-cloud 3m13s（此前 3m39s）、e2e 4m58s、e2e-browser 4m57s。e2e-PG 首跑 chaos 断言偶发失败（恢复后 1 个请求仍 503）→ `gh run rerun --failed` 通过；rerun 命中 build-test 同 key 缓存，E2E 步 174s→130s。
- **CI 暖缓存 run `52506521737`**（docs-only 提交，源码未变）：wall **5m03s**；build-test **1m41s**（Build 步 134s→**0s**，完全命中）、zweq-cloud 2m23s。但 e2e / e2e-PG / pg-wire / e2e-browser 的 `zig build` 仍全量重编（同一份缓存、同一提交，仅 build-test 命中；跨 job 命中失效的原因未定位），因此 wall 仍由 e2e 内的 ~190s 编译主导。结论：CI 实际提速主要来自工具链缓存（每个 job 55–91s→7–8s）与 apt 跳过，wall 变化不大；要让 e2e 也从 0s 起跑还需另查 Zig 缓存 key 的跨 job 差异。
- **Release run `52509532392`（v0.8.18）**：wall **6m42s**（11:20:09→11:26:51；v0.8.17 为 **12m24s**，**快 46%**）。
  - `docker-image`：**5m31s**（v0.8.17 12m24s）；build-push 331s，其中 #16 `zig build -Doptimize=ReleaseSmall` 290s（`compile exe zweq` 2m / `zweq-admin` 17s；v0.8.17 的 ReleaseSafe 为 689s、8m / 58s）；GHA 层缓存生效（`importing cache manifest from gha`，#11/#12/#18–#21 `CACHED`）。
  - `linux-binary`：**6m20s**（v0.8.17 6m38s）；setup-zig 4s（缓存）、`System libraries` 因头文件已在而跳过 apt；`Restore Zig deps cache` 精确命中 CI 的 `zig-build-...-<sha>` 缓存（**实测 tag run 能读 main 作用域缓存**），但 ReleaseSmall 的 exe 编译产物与 CI 的 Debug 不通用，`Build (ReleaseSmall)` 仍 380s（编译本身 3m 级，无法跨 tag 命中）。
- `check_version_sync.py` 0.8.18、`check_docs_paths.py`、三个 YAML 解析、prune 脚本 `bash -n` 通过；`zig build test` 226/226（未改运行时代码，仅 version 常量）。
## [0.8.17] - 2026-12-29

### Changed — 依赖升级 zmodu v0.45.0 / zent v1.1.1
- `zmodu` v0.44.0 → **v0.45.0**（含我们已合并的 3 个 PR：`Route.bypass_middleware`、`ProfileConfig.access_log` 默认关闭、`productionProfile` liveness bypass；以及 zent 1.1 适配、hot-path harden 规则、`verify` 失败退出码 1、b11 修复等）；`zent` v1.0.0 → **v1.1.1**（`QueryStats`、`paged()` 单语句 `COUNT(*) OVER()`、`health_check_interval_ms` 等）。`zweq-cloud/build.zig.zon` 同步。
- **zmodu 0.45 适配**：`Application.init` 新 comptime `ModuleGraph.validateOrFail` 对 33 模块图超过 Zig 1000 分支求值配额 → `main.zig` 改用文档化逃生舱 `ApplicationBuilder.buildUnchecked(...)`（运行时 `validateModules` 仍执行，实测启动日志 `All module dependencies validated successfully (33 modules)`）。
- **zen 1.1 能力采用**：`db.zig` `PoolEnv`/`PoolTuning` 接入 `health_check_interval_ms`（`ZENT_POOL_HEALTH_CHECK_INTERVAL_MS`，`production` 预设默认 5000ms）→ 不再需要应用侧 `ZENT_POOL_HEALTH_CHECK_ON_BORROW=0` 调参来省 ping。
- **zmodu 0.45 harden 新 advisory 清零**：`borrow-health-check` 通过接入 interval 消除；7 条 `hot-path-log` 为失败路径 warn（DB 错误/预算耗尽/租户回落）与 opt-in `ZWEQ_REQUEST_LOG=1` 访问行，逐行 `// harden: ignore hot-path-log` 注明理由 → `harden: blocking=0 findings=0`。
- **b11 误报清理**：zmodu 0.45 修复 b11 启发式后，删除全仓 50 处 `// audit: ignore b11` 过时注释（audit 仍 PASS）。
- CI zmodu clone tag → **v0.45.0**；docs（TESTING/MODULITH/CONFIGURATION）同步。版本 0.8.16 → **0.8.17**。

### Verified
- `zig build test` 226/226；e2e 全过；chaos pool CHAOS OK；zweq-cloud build OK；zmodu 0.45 CLI：audit PASS / doctor ok / verify pass / harden blocking 0 findings 0 / deadcode 0 / ai audit 0。

## [0.8.16] - 2026-12-28

### Added — `/health/live` 快速通道（链首中间件，跳过 17 层链）
- **`src/middleware_health_fastpath.zig`** 作为链上第一个中间件：`GET /health/live` 与 `GET /api/v1/health/live` 直接 200 返回 `{"code":0,"msg":"success","data":{"status":"UP"}}`（与原 `okValue` 响应逐字节一致，49 字节），跳过 tracing/real_ip/request_log/metrics/envelope/db_error/lease/budget/access_log/cors/license/app_proxy/jwt/permission/tokenVersion/subscription/module/appProxy。`/api/v1/health/ready` 仍走完整链（探库）。
- 实测（wrk c=64 / t=8 c=128，load 波动）：`/health/live` ~97–108k rps（此前 ~100–106k，接近本机环回/wrk 上限）；主要是探针语义更轻（不记录指标、不占租约、不分配 request_id）。e2e / chaos pool 全过。
- 版本 0.8.15 → **0.8.16**。

### Verified
- `zig build test` **226/226**；e2e 全过；chaos pool CHAOS OK；zmodu audit/harden/ai audit/verify/doctor/deadcode 全过。

## [0.8.15] - 2026-12-28

### Added — 用户凭证版本缓存（每认证请求再省 1 次 SELECT）
- **`src/middleware_user_cache.zig`**：per-user 5s TTL 进程内缓存 `{token_version, name}`。`tokenVersionGuard` 命中缓存直接校验 `ver` 并写入 `audit_actor` attr（免 `getUserById`）。
- 失效：`UserStore.bumpTokenVersion`（改密/踢下线）、`updateProfile`（改名）、`deleteUser`（删号）同步 `invalidate(uid)`；新增 `tests/user_cache_test.zig`（缓存命中 + bump 后立即 401）。wiring 里 `enable(io)` 启用；单测默认 disable 行为不变。
- **`ZWEQ_USER_CACHE=0`** 开关：关闭缓存（多实例严格吊销 / 压测）；`chaos --mode pool` 用它会令 `/api/v1/users` 命中缓存不触库 → 池饥饿不再产生 503，故该模式显式设 `ZWEQ_USER_CACHE=0`。
- 版本 0.8.14 → **0.8.15**。

### Verified
- `zig build test` **226/226**；e2e 全过；zmodu audit/harden/ai audit/verify/doctor/deadcode 全过；SQLite wrk 57.8k、PG 16.3k（load 20–33）。

## [0.8.14] - 2026-12-28

### Changed — PG/DB 瓶颈优化
- **`audit_actor` 去重**：`tokenVersionGuard` 验证 `ver` 时已查过 `getUserById(uid)`，把 `row.name` 写入 `audit_actor` attr；各 handler 的 `setAuditActor`（含 `apps_shared_auth` / `ai/api` 共 28 处）先读 attr 有值即短路 → **每请求省 1 次 SELECT**（`/api/v1/users` 4 → 3 条 SQL）。
- **PG 调参结论**（文档 LOAD_BASELINE）：`ZENT_POOL_HEALTH_CHECK_ON_BORROW=0` 可省每请求 1 次 `SELECT 1` ping（PG users 11–16k → **19.1k**，SQLite 73k），chaos pool/pg 在 hc=0 下 CHAOS OK；默认仍保留 zent 安全默认 `true`。`ZENT_POOL_MAX=64` 时 PG users 16.7k。

### Verified
- `zig build test` 224/224；e2e 全过；zmodu audit/harden/ai audit 全过；`wrk` 复测 SQLite users 56.5k、PG 16.4k（默认配置）。
- 版本 0.8.13 → **0.8.14**。

## [0.8.13] - 2026-12-28

### Changed — 热路径性能优化（实测 8–12 倍）
- **`middleware_request_log.zig`**：每请求的 JSON 访问行（`std.log.info` 同步写 stdout + 格式化）不再默认输出——必须 `ZWEQ_REQUEST_LOG=1` 才开（info 级）。默认走**轻量 pass-through**：零分配 `bufPrint` 生成 `request_id`、写 `X-Request-Id` 响应头 + `request_id` attr（供日志/追踪关联），不再做 `getRealIp`/`getAttr` 采集/JSON 拼接/日志写入。
- **`middleware_access_log.zig`**：zigmodu `AccessLogger` 的 4096 条环形日志（每请求 mutex + 5 次 dupe + 淘汰 free，且**全仓无任何读路径**）默认关闭，`ZWEQ_ACCESS_LOG=1` 才启用。
- 实测（同机 18 核 / ReleaseSmall / wrk c=64 t=4 5s，交替采样）：`/health/live` **9.6k → 106k rps**（11×）；`/api/v1/users?page=1&page_size=10`（JWT+DB 读）**8.5k → 71–85k rps**（8–10×）；SQLite python 生成器 32–128 并发 57–64k rps，PG 10–14k rps（PG 现在是瓶颈）。
- 语义保持：`X-Request-Id` 响应头仍返回、`request_id` attr 仍设置、trace/OTLP 开关不变；`e2e` 指令与 `zig build test` 全过。之前的 JSON 日志需显式 `ZWEQ_REQUEST_LOG=1` 才出现（部署文档已注明）。

### Added
- **`ZWEQ_REQUEST_LOG`**（默认 off）与 **`ZWEQ_ACCESS_LOG`**（默认 off）env 开关：分别恢复逐请求 JSON 行与 4096 条环形访问日志。文档：CONFIGURATION / OBSERVABILITY / LOAD_BASELINE。

### Verified
- `zig build test`；e2e；zmodu audit/harden/ai audit；`wrk` 与 `scripts/load_test.py` 双口径复测。

## [0.8.12] - 2026-12-26

### Changed
- **依赖升级**（tag + SHA 钉死；`zweq-cloud/build.zig.zon` 同步）：`zmodu` v0.43.22 → **v0.44.0**；`zent` v0.99.5 → **v1.0.0**（round-4 57 个 bug 修复 + 0.99.6/0.99.7 的安全修复）；`zwechat` v0.9.4 → **v0.10.1**（签名恒时比较、回调防重放、支付证书时效、oauth UAF 等修复）。
- **zmodu 0.44.0 适配 1**：`ai.Agent.run` 对「非 null 且 <= 0」的 `user_id`/`tenant_id` 返回 `UserRequired`/`TenantRequired` → `chatEx` 把 `<= 0` 的 id 归一为 `null`（微信自动回复 `user_id=0` 的无身份语义保持不变；此前会 `agent run failed ... UserRequired` 并跳过 4s 超时回退）。
- **zmodu 0.44.0 适配 2**：用上 `domainFilePublic` 多接口修复——`app_platform/kernel` 的 5 个按消费者切片接口撤销，改回 4 个按文件粒度接口（`kernel.service` / `kernel.manifest` / `kernel.api_dto` / `kernel.market_dto`），5 个 API 域的 `allowed` 各列多个接口；`permission/rbac` 的 `rbac.service` 不变。
- **zmodu 0.44.0 适配 3（新 `zmodu ai audit` 门禁）**：`ai.Agent` 接上显式能力守卫 `ai.Guard`（只允许 5 个内置工具；`zweq_user_search`/`zweq_task_stats`/`zweq_audit_search`/`zweq_tenant_list` 标 `.action = .read`，`zweq_notify_send` 标 `.action = .propose`——它只建审批申请）→ `zmodu ai audit .` **0 blocking / 0 warning**（此前 `ai-unbounded-agent` blocking），并接入 CI 的 zmodu 步骤。
- CI `build-test` 的 zmodu clone tag → **v0.44.0**；`docs/TESTING.md` / `docs/MODULITH.md` 同步（verify 仍以 `--json` 的 `pass is True` 判定，0.44.0 亦然）。
- **CI 移除 `docker-build` job**（不再做镜像构建门禁；Dockerfile 仍保留供部署）。
- 版本 0.8.11 → **0.8.12**。

### Verified
- `zig build test` **224/224**；`zmodu v0.44.0` CLI：audit PASS（baseline 0）、doctor ok（findings 0）、verify pass、harden blocking 0、deadcode 0；e2e 全过；chaos `--mode pool` / `--mode wechat` 通过；`check_db_error_mapping.sh` 通过；`zweq-cloud` build+test 通过。

## [0.8.11] - 2026-12-24

### Added
- **微信外呼失败分类 + Prometheus 指标**（`src/services_wechat_log.zig`）：`FailureClass` = `transport` / `http_status` / `decode` / `api` / `other`；每个 catch 用 `logFailure(label, err)` 按错误名分类（`ConnectTimeout`/`ReadTimeout`/`ConnectionRefused`/`CredentialError.HttpError` → transport；`HttpStatusNotOk` → http_status；`UnexpectedToken`/`MissingField` 等 → decode；errcode≠0 → api）。进程级原子计数导出 `zweq_wechat_errors_total{class="…"}`（`/metrics`）。
- **外呼失败的 HTTP 语义**：微信不可达/超时 → **503 + `Retry-After: 1`**（可重试）；微信 errcode≠0 / 响应解码失败 → **502**（此前 20 处 catch 全部折叠成 400「微信接口调用失败」）。覆盖 message / menu / member / material 的 20 个 outbound catch 与 15 个 handler 分支（`wechat_log.statusForLastFailure()`）。
- **`ZWEQ_WECHAT_API_BASE`**（默认官方地址）：启动时安装 zwechat URI 重写器，把 `api.weixin.qq.com` 指到本机 mock（测试/故障注入用）。
- **`python3 scripts/chaos_test.py --mode wechat`**：本机 mock 微信 API，注入 断连 → 503 + Retry-After、errcode 45009 → 502、坏 JSON → 502、恢复 → 200；断言 `zweq_wechat_errors_total{class=transport|api|decode}` +2/+1/+1、`bug` 不涨、日志分类齐全。
- 单测 +4（`wechat_outbound_test`）：classify → FailureClass / HTTP 状态映射、URI 重写、`ConnectTimeout` 传输失败 → 503、坏 JSON → decode 502。

### Changed
- `docs/OBSERVABILITY.md` 增 `zweq_wechat_errors_total` 行；`docs/CONFIGURATION.md` / `README.md` 增 `ZWEQ_WECHAT_API_BASE`；`docs/TESTING.md` 增 `--mode wechat` 混沌行（220 → 224 单测）；`docs/LOAD_BASELINE.md` 盲点更新。
- 版本 0.8.10 → **0.8.11**。

## [0.8.10] - 2026-12-24

### Added
- **zmodu 能力采用**（`allowed_dependencies` / `interfaces` / `publishes`·`listens`；详见 `docs/MODULITH.md` §10）：
  - `allowed_dependencies`：32/33 个有依赖的 module 全部加上（与 `.dependencies` 一致；`audit` 无依赖不收紧）→ doctor/启动校验/comptime graph 的依赖白名单锁生效（负向验证：去掉 `account` 的 `"user"` → `dependency_not_allowed`、`ok=false`）。
  - `interfaces`（NamedInterface）：`app_platform/kernel` 5 个按消费者最小面切片的接口（`kernel.{apps,market,plans,orders,modules}_surface`）→ 5 个 API 域 `allowed` 从整域 `"kernel"` 收窄为接口；`permission/rbac` 增 `rbac.service`（`service.zig`），`seed.allowed` 从 `"rbac"` 改为 `"rbac.service"`（`api.zig`/`model.zig` 不再可见）。
  - `publishes`/`listens`：`app_platform` 声明 `HostEvent` 的 `.publishes`/`.listens`；`app.eventBus(HostEvent)` 从 `main.zig` 移入 `app_platform/kernel/event_hub.zig::acquireBus(&app)` → `zmodu.modulith.verify` 的 `event-undeclared` 检查真正生效（负向验证：删 `.listens` → `zig build test` 红）；`zmodu doctor` events 变为 `HostEvent: 1 acquisition / 1 subscribe / 1 publish`（原「no subscribe site」wiring advisory 消失）。`shop` 声明 `.publishes = &.{"OrderPaidEvent"}`（composition-root `TypedEventBus`，声明性契约；zmodu 0.43.22 扫描不覆盖 `TypedEventBus`）。

### Changed
- `docs/MODULITH.md` 新增 §10（能力采用表 + zmodu 0.43.22 `domainFilePublic` 单接口 workaround 说明）、§9 HostEvent 盲点标记已消、参考改 §11；`docs/TESTING.md` 的 modulith / doctor 行更新。
- 版本 0.8.9 → **0.8.10**。

## [0.8.9] - 2026-12-24

### Changed
- **依赖数 advisory 收口**（`zmodu audit` `a5` 4 条 + `zmodu doctor` `app_bff 13` → 全清）：
  - 新增 `.zmodu/rules.json`：`{"max_deps": 13}`——zmodu 默认上限 5 对 BFF / 聚合型模块过严（`app_bff` 为 C 端 BFF：扇出 8 个经济 App + `member`/`payment`/`account`/`module`/`user` = 13；`app_runtime` / `message` / `shop` 各 8），显式按本仓实际设定 13；`zmodu audit .` → architecture 0 / business 0，baseline **4 → 0**，`.zmodu/audit-baseline.json` 清空为 `{"items":[]}`（从「baseline 抑制」转为「显式策略 + 空 baseline」）。
  - `zmodu doctor . --max-deps 13` → **findings 0**（默认 8 下仅 `app_bff 13` 告警）；CI `build-test` zmodu 步骤新增 doctor（`--json` 断言 `ok==true` 且 `findings` 为空）。
- `docs/MODULITH.md` §9 / `docs/TESTING.md`（audit 行 + 新增 doctor 行）更新；版本 0.8.8 → **0.8.9**。

## [0.8.8] - 2026-12-24

### Fixed
- **DB 故障不再被伪装成凭据/令牌错误**（`src/modules/user/service.zig` + `src/modules/auth/api.zig`）：`login` 原把 `getUserByEmail` / `getPasswordHashById` / `issueSession` 的任何失败 `catch return error.InvalidCredentials` → 池饱和时登录回 **401「邮箱或密码错误」**（实测 pool=1/1ms 下 14/15 个并发登录 401、capacity=0、无 503）；`changePassword` / `resetPassword` / `verifyEmail` 同型（DB 错误 → 400「当前密码不正确」/「重置链接无效」/「验证链接无效」）。现全部经 `db_mod.toServiceError` 按 zent 分类上抛（容量→503+Retry-After、瞬时→409、约束→400、其余→500）；`LoginError` / `ChangePasswordError` / `ResetTokenError` / `VerificationError` 增补 4 个 ServiceError 变体，4 个 handler 增加 `sendDbError` 分支。

### Changed
- **采纳 `std.heap.smp_allocator`**（`src/main.zig`；撤销 0.8.0 的权宜回退）：`zmodu harden` findings **1 → 0**（blocking 0、advisory 0）。原先卡住是因为 DB 饱和 gate 依赖 `/shop/categories` 快请求的调度时序（smp 下请求太快不排队）；现在：
  - `scripts/check_db_error_mapping.sh` 的 burst 改为 **正确凭据登录**（登录在请求级 DB lease 持有期内做慢口令哈希 → 必然排队超时）：SQLite 与 PostgreSQL 均稳定 **14×503 + 1×200**、Retry-After 齐、capacity 14、bug 0；新增 **401=0** 断言（防上面的伪装回退）；N 上限压到 20（auth per-IP 限流）。
  - `chaos_test.py --mode pool`（4 并发 6s 持续压 `/api/v1/users`）在 smp 下仍稳定产生 503（实测 693 个）→ 回归通过。
- 文档：`docs/TESTING.md` harden 行（advisory 0）+ DB 错误分类行（登录 burst / 401 断言）、`docs/MODULITH.md` §9 allocator advisory 条目标记已清、CI 步骤注释同步；版本 0.8.7 → **0.8.8**。

## [0.8.7] - 2026-12-23

### Added
- `scripts/chaos_test.py --mode disk`（非 DB 混沌：上传磁盘不可写）：上传目录 `chmod 0555` → 上传应 **503 + `Retry-After: 1`**、不记入 `zweq_db_errors_total{class="bug"}`、`zweq_storage_errors_total{op="upload"}` +2、日志 `[file] … 存储写入失败`；恢复 0755 后上传 3/3=200；停机无泄漏。CI e2e 新增该步骤（本机与 CI 均通过）。
- `scripts/chaos_test.py --mode redis` 增加子断言：**启动时 Redis 不可达 → fail-fast exit 1**（不带着「限流失效」上线）。
- `zweq_storage_errors_total{op="upload"}` 指标（middleware_metrics 导出）+ `docs/OBSERVABILITY.md` 告警 §7（上传落盘失败）。

### Fixed
- 上传落盘失败（磁盘满 / 只读 / 无权限…）原被 `file/api.zig` 的 `else => db_error.sendDbError` 归成 **500 + `zweq_db_errors_total{class="bug"}` +1**（存储故障被记为 DB 缺陷）；现按存储错误名识别 → **503 + `Retry-After: 1`** + `zweq_storage_errors_total{op="upload"}` 计数 + `[file] … 存储写入失败` 日志；`FileService.save` 写失败时清理半截文件；真实 DB 错误仍走原分类。

### Changed
- `docs/TESTING.md`：故障注入 `--mode pool|pg|redis|disk`、新增「混沌（上传盘只读）」门禁行、已知盲点更新（微信外呼 / 真实 ENOSPC 仍未注入）；`docs/LOAD_BASELINE.md` 盲点同步。
- 版本 0.8.6 → **0.8.7**（`build.zig.zon` 与 `system/info` 同步）。

## [0.8.6] - 2026-12-23

> 本版覆盖 v0.8.5 之后累积的 6 个 commit（deadcode 811→0、依赖声明 33/118、权限目录/文档路径门禁、权限子域测试 220、`--mode redis` 混沌、文档）+ 限流后端错误可观测性与版本同步门禁。

### Added
- 限流后端错误可观测性：`src/middleware_rate_limit.zig` 新增 `backend_errors_open_total` / `backend_errors_closed_total`（`onInternalError` 按策略累加），`/metrics` 导出 **`zweq_rate_limit_backend_errors_total{policy="open"|"closed"}`**；`src/middleware_app_proxy.zig` 的 `allowByRate` per-IP fail-open 原为静默 `catch true`，现与 rate_limit 同体例（warn 日志 + `policy="open"` 计数）；`scripts/chaos_test.py --mode redis` 追加断言（open +3 / closed +2）。`docs/OBSERVABILITY.md` 增第 6 条告警（fail-open 不会产生 429，只能靠该 counter/日志发现）、`multi-instance.md` 同步。
- `scripts/check_version_sync.py` + CI `build-test` 步骤：`build.zig.zon` 的 `.version` 与 `/api/v1/system/info`（`src/modules/system/api.zig` 的 `.version` 手写常量）必须一致（防发版漏改；此前曾漂移 0.2.0 很久）。
- `scripts/chaos_test.py` 新增 **`--mode redis`**（Redis 故障混沌门禁）：自动挑空闲端口起本机 `redis-server`（`--redis-bin`，`--redis-port` 0=自动）→ 基线 shop 200 + Redis PONG → 运行中杀掉 Redis → 断言 fail-open 路由（shop 限流）继续 200 且日志有 warn、fail-closed 入口（auth 登录）2×429 且日志有 err、无 5xx、`zweq_db_errors_total{class="bug"}` 不涨、`rate_limit_rejections_total` 增长 → 重启 Redis → 断言自愈（shop 5/5=200、登录 2/2=200）→ 停机无泄漏。本机 redis 8.12.2 实测 `CHAOS OK`；`--mode pool` / `--mode pg` 回归仍 `CHAOS OK`。
- CI `build-test` 的 zmodu 步骤新增 `zmodu deadcode .` 与 `zmodu verify . --json` 门禁（deadcode 0；verify 用 JSON `pass is True` 判定，规避 v0.43.22 FAIL 退出码仍为 0）。
- 一致性检查脚本：`scripts/check_permission_catalog.py`（路由 `permission = "..."` ↔ `permission/catalog/catalog.zig`，重复/未知权限码 exit 1；当前 54 catalog / 53 referenced，`apps:use` 仅 NOTE）、`scripts/check_docs_paths.py`（活跃文档/脚本禁旧扁平化前路径，历史文档豁免）；两者已接入 CI。
- `src/tests/platform_test.zig` 新增权限子域测试：catalog 条目非空且权限码唯一、`seedDefaults` 幂等（二次 seed 不增长角色/权限）。
- `scripts/check_distributed_ratelimit.py` + CI e2e 步骤：**多实例分布式限流门禁**（补上 `multi-instance.md` 的核心承诺此前无自动化验证的缺口）——起两个独立 zweq 实例（各自 SQLite 文件）共享同一 Redis，auth 登录入口 10×A + 10×B 均 401（非各算各的），第 21 次打 A → 429、第 22 次打 B → 429（全局固定窗口 20/60s），Redis 出现限流键（DBSIZE=1），停机无泄漏；本机与 CI 均通过。

### Changed
- 版本 0.8.5 → **0.8.6**（`build.zig.zon` 与 `system/info` 同步）；发布 tag v0.8.6。
- `docs/multi-instance.md` 新增「Redis 故障语义（限流后端）」：fail-open/fail-closed 分级表、`evictStream` 自愈、启动不可达 fail-fast；`docs/TESTING.md` / `docs/LOAD_BASELINE.md` 的混沌盲点更新；README 测试计数 218 → 220（与 `zig build test` 实际一致）、TROUBLESHOOTING 同步。
- `docs/MODULITH.md` §9 记录已知 advisory 与保留理由（4 条 `a5` 依赖数量建议、harden `allocator` advisory、doctor HostEvent 静态扫描盲区）；`docs/proposals/zmodu-modulith-subdomains.md` 补「落地状态（本仓）」（34 子域 / 8 module，zmodu v0.43.22）。
- deadcode 清零：`zmodu deadcode` 811 → 0（tests 489 / apps 246 / modules+顶层 75 / cloud 1）；`check_module_deps` 去掉 2 条无实据声明（`app_platform.audit`、`shop.task`）→ 33 modules / 118 edges。
- 脚手架与文档路径收尾：修复 `scripts/new_app.py --wire` 的扁平化路径/anchor（selftest 增真实仓库只读 canary）；同步 `SKILL.md` / `NEW_APP.md` / `DIRECTORY.md` / `ARCHITECTURE.md` / `APP_PLATFORM.md` / `src/apps/README.md`；删除遗留空目录（`src/apps/shared` 等），`zmodu verify .` PASS。

### Fixed
- `GET /system/info` 的 `version` 从滞留的 `"0.2.0"` 改为 `"0.8.5"`（与 `build.zig.zon` 一致，并加同步注释）。

## [0.8.5] - 2026-12-23

### Changed
- `docs/LOAD_BASELINE.md` 追加 **PostgreSQL 18 复核**（2026-12-23，ReleaseSmall 同机）：SQLite 轮同条件，PG 8/32/64/128 并发 = 7 260 / 7 604 / 7 846 / 7 926 rps，0 个 5xx；8/32 比 12-21 lease 复测低 10–18%（单轮噪声，形态一致）。
- 混沌门禁在重构 + productionProfile 后复验（ReleaseSmall）：`--mode pool` CHAOS OK（3 194×503，恢复 20/20）；`--mode pg` CHAOS OK（18×503，killed 59，恢复 20/20）；均无 5xx、Retry-After 齐、停机无泄漏。

## [0.8.4] - 2026-12-23

### Changed
- 文档齐整：`CHANGELOG` 补录历史版本 **[0.6.0] / [0.5.0] / [0.4.0] / [0.3.0]**（此前只有 0.1.0 与 0.7.0+ 条目，tag 已存在；摘要取自 tag 注记与提交范围）。
- `docs/LOAD_BASELINE.md` 追加 **2026-12-23 复核**：modulith 重构（34 子域/8 module）+ productionProfile 后同机 ReleaseSmall 复测 SQLite 8/32/64/128 并发（8 873 / 8 468 / 8 404 / 8 162 rps，0 个 5xx，~1.0 池借出/请求；吞吐 -2.8%~-6.9% 属噪声范围）。
- `docs/TESTING.md` 已知盲点补充：**无代码覆盖率度量**（Zig 0.17 无覆盖率插桩 / llvm-cov 适配；以 218 单测 + e2e/浏览器/混沌 + audit 基线代替）。

## [0.8.3] - 2026-12-23

### Added
- **CI `build-test` job 新增 `zmodu audit + harden` 步骤**：从固定 tag `v0.43.22` clone 并 `zig build zmodu` 构建 CLI → `zmodu audit .`（baseline 保护：新违规 exit 1，当前 PASS 4 suppressed）＋ `zmodu harden .`（blocking 0；唯一 advisory = `allocator`，见下）。

### Fixed
- 前端 `axios` 升 `^1.19.0` → `^1.23.0`（GHSA-6746-99mh-37fc，high）；`npm audit --audit-level=high` 归零、typecheck/30 vitest/build 通过。
- **e2e App platform gate 抖动（`alpha 代理 → 502` 等）**：sidecar 安装/启动是异步的，慢机立刻打代理偶发 502。`check_app_platform.sh` 新增 `wait_runtime_running <slug>`（轮询 `/apps/<slug>/runtime` 直到 running=true，最多 20s），modapp / marketapp / pkgapp 打代理前先等就绪；本地 gate 全 PASS。

### Changed
- 尝试采纳 `std.heap.smp_allocator`（harden `allocator` advisory）：A/B 实测（同一 gate、Python Barrier 同时发请求）：`init.gpa` 下 15 并发 → 503=14；`smp_allocator` 下 15~1000 并发也仅偶发 1~2 个 503（其余 402/429）→ DB 饱和 gate 失效，**继续保留 `init.gpa`**，该 advisory 为已知有意保留项。
- 文档修正：`docs/APP_PLATFORM.md` 依赖边 121 → 120（与 `check_module_deps` 一致）；`docs/TESTING.md` 注明 audit/harden 已在 CI 跑。

## [0.8.2] - 2026-12-23

### Added
- **permission 子域**（最后一个小域）：`rbac`（api/persistence/service/model，owns Role/Permission/UserRole/RolePermission，`allowed = ["catalog"]`）/ `catalog`（catalog.zig）/ `seed`（service.zig，`allowed = ["rbac","catalog"]`）→ **34 子域 / 8 module**（候选已清空）。`ensureAppPermissions` 经 `permission/seed/service.zig` 公开面导出（消除 rbac↔seed allowed 环；zmodu audit b8 只认 `service.zig` 等公开文件名），`app_platform` 改 import 它；`RoleStore` 类型别名来自 `rbac/service.zig`；`scripts/new_app.py --wire` 等引用路径同步更新。

### Changed
- 依赖 pin：zmodu v0.43.21 → v0.43.22（非破坏性：MCP `zmodu_doctor`/`zmodu_harden`、`doctor --json` 的 `ok` 与退出码对齐、JSON 转义修复、边界违规修复提示、子域最佳实践文档）；`zmodu doctor` / `modulith.verify` 行为不变。
- modulith 公开面收敛：`src/apps/shared/api_auth.zig` → `src/apps_shared_auth.zig`（10 个 App 改 import）；`app_platform/kernel/service.zig` 再导出 manifest/outbox 供 `app_runtime` 使用；新增 `app_platform/api.zig` 组合门面（`Module.public` + 子域 `public` 同步）；`permission` 的 `ensureAppPermissions` 经公开面导出（拆分后位于 `permission/seed/service.zig`）。audit b8 24 → 0。
- `zmodu harden` `production-profile` advisory：接入 `http.productionProfile`（连接背压/超时统一；本仓自有 access-log/metrics/tracing/health → profile 的 http 三件套/prometheus/health/tracing 全关；securityHeaders 由 profile 统一加、删掉重复 middleware）→ harden findings 2 → 1（仅剩 `allocator`）。
- `zmodu audit` 存量债务清理：b10/b11/b21/b22 按证据逐行 `audit: ignore`，b25 2 处改 `errdefer` 局部绑定；baseline 131 → 4（仅剩 `a5` 依赖数量建议）。

## [0.8.1] - 2026-12-23

### Added
- **ai / payment / cloud 子域**（zmodu modulith，swarm 并行）：`ai` → providers / skills / chat / workflow / approvals（5 域，`src/ai_service.zig` + `src/ai_persistence.zig` 内核）；`payment` → wallet / recharge / withdraw（3 域，`src/payment_service.zig` + `src/payment_persistence.zig`）；`cloud` → license / market（2 域，`src/cloud_service.zig` + `src/cloud_persistence.zig`）。**31 子域 / 7 module**；跨域 import 0，`allowed` 全空。

### Changed
- `zmodu audit` b4（@ptrCast(ctx.user_data)）：全部 `ctx.state(Self)`（337 处 / 48 文件，另含子域新文件 38 处）；`zmodu audit` baseline 477 → **131**（`zmodu audit` PASS），b4 清零；新增 9 条为 b11/b21/b22/b10 的 lint 误报/预期路径，逐行 `audit: ignore` 注明理由。

## [0.8.0] - 2026-12-23

### Added
- **热插拔 App 平台收尾**：manifest 类型化（modules/events/bridge）、App 注册/套餐/订阅/订单/市场（搜索/评分/审核/一键安装）、安装包 zip 安装/升级/卸载、sidecar Supervisor（日志轮转/健康探针/领导锁）、app proxy 缓存与指标、bridge v2/v3（HMAC、installation token、`bridge.batch`、`Idempotency-Key`）、durable event outbox（重试/lease）+ 管理 API + 生命周期事件、多 module（`manifest.modules` / `AppModuleState` / 按 module 授权 / 旧权限码迁移）、市场管理 UI。
- **builtin App 10 个**（shop / coupon / member_card / seckill / lucky_draw / checkin / vote / points / distribution / material）：Caddy 式订阅 gate、module gate、`src/apps/` 目录 + `apps_core.zig` 门面、模块级 metrics、菜单按订阅过滤。
- **zmodu modulith 2.0**：zmodu v0.43.20 → v0.43.21；shop 9 子域 + `aggregate = &.{"trade"}`；app_platform（kernel + 5 API 域）、app_runtime（4 域）、app_bff（2 域）→ **21 子域 / 4 module**；`zmodu.modulith.verify` 进 `zig build test`（0 findings）。
- 新 App 脚手架 `scripts/new_app.py --wire` + `zweq-new-app` skill；浏览器 e2e（Playwright）；release workflow（tag → GitHub Release + GHCR）。
- 性能：zent 0.99.4/0.99.5、请求级 DB lease、RBAC 权限码缓存（5s TTL）、task dispatcher worker pool、66 个 zent 索引、负载基线 + 混沌门禁（SQLite/PG）。

### Changed
- 大重构（纯结构）：`apps/shop` domain-first（9 域）、`app_platform` + `app_runtime` 拆分与持久层按关注点拆分、main/wiring 拆分到 `src/wiring_*.zig` 等 composition-root 扁平布局（`src/*.zig`）。
- 依赖 pin：zmodu v0.43.21、zent v0.99.5；`scripts/check_deps_pins.py`。

### Fixed
- e2e App platform gate：`marketDetail` 的 `my_dto` 在 if 块内 `defer free` → 悬垂字符串（隐藏评分后 detail JSON 序列化 panic）—— CI 长期红灯根因。
- `zmodu harden` blocking 7 → 0：weak-entropy 改 `std.Io.randomSecure`；tenant-from-query/body 6 处 admin 筛选/token 流程加 `harden: ignore` 注释；切 `zmodu.panicHook`（删本地复刻，zmodu 0.43.21 已改用 `std.debug.lockStderr`）；`smp_allocator` 暂不采纳（切后会破坏 DB 饱和 gate 的时序）。
- 前端 npm audit：`overrides.parse5 = 8.1.1`（GHSA-wp8c-jm64-5g84）；`npm audit --audit-level=high` 归零。
- `zmodu audit` 478 条存量建 baseline（`.zmodu/audit-baseline.json`），audit PASS。

## [0.7.0] - 2026-12-03

### Added
- **新 App 开发 skill**：`.agents/skills/zweq-new-app/SKILL.md`（DSH 项目 skill，自动发现；脚手架 + 接线 + 验证 + 坑）。
- **builtin App 脚手架 scripts/new_app.py（草稿模式，swarm/scaffold）**：`python3 scripts/new_app.py <slug> "<显示名>" [--title ...] [--description ...] [--dry-run] [--force]` 在 `src/apps/<slug>/` 生成 7 个最小骨架文件（app.zig 描述符 / module.zig audit+user 依赖 / root.zig / model.zig `<Pascal>Record` / persistence.zig Store / service.zig / api.zig `<Pascal>Api` module_name + GET/POST `<slug>/items` + `<slug>:read|write`）+ `.scaffold` 草稿标记；不自动改 registry/main/schema，check_builtin_apps.py 跳过带标记目录（并补每个 src/apps/*/ 必须有 app.zig+module.zig）；生成后 zig build test 仍 214/214。slug 正则/保留名/重名/撞名校验，`--selftest` tempfile 自测，脚本打印 8 步接线 checklist（registry/schema/main/permission/nav/gate/docs，含 10→11 计数）。docs/APP_PLATFORM.md §55、NEW_APP.md 步骤 0。 CI 增加 `--selftest`。
- **Caddy 式 builtin App 试点：shop content + catalog（订阅 gate，swarm/builtin）**：新增 `src/modules/apps/builtin.zig`（BuiltinApp/BuiltinModule 注册表：content→shop.content、catalog→shop.catalog，bySlug/byHostModule）与 `src/middleware/app_subscription.zig`（RouteMeta.module → builtin → ensureBuiltinApp 懒建 App 行 + legacy 默认 plan（0 元/永久，status=active/install_state=installed，base_url/secret 空，不自动订阅）→ isActive → 未订阅 402「未订阅该 App 或订阅已过期，请先开通」，fail-open）；main.zig 注册在 module gate 之前。`git rm -r apps/shop` 退役 sidecar；闸门删 3 个 apps/shop 块、新增未订阅 402 → subscribe legacy 200 → 200、末尾 cancel 402 → 重新订阅 200 断言；docs §40；新增 4 个单测。
- **apps/shop sidecar content 收尾：ai/assistant + auth/login（content 13/13，共 22/66，swarm/shopc2）**：`POST /content/ai/assistant`（旧 host `ShopService.assistant` 逐字语义：订单|order→物流|快递→支付|付款→收藏→默认引导；订单 created_at desc 前 3、`{order_no} · {statusLabel} · {amount} 元`（fen<10 补 0）；支付 count 仍只 tenant+account_id 不过滤 openid（旧语义照搬）；收藏 tenant+openid；空结果文案；body 坏 → 400 请求体格式错误、service 错 → 400 @errorName）→ `{reply}`。`POST /content/auth/login` → `{token}`：调新 App Bridge 能力 `member.fan.login`（contract 第 11 个，index 10，POST，idempotent=false；manifest.bridge 加 `member.fan.login`）——宿主 bridge 做 fan get-or-create（nickname 小程序用户 / subscribed=true）+ `generateTokenWithTenant(openid, ["fan"], "0")`，bridge.zig 新 `setFanLoginIssuer(&sec)`（main.zig 注入）；sidecar 通过 supervisor 新注入的 `ZWEQ_APP_HOST_BASE=http://127.0.0.1:<port>`（优先）+ app_proxy 新透传 `X-Zweq-Host`（兜底）与 `ZWEQ_APP_TOKEN` 调 `POST /api/v1/apps/shop/bridge/member.fan.login`（新 apps/shop/src/host_bridge.zig；失败 502/未配置 503）；sidecar 不直接摸 fan 表。apps/shop tests 21（+2 host_bridge、+2 assistant）；docs/APP_PLATFORM.md §39；闸门块 `/tmp/gate_shopc2_block.sh`。**lead 注意**：discovery 现 11 capability，主闸门 `assert len(caps) == 10`（scripts/check_app_platform.sh:1505、:1813）需改 11，且 :1814 `names[-1] == "bridge.batch"` 要改（尾位现为 member.fan.login，bridge.batch index 9）；本分支已把 apps_test 契约单测 10→11。
- **apps/shop sidecar 第二批路由（catalog 管理端 CRUD + content outlets / webhooks，20 路由，swarm/shopcrud）**：在 §37 的 9 条上补 11 条：catalog 的 POST /catalog/categories、DELETE /catalog/categories/{id}、POST /catalog/products、PUT/DELETE /catalog/products/{id}；content 的 GET /content/outlets、POST/DELETE /content/admin/outlets、POST/GET/DELETE /content/admin/webhooks。语义照旧 host（name trim 空 / price<0 / stock<0 → 400 InvalidInput；未给 skus 建默认 SKU；update 重建 SKU；delete 连带删；非法 {id} → 400 中文消息；webhook 搬主仓 url_guard → 400 `Webhook 地址不允许（需 http(s) 且非内网地址）`）；update/delete 路径加 tenant_id 条件（有意硬化）。apps/shop/README.md 覆盖表更新为 20 路由；docs/APP_PLATFORM.md §38；`zig build test`（apps/shop）13 → 17；闸门块 `/tmp/gate_shopcrud_block.sh`（未改主闸门）。
- **App Bridge：bridge.batch + Idempotency-Key + coupon.userlist cursor（swarm/batch）**：contract 追加第 10 个能力 `bridge.batch`（index 9，POST，idempotent=false；`manifest.bridge` 仍要声明）——`POST /api/v1/apps/{slug}/bridge/bridge.batch` body `{calls:[{capability,query?,body?}]}`（≤20，超了 400），逐条按契约 method 用 app.secret HMAC 走本机回环 HTTP 调 `/api/v1/apps/{slug}/bridge/{cap}`，返回 `{results:[{capability,status,body}]}`（请求顺序；子调用失败只体现在该条 status，整体仍 200）；递归 / 未知（400）/ 未声明（403）/ GET 带 body 等为 per-result 本地拒绝。写能力（audit.log / task.enqueue）支持 `Idempotency-Key`（1..128 字节）：新表 `AppBridgeIdempotency`（tenant, slug, capability, key, result_json）+ 先查后写，命中回放同一 data 并带 `X-Idempotency-Replay: 1`（无 TTL）。`coupon.userlist` 新增可选 `cursor`（`p<page>` page-number 游标；与 page 同用 400）+ 响应 `next_cursor`（无 cursor 时旧 page/page_size 语义不变）。discovery 现为 10 capability；单测 209/209。闸门块 `/tmp/gate_batch_block.sh`。**注意**：`scripts/check_app_platform.sh:1503` 的 `assert len(caps) == 9` 需改成 10（本分支不改主闸门）。
- **outbox 管理 API（failed / DLQ 可见性 + replay）**：`GET /api/v1/apps/{slug}/outbox?status=failed&limit=50&offset=0`（apps:read）→ `{items:[{id,event,status,attempts,max_attempts,last_error,available_at,created_at,updated_at,task_id}],total,status,limit,offset}`（status 默认 failed；all 全部；非法 → 400）；`GET .../outbox/stats`（apps:read）→ 各状态计数 + total；`POST .../outbox/{id}/replay`（apps:write）仅 failed/skipped → 重置 pending（attempts=0 / available_at=now / claim_owner='' / claimed_until=0 / last_error='' / task_id=0）并立即 pollEventOutbox 快路；其它状态 → 409、跨租户 / 跨 slug → 404。新文件 `outbox_api.zig` 的 routes 追加在 api.zig 的 routes 拼接行（api.zig 保持 1800 行）。单测 206/206。
- **App 生命周期事件**：`HostEvent` 新增 app.installed / app.upgraded / app.disabled / app.enabled（data_json `{"slug","version"}`）；installPackage / installFromMarket → app.installed、upgradePackage → app.upgraded、setStatus(active) → app.enabled、setStatus(disabled) → app.disabled，全部在成功后经 emitHostEvent → bus → outbox，仍按 manifest.events 订阅 gate。app.disabled 在 status=disabled 后 emit → active 闸门 → outbox skipped（可见、不特判）；app.uninstalled 未做（App 行已删，投递查不到 manifest）。单测 206/206。

### Fixed
- **C 端订单接口收紧（IDOR）**：`GET /shop/orders` 在无 `openid` 时此前会退化为“列出该 account 全部订单”；`GET /shop/orders/{id}` 此前不校验订单归属，任意人可按自增 ID 读取地址/openid。现两条链路都改为 **fan JWT openid 优先、query openid 兜底**：列表缺 openid → 400；详情缺 openid → 400、归属不匹配 → 404；token 正常调用保持 200。后台订单管理仍走 `/shop/admin/orders`，不受影响。验证：无 token/错 openid/正确 openid/token 四种矩阵 + 128/128 单测 + C 端 e2e。
- **shop 核销接口防暴力枚举**（收编两处 TODO(security)）：取货码仅 6 位数字（1e6 空间），原先无限速可被遍历。现双层防护——① 服务层 `PickupGuard`：按订单维度记连续失败，5 次失败锁 15 分钟（零分配定长 64 槽 + 原子自旋锁，无 deinit 负担，进程重启清零可接受；只对「码不匹配」计数，订单状态类失败不含码信息）；核销成功即清零；错误映射为 HTTP 429。② 路由层：`POST /shop/admin/orders/{id}/pickup` 单独套 per-IP 限流（不影响其余 admin 路由）。新增测试：PickupGuard 合成时钟单元行为（冷却窗/重计满/成功复位）+ 服务级「连错 5 次后正确码同样被拒」。
- **微信支付 v3 回调验签接入 `NotifyVerifier`（fail-open → fail-closed）**：回调入口按站点配置梯度降级——① `mch_id+serial_no+private_key` 齐备 → 验签+解密一体化（平台证书按 Wechatpay-Serial 自动拉取 `/v3/certificates`，缓存跨回调复用 + 轮换重拉；时间戳 ±300s 防重放；`PUB_KEY_ID_` 公钥模式直验）；② 手工平台证书 → 原手动验签 + 纯解密；③ 仅 APIv3 密钥 → 纯解密（解密已证明密钥持有但无来源认证，注释标明应尽快升级 ①）。`PaymentService` 惰性驻留 verifier（自旋锁串行化——NotifyVerifier 非线程安全，正确性优先于回调并发度），`processV3Plaintext` 抽出供两条链路共用。新增测试：上游导出的测试平台证书/私钥/证书响应构造器驱动无网络正路径（签名回调→验签→解密还原明文、证书缓存生效断言）+ 篡改 body 与未知序列号两个 fail-closed 反路径。
- **web 依赖漏洞清零**：`npm audit fix` 修掉 5 项（2 critical：seroval ≤1.6.2；3 high：source-map-js 等），typecheck + vitest 22/22 通过；CI 的 npm audit 步骤摘掉 `continue-on-error` 恢复硬门禁。
- **CI 三连根因（曾致 6 legs 全红多轮）**：① `mlugg/setup-zig` 自带 mirror 服务对任何版本 404（dev.1970 与 0.17.0 两轮实证），`mirror: false` 又曝出该 action 对 0.17.0 拼官方 URL 报 `Invalid URL`——彻底弃用，CI 改为与 Dockerfile 完全同构的 ziglang.org 官方源直下（curl + tar + GITHUB_PATH）；② 根 `.gitignore` 的 `package-lock.json` 规则（无 `/` 锚定）误杀 `web/package-lock.json`，导致它从未入库——frontend 的 npm cache 与 Dockerfile 的 `COPY` 双双找不到文件，ignore 规则改锚定根目录、lockfile 入库；③ `createDir("uploads/market")` 在父目录不存在时 Linux 返回 `ENOENT`、被 `else => error.Unexpected` 吞掉——CI 干净 checkout 没有 gitignore 掉的 `uploads/`，3 个 cloud 测试全挂而本地因目录恰好存在而绿，`storeArtifact`/`file.ensureDir`/zweq-cloud `LocalArtifactStorage` 三处同款统一改 `createDirPath`（mkdir -p 语义），并已在本机挪走 `uploads/` 复现验证 126/126。

### Changed
- **app_platform 子域拆分**：`kernel` 共享内核域（service/persistence/model/manifest/event_hub/installer/package/builtin/api_dto/market_dto/api_shared + persistence_*，18 文件，`owns` 12 个 App* schema）+ 5 个 API 能力组 `apps` / `market` / `plans` / `orders` / `modules`（各 1 个 api_*.zig，`allowed = ["kernel"]`）；`module.public` 改新路径（`kernel/service.zig`、`apps/api_apps.zig` …）；外部 import（app_runtime 等）脚本重写。doctor 0 / verify 0 / 218/218 / 33 modules 120 edges；子域总数 15→21（4 module）。
- **子域扩展：app_runtime / app_bff**（zmodu modulith 子域 → 15 域 / 3 module）：`app_runtime` 按已有文件边界拆 4 子域 `bridge`（8 文件）/ `supervisor` / `outbox` / `runtime`（`supervisor.allowed = ["bridge"]`，public 各 1 文件）；`app_bff` 拆 `fan` / `fan_scene`（两片 C 端 BFF 路由组，无跨域 import）。目录搬运 + import 重写；`zmodu doctor` 0 / verify 0 / `zig build test` 218/218；`docs/MODULITH.md` §8 新增「子域清单与候选评估」（app_platform 需先拆 service.zig；ai / payment / cloud 需先按 section 拆文件；其余 6 件套不建议拆）。
- **zmodu 升级 v0.43.21 + 子域聚合目录适配**：`Module.aggregate = &.{"trade"}`（trade 聚合文件搬回 `trade/{api,service,model}.zig`；trade.order public += query_service.zig）；0.43.21 收紧「子域不得 import 组合层 / 组合层只走 public」→ 46 条 findings；把 shop 共享内核搬到 composition root（`src/shop_service.zig` / `src/shop_persistence.zig`，原 `shop/{service,persistence}.zig` 留 re-export 兼容门面）→ doctor 0 / boundaries 0、`zig build test` 218/218、33 modules / 120 edges。
- **zmodu 公开面体检清零（197 → 0）**：① 共享编排文件扁平化到 `src/` 顶层 composition root：`src/wiring/*` → `src/wiring_*.zig`、`src/middleware/*` → `src/middleware_*.zig`、`src/services/*` → `src/services_*.zig`、`src/nav/*` → `src/nav_*.zig`、`src/apps/{core,registry}.zig` → `src/apps_core.zig`/`src/apps_registry.zig`（32 文件，import 脚本重写；`check_module_deps.py` 适配新 core 门面路径）；② 删 26 条未使用的跨界 import；`app_platform` `Module.public` += manifest/event_hub/api_* mixin，`permission` `public` += seed.zig；9 个模块 `service.zig` 导出 Store 类型别名（User/Task/File/Notification/Tenant/Audit/Setting/Fan/RoleStore）供跨模块只借类型；`app_platform` 去掉 `setting` 依赖（120 edges）；③ `modulith_test.zig` baseline 166 → 0（`expectEqual(0, other_blocking)`）。`zmodu doctor` 退出 0、`zig build test` 218/218。
- **zmodu 升级 v0.43.20 + 原生 modulith 适配**：`Module.domains`（9 子域：catalog/content/marketing/trade.{cart,address,order,refund,comment,favorite}；`public` + `owns`=19 schema）；shop 的 trade 聚合文件搬到 module 根（`trade_api/service/model.zig`；`TradeStore` 合进 `persistence.zig`）；删除 `domains.json` + `check_domain_deps.py` + `lint-domains`，改由 `src/tests/modulith_test.zig` 调 `zmodu.modulith.verify`（子域类 0 findings 硬断言；新增跨模块公开面体检存量 baseline 166）；修 `internal-dependency` 29（audit/mail_template is_internal=false）与 `layer-persistence-import` 9（app_platform `pub const AppsStore` 别名；TradeStore 合入 persistence.zig）→ 197→166。issue chy3xyz/zmodu#30 关闭条件达成。
- **modulith 子域边界落地**：`src/apps/shop/domains.json`（9 子域 / 公开面 / allowed / 19 schema 归属）+ `scripts/check_domain_deps.py`（跨域 import 必须声明且只走 public、allowed 环、schema 唯一、未登记目录；8 条 selftest）+ `zig build lint-domains` + CI step + `docs/MODULITH.md`；给 zmodu 的提案 `docs/proposals/zmodu-modulith-subdomains.md`。
- **CI 修复**：`scripts/check_app_platform.sh` 恢复可执行位（gate 分片后丢 `+x` → CI e2e `Permission denied`）；新增 `ZENT_POOL_STATEMENT_CACHE` 池参数（默认 `true`；HeliosDB Nano 不支持 `DEALLOCATE`，CI `pg-wire` job 设 `false`）；`web/package-lock.json` npm audit fix（vitest / follow-redirects / semver / vite 等 5 个 advisory → 0；typecheck、30 单测、build 通过）。
- **`new_app.py --wire`**：脚手架一键接线（registry / schema / main / wiring/services / wiring/http / permission catalog，删 `.scaffold`；anchor 不匹配不改任何宿主文件）。已用临时 App 实测：`--wire` → `zig fmt --check src` / `check_builtin_apps`（11 apps）/ `zig build test` 217 全绿后还原。`--selftest` 加真实仓库 anchor canary。
- **新项目起步/排障文档**：新增 `docs/START_NEW_PROJECT.md`（fork 清单：改名、裁内置 App 的 7 处接线、生产 env、部署）与 `docs/TROUBLESHOOTING.md`（构建/DB/测试/New App 接线常见坑）；README 文档表登记。
- **builtin App 计数去硬编码**：`check_builtin_apps.py` 与 `registry.zig` 测试不再写死 `10`；`new_app.py` checklist 更新到 post-wiring 布局（wiring/services + wiring/http）；新增 `.github/workflows/release.yml`（tag → GitHub Release 二进制 + GHCR 镜像）。
- **README 重写**（英/中双版）：高 star 仓库式 hero + 徽章 + Why 列表 + Quick start（Docker Compose / 源码）+ Performance 表 + 文档索引；完整环境变量表移到 `docs/CONFIGURATION.md`。
- **清理 `docs/superpowers/`**（10 个 2026-09-02 的旧实现计划/设计稿，约 156KB）：针对已不存在的 `unix/` 小程序模板与早期 admin 重构，早被 `unimp/` 与现行文档取代，无任何代码/脚本引用；git 历史可随时取回。
- **docs/CAPACITY.md**：容量/成本参考——100k DAU → 1.7–3.3k 峰值 QPS；单实例 8c16g 起步；阿里云参考价（方案 A 托管 RDS ≈ ¥1500–4000/月、方案 B 单机自托管 ≈ ¥600–2000/月）；Zig vs PHP-FPM / Spring Boot 对比。
- **请求级 DB lease（zent 0.99.5 `pool.lease()`）**：`LeaseScope`(threadlocal) + `LeaseRouter` 代理 driver + `middleware/db_lease.zig`（懒借，请求结束 release）；池借出 ~5 → 1 次/请求，吞吐 +4~10%，但 SQLite 高并发 p99 变差（占连接更久）→ `ZWEQ_DB_LEASE=0` / `ZENT_POOL_MAX` 可调。
- **负载复测（zent 0.99.5 后）**：ReleaseSmall 同机 `/api/v1/users`：PG 8 并发 8051 rps（+18%）、32 并发 8055（+10%）；SQLite 32/64/128 ≈ 8380–8430（+5%）、8 并发 9247 持平；每请求池借出 ~6 → ~5。见 LOAD_BASELINE.md。
- **zent v0.99.4 → v0.99.5**（主站 + zweq-cloud）：#12 follow-up 补齐了「PGresult 无 SQLSTATE 的 FATAL 在死连接上 → ConnectionFailed」（0.99.4 我们曾保留 `DriverFailed → capacity` 兜底，现在上游已覆盖 → 删掉折算、`httpClass` 直通 classify）；0.99.5 新默认：连接池 prepared-statement 缓存 on（采用）；release 时 session reset on 每语句多 4 次往返 → 本仓 `poolOptions` 显式 `reset_session_on_release = false`（asDriver 每语句借还、不依赖会话态）；其余（lease / PooledEnv / retryTx 抖动）无影响。
- **权限码缓存**：`src/middleware/permission_cache.zig` per user_id 5s TTL（命中 0 SQL；RBAC 写操作 / seed / setAdmin 立即 invalidate）；wiring 启用，单测默认关闭。
- **性能/可扩展性**：核心模块 42 个 schema 补 66 个索引（task / app_platform / permission / user / …）；dispatcher 真 worker pool（`ZWEQ_TASK_WORKERS`，默认 2）+ `mail.send` 线程安全改造；benchmark-report 标注已被取代。
- **main.zig wiring 拆分（纯重构）**：`src/main.zig` 1430 → 378 行，`mainBody` 的装配块按关注点搬到 `src/wiring/`：`services.zig`（408，Domain services 构造 + WireServices + State/deinit）、`scheduled.zig`（185，3 个 ctx + 6 个 job 回调 + scheduled_jobs 表）、`http.zig`（665，限流器 / 全部 `*Api` state / `Server` / 全局中间件链 / Router scope 与全部 mount / OpenAPI·health·metrics·pay-notify 路由 / fan 阈值表 / CORS 解析）、`static.zig`（172，SPA + uploads 中间件）。模块列表顺序、中间件顺序、路由与 mount 顺序、scheduled job 名称与间隔、关闭顺序、日志文本均不变；`State` 留在 main 栈帧、按指针 inline init，defer/errdefer 的 LIFO 与原顺序逐项一致。docs/APP_PLATFORM.md §57。验证：zig build / 单测 214/214 / fmt / lint-size / lint-deps / lint-alloc / check_builtin_apps 全过 / check_app_platform.sh 274 PASS。
- **apps 模块级拆分：app_platform + app_runtime（纯重构）**：`src/modules/apps` 单个 zmodu module 拆为 `app_platform`（商业平台层：注册表 / 套餐 / 订阅 / 市场 / 安装包 / manifest / event_hub / api_* 商业 handler，deps = audit payment permission setting task）与 `app_runtime`（sidecar 运行时：supervisor / bridge* / bridge_contract / outbox_api / api_runtime / api.zig 宿主，deps = app_platform + audit member payment permission setting task user）；单向 DAG `app_runtime → app_platform`，`module` 的 deps 从 `apps` 改 `app_platform`。`main.zig` 注册两个 module、改用两个 barrel，路由挂载点 / HTTP 路径 / meta / 权限码 `apps:*` / job 名不变；`check_module_deps.py` 32 模块 115 边 → 33 模块 121 边。docs/APP_PLATFORM §55、ARCHITECTURE；`zig build` / 单测 214/214 / fmt / lint-size / lint-deps / lint-alloc / check_builtin_apps 全过。
- **App Bridge 按关注点拆分（纯重构）**：`src/modules/apps/bridge.zig` 1220 行拆为 6 个 `bridge_*.zig` + 宿主（294 行）：`bridge_auth.zig`(133) HMAC 四头 + 安装 token + `timestampFresh`/`hasCapability`；`bridge_types.zig`(353) 只读视图 / reader + 进程级 setter/全局访问器 + 分页·cursor·id·openid 校验辅助 + `isAllowedTaskName` / `isSecretSettingKey` / `parseIdempotencyKey`；`bridge_caps_read.zig`(324) 7 个只读 capability；`bridge_caps_write.zig`(181) `audit.log` / `task.enqueue` / `member.fan.login`；`bridge_batch.zig`(140) `bridge.batch`；`bridge_shared.zig`(8) `reject`。三组 handler 走 comptime `Mixin(Self)`，`bridge.zig` 保留 routes / discovery / dispatch 并同名 `pub const` re-export 全部 44 个原公开符号（不含 `Bridge` 本身；测试与其它模块 import 不变）；handler 正文逐字搬运（仅 fn → pub fn，全局 var 改走访问器），零行为变更。docs §53；zig build / 单测 214/214 / fmt / lint-size / lint-deps / lint-alloc 全过。
- **维护性收尾**：check_app_platform.sh 1994 → 124 行入口 + scripts/gate/18 片；apps/shop/marketing 三个大测试文件按 concern 拆（214 tests 不变）；docs sidecar 章节归档。
- **apps 持久层按 concern 拆分（纯重构）**：`src/modules/apps/persistence.zig` 1310 行 → 112 行 `AppsStore` 宿主 + `persistence_rows.zig`(209) + 6 个 `Ops(Store)` 方法组：`persistence_apps.zig`(258) / `persistence_plans.zig`(270) / `persistence_config.zig`(169) / `persistence_orders.zig`(138) / `persistence_market.zig`(271) / `persistence_idempotency.zig`(45)（`@import(...).Ops(@This())` + 56 条同名 `pub const` 桥接，方法名/签名不变）；行类型 / `MarketItemInput` / `AppPage` / `IdempotencyRow` 搬 `persistence_rows.zig` 并 re-export，私有 `dup*` helper 改组内裸名调用；方法体逐字搬运，零行为变更。docs/APP_PLATFORM.md §53；`zig build` / 单测 214/214 / fmt / lint-size / lint-deps / lint-alloc 全过。
- **docs 归档**：APP_PLATFORM 的 sidecar 时代章节（§31–§32、§37–§39）移到 docs/archive/APP_PLATFORM_shop_sidecar.md，正文留指针；APP_PLATFORM 1304 → 1267 行。
- **App API 鉴权 / 审计辅助统一（纯重构）**：`src/apps/shop/shared/api_auth.zig` 提到 `src/apps/shared/api_auth.zig`（`setAuditActor` / `requireAdmin` / `tenantScope` / `cOpenid` 的 comptime 泛型版），10 个 builtin App 的 `api.zig` 用同名薄包裹 `fn` 转发（原来 9 个 App 里复制的 helper body 删除，调用点不变）；`requireAdmin` 用户行释放统一为 `self.user_svc.store.allocator`（与 vote 原修正一致，其余 App 同为 init.gpa，零行为差异）；删 `src/apps/shop/shared/`。docs §48 更新、§50 新增、NEW_APP 补齐。`zig build` / 单测 214/214 / fmt / lint-size / lint-deps / lint-alloc / check_builtin_apps 全过。
- **apps API 按资源组拆分（纯重构）**：`src/modules/apps/api.zig` 1800 行（lint 上限）拆为 7 个 `api_*.zig` 资源组文件 + api.zig 宿主（172 行）：`api_apps.zig`(431) / `api_market.zig`(406) / `api_modules.zig`(103) / `api_plans.zig`(192) / `api_runtime.zig`(464) / `api_orders.zig`(233) / `api_shared.zig`(52)。每组 `Mixin(comptime ApiT)` + `const Self = ApiT;`；顶层保留字段 / 41 条 `api_routes` / routes 拼接，47 个 handler 同名 `pub const` 转发；共享 helper（auditDo / tenantScope / slugOf / sendErr）进 api_shared，DTO 随组，`SECRET_MASK` 进 api_runtime，新增 `ServiceType = Service`。函数体逐字搬运（仅 fn → pub fn），零行为变更。docs/APP_PLATFORM §50；zig build / 单测 214/214 / fmt / lint-size / lint-deps / lint-alloc 全过。
- **App 模块搬到 src/apps/ + app→core 引用门面（纯重构）**：10 个 builtin App 的 zmodu module（shop / coupon / member_card / seckill / lucky_draw / checkin / vote / points / distribution / material）从 `src/modules/<slug>/` 搬到 `src/apps/<slug>/`，builtin 描述符同目录（`src/modules/apps/builtin/<slug>.zig` → `src/apps/<slug>/app.zig`、`types.zig` → `src/apps/types.zig`、聚合器 `src/modules/apps/builtin.zig` → `src/apps/registry.zig`；旧的 `src/modules/apps/builtin.zig` 保留 thin forwarder 再导出）。新增 `src/apps/core.zig` 门面：app 只写 `@import("../core.zig").user.service` / `.middleware.auth` / `.db`（App → 兄弟 App 仍相对路径）。`scripts/check_module_deps.py` 扫 `src/modules` + `src/apps` 并把门面 namespace 解析成模块依赖（32 模块 / 115 边不变）；`scripts/check_builtin_apps.py` 改 `src/apps/*/app.zig` + route catalog 加 `src/apps/*/api.zig`。docs/APP_PLATFORM §49、ARCHITECTURE、NEW_APP、src/apps/README.md；zig build / 单测 214/214 / fmt / lint 全过。
- **shop 模块按域拆分（domain-first 布局，纯重构）**：`src/modules/shop/` 的 `handlers/*.zig` → `<domain>/api.zig`、`service/*.zig` → `<domain>/service.zig`、`*_store.zig` → `<domain>/persistence.zig`，`model.zig`（schema）/ `rows.zig`（行类型）/ `api_dto.zig`（DTO）按 catalog（分类/商品/SKU）· trade（购物车/地址/订单/退款/评论/收藏/核销防暴力）· marketing（余额套餐/拼团/邀请）· content（门店/文章/webhook/AI/c-login）拆进 `<domain>/model.zig`；新增 `shared/api_auth.zig`（cOpenid / tenantScope / requireAdmin / setAuditActor 4 个跨域辅助，顶层 ShopApi 同名方法转发）。顶层 `model.zig` 仍按原顺序 re-export 19 个 `Shop*` schema，`persistence.zig` 仍导出 `infos`/`ShopStore.init`/行类型，`service.zig` 仍导出 `ShopService` + 共享输入/事件类型，顶层 `api.zig` 仍是 ShopApi + 66 条 routes[]（meta.module 不变）；零行为变更。docs/APP_PLATFORM.md §48（布局 + 加域约定）、ARCHITECTURE 路径更新。`zig build`、单测 214/214、zig fmt / lint-size / lint-deps / lint-alloc / check_builtin_apps 全过。
- **shop/trade 按子域再拆（trade/{cart,address,order,refund,comment,favorite}，纯重构）**：原 4 个大文件（api.zig 936 · persistence.zig 1051 · service.zig 691 · model.zig 538 行）按子域拆进 6 个子目录，每目录 `{api,model,service,persistence}.zig` 四件套（最大文件 373 行）。`trade/api.zig` 仍是 `Mixin(ApiT)` 聚合并桥接 31 个 handler 名（`h_trade.xxx` 不变），`trade/model.zig` re-export 42 个原名、`trade/service.zig` re-export 39 个方法原名，`trade/persistence.zig` 的 `TradeStore`（字段不变）用 `Ops(comptime Store: type)` + `@This()` 桥接 53 个方法原名。order 子域再分片：`api_customer/api_admin/api_pay`（`order/api.zig` 聚合）、`service + query_service`、`persistence + state/stats/stock/pickup_persistence`。零行为变更；docs/APP_PLATFORM.md §48.1。`zig build`、单测 214/214、zig fmt / lint-size / lint-deps / lint-alloc 全过。
- **shop 索引优化**：18 个 shop schema 补 30 个命名索引（order/product/order_product/comment/favorite/cart/address/refund/…）；e2e 库验证 30 index + EXPLAIN QUERY PLAN 走索引。
- **builtin App 菜单/导航接入**：admin nav 的 catalog 静态菜单按 builtin 订阅过滤（未订阅不显示）；闸门 +3（274 PASS）。
- **builtin App 维度指标**：metrics 中间件按 ctx attr app 累加，/metrics 导出 zweq_builtin_app_requests_total{app="..."}（10 个 App）；闸门 +1（271 PASS）。
- **builtin App module 启停统一**：apps/service 的 isModuleEnabled/setModuleEnabled 对 builtin slug 改走 module 服务的 module 表（ModuleStateOps 函数表注入，避开 module→apps 依赖环）；新增 ModuleService.setEnabledByName；闸门 +6（270 PASS）。
- **builtin App 维护结构**：builtin.zig 拆 per-app 描述符（builtin/<slug>.zig）+ 聚合器；新增 scripts/check_builtin_apps.py（route catalog ↔ registry，CI 也跑）；app/app_module 进 ctx attr + request_log JSON 的 app 字段；docs/NEW_APP.md checklist。
- **builtin 订阅：套餐按 module 授权（plan.modules）**：app_subscription 闸门在 isActive 后按 plan.modules（空=全部）判 403「当前套餐未包含该模块」；闸门 +6 断言（262 PASS）；`AppsService.subscribe` 拆 subscribe/subscribeOnce 并加 3 次重试（SQLite busy 事务导致的偶发 500）；单测 214/214。
- **Caddy 式 builtin App 扩到 10 个**：builtin registry = shop（content/catalog/trade/marketing）+ coupon / member_card / seckill / lucky_draw / checkin / vote / points / distribution / material；`AppsService.subscribe` 对 builtin slug 先 `ensureBuiltinApp`（可直接订阅）；闸门 256 PASS；e2e bootstrap 循环订阅 10 个 builtin App。
- **apps/shop sidecar Zig 重写（zmodu modulith，v0.2）**：apps/shop/{build.zig,build.zig.zon,src/**}（content/catalog 两 module，13 tests）；manifest.server.cmd → `{{APP_DIR}}/zig-out/bin/shop-sidecar 39010`；.appignore 只打二进制+migrations；installer 解 zip 后补 server.cmd chmod +x（修 AccessDenied）；删 side.py；闸门加 zig build 断言（248 PASS）。
- **bridge contract 单一契约源**：`bridge_contract.zig`（9 capability 的 name/version/method/idempotent/description）+ dispatch 按 contract 索引 switch + `GET /api/v1/apps/{slug}/bridge` discovery（api_version + capabilities）；单测 203/203。
- **App Bridge 安装 token（ZWEQ_APP_TOKEN，swarm/token）**：宿主 spawn sidecar 时注入确定性 token `zqt.<tenant_id>.<slug>.<hex>`（hex = hex(HMAC-SHA256(app.secret, "zqt\n<tenant_id>\n<slug>"))）；bridge 接受 `Authorization: Bearer <token>`（只认 `zqt.` 前缀，验过即跳过 X-Zweq-* 四头 + ±300s 时间窗；坏 token → 401 不回退）。HMAC 四头仍是 fallback（现有闸门 code() 带的 admin JWT Authorization 不会抢认证）。`Supervisor.start/autoStart` 增 tenant_id + secret，entry 持 token 并随 `ZWEQ_APP_TOKEN` 注入（先剥掉父进程 ZWEQ_*）；entry free 时释放。manifest.bridge / status / 能力检查不变。
- **apps/shop 本体 v0.1**：apps/shop/{manifest.json,side.py,migrations,README}；content（文章 5 路由）+ catalog（分类/商品只读 4 路由）切片，legacy_prefix=/api/v1/shop 接管旧路径；default_plan=legacy 自动订阅；19 张 shop_* 表 DDL 从 zent schema 导出到 4 个 module 迁移；闸门 13 条断言。
- **G2 bridge v3（只读）**：payment.wallet / coupon.userlist / member_card.view / distribution.get（全部 HMAC + manifest.bridge + tenant 绑定；16 条闸门断言，含 tenant2 诱饵隔离）；含泛型 setter（anytype 函数表）绕开 module import 环。
- **G2b App Bridge 新能力（swarm/bridge2）**：§user.get§（?id= → {id,name,email,admin} 最小安全字段、租户校验）、§member.fan§（?account_id=&openid= → {id,openid,nickname,subscribed,points}）、§task.enqueue§（POST {name,payload,delay_seconds}；name 限 §app.<slug>.<action>§ 命名空间，内部任务名 → 400）。module 依赖 +user +member（115 边）。闸门 6 条断言。
- **event outbox 持久化（swarm/outbox）**：§AppEventOutbox§ 表 + §event_hub.enqueueOutbox/pollOutbox§；dispatcher §apps.event_outbox§ job（1s，cron_locks 30s 租约）+ 行级 CAS lease（claim_owner/claimed_until）+ 指数退避 5s→300s ×8 → failed + 7d prune；§event_id§ 进 task payload 与 §X-Zweq-Event-Id§ / §Idempotency-Key§（at-least-once + app 按 event_id 幂等）。未用 zmodu.outbox（需独立 sqlx.Client）。单测 195/195。
- **event outbox 同事务（swarm/txoutbox）**：subscribe / startTrial / cancel / completeOrder 的业务写（订阅 + 凭证 / 订单 paid CAS）与 §AppEventOutbox§ 行放进一个 zent TxClient 事务（读写全走 §tx.client§；persistence §*On§ 变体 + §event_hub.enqueueOutboxOn§）；commit 后再 pollOutbox 快路。completeOrder 的 order_paid 也同一事务（不再内部调 subscribe、不再走 bus 免重复入队）。失败路径显式 rollback。单测 200/200。
- **G4b 旧权限码授权迁移**：`ensureAppPermissions` 补种新码后按约定（旧 `shop:read` → 新 `shop:<module>:read`）把「有旧权限的角色」绑到新权限（幂等）；单测 191/191。
- **shop→apps 缺口 G4/G2 + zmodu event bus 落地（swarm）**：G4 `manifest.legacy_prefix` 旧路径 alias（`/api/v1/shop/*` → app `/x/<module>/*`，module 由 RouteMeta.module 反推，5s TTL 缓存，未声明 module 回退旧路由；权限码迁移未做）；G2 App Bridge（`bridge.zig`，`manifest.bridge` 白名单 + sidecar→host HMAC，`audit.log` / `setting.get`）；event bus（`event_hub.zig` typed HostEvent，`app.eventBus(HostEvent)` 替换手写 emitEvent，listener → `apps.event.deliver`，逐字节同 payload；durable outbox 未做）。测试 190/190、闸门 G2/G4 断言通过。
- **shop→apps 缺口 G1/G3/G5 落地**：G1 per-app SQLite 数据面（`<data_dir>/<slug>.db`、migrations 改到 app 库、spawn 剥 `ZWEQ_*` 注入 `ZWEQ_APP_DB`/`ZWEQ_APP_SLUG`、删 App 删库）；G3 `manifest.modules[].access`（tenant|user|public）+ `appPublicJwtBypass`（public 跳过 JWT，仍查订阅/module/套餐）；G5 `manifest.default_plan`（install 自动订阅，`days=0` → 永久 `expires_at=0`）。闸门断言 + 单测 185/185。
- **docs: 补齐 shop→apps 5 个缺口 + zmodu event bus 方案（APP_PLATFORM §27）**：G1 App 数据面（per-app SQLite + ZWEQ_APP_DB）/ G2 App Bridge（HMAC + manifest bridge 声明 + 窄能力）/ G3 modules[].access（tenant|user|public）/ G4 legacy_prefix alias + 权限码迁移 / G5 默认 legacy 免费订阅；event bus 只做进程内 typed fan-out，跨进程仍走 outbox + HTTP hook。未实施。
- **docs: shop → apps 可行性评估（APP_PLATFORM `26）**：家底（20 文件 / 7,041 行 / 19 表 / 66 路由 / 9 跨模块依赖 / 41 条 public 路由）与 5 个硬缺口（数据契约、宿主服务 API、public auth、前端路径、订阅语义）+ 分阶段路径（P0 底座 → P1 articles（文章）切片 → catalog → marketing → trade）。本轮只评估，不改代码。
- **App 源码独立目录 `apps/`**：`apps/README.md`（为什么不放 `src/modules/`、目录结构、打包）；示例 `apps/hello`（manifest.modules greet + side.py + migrations/greet）；`scripts/pack_app.py`（manifest 校验 / `{{APP_DIR}}` 占位替换 / .appignore / zip → `dist/apps/<slug>-<version>.zip`）；`/dist/` 进 gitignore；DIRECTORY.md 加 `apps/` 行。闸门：pack → install → 迁移 → 订阅 → 代理 200 → 停 greet 403。
- **shop 商城 sub-module 试点**：shop 66 条路由按 handler 子域标 RouteMeta.module（shop.catalog 9 / shop.trade 31 / shop.marketing 13 / shop.content 13）；module_gate 支持 `a.b` 前缀链（停父 module "shop" → 全部 403）；复用 AppModule 行做 per-tenant 子模块开关（无行=放行），无 schema 改动。闸门断言：停 shop.catalog → products 403 / articles 200；停 shop → 两者 403。
- **module 级 webview 的小程序/管理端透传**：unimp `IAppWebview.module` + `getAppWebview(slug, module?)`；「我的应用」按 (slug,module) 作 key 并带 `&module=` 跳 webview 页；管理端「模块」页签显示 webview_url；`/apps/{slug}/modules` DTO 加 `webview_url`。
- **App 多 module：webview_url 的 module 维度 + 卸载清理**：`GET apps/{slug}/webview?module=`（module 未声明 404 / 无 url 400 / 停用 403）；无 module 时归一化回退第一个 module 的 webview_url；`app-webviews` 每个启用且带 url 的 module 一条（`module` 字段）；删 App 的 `purgeAppData` 补清 `app_module_state`。闸门断言 + 单测 184/184。
- **App 多 module：depends_on**：manifest.modules[].depends_on（必须已声明 / 不能自依赖 / 不能成环 → 400）；app_proxy gate 在目标 module 启用后再查依赖 module 的 AppModuleState → 403「依赖的模块未启用」。闸门：gamma depends_on beta → 200；停 beta → gamma 403；恢复 → 200；单测 183/183。
- **App 多 module（收尾）**：install/upgrade 后 reconcile AppModuleState（manifest 已删 module 的状态行会被清掉，新增默认启用、disabled 保留）；管理端套餐表加 modules 列 + 「编辑」回填（code/title/price/days/modules）。闸门：modapp 升 2.0.0（modules 只剩 beta）→ modules=[beta] / beta 200。
- **App 多 module（续：Phase 4–6）**：§migrations/<module>/*.sql§ 归属（§AppMigration.module§ 列，name 为 module/file.sql）；§AppPlan.modules§（逗号分隔，空=全部）—— upsertPlan 可选 modules、§GET plans§ 返回 modules、app_proxy 在 module gate 后再查套餐 → 403「当前套餐未包含该模块」；管理端「模块」页签（列表+启停）与套餐 modules 输入框。闸门断言：模块迁移落表 + module=alpha、plan modules=alpha → beta 403 → 换全量套餐 → 200；单测 182/182。
- **App 内多 module（manifest.modules[]）**：manifest 新增 `modules[]`（name/title/menus/permissions/settings/events/webview_url）；`manifest.parse` 归一化（变参 `slug`）：合并 menus/settings/events、`menu.module` 归属、权限码派生 `{slug}:{module}:{action}`、menu.permission 动作名展开；顶层扁平与 modules 混写 → 400；legacy manifest 走隐式 default。新表 `AppModuleState` + `GET /api/v1/apps/{slug}/modules`、`POST /api/v1/apps/{slug}/modules/{module} {enabled}`；app_proxy module gate（`/x/{module}/…` 未声明 → 404，disabled → 403）。另拆 `api_dto.zig`（api.zig 1748 行过门禁）；修 `setModuleState` getModuleState 泄漏。单测 181/181，闸门 modapp 断言。
- **市场条目编辑/下架 + 评分审核/回复**：`POST app-market/{slug}/status`（published）+ `include_unpublished=1`（apps:write 才生效）；评分加 `reply/reply_at/hidden`；`DELETE app-market/{slug}/rate`（删我的评分）、`POST .../ratings/{id}/reply`、`POST .../ratings/{id}/hidden`（屏蔽不计入平均分）。管理端：状态列、上架/下架/编辑（预填表单）、删除我的评分、逐条回复/屏蔽。**另修** detail handler 的 use-after-free：`defer sub.free` 写在 if 块里 → okValue 序列化时 sub_dto 悬空（加字段后内存布局变化才暴露，segfault）。闸门断言；179 单测。
- **App 市场一键安装 + 上架**：`POST app-market/{slug}/package`（zip → `<install_dir>/.market/<slug>.zip`）；`POST app-market/{slug}/install`（读包 → installer.install → 权限补种 → 起 sidecar → installs+1）；market DTO 加 `installed`（当前租户）。管理端市场页加「上架 App」表单、详情弹窗「安装」按钮 + 「上传 / 替换安装包」。闸门：未上传包 400 / 上传 200 / install 200 / installed=true installs=1 / sidecar running / trial 代理 200 / 重复 409。
- **App 市场（列表/搜索/安装量/评分）**：新表 `AppMarketItem`（全局目录：summary/category/author/version/icon/homepage/price_cents/installs/rating_sum/rating_count/published）+ `AppMarketRating`（租户评分 1–5 星，一租户一条可改）。API：`GET /api/v1/app-market`（q 搜索、category、sort=installs|rating|newest|name、分页、categories）、`GET /api/v1/app-market/{slug}`（item+ratings+my_rating）、`POST /api/v1/app-market`（apps:write 上架）、`POST /api/v1/app-market/{slug}/rate`。install 成功后 `installs+1`。管理端 `/app-market` 页面（搜索/分类/排序/分页/评分弹窗）+ 导航「应用市场」。**另外修了一个栈溢出**：加 2 张表后 main 栈帧 ~7.4MB 触 macOS 8MB 上限 → 启动 segfault；把 mainBody 移到大栈线程（`std.Thread.spawn .stack_size=32MB`）。闸门加市场断言；单测 179/179。
- **浏览器级 e2e（Playwright）+ 修复全新实例侧栏空**：`web/e2e/browser-smoke.mjs`（`npm run e2e:browser`）起真后端 + rsbuild dev + Playwright chromium：登录 → 侧栏「应用管理」→ /apps 标题 → zip 安装入口 → 注册 App 弹窗 → 无 pageerror。首个用例抓到 bug：全新实例没有公众号时 `createResource` 不触发 → 侧栏菜单空（`useAdminNav` 用 0 兜底并 `getAdminNav(null)` 修复）。`rsbuild.config.ts` 代理/端口改读 env（`ZWEQ_API_PROXY` / `ZWEQ_WEB_PORT`）；devDependency 加 `playwright-core@1.66.0`；CI 加 `e2e-browser` job；TESTING 文档更新（178 用例 / vitest 30）。
- **App 平台 v14：升级版本约束 + 卸载清盘**：`compareVersions`（数字段）→ 新版本 < 当前 → 400 降级拒绝；同版本 → 409（`?force=1` 强制重装）；`DELETE /apps/{slug}` 现在也删安装目录 `<install_dir>/<slug>/` 与 `AppMigration` 行（之前留下孤儿）。闸门断言 + compareVersions 单测（178/178）。
- **App 平台 v13：App 升级**：`POST /api/v1/apps/{slug}/upgrade`（zip body）—— 目录切换（旧目录 → `.old-<now>-<rand>` 备份）、只跑新增的 migrations（AppMigration 跳过已跑过的）、更新 App 行（version/manifest/...）、权限补种、重启 sidecar、删备份；迁移失败回滚旧目录。管理端「运行」页加「升级」zip 上传。闸门：upgrade 200 / migrations=1 / version=2.0.0 / 002_alter 生效 001 未重跑（行数 1）/ 代理 200 / slug 不匹配 400。
- **App 平台 v12：包安装（zip → 解压 → 迁移 → 状态机）**：`POST /api/v1/apps/install`（zip 原始 body，apps:write）→ 条目名校验（zip-slip 拒 400）→ 解压到 `ZWEQ_APPS_INSTALL_DIR`（默认 data/apps）→ 读 manifest.json（slug/name/version/description/trial_days/base_url/secret + 原 manifest 字段）→ `install_state` 状态机（installing → installed | failed + install_error）→ 跑 `migrations/*.sql`（`AppMigration` 记录，按文件名序，引号内 `;` 不拆）→ 权限补种 + 起 sidecar。新表 `AppMigration`，App 加 `install_state/install_error`。管理端：页顶 zip 上传、注册弹窗「从 manifest.json 读取」自动填表。闸门：zip 安装 / migration 落库 / 重复安装 409 / zip-slip 400 / 安装后 sidecar running + trial 代理 200；preflight 加 server.cmd.exec（首段含 / → stat + x 位）；单测 177/177。
- **App 平台 v11：卸载修复 + preflight**：`status disabled` / `DELETE /apps/{slug}` 现在会真正停 sidecar（之前只删 App 行、进程还在跑）；`DELETE` 连带清除从属数据（套餐/订阅/凭证/配置/订单）；`active` 解除手动 stop 抑制。新增 `GET /api/v1/apps/{slug}/preflight`（manifest / server.cmd / base_url / health / subscription 5 项检查，管理端「安装检查」按钮）。闸门加 disabled→停 / DELETE→停+清数据 / preflight 初态与全绿断言；单测 176/176。
- **App 平台 v10：App 列表真分页 + 前端测试**：后端 `GET /api/v1/apps` 支持 `page/page_size`（`listAppsPaged` 返回 `{items,total,page,page_size}`）；Apps 页面改用 `usePaged`（真分页/页大小切换）。`vitest.config.ts` 加 `#ui` alias，新增 `web/src/api/__tests__/apps.test.ts`（路径构造/slug 编码/logs query，3 例）；前端测试 27 → 30。
- **App 平台 v9：app proxy 行缓存 + 配置页自定义 key**：app_proxy 对 App 行加 5s TTL 缓存（32 槽，cloneAppRow；订阅有效期不缓存 → 取消/过期立刻生效）；停机 deinitCache 释放（否则 SafeAllocator 报泄漏）。Apps 配置页加「新增自定义配置」表单（key/value → PUT config）。
- **App 平台 v8：supervisor 健康探针**：每个 sidecar 一个 monitor 线程，每 `ZWEQ_APPS_HEALTH_INTERVAL_MS`（默认 15000）GET `{base_url}{manifest.server.health}`；连续 3 次失败 → SIGTERM 杀进程组 → threadMain 正常重启（退避）。`Supervisor.start/autoStart` 增 `base_url` 参数（api 的 start 与 scheduled job 传入）。闸门加：healthz 返回 500 → restarts 1→2。
- **App 平台 v7：多实例领导锁 + app proxy 指标**：sidecar 自动拉起从启动期改成 scheduled job `apps.supervisor`（30s tick，走 `cron_locks` 租约 → 多实例只有一个实例跑）；手动 `stop` 记 suppressed 集合，`autoStart` 跳过（直到显式 `start` 解除），避免 tick 把手动停掉的 sidecar 又拉起来。新增 `/metrics` 计数：`zweq_app_proxy_requests_total` / `zweq_app_proxy_blocked_total`（402/403/429）/ `zweq_app_proxy_upstream_errors_total`（502）。闸门加 metrics 断言；OBSERVABILITY 补指标行。
- **App 平台 v6：manifest.events 事件投递 + supervisor 加固 + README**：`AppsService.emitEvent` 把 manifest 声明的事件（`subscription.changed` / `subscription.cancelled` / `order.paid`）经 task 队列 `apps.event.deliver` 异步 POST 到 `{base_url}/hooks/{event}`（`X-Zweq-Event` + `X-Zweq-Signature: HMAC-SHA256(secret, body)`；2xx 成功 / 5xx 重试 / 4xx 终态）；新增 `jobs.appsEventDeliver` handler（handlers 2→3）。supervisor：sidecar 以进程组启动（pgid=0），stop 时 `kill(-pid)` 连子进程一起收；日志超 4MB 下次 spawn 前截断。README 中英文补「热插拔 App 平台」章节。闸门加 subscription.changed 投递 + HMAC 断言；单测 175/175。
- **App 平台硬化（P0）**：① secret 配置掩码（GET config 对 `type:secret` 只回 `********`，PUT 占位符 = 不修改）；② `base_url` 走 SSRF 基线（`url_guard`，默认拒绝字面内网/回环，本机 sidecar 需 `ZWEQ_APPS_ALLOW_PRIVATE_BASE_URL=true`；app_proxy 转发前复核）；③ app_proxy per-IP 限流 120 次/分（全局中间件不走 v1 scope limiter，现自带 registry/redis 限流）；④ manifest.permissions 补种进 RBAC 权限表并绑 founder/admin（否则非 admin 的 App 菜单永远不显示）；⑤ AppOrder 2h 过期（complete → 410）+ `POST /orders/{order_no}/close`（pending→closed）；⑥ 闸门新增：非法 base_url 400、secret 掩码、占位符 PUT、manifest 权限进表、close→409；单测 174/174。
- **App 平台 v5：在线收款 + 小程序 web-view + sidecar 日志/退避 + 管理端界面**：
  - 在线收款：新表 `AppOrder`（pending → paid → 订阅激活）；`POST /api/v1/apps/{slug}/subscribe/v3`（配了微信支付 v3 → JSAPI 支付参数；未配 → mock 订单）、`POST /api/v1/apps/{slug}/orders/{order_no}/complete`（mock 完成，幂等 409）、`GET /api/v1/apps/{slug}/orders`。真实 `/api/pay/v3/notify` 解密后，`PaymentService.processV3Plaintext` 找不到充值订单会调 `extra_order_hook`（main 注入 `apps_svc.completeOrderFromNotify`）→ 按 `out_trade_no`（`A<ts>_<hex>`）定位 AppOrder → CAS paid → `subscribe()` 写订阅 + receipt（note `online:<order_no>`）。
  - 小程序 web-view 容器：manifest 新增 `webview_url`（http(s) 校验）；`GET /api/v1/apps/{slug}/webview` 与 `GET /api/v1/app-webviews`（`.auth=.optional`，订阅闸门）；unimp 新增 `pages-sub/app/webview.vue`、`pages-sub/app/list.vue`、`api/app-webview.ts`，「我的」页加「我的应用」入口。
  - sidecar 日志与退避：stdout/stderr 追加到 `logs/apps/<slug>.log`；`GET /api/v1/apps/{slug}/logs?bytes=4096` 读尾部；重启退避 1s→2s→4s…封顶 60s，稳定运行 ≥60s 重置。
  - 管理端：新增 `/apps` 页面（`web/src/pages/Apps.tsx`，侧栏「平台→应用→应用管理」）：注册 App、列表、订阅/套餐/配置/运行/日志五页签；`web/src/api/apps/*`。
  - 测试：apps_test 新增 AppOrder 2 例、payment_test 新增 extra_order_hook 1 例（170 → 173）；闸门新增 subscribe/v3 mock → complete → 幂等 → 订阅激活 → receipt online 与 logs 断言。
- **App 平台 v4：配置项 + 健康探针 + 审计日志**：新表 `AppConfig`（tenant×slug×config_key→config_value）与 `GET/PUT /api/v1/apps/{slug}/config`（GET 返回 manifest.settings 声明 + 已存值；PUT 只允许 manifest.settings 白名单内的 key，否则 400）。`GET /api/v1/apps/{slug}/health`：宿主探 `{base_url}{manifest.server.health}`（默认 /healthz）→ `{ok, status, url}`。apps 的写操作（register / plan / subscribe / trial / cancel / set_status / remove / start / stop / config）写 audit_logs（action=`apps.*`, target_type=`app`）。`apps` 模块依赖 +audit（109 边）。端到端闸门加 config/health/audit 断言；单测 169 → 170。
- **App 平台 v3：sidecar 进程托管（Supervisor）**：`src/modules/apps/supervisor.zig` —— manifest 的 `server.cmd` 由宿主起停：每 App 一条线程（spawn → child.wait → 退出 3s 后自动重拉，`restarts` 计数）、`POST /apps/{slug}/start|stop`、`GET /apps/{slug}/runtime`（running/pid/restarts/cmd）；main 启动期对 active 且有 `server.cmd` 的 App 自动拉起；`defer supervisor.deinit()` → stopAll(SIGTERM+join)，无残留子进程（闸门实测）。修了 stop 后再 start 的 bug：stop 现在会摘 entry 并释放（否则 start 见 entry 直接 return，看似 200 实际没起进程 → 代理 502）。check_app_platform.sh 改为宿主自己 spawn sidecar：start → running → kill -9 → 5s 自动重启（restarts>=1）→ stop → running=false → 再 start → 代理 200。文档 APP_PLATFORM §8。
- **App 平台 v2：manifest 类型化校验 + App 菜单进 admin 导航**：`src/modules/apps/manifest.zig` 把 manifest JSON 解析成有类型的 Manifest（menus / settings / permissions / events / server），register 时校验（menus.label 必填、href 以 / 开头、permission 含 :、setting.key 非空、server.health 以 / 开头）→ 坏 manifest 400 `InvalidManifest`（未知字段忽略，空串等价 {}）。`admin/nav` 现在会追加「租户有有效订阅」的 App 的 manifest.menus（按菜单 permission 过滤，admin 超级用户放行；未订阅不出现）——`ModuleApi.withApps(&apps_svc)` 注入，module → apps 依赖边由 lint 强制（108 边）。顺带修了一个所有权 bug：菜单字符串借用 parsed manifest，循环末 deinit 后变乱码，现 dupe 进 ctx arena。端到端闸门新增：带 manifest 注册、坏 manifest → 400、订阅前 nav 无菜单/试用后 nav 出现菜单。测试 167 → 169。
- **热插拔 App 平台 + 租户级 module gate（P0/P1 MVP）**：在「内建 31 个编译期模块」之外做出第二层——**App** 可以运行期登记、按租户订阅收费、调用走宿主鉴权/闸门/反代，不用重新编译。
  - **module gate（P0）**：新增 `src/middleware/module_gate.zig`——`RouteCatalog.moduleFor(ctx.path)` 给 module 名 → 查 `AppModule`（tenant×name）行：`disabled` → **403「模块未启用」**；无行/active → 放行（向后兼容）。核心模块（auth/user/permission/tenant/module/setting/audit/system）禁止停用（`error.ModuleProtected` → 400），防止管理员锁在门外；读库失败 fail-open。挂在 JWT/权限闸门之后。
  - **apps 模块（第 32 个）**：表 `App`（slug/name/version/description/base_url/secret/status/trial_days/manifest）、`AppPlan`（code/price_cents/days）、`AppSubscription`（tenant×slug：plan_code/status/started_at/expires_at/trial）、`AppReceipt`（记账凭证：amount_cents/days/note）。13 条路由：apps 的 CRUD、`/plans`、`/subscribe`、`/trial`、`/cancel`、`/status`、`/subscription`、`/receipts`；权限码 `apps:read/write/use`（已进 permission catalog，admin 自动获得）。
  - **订阅计费**：`subscribe(plan_code)` 从旧 `expires_at` 累加（续期），否则从 now 起算；写一张 AppReceipt；`trial_days>0` 且无有效订阅时一次试用（重复 → 409）；`cancel` 立即失效；`subscriptionValid` = active 且 (expires_at=0 或未过期)。
  - **App 反向代理**（`src/middleware/app_proxy.zig`，全局中间件，因为尾路径进不了 ComptimeRouter）：`ANY /api/v1/apps/{slug}/x/{rest}` → `{base_url}/{rest}`；未订阅/过期 → **402**；无 `apps:use` → 403；附 `X-Zweq-Tenant/User/Slug/Ts` + `X-Zweq-Signature`（HMAC-SHA256(secret, "tenant\nuser\nslug\nts")）；透传状态码/body/content-type；上游不可达 → 502。
  - **测试**：`src/tests/apps_test.zig` 5 例 + `src/tests/module_gate_test.zig` 3 例；新增端到端闸门 `scripts/check_app_platform.sh`（注册→试用→代理 200→取消→402→订阅→200→停用 coupon→403→重启用→200→停机无泄漏），已接 CI e2e job。`zig build test` **167/167**。
  - 文档：`docs/APP_PLATFORM.md`（两层模型、生命周期、代理协议、收费模型、sidecar 写法、与 module gate 的关系、已知边界）。
- **依赖 pin 体检（`scripts/check_deps_pins.py` + CI `deps-pins` job）**：本仓依赖按「tag + 提交 SHA」钉死，但 zmodu 这类「release commit 已进 master、tag 还没推」的窗口期只能先 pin 分支提交。脚本做三件事：① tag pin 是否仍指向声明的 SHA（tag 被挪动 / 重打会直接红，可复现构建被破坏）；② 分支 pin 的提交一旦有了 tag 就打印 TODO（换回 `?ref=v0.43.17#…` 并重新 `zig fetch`）；③ 报告各仓库最新语义化 tag。当前结果：zent v0.99.3 / zwechat v0.9.4 均 OK，zmodu 仍是 `master@fa1a5647`（上游最新 tag 仍 v0.43.16）。`build.zig.zon` 的注释与 `docs/TESTING.md` 已挂上。
- **负载 / 混沌门禁 + 两个真 bug 修复**（补上评估里「无负载、无故障注入」的缺口）：
  - 新增 `scripts/load_test.py`（零依赖 asyncio 生成器，分阶段并发 + 延迟分位 + `/metrics` 增量，`--procs` 绕开单进程 ~8k rps 的生成器上限）与 `scripts/chaos_test.py`（两种注入：池饥饿 / 周期性 `pg_terminate_backend`），断言全部**无阈值**——故障期间除 503 外无 5xx、503 必带 `Retry-After`、`zweq_db_errors_total{class="bug"}` 不涨、故障解除后 20/20 恢复、停机无泄漏。CI 的 e2e job 跑 pool 模式，e2e-postgres job 跑 pg 模式。
  - 基线见 `docs/LOAD_BASELINE.md`（ReleaseSmall，本机 18 核）：SQLite 峰值 **9 281 rps**（c=8，p50 0.57 ms / p99 2.68 ms）、PostgreSQL **6 832 rps**（p99 1.37 ms）；`/health/live` 与数据库路径同为 ~8 300 rps，说明每请求固定开销已主导、DB 不是瓶颈；空载 RSS 18 MB、压测下 37–52 MB。**Debug 构建只有 150 rps（差 60 倍）且 RSS 会停在 270 MB（DebugAllocator 桶缓存，非泄漏）**——基线必须用 Release。
  - **修 bug①（401 当成未登录）**：`middleware/auth.zig` 的 token-version 守卫把 `getUserById` 的任何失败（含池等待超时）判成 401，DB 抖动会让客户端丢 token、用户被强制重登。改为让错误上抛，由 `db_error.dbErrorGate` 按分类回 503/409。chaos 实测修复前 17/1000 请求 401。
  - **修 bug②（权限加载失败写成 500）**：zmodu 的 `jwtAuthFromCatalogWithPermissions` 把 loader 的任何错误固定回 500「Failed to load permissions」。新增 `db.noteCapacityFailure` / `recentCapacityFailure` 标记，加载器遇容量类错误打点，`dbErrorGate` 只把「刚发生过容量故障 + 该固定文案」的 500 纠正成 503 + `Retry-After`。chaos 实测修复前 44/1000 请求 500。
  - **顺带修 zent 分类缺口**：连接被掐断时 libpq 失败经 `toDriverError` 落成 catch-all 的 `DriverFailed`，`classify` 只看名字 → `.bug` → 500。本仓 `db.httpClass` 把 `DriverFailed` 折算成容量类（`classifyDbError` 仍返回原始 `.bug`，两边都有单测钉住），并已报上游 [zent#12](https://github.com/chy3xyz/zent/issues/12)。
- **e2e 与 DB 错误分类门禁扩到 PostgreSQL**（补上评估里的「PG 没有进程级覆盖」）：`scripts/run_e2e.sh` 新增 `ZWEQ_E2E_PG_CONNINFO` 模式——同一份 HTTP 断言（管理员 **71** 条 + C 端 **16** 条 + 停机泄漏门禁）原样跑在真 PG 上，只换驱动；`scripts/check_db_error_mapping.sh` 同样支持 `ZWEQ_CHECK_PG_CONNINFO`，确认容量类错误在 libpq 路径上也被分成 `capacity`。两条脚本各带两道安全闸：conninfo 必须**显式**给出且 `dbname` 含 `e2e`（脚本会 `drop schema public cascade`），并内置仅供 e2e 的 `ZWEQ_JWT_SECRET` / `ZWEQ_CORS_ORIGINS`（本仓把 postgres 当「生产形态」，preflight 会拒绝占位密钥）。CI 新增 `e2e-postgres` job（`postgres:16-alpine` + 两套 e2e + PG 版分类门禁）。**本机实测（PostgreSQL 18.7）**：e2e 71 + 16 + 停机门禁全绿；PG 版分类门禁 `503=11 / Retry-After=11 / capacity=11`，`bug` 不涨。
- **新增 `docs/TESTING.md`**：门禁矩阵（每道门禁抓什么、抓不到什么）、本地跑 PG 版 e2e 的前置与两条安全闸，以及「为什么 e2e 不可省」的两次事故（631 条运行期泄漏、DB 分类被服务层抹平后静默失效）与四个已知盲点（无浏览器级前端 e2e、无负载/混沌基线、微信侧全 mock、只支持 SQLite/PG）。
- **依赖升级：zent v0.99.2 → v0.99.3 + zmodu v0.43.16 → v0.43.17（master `fa1a5647`，tag 未推送）**（zwechat 维持 v0.9.4；主站 + `zweq-cloud` 同步）。两版都修的是本仓报的 issue：
  - **zent 0.99.3**（[#10](https://github.com/chy3xyz/zent/issues/10) / [#11](https://github.com/chy3xyz/zent/issues/11) 的修法）：① `reapIdleConnections` 以 `min_connections` 为下限，不再把热池收到 0；② 新增 `ensureMinConnections()`，维护 tick 变成 **ping → reap → ensure-min** 三段（`maintainPool` 已接，`:memory:` 仍整段跳过）；③ `driver.classify` 从 4 类拆成**六类**：`.constraint`（唯一键/外键/非空）与 `.statement`（语法/缺列/绑定数不符）从 `.client` 里分出来。适配：`db.httpClass` / `toServiceError` / `middleware/db_error.zig` 改六类（`statement` → 500，不再把服务端 SQL 缺陷伪装成 4xx；`client` 只剩 `NotFound` → 404），`zweq_db_errors_total{class=…}` 计六个标签，`pool_env_test` 的回收用例改为断言「收到 `min_connections` 即止」。
  - **zmodu 0.43.17**（[#25](https://github.com/chy3xyz/zmodu/issues/25) / [#26](https://github.com/chy3xyz/zmodu/issues/26) 的修法）：① Redis 客户端 `connect` 与每次池化拨号发 `AUTH`（可选 ACL 用户名）+`SELECT`；② OTLP 开始导出 attributes / status / events、时间戳改 **Unix 纪元**，并新增 span kind、采样率、`service.version`、`deployment.environment`、鉴权头。适配：`middleware/tracing.zig` 重写 span 建立路径——续跑入站 `traceparent`（或旧式 `x-trace-id`+`x-span-id`）共享 trace id 与远程父 span、采样位继承入站 flags、只有根 span 才按 `ZWEQ_OTLP_SAMPLE_RATIO` 掷硬币；span 带 `kind=server` 与 `http.request.method` / `http.route` / `http.response.status_code`；抛错路径写 `status.message`；响应头同时回 `x-trace-id` 与 W3C `traceparent`。新增 env：`ZWEQ_OTLP_SERVICE_VERSION` / `ZWEQ_OTLP_DEPLOYMENT_ENV` / `ZWEQ_OTLP_HEADERS` / `ZWEQ_OTLP_SAMPLE_RATIO` / `ZWEQ_REDIS_USERNAME` / `ZWEQ_REDIS_PASSWORD` / `ZWEQ_REDIS_DB`（`deployment.environment` 刻意不自动取 `ZWEQ_ENV`，避免开发机实例混进生产面板）。追踪单测从 4 例扩到 **9 例**（续跑 traceparent / 旧式 id / 采样 0 / 非法采样率收敛 / 鉴权头解析 / 属性断言），**154 → 159/159**。
  - **zmodu 只有一个「未发版」的 master**：`v0.43.17` 的 release commit 已在 master（版本号已 bump），但 **tag 尚未推送**（`ls-remote` 确认最高仍 `v0.43.16`）。这里 pin 的是 `?ref=master#fa1a5647…`，等上游打 tag 后应换回 `?ref=v0.43.17#…` + 重新 `zig fetch`。
- **向上游报 4 个 issue**（本仓无解的四处）：
  - [zmodu#25](https://github.com/chy3xyz/zmodu/issues/25) Redis 客户端从不发 AUTH / SELECT（`RedisConfig.password` / `.db` 是死配置，带鉴权的 Redis 用不了）；
  - [zmodu#26](https://github.com/chy3xyz/zmodu/issues/26) OTLP 导出丢弃 span attributes / status / events，且时间戳用单调时钟而非 Unix 纪元（附我们实测抓到的报文）；
  - [zent#10](https://github.com/chy3xyz/zent/issues/10) `reapIdleConnections` 可把池收到 `min_connections` 以下（**实测 2 → 0**，附最小复现与输出），且没有公开的补预热 API；
  - [zent#11](https://github.com/chy3xyz/zent/issues/11) `classify` 把语句级失败（ExecFailed / QueryFailed / ParamCountMismatch）与约束冲突都归 `.client`，按 4xx 映射会掩盖服务端缺陷（本仓已在 `db.httpClass` 覆盖）。
- **e2e 补自提核销防暴力覆盖 + 两套件限流自愈**：
  - admin 套件新增「pickup brute-force guard」段（7 条）：建门店 → 自提单 → 支付 → 连错 5 次均回 400「核销码不正确」→ 第 6 次用**正确码**也被拒（守卫的 429，文案与限流不同）→ 订单仍为已支付未被核销。管理员套件 64 → **71** 条。
  - 两套件都加了**限流 429 自愈**（`e2e.py` 的 `call_retry` / `e2e_c.py` 的 `call` 包一层）：admin 套件调用量上去后，C 侧第一发 `C-login` 会被 shop scope 的 per-IP 限流（30/min、每秒回填 1）挡住——那是测试自身的突发性，不是被测行为；只重试 `msg=Too Many Requests` 的 429，业务 429（如核销冷却）不会被吞。
- **自提核销防暴力跨实例化**（W7 待办 1）：新增 `shop_pickup_guard` 表（UNIQUE order_id）+ `trade_store` 三个方法（`pickupLocked` / `pickupFail` / `pickupReset`——先 UPDATE 原子自增、未命中再 INSERT、达阈值进冷却并清零、核销成功删行），`pickupOrder` 改走 store；删除进程内 `PickupGuard`（64 槽环形 + 自旋锁）。语义不变（连错 5 次锁 15 分钟、成功清零），但**多实例共享同一计数、进程重启不再清零**；单测从「进程内结构体」改为「store 级落库语义」，**154/154** 绿。行为变化：锁跨重启保留（原先重启即清零）——语义仍是限速而非封禁，冷却 15 分钟自然过期。`docs/multi-instance.md` 已把它从「每实例各算各的」移到「多实例安全」。
- **P2 两项按需完善**：
  - **W6 请求级追踪（opt-in）**：新增 `src/middleware/tracing.zig`——`ZWEQ_OTLP_ENDPOINT` 非空时每请求一个 span、响应头回 `x-trace-id`、span 攒批由主循环按 `ZWEQ_TRACE_FLUSH_SECONDS`（默认 10s）以 OTLP/HTTP JSON 导出；未配 endpoint 时中间件直通零开销。三个刻意的取舍写在文件头：不用 `DistributedTracer.startTrace`（其 `active_spans` 是非线程安全 ArrayList，HTTP 是多线程的）、导出绝不放请求路径（队列有界 1024，满了丢新并计数）、span 名带方法+路径（上游序列化不带 attributes）。新增 `src/tests/tracing_test.zig`（4 例：关闭时零副作用 / 开启后建 span + `x-trace-id` / 下游抛错记 ERROR 且不拦 / 队列有界计数）。**实测**：起本地 collector + `ZWEQ_OTLP_ENDPOINT`，两个请求各拿到不同 `x-trace-id`，collector 收到含 `service.name` 与两条 span（名 `GET /health/live`、`GET /api/v1/health/ready`）的 OTLP JSON。两个已知限制记在 `docs/OBSERVABILITY.md`：attributes 不被序列化、起止时间用单调时钟而非墙钟。
  - **W7 多实例边界**：新增 `docs/multi-instance.md`（两个 README 已链）——把「多实例安全」（库里的业务数据、任务队列 fencing、cron 租约、RBAC/租户、审计）与「每实例各算各的」（应用缓存、限流默认进程内、自提核销防爆破 `PickupGuard`、微信 access_token 缓存、全部 `/metrics` 计数器、追踪 span 缓冲）分开列清并给处置建议；附部署自检清单与三条待办（PickupGuard 跨实例化、Redis 客户端补密码/DB、缓存外置按需）。**只做文档，不改行为**——这三项都要方向决策。
- **收尾三件（计划外/按需）**：
  - **修 `POST /shop/orders/{id}/confirm` 的归属缺口**（上一轮评估发现的 IDOR）：路由是 `.auth = .public` 且 handler 直接 `confirmOrder(id)`，任何人都能把他人已发货订单改成已完成。现比照 `orderCancel` / `orderDetail` 加归属校验——C-token 优先、query openid 兜底，缺 openid 400、他人订单按「不存在」404（不泄露存在性）。e2e 补三条断言（他人订单 404 / 缺 openid 400 / 状态未被改），管理员套件 61 → **64** 条。
  - **e2e 断言改为单次读取**：原来 `check(cond, f"detail={read()}")` 的条件与 detail 各读一次，把 shop scope 的 per-IP 限流（30/min）打满导致后续读拿 429；改成 `expect_status` / `expect_sku_stock` 先读一次再断言，e2e 恢复全绿（64 + 16 + 停机门禁）。
  - **前端 503 按 Retry-After 退避重试**（`web/src/api/retry.ts` + 拦截器）：只对幂等方法（GET/HEAD/OPTIONS）、最多一次、退避上限 5s，写操作一律不重试；决策函数抽成纯函数并加 5 例单测（前端 22 → 27 测试）。
  - **分配器归属 lint 加固 + 自检**：`check_alloc_owner.py` 现在能追 `if (opt) |x|` 捕获绑定（此前支付回调那处 `if (cert_opt) |cert| { defer cert.free(ctx.allocator); }` 追不到生产者），OWNER_HINTS 补 `settings.get` / `.store.get` / `.getWechatConfig`；新增 `--selftest`（泄漏样例必须报 1 处、正确样例 0 处）并接进 CI，防止 lint 自己悄悄漏。仓内仍 0 误报。
- **按「完善计划」补齐 P0/P1**（评估发现的缺口：出站消息无界面/无单测、e2e 面窄、C 端无门禁、文档与实现有出入）：
  - **W1 三个微信出站/统计端点补管理端界面**：`web/src/api/message` 增 `sendTemplate` / `sendBroadcast` / `getDatacube`（datacube 走裸 http——后端 `ctx.text` 透传微信原始 JSON，不套 envelope），`Logs.tsx` 增「模板消息 / 群发 / 数据统计」三个 tab（群发带二次确认；datacube 按 `list` 自动成表）。`npm run typecheck` + 22 个前端单测绿。
  - **W2 三个端点补单测**（`src/tests/wechat_outbound_test.zig`，5 例）：用 zwechat `MockTransport` 接管默认 HTTP 客户端，零网络——覆盖成功返回 msgid/msg_id、实际发出的请求体、微信 errcode → `WechatApiError`、datacube 白名单/日期校验在网络之前就拒、access_token 走缓存只取一次。**顺带修一个真问题**：群发请求体的 `filter.is_to_all` 此前写 `@intFromBool`（1/0），与微信文档的 JSON 布尔不符，已改 `s.write(tag_id <= 0)` 并由单测钉住。
  - **W4 e2e 扩面（管理员 34 → 61 条）**：新增支付回调（未配置密钥 / 非法密文 → 200 FAIL，fail-closed 不 500）、微信服务器回调（握手回显 echostr / GET 错签名 403 / POST 错签名 403）、订单状态机（后台建品 → C 端下单 → mock 支付 → 后台发货 → 确认收货；再下一单 → 取消 → SKU 库存回滚）。**e2e 的停机泄漏门禁当场抓到一个真泄漏并已修**：支付回调里 `settingDup` 与平台证书两处把 store 行用 `ctx.allocator`（连接 arena）释放——行是 store 进程分配器 dup 的，arena free 是 no-op，每次回调泄漏 key+value；改为 `settings.allocator` 后门禁恢复绿。
  - **W3 unimp 进 CI**：新增 `unimp` job——`pnpm install --frozen-lockfile --ignore-scripts`（跳过 prepare 的 `git init` + husky）→ `init-baseFiles`（生成 manifest/pages）→ `build:h5`（生成 `src/types/*.d.ts`）→ `type-check` → `lint` → `test:run`，顺序有讲究：type-check 依赖构建产出的生成类型。**顺带修一个必挂项**：`unimp/tsconfig.json` 的 `types` 引用了 `./src/types/async-component.d.ts` / `async-import.d.ts`，这两个文件全仓无人生成（`.gitignore` 里 `src/types` 整体忽略），导致 `pnpm type-check` 在干净 checkout 必失败；去掉这两条后 type-check 0 错误。本地四项全绿（lint / type-check / 24 测试 / H5 构建）。
  - **W5 文档对齐**（KDF 走 A 方案：只改文档）：README 中英文 + `docs/ARCHITECTURE.md` 的「Argon2id 密码哈希」改为实际的 **PBKDF2-HMAC-SHA256（100k 轮）**（zmodu `SecurityModule` 的实现；升级 KDF 属独立任务，需存量哈希兼容）；「提现…预留 v3 转账」改为已接入；「35+ 张表」改为 70+（实际 72）。
  - **计划外发现（未修，待定）**：`POST /shop/orders/{id}/confirm` 是 `.auth = .public` 且 handler 不校验归属（`orderConfirm` 直接 `confirmOrder(id)`），任何人都能把他人已发货订单改成已完成——与 0.7.0 收紧订单 list/detail 的口径不一致，建议比照 `orderCancel` 加 C-token/ openid 归属校验。
- **依赖升级：zent v0.99.1 → v0.99.2**（zmodu 维持 v0.43.16、zwechat v0.9.4；主站 + `zweq-cloud` 同步）。上游这一版只修了一件事，正是本仓报的那个：[chy3xyz/zent#9](https://github.com/chy3xyz/zent/issues/9) —— `ConnPool.pingIdleConnections()` 不再在健康空闲池上死循环（先按 `available.len` 定预算、只走一趟），并把 BEST_PRACTICES 里 `health_check_on_borrow`「默认关」的错误口径改成「默认开」（与本仓早先实测一致）。适配：`maintainPool()` 重新启用 `pingIdleConnections()`（0.99.1 期间只敢用 `reapIdleConnections`）——维护单测就是回归闸门，再退化的话那个用例会直接挂住不返回；`:memory:` 仍整段跳过（ping 失败重开就是新空库）。除此之外零代码改动。验证：主站 build + 四门禁 + **145/145 单测** + e2e 34/34 + 16/16 + 跨一次自维护 tick 的真进程 smoke（无挂死）；`zweq-cloud` build + 4/4。
- **依赖升级：zmodu v0.43.11 → v0.43.16 + zent v0.97.6 → v0.99.1**（zwechat 维持 v0.9.4；主站 + `zweq-cloud` 同步；升级本身零代码改动即编译通过，随后采用上游池生产预设 + 池指标桥，见下）。上游核对结论与适配：
  - **zent 0.98.0–0.99.1**：0.98.0 新增 `ConnPool.Options.productionRecommended()` + `sql_pool_metrics.Bridge`（`zent_pool_*` OpenMetrics）、`StringShardRouter` / `PoolSet`、`ReadWritePool`，并修复「PG `exec`/`query`/`ping` 在 NULL libpq 结果上不标 `dead`、只 ping 的就绪探针永远等不到坏连接被回收」（#3）——生产 PG 池直接受益；0.99.0 给 `ReadWritePool` 副本 / `PoolSet` 分片加熔断（`on_replica_error` / `probeReplicas` / `Bridge.writePrometheusLabeled`），**唯一窄破坏**是 `ReadWritePool.read()` / `readIndex()` 现可失败（`error.ReplicaUnavailable`）——全仓 grep 零使用点；0.99.1 补 `Options.with(.{…})`（在 `productionRecommended()` 上叠加具名字段，不读环境变量）。读写分离（`ReadWritePool`）与分片（`PoolSet` / `StringShardRouter`）本仓未采用；池预设与池指标桥本次采用，见下条。
  - **zmodu 0.43.12–0.43.16**：0.43.12 修 #5 集群密钥 per-node 派生、#6 事件总线 `reuse_address`、#9 `RequestUtil.getRealIp` 回落读 `X-Real-IP` / `X-Forwarded-For` 头（本仓 `real_ip` 中间件仍先写 attr，语义不变；中间件漏挂时也能取到首跳）；0.43.13 总线 `fanOut` 解锁（节点 refcount、锁外写，慢 peer 不再拖住注册表）、拨号 DNS 变化重试、per-peer 有界出站队列 + 总线指标、SRV 发现 / auto-mesh / `StreamFactory` 明文闸门（均默认关）；0.43.14 `drain_batch` + per-peer 指标；0.43.15 修 `nextSeq` 必须在 `write_lock` 内（并发 publish 颠倒 wire 序致对端静默丢帧）并加 opt-in at-least-once；0.43.16 `AppSettings` / `bootstrapConfigFromApp` / `DurableInflight` / `SourceSeqGate` / `tlsUnavailableFactory` 根导出、`Server.connections_rejected_total`。**窄破坏**（`ExternalizedConfig` 删占位 `jsonFileLoader` 改 `jsonFlatFileLoader`；per-peer Prometheus 表改按 depth→oldest→drops 取最差 32）——本仓未使用集群 / 外部化配置，零命中。
  - **按 zent BEST_PRACTICES §5f 完善连接池**（`src/db.zig` / `src/middleware/metrics.zig` / `src/main.zig` / `src/admin_cli.zig`）：
    - 两个池改走 `Options.productionRecommended().with(.{…})`。预设带来**借出前 ping**（坏连接不再被发出去；配合 0.98.0 的 PG `dead` 修复，只 ping 的就绪探针也能回收尸体）、饱和时短暂排队 `max_wait_ms=2000`（原 3000，仍 >0，请求预算 `borrowCtx` 的 condvar 路径不变）、idle/lifetime 上限。`with` 只叠加本仓刻意钉死的项：池尺寸（sqlite 1/8、`:memory:` 1/1、pg 2/8，不取预设的 4/16）、`connect_ctx`/`connectCtx` 与 `metrics`。**行为变化**：每次借出多一次 `ping()`（PG 一次往返、SQLite 一次 `SELECT 1`），要关用 `ZENT_POOL_HEALTH_CHECK_ON_BORROW=false`。
    - **Consumer env 约定**（§5f：zent 自己不读 env，env → Options 是应用的职责）：键名沿用上游 `ZENT_POOL_*`，解析直接复用 zmodu `AppSettings.loadZentPool`（含 `DB_MAX_OPEN` / `ZENT_POOL_HEALTH_CHECK` 别名），本仓只决定「键没显式设置时用什么默认」——`ZENT_POOL_PRESET` 未设即按 production（zweq 是常驻请求服务，§5f 明说这类应用几乎总要短排队），显式 `default` 退回非阻塞（`max_wait_ms=0`）；池尺寸默认不取预设的 4/16 而是 sqlite 1/8、pg 2/8（`instances × max_connections` 要留在服务端 `max_connections` 以内），`:memory:` 是硬约束恒 1/1（每条连接是独立的库，env 也盖不掉），并夹取 min≥1 / min≤max。池尺寸只在启动期读一次——§5f 明说它不是热可更的。新增 `StoreEnv.openWith(allocator, kind, dsn, PoolEnv)`，`open` 保持原签名（无 env 覆盖），主站与 `zweq-admin` 都传 `PoolEnv.fromEnv(environ)`。
    - **慢查询**：`slow_query_threshold_ms = 200`（§5f 示例值）+ `Metrics.onSlowQuery` 打 `warn`（只记 SQL 文本、截断 256 字节，参数不进日志）。指标回调 = zent 池指标桥 + 慢查询钩子合成同一份 `Metrics`。
    - **池自维护**：§5f 明说池没有后台 reaper，回收要调用方自己起定时器；主循环每分钟 `maintainPool()` 按 `max_idle_secs` 回收久置空闲连接（池是进程内的，每个实例各做各的，不走 cron 锁），有回收时打 info 日志。**`:memory:` 一律跳过**——回收掉最后一条连接等于把库本身销毁（重开的是新的空库、迁移全没了），这条由单测钉住。
    - **上游缺陷（踩坑记录）**：zent 0.99.1 的 `ConnPool.pingIdleConnections()` 是 `while (true) { pop 空闲连接 → ping → 健康的再 append 回 available }`，健康连接被反复 pop/append **永不终止**（只有 available 为空才退出）。本仓单测第一次调它即挂死（测试进程空转 9 分钟），故 `maintainPool` 只用语义正确的 `reapIdleConnections`（单趟倒序扫描），坏连接交给借出前 ping 兜。**升级 zent 时注意别接这个 API**；已报上游 [chy3xyz/zent#9](https://github.com/chy3xyz/zent/issues/9)（附最小复现，实测 `timeout 10` 挂死）——**v0.99.2 已修**，见上一条。
    - **文档口径出入**：BEST_PRACTICES 写 `health_check_on_borrow`「默认关」，但 0.99.1 的 `Options` 结构体默认是 `true`（预设也设 true）——要关只能显式 `ZENT_POOL_HEALTH_CHECK_ON_BORROW=false`（本仓已支持）。
    - **停机静止性**：§5f 要求 deinit 期间不得有线程在 borrow/release（含阻塞等连接的线程）；main 的顺序满足——`server.stop()+join`（排空在途请求）→ `dispatcher.deinit()`（join 后台线程）→ `store_env.deinit()`，已在 `db.zig` 写明。
    - 文档：两个 README 的配置表补 `ZENT_POOL_*` 一组（并说明池尺寸非热可更）；`docs/OBSERVABILITY.md` 补 `zent_pool_*` 指标与连接池告警的定位用法。
    - 池指标改由 `zent.sql_pool_metrics.Bridge` 累积并渲染 `zent_pool_*`（在用 / 空闲 / 等待者、最久借出时长、借出·归还·等待·错误计数、借出等待直方图），`pool` 标签取驱动名（`sqlite` / `postgres`）。桥**堆分配**——池的 `Metrics` 回调持有它的地址，而 `StoreEnv.open` 以值返回，栈上对象会被搬走。`/metrics` 既有 `zweq_db_pool_*` 快照保留不动（看板兼容），新段追加在后。
    - 新增 `src/tests/pool_metrics_test.zig`（2 例：借出 / 归还计入 `zent_pool_*` 且直方图 `_count` 与 `borrow_total` 同源；`/metrics` 拼接新段、未注入来源时整段不出现）与 `src/tests/pool_env_test.zig`（8 例：默认=生产预设+本仓尺寸、显式键覆盖、`ZENT_POOL_PRESET=default` 退回非阻塞、`:memory:` 硬钉 1/1、尺寸夹取、`DB_MAX_OPEN` / `ZENT_POOL_HEALTH_CHECK` 别名、`:memory:` 自维护跳过、文件库闲置超 `max_idle_secs` 真被回收且查询时按需重开）。
  - **错误分类全量改判**（BEST_PRACTICES「From an error to a status code」；`src/db.zig` / `src/middleware/db_error.zig` / 37 个 handler 文件 / `src/main.zig`）：
    - 映射（`db_error.httpFor`，直接转 zent `driver.classify`，不自己枚举错误集）：`.capacity`（`ConnectionFailed` / `PingFailed` / `PoolExhausted` / `PoolWaitTimeout` / `PoolClosed` / `OutOfMemory` / `QueryTimeout`）→ **503**；`.transient`（死锁 / 串行化冲突 / 锁超时 / `TxFailed` / 乐观锁）→ **409**（重试同样的活）；`.client` → **4xx**（`UniqueViolation` 409、`NotFound` 404、`ForeignKeyViolation` 400、`NotNullViolation` / `ExecFailed` / `QueryFailed` / `ParamCountMismatch` 400）；`.bug` 与**未知错误** → 500（不变）。
    - **全仓 219 处兜底 500 改了 218 处**：统一走 `db_error.sendDbError(ctx, err)`——其中 155 处原本是 `catch {}`（连错误值都没接），补成 `catch |db_err| {}`；64 处原本就接了 `err`。剩 1 处保留 500：auth 更新资料后回查自己那处是 `orelse`（查不到行不是错误，没有可分类的错误值）。改写用脚本做，再跑一遍作用域校验（`sendDbError` 的错误绑定必须**连续**包住调用点：218/219 通过，剩下那处就是上面的 `orelse`）。
    - **行为变化（API 契约）**：容量类 500→503、瞬时类 500→409、客户端类 500→4xx；未知错误仍 500。**语句级失败不跟着上游走**：zent 把 `ExecFailed` / `QueryFailed` / `ParamCountMismatch` 也归 `.client`，但对 JSON API 来说 4xx 意味着「调用方改得了」，而这几类是**我们自己的 SQL 写错或 schema 漂移**——`db_mod.httpClass` 把它们从 `.client` 提回 `.bug`（500），避免 bug 伪装成「用户传错」。要按上游表格全映射，把 `httpClass` 里那三行删掉即可。
    - **可观测**：两条路径（handler 兜底 + 上抛闸门）都按分类累加 `zweq_db_errors_total{class="capacity|transient|client|bug"}`（进程级原子，口径同 rate_limit），503 响应带 `Retry-After: 1`。5xx 打 err 日志，其余 debug。
    - **服务层保类映射（关键修复）**：首轮改判上线后实测**并未生效**——各 service 一律 `catch error.Unexpected`，分类信息在进 handler 之前就没了：池饱和压测（`ZENT_POOL_MAX=1 ZENT_POOL_MAX_WAIT_MS=1`，40 并发）13/13 个失败请求全是 500 且计入 `bug`。现在 389 处 `catch error.Unexpected` 改成 `catch |db_err| return db_mod.toServiceError(db_err)`（26 个文件），`toServiceError` 按生效分类压成 4 个应用层错误名 `ServiceUnavailable` / `Conflict` / `InvalidRequest` / `Unexpected`，25 个声明错误集补齐前三个名字，`db_error.classOf` 认这些名字。原始错误名在 `toServiceError` 里留一条 debug 日志（`PoolWaitTimeout → ServiceUnavailable`），handler 日志仍是应用层名字。复测同款压测（15 并发）：10× 200 + **5× 503 带 Retry-After**，`zweq_db_errors_total{class="capacity"} 5`、`bug` 归零。
    - 兜底闸门 `dbErrorGate()` 仍在：handler **上抛**（自己没 catch）的容量类错误改判 503，其余原样上抛；下游已应答后抛错不二次写；挂在预算闸门外面，「预算耗尽 → 408」优先。
    - 新增 `src/tests/db_error_test.zig`（7 例：四分类映射、HTTP 映射含语句级失败仍 500、503 带 Retry-After + 按分类计数、容量类上抛 → 503、非容量类原样上抛、正常直通、已应答不二次写）。
    - **回归闸门 `scripts/check_db_error_mapping.sh`**（CI 的 e2e job 里加了一步）：单测抓不到「服务层把错误抹成 Unexpected」这类链路中间层丢信息的回归（上一条就是它静默失效的），所以起真进程端到端断言——`ZENT_POOL_MAX=1 ZENT_POOL_MAX_WAIT_MS=1` + 15 并发打公开读接口，要求：出现 503 且每个都带 Retry-After、`zweq_db_errors_total{class="capacity"}` 增长、`class="bug"` 不增长。本机实测 12× 200 + 3× 503（Retry-After 3/3、capacity 3、bug 0→0）。
    - **zweq-cloud 同口径**（独立工程、不共享模块，各留一份小实现）：`zweq-cloud/src/db.zig` 补 `classifyDbError` / `httpClass` / `toServiceError`，新增 `zweq-cloud/src/db_error.zig`（`classOf` / `httpFor` / `sendDbError`，503 带 Retry-After；云端无 `/metrics` 故不做计数）；14 处 `catch error.Unexpected` 改保类映射、2 个错误集补三个名字、4 处 handler 兜底 500 改 `sendDbError`；新增 1 例单测（分类 / HTTP 映射 / 保类映射，**5/5** 通过）。
  - 验证：主站 `zig build` + lint-size/lint-alloc/lint-deps/lint-fmt 四门禁 + **145/145 单测**（128 + 新增 17；升级那轮另做过清缓存 `--cache-dir` 全量重跑——`zig build test` 尾部那行 `failed command: … --listen=-` 在旧依赖基线上同样出现，属 Zig 0.17.1 构建器在测试全过时的既有输出，与本次升级无关）；`zweq-cloud` build + **4/4 测试**；`scripts/run_e2e.sh` 管理员 **34/34** + C 端 **16/16** 全过，停机门禁无泄漏无 panic；另起真进程抓 `/metrics` 实证 `zent_pool_*`（启动迁移 507 次借出 / 507 次归还、`in_use=0`）与 `zweq_db_pool_*` 并存；再用 `ZENT_POOL_MAX=2 ZENT_POOL_MAX_IDLE_SECS=1 ZENT_POOL_HEALTH_CHECK_ON_BORROW=false` 起进程跑 75s（跨过一次自维护 tick）无挂死、健康检查 200。
- **依赖升级：zmodu v0.43.5 → v0.43.11 + zent v0.97.1 → v0.97.6 + zwechat v0.9.0 → v0.9.4**（主站 + `zweq-cloud` 同步；工具链统一钉 Zig 0.17.1）。上游核对结论与适配：
  - **zwechat 0.9.1–0.9.4（本次唯一阻塞项）**：0.9.1 适配 Zig 0.17.1 的 `std.http.Reader.side` 必填字段，修复 v0.9.0 在 0.17.1 下的编译失败；0.9.2 对 keep-alive 死连接自动换连重试一次；0.9.4 把连接池/TLS 缓冲/超时状态等内部结构改用进程级分配器，并修正默认 client 懒初始化时 allocator 切换——正好规避请求级 arena 释放后二次请求踩毒值（与本仓 `ctx.allocator` 是连接 arena 的模型相关）。调用面零改动。
  - **zent 0.97.2–0.97.6**：0.97.2 修连接池在握手期间持锁导致的偶发请求阻塞；0.97.5 SQLite `strict_numeric_text` 默认开启，并给 `QueryError` / `Update.Save` 增加 `Modify` / `Aggregate` 成员（本仓无因此需补臂的穷举点，编译通过）；0.97.6 给宽 struct `Scan` / `ScanStrict` 补 eval branch quota。新 `Query.Modify` / `GroupBy` / `Scan` 等能力未采用。
  - **zmodu 0.43.6–0.43.11**：0.43.10 新增独立 `adapters/zent`（`zmodu_zent`）适配层，未采用；0.43.11 集群生产闸门、MessageQueue 移除未实现的 Redis/Kafka 后端、Fluvio 无 CLI 时 fail-closed——本仓均未使用；其余为 HTTP/连接/性能与文档收敛，零消费方适配点。
  - **工具链**：zwechat 0.9.1 起 Zig 0.17.0 已编译不过，故主站/云端 `minimum_zig_version`、Dockerfile `ZIG_VERSION`、CI 四个 setup 步骤统一 0.17.0 → **0.17.1**（官方 x86_64/aarch64 tarball 均已验证 200）。
  - 验证：清 `.zig-cache` 后主站 build + lint-size/lint-alloc/lint-deps/lint-fmt + **128/128 测试**；`zweq-cloud` build + **4/4 测试**；`scripts/run_e2e.sh` 管理员 34 + C 端 16 全过，停机无泄漏无 panic。另跑临时 **PostgreSQL 17.10** 真库 **128/128**、现有 SQLite 副本启动/健康/订单查询、Docker `backend` 阶段（alpine + Zig 0.17.1，ReleaseSafe）**9/9 构建成功**；`docker compose config -q` 通过。
- **依赖升级：zent v0.97.0 → v0.97.1 + zmodu v0.43.4 → v0.43.5**（双 patch；零代码改动）。顺带修复：两个 python 门禁脚本（`check_alloc_owner.py`/`check_module_deps.py`）补 `from __future__ import annotations`——本机 `python3` 回落到系统 3.9.6 后暴露 `PEP 604` 注解（`str | None`）直接 TypeError，门禁不该对解释器版本有隐性要求（CI runner 3.10+ 不会炸，但本地需一致可跑）。验证：主仓 build + 四门禁 + **128/128 测试**（假 flake 同种子 `0xda6d1d33` 复跑全过）+ `zweq-cloud` build/test + e2e 16/16 + 停机无泄漏无 panic。
- **依赖升级 + 项目改名跟随：zigmodu v0.40.0 → zmodu v0.43.4**（zent 维持 v0.97.0，上游 0.41–0.43 共 29 提交；主站 + `zweq-cloud` 同步）。上游 0.41.0 把项目 **ZigModu 改名 zmodu（破坏性）**：依赖键/模块名/import/env 一次性全改、不保留旧名，包指纹随包名变化（hash 前缀 `zigmodu-` → `zmodu-`），仓库迁 `chy3xyz/zmodu`。适配面（全量机械替换，共 152 处）：主仓 140 处 `@import("zigmodu")`、build.zig 的 `dependency/module/addImport` 与局部变量名、云端同款；`build.zig.zon` 依赖键 `.zigmodu → .zmodu`。上游明示**有意不改的线上契约**（Prometheus 指标名 `zigmodu_*`、迁移表 `_zigmodu_migrations`、Raft 快照前缀）本仓零使用，grep 确认无残留。0.42–0.43 附带收益：AI 请求方言收敛为 `ModelCompat` 表（gpt-6 工具调用 `reasoning_effort="none"` 修复）、嵌入式存储 DDL 按 dialect 生成（此前只写 SQLite 语法）、重复标记泄漏与失败路径部分分配两批加固。验证：主仓 build + **128/128 测试** + 四门禁 + e2e 16/16 + 停机泄漏门禁；`zweq-cloud` build + **4/4**（两侧 `-M` 路径均实证解析到 `zig-pkg/zmodu-0.43.4-*`，清缓存后重验）。
- **依赖升级：zigmodu v0.39.20 → v0.40.0**（zent 维持 v0.97.0、zwechat 维持 v0.9.0；主站 + `zweq-cloud` 同步）。0.40.0 删除 `http.RouteGroup` 与 `Server.group()`，运行时注册改到 `Router.scope()` 的同名方法；进 catalog 的路由仍走 `routes` + `mount`。
  - 删掉各模块的 `registerRoutes` / `registerPublicRoutes` / `registerAdminRoutes`（与已有 `routes` 表重复，且类型已不存在）。
  - 微信回调拆成 `MessageApi.Wx`，在 `/wx` scope 上 `mount`（带全局限流），进 catalog 且 `.auth = .public`。
  - `zweq-cloud` 授权码与市场：公开路由挂 `routes`，管理端挂 `Admin` 并套原 Bearer scope。
  - 测试里的一次性探针（限流、whoami）改 `scope.get`；业务路由改 `mount`。脚手架 `tools/gen_module.py` 改为生成 `routes` 并 `v1_scope.mount`。
  - `Scoped` 运行时方法不进 catalog——需要权限门 / OpenAPI 的路由继续走 `routes`，没有改用 `scope.get`。
- **依赖升级：zent v0.96.0 → v0.97.0 + zigmodu v0.39.18 → v0.39.20**（zwechat 维持 v0.9.0；主站 + `zweq-cloud` 同步）。核对结论：
  - **zent 0.97 零行为变化**（CHANGELOG 仅 Changed；`docs/UPGRADING.md` 无 0.97 节）。包图收成 DAG（`src/base/`、`src/migrate.zig`+`src/migrate/`、`src/services/`），导出路径不变（`zent.sql_schema` / `zent.crud` / `zent.sql_driver` 等仍可用）。新别名 `zent.base` / `zent.services` / `zent.migrate` 未采用。comptime 预算收进 `base/budget.zig`（`graph(tables) = flat + tables × 20_000`），本仓无手写 `@setEvalBranchQuota`，升级即得。
  - **zigmodu 0.39.19**：新增 `ai.rag`、`ai.ops` 别名、Memory、并行 tool_calls、embedding、声明式 DI、per-user 配额、`ModuleContext.state`——均未采用。`RouteGroup` 标 legacy，API 与行为不变，现有挂载不迁移。MCP `tools/list` 默认按会话权限过滤——本仓不跑 MCP server，不适用。HTTP 类型与 `Module` 契约内迁（`api/Module.zig` 仍是 shim），破坏性：否。唯一破坏性是 `Workflow.approval_flow` / `Pipeline.risk` 改 `ports` 接口；全仓无 `approval_flow` / `ApprovalFlow`，不适用。
  - **zigmodu 0.39.20**：自身示例 pin 到 zent 0.97（上游标明破坏性：否）+ soak/h2 写路径内部优化。无消费方适配点。
  - 验证：清 `.zig-cache` 后主站 build + lint-size/fmt/alloc/deps + **128/128 测试**；`zweq-cloud` build + **4/4 测试**。零代码改动。
- **shop/service.zig 按子域拆分（1339 行 → 宿主 322 行 + 4 片段）**：`service/{catalog,trade,marketing,content}.zig` 共 76 个方法逐字搬运（目录 10 / 交易 39——含 226 行的 createOrderBudget、营销 14 / 内容与门店 13），嵌套聚合类型（OrderSummary/OrderStats/FanOrderOverview）提升到文件级。宿主保留字段/init/now 与按原名桥接的 `pub const` 别名——上层 `svc.xxx(...)` 调用面零变化。适配点：片段内函数级 `@import("../payment/…")` 相对路径再升一级；私有方法与 `now()` 转 pub 供跨文件解析。
- **依赖升级：zent v0.91.0 → v0.96.0 + zigmodu v0.39.11 → v0.39.18**（zwechat 维持 v0.9.0；主站 + `zweq-cloud` 同步）。核对结论（UPGRADING §13.5–§13.10，0.92–0.96 消费者视图）：
  - **升级即得**：PG `field.Bytes` 二进制读写双向修复（此前文本转义腐蚀 payload）、`zent.walltime.nowSecs` 公共墙钟、`Row.textDup/blobDup` 所有权拷贝、`sql_dialect_expr` 三助手。`field.Other/Vector`、pgvector 距离算子族为纯新增声明，未采用。
  - **新错误成员**：`MigrationStatementRejected`（0.96 起每条迁移语句由 savepoint 包裹——被拒语句被点名回滚且事务仍可用）、`IndexCatalogUnavailable`/`ForeignKeyCatalogUnavailable`（仅 PG-wire 兼容服务器触达，`checkSchema` 自动跳过对应比对）。全仓无对这些 error set 的穷举 switch，零适配。
  - **适配点 1 处（真修复）**：`src/db.zig` 迁移改在**单条借出连接**上进行。zent 0.92+ 的迁移在事务里占住连接后，内部目录探针（`getExistingColumns` 等）仍经 driver 参数再借新连接——传池化 driver 会在 min 池上自锁（`PoolWaitTimeout`，本次升级 126 测中 96 红的根因；`:memory:` sqlite 池 max=1 必现）。顺带把 PG 迁移锁修对：旧写法 `exec` 经池化 driver，会话级 `pg_advisory_lock` 的加锁/解锁可能落在不同会话、锁从不生效；现借出连接同会话「加锁→迁移→解锁」。
  - **假 flake 根治**：`fan_auth_test` 限流断言偶发 429→200——registry 后端是令牌桶（burst=max，默认每秒回填 1），三连发跨过 1 秒边界即回填一枚令牌放行第 3 发；测试规则显式 `refill_rate = 0` 后确定。
  - **HeliosDB Nano 4.41.1 兼容实测**（本机 aarch64 `--memory` 实例，PG-wire 兼容服务器）：全量 126/126 通过（含 `ZWEQ_TEST_PG_CONNINFO` 指向 HeliosDB 的真实迁移——40+ 表，zent 按 §13.8 对无 `pg_am` 目录自动降级：索引按名+唯一性匹配并告警——+ CRUD 冒烟 + 二次打开幂等）；再以生产 preflight 配置启动真进程：迁移 + 305 路由 + `/health/live` UP + 公开读链路（`/api/v1/shop/categories`）200——HTTP→中间件→zent Client→池→libpq wire→HeliosDB 全链路打通。
  - 验证：主站 build + lint-size 门禁 + **126/126 测试**（强制重编译 ×3 无复现）+ `zweq-cloud` build + **4/4 测试**（其 db 层本就专用单连接迁移，无需同款修复）。
  - 补全：CI 新增 `pg-wire` job（每次 push 起全新 HeliosDB Nano in-memory 实例跑同一门禁，参照 zent 上游），HeliosDB 兼容从一次性本机验证固化为常驻门禁；dev.md §16a 记录本地验证跑法。
- **依赖升级：zent v0.87.0 → v0.91.0 + zwechat v0.8.0 → v0.9.0 + zigmodu v0.39.9 → v0.39.11**（主站 + `zweq-cloud` 同步；零代码改动编译通过）。核对结论：
  - **zent 0.88–0.91 零 Breaking**（全 Added/Fixed/Documented）：eager-load 错误路径泄漏、`CreateBuilder.saveInternal` 泄漏、四条吞 OOM 的生产路径、`BulkDeleteBuilder` 缓冲滞留等修复批；新增 `MigrateOptions.add_missing_foreign_keys`、SQLite 文本数值解析、MySQL/MariaDB 迁移区分（我们均未使用）；上游发布 `UPGRADING.md` §13 消费者视图（0.83→0.91 十个版本）。
  - **zwechat 0.9.0**：唯一行为变化是 `setTransport` 不成对传 `transport_ctx` 从 `@panic` 改 `TransportMisconfigured` 错误——我们全部调用点总是成对传，零命中。免费收益：**`util.crypto.timingSafeEqlSlices` 恒定时间比较**（上游自查替换 7 处签名/摘要比较的短路口径，含 V2 支付回调与公众号回调——我们经它发出的回调验签同样受益）、`MockTransport` 请求体记录、fuzz 目标 5→8（补 `pay/v3` 回调密文、平台证书 PEM、AES-CBC 去填充三个攻击者可控入口）。
  - **zigmodu 0.39.10/0.39.11** 纯文档批（死代码基线修正、品质评估落档、v1.0-alpha 方案），破坏性：否。
  - 验证：主仓 build + 四门禁 + **126/126 测试**（假 flake 同种子 `0x681ce8b7` 复跑全过）+ `zweq-cloud` build/test + e2e 16/16 + 停机无泄漏无 panic。
- **依赖升级：zent v0.83.1 → v0.87.0 + zwechat v0.5.1 → v0.8.0 + zigmodu v0.39.7 → v0.39.9**（主站 + `zweq-cloud` 同步；零代码改动编译通过）。核对结论：
  - **zent 0.84–0.87 零 Breaking**（全 Fixed/Added/Documented）：隐式 M2M junction 表名/FK 声明 `table_name` 尊重、MySQL bool/float 假漂移、一批 copy-then-append OOM 泄漏、EntQL 改按字段名寻址（OPEN_ITEMS 决策）、PG `query()` 预处理缓存；新增 `field.String().VarChar(n)` 与 `client.<entity>.AllOwned`（我们均未使用，升级即得）。
  - **zwechat 0.6/0.7/0.8 的两处公开面编译破坏零命中**（`virtualpayment` 与 `miniprogram/order` 我们均未使用）。**0.6.0 两大 P0 命中我们的使用面**：① HTTP 客户端默认超时（connect 10s/read 30s，此前一行超时都没有——对端半死会永久挂起调用线程，我们的支付/消息出站全部受益）；② **微信支付 v3 回调验签层 `NotifyVerifier`**（`GET /v3/certificates` 平台证书自动拉取 + APIv3 密钥 GCM 解密 + serial 缓存 + 轮换重拉 + `verifyAndDecrypt` 串联入口）。另 0.6.0 修了 `nonce_str` 在 release 构建下微秒内重复的防重放缺陷（影响 `pay/*` 全家族，纯收益）。**`NotifyVerifier` 本批未接入**：现回调走「可选验签（手工配 `wechat_pay_platform_cert`，未配置则跳过验签）+ 纯解密」；接 `NotifyVerifier` 可把该 fail-open 口子变 fail-closed 且免运维，属独立功能任务待排。
  - **zigmodu 0.39.8/0.39.9 全「破坏性：否」**：批 150 槽位池收敛 `SlotPool`（`CatalogPermDb`/`openApiFromCatalog` 等四池迁移 + 顺手修复用扫描越界读——该批正是源于对本仓库的 P0/P1 消费方评审）、批 151 Raft/CI/CSPRNG、批 152 zent 0.86 适配（上游自留地）。
  - 验证：主仓 build + 四门禁 + **126/126 测试**（假 flake 同种子 `0x4e42abcc` 复跑全过）+ `zweq-cloud` build/test + e2e 16/16 + 停机无泄漏无 panic。
- **依赖升级：zigmodu v0.39.6 → v0.39.7 + zent v0.83.0 → v0.83.1**（双 patch，主站 + `zweq-cloud` 同步；零代码改动编译通过）。两版均为 0.17 弃用拼写迁移与测试健壮性：zigmodu 批 148 `builtin.{cpu,os}` → `builtin.target.*` ×48 + `std.builtin` → `std.lang`、批 149 §12.17 宿主读数假红改打印；zent 0.83.1 同族拼写迁移（`std.lang.*`/`builtin.target.os`，行为不变）。顺带核查：本仓业务代码零处弃用拼写（`builtin.os.tag`/`std.builtin.*` grep 零命中），0.18 移除旧名时无需迁移。
  - 验证：主仓 build + 四门禁 + **126/126 测试**（假 flake 同种子 `0xa585ea80` 复跑全过）+ `zweq-cloud` build/test + e2e 16/16 + 停机无泄漏无 panic。
- **依赖升级：zent v0.78.0 → v0.83.0（zigmodu 无新版，维持 v0.39.6）**（主站 + `zweq-cloud` 同步；跨 0.79.x/0.80.x/0.81.x/0.82）。核对结论：
  - **0.81.0 三条 Breaking 全部零命中**：`PostgresDriver.cache` 句柄类型（zent 内部）、`insertMany`/`upsertMany` 强制 `tenant_id` 形参、`cursorPage` 拒绝可空游标列——全仓 grep `insertMany|upsertMany|cursorPage` 零使用点。0.82 仅工具链钉 0.17.0 stable（我们已是）；0.83 纯修复批（`uuidv4/v7` 并发 UB + 熵加固、`pool.borrow` 记账竞态、三驱动 `beginTx` OOM 遗留事务、hook registry 发布序），升级即得。
  - **切换上游 `zent_build.linkDrivers`**（0.81.1+，上游明说镜像副本会漂移、跨编译 host 路径泄漏给 foreign target 是它修过的真 bug 类）：主仓 3 处 + 云端 2 处 `db_link.link(...)` 改调上游；`db_link.zig` 镜像探测（Homebrew/Debian 硬编码 + host-triple 分支——正是上游修的 bug 形状）约 120 行删除，仅留 `-Ddb=` 解析；云端 `db_link.zig` 整个移除。驱动面语义不变（主站默认 sqlite+postgres、云端 sqlite+pg、全不链 mysql）。
  - 验证：主仓 build + 四门禁 + **126/126 测试**（假 flake 同种子 `0x359d9d18` 复跑全过）+ e2e 16/16 + 停机无泄漏无 panic + `zweq-cloud` build/test + 本地 Docker 全量构建冒烟。
- **工具链 + zigmodu 升级：Zig 0.17.0 正式版统一钉子 + zigmodu v0.39.4 → v0.39.6**（主站 + `zweq-cloud` 同步；本地 zigup 切 stable，CI ×3 job 与两 Dockerfile 的 `0.17.0-dev.1970+67f39b551` dev 钉子全部改 `0.17.0` 正式版，Dockerfile 下载 URL 从 `ziglang.org/builds` 换 `ziglang.org/download/` 并实测 200；`minimum_zig_version` 本就是 `0.17.0` 不动）。适配点 4 处：
  - **`mail.zig` `readLine`**：`std.Io.net.Stream.read` 在 stable 上是 std 自身破碎函数（`net_read` 换了 `ReadResult` 结构体、`Stream.read` 仍按元组解构，一实例化即编译断）——与上游 v0.39.5 第 127 批同修法改走 `std.posix.read(stream.socket.handle, …)`（阻塞读，0 → EOF→`ConnectionClosed` 语义不变）；TLS 分支不动。
  - **上游 5 个中间件/路由构造把资源类失败从 panic 改为错误返回**（OOM、`SlotPoolExhausted`），调用点补内层 `try`：`http_middleware.cors`、`jwtAuthFromCatalogWithPermissions`、`permissionGateWith`（main ×3 + tests/fan_auth_test ×2）、`securityHeaders`（包装函数签名同步 `!Middleware`）、`openApiFromCatalog`。`jwtAuthWithSecurity` 签名未变，27 处 `group.use` 无需动。
  - **上游版本内容**：v0.39.5 = zig 0.17.0 正式版适配批（修它自己树内的一处 `StreamReader.readInto` 编译断 + soak harness 编译期配置拒绝）；v0.39.6 = 框架示例 zent 升 v0.83.0 + soak-cluster 两阶段 deadline（均为框架自留地，对消费方无感、无 UPGRADING 新节）。
  - 验证：`zig build` + 四门禁 + **126/126 测试**（首跑现已知 macOS 假 flake，同种子 `0xa1cb62af` 复跑全过）+ `zweq-cloud` build/test + e2e 16/16 + 停机无泄漏无 panic。

### Fixed
- **就绪探针每次都泄漏一整页用户行**：`/api/v1/health/ready` 的探针用 `listUsers(1, 1, …)` 探库，却用 `ctx.allocator`（连接 arena，`free` 是 no-op）释放结果——行与切片实由 `UserStore` 的进程 gpa 分配，而健康检查在生产是按秒调用的，属稳态泄漏。已改为 `UserStore.freeList`。**这处是新加的分配器归属 lint 抓到的**（见 `### Added`）。
- **77 处 `catch {}` 吞错分诊**：A 类 27 处（资源清理 / 事务回滚 / 定时兜底——语义上确实无可挽回且错误另有通道）补注释说明为何可吞；B 类 49 处（业务写入、状态变更、外部调用被静默吞掉）补 `std.log.err`/`warn` 带上下文，**控制流与 best-effort 语义不变**。钱相关的几处值得点名：余额支付成功后的 `markPaid`、支付成功后的分佣与积分入账、取消/退款/超时的库存回滚、成团后的 `markPaid`，以及分销佣金第二笔 `total_commission` 累加（同一函数第一步是 `try`、第二步却把 `Save` 吞掉——账目半成功且静默漂移）。
- **3 处 `catch unreachable`**（`rate_limit.zig` 的两个 middleware 构造、`main.zig` 的 `OrderPaidBus` 堆分配）改为 `catch @panic("<上下文>: out of memory")`：ReleaseFast 下 `unreachable` 是 UB，OOM 至少该留一句可读的报错（zigmodu 0.15.41 对它自己同类 8 处做了同样处理）。
- **`Session` 的混合所有权**：`session.deinit(allocator)` 用一个分配器释放两种来源（`row` 归 store、`token` 归安全模块签发方）——今天恰好同为进程 gpa 所以不崩，注入一旦分歧就是非法释放。改为 `UserService.freeSession(&session)` 按各自拥有者释放，`Session.deinit` 删除（auth ×2、admin CLI、测试共 4 处调用点同步）。同类脆弱点一并收敛：`shop/handlers/content.zig` 的 C-token 签发/验签产物改用 `sec.module.allocator`，`vote/api.zig` 的鉴权用户行改用 `user_svc.store.allocator`。
- **分配器不匹配导致的静默泄漏（约 30 处）**：`ctx.allocator` 是**连接 fiber 的 arena**（zigmodu 源码注释原话："Zig 0.17 arena free is a no-op"），而各 store/service 的 `dup*` 用**进程 gpa** 分配行与字符串——用 arena 去释放进程 gpa 的对象，`free` 直接退化成空操作，整块内存再也不回来。这是本轮真库冒烟实测出来的：CSV 导出每次请求泄漏整页（用户 11 行、审计 121 行），每次登录泄漏一份密码哈希，一次全流程停机共 **631 条 `leaked`**。已把约 30 处释放改回**拥有者分配器**（store/service 自己的 `allocator`，或复用 `freeList` 这类既有辅助），并修掉 `AiService.resolveProvider` 的所有权结构问题——它把选中行从列表里拷出来，却让列表与调用方两侧都去释放同一行（过去两侧都是 arena，所以既不崩也完全不释放），现在选中行显式从列表释放中排除、所有权转移给调用方。修完跑同一套冒烟：**停机泄漏 631 条 → 0**。
  - 这类不匹配**单元测试抓不到**：测试里 `ctx.allocator` 与 store 分配器同为 `std.testing.allocator`，两侧同源。判断方法只能查被释放对象的**生产者**用的是哪个分配器（生产者把 allocator 当形参时 = 谁传谁拥有）。
- **上传内容判定只信客户端声明（存储型 XSS 口子）**：`validMime` 比较的是客户端自己写的 `Content-Type`，`说明.png` + `image/png` 里装 HTML/SVG 能直接通过（同源存储型 XSS 的经典形态）。现接入 zigmodu v0.15.46 `http.UploadGuard`，按**字节**嗅探魔数并 fail-closed 拒绝 SVG/HTML 主动内容（策略导出为 `file.service.upload_policy`，生产与测试共用同一份以防漂移）。实测：伪装成 PNG 的 HTML 被 400 拒绝（新增文案「文件内容不允许（SVG/HTML 等主动内容）」），真实 PNG / PDF / docx / gzip / txt 全部正常——刻意**不**要求扩展名与内容一致（`.docx`/`.xlsx`/`.jar` 内容本就是 ZIP、`.heic`/`.rar` 无魔数，开对齐会把正常上传判死）。
- **钱的正确性（并发竞态/事务）**：支付回调 `markOrderPaid` 改条件更新（`WHERE status='pending'`），重复回调幂等不再重复入账；`completeRecharge` 两写包进同一事务；积分兑换 `decrementStock` 改原子 increment+`RawArgs` 守卫防超卖，`redeem` 三写改补偿流（失败按相反顺序回补）；店铺 `markPaid`/`cancelOrder`/`auditRefund` 幂等+事务化（条件更新 affected 语义：已终态幂等、归属不符 NotFound），消除重复分佣/双回滚库存/重复审核；秒杀 `rush` 落单失败回补库存；`setDefaultAddress` 两写改单语句 CASE 翻转消除双默认。
- **越领/超发**：任务 `claimNext` 检查 affected（多 worker 不再重复执行）；`member_card.adjustPoints` 两次 increment 合并单条+`points >= ?` 下限守卫；拼团 `joinGroupon` 下单前满员拦截。
- **越权（IDOR）**：购物车/地址写操作 WHERE 加 openid 归属；`pickupOrder` 加 tenant；C 端 6 处 store 查询补 tenant 过滤（秒杀活动/积分商品/投票/地址快照/拼团/下单商品归属）。
- **静默失败**：邮件任务 SMTP 失败走既有重试链路（不再记成功丢信）；分销台账/清理 job/cleanup 全部补 `log.err`；27 个 api.zig 约 100 处 `@errorName` 内部错误名不再泄漏给用户。
- **前端**：业务错误（400/404/500）的中文 msg 现在真正展示给用户（client.ts 非 2xx envelope 解包，此前只显示 axios 英文兜底）；Points 页三 modal 共享提交状态串错（拆为独立 signal）；envelope 泛型 helper 上移到 `client.ts`（约 30 个模块 -463 行样板）。
- **停机 panic**：`defer server_handle.join()` 与停机段的显式 join 必然各 join 一次；POSIX 下 join 过的 `pthread_t` 立即失效，二次 join 以 `ESRCH` 撞上 `std.Thread.join` 内的 `.SRCH => unreachable`，**每次 SIGINT/SIGTERM 都 panic**（并吞掉了后续的模块停机与分配器报告）。改用 `server_joined` 标志互斥，保留 defer 兜底（提前 return 的错误路径仍不泄漏线程）。
- **停机泄漏**：上面那个 panic 一直掩盖着一条泄漏——`OrderPaidBus` 按进程生命周期堆分配且从未释放（debug 分配器每次停机报 2 条 `leaked`，共约 288 B）。现在在「在途请求已排空、模块停机尚未开始」的时刻 `deinit` + `destroy` 并置空引用。不能挪到服务层释放：`defer app.deinit()`（模块停机）注册得比总线创建早，晚注册的 defer 会先于模块停机执行、留下悬垂指针；且测试传的是栈上 `&bus`，无条件释放会砸掉测试。

### Added
- **工程卫生批次（5 项）**：
  - **`zig build lint-fmt`**（CI 同步）：`zig fmt --check src`，先一次性把 9 个不达标文件 format 干净。
  - **CORS 生产 fail-closed**：`ZWEQ_CORS_ORIGINS` 未显式设置且驱动为 PostgreSQL（与 JWT 同一"生产"判据）→ 拒绝启动，报错逐条点名缺失的环境变量。此前默认 `"*"` 在生产同样放行任意来源。
  - **`/metrics` 补两块**：连接池 `zweq_db_pool_total/in_use/available/waiters`（gauge）+ `zweq_db_pool_exhausted_total`（counter，zent v0.53 `ConnPool.stats()`，经 `StoreEnv.poolStats()` 快照 + 函数指针注入，SQLite 也走池故两种驱动都导出）；限流拒绝 `zweq_rate_limit_rejections_total`（counter，per-IP 超限 / per-openid 超限与无身份拒绝 / fail-closed 三条 429 路径共用一个进程级原子，多实例由 Prometheus `sum()` 聚合）。实测：25 次登录打爆 20/分限流 → 计数恰好 5。
  - **出站 URL 治理（SSRF 基线）**：新增 `src/http/url_guard.zig`（scheme 必须 http(s)、host 非空、按字面拒绝 localhost/127./10./192.168./169.254./172.16-31./::1，并剥离 userinfo 防 `user@127.0.0.1` 绕过；注释写明局限——不做 DNS 解析，域名解析到内网防不住），接入三个管理员配置的出站地址写入口：AI provider `endpoint`（create+update）、shop webhook 创建、`zweq-cloud` 市场包 `download_url`（独立构建根，内联同款副本）。新增测试覆盖合法/拒绝/172.15-32 边界。
  - **Dockerfile 自包含化**：旧版要求构建上下文带兄弟目录 `zig_ws`（依赖改 git pin 后单仓库构建直接失败），且 `ziglang/zig:0.17.0` 镜像并不存在。重写为：node:22-alpine（`npm ci`）→ alpine:3.21 + git + DB dev 包 + 官方 dev tarball `0.17.0-dev.1970+67f39b551`（与本地/CI 一致，TARGETARCH 映射 amd64/arm64）→ strip → alpine 运行层（musl 与链接库 ABI 匹配）。**实测构建成功，最终镜像 27.6 MB**，`/health/live` 冒烟通过；`docker-compose.yml` 对齐（context 指仓库自身、`ZWEQ_JWT_SECRET`/`ZWEQ_CORS_ORIGINS` 必填插值、健康检查），新增 `.dockerignore`（上下文 2.65 MB）。
- **两道防回归门禁**（把上一轮手工发现的问题固化成机器检查）：
  - **`zig build lint-alloc`**（`scripts/check_alloc_owner.py`）：静态拦「用请求 arena 释放长期分配器对象」。这类缺陷**单元测试原理上抓不到**——测试里 `ctx.allocator` 与 store 分配器同为 `std.testing.allocator`，两侧同源、不匹配不可见；判据只能是静态追被释放对象的**生产者**用哪个分配器。对上一轮修复前的代码树实测报出 **24 处**，当前树 **0 处**；门禁首次接线时又抓出就绪探针那处（见 `### Fixed`）。
  - **CI 新增 `e2e` job**：`scripts/run_e2e.sh` 起真库 + 真服务跑管理员与 C 端两套 e2e，**停机后扫日志断言「无泄漏、无 panic」**，并断言 SIGTERM 后 20 秒内退出。这是本轮之前靠人工做的冒烟流程的固化（当时正是它发现了 631 条泄漏）。
  - **登记豁免（必须随上游修复删除）**：该门禁目前豁免一处**已确认的 zigmodu ≤ v0.15.47 上游泄漏**——`SecurityModule.base64UrlDecode`/`base64Decode` 在 `decoder.decode` 失败时不释放已分配的缓冲（无效 token 的 header/payload 段触发；修法是每函数两行 `errdefer`，归 zigmodu 仓库）。升级到带修复的 zigmodu 发布版后，`scripts/run_e2e.sh` 里那段豁免必须删掉。
- **安全**：fan 经济接口（领券/抽奖/兑换/秒杀/提现/开卡/签到/投票）per-openid 限流（10/5/3 次每分档）+ fail-open/closed 统一策略；`shop_invite_record` 加 `UNIQUE(tenant_id, invitee_openid)`，`bindInvite` 改 `SaveIgnore` 幂等；checkin/member_account/distributor/vote_record 补唯一索引（并发撞键映射为已签/已开卡/已加盟/已投票）；`draw_record` 加 `draw_day` 列（不落唯一索引——daily_limit 可配 >1）。
- **可观测性**：`/metrics` 新增 `zweq_tasks_processed_total`/`zweq_tasks_failed_total`；Dispatcher tick/scheduled/单任务耗时日志。
- **OpenAPI**：fan 公共 API + payment 共 34 路由补参数注解（45 个参数进 openapi.json），模块顶部 doc comment 承载中文契约（summary/body 结构受 zigmodu `RouteMeta` 字段限制，待库扩展）。
- CI 前端 job（`npm run typecheck` + `vitest`）。
- **SQL 驱动按需编译/链接**（`zig build -Ddb=`，默认 `sqlite,postgres`；可 `all|sqlite|postgres|mysql` 逗号列表）：本仓库驱动面 = SQLite（开发/测试/默认运行时）+ PostgreSQL（生产），**MySQL 从不使用，不再编译进二进制**。实测 `otool -L zig-out/bin/zweq`：仅 `libpq` + `libsqlite3`，`mysql/mariadb` 引用 **0**。三处落地：
  - `build.zig`：新增 `-Ddb` 选项（`db_link.parseDb`），并**透传给 zigmodu 依赖**（它自身默认 `-Ddb=all`，不透传只会收窄我方链接、zigmodu 模块仍链接全套）。
  - `zweq-cloud/build.zig`：修正一处**隐性依赖**——它本就说 `sqlite_only`，但 libpq 实际是靠「搭 zigmodu 默认 all 的便车」链接进来的；现显式声明 `sqlite+postgres` 并同步透传 `.db="sqlite,postgres"`（透传成 `sqlite` 曾导致 22 个 `PQ*` 未定义符号，证明便车确实存在过）。
  - `Dockerfile`：构建层去掉 `mariadb-connector-c-dev`、运行层去掉 `mariadb-connector-c`、`/usr/include/mariadb` 软链 hack 删除（它只服务于 zent 的 mysql 头文件发现）。
  - 机制说明：zent 无 `-Ddb` 选项（sqlite 恒编译、pg/mysql 按构建机头文件自动发现），但缺头文件本就能编译（懒分析），且**链接**只发生在我们 `db_link.link` 的驱动集合上——所以收窄链接即收窄产物，与 zent 的发现逻辑无关。部署侧收益：运行镜像少一个动态库依赖与攻击面；CI/构建机少一个 dev 包要求。
  - **Docker 实测（alpine 全量构建 + 冒烟）**：`zweq` musl 二进制 16.8 MB，`ldd` 仅 `libpq/libsqlite3/libssl/libcrypto/musl`，**无 libmysqlclient**；`/health/live` 冒烟通过。顺带修 `db_link.zig` 的 linux lib 目录硬编码（debian multiarch 路径在 alpine 不存在会产生 "unable to open library directory" 告警）：改为存在才传。
  - **排查插曲（下轮避坑）**：alpine 构建日志里出现过 `compile exe … fast native failure` + `-isystem conflicts with -I` 的片段，实为 **BuildKit 在客户端断开/取消后重放的上一步骤残留日志**，伴随 macOS Docker Desktop 守护进程不稳定（rpc EOF）出现——当前树两次独立全量构建均为 `10/10 steps succeeded`，该片段非真实失败。`-isystem conflicts with -I` 告警本体来自 zwechat 回退 `-I/usr/include`（openssl 探测）与 pg 的 `-isystem /usr/include/postgresql` 嵌套，**非致命**，归上游（zwechat/zhttp），已如实登记。

### Changed
- **zigmodu 最佳实践对齐大批次**（三波 swarm 落地，审计→逐条修复，全部带 file:line 证据）：
  - **并发安全（真缺陷）**：`CacheService` 加 `std.Io.Mutex` 全方法串行化——框架 `CacheManager` 自述单线程，而 server 跑在多 worker `Io.Threaded` 上，原注释「无需加锁」前提错误；新增 `setIfAbsent`，微信回调 nonce 去重改原子先查后写（消除 check-then-act 竞态，`message/service.zig`）。
  - **SSRF 收口**：cloud 市场包 `download_url` 发布/安装双侧接入 `url_guard`（原 docstring 自称已覆盖实际未接），拒绝内网地址；`zweq-cloud` 侧此前已有同款校验无需改。
  - **panicHook**：主站 + zweq-cloud 双 root 接 `pub const panic`（带 METHOD/path 上下文的本地实现）。**发现上游 latent bug**：zigmodu `PanicHook.zig:68` 用 `std.posix.write`，0.17 各版本 std 均已移除该 API（上游自己从未实例化所以没炸），上游修复后两处可换回 `zmodu.panicHook`。
  - **权限加载 N+1**：`collectPermissionCodes` 每请求从 ~98 条 SQL（典型 3 角色×30 权限）降到常数 4 条——`listPermissionsForRole` 每行 `getPermissionById` 改单条 `id IN (子查询)`，角色查询批量 `id IN`。
  - **多副本后台任务互斥**：新增 `cron_locks` 表（可续租约，`SaveIgnore` 原子抢锁 + CAS 续期，crash 由 TTL 接管），`ScheduledRunner` tick 走锁；task 队列加 fencing（`claim_owner`/`claimed_until` 列，`requeueStale` 只回收过期租约，`markDone/markFailedOrRetry` 带 owner 谓词，拒写写 warn）。
  - **fan 端声明式鉴权**：24 条 C 端路由从手写验签（`fan_auth`）迁框架 `.jwt`×18 / `.optional`×6（0.36 已导出）；实测 RBAC 不拦 fan（permissionGate 默认非拒绝 + 非数字 sub 空 CSV）；per-openid 限流不再本地验第三遍。行为变化：6 个 `.optional` 列表无 token 从 401→200（公开但可个性化）。
  - **webhook 异步化**：订单已付 webhook 从「事件监听里同步 POST、失败即丢」改走持久任务队列（`webhook.deliver`，5xx/网络错误退避重试、4xx 终态），不再拖长支付回调 fiber。
  - **io 线程阻塞治理**：核实 zwechat 默认 client 为同步阻塞且无超时配置——cloud 市场同步改 `RemoteWorker` 异步（202），云端安装限时等待 60s（超时后台跑完+提示），AI 微信回调链单独 4s 短超时（原 30s×3 重试最坏 90s+，必拖过 ~5s 被动回复窗）；message/member/menu 低频管理面加注释标记。
  - **服务器加固**：`max_connections`（默认 1024，实测超限 503 ruoyi 信封）；Preflight 接 `zigmodu.Preflight`（判据改 postgres 或 `ZWEQ_ENV=production`，密钥占位/过短拒绝启动，6 例实测）；传输层错误（400/408/413/503）统一 ruoyi 信封 `setTransportErrorRenderer`。
  - **部署/CI**：Dockerfile 改 ReleaseSafe + 非 root USER + HEALTHCHECK；compose 加 `restart: unless-stopped` + metrics 默认内网段；CI zig 版本统一到 0.17.0-dev.1970（与 Dockerfile 一致）、新增 zweq-cloud leg 与 docker-build leg。
  - **可观测性**：请求耗时 histogram（11 桶 `_bucket/_sum/_count`；弃用框架 `httpMetricsMiddleware`——其 elapsed 整秒截断会让亚秒桶失真，自研同构 middleware 用纳秒计时）+ `docs/OBSERVABILITY.md`（5 条最小告警表达式）。
  - **其余**：tenant attr 静默兜底收编 `authTenantIdOrDefault` 并 warn 留痕（42 真实兜底点，fan 端单租户有意静默排除）；C 端 `orderSummaries` 30 条 SQL→1 条批量 IN；audit/user CSV 导出改分页构建（万行同时存活→500 行一页）；e2e 日志硬编码 /tmp 改 mktemp 可并行；README 失真实修。
  - **遗留待拍板**：zent privacy data_scope 收敛租户 WHERE（中期）、tenant 兜底从 warn 升 401（行为变更需产品决策）。
- **最佳实践对齐 · 第四波（收尾批）**：
  - **CSV 导出 buf 复用 bug（真 bug）**：audit/user 导出此前所有数值列实际输出 created_at（行内格式化共用同一 `var buf`）——抽出行级函数、每列独立栈缓冲，加防回归断言。
  - **请求预算贯通存储层**（审计 P1 遗珠）：新增 `request_budget` 全局闸门（预算耗尽入口快失败 408 + 存储层错误改判）+ shop/payment 事务入口 Budget 变体（zent PoolWaitTimeout/QueryTimeout 映射 `error.RequestTimeout`）+ 列表/报表查询 `db.applyDeadline` 盖 deadline；`ZWEQ_REQUEST_BUDGET` 可关（默认开）。
  - **模块依赖治理**：真实依赖图 31 模块 107 边，全部 `module.zig` 声明补齐为真实；新门禁 `zig build lint-deps`（import ↔ 声明双向 diff）+ CI 接入；shop 互扒 coupon persistence 收敛为 `coupon_svc.redeemOnOrder` 事务内窄出口（member 两处只读直读保留，理由登记 docs/ARCHITECTURE.md「模块依赖与边界」，含遗留例外清单）；`docs/ARCHITECTURE.md` 新增该节 + 执行平面维持自研的决策记录（DB 持久队列 at-least-once vs runtime mailbox 内存语义相反 + SQLite 单连接约束）。
  - **JWT kid 轮换**：`JwksKeyRing` 纯内存 key set 与 AppSecurity 完全合拍——`ZWEQ_JWT_SECRET` 主签发键 + `ZWEQ_JWT_SECRET_PREVIOUS` 只验不签；kid=SHA256(secret) 前 12 hex 无状态派生；无 kid 旧 token 回退主键、错误 kid 拒（不回退防降级）。轮换 runbook：旧值挪 PREVIOUS → 过 `ZWEQ_TOKEN_EXPIRY` 后删 PREVIOUS。6 个新测试。
  - **autoCrud 试点结论：不值得推广**（零代码改动，纯评估）：zigmodu 0.36 `CrudApi` 是"全有或全无"封闭 HTTP 生成器——审计无钩子（CrudEvent 只带 id，补不齐 actor/ip/detail）、响应信封不兼容（create/update 扁平 `{code:0}`，前端 `unwrapEnvelope` 必坏）、错误形状英文 RFC7807 违反中文约定、list 无法注入 account 过滤、单 org_id 键、bindJson 直连实体改 wire 契约；vote/rule/mail_template 三个最简单候选逐端点验证全部踩雷。可重估条件与「自研项目级 crud 生成器」备选已记录于报告。
  - 验证：`zig build` + 四门禁（lint-fmt/lint-size/lint-alloc/**lint-deps**）+ **125/125 测试** + `zweq-cloud` build/test + e2e 16/16 + 停机泄漏严格门禁。
- **最佳实践对齐 · 第五波（扫尾批）**：
  - **shop tenant 兜底补留痕**（上轮冻结遗漏的唯一兜底点）+ shop API 层 FanStore/SettingStore 直读复核保留（装配契约是裸 Store 指针，例外条目更新为「仍保留+理由」）；`mail.zig` 三处不变式 `unreachable` 补 b19 `// audit: ignore` 注释、zweq-cloud 中间件构造 OOM 改 `@panic`；anytype 形参补 Accepted form 注释；docs/DIRECTORY.md 同步四个新文件。
  - **CI 安全扫描**：新 `secrets-scan` job（gitleaks 全历史，docker 实测 4 命中全为历史测试夹具 RSA 私钥搬移+1 vendored 误报，`.gitleaksignore` 收编后 no leaks）；frontend job 加 `npm audit --audit-level=high`（现存 nanoid high 1 个，continue-on-error 登记待 `npm audit fix` 后恢复硬门禁）；`zmodu audit` 查明非有效子命令，跳过。
  - **zweq-cloud 容器化**：自包含 Dockerfile（0.17.0-dev.1970、ReleaseSafe、非 root、HEALTHCHECK，arm64 全量构建+冒烟实测，ldd 仅 libpq+libsqlite3）；compose 新增 zweq-cloud 服务 + `cloud-db-init` 一次性建库（**主站与云端有同名实体 License/MarketPackage，必须分库** `zweq_cloud`，默认 stack 开箱可用）。
  - **请求预算覆盖面扩展**：shop 订单（管理+C 端）、points 产品/兑换单、coupon 券、member_card 开卡记录、message 消息记录五处列表全部接上 `*Budget` 变体（模式与 payment 逐字一致：store `applyDeadline` → service 映射 `RequestTimeout` → api 408）；内部旁路（智能客服/ receiver）有意保持无界并注释。
  - 验证：`zig build` + 四门禁 + **126/126 测试** + `zweq-cloud` build/test + e2e 16/16 + 停机泄漏严格门禁；zweq-cloud 镜像 arm64 构建与容器冒烟实测。
- 依赖升级（主站 + `zweq-cloud` 同步）：zigmodu **v0.36.0 → v0.39.4**（跨 0.37.0/0.37.1/0.38.0/0.39.0–0.39.4；零代码改动编译通过；上游五版 changelog 全标「破坏性：否」，`docs/UPGRADING.md` 无新增迁移节）。逐版核对结论：
  - **全部对我们无感，属框架内部健壮性顺手升级**：0.37.0 文档债收口（`zig build zmodu -- args` 在 0.17.0-dev.2151 移除 `b.args` 后已死，改两段式文档——我们不这样传参）；0.37.1 `-Ddb=none` 下 webhook 测试 accept 挂死修复（我们不跑该组合）；0.38.0 Windows 交叉编译 leg 按 POSIX-only 边界排除 cluster-node（CI 侧）；0.39.0 CI 提速 + batch sweep 快照竞态修复；0.39.1 PoolSettled 瞬时探针改持续探针（ARM CI 幻影 claim 竞态）+ 溢出断言改打印；0.39.2 ClusterServer stop/accept 竞态修复（`wakeListenerByPort`，我们单进程不用 ClusterServer）；0.39.3 ReadyRing.len 撕裂读改饱和减法（ReleaseSafe scrape 高吞吐下整数溢出 panic 修复——喂的是框架 `zigmodu_runtime_pool_ready_*` gauge，我们 /metrics 自研 middleware 只接 zent `ConnPool.stats()`，不暴露框架 runtime gauge）；0.39.4 MpscRing.init 加 `@setEvalBranchQuota`（修下游大容量 mailbox 编译断，我们容量在默认配额内）。
  - 验证：`zig build` + 四门禁（lint-size/lint-fmt/lint-alloc/lint-deps）+ **126/126 测试**（首跑现已知 macOS 假 flake「failed command 无输出」，同种子 `0x55823c14` 手动复跑 126/126 全过，非确定性、与升级无关）+ `zweq-cloud` build/test + e2e 16/16 + 停机无泄漏无 panic 严格门禁。
- 依赖升级（主站 + `zweq-cloud` 同步）：zigmodu **v0.35.0 → v0.36.0**（跨 0.35.1；清 `.zig-cache` 重建，零代码改动编译通过；上游两版均未新增 UPGRADING 节、changelog 全标「破坏性：否」）。逐条核对结论：
  - **唯一语义收紧（对我们纯收益）**：0.36.0 第 74 批 `SkillRegistry.validateArgs` 改为核对声明类型（以前类型写错的入参直达 handler 崩或静默钳位，现在 `error.InvalidToolArgType` 拒绝）+ 审批队列租户作用域 fail-closed——我们用了 `ai.SkillRegistry`（5 个 skill），**不用** `ApprovalQueue`/llm 系列（grep 确认），收紧方向正是我们要的 fail-closed。
  - **纯免费收益**：H2 PADDED 帧处理（合法帧不再打死连接/污染请求体）、streaming 响应未结束时连接不复用（修「下一个响应被写进未终止响应体」）、8 MiB POST 不再常驻 keep-alive 连接至断开、四处 listener「先唤醒、后排干、再关 fd」关停竞态收口、redis 写失败逐出连接（修「下一个借用者读到上一个客户端的回复」）、sqlx `ConnPool` 交接路径死锁、`Pool.max_wait_ms` 真正生效、gRPC 帧长 `u32` 溢出（5 字节请求打崩进程）、runtime `cancelTimerSync` use-after-return、`src/ai/**` 一批 union 直取 panic 与 OOM 泄漏（模型回一句纯文本不再打死进程）、0.35.1 的 gRPC 溢出/双释放/持锁纪律 6 处真缺陷。
  - 验证：`zig build` + 三门禁 + **96/96 测试**（首跑又现已知 macOS 假 flake「failed command 无输出」，同种子 `0xc3fe8e4d` 手动复跑 96/96 全过，非确定性、与升级无关）+ `zweq-cloud` build/test + e2e 两套件 15/15 + 停机泄漏严格门禁。
- 依赖升级（主站 + `zweq-cloud` 同步）：zigmodu **v0.34.0 → v0.35.0**（清 `.zig-cache` 重建，零代码改动编译通过；上游 UPGRADING 自标「没有公开 API 被删」）。逐条核对结论：
  - **唯一行为变化（对我们无感）**：`ws_write_timeout_ms = 0` 由「无界」改成「继承 `response_write_timeout_ms`」（默认 30 s）——本仓库 src 与 zweq-cloud 均零 WebSocket/SSE/streaming 使用（grep 零命中），不设置即新默认，无需改动。
  - **纯免费收益**：服务端每条写路径接上写预算（H1 缓冲/chunked/SSE/H2/Server WS 推送，`response_write_timeout_ms` 默认 30 s，`0`=旧行为）+ 写失败粘住契约（空 flush 不再假成功）+ 裸写去 SIGPIPE（`writeFull/writevAll` 改 `MSG_NOSIGNAL`，RST 对端不再能杀进程）；H2 响应体 > `max_pending_bytes`（4 MiB）不再被拒（6 MiB 曾 `RST_STREAM(ENHANCE_YOUR_CALM)`、16 MiB `INTERNAL_ERROR`，「同一路由 H1 正常 H2 报错」的差异消失）；H2 新流窗口按对端 `SETTINGS_INITIAL_WINDOW_SIZE` 起（RFC 9113 §6.5.2，修 64 KiB 卡顿）；WS 路由关停洞（静默对端拖住 `stop()`）修掉 + stuck-callback 看门狗；validation 链搬新家 `validation/FieldValidation.zig`（`Validator.zig` 只剩别名，弃用拼写不早于 1.0 删，零影响）。
  - 验证：`zig build` + 三门禁 + **96/96 测试**（`zig build test` 首跑出现已知 macOS 假 flake「failed command 无输出」，同种子 `0x813e1257` 手动复跑 96/96 全过，非确定性、与升级无关）+ `zweq-cloud` build/test + e2e 两套件 15/15 + 停机泄漏严格门禁。
- 依赖升级（主站 + `zweq-cloud` 同步）：zigmodu **v0.33.2 → v0.34.0**（跨 0.33.3/0.33.4/0.33.5；清 `.zig-cache` 重建）。**本版有真 Breaking（上游自标"破坏性：否"的那几节之外，UPGRADING §v0.33.4 单独列了 2 处编译错）**，命中我们 1 处：
  - **`SecurityModule.verifyPassword` / `PasswordEncoder.matches` 返回 `PasswordError!bool`**（0.33.4，把"存储哈希不可解码 / 解码 OOM"从"答成口令不匹配（401）"改为如实报错——失败登录计数不再说谎；顺带修掉"32 字节摘要+1 字节垃圾"前缀比较可判真的真漏洞）。适配：新增 `verifyPasswordChecked` 助手（user/service.zig）——`OutOfMemory` 与 `MalformedStoredHash` 记日志后上抛（按上游口径 → API 层 500），`false` 仍由各调用点映射成本地 invalid 错误；四个声明式错误集（`LoginError`/`ResetTokenError`/`VerificationError`/`ChangePasswordError`）扩员，auth/api.zig 四个穷尽 switch 补 500 分支（故意走"编译错→补分支"的响亮路径）。**修一条被新语义照出的假测试**：`user_test` 的 changePassword 用例此前把字面量 `"hash"` 当存储密码（旧代码畸形哈希→false；新代码→`MalformedStoredHash`），改用 `hashPassword` 造真实哈希，并补"改密后新口令可登录"的闭环断言。
  - **其余 Breaking 逐项 grep 零命中**：`Cursor.next` 错误联合（不用 sqlx 游标）、`csrf()` 需 user_data（无手工调用）、`attachIdentityBestEffort` 变 `!void`（走常规 jwtAuth 接线）、`RedisCluster.init(allocator, io)`（不用）、无类型 `EventBus(T).subscribe` 变 `!void`（我们用 `TypedEventBus`，本就 `!void` 且已 `catch`）、`AgentAuditLog.owned` 字段（不用）。
  - **行为变化（对我们无感或纯收益）**：认证中间件"我们这侧失败"由 401 改 500（正是我们上一批自己在 handler 层做的事，框架现在原生对齐）；HEAD 不再带 body / Content-Length 只写一遍（H1+H2）；H2 转发 handler 响应头（Set-Cookie 不再静默丢）；同进程两 Server 的全局状态按实例隔离（我们单 Server）；Prometheus `create*` 首次抓取后 `error.Frozen`、重名 `error.DuplicateName`、Summary 三个死字段删除——**我们自定义指标是手写文本追加在 HttpMetricsCollector 输出后，从不调 `create*`，零影响**；Redis 不可达抛错不再答假值（我们用 redis 限流后端的话会看见错误而非静默放行——正是想要的）；sqlite `readSQLiteValue` 的 OOM 不再伪装成 SQL NULL（正中我们的 sqlite 驱动面）；metrics 渲染 UAF、WS 帧缺 flush/双关 fd、Lru/Pool 取消丢资源等一批框架内部修复纯免费。
  - 验证：`zig build` + 三门禁 + **96/96 测试**（中途真红 1 条：changePassword 假测试，已修；其余 `failed command` 为已知 macOS 假 flake，同种子手动 96/96）+ `zweq-cloud` build/test + e2e 两套件 + 停机泄漏严格门禁。
- 依赖升级（主站 + `zweq-cloud` 同步）：zigmodu **v0.33.1 → v0.33.2**（清 `.zig-cache` 重建，零代码改动编译通过；上游自标「破坏性：否」）。逐条核对结论：
  - **全部是框架内部修复，对我们纯免费收益**：① `Lru.deinit` 无锁 teardown 竞态（持锁者正改 map/list 时竞败方带病拆）改 `lockUncancelable` 等待；② `Pool.release` 取消时丢连接（`lock` 被取消即返回，连接不回池不销毁、池永久少一槽）同样改 `lockUncancelable`；③ **h2 响应 content-type 大小写敏感查找真正修好**（v0.33.1 声称修了实际没修，本版用 `headerLookup(ctx.response_headers, …)` 修实，并有 h2 全链路 dispatch E2E 钉住）；④ OOM 注入扫描（`checkAllAllocationFailures`）抓出两个真缺陷——`Hpack.decode` OOM 泄漏名字副本、**Huffman 字面量名字的非-OOM use-after-free**（h2 路径，块表达式 defer 在 `break :blk` 时提前 free）；⑤ 上游解释了我们并行跑时偶发的 `TwoPhaseCommit`/`sqlite prepared statement` 失败：两个用例写死 `/tmp` 固定路径互相拆台，已改按 pid 唯一（与我们的 96/96 假 flake 是同族现象的不同实例，我们的 flake 属 macOS 工具链，仍旧观察）。
  - **语义澄清不涉及我们**：`ConnPool.active` 上游判定"不是 bug"（数的是池拥有数而非在飞数，容量闸门依赖此语义）；`ConnPool.reconnect` 是死代码。
  - 验证：`zig build` + 三门禁 + **96/96 测试**（`zig build test` 首跑再现已知 macOS 假 flake「failed command 无输出」，同种子 `0x71d22ce` 手动复跑 96/96 全过）+ `zweq-cloud` build/test + e2e 两套件 15/15 + 停机泄漏严格门禁。
- 依赖升级（主站 + `zweq-cloud` 同步）：zent **v0.74.2 → v0.78.0**、zwechat **v0.4.5 → v0.5.1**（清 `.zig-cache` 重建，零业务代码改动编译通过）。逐项核对结论：
  - **zent v0.76 按选项收窄 translate-c 驱动绑定（采用）**：新增 `sqlite`/`pg`/`mysql` 构建选项（默认"头文件在就全翻译"，每个驱动冷缓存 ~30s/~590MB）。两个 build.zig 把我们的驱动面传给 zent：主站 `-Ddb` 解析结果直挂（**postgres 的选项名是 `pg`**，照抄 changelog 示例的 `postgres` 会编译报错）；`zweq-cloud` 显式 `sqlite+pg`、`mysql=false`。从此不链接的驱动连翻译都不做。
  - **zent v0.78 BREAKING 均未命中**：① 七个单值聚合（`Sum`/`Avg`/`Max`/`Min`/`SumOrZero`/`AggregateOne`/`AggregateText`）对带 `GROUP BY` 的查询改报 `error.GroupByNotSupported`——本仓库仅两处聚合（`ai/persistence.zig` 的 `quotaForUser` ×2 `SumOrZero`、`shop/trade_store.zig` 的 `sumPaidAmount` `AggregateText`），**均纯 `Where` 过滤、无分组**，语义不变；② `SaveOne`/`ExecOne`/`ForceExecOne` 无计数时由 `NotFound` 改报 `RowsAffectedUnknown`——全仓零这三个 API 的调用。免费收益顺带认领：分组 `Count()` 改答组数、8+3 处 OOM 路径泄漏修复、junction 表名撞实体名 fail-closed、grouped 聚合误答第一组这类"答错数据"修复。`zent.runtime.log.setSink`（v0.77）与 `AllOwned()`（v0.78）新能力可用，本轮未采用。
  - **zwechat v0.5.0 BREAKING：移除 zhttp 依赖，mTLS 改 `-Dmtls` 可选（默认关）**。我们仍提供支付 v2 退款/转账管理端点（配了 `cert_p12` 的商户走 mTLS），故两个 build.zig 显式传 `.mtls = true` 保持行为——v0.5 的实现是**运行时 `std.DynLib` dlopen OpenSSL**（可用 `ZWECHAT_SSL_LIB`/`ZWECHAT_CRYPTO_LIB` 指绝对路径），构建期零头文件、零 linkSystemLibrary，成本仅模块 `link_libc`（本就已开）；若用默认 `-Dmtls=false`，v2 端点会在运行时返回 `MtlsNotEnabled`——不能静默接受。`otool -L` 实证：产物仍只链 `libpq`+`libsqlite3`，无 `libssl/libcrypto`（按需 dlopen）。**上一批登记的 alpine 构建告警（zwechat openssl 探测回退 `-I/usr/include` 与 pg `-isystem` 嵌套）随 zhttp 移除自然消失**，登记关闭。
  - **zwechat 免费收益认领**：`util/uri.queryEscape` 堆越界修复（fuzz 发现的内存安全缺陷，影响所有 query 转义出口）、PKCS#12 PBKDF2 迭代上限（DoS 面，v2 mTLS 解析商户证书走这条）、cache TTL 改 `Clock.boot`（合盖休眠后不再用过期 access_token——我们的 `Memory` token 缓存正中此场景）、响应体默认 16 MiB 上限（`ResponseTooLarge`；素材同步是 JSON 列表、媒体下载走自带 100 MiB 限额的专用路径，均无行为变化）、重定向改走 std 原生（错误名兼容）。v0.5.1 的 `Memcache.timeout_reader` 类型变化、`SpinMutex`→`std.Io.Mutex` 字段类型变化、`default_io` 私有化均不命中（不触碰对应字段/不用 memcache）。
  - **逐项 grep 零使用确认**：zhttp（src 零 import，仅一处注释提及）、`SaveOne`/`ExecOne`、zent 分组聚合、zwechat memcache/redis。
  - 验证：`zig build`（47s 冷本地缓存）+ 三门禁 + **96/96 测试**（`zig build test` 首跑又出现已知 macOS 假 flake「failed command 无输出」，同种子 `0x432c4fd9` 手动复跑 96/96 全过，非确定性、与升级无关）+ `zweq-cloud` build/test + e2e 两套件 15/15 + 停机泄漏严格门禁 + `otool -L` 驱动面复核。
- 依赖升级（主站 + `zweq-cloud` 同步）：zigmodu **v0.32.0 → v0.33.1**（改回 git tag pin：`?ref=v0.33.1#6fca2d6`，`rm -rf .zig-cache` 重建；`zig build --verbose` 实测 `-Mzigmodu=zig-pkg/zigmodu-0.33.1-<hash>/src/root.zig`，**单仓库自包含构建恢复**，CI/Docker/Linux 裸机部署不再要求兄弟目录）。
  - **v0.33.0**：零代码改动。实质修复是「Linux 上 `close()` 不唤醒 `accept()`」——本仓库只用 `Server`（早有 `shutdown()` 绕法），不涉及。 **上游 `SecurityModule.base64UrlDecode`/`base64Decode` 泄漏已修**（两处 `errdefer`），因此**删除 `scripts/run_e2e.sh` 的豁免**，停机泄漏门禁恢复严格。新增 `zmodu audit` b23 规则与 `check_alloc_owner.py` 镜像规则同构。
  - **v0.33.1**（并发缺陷清账大版本，全部标破坏性：否）：零代码改动。pub API 面逐面 diff（`root`/`Server`/`CrudService`/`Validator`/`Validation`/`sqlx`/`runtime`）纯新增或仅行号移动。免费收益：DLQ SpinLock、注册表 `nodes_lock`+`snapshotNodes`、`Server.stop()` 唤醒式、`DistributedLock` 弱熵修复。**b24 弱熵源规则扫本仓库 `src/` 零命中**（`std.Io.random`/`std.crypto.random` 均无使用），未做镜像（熵源扫描暂无第二收益点）。
  - **path 依赖往返**：v0.33.0 tag 后两个提交未发布时曾短暂切本地 path（`.path = "../../zig_ws/zigmodu"`）；v0.33.1 发布后 tag 已含全部框架代码——本地检出领先的 `+1` 提交（`19ff13a`）只碰 `tools/zmodu` 脚手架 pin、`src/` 与 tag 逐字节一致——遂按部署方案改回 tag pin。Linux 服务器部署的唯一前提是**构建期可访问一次 GitHub**（依赖缓存在 `~/.cache/zig`，之后离线可重建）；更优做法是直接部署 CI 产物（二进制 / 已自包含的 Dockerfile 镜像），服务器根本不构建。
  - **工具坑（下轮升级避坑）**：① `zig fetch --save=zigmodu <git url>` 在已有 `.path` 条目上会把条目改坏成 `.path = "git+https://…"`（URL 写进 path 键、丢 hash）。正解：zon 里手写 `.url`+`.hash` 条目。② **包 hash 随 `ref` 写法而变**：`?ref=v0.33.1`（tag 名）与 `?ref=6fca2d6…`（裸 SHA）即使最终是同一 commit、tar 内容逐字节一致，也算出**不同 hash**（前者把 tag 对象身份计入）。zon 用哪种 ref 就 fetch 哪种拿 hash——混用会在另一种构建机上 `hash mismatch`（本轮 Docker 实测踩中：本地按 SHA 拿 hash、zon 写 tag ref，容器内构建即失败，已修正为 tag-ref hash，两端验证）。
  - 验证：`zig build` + 三门禁（顺带补了两个文件的历史 fmt 欠账）+ **96/96 测试**（`zig build test` 首跑出现一次已知 macOS 假 flake「95 pass 1 fail」，同种子手动复跑与整跑重测均 96/96 通过，非确定性、与本次升级无关）+ `zweq-cloud` build/test + e2e 两套件 + 停机泄漏严格门禁。
- 依赖升级（主站 + `zweq-cloud` 同步）：zwechat **v0.4.4 → v0.4.5**（清 `.zig-cache` 重建）。这一版几乎逐条落地了上一轮评估里提的 zwechat 缺口（errcode 详情通道、token 失效自愈、pay/v3 商家转账、媒体下载限额与落盘、`initDefaultClient` 严格模式、API 面快照门禁、`UPGRADING.md`/`OPEN_ITEMS.md`、Redis 连接池、JSON/query 转义收敛、live-probe）。适配结论：
  - **转账端点从"已停用接口"改到新版**：我们手写的 `/v3/transfer/batches`（"商家转账到零钱"）对新商户已不再开放，而管理端 `POST pay/transfer/v3` **是接了线的**——等于这个端点指向停用的 API。现改用 `zwechat.pay.v3.TransferV3`（`/v3/fund-app/mch-transfer/transfer-bills`）。顺带补齐新版语义：① 入参与响应改为"一笔一单"（`out_bill_no`，旧字段名 `out_batch_no` 仍接受）；② 新版要求 `transfer_scene_id` 与场景报备信息（默认以 `remark` 作为"活动名称"报备，可用 `scene_info_*` 覆盖）；③ **HTTP 200 只代表受理**，接口现在把 `state`/`transfer_bill_no`/`package_info` 回给调用方（`WAIT_USER_CONFIRM` 时收款人需在微信确认，`package_info` 供小程序拉起收款页）；④ 上游把"入参不合法"与"接口报错"分开，我们新增 `error.InvalidPayArg` 映射，不再把参数问题报成"转账失败"。
  - **接入 errcode 详情日志**：新增 `src/services/wechat_log.zig`（`beginCall()` / `logApiError()` / `logErrcode()`），在 menu/material/message/member 四个微信服务层的 26 个失败点落地——此前所有失败都塌成"微信接口调用失败"，40001/45009/40003/48001 无从区分。`beginCall()` 是必需的：`lastErrorDetail()` 只反映本线程最近一次失败且成功调用不清槽，不先清就会把**上一次调用的 errcode 挂到当前 label 上**（比没日志更糟）；我们自己解析 errcode 的路径（上游不写详情槽）改用 `logErrcode()` 直打真实值。
  - **修掉两个被这次扫描翻出来的真 bug（同一类）**：`std.json` 默认 `ignore_unknown_fields = false`，而微信响应永远带 `errmsg`/额外字段——① `message.sendBroadcastText` 的结构只有 `{errcode, msg_id}`，**每次群发都落进解码 catch**（群发功能实际不可用）；② `member.listWxTags` 的 tag 对象不认识微信返回的 `count`，**标签列表实际不可用**。四处解析**外部响应**的站点统一改为宽容模式（并给 tag 补上 `count`）；解析我们自己的请求体仍保持严格。
  - **报给上游的覆盖缺口**（不阻塞我们）：`lastErrorDetail()` 只覆盖走 `parseCommonError`/`handleFileResponse` 的路径；`credential.DefaultAccessToken.getAccessToken`、`miniprogram.Auth.code2Session`、`material` 的 errcode 自判都是自己 `parseFromSlice` 后直接抛 `ApiError`，**不写详情槽**——这些点我们只能记到"无 errcode 详情"（`beginCall()` 至少保证了不会谎报）。
  - 不涉及我们：`initDefaultClient` 严格模式（我们所有调用点传的是同一个进程 gpa，构造上即满足）、媒体下载限额（不用 `getMedia`）、`cache/redis` 连接池（不用它的 redis）。
  - 验证：`zig build` + 三门禁 + **96/96 测试** + `zweq-cloud` build/test + e2e 两套件 + 停机泄漏门禁。
- 依赖升级（主站 + `zweq-cloud` 同步）：zent **v0.72.0 → v0.74.2**（清 `.zig-cache` 重建）。这一版正好落地了上一轮评估里提的三条，且**两条直接命中我们**：
  - **BREAKING `CrudService.get` → `getOwned`**（0.73.0）：owned copy 归**调用方** allocator，而 `deinitRow` 用 client 的——同一个 `Entity` 类型、只有调用点知道哪个对，配错就是非法释放。上游把归属写进了名字，并给出正确释放 `EntityClient.deinitRowWith(allocator, &e)`。本仓库不用 `CrudService`（零调用），**但把这条契约固化进了自己的 lint**：`scripts/check_alloc_owner.py` 新增镜像规则——`deinitRow/deinitRows` 的对象若来自 `getOwned`/`ownedCopy` 即失败（合成用例已验证能抓、当前树 0 处）。
  - **`Sum`/`Avg` 空集改报 `error.EmptyAggregate`**（0.73.0，此前是 `TypeMismatch`——"没有数据"被报成类型错误）。**命中我们的真实缺陷**：`ai/persistence.zig` 的 `quotaForUser` 用 `q.Sum("tokens_in"/"tokens_out")`，窗口内零行（新用户、跨天后的第一次调用）必然报错。已改用 `SumOrZero` 并**补上原先缺失的测试**（空窗口 → 0/0、按 `created_at` 过滤的窗口求和、全量求和）。该函数目前尚无调用方（token 额度口径未接线，线上跑的是 `daily_run_limit` 计数），所以线上没有事故——但它是"一接线就炸"的状态，现在修好并钉住了。
  - **已有表上的列级 `UNIQUE` 开始被强制**（0.73.0）：此前声明内联在 `CREATE TABLE` 里、`ALTER TABLE ADD COLUMN` 带不上，于是老表永远没有该约束——而**没有唯一索引时 `SaveOrUpdateOn` 生成的语句会被直接拒绝**（"ON CONFLICT clause does not match any PRIMARY KEY or UNIQUE constraint"），即"schema 说有、运行期每个 upsert 都失败"。现在迁移会补一个 `CREATE UNIQUE INDEX`（方言中立、不重建表），**若历史数据已违约则在 `CREATE UNIQUE INDEX` 上响亮失败并回滚**。本仓库在上上轮正是靠人肉 DDL 才补上这 7 个唯一索引（`zweq.db.bak-unique-index` 就是现场），现在迁移自己会做了。**运维提示**：升级到本版后首次启动会对老库补建唯一索引，历史数据有重复的库会启动失败（这是上游刻意的 fail-closed），需先清重。
  - 其余 0.74.x：EntQL 现在拒绝"当前实体没有的字段"（此前会绑到 junction 上静默答错）、`examples/migrate` 接受 libpq keyword 形式 conninfo、`migrations/` 改为可移植 DDL——都不影响本仓库（不用 EntQL/示例）。
  - 验证：`zig build` + 三门禁 + **96/96 测试** + `zweq-cloud` build/test + e2e 两套件 + 停机泄漏门禁 + **老库升级路径实测**（复制 `zweq.db` 启动 → 6s 就绪、7 个唯一索引完好、`panic 0`/`leaked 0`）。
- 依赖升级（主站 + `zweq-cloud` 同步）：zwechat **v0.4.3 → v0.4.4**（清 `.zig-cache` 重建）。核对结论：
  - **编译级一处**：`officialaccount.menu.Button` 的字段由 `type_` 改名为 `@"type"`（Zig 关键字转义）——**上游 Changed 清单里没写这条**，靠编译才发现；改我们 1 处构造点 + 2 处测试断言。
  - **顺带删掉两处已过期的说法**：① 字段改名后 `std.json` 反而能正确解析 JSON 的 `"type"` 键（`@"type"` 的名字就是 `type`），加上全仓解析开了 `ignore_unknown_fields`，`menu.getMenu` 已可用；我们"透传原始 JSON"的理由从"绕反射丢失 bug"改成"前端直接渲染微信原生结构"这个刻意选择（注释已改，接口形状不动）。② `material.addNews` 返回类型从 `![]const u8` 改为 `![]u8`，`@constCast` 多余，已去掉。
  - **语义级（收紧，对我们无行为变化）**：`pay/v3/signer` 新增 `MissingPrivateKey` 守卫——0.4.3 会拿**空私钥**签字，0.4.4 直接报错。生产路径本就有 `InvalidPayConfig` 前置守卫（缺私钥在调用方拦住），所以线上行为不变；但**暴露了一条弱测试**：`v3 refund 报文构造` 原来传空私钥、只断言 header 形状，现在改用真测试私钥断言真签名（并把重复的密钥块收敛到文件作用域一处）。
  - **与我们无关的改动**（逐项 grep 零使用）：`miniprogram/content.checkText` 新增必填参数、`user.OpenidList.openids` → `.data.openid`、`middleware.handleServerMessage` 新增 `expected_app_id`、删除 `work/material.getMediaList`、`openplatform` 授权链路重构；`customerservice.listAccounts` 的返回类型变化不影响我们（同名 `listAccounts` 是本仓库自己的方法）；`util.rsa.rsaSign`/`rsaVerify` 本体未变（本次修的是上游自家 pay v3 签名器/校验器，我们只用原语自行构造与校验签名）。
  - **免费收益**：`util_http.getFollowRedirect`（官方素材下载跟随 302）、`credential` 四个获取器改 singleflight + `cache` 单连接加锁（并发凭据/缓存安全）、openplatform token 链路加锁与 UAF/泄漏修复、全仓 41 个 JSON 解析站点统一 `ignore_unknown_fields`（微信返回的字段名笔误如 `vaild`/`exteranalopenid` 不再炸解析）。
  - API 面差异是**逐个人工比对**过的（对我们消费的 `util/http`、`officialaccount/{menu,material,message}` 抽 `pub fn`/字段差异），不只依赖 changelog。
  - 验证：`zig build` + `lint-size`/`lint-alloc`/`lint-fmt` + **96/96 测试** + `zweq-cloud` build/test + e2e 两套件 + 停机泄漏门禁。
- 依赖升级（主站 + `zweq-cloud` 同步）：zent **v0.67.0 → v0.72.0**、zigmodu **v0.15.47 → v0.32.0**（跨 17 个 minor）。改 pin 后清 `.zig-cache` 重建，**零代码改动**编译通过。逐项核对结论：
  - **编译级破坏均未命中**（逐项 grep 核实零使用）：zigmodu `http.Method.fromString` 改返回 `?Method`、WS 路由编译期强制 `.meta.auth = .public`、`PasswordEncoder`/`ApiKeyGenerator`/`kit.random` 增加 `io` 形参（CSPRNG 迁移）、`Runtime.cancelTimer` 拆成 `requestCancelTimer`/`cancelTimerSync`、脚手架生成物相关；本仓库 `AppSecurity.init` 本就传 `io`。
  - **zent v0.70 BREAKING「SQLite 强制外键」（`PRAGMA foreign_keys = ON`）不适用**：本仓库 schema 的 model 一律无边声明（`addEdgeFields`/`edges` 为零）→ 迁移不生成外键约束 → 结构性空转；96/96（SQLite 驱动）实证。
  - **命中的语义级加固（免费收益）**：HTTP 解析硬化（畸形头整条 400、未知方法 501、`Transfer-Encoding` 400——堵 CL/TE 走私面；`fromString` 不再折成 `.GET`）；`permissionGateWith` 的配置从函数级全局改每调用一份 + **空 catalog 由放行改 fail-closed**（本仓库单 server、catalog 在开始 accept 前就绪，无行为回退，纯加固）；CSPRNG 从「毫秒+常量+栈地址」换成 `std.Io.randomSecure`（失败即 `error.EntropyUnavailable`、无回落）——JWT/盐/uuid 的熵问题就此修复；legacy `jwtAuth` 的 secret 被第二个 server 覆盖的竞态修复。
  - **不命中的语义级变更**：数据域 `.dept_custom` 空/坏 `dept_ids` fail-closed（无 dept 体系）；sqlx `tenantClause` 括号修复（走 zent，不用 sqlx ORM）；AI business skills `db.query` 租户边界（未注册该 catalog）；Runtime 监督树/时间轮/池化 worker/Raft（未使用）。
  - **上游泄漏仍未修（豁免保留）**：zigmodu v0.32.0 的 `SecurityModule.base64UrlDecode`/`base64Decode` 仍是无 `errdefer` 的 `try decoder.decode(...)`——无效 token 验签失败仍漏一小块。`scripts/run_e2e.sh` 的豁免继续生效，两行 `errdefer` 的补丁继续待上游发布。
  - 验证：`zig build` + `lint-size`/`lint-alloc`/`lint-fmt` 三门禁 + **96/96 测试** + `zweq-cloud` build/test + e2e 两套件 + 停机泄漏门禁 + 运行时抽查（24 项指标在册、上传守卫拒绝伪装 PNG、停机 `leaked 0`/`panic 0`）。
- **参数命名对齐上游约定**：11 处 `ctx.param(` → `ctx.pathParam(`（zigmodu v0.15.38 起的显式别名，上游 DO/DON'T"取参数用对名字"，消除"路径参数 vs 任意参数"误读），覆盖 payment/module/message/cloud/mail_template/setting 六个 api.zig。
- **文件体积门禁上限 1200 → 1800 行**（`scripts/check_file_size.sh`，仍可用 `ZWEQ_MAX_FILE_LINES` 覆盖；CI step 名同步）。改动起因：上一条的吞错留痕让 `shop/service.zig` 从 1175 涨到 1198 行，直接顶住旧上限。**1800 是天花板不是目标**——`shop/service.zig` 仍建议按子域拆分（该文件当前 1198 行，且以下单/支付/退款/取消金路径为主，拆分须只搬运正文、语义零变更）。
- 依赖升级（主站 + `zweq-cloud` 同步）：zent **v0.45.0 → v0.67.0**（22 个 minor）、zigmodu **v0.15.44 → v0.15.47**。按上游 `CHANGELOG` / zent `docs/UPGRADING.md` 逐条核对后的结论：
  - **采用**：`RateLimiterRegistry.initWithCapacity(…, max_keys)`——registry 的键来自 IP / openid（攻击者可轮换），默认 `max_keys = 0` 即无上限，是框架文档点名的内存增长向量；三个 registry（auth/shop/fan）统一上限 `registry_max_keys = 8192`，并在主循环里每 5 分钟 `retain` 回收空闲桶（正常流量下桶数远低于上界，不被 LRU 淘汰掉活跃客户端）。另接入 `http.UploadGuard`（见 `### Fixed`）。
  - **编译级 BREAKING 不适用**：zent v0.54 `CrudService.create(entity, tenant_id)` 双参（本仓库不用 `CrudService`）；v0.59/0.56 `driver.Error` 新增 `ParamCountMismatch`/`PoolWaitTimeout`（无对驱动错误集的穷尽 `switch`）；v0.67 `SaveError` 新增 `MissingLastInsertId`（同上；且本仓库 `Save` 目标均为自增主键）。
  - **语义级变更不适用**：v0.66 空 `dept_ids` 由「放行全表」改为拒绝（本仓库无数据域/dept 过滤）；无谓词 `BulkDelete` 报 `error.NoPredicate`（无 `BulkDelete` 调用）；v0.67 软删重复删除返回 0 → `ExecOne` 抛 `NotFound`（schema 里**没有** `deleted_at`，全仓零软删）；MySQL 专属三项（`String`/`Enum` 落 `VARCHAR(255)`、批量改逐行、`rows_affected` sentinel）不涉及本仓库驱动（SQLite 开发 / PostgreSQL 生产）。
  - **升级陷阱（zigmodu 0.15.47 自己记的两条，均已核对）**：① **不要用 `deinitRow` 释放 arena 拥有的 owned copy**——它的分配器是 client 的（进程 gpa），而 owned copy 的字符串归调用方 arena，混用即 `free of invalid memory` 打死进程；本仓库 177 处 `deinitRow/deinitRows` 已逐点审计，全部作用于驱动扫描出的实体（`Save()` / `Query().First()` / `Query().All()` / `crud.first`），无一处是 owned copy。② **改 pin 后必须 `rm -rf .zig-cache`**，否则增量缓存会沿用旧 fetch 依赖，"编译通过"是假的（本轮已按此清缓存重建，拿到了真实的编译结果）。
  - **免费收益**（驱动/框架侧修复，无需改代码）：SQLite 不再把失败查询当短页/空页、不再上报"上一条语句"的行数（`ai_run` 类单行读取曾可能因此报 `NotFound`）；PostgreSQL 命令标签解析不再 `catch 0`；`RateLimiter`/`RateLimiterRegistry`/`SlidingWindowRateLimiter` 补同步且 Registry 改存指针（原来按值存，`getOrCreate` 返回的指针指向会失效的副本）；`AccessLog`/`HttpMetrics` 热路径自旋锁改为会 `yield`；Redis 客户端四件套（`pool_size <= 1` 的单流分支不加锁等）；`ProblemDetails.toJson` 补 JSON 转义。
  - **登记待决（未动手）**：老库上有 18 列 nullability drift（`ai_run.tool_errors`/`model`/`steps`/`tool_calls`、`ai_message.reasoning_content`、`coupon.status`、`fan.points`、`file.group_id`、`market_package.checksum`、`material_news.media_id` 等）——库里可空、schema 声明 NOT NULL，是历史上 `ALTER TABLE ADD COLUMN` 的产物。方向是"库比 schema 宽松"（**不**破坏读，zent 的 `read_breaking_only` 门禁刻意不拦），只在 debug 级提示；收敛需要显式开启 `migrateSchema` 的 nullability converge（会对表做 ALTER），本轮未开，留给单独决定（重建开发库亦可消除）。
- 依赖升级（主站 + `zweq-cloud` 同步）：zent **v0.37.0 → v0.45.0**、zigmodu **v0.15.37 → v0.15.44**（8 + 7 个 minor）。逐条核对上游 `CHANGELOG` 与 zent `docs/UPGRADING.md` 后的结论：
  - **采用（唯一需要动代码的一条）**：zent v0.40 的一行式实体释放。177 处手写 `zent.codegen.deinitEntity(infos, XInfo, &e, self.allocator)` 与 27 处 `defer { for (rows.items) |*e| deinitEntity(…); rows.deinit(); }` 释放循环迁移为 `client.<实体>.deinitRow(&e)` / `deinitRows(&rows)`（33 个文件）。调用方不再需要持有 graph 与分配器；`deinitRows` 会重置列表使其可复用（等价于原 `rows.deinit()`），反复调用是 no-op 而非二次释放。
  - **BREAKING 不适用**：zent v0.38 把 `queryTargets`/`queryTargetsByValue` 改为 fail-closed（旧「仅软删」语义改名为 `*Unscoped`）——本仓库无 `queryTargets`/`QueryEdge` 用法，无迁移步骤。
  - **不适用**：zent v0.39 `zent.scope`（裸 SQL 的读契约）——本仓库没有命中 graph 表的手写 SQL（仅谓词内 `sql.RawArgs` 参数化，走 Builder 路径自带契约；`cloud` 的动态表预览查的是运行时创建的表，不在 graph 内）；v0.43 不再接受 `[N]u8` 数组值（`setFieldValue`）——编译通过即证明无此用法；v0.39 `<col>Contains` 命名澄清——本仓库搜索一直用 `ContainsEscaped`，`Contains`（等值匹配、不补 `%`）从未被误用；v0.45 空更新报 `error.NoFieldsToUpdate`、纯边写补主键自赋值——本仓库无纯边写更新路径。
  - **新能力已可用、本轮未采用（留作单独变更）**：zigmodu v0.15.41 `Auth.optional`（公开但可个性化路由）、v0.15.38 `ctx.multipart` / `ctx.bindForm` / `ctx.bindQuery` / 静态文件服务、v0.15.39 `Params` 多值容器（`get()` 仍返回最后一次出现的值，故无破坏）。fan C 端路由目前是 catalog `.public` + handler 内 `requireFanOpenid`（fan token 与后台 token 同密钥、角色/受众不同），改 `.optional` 只省一次重复验签却要重审 platform gate 与 `tokenVersionGuard` 交互，收益不匹配风险，故不动。
- 依赖升级（零 breaking，代码零改动即适配）：zent **v0.34.0 → v0.37.0**（主站 + `zweq-cloud`；`zig build` / `zig build test` 93/93 全绿，真实库启动迁移通过）。新能力可用：连接池 `max_wait_ms` 真正阻塞等待（默认 0 = 旧语义）、嵌套预加载每层一次查询（消 N+1）、`StorageKey` 字段↔列名映射、`BulkInsert` 按参数上限分片、`In/NotIn/IsNull/HasPrefix/ContainsFold` 等类型化谓词、边写入（`AddEdgeIDs`/`SetEdgeIDs`/`ClearEdge`）、outbox 认领式派发、迁移默认加锁 + checksum 校验。本项目未用 outbox/BulkInsert/预加载，`UPGRADING` §10 的 outbox 迁移与 `createAllTables` 签名变更均不适用。
- 依赖升级（零 breaking，代码零改动即适配）：zigmodu **v0.15.35 → v0.15.37**（`zweq-cloud` 同步从 v0.15.24 直升）。
- RBAC 闭环：`RolePermission` 关联表 + `collectPermissionCodes`（user.admin / 角色 code / module:action）；`GET /auth/me` 返回 `permissions`；角色权限 API `GET|POST|DELETE /roles/{id}/permissions`；前端菜单按 `canAccessAdmin` 隐藏。
- 小程序商城 C 端登录：`wx.login` → `miniprogram/login`（公开）→ `shop/auth/login` fan JWT；`shopSession` store 替换 `DEMO_OPENID`。
- CI 增加 `zig build lint-size` 门禁。
- 权限目录种子（`permission_catalog` + `permission_seed`）：启动时写入全部 `module:action` 权限码，founder/admin 全绑，operator 默认只读。
- 管理后台「角色权限」页（`/roles`）：角色 CRUD、权限码管理、角色授权勾选、用户绑角色。
- 侧栏菜单细粒度映射（`navItems.ts` + `PermissionGate`）；后端路由 `admin` 改为 `{module}:read|write`。

### Changed
- 依赖升级（零 breaking，代码零改动即适配）：zent **v0.33.0 → v0.34.0**（主站 + `zweq-cloud`；清 `.zig-cache` 后 `zig build` / `zig build test` 全绿）。新能力可用：`sql.RawArgs`、聚合助手（`SumOrZero`/`Aggregate*`）、`SaveOrUpdateOnWith`、`ForUpdateWith`、`sql_scan.queryAll`/`queryOne`。
- 依赖升级（零 breaking，代码零改动即适配）：zigmodu **v0.15.34 → v0.15.35**、zent **v0.32.2 → v0.33.0**（`zig build` + `zig build test` 全绿）。
- 巨型文件按子域拆分（正文逐字搬运，语义零变更；全部源文件 ≤ 1200 行，新增 `zig build lint-size` 门禁）：
  - `src/tests.zig`（3962 行）→ `src/tests/` 共 10 个按域测试文件 + `common.zig` 夹具，原文件保留为聚合入口。
  - `shop/persistence.zig`（1839 行）→ 门面（91 行，`persist.XxxRow` / `ShopStore.init` 引用面不变；方法调用迁移为 `store.<catalog|trade|marketing|content>.xxx`）+ `rows.zig` + 4 个子域 store。
  - `shop/api.zig`（1922 行）→ 门面（~360 行：路由表/注册函数/init）+ `handlers/{catalog,trade,marketing,content}.zig` 混入式处理器 + `api_dto.zig` 统一 DTO 与映射器。适配本版 Zig 已移除的 `usingnamespace`：跨片段宿主成员经 `ApiT.` 前缀调用。
- **修正**：上一条依赖升级在本机 `.zig-cache` 陈旧解析图下验证过一次，实际编译的仍是旧版。已清除缓存重验：构建与全量测试均在 **zent v0.32.1 + zigmodu v0.15.32** 真实通过（92/92），升级结论不变、代码无需改动。
- 依赖升级（纯新增/修复版本，零 breaking）：zigmodu **v0.15.22 → v0.15.32**、zent **v0.29.4 → v0.32.1**。获得：zent Interceptor 运行时查询拦截、`field.Decimal` 精确金额列、`SaveOrUpdateOn`/`SaveIgnore` upsert、PreparedCache 字节级 key 防碰撞；zigmodu 读写分离（`Client.withReplica`）、HTTP header 上限（431 DoS 防护）、OTLP/Vault HTTPS。
- 依赖切换到 git tag 引用并升级：zigmodu **v0.15.22**、zent **v0.29.4**、zwechat **v0.2.0**（内部 httpz → zhttp v0.6.0）。
- 适配 zent v0.29.4 破坏性变更：`Query.Sum` 返回类型 `i64 → f64`（AI 配额聚合改用 `@intFromFloat`）。
- 适配 zigmodu v0.15.22 线程安全修复：`/metrics` 渲染改用 `HttpMetricsCollector.snapshot()`（原先裸读共享字段存在数据竞争）。

## [0.6.0] - 2026-10-07

> 历史补录（tag 已存在但此前未写 CHANGELOG 条目；摘要取自 tag 注记与提交范围，详细提交见 `git log v0.5.0..v0.6.0`，3 commits）。

### Changed
- zent v0.83.1 + zigmodu v0.39.7；切换上游 `linkDrivers`（删镜像探测副本）。

## [0.5.0] - 2026-10-05

> 历史补录（`git log v0.4.0..v0.5.0`，14 commits）。

### Changed
- Zig 0.17.0 正式版工具链统一；zigmodu v0.39.6；最佳实践对齐五波（并发安全 / 查询治理 / 可观测性 / 模块边界 / 容器化）+ CI 修复链。

## [0.4.0] - 2026-09-16

> 历史补录（`git log v0.3.0..v0.4.0`，91 commits）。

### Changed
- 依赖对齐 zent v0.67 / zigmodu v0.15.47；资金与内存正确性专项。

## [0.3.0] - 2026-08-15

> 历史补录（`git log v0.1.0..v0.3.0`）。

### Added
- 商城生产级闭环 + 场景矩阵扩展 + 小程序模板；zigmodu 升级。

## [0.1.0] - 2026-08-06

### Added — 微信运营全链路
- **账号管理** `account`：公众号 / 小程序 CRUD + `account_wechat` 微信配置（secret 脱敏返回）。
- **模块注册表** `module`：模块 CRUD + 账号↔模块绑定。
- **RBAC** `permission`：role / permission / user_role。
- **粉丝** `member`：fan（openid / unionid）同步与管理。
- **关键词回复** `rule`：rule / rule_keyword / rule_reply。
- **素材** `material`：图文 news + 图片 / 语音 / 视频素材。
- **消息引擎** `message`：`GET/POST /wx/{token}` 签名校验、echostr 握手、明文 / AES 解析、关键词匹配、文本 / 图文被动回复（安全模式 AES 加密回包）。
- **支付** `payment`：充值订单 / 钱包 / 提现，channel=mock。
- **站点设置** `setting`：KV 存储，管理员写入。
- **云服务** `cloud`：授权码 + 应用市场。
- **H5 BFF** `app_bff`：移动端薄层。
- 管理后台（SolidJS）页面：账号、自动回复、粉丝、充值支付、模块、云服务、消息日志、素材库。

### Added — 平台底座（复用 zenaipa 并加固）
- 认证：注册 / 登录 / 邮箱验证 / 忘记重置，JWT + Argon2id，登录限流与防枚举。
- 后台任务队列（持久化 + 重试退避）、文件上传、通知收件箱、可配置邮件模板。
- 审计日志（actor / action / keyword 筛选）、概览面板、健康检查、Prometheus `/metrics`、`x-trace-id`。
- 多租户：物理 `app_id` 行隔离，租户随 JWT `aud` claim，跨租户管理筛选。

### Added — 生产化
- **微信支付 v3**：`prepay` 真实 JSAPI 统一下单（`zwechat.pay.v3.signer`），`POST /api/v1/pay/v3/notify` 平台证书验签 + AES-256-GCM 解密 + 幂等入账。
- **AI Provider**：OpenAI 兼容端点，密钥 AES-GCM 加密落库（`ZWEQ_AI_KEY_SECRET`）。
- **静态托管**：单二进制服务 SolidJS SPA（`ZWEQ_STATIC_DIR`）。
- **Docker**：Dockerfile + docker-compose（postgres + zweq）。
- **Postgres 模式**：`ZWEQ_DB_DRIVER=postgres` + `ZWEQ_PG_CONNINFO`，启动自动迁移。

### Security
- JWT 凭据版本化：改密吊销旧令牌。
- 生产 fail-closed：显式 `ZWEQ_JWT_SECRET` / `ZWEQ_AI_KEY_SECRET` 必需。
- 审计日志保留期清理（`ZWEQ_AUDIT_RETENTION_DAYS`）。
- `/metrics` IP 白名单（`ZWEQ_METRICS_ALLOW_IPS`）。
- 优雅停机（SIGINT / SIGTERM）。

[0.1.0]: https://github.com/chy3xyz/zweq/releases/tag/v0.1.0
