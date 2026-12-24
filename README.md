<div align="center">

# zweq

### A WeChat operations platform in a single Zig binary.

Official Accounts · Mini Programs · fans · keyword replies · materials · WeChat Pay v3 ·
e-commerce · marketing apps · AI assistant

**One 7.5 MB executable. No PHP. No Node at runtime. No web-server config.**

[![CI](https://img.shields.io/github/actions/workflow/status/chy3xyz/zweq/ci.yml?branch=main&label=CI)](https://github.com/chy3xyz/zweq/actions/workflows/ci.yml)
[![GitHub stars](https://img.shields.io/github/stars/chy3xyz/zweq?style=social)](https://github.com/chy3xyz/zweq/stargazers)
[![License](https://img.shields.io/github/license/chy3xyz/zweq)](LICENSE)
[![Zig](https://img.shields.io/badge/Zig-0.17.1-orange?logo=zig&logoColor=white)](https://ziglang.org)

**English** · [简体中文](README.zh-CN.md)

[Quick start](#quick-start) · [Features](#whats-inside) · [Architecture](#architecture) · [Performance](#performance) · [Documentation](#documentation)

</div>

---

zweq is a production-grade, multi-tenant **WeChat operations platform** written in Zig.
It replaces the classic Nginx + PHP-FPM + MySQL (WE ENGINE-style) stack with one
statically compiled binary that serves the JSON API, the SolidJS admin console,
WeChat callbacks and a durable background task queue.

## Why zweq

- 🪶 **One binary, the whole stack.** The Zig server serves the compiled SolidJS admin
  console, the API and the WeChat callbacks from one 7.5 MB executable — no PHP-FPM,
  no Node runtime, no web-server config.
- 💬 **WeChat-native, end to end.** Callback signature checks + AES safe mode, fan
  sync, keyword rules, materials, Official Account / Mini Program management and
  WeChat Pay **v3 JSAPI** (request signing + platform-certificate notify verification)
  are first-class.
- 🧬 **Schema as code.** 80+ tables are declared in Zig and migrate automatically at
  startup — SQLite for development, PostgreSQL for production, one env var to switch.
- 🏢 **Multi-tenant by design.** Physical `app_id` row isolation, tenant in the JWT
  `aud` claim, RBAC, per-account module bindings — built for SaaS from day one.
- 🧩 **An app platform built in.** 10 built-in Apps (shop, coupon, member card,
  seckill, lucky draw, check-in, vote, points, distribution, material) plus a runtime
  App layer: manifests, plans, subscriptions, reverse proxy, bridge, outbox.
- 🤖 **AI-native operations.** Keyword miss → LLM auto-reply; provider keys encrypted
  at rest; agentic chat with human approval for write tools; quotas and run audits.
- ⚡ **Fast and frugal.** ~9,000 rps on one 18-core box at 18–52 MB RSS, on SQLite or
  PostgreSQL. See [Performance](#performance).
- 🛡️ **Safe by default.** Password/JWT credential versioning, audit log, rate limits,
  SSRF checks, secret masking, IP-allowlisted `/metrics`, fail-closed production config.

> The same "multi-site WeChat operations" model as WE ENGINE — without the PHP stack
> to babysit.

## What's inside

### WeChat operations
- **Account management** — Official Account / Mini Program CRUD with masked secrets,
  per-account WeChat config (`appid` / `token` / `encoding_aes_key`) and verification state
- **Callback engine** — `GET/POST /wx/{token}` signature verification, `echostr`
  handshake, plain / AES message parsing, fan sync on follow / unfollow, keyword
  matching → passive text / news reply (AES-safe-mode responses included)
- **Keyword rules**, **fan management**, **materials** (rich-text news, image / voice /
  video with WeChat `media_id`) and an audited **message log**

### Commerce & payments
- **Wallets** — per-user balances with ledger-backed mutations
- **Recharge** — WeChat Pay v3 JSAPI unified order via the real `signer` header;
  idempotent credit on the verified notify
- **Withdrawals** — request / review flow, WeChat Pay v3 merchant transfer
- **Shop** — catalog, cart, addresses, orders, refunds, comments, favorites, pickup
  verification, balance plans, group buy and invite gifts
- **Marketing Apps** — coupon, member card, seckill, lucky draw, check-in, vote,
  points, distribution, material
- Configured in site settings (`mchid` / `appid` / `serial_no` / `private_key` /
  `notify_url`); missing config fails closed, mock mode for development

### Multi-tenancy & admin
- Physical `app_id` row isolation, tenant-aware JWT, cross-tenant filtering for admins
- **RBAC** (roles / permissions / user roles), **site settings**, **module registry**,
  **cloud marketplace** (license codes + package distribution)
- SolidJS admin console served by the same binary

### Platform backbone
- Auth: register / login / email verification / forgot-reset, PBKDF2-HMAC-SHA256
  (100k iterations), login rate limiting
- Durable background task queue with retry / backoff and a multi-worker dispatcher
- File uploads, notifications, email templates, audit log with retention
- Health probes, Prometheus `/metrics`, `x-trace-id` tracing (OTLP), graceful shutdown

### AI assistant
- OpenAI-compatible providers, API keys encrypted at rest
- Agent chat with history, a human-approval queue for write skills
- Auto-reply fallback to the LLM when keyword rules miss (`wechat_ai_auto_reply=1`)
- Run audit, Prometheus agent metrics, rolling 24h quota per user

### App platform (hot-pluggable)
- Register an App (slug / base_url / manifest) → plans → subscription (trial ·
  bookkeeping · WeChat Pay v3 JSAPI) → call it through `ANY /api/v1/apps/{slug}/x/{rest}`
  (402 when not subscribed, 403 when not in the plan's modules)
- Manifest-declared `menus` (sidebar, filtered by subscription + permission),
  `settings` (secret values masked), `events` (subscription / order events → durable outbox)
- Admin page `/apps`: register · plans · subscribe · config · runtime (start / stop /
  health) · logs; local sidecars need `ZWEQ_APPS_ALLOW_PRIVATE_BASE_URL=true`
- Details: [docs/APP_PLATFORM.md](docs/APP_PLATFORM.md)

### Tech stack

| Layer | Technology |
| --- | --- |
| Backend | [Zig](https://ziglang.org) 0.17.1 · [zmodu](https://github.com/chy3xyz/zmodu) (HTTP, security, task queue) · [zent](https://github.com/chy3xyz/zent) (ORM, schema-as-code, migrations) |
| WeChat SDK | [zwechat](https://github.com/chy3xyz/zwechat) (callbacks, AES, Pay v2/v3) |
| Frontend | [SolidJS](https://www.solidjs.com) · TypeScript · [Rsbuild](https://rsbuild.dev) · Tailwind CSS 4 · DaisyUI |
| Database | SQLite (default) ↔ PostgreSQL (one env var) |

## Architecture

```mermaid
flowchart TB
  admin["Admin console (SolidJS SPA)"] -->|"/api/v1 JSON"| api
  wx["WeChat / Mini Program"] -->|"/wx/{token} · Pay v3 notify"| api
  subgraph zweq["zweq — one Zig binary"]
    api["HTTP server + middleware — JWT · RBAC · subscription gate · module gate · rate limit"]
    api --> m["module APIs"]
    m --> s["services"]
    s --> p["zent persistence · schema-as-code"]
    t["task dispatcher — durable queue"]
    ai["AI assistant"]
  end
  p --> db[("SQLite (dev) · PostgreSQL (prod)")]
```

Every domain follows the same layout — `model` (schema) → `persistence` (queries) →
`service` (business logic) → `api` (HTTP handlers) → `module` (lifecycle & deps).
Platform modules live in `src/modules/`, the 10 built-in Apps in `src/apps/`.
Deep dive: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Quick start

### Option A — Docker Compose (recommended)

Brings up the app on PostgreSQL, a Postgres instance and the separate zweq-cloud
service (license / App market).

```bash
git clone https://github.com/chy3xyz/zweq.git && cd zweq

cat > .env <<EOF
ZWEQ_JWT_SECRET=$(openssl rand -hex 32)
ZWEQ_CORS_ORIGINS=http://localhost:8000
ZWEQ_CLOUD_ADMIN_TOKEN=$(openssl rand -hex 16)
EOF

docker compose up -d --build
docker compose exec zweq zweq-admin create-admin --email admin@example.com --password 'change-me-now' --name Boss
```

Open <http://localhost:8000> and sign in.

### Option B — from source

Requirements: [Zig 0.17.1](https://ziglang.org/download/) and Node.js 20+ (frontend only).
SQLite is linked in — no database install needed for development.

```bash
zig build
zig-out/bin/zweq-admin create-admin --email admin@example.com --password 'change-me-now' --name Boss
zig build run           # http://localhost:8000 with a local zweq.db (SQLite)

# admin UI: either build the SPA into web/dist,
cd web && npm install && npm run build
# or run the dev server: npm run dev → http://localhost:3001 (proxies /api to :8000)
```

## Performance

Measured on one 18-core Mac, ReleaseSmall build, localhost, `scripts/load_test.py --procs 4`
— `GET /api/v1/users` (auth + DB read), SQLite / PostgreSQL 18:

| Concurrency | SQLite rps (p99) | PostgreSQL rps (p99) |
| ---: | ---: | ---: |
| 8 | **9,247** (2.71 ms) | **8,051–8,883** (1.51–1.92 ms) |
| 32 | 8,378–8,710 (15–20 ms) | 8,055–8,461 (20 ms) |
| 128 | 8,383–8,766 (68–232 ms) | — |

- **~500 rps per core**, **18 MB idle RSS / 37–52 MB at 8k rps**
- `/health/live` also hits ~8.9k rps → the Python generator is the ceiling, not the DB
- Request-scoped DB lease: **~1 pool borrow per request** (was ~5)
- Capacity sizing (100k DAU), cloud cost and Zig vs PHP / Java: [docs/CAPACITY.md](docs/CAPACITY.md)

Reproduce:

```bash
zig build -Doptimize=ReleaseSmall --prefix /tmp/zweq-rel
python3 scripts/load_test.py --stages 8:10,32:10 --procs 4
```

## Documentation

| Document | What it answers |
| --- | --- |
| [ARCHITECTURE.md](docs/ARCHITECTURE.md) | module layout, boundaries, decisions |
| [APP_PLATFORM.md](docs/APP_PLATFORM.md) | App platform: descriptors, plans, subscription gate, bridge |
| [CAPACITY.md](docs/CAPACITY.md) | 100k DAU sizing, Alibaba Cloud cost, Zig vs PHP/Java |
| [LOAD_BASELINE.md](docs/LOAD_BASELINE.md) | throughput / latency baselines, chaos gates |
| [OBSERVABILITY.md](docs/OBSERVABILITY.md) | metrics, tracing, minimal alert set |
| [TESTING.md](docs/TESTING.md) | the gate matrix and how to run it |
| [START_NEW_PROJECT.md](docs/START_NEW_PROJECT.md) | fork checklist: rename, trim Apps, production env, deploy |
| [TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md) | common pitfalls (build, DB, tests, new App wiring) |
| [MODULITH.md](docs/MODULITH.md) | module → subdomain boundaries: zmodu native `Module.domains`, public surface, owns, verify |
| [CONFIGURATION.md](docs/CONFIGURATION.md) | every environment variable |
| [NEW_APP.md](docs/NEW_APP.md) | build a new built-in App (or use `scripts/new_app.py`) |
| [multi-instance.md](docs/multi-instance.md) | horizontal scaling: what is shared, what is per-process |
| [backup.md](docs/backup.md) | backup / restore |

## Testing

```bash
zig build test                          # 220 unit/integration tests, in-memory SQLite
./scripts/run_e2e.sh                    # real server + DB, admin & fan suites + leak gate
createdb zweq_e2e && \
  ZWEQ_E2E_PG_CONNINFO="host=127.0.0.1 port=5432 dbname=zweq_e2e" ./scripts/run_e2e.sh
cd web && npm run typecheck && npm run test -- --run && npm run build
```

Also: `scripts/check_app_platform.sh` (274-assertion App-platform gate),
`scripts/chaos_test.py --mode pool|pg` (fault injection), `python3 scripts/new_app.py --selftest`.
See [docs/TESTING.md](docs/TESTING.md) for what each gate catches.

## Deployment

- **Single artifact** — build the SPA, ship the Zig binary; it serves the UI, API and
  callbacks on one port. TLS terminates at a reverse proxy (Nginx / Caddy / LB).
- **PostgreSQL** — set `ZWEQ_DB_DRIVER=postgres` + `ZWEQ_PG_CONNINFO`; the schema
  migrates on startup. A `Dockerfile` and `docker-compose.yml` are included.
- **Secrets** — always override `ZWEQ_JWT_SECRET`; set `ZWEQ_AI_KEY_SECRET` before
  storing AI provider keys. Production (postgres or `ZWEQ_ENV=production`) refuses to
  start without explicit `ZWEQ_JWT_SECRET` and `ZWEQ_CORS_ORIGINS`.
- **WeChat Pay** — fill the v3 credentials in site settings; `prepay` becomes real
  JSAPI and `POST /api/v1/pay/v3/notify` handles verified callbacks.
- **Scaling out** — stateless instances + shared DB; enable Redis for distributed
  rate limits — see [docs/multi-instance.md](docs/multi-instance.md).

## Configuration

All settings are environment variables with the `ZWEQ_` prefix. Most-used ones:

| Variable | Default | Description |
| --- | --- | --- |
| `ZWEQ_HTTP_PORT` | `8000` | HTTP listen port |
| `ZWEQ_DB_DRIVER` | `sqlite` | `sqlite` or `postgres` |
| `ZWEQ_SQLITE_PATH` | `zweq.db` | SQLite file path |
| `ZWEQ_PG_CONNINFO` | localhost:5432 | PostgreSQL connection string |
| `ZWEQ_JWT_SECRET` | dev default | HMAC key for JWT (must override in production) |
| `ZWEQ_CORS_ORIGINS` | `*` | Comma-separated allow-list (`*` dev only) |
| `ZWEQ_STATIC_DIR` | `web/dist` | SPA static directory served by the binary |
| `ZWEQ_REDIS_ENABLE` | `false` | Distributed rate limiting across instances |
| `ZWEQ_AI_KEY_SECRET` | _(empty)_ | Master key encrypting stored AI provider keys |
| `ZWEQ_METRICS_ALLOW_IPS` | _(empty)_ | IP allow-list for `/metrics` (empty = all) |
| `ZWEQ_WECHAT_API_BASE` | `https://api.weixin.qq.com` | WeChat API base URL (local mock for `--mode wechat` chaos) |

Full list (including zent pool knobs and OTLP tracing):
[docs/CONFIGURATION.md](docs/CONFIGURATION.md).

## Contributing

Contributions are welcome — bug reports, docs, tests, new Apps. Read
[CONTRIBUTING.md](CONTRIBUTING.md) first, then open an issue or a PR.
Please follow the [Code of Conduct](CODE_OF_CONDUCT.md) and report vulnerabilities
through [SECURITY.md](SECURITY.md).

**If zweq is useful to you, ⭐ star the repo — it helps more WeChat operators find it.**

## License

[MIT](LICENSE) © zweq contributors
