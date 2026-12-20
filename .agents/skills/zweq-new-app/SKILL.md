---
name: zweq-new-app
description: Use when adding, extending, or reviewing a builtin App in the zweq repo (src/apps/<slug>). Covers scripts/new_app.py scaffolding, the app descriptor + zmodu module, api/model/service/persistence layout, permissions, subscription/module gate wiring, and verification commands. Triggers include 新增 app, new builtin app, add app module, 加一个 app, 加套餐/模块.
---

# zweq 新 builtin App 开发

在 zweq 仓库里新建/扩展一个 **builtin App**（shop、coupon 这类平台内置 App）时用这份 skill。

- App = 编译进宿主的 zmodu module + `BuiltinApp` 描述符 + 订阅/套餐/模块 gate。**不是 sidecar**（`apps/hello` 那套 bridge/outbox 是第三方通道，别照抄）。
- 命名容易混：`src/apps/<slug>/` 是 App 代码；`src/modules/app_platform` + `src/modules/app_runtime` 是 **App 平台**（订阅商业层 / sidecar 运行时）。`module_name = "apps"` 是平台；HTTP path `/api/v1/apps/...` 不变。

## 0. 先读（30 秒）

- `docs/NEW_APP.md` — checklist 单一来源
- `src/apps/README.md` — 目录约定 + app→core 门面
- 参考最小 App：`src/apps/checkin`、`src/apps/vote`；大而全（多 domain）：`src/apps/shop`
- 细节：`docs/APP_PLATFORM.md` §48（shop domain-first）、§50（api_auth）、§55（app_platform/app_runtime）、§56（new_app.py）、§57（src/wiring）

## 1. 脚手架（别手抄）

```bash
python3 scripts/new_app.py <slug> "<显示名>" [--title ...] [--description ...] [--version ...]
python3 scripts/new_app.py --selftest
```

- `slug`: `^[a-z][a-z0-9_]{0,31}$`；不能是保留名 `module` `apps` `core` `registry` `types` `shared`。
- 生成 `src/apps/<slug>/{app,module,root,model,persistence,service,api}.zig` + `.scaffold` 草稿标记；**不改** registry/main/schema，所以刚生成完 `zig build test` 仍绿。
- 草稿期间 `scripts/check_builtin_apps.py` 会跳过该目录。接线完成后必须 `rm src/apps/<slug>/.scaffold`。
- `--force` 只能覆盖仍带 `.scaffold` 的草稿；`--dry-run` 只校验不写盘。

## 2. 填代码

| 文件 | 要点 |
|---|---|
| `app.zig` | `BuiltinApp{ slug == 目录名, name, version, modules[{name, host_module, title}], default_plan }` |
| `module.zig` | `Module.info{ .name = "<slug>", .dependencies = &.{...} }` — dependencies 必须等于真实 import 图（`check_module_deps.py` 会验） |
| `api.zig` | `XxxApi(comptime Service, comptime UserService)`；`module_name = "<host_module>"`；routes 的 `.module = "<host_module>"`；`permission = "<slug>:read\|write"` |
| `model.zig` | zent `Schema`；新表要进 `src/schema.zig` 的 `buildGraph` |
| `persistence.zig` | Store（zent Client）；`service.zig` Service |

- **App → core** 一律走门面：`@import("../core.zig").user.service`（域内深一级用 `../../core.zig`）；**不要**写 `../../modules/...`。
- **App → 兄弟 App**：相对路径照旧 `../coupon/service.zig`。
- **鉴权/审计 helper**：`@import("../shared/api_auth.zig")` 的 comptime 泛型 `setAuditActor / requireAdmin / tenantScope / cOpenid`；api.zig 里留同名薄 wrapper 就行，别再抄一份。
- 一个 App 多个 app-module：按子域拆目录（`<slug>/<domain>/{model,service,persistence,api}.zig`），`.module = "<slug>.<sub>"`；`*Api` 用 comptime Mixin 组装（照 shop）。
- 文件 ≤1800 行硬上限；尽量 ≤400，大了就拆。

## 3. 接线（脚手架结尾打印同样的 8 步）

1. `src/apps/registry.zig`：顶部加 import，`all` 里加 `<slug>.app`；同步 registry 测试里的 hard-coded `10` → `11`，和 `scripts/check_builtin_apps.py` 的计数。
2. `src/schema.zig`：`const <slug>_model = @import("apps/<slug>/model.zig");` + `buildGraph` + `infos`；`src/main.zig` 的 StoreEnv migrate 列表加 `<slug>.persistence.infos`。
3. `src/main.zig`：import `apps/<slug>/root.zig`；构造 store/service；`Application.init` 的 module 列表加 `<slug>.module`；`v1_scope.mount(...)` 挂 Api。⚠ service 与 HTTP 装配已在 `src/wiring/services.zig` / `src/wiring/http.zig`。
4. `src/modules/permission/catalog.zig`：加 `<slug>:read` / `<slug>:write` 权限。
5. 可选：`src/nav/catalog.zig` 菜单项（permission = `<slug>:read`）。
6. gate：在 `scripts/gate/` 加一块（未订阅 402 → `subscribe {"plan_code":"legacy"}` 200 → 200）；e2e bootstrap 的 builtin subscribe 列表也检查 `scripts/run_e2e.sh`。订阅 gate 由 `app_subscription.byHostModule` 按 host_module **自动生效**，不用改 core。
7. 文档：`docs/APP_PLATFORM.md` 加一节、`CHANGELOG.md` bullet；`NEW_APP.md` / `src/apps/README.md` 的 10 个清单同步。
8. `rm src/apps/<slug>/.scaffold`，再跑下面的验证。

## 4. 验证（提交前全跑）

```bash
zig build
zig build test --summary all            # 现基线 214/214
zig fmt --check src
python3 scripts/check_builtin_apps.py    # descriptor ↔ route catalog
python3 scripts/check_module_deps.py     # .dependencies == 真实 import
bash scripts/check_file_size.sh
python3 scripts/check_alloc_owner.py
bash scripts/check_app_platform.sh       # gate：274 PASS / APP PLATFORM OK
bash scripts/run_e2e.sh
python3 scripts/new_app.py --selftest
```

## 5. 坑

- `host_module` 必须在 `api.zig` 里以 `.module = "..."` 字面量（或 `module_name`）出现，`check_builtin_apps.py` 才认。
- 新增 zmodu module 必须进 `main.zig` 的 module 列表，否则 module gate/订阅 gate 不生效。
- `check_module_deps.py` 能读懂 `@import("../core.zig").user.service` → 记一条 `user` 依赖；`.dependencies` 缺什么都会报错。
- gate 失败先看：端口被遗留 server 占用（8497 等）/ sqlite busy（重跑一次）。
- 不要改 `module_name = "apps"`、HTTP path `/api/v1/apps/*`、`apps:*` 权限码 — 那是平台模块。
- docs 编号：新节用 `docs/APP_PLATFORM.md` 里下一个空号（当前到 §57）。
