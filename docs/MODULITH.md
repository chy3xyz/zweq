# Modulith 边界指南（模块 → 子域 → 公开面）

> **zmodu 0.43.21+**（当前 pin v0.44.0）原生支持子域边界 + 聚合目录（issue chy3xyz/zmodu#30 的提案）：声明在 `module.zig` 的 `info.domains` / `info.aggregate`。
> 本仓：34 个子域 / 8 个 module（shop 9、app_platform 6、app_runtime 4、app_bff 2、ai 5、payment 3、cloud 2、permission 3）；旧的 `domains.json` + `scripts/check_domain_deps.py` 已删。候选已清空（§8）。
> 相关：[ARCHITECTURE.md](ARCHITECTURE.md)、[APP_PLATFORM.md](APP_PLATFORM.md) `48、[proposals/zmodu-modulith-subdomains.md](proposals/zmodu-modulith-subdomains.md)（原始提案）。

## 1. 两层边界 + 两道体检

| 层 | 单位 | 声明 | 谁执行 |
| --- | --- | --- | --- |
| **Module（App）** | `src/modules/<x>`、`src/apps/<x>`（33 个） | `module.zig` 的 `.dependencies`（+ 可选 `.allowed_dependencies` / `.public` / `.publishes` / `.listens`） | `scripts/check_module_deps.py`（声明 == 真实 import）· zmodu 启动校验（missing/self/cycle）· `zmodu.doctor` |
| **子域（domain）** | `src/apps/shop/<domain>/`、`src/modules/{app_runtime,app_bff,app_platform,ai,payment,cloud,permission}/<domain>/`（34 个 / 8 module） | `module.zig` 的 `.domains`（`Subdomain{ name, path, public, allowed, owns }`） | **zmodu 原生**：`zmodu.modulith.verify`（`src/tests/modulith_test.zig` 里，`zig build test` 即跑）+ `zmodu.doctor` |

两层都查 **源码事实**：
- `zmodu.modulith.verify(io, allocator, .{ .root = "." })` → 返回 `Report`（modules + findings）；
- `zmodu doctor`（CLI，外部工具）跑同一套扫描，违规退出 1，`--json` 输出 `boundaries`。

## 2. 结构（shop）

```
src/apps/shop/
  module.zig                 ← info.domains（9 域）+ info.aggregate = &.{"trade"}
  api.zig  model.zig         ← module 根：组合层（只可 import 子域 public 面）
  service.zig  persistence.zig  ← 兼容门面：re-export src/shop_{service,persistence}.zig（外部引用面不变）
  catalog/  content/  marketing/
  trade/                     ← aggregate 目录（组合层）
    api.zig  service.zig  model.zig   ← trade 聚合（0.43.21 起可放回 trade/）
    cart/  address/  order/  refund/  comment/  favorite/   ← 子域四件套
src/shop_service.zig         ← shop 共享内核①：ShopService + 输入/事件类型（ShopError / ProductInput / …）
src/shop_persistence.zig     ← shop 共享内核②：infos / Client / ShopStore graph
```
- 子域四件套：`model`（schema + Row + DTO）、`persistence`（Store，私有）、`service`（业务，公开面）、`api`（HTTP handler，公开面）。
- **组合层 = module 根 + `aggregate` 目录**（`api.zig` / `model.zig` / `service.zig` / `persistence.zig` / `trade/{api,service,model}.zig`）：只能 import 子域**公开面**（`public` / named interface）；
  `module.zig` 与 `root.zig` 例外（可组合子域内部文件）。
- **子域不得 import 组合层**（0.43.21 新规）：所以 `service.zig`/`persistence.zig` 的共享内核搬到 `src/shop_service.zig` / `src/shop_persistence.zig`（composition root，子域 import 它不算 import 同 module 组合层），
  `src/apps/shop/{service,persistence}.zig` 留成兼容门面 re-export，`shop.service.*` 外部引用面不变。
- 周边共享编排（`wiring_*.zig` / `middleware_*.zig` / `services_*.zig` / `nav_*.zig` / `apps_core.zig` / `apps_registry.zig`）在 `src/` 顶层（composition root）。
- `src/apps/shop/**/*.zig` 要么在某个 `domain.path` 下，要么在 module 根 / `aggregate` 目录（否则 `undeclared-domain-dir`）。
- 现在：**9 域 / 19 schema 各有唯一 owner / 跨域 import 边 = 0**（全部经聚合层 / core 门面 / 事件）。
## 3. `info.domains` 声明（`src/apps/shop/module.zig`）

```zig
pub const info = zigmodu.api.Module{
    .name = "shop",
    .dependencies = &.{ "audit", "coupon", "distribution", "member", "member_card", "payment", "setting", "task", "user" },
    .aggregate = &.{"trade"},
    .domains = &.{
        .{ .name = "catalog", .path = "catalog",
           .public = &.{ "service.zig", "api.zig", "model.zig" },
           .owns = &.{ "ShopCategory", "ShopProduct", "ShopProductSku" } },
        // content / marketing / trade.cart / trade.address / trade.order / trade.refund / trade.comment / trade.favorite …
    },
};
```

| 字段 | 含义 |
| --- | --- |
| `name` | 子域名（唯一；用 `.` 分层，如 `trade.order`） |
| `path` | 相对 module 根的目录（唯一） |
| `public` | 其他子域可 import 的文件（相对域目录）：`service.zig` / `api.zig` / `model.zig`（`persistence.zig` 永远私有） |
| `allowed` | 允许跨域依赖的目标子域名（白名单；当前仅 `app_platform` 的 5 个 API 组 → `kernel`、`app_runtime.supervisor` → `bridge`，其余为空） |
| `owns` | 该域拥有的 zent `Schema("Name")`（数据归属；zmodu 报 `schema-unowned` / `schema-owner-conflict`） |

`allowed_dependencies`（module 级白名单）当前未填（空 = 现状的 `dependencies` 校验）。

## 4. 规则（zmodu 0.43.20+ 体检项）

### 子域级（必须 0 条；`modulith_test.zig` 硬断言）
| kind | 含义 |
| --- | --- |
| `domain-decl-unreadable` | 声明本身有问题（空名/空路径、重名重路径、allowed 自己或未知目标） |
| `domain-cycle` | `allowed` 图有环（启动校验也拦） |
| `domain-import-not-allowed` | 子域 A import 子域 B 的文件，但 A 的 `allowed` 没有 B |
| `domain-private-file` | 已 allowed，但 import 的不是 B 的 `public` 文件（如 `persistence.zig`） |
| `undeclared-domain-dir` | `src/apps/shop/**/*.zig` 不在任何声明域下，也不在 module 根 |
| `schema-unowned` / `schema-owner-conflict` | `owns` 与 `Schema("…")` 不一致 / 同一 schema 被两个域拥有 |

### module / shared 级（zmodu 0.43.20 收紧的「公开面」体检）
- 跨模块 import 只能落在对方的 `public` 面（默认 `service.zig / api.zig / model.zig / events.zig`；`root.zig` 是组合根 barrel，不给别人用）；
  且目标 module 要写在 `dependencies` 里 → `module-private-file` / `undeclared-module-import` / `public-reexport-private`。
- 共享文件（`src/` 下但不是 module、也不是组合根 `src/*.zig` 或 `src/tests/`）也同规则 → `shared-private-file`。
- `api.zig` / `model.zig` 不得 import 同模块 `persistence.zig`；其他层（除 service/persistence/module/root/test/tests）也不行 → `layer-persistence-import`。
- `is_internal = true` 的 module 不能出现在别人的 `dependencies`（→ `internal-dependency`）。
- 这些在 `modulith_test.zig` 里以 **baseline 0** 硬断言（`expectEqual(0, other_blocking)`，只允许保持 0，回归即红）；清零过程见 §6 / §9。

### 执行
```bash
zig build test                      # 含 src/tests/modulith_test.zig → zmodu.modulith.verify（33 modules）
zmodu doctor                        # 同一套扫描的 CLI（外部工具；--json 出 boundaries）
```

CI `build-test` job 跑 `zig build test`（所以 verify 在 CI 里）。

## 5. 常用操作

### 新增子域（例如 trade.pickup）
1. 建 `src/apps/shop/trade/pickup/{model,persistence,service,api}.zig`。
2. `shop/module.zig` 的 `.domains` 加一条 `.{ .name = "trade.pickup", .path = "trade/pickup", .public = &.{ "service.zig", "api.zig", "model.zig" }, .owns = &.{ "ShopPickup"} }`。
3. 聚合层（module 根）挂接：`trade_service.zig` delegate、`trade_api.zig` `Mixin`、`trade_model.zig` re-export、`persistence.zig` `TradeStore` 挂域 Store。
4. `zig build test`（verify 会报 `undeclared-domain-dir` / `schema-unowned` 直到全对）。

### 允许 A → B 跨域依赖
1. `module.zig`：`A.allowed` 加 `"B"`（确认 `allowed` 图无环）。
2. A 里只 import `B/service.zig` / `api.zig` / `model.zig`（`B` 的 `public`）；`persistence.zig` 永远不行。
3. `zig build test` 过 `modulith_test`。先考虑：事件（HostEvent + outbox）或聚合层是否更合适。

### 什么时候拆子域
一个域四件套开始 >~1,000 行（或单文件接近 1800 行 lint 上限）且能按业务能力再分 → 拆（trade 的 cart/order/… 就是这么来的）。
拆完 `domains` + 聚合层桥接名保持兼容（参考本次 trade 聚合搬根：`trade_api.zig / trade_service.zig / trade_model.zig`，TradeStore 合进 `persistence.zig`）。

### 跨 App / 跨 module
- 强一致、同事务：`service` 公开方法（`dependencies` 要登记）；副作用：HostEvent + durable outbox。
- 直接 import 兄弟 App 的 `service.zig` 仍允许（zmodu 新规则要 `dependencies` 里列它 — `check_module_deps.py` 双向校验）。

## 6. 体检清零记录（2026-12-22）

zmodu 0.43.20 首次把 function-level 的「跨模块公开面」变成 blocking。首次对本仓跑：**197** 条 blocking；
第一次适配（`642885f`）修到 166；接着本轮清理到 **0**（`src/tests/modulith_test.zig` 的 baseline 归 0：`expectEqual(0, other_blocking)`，回归即红）。

| 类别 | 首跑 | 处理 |
| --- | ---: | --- |
| `shared-private-file` | 111 | **共享编排文件扁平化到 `src/` 顶层**（zmodu composition root）：`src/wiring/*` → `src/wiring_*.zig`、`src/middleware/*` → `src/middleware_*.zig`、`src/services/*` → `src/services_*.zig`、`src/nav/*` → `src/nav_*.zig`、`src/apps/core.zig` → `src/apps_core.zig`、`src/apps/registry.zig` → `src/apps_registry.zig`（32 个文件，import 路径脚本化重写） |
| `module-private-file` | 55 | ① 26 条是**未使用的跨界 import** → 删；② `app_platform` 把 `manifest.zig` / `event_hub.zig` / `api_*.zig` 混入层列进 `Module.public`，`permission` 把 `seed.zig` 列进 `public`；③ 只借 Store **类型**的（system / ai / payment / message / app_runtime 等）→ 目标模块 `service.zig` 导出 `pub const XStore = persist.XStore;`（UserStore / TaskStore / FileStore / NotificationStore / TenantStore / AuditStore / SettingStore / FanStore / RoleStore），改从对方 `service.zig` import；④ `app_platform` 不再直接 import setting → `.dependencies` 去掉 `setting`（33 modules / **120** edges，原 121） |
| `internal-dependency` | 29 | `audit` / `mail_template` 标 `is_internal=false`（共享基础设施） |
| `layer-persistence-import` | 9 | `app_platform` 导出 `pub const AppsStore` 类型别名；`TradeStore` 并进 `shop/persistence.zig` |

现在：`zmodu doctor` 退出 0；`zmodu.modulith.verify` 33 modules → **0 blocking**；`zig build test` 218/218。
`scripts/check_module_deps.py` 已适配 `src/apps_core.zig` 新门面路径（旧 `src/apps/core.zig` 兼容），33 modules / 120 edges。

> 说明：`shared-private-file` 归零靠的是「移到 composition root」（zmodu 允许 `src/*.zig` 自由组合），不是把它们变成了 public 面；
> `wiring_*` / `middleware_*` 等仍是模块内部结构的直接消费者（组合根的本职）。跨模块调用只通过对方 `service` 公开面（本轮加的 store 类型别名只暴露**类型**，不暴露查询/写）。

## 7. 0.43.21 适配（2026-12-22）

zmodu 0.43.21 两个变化：① 新 `Module.aggregate`（组合目录）；② 收紧：**子域不能 import 组合层**；组合层（module 根 + aggregate，除 `module.zig`/`root.zig`）只能 import 子域公开面。升级后 doctor 首跑 **46** 条（`domain-imports-aggregate` 32 + `domain-private-file` 14），适配后 **0**。

- **共享内核搬到 composition root**：`shop/service.zig` → `src/shop_service.zig`、`shop/persistence.zig` → `src/shop_persistence.zig`（子域 import 它们不再算「子域 import 组合层」）；原路径留兼容门面 `shop/service.zig` / `shop/persistence.zig`（re-export）→ 外部 `shop.service.*` 引用面不变。
- **用 `aggregate`**：trade 的三个聚合文件从 module 根搬回 `trade/{api,service,model}.zig`，`module.zig` 加 `.aggregate = &.{"trade"}`；`trade.order` 的 `public` 加 `query_service.zig`（`trade/service.zig` 组合它）。
- 子域仍不得 import 组合层：现在没有一条（32→0）；聚合层只 import 子域 public（14→0）。
- 验证：`zmodu doctor` 退出 0 / boundaries 0；`zmodu.modulith.verify` 33 modules → 0；`zig build test` 218/218；`check_module_deps` 33 modules / 120 edges；`zig fmt` OK。

> 注：`src/shop_service.zig` / `src/shop_persistence.zig` 是 `src/` 顶层文件（zmodu composition root，不属于 `src/apps/shop` module）；zmodu 的 `module.zig` 依赖图不把它们算进 `shop.dependencies`（`check_module_deps` 仍看 apps_core 门面）。
## 8. 子域清单与候选评估（2026-12-22）

**判定标准**（最佳实践）：模块 ≥ ~1,000 行、内部已有 2+ 个可命名能力（文件边界对得上），且彼此无 import 或只有单向 `allowed` 边；共享内核（service 类型 / schema graph）不放在子域里——module 根（composition）或 `src/` 顶层 kernel；每个子域有可枚举的 `public` 面。标准 6 件套（model/persistence/service/api/root/module）、单一能力且 < ~1,100 行的模块不建议拆。

### 在用（34 域 / 8 模块）

| module | 子域 | 说明 |
| --- | --- | --- |
| shop | catalog, content, marketing, trade.cart, trade.address, trade.order, trade.refund, trade.comment, trade.favorite（9） | 0.43.20 起；`trade` 是 aggregate 目录 |
| app_runtime | bridge（8 个文件：bridge*.zig）, supervisor, outbox, runtime | 新增（2026-12-22）：按已拆好的文件边界；`supervisor.allowed = ["bridge"]`；public 各 1：bridge.zig / supervisor.zig / outbox_api.zig / api_runtime.zig |
| app_bff | fan, fan_scene | 新增：两片 C 端 BFF 路由组本来就互相独立（fan_api.zig / fan_scene_api.zig），无跨域 import；`api.zig` 仍是 module 根组合 |
| app_platform | kernel, apps, market, plans, orders, modules（6） | 新增（2026-12-22）：`kernel` 共享内核域（service / persistence / model / manifest / event_hub / installer / package / builtin / api_dto / market_dto / api_shared + persistence_*，18 文件，owns 12 个 App* schema）；5 个 API 能力组 `apps` / `market` / `plans` / `orders` / `modules` 各含 1 个 api_*.zig，`allowed = ["kernel"]`；`module.public` 改为 `kernel/...` / `apps/api_apps.zig` 等新路径 |
| ai | providers, skills, chat, workflow, approvals（5） | 新增（2026-12-23）：共享内核 `src/ai_service.zig` + `src/ai_persistence.zig`；每域 service/api(/model/persistence)；`allowed` 全空；owns：providers→AiProvider、chat→AiSession/AiMessage、approvals→AiApproval/AiRun；`ai/api.zig` 只剩 AiApi 宿主 + routes + 混入 |
| payment | wallet, recharge, withdraw（3） | 新增：内核 `src/payment_service.zig` + `src/payment_persistence.zig`；owns：Wallet / RechargeOrder / Withdraw；`allowed` 全空 |
| cloud | license, market（2） | 新增：内核 `src/cloud_service.zig` + `src/cloud_persistence.zig`；owns：License / MarketPackage / DynamicTable；`allowed` 全空 |
| permission | rbac, catalog, seed（3） | 新增（2026-12-23）：`rbac` 角色/权限/绑定 + schema（api/persistence/service/model；owns Role / Permission / UserRole / RolePermission；`allowed = ["catalog"]`），`catalog` 权限码目录（`catalog.zig`），`seed` 默认种子与 App 权限补种（`service.zig`，`allowed = ["rbac", "catalog"]`）；`ensureAppPermissions` 经 `seed/service.zig` 公开面导出，`RoleStore` 类型别名从 `rbac/service.zig` 取 |

### 还能用（候选）

已清空：原有候选 ai / payment / cloud / permission 都已落地（31→34 域）。

### 不建议拆

- 其余 16 个 modules（user / message / rule / task / file / module / member / account / auth / menu / audit / notify / setting / tenant / mail_template / system）与 9 个 apps（material / coupon / …）都是标准 6 件套单一能力、最多 ~1,100 行，拆出来只会是 1 个域或纯搬运。
- 判定时看：一个域若没有独立 public 面 / 彼此 import 成环，就不是子域，而是「同一个域的两半」。

### 新增子域（同 §5）

1. 建 `<domain>/` 目录（`path` 不能与 `aggregate` 重名）；
2. `module.zig` 的 `.domains` 加 `Subdomain{ name, path, public, []allowed, []owns }`；
3. 原 module 根的文件 import 改到子域 public 文件（composition 只可 import public；子域不得 import 组合层：共享内核放 `src/` 顶层，或 module 根只留 `module.zig` / `root.zig` 做 barrel/组合）；
4. `zig build test` → `modulith_test` verify 0；`zmodu doctor` 退出 0；`check_module_deps` 不变。

## 9. 2026-12-23 清理轮：公开面收敛 + audit 降噪

- **共享 `api_auth` 迁移到 composition root**：`src/apps/shared/api_auth.zig` → `src/apps_shared_auth.zig`（10 个 builtin App 改 import；消除 10 条 audit b8 跨模块私有面）。
- **公开面再导出**（消除 14 条 b8，依赖图不变）：
  - `app_platform/kernel/service.zig` 再导出 manifest 解析与 outbox 函数（`Manifest` / `Setting` / `parse` / `validate` / `isOutboxStatus` / `listOutbox` / `countOutbox` / `outboxStats` / `replayOutbox` 等），`app_runtime` 经它使用；
  - 新增 `app_platform/api.zig`（组合层门面）汇总 6 个子域 API `Mixin`，`Module.public` 增加 `api.zig`，子域 `public` 列出各自 `api_*.zig`；`app_runtime/api.zig` 只 import 门面；
  - ~~`permission/service.zig` 再导出 `ensureAppPermissions`~~（后改：permission 子域化后 `rbac` 不再 re-export 以免 allowed 环；`app_platform` 两处改 import `permission/seed/service.zig`，`Module.public` 含 `seed/service.zig`；audit b8 只认 `service.zig` 等公开文件名）。
- **audit 存量债务清零（b10/b11/b21/b22/b25/b19）**：2 处 b25 改为 `errdefer` 绑定局部值；其余按证据补同行 `// audit: ignore <rule> — <缘由>`（b11 为 zmodu audit 启发式误报；b10/b21/b22 为有意 best-effort / 稳定指针来源 / admin 筛选参数）。`zmodu audit` baseline **131 → 4**（只剩 4 条 `a5` 依赖数量建议：app_bff 13 / app_runtime 8 / message 8 / shop 9，属模块固有聚合面）。
- 验证：`zig build`、`zig build test`（33 modules / verify 0）、`zmodu doctor` 0、`zmodu harden` blocking 0、`zmodu audit` PASS（4 suppressed）、`zig fmt` / `check_module_deps` / `check_file_size` / `check_alloc_owner` / `check_deps_pins` / `check_builtin_apps` OK。
- **2026-12-23 维护收尾：deadcode 清零 + 脚手架/文档对齐**：`zmodu deadcode .` **811 → 0**（tests 489 / apps 246 / modules+顶层 75 / cloud 1），随之去掉 2 条只靠未使用 import 支撑的声明依赖（`app_platform.audit`、`shop.task`）→ `check_module_deps` **33 modules / 118 edges**；CI zmodu 步骤加入 `zmodu deadcode .`。修复 `scripts/new_app.py --wire`（扁平化路径/anchor、selftest 增真实仓库只读 canary）；更新 `SKILL.md` / `NEW_APP.md` / `DIRECTORY.md` / `ARCHITECTURE.md` / `APP_PLATFORM.md` / `src/apps/README.md` 旧路径；删除遗留空目录（`src/apps/shared` 等）→ `zmodu verify .` PASS（module_integrity pass / compile pass；`import_consistency` 仍为外部依赖 import 的 warning 噪声）。

### 已知 advisory 与理由（保留，不视为回归）

- ~~**`zmodu audit` 4 条 `a5` 依赖数量建议**（`app_bff` 13 / `app_runtime` 8 / `message` 8 / `shop` 8）~~ → **已收口（baseline 4 → 0，空 baseline）**：新增 `.zmodu/rules.json` `{"max_deps": 13}` 作为显式策略——zmodu 默认上限 5 对 BFF / 聚合型模块过严（`app_bff` 是 C 端 BFF：扇出 8 个经济 App + `member` / `payment` / `account` / `module` / `user`；`app_runtime` / `message` / `shop` 各 8；当前最大 13）；`zmodu audit .` → architecture 0 / business 0 / baseline 0；`zmodu doctor . --max-deps 13` → findings 0（默认 8 下只有 `app_bff` 13 告警）。新模块超过 13 个依赖仍会被 `a5` 拦下；`check_module_deps` 保持 **33 modules / 118 edges** 声明==真实 import。
- ~~**`zmodu harden` 1 条 allocator advisory**~~ → **已清（0 advisory）**：`src/main.zig` 切 `std.heap.smp_allocator`；原先卡住是因为 DB 饱和 gate 依赖快请求的调度时序，现 `check_db_error_mapping.sh` 改用「正确凭据登录 burst」（慢哈希 + 请求级 lease）确定性触发 503，`chaos --mode pool` 在 smp 下同样稳定（693×503）。
- ~~**`zmodu doctor` wiring 的 `HostEvent`「no subscribe site」**~~ → **已消（2026-12-24）**：把 bus 取得点 `app.eventBus(HostEvent)` 从 `main.zig` 移入模块 `app_platform/kernel/event_hub.zig::acquireBus(&app)` 后，doctor events 报 `HostEvent: 1 acquisition(s), 1 subscribe site(s), 1 publish site(s)`（订阅在 `attach()` 的 `bus.subscribe(Listener.onEvent)`、发布在 `service.zig` 的 `bus.publish(event)`）；`publishes`/`listens` 声明同时受 `zmodu.modulith.verify` 的 `event-undeclared` 校验（见 §10）。

## 10. zmodu 能力采用（2026-12-24：allowed_dependencies / interfaces / publishes·listens）

| 能力 | 采用情况 | 效果 / 证据 |
| --- | --- | --- |
| `allowed_dependencies` | **采用**：32/33 个有依赖的 module 全部加上（`audit` 无依赖 → 默认空 = 不收紧）；内容与 `.dependencies` 一致 | 依赖面白名单锁：`zmodu doctor` / 启动 `ModuleValidator` / comptime graph 对「依赖不在 allowed 里」报 `dependency_not_allowed`。负向验证：临时把 `account.allowed_dependencies` 去掉 `"user"` → doctor `ok=false`、findings `dependency_not_allowed account→user`（已还原）。新增依赖必须两处同时改（显式评审）；doctor 当前 findings 0 |
| `interfaces`（`NamedInterface`） | **采用（子域级，0.44.0 后按文件粒度）**：`app_platform/kernel` 4 个接口——`kernel.service`={service.zig}、`kernel.manifest`={manifest.zig}、`kernel.api_dto`={api_dto.zig}、`kernel.market_dto`={market_dto.zig}；5 个 API 域 `allowed` 各列多个接口（apps→service+manifest+api_dto；market→manifest+market_dto；plans→service+api_dto；orders→service；modules→manifest）。`permission/rbac` 增 `rbac.service`={service.zig}，`seed` 的 `allowed` 改为 `{"rbac.service","catalog"}` | `zmodu.modulith.verify` + doctor 的 domain 边界 0 findings（`zig build test` 的 modulith 测试硬断言 subdomain findings=0）。**zmodu 0.44.0 修复了 `domainFilePublic` 命中首个 allowed 接口即 return 的 bug** → 之前被迫的「每条 edge 只放 1 个按消费者切片接口」的 workaround 已撤销，多条接口 allowed 真正全部生效 |
| `publishes` / `listens` | **采用**：`app_platform` 声明 `.publishes = &.{"HostEvent"}` / `.listens = &.{"HostEvent"}`；bus 取得点从 `main.zig` 移入 `app_platform/kernel/event_hub.zig::acquireBus(&app)`（main 调用它） | `zmodu.modulith.verify` 的 `event-undeclared` 检查真正生效（此前 `eventBus(` 在 composition root，声明无法被归属校验）。负向验证：临时删 `.listens` → `zig build test` 的 modulith 测试失败（exit 1，已还原）。doctor events：`HostEvent: 1 acquisition(s), 1 subscribe site(s), 1 publish site(s)` |
| `publishes`（声明性） | `shop` 声明 `.publishes = &.{"OrderPaidEvent"}`：`OrderPaidEvent` 走 composition root 的 `TypedEventBus`（`wiring_services.zig` 创建/订阅，`trade/order/service.zig` 发布；非 `app.eventBus` 站点，zmodu 0.44.0 的 event 扫描仍只按 `eventBus(...)` 站点归属、不覆盖）；无模块级 `listens`（订阅者在 composition root） | 契约文档 + 未来迁移 `app.eventBus` 即自动受校验；当前不产生 finding |

## 11. 参考

- zmodu 指南：`docs/guide/MODULITH.md`（`2.3` 跨模块，`2.4` 子域）；`examples/modulith-domains`。
- zmodu API：`zmodu.core.Module{ .domains, .aggregate, .allowed_dependencies, .public, .publishes, .listens }`；`zmodu.modulith.verify(io, allocator, .{ .root = "." })`。
- 原始提案：[proposals/zmodu-modulith-subdomains.md](proposals/zmodu-modulith-subdomains.md)（issue chy3xyz/zmodu#30）。
- 拆分记录：[APP_PLATFORM.md](APP_PLATFORM.md) §48 / §48.1（现在 trade 聚合在 `trade/`（`aggregate` 目录），见 §2 的说明）。
