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
python3 scripts/new_app.py <slug> "<显示名>" --wire [--title ...] [--description ...] [--version ...]
python3 scripts/new_app.py --selftest
```

- `slug`: `^[a-z][a-z0-9_]{0,31}---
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

；不能是保留名 `module` `apps` `core` `registry` `types` `shared`。
- 生成 `src/apps/<slug>/{app,module,root,model,persistence,service,api}.zig` + `.scaffold` 草稿标记。
- **`--wire`（推荐）**：生成后自动接线 registry / schema / main / wiring_services / wiring_http / permission
  catalog，并删除 `.scaffold`；任一 anchor 不匹配 → 不改任何宿主文件（退出码 3）。
  仍要手动补：`src/nav_catalog.zig`（可选）、`scripts/gate/` 的 402→订阅→200 块、`scripts/run_e2e.sh` 的
  builtin subscribe 列表、docs。
- 不带 `--wire`：不改宿主，`zig build test` 仍绿；草稿期间 `check_builtin_apps.py` 会跳过该目录，
  照脚本结尾 checklist 手动接线后 `rm src/apps/<slug>/.scaffold`。
- `--force` 只能覆盖仍带 `.scaffold` 的草稿；`--dry-run` 只校验不写盘；`--dry-run --wire` 只校验 anchor。
- 计数已动态化（不再需要改 10 → 11）。

## 2. 填代码

| 文件 | 要点 |
|---|---|
| `app.zig` | `BuiltinApp{ slug == 目录名, name, version, modules[{name, host_module, title}], default_plan }` |
| `module.zig` | `Module.info{ .name = "<slug>", .dependencies = &.{...} }` — dependencies 必须等于真实 import 图（`check_module_deps.py` 会验） |
| `api.zig` | `XxxApi(comptime Service, comptime UserService)`；`module_name = "<host_module>"`；routes 的 `.module = "<host_module>"`；`permission = "<slug>:read\|write"` |
| `model.zig` | zent `Schema`；新表要进 `src/schema.zig` 的 `buildGraph` |
| `persistence.zig` | Store（zent Client）；`service.zig` Service |

- **App → core** 一律走门面：`@import("../../apps_core.zig").user.service`（子域更深一层每级再加 `../`，如 `../../../apps_core.zig`）；**不要**写 `../../modules/...`。
- **App → 兄弟 App**：相对路径照旧 `../coupon/service.zig`。
- **鉴权/审计 helper**：`@import("../../apps_shared_auth.zig")` 的 comptime 泛型 `setAuditActor / requireAdmin / tenantScope / cOpenid`；api.zig 里留同名薄 wrapper 就行，别再抄一份。
- 一个 App 多个 app-module：按子域拆目录（`<slug>/<domain>/{model,service,persistence,api}.zig`），`.module = "<slug>.<sub>"`；`*Api` 用 comptime Mixin 组装（照 shop）。
- 文件 ≤1800 行硬上限；尽量 ≤400，大了就拆。

## 3. 接线（`--wire` 自动完成 1–6；手动只剩 nav / gate / docs）

1. `python3 scripts/new_app.py <slug> "<显示名>" --wire` 自动改 6 个文件：
   `src/apps_registry.zig`（import + `all`）· `src/schema.zig`（model import + `buildGraph` + `infos`）·
   `src/main.zig`（import + migrate `infos` + module 列表）· `src/wiring_services.zig`（`State` 字段 + init）·
   `src/wiring_http.zig`（`HttpState` 字段 + init + `v1_scope.mount`）· `src/modules/permission/catalog/catalog.zig`（read/write）·
   并删 `.scaffold`。anchor 不匹配（如上游改了 `points` 锚点）→ 退出码 3、不改任何文件，按脚本 checklist 手动补。
2. 手动补 `src/nav_catalog.zig`（可选菜单项，permission = `<slug>:read`）。
3. gate：`scripts/gate/` 加一块（未订阅 402 → `subscribe {"plan_code":"legacy"}` 200 → 200）；`scripts/run_e2e.sh` 的
   builtin subscribe 列表也检查。订阅 gate 由 `app_subscription.byHostModule` 按 host_module **自动生效**，不用改 core。
4. 文档：`docs/APP_PLATFORM.md` 加一节、`CHANGELOG.md` bullet；`NEW_APP.md` / `src/apps/README.md` 的清单同步。

`--wire` 只是接线自动化，**不替你写业务/权限/菜单/gate**；接线后 `zig build test`、`check_builtin_apps.py` 必须绿。

## 4. 验证（提交前全跑）

```bash
zig build
zig build test --summary all            # 现基线 217/217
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
- `check_module_deps.py` 能读懂 `@import("../../apps_core.zig").user.service` → 记一条 `user` 依赖；`.dependencies` 缺什么都会报错。
- gate 失败先看：端口被遗留 server 占用（8497 等）/ sqlite busy（重跑一次）。
- 不要改 `module_name = "apps"`、HTTP path `/api/v1/apps/*`、`apps:*` 权限码 — 那是平台模块。
- docs 编号：新节用 `docs/APP_PLATFORM.md` 里下一个空号（当前到 §57）。
