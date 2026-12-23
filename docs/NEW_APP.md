# 新增一个 builtin App（Caddy 式）—— Checklist

zweq 的平台内置 App 是「**编译进宿主的 zmodu module + App 描述符 + 订阅/套餐**」，
不是 sidecar。三个概念：

| 概念 | 例子 | 在哪 |
|---|---|---|
| App（商品 / 订阅单元） | `shop`、`coupon` | `src/apps/<slug>/app.zig` 描述符 + `app_plan/app_subscription/app_receipt` |
| app module（可开关 / 可授权） | `shop.content`、`shop.catalog` | `RouteMeta.module`（host_module）+ `plan.modules` + module gate |
| zmodu module（编译期代码） | `src/apps/shop` | `Module.info` / `dependencies` |

命名约定：单模块 App `host_module = <slug>`；多模块 `<slug>.<sub>`；一个 host_module 只属于一个 App；
权限码 `{slug}:{module}:{action}`。

## 步骤

> Agent 提示：本仓库带一个项目 skill `zweq-new-app`（`.agents/skills/zweq-new-app/SKILL.md`，DeepSeek Harness 自动从 `.agents/skills` 发现）。它把这份 checklist、脚手架用法、接线点、验证命令和坑写在一起——在 DSH 里说“新增 app”会自动命中，或直接调 `skill zweq-new-app`。

0. **脚手架（推荐起点）**：`python3 scripts/new_app.py <slug> "<显示名>" --wire [--title ...] [--description ...]`
   - 不带 `--wire`：只生成 `src/apps/<slug>/` 的 app/module/root/model/persistence/service/api 骨架与 `.scaffold`
     草稿（不自动改宿主文件，`zig build test` 仍绿）；照脚本最后打印的 checklist 手动接线后删 `.scaffold`。
   - **带 `--wire`（推荐）**：自动接线 registry / schema / main / wiring_services / wiring_http / permission catalog，
     并删除 `.scaffold`；任何 anchor 不匹配 → 不改任何宿主文件（退出码 3）。之后仍要自己补 nav（可选）、
     scripts/gate 的 402→订阅→200 块、docs 更新。`--dry-run --wire` 只校验 anchor 不改文件。
   - 计数是动态的，不需要改测试或 check_builtin_apps.py。
   详见 docs/APP_PLATFORM.md §56；`python3 scripts/new_app.py --selftest` 可自测脚手架（含 anchor canary）。
1. **代码**：`src/apps/<slug>/`（zmodu module；`module.zig` info.name + `api.zig` routes 的
   `.module`/`module_name` = 上面约定的 host_module）。多 app-module 的按子域分目录（见 shop）。
   App → core 引用走门面 `src/apps_core.zig`：`@import("../../apps_core.zig").user.service`（子域更深一层每级
   再加 `../`，如 `../../../apps_core.zig`）；App → 兄弟 App 仍相对路径（`../coupon/service.zig`）。详见 `src/apps/README.md`。
   鉴权/审计辅助统一用 `src/apps_shared_auth.zig`（`setAuditActor` / `requireAdmin` / `tenantScope` /
   `cOpenid` 的 comptime 泛型版）：`@import("../../apps_shared_auth.zig")` 并在 `api.zig` 保留同名薄包裹
   转发即可，不要另抄一份（见 docs/APP_PLATFORM.md §50）。
2. **注册 module**：`src/main.zig` 的 module 列表（`@import("apps/<slug>/root.zig")`）+ `Module.info.dependencies`（跨 App 只能走依赖 service / 事件）。
3. **描述符**：新建 `src/apps/<slug>/app.zig`：

   ```zig
   const types = @import("../types.zig");

   pub const app: types.BuiltinApp = .{
       .slug = "coupon",
       .name = "优惠券",
       .version = "1.0.0",
       .description = "…",
       .modules = &.{.{ .name = "coupon", .host_module = "coupon", .title = "优惠券" }},
   };
   ```

   然后在 `src/apps_registry.zig` 的 `all` 里加上 `coupon.app`。
4. **不变量**：`zig build test`（builtin 里 uniqueness 检查）+ `python3 scripts/check_builtin_apps.py`
   （route catalog ↔ registry；CI 也跑）。它会检查 slug==目录名、host_module 唯一、
   host_module 能在 `api.zig` 路由里找到、api.zig 的 `.module` 字面量都有主人。
5. **闸门**：未订阅 → 402 → `POST /api/v1/apps/<slug>/subscribe {"plan_code":"legacy"}` → 200 →
   `POST /api/v1/modules` 注册 + 停用 → 403 → 恢复 200。
   （`app_subscription.builtinSubscriptionGate` 靠 `byHostModule` 自动生效，不用改 core）
6. **可选**：`app_plan` 定价（`/api/v1/apps/{slug}/plans`）、`plan.modules` 按模块授权、menus。
7. **文档**：docs/APP_PLATFORM.md 加一节 + CHANGELOG。

## 不要

- 不要在代码里写 `if (slug == "shop")` 之类的特判 —— 一切从描述符/路由元数据读。
- 不要跨 App import 私有文件（走依赖 + service API；同进程同 DB 允许同事务）。
- 不要漏描述符：漏了 → 该 module 的路由没有订阅 gate（闸门也不拦），`check_builtin_apps.py` 会抓。

## 现状（10 个 builtin App）

shop(content,catalog,trade,marketing) · coupon · member_card · seckill · lucky_draw · checkin ·
vote · points · distribution · material

订阅 gate: `src/middleware_app_subscription.zig`（402 = 未订阅；403 = 当前套餐未包含该模块，plan.modules 授权）；
module 启停: module gate（`module` 服务的 module 表，key = host_module）。
访问日志：`request_log.zig` 的 JSON 行带 `app` 字段（gate 里 setAttr）。
