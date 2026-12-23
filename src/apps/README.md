# src/apps/ — 10 个 builtin App 模块

平台内置（Caddy 式）App 的**代码 + 描述符**住在这里；core 模块仍住 `src/modules/`。

```
src/apps_core.zig         # App → core 引用门面
src/apps_registry.zig     # builtin App 注册表（all / bySlug / byHostModule + 不变量测试）
src/apps_shared_auth.zig  # App API 鉴权/审计共享辅助（setAuditActor / requireAdmin / tenantScope / cOpenid）
src/apps/
├── types.zig       # BuiltinApp / BuiltinModule 描述符类型
└── <slug>/         # shop · coupon · member_card · seckill · lucky_draw · checkin · vote · points · distribution · material
    ├── app.zig     # builtin App 描述符（元数据：slug / name / version / modules…）
    ├── module.zig  # zmodu module：info + dependencies
    ├── root.zig    # barrel
    └── …           # model.zig · persistence.zig · service.zig · api.zig（shop 还有 <domain>/）
```

## 引用约定

- **App → core**：统一走门面 `src/apps_core.zig`，不再写 `../modules/<name>/…` 深路径：

  ```zig
  const user_svc = @import("../../apps_core.zig").user.service;   // src/apps/<slug>/*.zig
  const mw = @import("../../../apps_core.zig").middleware.auth;   // src/apps/shop/<domain>/*.zig
  const db = @import("../../apps_core.zig").db;
  ```

  门面导出：core 模块根 `user` / `audit` / `member` / `payment` / `message` / `task` /
  `setting` / `module` / `account`；`db` / `schema`；`middleware.{auth,rate_limit,db_error}`；
  `http.url_guard`；`services.wechat_log`。要新增 core 借件，先在 `apps_core.zig` 加导出。
- **App → 兄弟 App**：相对路径照旧（如 `../coupon/service.zig`）—— App 互相依赖**不进门面**。
- **App 内部**：本地相对路径不变（`./x.zig`、`../model.zig`、`../service.zig` 等）。
- **core → App**：`../apps/<slug>/…`（例如 `src/modules/app_bff/fan_api.zig`、`src/main.zig`）。
- `src/modules/app_platform/kernel/builtin.zig` 只是 thin forwarder，`apps.builtin.*` 引用面保持不变。

`scripts/check_module_deps.py` 认得这个门面：`@import("...apps_core.zig").<namespace>` 记作对
`<namespace>` 模块的依赖（namespace → 模块名 从 `apps_core.zig` 的模块根导出解析）；脚本同时扫描
`src/modules` 与 `src/apps` 两个根（都以 `module.zig` 认模块目录），当前 33 个模块 / 118 条边。

描述符不变量由 `scripts/check_builtin_apps.py` 守：slug == 目录名、host_module 唯一、
host_module 必须能在 `api.zig` 路由目录（`src/modules/*/api.zig` + `src/apps/*/api.zig`）找到。

新 App 骨架：`python3 scripts/new_app.py <slug> "<显示名>"` 生成 7 个文件 + `.scaffold` 草稿标记（不自动注册；接线 checklist 见 docs/APP_PLATFORM.md §55）。
