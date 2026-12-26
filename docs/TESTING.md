# 测试与门禁

> 这份文档回答三件事：**有哪些门禁、每道门禁抓什么、本地怎么跑**。
> 覆盖不到的地方写在最后一节「已知盲点」，别指望靠单测兜底。

## 三层结构

| 层 | 命令 | 跑什么 | 典型耗时 |
| --- | --- | --- | --- |
| 单元 / 集成 | `zig build test` | 224 个用例；默认内存 SQLite，设 `ZWEQ_TEST_PG_CONNINFO` 时同一批用例跑真 PostgreSQL | 1–2 min |
| 进程级 e2e | `./scripts/run_e2e.sh` | 真二进制 + 真库 + 真 HTTP：管理员套件 **71** 条、C 端套件 **16** 条，收尾做停机泄漏门禁 | 2–3 min |
| 故障注入 | `python3 scripts/chaos_test.py --mode pool\|pg\|redis\|disk\|wechat` | 池饥饿 / 掐断 PG 连接 / 运行中杀 Redis / 上传盘只读 / 微信外呼故障 时的错误分类与降级语义（503 / fail-open / fail-closed / 502）、自愈、停机泄漏 | 30–60 s |
| 浏览器 e2e | `cd web && npm run e2e:browser` | 真后端 + rsbuild dev + Playwright：登录 → 侧栏 → /apps → 注册弹窗，pageerror 门禁 | 1–2 min |
| 负载基线 | `python3 scripts/load_test.py` | 分阶段并发、延迟分位、池/DB 指标增量（数字见 [LOAD_BASELINE.md](LOAD_BASELINE.md)） | 30–60 s |
| 外围 | `web/` vitest **30**、`unimp/` 四门禁、`zweq-cloud/` **5** | 前端纯函数、小程序 type-check/lint/build、独立云服务 | 各 1–3 min |

## 门禁清单

| 门禁 | 命令 | 抓什么 |
| --- | --- | --- |
| 构建 | `zig build` | 类型 / API 漂移（依赖升级后第一道） |
| 单测 | `zig build test` | 纯逻辑、schema 迁移、服务层语义 |
| 单测（真 PG） | `ZWEQ_TEST_PG_CONNINFO=… zig build test` | 迁移幂等、类型映射、PG 专属 SQL |
| 文件大小 | `zig build lint-size` | 单文件 >1800 行（可读性与 review 成本） |
| 分配器归属 | `zig build lint-alloc` + `python3 scripts/check_alloc_owner.py --selftest` | 「用 arena 释放长期分配器对象」这类 no-op 泄漏；selftest 保证 lint 自己没瞎 |
| 模块依赖 | `zig build lint-deps` | `module.zig` 声明的依赖与真实 import 不一致（隐式耦合） |
| 子域边界 + 公开面（modulith） | `zig build test`（`src/tests/modulith_test.zig` → `zmodu.modulith.verify`） | zmodu 0.43.21+ 原生扫描：`Module.domains`（跨域 import 必须 allowed + 只走 public，含 `interfaces` 命名接口）、schema 归属、未登记目录、`publishes`/`listens` 事件契约（`event-undeclared`）；跨模块公开面体检 **0 findings**（baseline=0，回归即红；负向验证：删 `.listens` → 红） |
| 版本同步 | `python3 scripts/check_version_sync.py` | `build.zig.zon` 的 `.version` 与 `/api/v1/system/info`（`src/modules/system/api.zig` 手写常量）一致，发版漏改一处即 exit 1 |
| 权限目录 | `python3 scripts/check_permission_catalog.py` | 路由 `permission = "..."` ↔ `permission/catalog/catalog.zig`：重复/未知权限码 exit 1（当前 54 catalog / 53 referenced，1 条 `apps:use` 仅 NOTE） |
| 文档路径 | `python3 scripts/check_docs_paths.py` | 活跃文档/脚本不再出现扁平化前旧路径（23 files scanned） |
| 格式化 | `zig build lint-fmt` | 未 `zig fmt` 的文件 |
| e2e（SQLite） | `./scripts/run_e2e.sh` | 路由 + RBAC + 状态机 + 幂等；**停机泄漏/panic 门禁** |
| e2e（PostgreSQL） | `ZWEQ_E2E_PG_CONNINFO=… ./scripts/run_e2e.sh` | 同一份 HTTP 断言在真 PG 上（驱动、类型、池、事务） |
| DB 错误分类 | `./scripts/check_db_error_mapping.sh`（可加 `ZWEQ_CHECK_PG_CONNINFO`） | 池 1 连接 + 1ms 等待下打 **15 个并发正确凭据登录**（慢口令哈希 + 请求级 lease → 必然排队）：14×503 + 1×200、503 带 `Retry-After`、`capacity` 计数增长、`bug` 不涨、**无 401**（DB 故障不得伪装成凭据错误）；SQLite / PostgreSQL 都跑 |
| App 平台 | `./scripts/check_app_platform.sh` | App 注册→试用→代理 200→取消 402→订阅 200；module gate 停用 coupon → 403；停机无泄漏 |
| 混沌（池饥饿） | `python3 scripts/chaos_test.py --mode pool` | 故障期间除 503 外无 5xx、503 带 `Retry-After`、`bug` 不涨、故障解除后自愈、停机无泄漏 |
| 混沌（掐连接） | `ZWEQ_CHAOS_PG_CONNINFO=… python3 scripts/chaos_test.py --mode pg` | 连接中途被掐：`ConnectionFailed`（zent 0.99.4 #12）必须归成 503（不能 500、也不能把用户踢成 401） |
| 混沌（Redis 故障） | `python3 scripts/chaos_test.py --mode redis`（需本机 `redis-server`，如 `brew install redis`） | 运行中杀掉再重启 `redis-server`：fail-open 路由（shop 限流）继续 200 且日志有 warn；fail-closed 入口（auth 登录）429 且日志有 err；无 5xx、`bug` 不涨、`rate_limit_rejections_total` 增长、`zweq_rate_limit_backend_errors_total{policy="open"}` +3 / `{policy="closed"}` +2；Redis 重启后自愈 200；停机无泄漏 |
| 混沌（上传盘只读） | `python3 scripts/chaos_test.py --mode disk` | 上传目录 `chmod 0555` 模拟磁盘不可写：上传回 **503 + `Retry-After: 1`**（不是 500、不记入 `zweq_db_errors_total{class="bug"}`），`zweq_storage_errors_total{op="upload"}` 增长，日志 `[file] … 存储写入失败 → 503`；恢复 0755 后上传 3/3=200；停机无泄漏 |
| 混沌（微信外呼故障） | `python3 scripts/chaos_test.py --mode wechat`（本机 mock 微信 API，`ZWEQ_WECHAT_API_BASE` 重写域名） | mock 微信 API ok → 200；停掉 mock（连接被拒）→ **503 + `Retry-After: 1`**（不是 500）；errcode 45009 → **502**；非 JSON → **502**；恢复 ok → 200。断言 `zweq_wechat_errors_total{class="transport|api|decode"}` 分别 +2/+1/+1、`zweq_db_errors_total{class="bug"}` 不涨、日志有 `class=transport|api|decode`；停机无泄漏 |
| 多实例分布式限流 | `python3 scripts/check_distributed_ratelimit.py`（需本机 `redis-server`；CI e2e job 在 Redis chaos 后跑） | 两个独立 zweq 实例共享同一 Redis：10×A + 10×B 错误登录均 401（非各算各的），第 21 次 A → 429、第 22 次 B → 429（全局窗口 20/60s）；Redis 有固定窗口键（DBSIZE=1）；停机无泄漏 |
| 前端 | `cd web && npm run typecheck && npm run test -- --run` | TS 类型、纯函数（重试/权限/格式化） |
| 小程序 | `cd unimp && pnpm …`（见 CI `unimp` job） | type-check / lint / 单测 / H5 生产构建 |
| 云服务 | `cd zweq-cloud && zig build && zig build test` | 独立服务的构建与 5 个用例 |
| 依赖 pin | `python3 scripts/check_deps_pins.py` | tag 是否仍指向声明的 SHA（可复现构建）；分支 pin 的提交一旦有了 tag 就打印 TODO |
| zmodu harden | `zmodu harden .`（CI `build-test` job 从 v0.44.0 tag 构建 zmodu CLI 并跑；本机需 zmodu CLI） | 生产接线 + 安全最佳实践：**blocking 0**（弱熵→`std.Io.randomSecure`；admin 跨租户筛选/token 流程的 tenant-from-* 逐行 `harden: ignore` 注释）；**advisory 0**（`production-profile` 已采纳 `http.productionProfile`：只取连接/超时，securityHeaders 由 profile 统一加；`allocator` 已采纳 `std.heap.smp_allocator`——DB 饱和 gate 改为慢哈希登录 burst，不再依赖时序） |
| zmodu audit | `zmodu audit .`（同上，CI 跑） | baseline `.zmodu/audit-baseline.json`（`--update`）；**当前 baseline 0 条（空）**，PASS；依赖数上限由 `.zmodu/rules.json` 的 `max_deps: 13` 显式约束（默认 5 过严；超 13 的新违规 fail）；b4/b8/b10/b11/b19/b21/b22/b25 已清零 |
| zmodu doctor | `zmodu doctor . --max-deps 13 --json`（同上，CI 跑） | 模块图 runtime 体检：**findings 0**（`ok=true`）；`--max-deps 13` 与 `.zmodu/rules.json` 对齐；`allowed_dependencies` 白名单校验（依赖不在 allowed → `dependency_not_allowed`，`ok=false`；32 个有依赖的 module 已加）；events 现在看到 `HostEvent: 1 acquisition / 1 subscribe / 1 publish`（bus 取得点在模块内） |
| zmodu deadcode | `zmodu deadcode .`（同上，CI 跑） | 未使用声明：当前 **0**（2026-12-23 清理 811 条：tests 489 / apps 246 / modules+顶层 75 / cloud 1）；新增未使用声明 → exit 1 |
| zmodu verify | `zmodu verify . --json`（同上，CI 跑） | 模块完整性 / import 解析 / 编译三项；v0.44.0 即使 `summary: FAIL` 退出码仍为 0，CI 以 `--json` 的 `pass is True` 判定（缺字段/解析失败也 exit 1） |
| zmodu ai audit | `zmodu ai audit .`（同上，CI 跑；zmodu 0.44.0 新增） | FDE 静态扫描：`ai-unbounded-agent`（`ai.Agent` 必须带 `Guard`）、`ai-enforce-without-approval`、connector SSRF 白名单、`allow_private_ips` 等；当前 **0 blocking / 0 warning** —— `chatEx` 的 Agent 已接 `ai.Guard`（只允许 5 个内置工具；4 只读工具标 `.read`、`zweq_notify_send` 标 `.propose`） |
| 权限码目录 | `python3 scripts/check_permission_catalog.py`（CI 跑） | `permission = "..."` 路由权限码 ↔ `permission/catalog/catalog.zig`：重复码 / 未知码 exit 1；未引用码仅 NOTE（当前 54 catalog / 53 referenced，`apps:use` 由 `permissionMatches` 使用） |
| 文档旧路径 | `python3 scripts/check_docs_paths.py`（CI 跑） | 活跃文档/脚手架脚本中的扁平化前旧路径（如 `src/apps/shared/...`）；历史文档（`MODULITH.md` / `APP_PLATFORM.md` / `CHANGELOG.md`）有意保留旧路径，不扫描 |

## 本地跑 PostgreSQL 版本

```bash
# 一次性准备（库名必须含 "e2e"——脚本会 DROP SCHEMA 重置）
createdb zweq_e2e

ZWEQ_E2E_PG_CONNINFO="host=127.0.0.1 port=5432 dbname=zweq_e2e" ./scripts/run_e2e.sh
ZWEQ_CHECK_PG_CONNINFO="host=127.0.0.1 port=5432 dbname=zweq_e2e" ./scripts/check_db_error_mapping.sh
```

两条安全闸，别绕过：

1. **库名闸门**：conninfo 必须显式给出且 `dbname` 含 `e2e`，否则脚本直接退出（`exit 2`）
   ——它们会先 `drop schema public cascade`。
2. **生产形态闸门**：本仓把 `ZWEQ_DB_DRIVER=postgres` 当作「生产」（`main.zig` 的
   `prod_like`），preflight 强制要求显式 `ZWEQ_JWT_SECRET`（≥16、非占位）与
   `ZWEQ_CORS_ORIGINS`；两个脚本已内置仅供 e2e 的一次性值。

## 为什么 e2e 必须存在

单测里请求 arena 与 store 分配器同源（都是 `std.testing.allocator`），**分配器不匹配
不可见**——本项目曾因此漏掉 631 条运行期泄漏，直到手工冒烟才暴露。停机门禁（SIGTERM
后扫日志里的 `leaked` / `panic`）就是那次手工流程的固化。同理，DB 错误分类曾被服务层
统一 `catch` 抹成 `Unexpected`，单测全绿而线上 13/13 个池饱和请求都成了 500。

## 已知盲点

- **负载数字是同机可比，不是绝对容量**：客户端与服务端同机、无 TLS、单机单进程；口径与实测见 [LOAD_BASELINE.md](LOAD_BASELINE.md)。
- **混沌覆盖 DB（`--mode pool`/`pg`）、Redis（`--mode redis`，含启动不可达 fail-fast 子断言）、上传盘只读（`--mode disk`，EACCES 模拟磁盘不可写）与微信外呼故障（`--mode wechat`，`ZWEQ_WECHAT_API_BASE` 指向本机 mock：断连 → 503、errcode → 502、坏 JSON → 502）**；真实 ENOSPC（写满整个盘）等仍未注入。
- **微信侧全是 mock**：`MockTransport`、mock 支付回调；真号联调不在仓库里。
- **只支持 SQLite / PostgreSQL**：其它驱动的行为没有门禁。
- **没有代码覆盖率度量**：Zig 0.17 工具链不提供覆盖率插桩 / `llvm-cov` 适配（`zig test --help` 无相关开关），暂以「224 单测 + e2e/浏览器/混沌 + zmodu audit 基线」代替；新增代码靠评审与分层门禁兜底。
