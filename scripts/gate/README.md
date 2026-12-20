# scripts/gate — sourced fragments of `scripts/check_app_platform.sh`

`../check_app_platform.sh` is the only entrypoint. It sets up the shared
globals and helpers (`PORT`, `SIDE`, `TMP`, `DB`, `BASE`, `AUTH`, `TOKEN`,
`fail`, `cleanup()`, `ok()`, `bad()`, `code()`, ...), sources the numbered
fragments below in filename order in the SAME shell (no subshells), and then
runs the shutdown/leak gate and exits with `$fail`.

| Fragment | Covers |
| --- | --- |
| `01_register_preflight.sh` | register app, manifest.permissions → RBAC, preflight |
| `02_supervisor_lifecycle.sh` | supervisor start / kill -9 restart / healthz 500 restart / stop |
| `03_config_health_plans.sh` | config settings whitelist, health probe, initial plan |
| `04_proxy_subscription.sh` | proxy 402, nav, 401, trial, cancel, subscribe |
| `05_events_online_orders.sh` | manifest.events, online subscription v3, order cancel |
| `06_builtin_apps_module_gate.sh` | builtin App subscription gate, module gate, shop submodule gate |
| `07_disable_delete_install_pkg.sh` | disable → delete cleanup, zip package install |
| `08_package_upgrade_delete.sh` | package upgrade (new migrations only), DELETE install dir + AppMigration |
| `09_market.sh` | app market search/rating/installs, one-click install, review |
| `10_app_modules.sh` | App modules list/toggle/proxy gate, webview_url, plan.modules, reconcile |
| `11_hello_legacy_alias.sh` | apps/hello sample install → greet module, G4 legacy_prefix alias |
| `12_bridge.sh` | G2 App Bridge: manifest.bridge whitelist + sidecar→host HMAC |
| `13_bridge_v2.sh` | G2 App Bridge v2: user.get / member.fan / task.enqueue |
| `14_bridge_v3.sh` | G2 App Bridge v3 read-only capabilities + cursor paging |
| `15_bridge_installation_token.sh` | G2 App Bridge installation token (ZWEQ_APP_TOKEN) |
| `16_outbox_lifecycle_events.sh` | outbox admin/replay API + App lifecycle events |
| `17_bridge_batch_idempotency.sh` | G2 App Bridge bridge.batch + Idempotency-Key |
| `18_builtin_shop_round2.sh` | builtin shop cancel/resubscribe, plan.modules, unified app-module toggle |

Rules:

- Do not run a fragment directly and do not use subshells — the fragments share
  the entrypoint's globals, helper functions, temp dir and trap.
- Do not reorder fragments; keep the `NN_<name>.sh` two-digit prefix. The entry
  sources them with a sorted `[0-9][0-9]_*.sh` glob.
- To add a block, add the next numbered file; no entrypoint change is needed.
- Every file must pass `bash -n <file>` (bash only checks its first file argument):
  `for f in scripts/check_app_platform.sh scripts/gate/*.sh; do bash -n "$f" || exit 1; done`.
