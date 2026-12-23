# 提案：zmodu 原生支持「子域边界 + allowed dependencies + 公开面校验」

> **落地状态（本仓）**：已落地（2026-12-23）——34 子域 / 8 module 的迁移与清理完成（zmodu v0.43.22）；正文保留作为原始提案记录。
>
> **提给**：[chy3xyz/zmodu](https://github.com/chy3xyz/zmodu)（基准：v0.43.17；本地仓库 docs/guide/MODULITH.md 已讲 module 级 modulith）
> **提案人**：zweq（下游用户）· 2026-12-22
> **GitHub issue**：https://github.com/chy3xyz/zmodu/issues/30
> **状态**：已落地 — zmodu v0.43.20（2026-12-22）实现：`Module.domains` / `allowed_dependencies` / `public` / `owns` / `interfaces` / `publishes` · `zmodu doctor` 子域扫描 · `zmodu.modulith.verify`。zweq 已于 v0.43.20 适配（见 docs/MODULITH.md 与 CHANGELOG）。原草案保留。zweq 已先在自己的体检里用 Python lint 落地（`scripts/check_domain_deps.py` + `src/apps/shop/domains.json` + `docs/MODULITH.md`），本文是希望 zmodu 内建的能力。

## TL;DR

zmodu 已有 **module 级** modulith：`Module.dependencies` + 启动期 missing/cycle 校验、`zmodu doctor` 的 source-level 跨模块 import 报告、`ModuleInteractionVerifier` / `ModulithTest` 雏形。
但复杂 App 会在「一个 module 内」再按业务域拆（zweq 的 shop：1 个 module → 19 张表 / 66 条路由 / **9 个子域**）。这一层目前**没有任何框架支持**：没有 subdomain 概念、没有「公开面」、没有 allowed 白名单、doctor 也看不到子域。

**提案**：zmodu 的 module 描述符 / doctor 增加 **subdomain 级**的声明与校验（Phase 1–2），并把它做成可被 app 的 test/CI 反复验证的 `verify()`（Phase 3）。设计目标与 Spring Modulith 的 `allowedDependencies` / named interfaces / `ApplicationModules.verify()` 对齐，但按 Zig 的实际能力（编译期 + 源码静态扫描）落。

## 1. 现状（zmodu v0.43.17 已有的能力）

| 能力 | 位置 | 说明 |
| --- | --- | --- |
| `zmodu.api.Module{ .name, .description, .dependencies, .is_internal, .runtime }` | `src/core/Module.zig` | module 级：声明依赖（模块名，不是文件路径） |
| 启动校验：missing / self / 环 | `src/core/ModuleValidator.zig` | `validateModules` → `checkCircularDependencies`；`Application.validate()` 调它 |
| `ModuleGraph.Limits.max_dependencies` | `src/core/ModuleGraph.zig` / `Application` config | dependency 预算（advisory） |
| `zmodu doctor`（CLI，tools/zmodu） | `tools/zmodu/src/doctor.zig` | 源码级：module A 的文件 import module B 的文件 →「entanglement」；`--allow a->b`、`--json`、`--max-deps` |
| `ModuleInteractionVerifier` | `src/core/ModuleInteractionVerifier.zig` | 交互类型（direct_dependency / event_driven / shared_data / api_call）+ 规则；注释自述「user-facing primitive; no in-tree consumer」 |
| `ModulithTest` | `src/test/ModulithTest.zig` | 测试期模块隔离 + 事件捕获 |
| `ModuleBoundary.validate` | `src/core/ModuleBoundary.zig` | 只查命名 / init 签名这类约定 |
| Events | `EventRegistry` / `app.eventBus(T)` / outbox | 模块间副作用解耦 |

**doctor 的 import 检查有一个关键盲点**：它按「含 module.zig 的目录」认 module。`src/apps/shop/catalog/` 这类**子域目录没有 module.zig** → 它们之间的 import 完全在 radar 之外；`--allow a->b` 也只能是 module 级二元 pair，表达不了「shop 的 trade.order 只能经 catalog 的 service.zig 公开面访问」。

## 2. 缺口（zweq 的真实需求）

zweq 现状：33 个 module（`src/modules/*` + `src/apps/*`），121 条声明依赖，0 环（doctor 的 `max_dependencies` 建议阈值是 6，而 shop 出度 9、user 入度 30、audit 28）。
复杂 App shop：`src/apps/shop/{catalog,content,marketing,trade/{cart,address,order,refund,comment,favorite}}`，19 个 zent schema。

我们需要、但 zmodu 现在给不了的：

1. **子域声明**：shop 有 9 个子域（含 `trade.order` 这样的两级命名）；`Module.dependencies` 里加 9 条 ≠ 想表达的意思（它们是 shop 内部）。
2. **公开面（public surface）**：一个子域只暴露 `service.zig / api.zig / model.zig`；`persistence.zig` 私有。允许「跨域」时也只能 import 公开面 —— 不能被「跨域 import 是合法的」一刀切。
3. **allowed（白名单）**：`dependencies` 是「实际依赖」；我们还需要 **「允许依赖」** 的声明与校验（实际 ⊆ allowed，且 allowed 图无环）—— Spring Modulith 的 `allowedDependencies`。
4. **子域级 source scan**：domains.json 的声明必须对得上真实的 `@import` 图（跨域判定 / 公开面判定 / 未登记目录），并把实际用到的边报出来。
5. **数据归属**：`Schema("ShopOrder")` 这类表只能有一个 owner 子域；无主表 / 重复 owner 要报错。
6. **CI/测试统一入口**：希望是 zmodu 提供的 `verify()` / `zig build` step，而不是每个 app 自己写 200 行 Python（我们写了 `scripts/check_domain_deps.py`，但这不该是每个下游的重复劳动）。

## 3. 提案（分阶段）

### Phase 1 — `Module` 描述符加 subdomain / allowed / public（向后兼容）

在 `zmodu.core.Module`（`zmodu.api.Module` 同型）新增可选字段，默认全空 = 行为不变：

```zig
pub const Subdomain = struct {
    name: []const u8,                 // "catalog" / "trade.order"（全局唯一，用 . 分层）
    path: []const u8,                 // 相对 module 根： "catalog" / "trade/order"
    public: []const []const u8 = &.{},// 相对子域目录： &.{ "service.zig", "api.zig", "model.zig" }
    allowed: []const []const u8 = &.{}, // 允许依赖的子域名（whitelist）
    // 可选：数据归属（zent 用户用，用到由 app 注册的 owns 回调）
    owns: []const []const u8 = &.{},
};

pub const Module = struct {
    name: []const u8,
    dependencies: []const []const u8 = &.{},
    ...
    // ── 新增（全部有默认值）──
    domains: []const Subdomain = &.{},   // 子域（嵌套 module）声明
    allowed_dependencies: []const []const u8 = &.{}, // 「允许」的 module 级依赖（dependencies ⊆ allowed）
};
```

**启动校验（`validateModules` 扩展）**：
- 子域 `name` / `path` 唯一、非空；`allowed` 的 target 必须在同 module 的 `domains` 里；`allowed` 不得含自己。
- `allowed` 声明图必须无环（与 module 级同一套 DFS）。
- `dependencies ⊆ allowed_dependencies`（若声明了 allowed；未声明则只做现状校验）。
- 有子域时，`dependencies` 可按「有效依赖 = 子域 allowed ∪ module deps」收紧（见 `4.2）。
- 错误信息带上 module / domain 名（与 `ModuleValidator` 现有风格一致）。

### Phase 2 — `zmodu doctor` 增加子域级扫描（可落地的最小闭环）

复用 doctor 现有的 source scan 管线，新增 `--modulith`（或检测到 `domains` 就自动开）：

1. **module 解析**：仍然 = 含 `module.zig` 的目录；读取它的 `domains` 声明（可写 `module.zig`，或允许旁路 `domains.json` —— 见 `4.1）。
2. **子域归类**：`module_root/<domain.path>/**/*.zig` → 该子域；`module_root/*.zig`（顶层）+ 允许的 aggregate 目录 → 「聚合层」（聚合层可以 import 任何子域）。
3. **import 校验**（对每个子域文件）：
   - 同子域 / 聚合层 / core / shared / 别的 module → 不归本规则（module 级由现有 doctor 管）。
   - 目标文件在**另一子域** → 必须：源 `allowed` 含目标子域 **且** 目标文件在目标子域 `public` 里；否则 blocking finding。
4. **未登记目录**：`module_root/**/*.zig` 不属于任何 `domain.path` 也不是聚合层 → finding。
5. **schema/数据归属**：若要支持 `owns`，可由 app 注册一个轻量 comptime 描述（zent `Schema` 名列表），doctor 只做「一个 name 只能归一个子域、module 内发现的名字都被认领」的比对；zent 细节留在 zent，zmodu 只做名字集合。
6. **输出**：沿用 `doctor --json` 的 finding 结构，加 `kind`: `domain-import-not-allowed` / `domain-private-file` / `domain-cycle` / `undeclared-domain-dir` / `schema-owner-conflict` / `schema-unowned`；`--allow a->b` 扩展成 `--allow domain:a->b`（或 `shop/catalog->shop/trade.order`）。
7. **退出码**：blocking finding → 1（与 doctor 现状一致）。

### Phase 3 — 可被 app 调用的 `verify()`（Spring Modulith 的 `ApplicationModules.verify()` 对位）

两个可选形态（任一 / 都做）：

**(a) test 期（推荐，最容易进 CI）**：

```zig
test "modulith: subdomain boundaries" {
    // source scan (std.fs) 或 build 时生成的清单（见 (b)）
    try zmodu.modulith.verify(.{
        .root = "src",
        .allow = &.{ "shop/catalog->shop/trade.order" }, // 可选
    });
}
```

- 返回 `error.ModulithViolation` + 可读报告（`zmodu.modulith.Report`）；`.violations` 可枚举。
- 与 `ModulithTest` 协同：`ModulithTest.init(...).verifyModulith()` 可选。
- `ModuleInteractionVerifier` 目前是「用户加规则」的 primitive → 可让它成为 `verify()` 的规则后端之一（allowed / interaction type 对齐）。

**(b) build 期 / CLI**：`zmodu doctor --modulith --json` 是现成可用的 CI 路径；再进一步是 `zig build ` 的 `zmodu.modulith.verify` build step（读 `domains` 声明 + 扫源码，编译前就报）。

### Phase 4 —（可选）named interfaces / 报告 / 事件

- **Named interface**：`Subdomain.public` 现在是文件列表；可升级为 `interfaces: &.{ .{ .name = "catalog.api", .files = ... } }`，其他子域 `allowed` 里写 `"catalog.api"`（Spring Modulith 的 `@NamedInterface`）。
- **报告**：`zmodu doctor --modulith --dot / --markdown` 输出子域依赖图（我们目前自己写了个 20 行分析脚本；内建更省事）。
- **事件声明**：`Module.events = .{ .publishes = &.{...}, .listens = &.{...} }` → doctor 校验 `eventBus(T)` 的发布/订阅是不是声明过的 topology。
- **层内规则**（可选）：`api 里不允许 raw SQL` 这种需要 AST；可行性另议。

## 4. 设计细节（建议）

### 4.1 声明放哪？`module.zig` 还是旁路文件？

| 方案 | 优点 | 缺点 |
| --- | --- | --- |
| `module.zig` 里加 `domains`（推荐） | 单一事实来源；与 `dependencies` 同处；能走 `Application.validate` 的 comptime 快路径（子域 name 唯一 / allowed target 存在 / allowed 环） | 源码扫描（doctor / verify）要解析 Zig 字面量 —— 但 doctor 已经在扫源码做图分析，可接受 |
| 旁路 `domains.json`（zweq 现状） | Python/任何工具都能读 | 与 `module.zig` 双份真相；无法进 `Application.validate`；zmodu 用户要学两个地方 |

建议：**`module.zig` 的 `domains` 是唯一事实来源**；doctor 允许 `domains.json` 作为「旧项目/非 Zig 工具生成」的 fallback（二选一，同时存在则报冲突）。

### 4.2 有效依赖语义（避免双重记账）

- 现状：`Module.dependencies` 必须 == 真实跨 module import（zweq 用 `check_module_deps.py` 守住；zmodu 在 compile-time 只查 missing/cycle，不查「多声明」）。
- 有子域后：真实 import 变成「module 级 + 子域级」两张图。
- 建议：**module 级 `dependencies` 语义不变**（「我的 module 对外依赖的 module 名字集合」= 子域 allowed 的并集 ∪ 聚合层 import 的 module）。子域 allowed 只用来约束「哪个子域可以依赖谁」；`allowed_dependencies` 是 module 级白名单（可选，默认 = `dependencies`）。
- doctor 可加一条 advisory：子域 allowed 的 target module 不在 `dependencies` → 可能是声明漏了。

### 4.3 错误信息 / finding 结构（与现有 doctor JSON 对齐）

```json
{
  "kind": "domain-private-file",
  "module": "shop",
  "from_domain": "trade.order",
  "to_domain": "catalog",
  "file": "src/apps/shop/trade/order/service.zig",
  "target": "src/apps/shop/catalog/persistence.zig",
  "message": "cross-domain import must use catalog public surface (service.zig/api.zig/model.zig), got private file persistence.zig"
}
```

`--allow`：现有 module 级 `--allow a->b` 保留；子域写 `--allow shop/a->shop/b` 或 `--allow-domain ` 专项参数。`--json` 输出含 `domains` 摘要（数量 / 实际边 / allowed 未用边）。

### 4.4 与现有机制的关系

| 现有 | 新提案里的位置 |
| --- | --- |
| `ModuleValidator` / `checkCircularDependencies` | 扩到子域 allowed 图（同一 DFS 工具函数） |
| `ModuleGraph.max_dependencies` | 可为 `Subdomain` 也设 `max_dependencies`（advisory；shop 的出度 9 可以个别豁免） |
| `ModuleInteractionVerifier` | 成为 `verify()` 的规则后端；直接依赖 = 本提案 allowed edge；event_driven 等其余类型继续用 |
| `zmodu doctor` import scan | 增加「子域」维度：现在 module→module 的 finding 变成 domain→domain + private-file 两类 |
| `ModulithTest` | 可包一层 `verifyModulith()`；测试里顺手跑 |
| `EventRegistry` / outbox | 不变；建议后续加 published/consumed 声明做 topology 校验 |
| `zent` Schema/schema-as-code | `owns` 只做名字集合比对（zent 的 `Schema` 名）；具体表名→schema 映射可由 app 提供一个小 `owns` 表，或 zent 提供 `Schema.name` 查询 |

## 5. 兼容性 / 迁移

- 所有新字段默认值 = 空 → **老项目行为不变**，无 flag 时 doctor 输出不变。
- `domains` 非空的 module 才启用子域校验；`allowed_dependencies` 未填 = 只做现状（不收紧）。
- zweq 的迁移：`src/apps/shop/domains.json` → `src/apps/shop/module.zig` 的 `domains`；`scripts/check_domain_deps.py` 保留为「没有新版 zmodu 时的过渡」，或降级成 `zmodu doctor --modulith` 的 wrapper（可删）。`zig build lint-domains` 仍可保留为别名。
- doctor 的 JSON schema 加字段（`domains`、`kind`）属于 additive；如担心消费方，可在 `--json-v2` 下开。

## 6. 验收标准（建议的 e2e 用例）

1. 正例：`domains` 声明 2 子域 a/b，b `allowed` `[a]`，b/service.zig `@import("../a/service.zig")` → verify 通过。
2. 反例 1（未声明）：同上但 b `allowed` 为空 → finding `domain-import-not-allowed`。
3. 反例 2（私有文件）：b `allowed` `[a]` 但 import `a/persistence.zig` → finding `domain-private-file`（列出 public 列表）。
4. 反例 3（环）：a → b 且 b → a → `domain-cycle`。
5. 反例 4（未登记目录）：新增 `src/apps/shop/foo/x.zig` 没声明 → `undeclared-domain-dir`。
6. `owns`：同一个 schema 两个 owner / 未认领 → finding。
7. 无 `domains` 的 module：doctor 输出与之前完全一致（回归）。
8. `--json`：finding 结构与现有 doctor JSON 一致；退出码 1。
9. `--allow`：acknowledged edge 不报 finding（并在 summary 标记 acknowledged）。
10. `Application.validate`：`domains` 的 name/path 重复、allowed self、allowed target 不存在、allowed 环 → 启动期 error（与 missing dep 同风格）。

## 7. 非目标

- 不做 service extraction / 分布式拆分。
- 不做完整 DDD（Aggregate / Repository 语义）。
- 不强制「跨域只能事件」—— 直接 service 调用（走 public 面）仍是一等公民。
- 不做运行时反射 / 动态模块注册（保持 Zig 的 comptime 风格）。

## 8. 参考 / 先例

- Spring Modulith：`ApplicationModules.verify()`、`@NamedInterface`、`allowedDependencies`、`ApplicationModule` 两级 module。
- ArchUnit / dependency rules。
- zmodu 自己的 `docs/guide/MODULITH.md`（`2.3 Cross-Module Communication Rules`：Do not import another module's internal files directly）—— 本提案把它从「规则」变成「可验证的规则」。
- zweq 的落地：`docs/MODULITH.md`、`src/apps/shop/domains.json`、`scripts/check_domain_deps.py`（8 条 selftest）。

## 9. 开放问题（想听维护者意见）

1. `domains` 字段放 `Module`（推荐）还是 `domains.json` 旁路？是否愿意让 `Application.validate` 做 comptime 子域声明校验？
2. doctor 的 import scan 目前对 `module.zig` 根目录归属做启发式；子域识别能否改用 `domains` 显式声明（推荐），旧项目 fallback 启发式？
3. `owns` 要放 zmodu 还是 zent？（我倾向于：zmodu 只做「名字 → 唯一 owner」的通用集合校验，zent 负责 `Schema` 名抽取）
4. `--allow` 的语法：`--allow a->b`（现状）扩 `--allow-domain a->b` 还是统一 `--allow a/b->a/c`？
5. Phase 1 的 comptime 校验能做到多少（子域 allowed 环 / target 存在 / name 唯一），哪些留给 doctor？
