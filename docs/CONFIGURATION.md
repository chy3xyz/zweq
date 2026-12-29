# Configuration reference

This page is the full reference. The README shows only the commonly used variables.

All settings are environment variables with the `ZWEQ_` prefix
(defaults live in [`../src/config.zig`](../src/config.zig)).

| Variable | Default | Description |
| --- | --- | --- |
| `ZWEQ_HTTP_PORT` | `8000` | HTTP listen port |
| `ZWEQ_DB_DRIVER` | `sqlite` | `sqlite` or `postgres` |
| `ZWEQ_SQLITE_PATH` | `zweq.db` | SQLite file path |
| `ZWEQ_PG_CONNINFO` | localhost:5432 | PostgreSQL connection string |
| `ZWEQ_JWT_SECRET` | dev default | HMAC key for JWT (must override in production) |
| `ZWEQ_STATIC_DIR` | `web/dist` | SPA static directory served by the binary |
| `ZWEQ_CORS_ORIGINS` | `*` | Comma-separated allow-list (`*` dev only) |
| `ZWEQ_SMTP_*` | _(empty)_ | SMTP for verification / reset mail (console sink in dev) |
| `ZWEQ_UPLOAD_DIR` | `uploads` | Local uploads directory |
| `ZWEQ_WECHAT_API_BASE` | `https://api.weixin.qq.com` | WeChat API base URL; set to a local mock (e.g. `http://127.0.0.1:9000`) for `--mode wechat` chaos / fault-injection tests |
| `ZWEQ_REQUEST_LOG` | `false` | Emit per-request structured JSON access line at info level (hot path; off by default since v0.8.13). Without it, `request_id` / `X-Request-Id` still work but no JSON line is printed |
| `ZWEQ_ACCESS_LOG` | `false` | Enable zigmodu's 4096-entry in-memory ring access logger (per-request mutex + 5 dupes; off by default — no reader in zweq) |
| `ZWEQ_USER_CACHE` | `true` | 5s TTL per-user cache of `{token_version, name}` for tokenVersionGuard (hit avoids `getUserById`); invalidated synchronously on password change / profile update / delete. Set `0` for strict cross-instance revocation |
| `ZWEQ_AI_KEY_SECRET` | _(empty)_ | Master key encrypting stored AI provider keys |
| `ZWEQ_AI_DAILY_RUN_LIMIT` | `100` | Rolling 24h agent runs per user |
| `ZWEQ_AUDIT_RETENTION_DAYS` | `90` | Audit-log retention window |
| `ZWEQ_METRICS_ALLOW_IPS` | _(empty)_ | IP allow-list for `/metrics` (empty = all) |
| `ZWEQ_OTLP_ENDPOINT` | _(empty)_ | OTLP tracing endpoint; empty disables request tracing (e.g. `http://collector:4318/v1/traces`) |
| `ZWEQ_OTLP_SERVICE_NAME` | `zweq` | OTLP `service.name` |
| `ZWEQ_OTLP_SERVICE_VERSION` | _(empty)_ | OTLP `service.version` (empty = omitted) |
| `ZWEQ_OTLP_DEPLOYMENT_ENV` | _(empty)_ | OTLP `deployment.environment` (empty = omitted; **not** derived from `ZWEQ_ENV`) |
| `ZWEQ_OTLP_HEADERS` | _(empty)_ | Collector auth headers, `k=v,k2=v2` (Grafana Cloud / API key) |
| `ZWEQ_OTLP_SAMPLE_RATIO` | `1` | Root-span sample ratio 0..1; children inherit inbound `traceparent` flags |
| `ZWEQ_TRACE_FLUSH_SECONDS` | `10` | Span batch flush interval in seconds (flushed from the main loop, never on the request path) |
| `ZWEQ_REDIS_ENABLE` | `false` | Switches rate limiting to a distributed fixed window (shared across instances) |
| `ZWEQ_REDIS_HOST` | `localhost` | Redis host (the client dials a **literal IP**, no DNS — use `127.0.0.1`) |
| `ZWEQ_REDIS_PORT` | `6379` | Redis port |
| `ZWEQ_REDIS_USERNAME` | _(empty)_ | Redis 6+ ACL username; empty = single-arg `AUTH <password>` |
| `ZWEQ_REDIS_PASSWORD` | _(empty)_ | `requirepass` / ACL password; empty = no auth |
| `ZWEQ_REDIS_DB` | `0` | Logical DB; non-zero `SELECT`s after `AUTH` on every new connection |

Connection-pool knobs follow zent's consumer env convention (**not** the `ZWEQ_`
prefix — the key names stay aligned with zent / zmodu so no third dialect appears);
parsing lives in `PoolEnv` in [`../src/db.zig`](../src/db.zig). Unset = zent
`productionRecommended()` preset plus this repo's sizing (sqlite 1/8, pg 2/8).

| Variable | Default | Description |
| --- | --- | --- |
| `ZENT_POOL_PRESET` | `production` | `production`/`prod` uses the production preset; an explicit `default` falls back to non-blocking defaults (fail fast, no queue) |
| `ZENT_POOL_MIN` / `ZENT_POOL_MAX` | sqlite 1/8, pg 2/8 | Pool size (`ZENT_POOL_MAX` falls back to `DB_MAX_OPEN`; `:memory:` is pinned to 1/1) |
| `ZENT_POOL_MAX_WAIT_MS` | `2000` | Ceiling on one borrow's wait when saturated (0 = fail fast with `PoolExhausted`) |
| `ZENT_POOL_HEALTH_CHECK_ON_BORROW` | `true` | Ping before handing out a connection (measure on a remote DB first; short alias `ZENT_POOL_HEALTH_CHECK`) |
| `ZENT_POOL_HEALTH_CHECK_INTERVAL_MS` | `0`（`ZENT_POOL_PRESET=production` 时 `5000`） | zent 1.1: 同一连接在 N ms 内重复借出时跳过 ping（`Options.health_check_interval_ms`）；0 = 每次 borrow 都 ping |
| `ZENT_POOL_MAX_IDLE_SECS` / `ZENT_POOL_MAX_LIFETIME_SECS` | `300` / `3600` | Idle / lifetime caps (the main loop pings idle connections and reaps past the idle cap once a minute) |
| `ZENT_POOL_QUERY_TIMEOUT_MS` | _(empty)_ | Fallback per-query timeout when the caller carries no deadline |
| `ZENT_POOL_STATEMENT_CACHE` | `true` | zent 0.99.5 的 prepared statement 缓存（新默认 `true`）。HeliosDB Nano 等 PG-wire 服务器不支持 `DEALLOCATE` → 设 `false` |

Pool size is read once at startup and is **not hot-reloadable** (zent: mutating a live
pool's fields is not a supported resize) — restart to change it. Slow queries (≥200 ms)
are logged at `warn`; pool metrics such as the borrow-wait histogram are documented in
[`OBSERVABILITY.md`](OBSERVABILITY.md).

Before scaling out, read [multi-instance.md](multi-instance.md): which state lives in the
database (safe across instances) and which is per-process (cache / rate limiting / pickup
brute-force guard / WeChat token / metric counters), with the recommended handling.

WeChat Pay v3 and AI providers are configured in the admin UI (site settings), not env
vars — keys are stored encrypted or masked respectively.
