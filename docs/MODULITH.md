# Modulith 边界指南（模块 → 子域 → 公开面）

> 适用范围：zweq 的 modular monolith 结构 —— **顶层 module（33 个）** 与 **复杂 App 内的子域**（shop → catalog / content / marketing / trade.*）。
> 相关：[ARCHITECTURE.md](ARCHITECTURE.md)、[APP_PLATFORM.md](APP_PLATFORM.md) `48（shop 按域拆分）、[ZMODU_MODULITH_PROPOSAL.md](proposals/zmodu-modulith-subdomains.md)（给 zmodu 的提案）。

## 1. 两层边界，两种执行方式

| 层 | 单位 | 声明 | 谁执行 |
| --- | --- | --- | --- |
| **Module（App）** | `src/modules/<x>`、`src/apps/<x>` | `module.zig` 的 `.dependencies` | `scripts/check_module_deps.py`（声明必须 == 真实 import 图）+ zmodu 启动校验（missing / cycle） |
| **子域（domain）** | `src/apps/shop/<domain>/`（`trade/<sub>/` 等） | `src/apps/<app>/domains.json` | `scripts/check_domain_deps.py`（本指南第 3 节）；`zig build lint-domains` / CI 同跑 |

**为什么要有子域边界**：shop 是一个 App（1 个 module.zig / 1 个 BuiltinApp），但内部有 19 张表、66 条路由、9 个子域。
只靠 module 级边界，子域之间可以任意 import（Zig 的 lazy analysis 连循环 import 都能编过）→ 半年后又长回大泥球。
所以把 shop 的边界下沉一级：**子域有名字、有公开面、有 allowed 边、有 schema 归属，且被 lint 强制**。

> 来源：Spring Modulith（ApplicationModules.verify()、named interfaces、allowedDependencies）、Simon Brown / Kamil Grzybek 的 modular monolith 实践 ——「按业务域（bounded context）垂直切，模块只暴露公开 API，跨模块用接口/事件，数据归模块所有」。

## 2. 结构（以 shop 为例）

```
src/apps/shop/
  domains.json             ← 子域边界清单（本指南 `3）
  module.zig  app.zig  root.zig          ← module 级（zmodu / BuiltinApp）
  api.zig  service.zig  persistence.zig  model.zig   ← 聚合层（aggregate_dirs: ""、trade）
  catalog/     {model,persistence,service,api}.zig
  content/     ...
  marketing/   ...
  trade/
    api.zig service.zig persistence.zig model.zig   ← 聚合层（trade）
    cart/  address/  order/  refund/  comment/  favorite/   ← 子域四件套
```

- 每个子域四件套：`model.zig`（schema + Row + DTO）、`persistence.zig`（Store，**私有**）、`service.zig`（业务方法，**公开面**）、`api.zig`（HTTP handler，**公开面**）。
- **聚合层**（`src/apps/shop/*.zig`、`src/apps/shop/trade/*.zig`）是组合根：把各域的 service/api/model 汇总到对外的 `ShopService` / `ShopApi` / `ShopStore` / `ShopModel`。它**可以** import 任何域；域不能 import 别的域（除非 allowed）。
- 当前实际：**9 个域，44 个域文件，11 个聚合层文件，19 个 schema 各有唯一 owner；跨域 import 边 = 0**（全部经聚合层 / core 门面 / 事件）。


## 3. `domains.json` 声明

`src/apps/shop/domains.json`（机器读的单一事实来源）：

| 字段 | 含义 |
| --- | --- |
| `aggregate_dirs` | 聚合层目录（相对 app 根；`""` = 顶层文件）。这些目录里的文件可 import 任意域 |
| `domains[].name` | 域名（唯一）：`catalog` … `trade.order` |
| `domains[].path` | 相对 app 根的目录（唯一） |
| `domains[].public` | **公开面文件**（相对域目录）：目前统一 `service.zig` / `api.zig` / `model.zig`；`persistence.zig` 不在其中 → 私有 |
| `domains[].allowed` | 允许跨域依赖的目标域名（白名单；当前全空） |
| `domains[].schemas` | 该域**拥有**的 zent `Schema("Name")`（数据归属；当前 19 个，无重叠无遗漏） |

## 4. 规则（`scripts/check_domain_deps.py` 强制）

1. **未登记目录** → 报错：`src/apps/shop/**/*.zig` 必须落在某个 `domain.path` 或 `aggregate_dirs` 里。
2. **跨域 import 必须声明**：域 A 的文件 import 域 B 的文件，必须 `A.allowed` 里有 `B`。
   - 未声明 → `cross-domain import not allowed: a/x.zig -> b (b/y.zig)`。
3. **跨域只能走公开面**：即使 allowed，也只能 import B 的 `public` 文件（`service.zig` / `api.zig` / `model.zig`）；
   摸 `persistence.zig` 等私有文件 → `cross-domain import must use b public surface, got private file persistence.zig`。
4. **allowed 图必须无环**（DAG）：`allowed-dependency cycle: a -> b -> a`。
5. **数据归属唯一**：域内 `Schema("Name")` 集合必须 == `schemas`；跨域重复 / 无主表 → 报错。
6. 同域 import、聚合层 import、`src/apps/core.zig` 门面、`src/apps/shared/*`、其它 App（`src/apps/<other>/*`）不在本 lint 范围：
   前两者是设计内；后两者由 `check_module_deps.py`（app 级 `module.zig` 依赖声明）管。

**执行**：

```bash
zig build lint-domains                                 # = python3 scripts/check_domain_deps.py src
python3 scripts/check_domain_deps.py --selftest        # lint 自己的正反例（8 条）
```

CI `build-test` job 里 `check_domain_deps.py` 与它的 selftest 都跑；`docs/TESTING.md` 闸门表有登记。


## 5. 常用操作

### 新增一个子域（例如 trade.pickup）
1. 建 `src/apps/shop/trade/pickup/{model,persistence,service,api}.zig`（照现有域四件套）。
2. `domains.json` 加一条 `{ name: "trade.pickup", path: "trade/pickup", public: [...], allowed: [], schemas: [...] }`。
3. 在 `trade/service.zig`（聚合）里 delegate；`trade/api.zig` 里挂 `Mixin`；`trade/model.zig` re-export；`persistence` 的 `TradeStore` 挂域 Store。
4. `zig build lint-domains` + `zig build test`。忘了 `domains.json` → `undeclared directory` 报错。

### 允许 A → B 的跨域依赖
1. `domains.json`：`A.allowed` 加 `"B"`（并确认无环）。
2. 只在 A 里 import `B/service.zig`（或 `api.zig` / `model.zig` 里的公开名），不要 import `B/persistence.zig`。
3. `zig build lint-domains`。
> 先想一下：能不能用事件（HostEvent + outbox）或让组合根（聚合层）来做？跨域直调是最后手段。

### 什么时候拆子域
- 一个域 `model+persistence+service+api` 开始超过 ~1,000 行（或单文件接近 1800 行 lint 上限）且能按业务能力再分 → 拆（trade 的 `cart/order/...` 就是这么来的，最大文件 373 行）。
- 拆分必须是「按能力」而不是「按层」；拆分后 `domains.json` + 聚合层桥接名保持兼容。

### 跨 App / 跨 module 怎么通信
- 强一致、同事务：走 `service` 公开方法或 `persistence.Tx`（app 级 `module.zig` 依赖声明）。
- 副作用解耦：`HostEvent` + `app.eventBus(T)` → durable `AppEventOutbox` → `apps.event.deliver` 任务（见 APP_PLATFORM.md）。
- App 间直接 import 兄弟 App 的 `service.zig` 是允许的（`check_module_deps` 会算进依赖）；尽量少、并写进 `module.zig` 的 `dependencies`。

## 6. 什么还没被强制（roadmap）

| 缺口 | 现状 | 计划 |
| --- | --- | --- |
| 层内违规（api 里写 SQL、service 直接用 `http.Context`） | 约定 + review；`docs/ARCHITECTURE.md` 的 layer 表 | 可再加静态 lint |
| 跨 App 直接 import 兄弟 `service.zig` | 合法（app 级依赖），没有「只能走 interface」的约束 | 给 zmodu 提案 named interface |
| 表级读写归属 | 只校验 `Schema()` 归属；SQL 具体访问哪张表不查 | 若要更强：分析 zent 查询引用 |
| `domains.json` 与实际 public 面的编译期检查 | Python lint 扫描（CI 强制）；不是编译器报错 | 提案 zmodu 内建 `zmodu.modulith.verify()` |

给 zmodu 的正式提案（让其原生支持 subdomain / allowed-dependencies / public-surface / verify）：
[proposals/zmodu-modulith-subdomains.md](proposals/zmodu-modulith-subdomains.md)。
