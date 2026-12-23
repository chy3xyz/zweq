# Repository Directory Map

> Status: living document — update as the codebase evolves.
> This is a map of the repo **root**. For the deep architecture dive, see
> [ARCHITECTURE.md](ARCHITECTURE.md).

## Legend

- **Build artifacts** — generated during build, never committed; safe to delete.
- **Reference / scaffolding** — local inputs or snapshots, not part of the shipped product.
- **Runtime data** — created by the running server, not source code.

## Top-level directories

| Path | What it is |
| --- | --- |
| `src/` | Zig backend source: `main.zig` (server), `config.zig`, `db.zig` (SQLite/Postgres driver + migrations), `schema.zig` (schema aggregation), `modules/<domain>/` (core: model → persistence → service → api → module), `apps/<slug>/` (the 10 builtin App modules + `app.zig` descriptor; `apps_core.zig` = app → core import facade, `apps_registry.zig` = builtin App registry), `wiring_services.zig` / `wiring_scheduled.zig` / `wiring_http.zig` / `wiring_static.zig`（main.zig 的启动装配）, `services_*.zig`, `http/`, `middleware_*.zig` (incl. `middleware_request_budget.zig` — request-budget 408 gate), `nav_*.zig`, `apps_shared_auth.zig`, background `jobs.zig` / `scheduled.zig`, admin tooling (`admin_cli.zig`, `nav_admin.zig`, permission module), and `tests/`. |
| `web/` | Admin console: SolidJS + TypeScript + Rsbuild + Tailwind/DaisyUI SPA under `web/src`. The Zig binary serves compiled `web/dist` in production. |
| `unimp/` | **C 端小程序**（基于 unibest：uni-app Vue3 + TS + Vite + UnoCSS）：首页/分类/购物车/我的/AI + auth/shop/marketing 分包。原 `unix/`（uni-app X 模板）与 `mp/`（旧版小程序）已迁移并删除；旧版历史见 tag `archive/mp-pre-unibest-20261019`，源码快照在 `~/w4_proj/zigmodu_ws/zweq-archive/`。 |
| `docs/` | Canonical documentation: `ARCHITECTURE.md` (deep dive), `DIRECTORY.md` (this file), `OBSERVABILITY.md` (metrics + minimal Prometheus alerting runbook), `TESTING.md` (gate matrix + how to run SQLite/PostgreSQL e2e locally), `LOAD_BASELINE.md` (throughput/latency baseline + chaos assertions), `CAPACITY.md` (100k DAU 容量 / 阿里云成本 / Zig vs PHP·Java 对比), `CONFIGURATION.md` (environment variable reference), `START_NEW_PROJECT.md` (fork checklist / new-project onboarding), `TROUBLESHOOTING.md` (common pitfalls), `MODULITH.md` (module → subdomain boundary guide: zmodu 0.43.20 native `Module.domains` + `zmodu.modulith.verify`), `proposals/` (zmodu modulith proposal), `APP_PLATFORM.md` (hot-pluggable App platform: registry, subscription billing, sidecar proxy, module gate), `backup.md`, `benchmark-report.md`, `test-report-v0.3.0.md`. |
| `scripts/` | Dev/e2e/lint helpers: backup, file-size check, module-dependency lint (`check_module_deps.py`, backs `zig build lint-deps`), Python e2e runners, Unix test-data seed. |
| `apps/` | **独立 App 源码（不属于框架）**：`apps/<slug>/manifest.json` + sidecar + `migrations/<module>/*.sql`。打包：`python3 scripts/pack_app.py apps/<slug>` → `dist/apps/<slug>-<version>.zip`；不进 `zig build` / `src/modules/`。示例 `apps/hello`。 |
| `tools/` | Codegen helpers: `gen_module.py` (scaffolds a new `modules/<domain>` five-file shape). |
| `uploads/` | **Runtime data** — uploaded files directory (contains `market/`), git-ignored. |
| `_dev/` | **Reference/local scaffolding** — WeEngine (微擎) PHP install archive + `weengine_src`, used for local install study. Not part of the project. |
| `_ref/` | **Reference/local scaffolding** — `zenaipa` backend skeleton the project adapts from. Not part of the project. |
| `zweq-cloud/` | Separate Zig cloud service (license codes / app marketplace) with its own `build.zig`, `src/`, `db_link.zig`, and vendored deps. |
| `zig-pkg/` | **Build artifacts** — fetched Zig dependency packages (zmodu / zent / zwechat; zhttp removed with zwechat v0.5), pinned by `build.zig.zon`. |
| `zig-out/` | **Build artifacts** — compiled binary output (`zweq`, `zweq-admin`). |
| `.zig-cache/` | **Build artifacts** — Zig build cache. |

## Top-level files

| Path | What it is |
| --- | --- |
| `build.zig` / `build.zig.zon` | Zig build script + dependency manifest (path → git tag pins). |
| `db_link.zig` | Shared DB driver link helpers (build-scripts only, not runtime). |
| `dev.md` | Original design / rewrite plan (微擎 → Zig), kept at root for its internal references. See `docs/` for canonical docs. |
| `CLAUDE.md` | Agent working notes / repo conventions. (Git-ignored.) |
| `README.md` / `README.zh-CN.md` | English and Chinese project overviews + quick start (cross-linked). |
| `CHANGELOG.md` | Release history. |
| `Dockerfile` / `docker-compose.yml` | Container build (multi-stage node → zig → debian) and a Postgres compose file. |
| `LICENSE`, `SECURITY.md`, `CODE_OF_CONDUCT.md`, `CONTRIBUTING.md` | Standard repo docs. |
| `zweq.db`, `zweq.db-shm`, `zweq.db-wal` | **Runtime data** — local SQLite database + WAL/SHM sidecars (git-ignored). |

> **Ignored, not shipped:** `_dev/`, `_ref/`, `zig-pkg/`, `zig-out/`, `.zig-cache/`,
> `*.db*`, `uploads/`, `CLAUDE.md` and `dev.md` are git-ignored — they are
> inputs, build artifacts, scaffolds or runtime data, not source to commit.
