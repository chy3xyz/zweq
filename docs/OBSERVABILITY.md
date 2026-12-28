# zweq 可观测性与最小告警

> `/metrics` 暴露的指标已足够支撑最小告警面。本文给出 5 条 Prometheus
> 表达式与处置建议，覆盖「进程活着 / 请求健康 / 延迟 / 数据库 / 后台任务」
> 五个维度。指标名以 `zweq_` 前缀为准，直接照抄即可；连接池另有一段
> zent 指标桥导出的 `zent_pool_*`（借出等待直方图 / 错误分类计数），
> 是 `zweq_db_pool_*` 快照的补充而非替代。

抓取配置建议：`/metrics` 默认公开，生产用 `ZWEQ_METRICS_ALLOW_IPS` 限制到
监控网段；Prometheus 侧给 zweq 实例配一个 job（下文记为 `job="zweq"`）。

## 指标速览

| 指标 | 类型 | 含义 |
| --- | --- | --- |
| `zweq_http_requests_total` | counter | 请求总数 |
| `zweq_http_requests_5xx{class="5xx"}` | counter 语义 | 5xx 累计数（2xx/3xx/4xx 同族） |
| `zweq_http_request_duration_seconds_bucket{le=...}` | histogram | 请求耗时直方图（桶：0.005–10s） |
| `zweq_http_request_duration_seconds_sum` / `_count` | histogram | 耗时总和 / 样本数 |
| `zweq_db_pool_waiters` | gauge | 等连接的阻塞 Borrower 数 |
| `zweq_db_pool_exhausted_total` | counter | 连接池耗尽放弃数 |
| `zent_pool_in_use{pool=...}` / `zent_pool_available{pool=...}` | gauge | zent 池在用 / 空闲连接数（`pool` 标签为驱动名 `sqlite` / `postgres`） |
| `zent_pool_waiters{pool=...}` | gauge | 阻塞在池条件变量上的 Borrower 数 |
| `zent_pool_oldest_borrow_ms{pool=...}` | gauge | 最久未归还的借出时长（只涨不落 = 有连接借出没还） |
| `zent_pool_borrow_total` / `zent_pool_release_total` / `zent_pool_wait_total` | counter | 借出 / 归还 / 进入排队累计 |
| `zent_pool_error_total{kind="exhausted"|"wait_timeout"|"other"}` | counter | 借出失败分类累计 |
| `zent_pool_borrow_wait_ms_bucket{le=...}` / `_sum` / `_count` | histogram | 借出等待耗时（桶：5ms–5s） |
| `zweq_tasks_failed_total` | counter 语义 | 后台任务失败累计（处理成功为 `zweq_tasks_processed_total`） |
| `zweq_rate_limit_rejections_total` | counter | 限流 429 拒绝累计（含 fail-closed 后端故障拒绝） |
| `zweq_rate_limit_backend_errors_total{policy="open\|closed"}` | counter | 限流后端内部错误（Redis 不可达 / registry OOM）按策略分桶：`open`=fail-open 放行（请求仍成功但限流暂时失效，**无 429**）；`closed`=fail-closed 拒绝（同时计入 `rejections_total`）。app proxy 的 per-IP 限流 fail-open 也计入 `open` |
| `zweq_db_errors_total{class="capacity|transient|constraint|statement|client|bug"}` | counter | DB 错误按 zent 六分类累计（handler 兜底 + 上抛闸门两条路径） |
| `zweq_storage_errors_total{op="upload"}` | counter | 上传落盘失败（磁盘满 / 只读 / 无权限等）→ 503 + `Retry-After: 1`；**不计入 `zweq_db_errors_total{class="bug"}`** |
| `zweq_wechat_errors_total{class="transport|http_status|decode|api|other"}` | counter | 微信外呼失败分类：transport（超时/拒连/读失败 → 503 + `Retry-After: 1`）、http_status（上游非 2xx → 502）、decode（响应非 JSON/缺字段 → 502）、api（errcode≠0 → 502）、other（其余 → 502）；**不计入 `zweq_db_errors_total{class="bug"}`** |
| `zweq_app_proxy_requests_total` | counter | App 反向代理成功转发到 sidecar 的请求数 |
| `zweq_app_proxy_blocked_total` | counter | App 代理被闸门拦下（402 未订阅 / 403 无 apps:use / 429 限流） |
| `zweq_app_proxy_upstream_errors_total` | counter | App 代理上游不可达（502） |
| `zweq_uptime_seconds` | gauge | 进程运行时长 |

注：`up` 不是应用导出的，是 Prometheus 抓取健康状态自带的指标。

## 最小告警集（5 条）

### 1. 实例存活

```promql
up{job="zweq"} == 0
```

**处置**：进程/容器挂了或主机网络不通。先看 `zweq_uptime_seconds`（刚重启
说明是崩溃后被拉活，去日志找 panic）与最近部署记录；持续挂则检查主机
资源（内存 OOM、磁盘满）与编排层事件。

### 2. 5xx 比例突增

```promql
sum(increase(zweq_http_requests_5xx[5m])) / sum(increase(zweq_http_requests_total[5m])) > 0.05
```

**处置**：5 分钟内 5xx 占比超 5%。按 `class` 标签拆 4xx/5xx 排除客户端
因素；翻服务日志中的 panic/`error` 段，重点看最近变更的模块与上游
（数据库、微信 API、AI provider）依赖是否抖动。

### 3. P95 延迟劣化

```promql
histogram_quantile(0.95, sum(rate(zweq_http_request_duration_seconds_bucket[5m])) by (le)) > 0.5
```

**处置**：P95 超 500ms（阈值按业务调整）。先用同一表达式按实例拆分定位
慢节点；结合 `zweq_db_pool_waiters`（慢查询拖住连接）与 `zweq_http_request_duration_seconds_max`
（偶发尖刺还是整体劣化）判断方向。

### 4. 数据库连接池告急

```promql
zweq_db_pool_waiters > 0
```

**处置**：已有请求在排队等连接，是池耗尽的前兆。查慢查询/长事务
（Postgres `pg_stat_activity`），确认是否有热点接口放大借用；短期可重启
实例止血，中期调大池上限或优化 SQL。`zweq_db_pool_exhausted_total`
持续增长说明已有请求因超时拿不到连接而失败，优先级更高。

定位时用 zent 池指标桥补一刀：`histogram_quantile(0.95, sum(rate(zent_pool_borrow_wait_ms_bucket[5m])) by (le, pool))`
看排队等待的 P95（是「池太小」还是「单条 SQL 太慢」），`zent_pool_error_total{kind="wait_timeout"}`
区分「等到超时」与 `kind="exhausted"` 的「池根本没位置」，`zent_pool_oldest_borrow_ms`
持续增长则指向借出未归还（事务没提交 / 请求超时后连接被漏还）。

止血与调参走 `ZENT_POOL_*` 环境变量（`ZENT_POOL_MAX` / `ZENT_POOL_MAX_WAIT_MS` /
`ZENT_POOL_HEALTH_CHECK_ON_BORROW` 等，键名与 zent / zmodu 对齐，完整表见 README）；
**池尺寸只在启动期读一次**，改完要重启。慢查询（≥200ms）另有 `[db] 慢查询 …ms: <SQL>`
的 warn 日志可直接对着查。

补充（zent 1.0.0 公平队列后）：高并发下等待比例会显著上升——实测 SQLite 64/128 并发 `zent_pool_wait_total ÷ zent_pool_borrow_total` 从 12.5% 升到 34.5%（平均等待 45 → 16.6ms），换来 p99 降 4–6 倍。可加一条「池等待比例」看板：`sum(rate(zent_pool_wait_total[5m])) / sum(rate(zent_pool_borrow_total[5m]))`，> 0.3 持续 10 分钟 → 调大 `ZENT_POOL_MAX`（实测 128 并发 `ZENT_POOL_MAX=32` 可把吞吐从 −13~−18% 拉回基线）；不要据此判回归。

### 5. 后台任务失败

```promql
increase(zweq_tasks_failed_total[10m]) > 0
```

**处置**：任务分发器在 10 分钟内有失败任务（重试后仍失败的计入）。按任务
日志定位失败类型：数据库约束/外呼失败/超时分别走不同修复路径；若同时
观察到 `zweq_rate_limit_rejections_total` 上涨，先排除上游被限流导致的
连带失败。

### 6. 限流后端降级（Redis 不可达）

```promql
increase(zweq_rate_limit_backend_errors_total{policy="open"}[5m]) > 0
```

**处置**：`policy="open"` 增长表示 Redis 挂了但业务路由（shop/apps/fan）按 fail-open
**继续放行且限流暂时失效**——不会产生 429，只能靠这个 counter 或日志
`[rate_limit] … 按 fail-open 策略放行`（含 `rule=app-proxy`）发现。`policy="closed"`
是认证入口 fail-closed 的 429（同时 `rejections_total` 增长）。Redis 重启后客户端
自动重连自愈；已由 `scripts/chaos_test.py --mode redis` 门禁覆盖。

### 7. 上传存储写入失败（磁盘满 / 只读）

```promql
increase(zweq_storage_errors_total{op="upload"}[5m]) > 0
```

**处置**：上传落盘失败（`AccessDenied` / `NoSpaceLeft` / `ReadOnlyFileSystem` / `NoDevice` / `FileTooBig` …）
现在归**容量类 503 + `Retry-After: 1`**（此前被 `sendDbError` 归成 500 且计入 DB `bug` 分类）；
日志 `[file] POST /api/v1/files 存储写入失败: <err> → 503`。检查磁盘占用/挂载权限；恢复可写后
下一次上传即成功（已由 `scripts/chaos_test.py --mode disk` 门禁覆盖）。

## 访问日志开关（v0.8.13 起默认关闭）

`ZWEQ_REQUEST_LOG=1` 恢复逐请求结构化 JSON 行（默认关——热路径成本，实测占吞吐 8–12×）；`X-Request-Id` 响应头与 `request_id` attr 不受影响（轻量模式仍 mint）。`ZWEQ_ACCESS_LOG=1` 恢复 zigmodu 4096 条环形内存访问日志（默认关，无读者）。见 LOAD_BASELINE「2026-12-28（热路径优化）」。

## 追踪（opt-in）

配 `ZWEQ_OTLP_ENDPOINT`（如 `http://collector:4318/v1/traces`）后，每个请求建一个
span：响应头带 `x-trace-id`（可与日志、前端报错对齐）与 W3C `traceparent`；span 攒批由
**主循环**按 `ZWEQ_TRACE_FLUSH_SECONDS`（默认 10s）导出，不在请求路径上发网络请求；
未配 endpoint 时中间件直通、零开销。队列有界（1024），满了丢新的并计数。

zmodu 0.43.17 之后（此前 #26 报的缺口已全部补齐）：

| 能力 | 说明 |
| --- | --- |
| span 属性 | `http.request.method` / `http.route` / `http.response.status_code`；span 名仍是 `"{METHOD} {路由模板}"`（低基数） |
| span 类型 | `server`（OTLP `kind`），导出器按真实 kind 序列化 |
| 状态 | 5xx 与处理器抛错 → `status=ERROR`（带 `status.message`，错误名）；其余 `OK` |
| 墙钟时间戳 | `startTimeUnixNano` / `endTimeUnixNano` 走 Unix 纪元，collector 侧可直接排序/按时间检索 |
| 续跑 | 入站 `traceparent`（或旧式 `x-trace-id` + `x-span-id`）→ 共享 trace id、接远程父 span；采样位随之继承 |
| 采样 | 根 span 按 `ZWEQ_OTLP_SAMPLE_RATIO`（0..1，默认 1.0）掷硬币；未采样 span 只保留本地耗时、不导出 |
| resource | `service.name` / `service.version`（`ZWEQ_OTLP_SERVICE_VERSION`）/ `deployment.environment`（`ZWEQ_OTLP_DEPLOYMENT_ENV`） |
| 鉴权导出 | `ZWEQ_OTLP_HEADERS="Authorization=Bearer …"` → collector 请求头（Grafana Cloud / API key） |

注意：`deployment.environment` **不会**自动取 `ZWEQ_ENV`——开发机连同一个 collector
时，自动填值会把 dev 实例混进生产面板。

## 附：DB 错误分类怎么看

`zweq_db_errors_total{class=…}` 按 zent 0.99.4 的**六分类**计数（handler 兜底与上抛
闸门两条路径都算）：

- `capacity`（→ **503**，带 `Retry-After: 1`）：连接不可用 / 池满 / 池等待超时 / OOM /
  查询超时。持续增长先看池指标（`zent_pool_waiters` / `zent_pool_error_total{kind=…}`），
  再看数据库侧。
- `transient`（→ **409**）：死锁 / 串行化冲突 / 锁超时 / 乐观锁——请求输了一场竞态，
  客户端重试即可；持续增长说明有热点行或长事务。
- `constraint`（→ **4xx**）：约束冲突（唯一键 409 / 外键 400 / 非空 400）——调用方改得
  了，改了再来。
- `statement`（→ **500**）：语法 / 缺列 / 绑定数不符（`ExecFailed` / `QueryFailed` /
  `ParamCountMismatch`）——我们自己的 SQL 写错或 schema 漂移，不能伪装成「用户传错」。
- `client`（→ **404**）：查不到（`NotFound`），其余 400。
- `bug`（→ **500**）：预编译 / 协议 / 驱动缺陷与**未知错误**。**任何增长都要查。**

## 备注

- 直方图桶覆盖 0.005s–10s；超过 10s 的请求只体现在 `le="+Inf"` 桶与
  `_count` 的差值里，慢任务请结合任务日志看。
- `zweq_tasks_*` 两个指标仅在任务分发器绑定时导出（正常启动都会绑定）。
- 告警阈值是最小可用的起点，上线后按一周基线再收紧。
