# Modulith 边界指南（模块 → 子域 → 公开面）

> **zmodu 0.43.20 原生支持子域边界**（issue chy3xyz/zmodu#30 的提案）：声明在 `module.zig` 的 `info.domains`。
> 本仓已适配（本文）：`src/apps/shop/module.zig` 声明 9 个子域；旧的 `domains.json` + `scripts/check_domain_deps.py` 已删除。
> 相关：[ARCHITECTURE.md](ARCHITECTURE.md)、[APP_PLATFORM.md](APP_PLATFORM.md) `48、[proposals/zmodu-modulith-subdomains.md](proposals/zmodu-modulith-subdomains.md)（原始提案）。

## 1. 两层边界 + 两道体检

| 层 | 单位 | 声明 | 谁执行 |
| --- | --- | --- | --- |
| **Module（App）** | `src/modules/<x>`、`src/apps/<x>`（33 个） | `module.zig` 的 `.dependencies`（+ 可选 `.allowed_dependencies` / `.public` / `.publishes` / `.listens`） | `scripts/check_module_deps.py`（声明 == 真实 import）· zmodu 启动校验（missing/self/cycle）· `zmodu.doctor` |
| **子域（domain）** | `src/apps/shop/<domain>/`（9 个） | `module.zig` 的 `.domains`（`Subdomain{ name, path, public, allowed, owns }`） | **zmodu 原生**：`zmodu.modulith.verify`（`src/tests/modulith_test.zig` 里，`zig build test` 即跑）+ `zmodu.doctor` |

两层都查 **源码事实**：
- `zmodu.modulith.verify(io, allocator, .{ .root = "." })` → 返回 `Report`（modules + findings）；
- `zmodu doctor`（CLI，外部工具）跑同一套扫描，违规退出 1，`--json` 输出 `boundaries`。

## 2. 结构（shop）

```
src/apps/shop/
  module.zig               ← info.domains 声明（唯一事实来源）
  api.zig service.zig persistence.zig model.zig      ← module 根：组合根（可 import 任意子域）
  trade_api.zig trade_service.zig trade_model.zig    ← trade 聚合（原 trade/{api,service,model}.zig；搬到根）
  persistence.zig                                    ← 含原 TradeStore（原 trade/persistence.zig 合并）
  catalog/  content/  marketing/                     ← 子域四件套 {model,persistence,service,api}.zig
  trade/
    cart/  address/  order/  refund/  comment/  favorite/   ← 子域四件套（trade.order 等）
```

- 子域四件套：`model`（schema + Row + DTO）、`persistence`（Store，私有）、`service`（业务，公开面）、`api`（HTTP handler，公开面）。
- 周边共享编排（`wiring_*.zig` / `middleware_*.zig` / `services_*.zig` / `nav_*.zig` / `apps_core.zig` / `apps_registry.zig`）在 `src/` 顶层（zmodu 的 composition root）；
- **聚合层 = module 根的文件**（`api.zig / service.zig / persistence.zig / model.zig / trade_*`）：组合根，可 import 任意子域。
- zmodu 的子域规则要求：`domains` 一声明，`src/apps/shop/**/*.zig` 要么在某个 `domain.path` 下，要么在 module 根的聚合文件里
  （带子目录但没登记 → `undeclared-domain-dir`）。所以 trade 聚合文件从 `trade/` 搬到了 module 根（`trade_api.zig` 等）。
- 现在：**9 域 / 19 schema 各有唯一 owner / 跨域 import 边 = 0**（全部经聚合层 / core 门面 / 事件）。

## 3. `info.domains` 声明（`src/apps/shop/module.zig`）

```zig
pub const info = zigmodu.api.Module{
    .name = "shop",
    .dependencies = &.{ "audit", "coupon", "distribution", "member", "member_card", "payment", "setting", "task", "user" },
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
| `allowed` | 允许跨域依赖的目标子域名（白名单；当前全空） |
| `owns` | 该域拥有的 zent `Schema("Name")`（数据归属；zmodu 报 `schema-unowned` / `schema-owner-conflict`） |

`allowed_dependencies`（module 级白名单）当前未填（空 = 现状的 `dependencies` 校验）。

## 4. 规则（zmodu 0.43.20 体检项）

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
- 这些在 `modulith_test.zig` 里以 **baseline 166** 登记（只允许往下，不允许变大）；存量与计划见 `6。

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

## 7. 参考

- zmodu 指南：`docs/guide/MODULITH.md`（`2.3` 跨模块，`2.4` 子域）；`examples/modulith-domains`。
- zmodu API：`zmodu.core.Module{ .domains, .allowed_dependencies, .public, .publishes, .listens }`；`zmodu.modulith.verify(io, allocator, .{ .root = "." })`。
- 原始提案：[proposals/zmodu-modulith-subdomains.md](proposals/zmodu-modulith-subdomains.md)（issue chy3xyz/zmodu#30）。
- 拆分记录：[APP_PLATFORM.md](APP_PLATFORM.md) `48 / `48.1（现在 trade 聚合在 module 根，见 `2 的说明）。
