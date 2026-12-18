# apps/ — 独立 App 源码（不属于 zweq 框架）

这里放「运行时热插拔 App」的源码：`manifest.json` + sidecar + `migrations/<module>/*.sql`。
它们 **不是** zweq 框架的一部分：不进 `zig build`、不进 `src/modules/`、不进发布的二进制。

## 为什么单独放

| | 框架（`src/` `web/` `unimp/`） | App（`apps/<slug>/`） |
|---|---|---|
| 编译期 | 随 zweq 二进制构建 | 不打进二进制：`POST /api/v1/apps/install`（zip）或市场安装 |
| 身份 | zmodu 编译期模块（`module_name`） | 运行期 App（`slug` + `manifest.json`） |
| 版本 | 跟 `CHANGELOG.md` 走 | 每个 App 自己的 `version`（semver） |
| 交互 | 直接共享 DB schema | 只走 HTTP 契约 + `X-Zweq-*` 头 |

- **不要**放 `src/modules/<x>/`：那是编译期 zmodu 模块（`scripts/check_module_deps.py` 会统计它的 import 边，且编进二进制）。
- **不要**在 App 里 import 框架源码或直连框架 SQLite。sidecar 是独立进程，只信任
  `X-Zweq-Tenant` / `X-Zweq-User` / `X-Zweq-Slug` / `X-Zweq-Ts` / `X-Zweq-Signature`（见 `docs/APP_PLATFORM.md` `3）。
- 第三方 App 建议放独立仓库（`zweq-app-<slug>`），不提交进本仓库。

## 目录结构

```
apps/<slug>/
  manifest.json               # 打包入口：slug/name/version/base_url/secret/trial_days + manifest 字段（modules[] …）
  README.md
  side.py（或 server/）       # sidecar 源码（任何语言）
  migrations/<module>/*.sql   # 归属 module 的迁移；顶层 migrations/*.sql → module=""
  web/                        # 可选：H5（manifest.modules[].webview_url）
  tests/
  .appignore                  # 打包排除（一行一个 prefix 或 glob）
```

`apps/<slug>/` 目录名必须等于 `manifest.json` 的 `slug`。

## 打包 / 安装

```bash
python3 scripts/pack_app.py apps/hello                            # → dist/apps/hello-1.0.0.zip
python3 scripts/pack_app.py apps/hello --app-dir /abs/install/hello
```

- 校验 slug / name / version / manifest JSON / modules 结构；
- 替换 `server.cmd` 里的 `{{APP_DIR}}` 占位符（对应 `--app-dir`，即宿主 install dir）；
- 排除 `.git` / `__pycache__` / `node_modules` / `.venv` / `.appignore` 里列的路径；
- zip 根目录就是 `manifest.json`（安装器要求）。
- 上传：`POST /api/v1/apps/install`（zip body）；市场上架：`POST /api/v1/app-market/{slug}/package`。

## 示例

`apps/hello/` 最小多 module 示例：`modules[0].name = "greet"` →
`GET /api/v1/apps/hello/x/greet/hello` 由 sidecar 的 `/greet/hello` 接手。
