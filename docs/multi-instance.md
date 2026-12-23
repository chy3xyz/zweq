# 多实例部署边界

zweq 可以水平扩到多个实例（同一个库、同一份配置），但**不是所有状态都是共享的**。
这份文档把「多实例安全」和「每实例各算各的」分开列清楚，以及后者的处置建议。

## 多实例安全（状态在库里）

| 能力 | 机制 | 证据 |
| --- | --- | --- |
| 业务数据 / 订单 / 库存 | 单库事务 + 条件更新（`stock >= ?` 守卫） | shop 单测「atomic stock + dedup」「stock rollback」 |
| 后台任务队列 | DB 队列 + 认领 fencing token（迟到的 `markDone` 被拒不写穿） | `task fencing` 单测 |
| 定时任务（cron job） | `cron_locks` 表租约（可续租，crash 后过期由他副本接管） | 「两副本抢同一把锁只有一个成功」「两副本同 tick 只有一副本执行」 |
| 认证 / RBAC / 租户 | 库表 + JWT（无服务端会话） | 认证与 RBAC 单测 |
| 审计日志 | 库表 | audit 单测 |
| 自提核销防暴力 | `shop_pickup_guard` 表（UNIQUE order_id；先 UPDATE 原子自增、未命中再 INSERT，达阈值进冷却并清零，核销成功删行） | shop_ops_test「pickup brute-force guard」+ store 级语义单测 |

## 每实例各算各的（进程内状态）

| 状态 | 现状 | 多实例下的表现 | 建议 |
| --- | --- | --- | --- |
| 应用缓存 | `services/cache.zig` 进程内 LRU + TTL | 各实例各一份：命中率下降；短 TTL 内可能读到彼此的旧值 | 接受（缓存都是可重建的短 TTL 数据）；要强一致就别缓存 |
| 限流 | 默认进程内令牌桶；`ZWEQ_REDIS_ENABLE=true` 切分布式固定窗口 | 不开 Redis 时每实例各限各的，实际阈值 = 实例数 × 阈值 | **多实例务必开 Redis**；客户端支持 `ZWEQ_REDIS_USERNAME/PASSWORD/DB`（zmodu 0.43.17 起，AUTH + SELECT），但只按**字面 IP** 拨号、不做 DNS。自动化证据：`scripts/check_distributed_ratelimit.py`（2 实例共享 Redis：10×A+10×B 均 401，第 21/22 次打 A/B 都 429） |
| 微信 `access_token` | `zwechat.cache.Memory` 进程内 | 每实例各取一次 token（微信侧有频率限制，实例数不多时无碍） | 实例数 > 3 时考虑共享 token 缓存（Redis） |
| `/metrics` 全部计数器 | 进程级原子（请求数、任务、限流拒绝、DB 错误分类、连接池） | 各实例各计各的 | Prometheus 侧用 `sum()` 聚合（代码注释已按此口径写） |
| 追踪 span 缓冲 | 进程内攒批，各自 flush 到 collector | 每实例各导出各的 | 正常形态；trace id 在响应头 `x-trace-id` 里，跨实例可关联 |

## Redis 故障语义（限流后端）

`ZWEQ_REDIS_ENABLE=true` 时限流固定窗口在 Redis；故障行为按入口分级（`src/wiring_http.zig` 的 `on_internal_error`），
已由 `python3 scripts/chaos_test.py --mode redis` 固化（运行中杀 `redis-server` 再拉起；本机 redis 8.12.2 实测）：

| 路径 | 策略 | Redis 故障期实测 | 日志 |
| --- | --- | --- | --- |
| 认证入口（auth `per-ip` 20/60s） | **fail-closed** | 429 `Too Many Requests`（`rate_limit_rejections_total` +1/次），不是 500 | `[rate_limit] redis 错误，按 fail-closed 策略拒绝: rule=per-ip`（err） |
| 业务入口（shop `per-ip` 30/60s、apps/app-proxy `per-ip` 120/60s） | **fail-open** | 照常放行（订阅命中时 200） | `[rate_limit] redis 错误，按 fail-open 策略放行: rule=per-ip` / `rule=app-proxy`（warn；app-proxy 原为静默放行，2026-12-23 起同体例） |
| C 端经济端点（fan `per-openid` 120/60s） | **fail-open** | 照常放行；异常的限流 key 由后端事务/库存兜底 | 同上 warn |

- 全程**无 5xx**、`zweq_db_errors_total{class="bug"}` 不涨；健康检查 200。
- **指标**：`zweq_rate_limit_backend_errors_total{policy="open"|"closed"}` 按策略分桶累计（fail-open 不产生 429，必须靠这个 counter 告警；见 [OBSERVABILITY.md](OBSERVABILITY.md) §6）。
- **自愈**：Redis 重启后无需重启 zweq——客户端池化连接在出错时 `evictStream`，下一次请求重新拨号（实测重启后 shop 5/5=200、登录 2/2=200）。
- **启动时 Redis 不可达**（`ZWEQ_REDIS_ENABLE=1` 且端口错/服务未起）：进程 **fail-fast 退出（exit 1）**，不带着“看似启用、实际全量放行”的状态上线；部署时用健康检查/重启策略等待 Redis。
- 限流键为固定窗口，TTL = 窗口秒数（如 60s）；故障期被 fail-open 放过的请求不会计入窗口。
## 已知的待办

1. ~~**Redis 客户端补密码 / DB 选择**~~：已解决——zmodu 0.43.17 起 `connect` 与每次池化拨号
   都发 `AUTH`（可选 ACL 用户名）+`SELECT`（[#25](https://github.com/chy3xyz/zmodu/issues/25)
   已关）。本仓接线 `ZWEQ_REDIS_USERNAME` / `ZWEQ_REDIS_PASSWORD` / `ZWEQ_REDIS_DB`。
   仍存在的边界：客户端按**字面 IP** 拨号、不做 DNS；`rediss://`（TLS）在客户端支持前
   fail-closed（`RedisTlsNotSupported`）。
2. **缓存外置**（可选）：只有在缓存内容需要跨实例一致时才有必要（例如把「配置 / 字典」类
   读多写少的数据放 Redis）。

> 自提核销防暴力原先是进程内 `PickupGuard`（多实例下防护按实例数被稀释），现已落库
> （`shop_pickup_guard`），从「每实例各算各的」移到上表的「多实例安全」。

## 部署自检清单

- [ ] `ZWEQ_REDIS_ENABLE=true` 且 `ZWEQ_REDIS_HOST/PORT` 指向共享 Redis（多实例限流）
- [ ] `instances × ZENT_POOL_MAX`（默认 8）≤ 数据库 `max_connections` 的一半
- [ ] Prometheus 查询对进程级计数器加 `sum()`
- [ ] 追踪：每个实例都配 `ZWEQ_OTLP_ENDPOINT`（各导出各的即可）
- [ ] 优雅停机：`SIGTERM` → 在途请求排空 → 任务认领由 fencing/租约兜底
