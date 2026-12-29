//! Database store lifecycle: open driver (sqlite | postgres) → migrate
//! schema-as-code → make zent client. Driver choice is driven by config
//! at runtime so the same binary works against a local sqlite file or a
//! production Postgres instance.

const std = @import("std");
const zent = @import("zent");
const zigmodu = @import("zmodu");

pub const DriverKind = enum {
    sqlite,
    postgres,
};

/// 两个池类型提到文件级：测试与 `resolveTuning` 都要按泛型池取 `Options`。
pub const SqlitePool = zent.sql_pool.ConnPool(zent.sql_sqlite.SQLiteDriver);
pub const PgPool = zent.sql_pool.ConnPool(zent.sql_postgres.PostgresDriver);

/// zent 0.98+ 的池指标桥：借出等待直方图 / 借出·归还·等待·错误计数，
/// 渲染成 `zent_pool_*` Prometheus 文本（见 `writePoolPrometheus`）。
pub const PoolBridge = zent.sql_pool_metrics.Bridge;

/// zent 的错误分类（BEST_PRACTICES「From an error to a status code」）。
/// 0.99.3 起是**六类**：capacity / transient / constraint / statement / client / bug。
pub const ErrorClass = zent.sql_driver.Class;

/// 驱动 / 池错误归类：`.capacity`（连接不可用 / 池满 / 池等待超时 / OOM /
/// 查询超时 → 503 + 退避）、`.transient`（死锁 / 串行化冲突 / 锁超时 → 重试
/// 同样的活）、`.constraint`（唯一键 / 非空 / 外键 → 409 / 400）、`.statement`
/// （语法 / 缺列 / 绑定数不符 → **500**）、`.client`（NotFound → 404）、`.bug`
/// （预编译 / 协议 / 驱动缺陷与**未知错误** → 500）。直接转 zent 的
/// `driver.classify`，不自己枚举错误集（上游加成员时自动跟随）。
pub fn classifyDbError(err: anyerror) ErrorClass {
    return zent.sql_driver.classify(err);
}

/// 容量类错误：该回 503（负载均衡可摘流、客户端可退避重试），而不是 500。
pub fn isCapacityError(err: anyerror) bool {
    return httpClass(err) == .capacity;
}

// ── 「刚刚发生过容量故障」标记 ───────────────────────────────────
// 上游 zmodu 的权限加载器（jwtAuthFromCatalogWithPermissions）把 loader 的任何
// 失败都写成 500「Failed to load permissions」——容量类故障因此伪装成服务器缺陷，
// 客户端不会重试、告警指向我们。chaos gate 实测：池饥饿时约 4% 请求 500。
// 这里记一个时间戳，让 middleware/db_error.dbErrorGate 把这种「刚发生过容量故障
// 期间产生的 500」纠正成 503。
var last_capacity_ms = std.atomic.Value(i64).init(0);

pub fn noteCapacityFailure() void {
    last_capacity_ms.store(zigmodu.time.monotonicNowMilliseconds(), .monotonic);
}

/// 最近 window_ms 毫秒内是否发生过容量类故障（0 = 从未发生）。
pub fn recentCapacityFailure(window_ms: i64) bool {
    const last = last_capacity_ms.load(.monotonic);
    if (last == 0) return false;
    return zigmodu.time.monotonicNowMilliseconds() - last <= window_ms;
}

/// **生效分类**。
///
/// zent 0.99.5 (#12 follow-up) 起，连接丢失的错误（含 PGresult 没有
/// SQLSTATE 字段的 FATAL，如 "server closed the connection unexpectedly"）
/// 在 PQstatus 已为 CONNECTION_BAD 时一律归为 `ConnectionFailed` →
/// `.capacity` → 503；`.constraint` / `.statement` 也自 0.99.3 从 `.client`
/// 拆出（#11）。所以这里完全直通 `zent.sql_driver.classify`，不再折算——
/// `DriverFailed` 是「未分类的 remainder」→ `.bug`。保留函数名是为了
/// db_error / 测试的调用面稳定。
pub fn httpClass(err: anyerror) ErrorClass {
    return zent.sql_driver.classify(err);
}

/// 服务层抹错时的**保类**映射。原先各 service 一律 `catch |db_err| return db_mod.toServiceError(db_err)`，
/// 分类信息在进 handler 之前就没了——实测池饱和时 13/13 个请求落成 500 且计入
/// `bug`，503 / 409 / 4xx 全部失效。现在按生效分类压成 4 个应用层错误名，
/// 分类不丢，handler 侧的 `db_error.sendDbError` 照样能判。
pub const ServiceError = error{ ServiceUnavailable, Conflict, InvalidRequest, Unexpected };

pub fn toServiceError(err: anyerror) ServiceError {
    const mapped: ServiceError = switch (httpClass(err)) {
        .capacity => error.ServiceUnavailable,
        .transient => error.Conflict,
        // 约束冲突与查不到：调用方改得了（4xx 家族）。
        .constraint, .client => error.InvalidRequest,
        // 语句级失败与驱动缺陷 / 未知错误：500。
        .statement, .bug => error.Unexpected,
    };
    // 原始错误名在这里记一条 debug：映射后 handler 日志只剩应用层名字。
    std.log.debug("[db] {s} → {s}", .{ @errorName(err), @errorName(mapped) });
    return mapped;
}

/// 慢查询阈值（毫秒），取 zent BEST_PRACTICES §5f 示例值。0 = 关闭。
/// 命中时经 `Metrics.onSlowQuery` 打一条 warn（见 `onSlowQuery`）。
pub const slow_query_threshold_ms: u32 = 200;

// ── 池参数：env → ConnPool.Options ───────────────────────────────
// zent BEST_PRACTICES §5f「Consumer env 约定」：zent 自己**不读**环境变量，
// env → Options 是应用的职责；键名沿用上游约定（ZENT_POOL_*），免得
// zent / zmodu / zim 各造一套方言。解析直接复用 zmodu 的 `loadZentPool`
// （含 DB_MAX_OPEN / ZENT_POOL_HEALTH_CHECK 别名），本仓只决定「键没显式
// 设置时用什么默认」。
//
// **池尺寸不是热可更的**（§5f）：init 时按 max_connections 预留槽位、按
// min_connections 预热一次，之后改字段不是受支持的 resize——只读启动期 env，
// 要调就重启进程。

/// 显式设置的池 env 键（null = 没设，用本仓默认）。
pub const PoolEnv = struct {
    min_connections: ?usize = null,
    max_connections: ?usize = null,
    max_wait_ms: ?u32 = null,
    max_idle_secs: ?u32 = null,
    max_lifetime_secs: ?u32 = null,
    health_check_on_borrow: ?bool = null,
    /// `ZENT_POOL_HEALTH_CHECK_INTERVAL_MS`（zent 1.1 `Options.health_check_interval_ms`；
    /// 0 = 每次 borrow 都 ping）。`ZENT_POOL_PRESET=production` 时 zmodu 推荐 5000ms。
    health_check_interval_ms: ?u64 = null,
    query_timeout_ms: ?u32 = null,
    /// `ZENT_POOL_STATEMENT_CACHE`（默认 true，zent 0.99.5 新默认）。
    /// HeliosDB Nano 等 PG-wire 兼容服务器不支持 DEALLOCATE → 跑这类测试时设 false。
    statement_cache: ?bool = null,
    /// `ZENT_POOL_PRESET` 原文；null = 没设。
    preset: ?[]const u8 = null,

    pub fn fromEnv(env: *const std.process.Environ.Map) PoolEnv {
        const loaded = zigmodu.app_settings.loadZentPool(env);
        return .{
            .min_connections = if (env.get("ZENT_POOL_MIN") != null) loaded.min_connections else null,
            // ZENT_POOL_MAX 优先，缺省回落 DB_MAX_OPEN（zmodu 口径）。
            .max_connections = if (env.get("ZENT_POOL_MAX") != null or env.get("DB_MAX_OPEN") != null)
                loaded.max_connections
            else
                null,
            .max_wait_ms = if (env.get("ZENT_POOL_MAX_WAIT_MS") != null) loaded.max_wait_ms else null,
            .max_idle_secs = if (env.get("ZENT_POOL_MAX_IDLE_SECS") != null) loaded.max_idle_secs else null,
            .max_lifetime_secs = if (env.get("ZENT_POOL_MAX_LIFETIME_SECS") != null) loaded.max_lifetime_secs else null,
            // 规范键 ZENT_POOL_HEALTH_CHECK_ON_BORROW，短别名仍可读。
            .health_check_on_borrow = if (env.get("ZENT_POOL_HEALTH_CHECK_ON_BORROW") != null or
                env.get("ZENT_POOL_HEALTH_CHECK") != null)
                loaded.health_check_on_borrow
            else
                null,
            .query_timeout_ms = if (env.get("ZENT_POOL_QUERY_TIMEOUT_MS") != null) loaded.query_timeout_ms else null,
            .health_check_interval_ms = if (env.get("ZENT_POOL_HEALTH_CHECK_INTERVAL_MS") != null) loaded.health_check_interval_ms else null,
            .statement_cache = if (env.get("ZENT_POOL_STATEMENT_CACHE")) |v|
                !(std.mem.eql(u8, v, "0") or std.mem.eql(u8, v, "false") or std.mem.eql(u8, v, "off") or std.mem.eql(u8, v, "no"))
            else
                null,
            .preset = env.get("ZENT_POOL_PRESET"),
        };
    }

    /// 是否走 `productionRecommended()` 预设。
    /// 没设 `ZENT_POOL_PRESET` → **是**：zweq 是常驻请求服务，§5f 明说这类
    /// 应用几乎总要短排队而非 fail-fast；显式设成 production/prod → 是；
    /// 显式设成其它值（default/dev）→ 否，退回 zent 的非阻塞默认（测试 / CLI 口径）。
    pub fn production(self: PoolEnv) bool {
        const p = self.preset orelse return true;
        return std.mem.eql(u8, p, "production") or std.mem.eql(u8, p, "prod");
    }
};

/// 池参数定稿（显式 env > 本仓刻意钉死的尺寸 > 预设/默认）。
pub const PoolTuning = struct {
    min_connections: usize,
    max_connections: usize,
    max_wait_ms: u32,
    max_idle_secs: u32,
    max_lifetime_secs: u32,
    health_check_on_borrow: bool,
    query_timeout_ms: ?u32,
    /// zent 1.1: 同一连接在 N ms 内重复 borrow 时跳过 ping（0 = 每次 ping）。
    health_check_interval_ms: u64,
    slow_query_threshold_ms: u32,
    statement_cache: bool,
    production: bool,
    /// `:memory:` 库（每条连接是独立的库）——自维护必须跳过，见 `maintainPool`。
    in_memory: bool,
};

/// 解析出某个池最终用的参数。`Pool` 只用来取预设/默认的基准值
/// （两种池的 `Options` 字段一致）。池尺寸的默认**不取预设的 4/16**：
/// SQLite 写本就串行、多开连接只多占 fd；PG 侧 `instances × max_connections`
/// 要留在服务端 `max_connections` 以内（§5f），8 是本仓压过的吞吐档。
/// `:memory:` 是硬约束：每条连接是**独立**的库，env 也盖不掉。
pub fn resolveTuning(comptime Pool: type, kind: DriverKind, dsn: []const u8, env: PoolEnv) PoolTuning {
    const base: Pool.Options = if (env.production()) .productionRecommended() else .{};
    const in_memory = kind == .sqlite and std.mem.eql(u8, dsn, ":memory:");
    const def_min: usize = switch (kind) {
        .sqlite => 1,
        .postgres => 2,
    };
    var max_connections = env.max_connections orelse 8;
    var min_connections = env.min_connections orelse def_min;
    if (in_memory) {
        min_connections = 1;
        max_connections = 1;
    }
    // 池 init 断言 min ≥ 1 且 min ≤ max（zent sql/pool.zig）。
    max_connections = @max(1, max_connections);
    min_connections = std.math.clamp(min_connections, 1, max_connections);
    return .{
        .min_connections = min_connections,
        .max_connections = max_connections,
        .max_wait_ms = env.max_wait_ms orelse base.max_wait_ms,
        .max_idle_secs = env.max_idle_secs orelse base.max_idle_secs,
        .max_lifetime_secs = env.max_lifetime_secs orelse base.max_lifetime_secs,
        .health_check_on_borrow = env.health_check_on_borrow orelse base.health_check_on_borrow,
        .query_timeout_ms = env.query_timeout_ms,
        .health_check_interval_ms = env.health_check_interval_ms orelse (if (env.production()) 5_000 else 0),
        .slow_query_threshold_ms = slow_query_threshold_ms,
        .statement_cache = env.statement_cache orelse base.statement_cache,
        .production = env.production(),
        .in_memory = in_memory,
    };
}

/// 基准（预设或默认）+ 定稿参数 + 连接工厂/指标回调 → `Options`。
fn poolOptions(
    comptime Pool: type,
    tuning: PoolTuning,
    ctx: ?*anyopaque,
    connectCtx: anytype,
    metrics: Pool.Metrics,
) Pool.Options {
    const base: Pool.Options = if (tuning.production) .productionRecommended() else .{};
    return base.with(.{
        .min_connections = tuning.min_connections,
        .max_connections = tuning.max_connections,
        .max_wait_ms = tuning.max_wait_ms,
        .max_idle_secs = tuning.max_idle_secs,
        .max_lifetime_secs = tuning.max_lifetime_secs,
        .health_check_on_borrow = tuning.health_check_on_borrow,
        .health_check_interval_ms = tuning.health_check_interval_ms,
        .query_timeout_ms = tuning.query_timeout_ms,
        .slow_query_threshold_ms = tuning.slow_query_threshold_ms,
        .connect_ctx = ctx,
        .connectCtx = connectCtx,
        .metrics = metrics,
        // zent 0.99.5 起 reset_session_on_release 默认 true：每次 release 跑
        // pg_advisory_unlock_all / DISCARD TEMP / RESET ALL / SET client_encoding
        // 4 条语句。本仓用 asDriver() 每语句借还一次，且不依赖任何会话态
        //（唯一的会话级状态是迁移期的 pg_advisory_lock，我们在 release 前显式
        // unlock；statement_timeout 由驱动按连接跟踪）。为保住性能保留旧行为：
        // 关掉 reset；statement_cache 用新默认 true（prepared 缓存）。
        .reset_session_on_release = false,
        .statement_cache = tuning.statement_cache,
    });
}

/// 指标回调 = zent 池指标桥 + 慢查询日志。桥自己不带 `onSlowQuery`，
/// 在同一份 `Metrics` 上补一个（`context` 仍是桥，钩子不用它）。
fn poolMetrics(comptime Pool: type, bridge: *PoolBridge) Pool.Metrics {
    var m = bridge.metrics(Pool.Metrics);
    m.onSlowQuery = onSlowQuery;
    return m;
}

/// 慢查询钩子：在调用方线程、池锁外被调。只记 SQL 文本（参数不进日志），
/// 长 SQL 截断到 256 字节防刷屏。
fn onSlowQuery(_: ?*anyopaque, sql: []const u8, elapsed_ms: u64) void {
    const limit = 256;
    const shown = if (sql.len > limit) sql[0..limit] else sql;
    std.log.warn("[db] 慢查询 {d}ms: {s}{s}", .{ elapsed_ms, shown, if (sql.len > limit) "…" else "" });
}

/// zent ConnPool `stats()` 的驱动无关快照（sqlite / postgres 池字段一致）。
/// 单独定义而不直接暴露 ConnPool 的 Stats：StoreEnv 内部两个池类型是本
/// 文件私有别名，外部（/metrics 导出）只需字段值，不应感知泛型池类型。
pub const PoolStats = struct {
    total: usize,
    in_use: usize,
    available: usize,
    waiters: usize,
    exhausted_total: u64,
    closed: bool,
};

/// Accepted form: **a value** of either zent ConnPool's `Stats` struct
/// （`pool.stats()`，sqlite / postgres 池字段一致），按字段名投影。
fn fromPoolStats(s: anytype) PoolStats {
    return .{
        .total = s.total,
        .in_use = s.in_use,
        .available = s.available,
        .waiters = s.waiters,
        .exhausted_total = s.exhausted_total,
        .closed = s.closed,
    };
}

// ── 请求预算 → 存储层桥 ─────────────────────────────────────────
// zigmodu 每个请求由 connFiber 按 request_timeout_ms 在 ctx.deadline_ms
// 上武装绝对 deadline（CLOCK_MONOTONIC 毫秒）；zent 的 ExecutionContext
// 消费同一时钟的纳秒 deadline（sqlite busy_timeout + progress handler /
// postgres statement_timeout / 池等待 borrowCtx）。两边都读 POSIX
// CLOCK_MONOTONIC，毫秒 ×1e6 即纳秒 deadline。ctx = null 时 zent 行为
// 与改动前完全一致（beginTxCtx(ctx=null) 在 vtable 层就等价 beginTx）。
//
// 覆盖方式是 opt-in 的：只有显式把 ctx.deadline_ms 传下来的入口
//（事务入口 Budget 变体、列表查询）才带预算，其余调用零变化。

/// zigmodu 请求预算（deadline_ms，CLOCK_MONOTONIC）→ zent 执行上下文。
/// 预算为 null（request_timeout_ms=0 或未武装）时返回无界上下文。
pub fn execContext(deadline_ms: ?i64) zent.sql_driver.ExecutionContext {
    return .{ .deadline_ns = if (deadline_ms) |ms| ms * std.time.ns_per_ms else null };
}

/// 预算是否已耗尽（null 预算 = 无界，永不耗尽）。
pub fn budgetSpent(deadline_ms: ?i64) bool {
    const d = deadline_ms orelse return false;
    return zent.sql_driver.monotonicNs() >= d * std.time.ns_per_ms;
}

/// 给 zent Query/Create/Update/Delete builder 盖上请求 deadline。
/// builder 的 execution_context 是公开字段；timeout_ms 未设置时
/// ensureDeadline 不会覆盖这里写入的绝对 deadline。预算为 null 时不触碰。
pub fn applyDeadline(builder: anytype, deadline_ms: ?i64) void {
    const d = deadline_ms orelse return;
    builder.execution_context.deadline_ns = d * std.time.ns_per_ms;
}

/// RAII wrapper over the shared zent store: owns the driver, migrates each
/// schema group (small comptime graphs — zent's migration generator has a
/// per-call branch quota), and exposes one type-safe client for all tables.
///
/// The driver lives on the heap: `makeClient` captures `driver.asDriver()`
/// which is a pointer, so the driver must outlive `open`'s frame (a value
/// copy of `Self` is returned). Heap allocation keeps that pointer stable.
pub fn StoreEnv(comptime ClientInfos: anytype, comptime MigrateGroups: anytype) type {
    return struct {
        allocator: std.mem.Allocator,
        kind: DriverKind,
        sqlite_pool: ?*SqlitePool = null,
        sqlite_ctx: ?*SqliteCtx = null,
        pg_pool: ?*PgPool = null,
        pg_ctx: ?*PgCtx = null,
        /// 池指标桥。**堆分配**：池的 `Options.metrics` 回调持有它的地址，
        /// 而 `open` 以值返回 Self（同上「driver 必须活过 open 的栈帧」），
        /// 放在 Self 里会在返回时被搬走，回调随即指向失效内存。
        bridge: ?*PoolBridge = null,
        /// 本池最终生效的参数（`maintainPool` 的 idle 上限取自这里）。
        tuning: PoolTuning = undefined,
        /// 请求级 lease 的代理 driver 状态（见文件尾 LeaseScope / LeaseRouter）。
        lease_router: ?*LeaseRouter = null,
        client: zent.codegen.client.Client(ClientInfos),

        const Self = @This();

        const SqliteCtx = struct { path: []const u8 };
        fn connectSqlite(ctx: ?*anyopaque, allocator: std.mem.Allocator) anyerror!zent.sql_sqlite.SQLiteDriver {
            const c: *SqliteCtx = @ptrCast(@alignCast(ctx.?));
            var driver = try zent.sql_sqlite.SQLiteDriver.open(allocator, c.path);
            // WAL + 连接池：HTTP 多线程并发查询时单连接会 segfault。
            _ = try driver.exec("PRAGMA journal_mode=WAL", &.{});
            _ = try driver.exec("PRAGMA synchronous=NORMAL", &.{});
            return driver;
        }

        const PgCtx = struct { dsn: []const u8 };
        fn connectPg(ctx: ?*anyopaque, allocator: std.mem.Allocator) anyerror!zent.sql_postgres.PostgresDriver {
            const c: *PgCtx = @ptrCast(@alignCast(ctx.?));
            return zent.sql_postgres.PostgresDriver.connect(allocator, c.dsn);
        }

        pub fn asDriver(self: *const Self) zent.sql_driver.Driver {
            return switch (self.kind) {
                .sqlite => self.sqlite_pool.?.asDriver(),
                .postgres => self.pg_pool.?.asDriver(),
            };
        }

        /// 连接池只读快照（供 /metrics 导出）：两种驱动都走 zent ConnPool
        /// （sqlite 非 :memory: 时默认 max=8，ZENT_POOL_MAX 可覆盖），因此
        /// sqlite 也导出池指标；池尚未建立时返回 null。stats() 内部持池锁，
        /// 抓取路径调用即可。
        pub fn poolStats(self: *Self) ?PoolStats {
            switch (self.kind) {
                .sqlite => {
                    const p = self.sqlite_pool orelse return null;
                    return fromPoolStats(p.stats());
                },
                .postgres => {
                    const p = self.pg_pool orelse return null;
                    return fromPoolStats(p.stats());
                },
            }
        }

        /// 渲染 zent 池指标桥的 Prometheus 文本（`zent_pool_*`：在用/空闲/
        /// 等待者、最久借出时长、借出·归还·等待·错误计数与借出等待直方图）。
        /// 池未建立时什么都不写。`pool` 标签用驱动名——一个进程只开一种池，
        /// 抓取方据此区分后端。
        pub fn writePoolPrometheus(self: *Self, w: *std.Io.Writer) !void {
            const bridge = self.bridge orelse return;
            switch (self.kind) {
                .sqlite => {
                    const p = self.sqlite_pool orelse return;
                    try bridge.writePrometheus(w, "sqlite", p.stats());
                },
                .postgres => {
                    const p = self.pg_pool orelse return;
                    try bridge.writePrometheus(w, "postgres", p.stats());
                },
            }
        }

        /// 池自维护（§5f：池**没有**后台 reaper，ping / reap 要调用方自己起
        /// 定时器；`min_connections` 只在 init 预热、之后不会自动补回）。主循环
        /// 每分钟调一次：先 ping 空闲连接（半开 / 被服务端掐掉的提前丢掉，别等某个
        /// 请求撞上），再按 `max_idle_secs` 回收久置的；被回收的连接下次借出时
        /// 按需重开。
        ///
        /// `pingIdleConnections()` 在 zent **0.99.1 是死循环**（`while (true)` 里
        /// pop → ping → 健康的再 append 回 `available`，永不终止；本仓单测挂死
        /// 9 分钟，已报 chy3xyz/zent#9）。**0.99.2 修了**（先按 `available.len`
        /// 定预算、只走一趟），所以从 0.99.2 起重新启用——回归会被维护单测直接
        /// 抓到（那个用例会挂住不返回）。
        ///
        /// **0.99.3**（zent#10）：`reapIdleConnections` 现在以 `min_connections`
        /// 为下限（不会再把热池收到 0），并新增 `ensureMinConnections()` 在 ping
        /// 失败 / 寿命淘汰后把池补回下限——本函数按上游建议的 timer 形状
        /// ping → reap → ensureMin 走。
        ///
        /// **`:memory:` 一律跳过**：ping 失败会丢连接重开，而 `:memory:` 重开的是
        /// 一个新的空库（迁移全没了）；回收掉最后一条连接同理。
        pub fn maintainPool(self: *Self) void {
            if (self.tuning.in_memory) return;
            const idle_secs: i64 = @intCast(self.tuning.max_idle_secs);
            // 两个池是不同泛型实例，分支里各自调（不能并成一个 switch 表达式）。
            // 顺序照 zent 0.99.3 的 timer 形状：ping → reap → ensureMin。
            const result: struct { healthy: usize, reaped: usize, added: usize } = switch (self.kind) {
                .sqlite => blk: {
                    const p = self.sqlite_pool orelse return;
                    break :blk .{
                        .healthy = p.pingIdleConnections(),
                        .reaped = p.reapIdleConnections(idle_secs),
                        .added = p.ensureMinConnections() catch 0,
                    };
                },
                .postgres => blk: {
                    const p = self.pg_pool orelse return;
                    break :blk .{
                        .healthy = p.pingIdleConnections(),
                        .reaped = p.reapIdleConnections(idle_secs),
                        .added = p.ensureMinConnections() catch 0,
                    };
                },
            };
            if (result.reaped > 0 or result.added > 0) {
                std.log.info("[db] 池自维护：ping 后剩 {d} 条健康空闲连接，回收 {d} 条久置连接，补预热 {d} 条（max_idle_secs={d}）", .{ result.healthy, result.reaped, result.added, idle_secs });
            }
        }

        /// 默认池参数（生产预设 + 本仓尺寸，无 env 覆盖）。测试与 CLI 走这里。
        pub fn open(allocator: std.mem.Allocator, kind: DriverKind, dsn: []const u8) !Self {
            return openWith(allocator, kind, dsn, .{});
        }

        /// `open` + 启动期 env 覆盖（`PoolEnv.fromEnv`）。池尺寸只在启动期
        /// 读一次——§5f 明说它不是热可更的。
        pub fn openWith(allocator: std.mem.Allocator, kind: DriverKind, dsn: []const u8, pool_env: PoolEnv) !Self {
            var self: Self = .{
                .allocator = allocator,
                .kind = kind,
                .client = undefined,
            };
            // 指标桥堆分配（地址需稳定，见 bridge 字段注释）；任何失败路径由
            // 这里的 errdefer 回收，成功返回后归调用方的 deinit。
            const bridge = try allocator.create(PoolBridge);
            errdefer allocator.destroy(bridge);
            bridge.* = .{};
            self.bridge = bridge;
            switch (kind) {
                .sqlite => {
                    // 连接池（mutex + borrow）：与 Postgres 一致，避免并发请求共享单连接崩溃。
                    const pool = try allocator.create(SqlitePool);
                    errdefer allocator.destroy(pool);
                    const ctx = try allocator.create(SqliteCtx);
                    errdefer allocator.destroy(ctx);
                    ctx.* = .{ .path = dsn };
                    const tuning = resolveTuning(SqlitePool, kind, dsn, pool_env);
                    self.tuning = tuning;
                    // 基准是生产预设（借出前 ping、饱和时短暂排队 max_wait_ms=2000、
                    // idle/lifetime 上限），再叠加定稿参数（尺寸 / env 覆盖 / 慢查询
                    // 阈值）。预设的 max_wait_ms>0 正是请求预算接线的前提：borrowCtx
                    // 才走「按 deadline 上限阻塞在 condvar（归还即唤醒）」路径，为 0
                    // 时退回 retry/backoff 老路、deadline 不参与等待。
                    pool.* = try SqlitePool.init(allocator, poolOptions(
                        SqlitePool,
                        tuning,
                        ctx,
                        connectSqlite,
                        poolMetrics(SqlitePool, bridge),
                    ));
                    errdefer pool.deinit();
                    // 迁移在单连接上进行：zent v0.91+ 的迁移过程会先在事务里
                    // 占住一条连接，内部目录探针（getExistingColumns 等）仍经
                    // driver 参数再借新连接——传池化 driver 会在 min 池上自锁
                    // （PoolWaitTimeout）。先借出池内唯一连接，迁移后归还；
                    // :memory: 的库生命周期由这条池内连接承载，语义不变。
                    const conn = try pool.borrow();
                    defer pool.release(conn);
                    inline for (MigrateGroups) |gi| {
                        try zent.sql_schema.migrateSchema(allocator, conn.asDriver(), gi);
                    }
                    self.sqlite_ctx = ctx;
                    self.sqlite_pool = pool;
                    self.lease_router = try allocator.create(LeaseRouter);
                    self.lease_router.?.* = .{ .kind = kind, .fallback = pool.asDriver(), .sqlite_pool = pool, .query_timeout_ms = tuning.query_timeout_ms, .slow_query_threshold_ms = tuning.slow_query_threshold_ms };
                    self.client = zent.codegen.client.makeClient(ClientInfos, allocator, self.lease_router.?.routerDriver());
                },
                .postgres => {
                    // PG 连接池（mutex + borrow）：每查询独占连接，多线程安全。
                    // 单连接（max=1）安全但吞吐受限；max=8 为并发吞吐正解。
                    const pool = try allocator.create(PgPool);
                    errdefer allocator.destroy(pool);
                    const ctx = try allocator.create(PgCtx);
                    errdefer allocator.destroy(ctx);
                    ctx.* = .{ .dsn = dsn };
                    const tuning = resolveTuning(PgPool, kind, dsn, pool_env);
                    self.tuning = tuning;
                    // 同 sqlite 池：生产预设 + 定稿参数（默认 min=2 免得启动期就占满
                    // 后端连接，max=8 留足 instances × max_connections 的余量）。
                    pool.* = try PgPool.init(allocator, poolOptions(
                        PgPool,
                        tuning,
                        ctx,
                        connectPg,
                        poolMetrics(PgPool, bridge),
                    ));
                    errdefer pool.deinit();
                    // 迁移锁 + 迁移都在同一条借出的连接上执行：zent v0.91+
                    // 的迁移内部走单连接（见 sqlite 分支注释）；且咨询锁是
                    // 会话级的——旧写法经池化 driver exec，加锁/解锁可能落在
                    // 不同会话，锁根本不会释放。借出连接保证加锁、迁移、
                    // 解锁在同一会话内，跨实例互斥语义才真正成立。
                    const conn = try pool.borrow();
                    defer pool.release(conn);
                    _ = try conn.exec("SELECT pg_advisory_lock(1515040593)", &.{});
                    // 迁移失败的清理路径:此处解锁失败已无可挽回,而连接随
                    // pool.deinit() 关闭时 PG 会自动释放会话级咨询锁,
                    // 不会挡住后续实例启动,故吞掉。
                    defer {
                        _ = conn.exec("SELECT pg_advisory_unlock(1515040593)", &.{}) catch {};
                    }
                    inline for (MigrateGroups) |gi| {
                        try zent.sql_schema.migrateSchema(allocator, conn.asDriver(), gi);
                    }
                    self.pg_ctx = ctx;
                    self.pg_pool = pool;
                    self.lease_router = try allocator.create(LeaseRouter);
                    self.lease_router.?.* = .{ .kind = kind, .fallback = pool.asDriver(), .pg_pool = pool, .query_timeout_ms = tuning.query_timeout_ms, .slow_query_threshold_ms = tuning.slow_query_threshold_ms };
                    self.client = zent.codegen.client.makeClient(ClientInfos, allocator, self.lease_router.?.routerDriver());
                },
            }
            return self;
        }

        /// 停机顺序要求（§5f）：deinit 期间不得有任何线程在 borrow / release
        /// 里——**包括正阻塞等连接的线程**（池 deinit 会立刻销毁 mutex 与
        /// 自己的 Io）。main 的顺序满足这一点：server.stop()+join（排空在途
        /// 请求）→ dispatcher.deinit()（join 后台线程）→ 本 deinit。
        pub fn deinit(self: *Self) void {
            switch (self.kind) {
                .sqlite => {
                    if (self.sqlite_pool) |p| {
                        p.deinit();
                        self.allocator.destroy(p);
                    }
                    if (self.sqlite_ctx) |c| {
                        self.allocator.destroy(c);
                    }
                },
                .postgres => {
                    if (self.pg_pool) |p| {
                        p.deinit();
                        self.allocator.destroy(p);
                    }
                    if (self.pg_ctx) |c| {
                        self.allocator.destroy(c);
                    }
                },
            }
            // 桥在池之后回收：池活着期间它的回调仍可能读桥（deinit 本身不触发
            // 回调，但顺序上先池后桥才不会留下悬空 context）。
            if (self.bridge) |b| self.allocator.destroy(b);
            if (self.lease_router) |r| self.allocator.destroy(r);
            self.* = undefined;
        }
    };
}

// ── 请求级连接租约（zent 0.99.5 pool.lease()）─────────────────────────────
//
// `asDriver()` 每执行一条语句都要 borrow → ping → release 一次；一个请求常有
// 5 次左右的 DB 借出（token_version 校验、权限码、业务查询…）。zent 0.99.5 的
// `pool.lease()` 让请求只借一次连接、整请求复用（prepared-statement cache 也
// 一直热着）。
//
// 接线：
//   - HTTP 中间件（src/middleware_db_lease.zig，挂在 dbErrorGate 之后）每请求
//     `beginLeaseScope` / `endLeaseScope`（defer）。
//   - StoreEnv 给 zent client 装的是 LeaseRouter 代理 driver：每次调用看
//     threadlocal scope 里有没有已租到的 driver —— 有就路由过去；没有
//     （非请求线程 / 单测 / 启动迁移）就退回 `pool.asDriver()`（旧行为）。
//   - scope 建立时**不借**连接：第一次 DB 操作才 `borrowCtx(ctx)`（请求
//     deadline 仍参与池等待）；之后整请求用同一条连接，请求结束 release。
//   - 用 threadlocal 的前提：std.Io.Threaded 的 concurrent task 在同一个 OS
//     线程上跑到完成（阻塞 IO，不挂起、不迁移）。换 io 运行时需重新评估。

pub const LeaseScope = struct {
    sqlite_lease: ?SqlitePool.Lease = null,
    pg_lease: ?PgPool.Lease = null,
    /// 已租到的 driver 视图（没租之前为 null）；同一请求里稳定。
    driver: ?zent.sql_driver.Driver = null,
    prev: ?*LeaseScope = null,
};

threadlocal var tl_lease_scope: ?*LeaseScope = null;

/// 由 HTTP 中间件在请求开始调用（scope 放栈上，defer endLeaseScope）。
/// 只是挂上 threadlocal 标记；连接在第一次 DB 操作时才借出。
pub fn beginLeaseScope(scope: *LeaseScope) void {
    scope.* = .{ .prev = tl_lease_scope };
    tl_lease_scope = scope;
}

/// 请求结束（含错误路径）：归还已借连接，恢复外层 scope。
pub fn endLeaseScope(scope: *LeaseScope) void {
    if (scope.sqlite_lease) |*l| l.release();
    if (scope.pg_lease) |*l| l.release();
    scope.sqlite_lease = null;
    scope.pg_lease = null;
    scope.driver = null;
    if (tl_lease_scope == scope) tl_lease_scope = scope.prev;
}

/// 当前线程是否在请求 lease 作用域内（诊断/测试用）。
pub fn inLeaseScope() bool {
    return tl_lease_scope != null;
}

const LeaseRouter = struct {
    kind: DriverKind,
    /// 没有 lease scope 时用的 driver：pool.asDriver()（每语句借还）。
    fallback: zent.sql_driver.Driver,
    sqlite_pool: ?*SqlitePool = null,
    pg_pool: ?*PgPool = null,
    query_timeout_ms: ?u32 = null,
    slow_query_threshold_ms: u32 = 0,

    fn routerDriver(self: *LeaseRouter) zent.sql_driver.Driver {
        return .{ .ptr = self, .vtable = &lease_router_vtable };
    }

    fn leased(self: *LeaseRouter) ?zent.sql_driver.Driver {
        _ = self;
        const s = tl_lease_scope orelse return null;
        return s.driver;
    }

    /// 本请求要用的 driver：scope 里已租 → 用它；scope 里没租 → 现在借
    ///（borrowCtx 带请求 deadline，池等待仍受预算约束）；不在 scope（非请求
    /// 线程 / 单测 / 启动迁移）→ 退回 pool.asDriver()（旧行为）。
    fn acquire(self: *LeaseRouter, ctx: ?*const zent.sql_driver.ExecutionContext) zent.sql_driver.Error!zent.sql_driver.Driver {
        const s = tl_lease_scope orelse return self.fallback;
        if (s.driver) |d| return d;
        switch (self.kind) {
            .sqlite => {
                const p = self.sqlite_pool orelse return self.fallback;
                const conn = try p.borrowCtx(ctx);
                s.sqlite_lease = .{ .pool = p, .conn = conn };
                s.driver = conn.asDriver();
                return s.driver.?;
            },
            .postgres => {
                const p = self.pg_pool orelse return self.fallback;
                const conn = try p.borrowCtx(ctx);
                s.pg_lease = .{ .pool = p, .conn = conn };
                s.driver = conn.asDriver();
                return s.driver.?;
            },
        }
    }

    /// 同池 driver 的 mergeExecutionContext：显式 deadline 优先；
    /// 否则用配置的 query_timeout_ms 兜底。
    fn mergeContext(self: *LeaseRouter, ctx: ?*const zent.sql_driver.ExecutionContext) zent.sql_driver.ExecutionContext {
        var merged: zent.sql_driver.ExecutionContext = .{};
        if (ctx) |cx| merged.deadline_ns = cx.deadline_ns;
        if (merged.deadline_ns == null) {
            if (self.query_timeout_ms) |ms| {
                merged.deadline_ns = zent.sql_driver.monotonicNs() + @as(i64, ms) * std.time.ns_per_ms;
            }
        }
        return merged;
    }
};

fn leaseRouterExec(ptr: *anyopaque, ctx: ?*const zent.sql_driver.ExecutionContext, query_sql: []const u8, args: []const zent.sql.Value) zent.sql_driver.Error!zent.sql_driver.Result {
    const self: *LeaseRouter = @ptrCast(@alignCast(ptr));
    if (tl_lease_scope == null) return self.fallback.vtable.exec(self.fallback.ptr, ctx, query_sql, args);
    var merged = self.mergeContext(ctx);
    const ctx_ptr: ?*const zent.sql_driver.ExecutionContext = if (merged.deadline_ns != null) &merged else null;
    const d = try self.acquire(ctx_ptr);
    if (self.slow_query_threshold_ms > 0) {
        const start = zent.sql_driver.monotonicNs();
        const result = d.vtable.exec(d.ptr, ctx_ptr, query_sql, args);
        const elapsed_ms: i64 = @divTrunc(zent.sql_driver.monotonicNs() - start, std.time.ns_per_ms);
        if (elapsed_ms >= 0 and @as(u64, @intCast(elapsed_ms)) >= self.slow_query_threshold_ms) {
            onSlowQuery(null, query_sql, @intCast(elapsed_ms));
        }
        return result;
    }
    return d.vtable.exec(d.ptr, ctx_ptr, query_sql, args);
}

fn leaseRouterQuery(ptr: *anyopaque, ctx: ?*const zent.sql_driver.ExecutionContext, query_sql: []const u8, args: []const zent.sql.Value) zent.sql_driver.Error!zent.sql_driver.Rows {
    const self: *LeaseRouter = @ptrCast(@alignCast(ptr));
    if (tl_lease_scope == null) return self.fallback.vtable.query(self.fallback.ptr, ctx, query_sql, args);
    var merged = self.mergeContext(ctx);
    const ctx_ptr: ?*const zent.sql_driver.ExecutionContext = if (merged.deadline_ns != null) &merged else null;
    const d = try self.acquire(ctx_ptr);
    if (self.slow_query_threshold_ms > 0) {
        const start = zent.sql_driver.monotonicNs();
        const result = d.vtable.query(d.ptr, ctx_ptr, query_sql, args);
        const elapsed_ms: i64 = @divTrunc(zent.sql_driver.monotonicNs() - start, std.time.ns_per_ms);
        if (elapsed_ms >= 0 and @as(u64, @intCast(elapsed_ms)) >= self.slow_query_threshold_ms) {
            onSlowQuery(null, query_sql, @intCast(elapsed_ms));
        }
        return result;
    }
    return d.vtable.query(d.ptr, ctx_ptr, query_sql, args);
}

fn leaseRouterPrepareCheck(ptr: *anyopaque, allocator: std.mem.Allocator, sql_text: []const u8, args: []const zent.sql.Value, out: *zent.sql_driver.CheckReport) zent.sql_driver.Error!void {
    const self: *LeaseRouter = @ptrCast(@alignCast(ptr));
    const d = self.leased() orelse self.fallback;
    return d.prepareCheck(allocator, sql_text, args, out);
}

fn leaseRouterBeginTx(ptr: *anyopaque) zent.sql_driver.Error!zent.sql_driver.Tx {
    const self: *LeaseRouter = @ptrCast(@alignCast(ptr));
    const d = try self.acquire(null);
    return d.beginTx();
}

fn leaseRouterBeginTxCtx(ptr: *anyopaque, ctx: ?*const zent.sql_driver.ExecutionContext) zent.sql_driver.Error!zent.sql_driver.Tx {
    const self: *LeaseRouter = @ptrCast(@alignCast(ptr));
    const d = try self.acquire(ctx);
    return d.beginTxCtx(ctx);
}

fn leaseRouterBeginSavepoint(ptr: *anyopaque, name: []const u8) zent.sql_driver.Error!zent.sql_driver.Tx {
    const self: *LeaseRouter = @ptrCast(@alignCast(ptr));
    const d = self.leased() orelse self.fallback;
    return d.beginSavepoint(name);
}

fn leaseRouterClose(ptr: *anyopaque) void {
    // 代理的 close 是 no-op：池的 deinit 走 StoreEnv.deinit，不经过 driver。
    _ = ptr;
}

fn leaseRouterDialect(ptr: *anyopaque) zent.sql_dialect.Dialect {
    const self: *LeaseRouter = @ptrCast(@alignCast(ptr));
    const d = self.leased() orelse self.fallback;
    return d.dialect();
}

fn leaseRouterPing(ptr: *anyopaque) zent.sql_driver.Error!void {
    const self: *LeaseRouter = @ptrCast(@alignCast(ptr));
    const d = self.leased() orelse self.fallback;
    return d.ping();
}

fn leaseRouterInTransaction(ptr: *anyopaque) bool {
    const self: *LeaseRouter = @ptrCast(@alignCast(ptr));
    if (tl_lease_scope) |s| {
        if (s.driver) |d| return d.inTransaction();
        // scope 里还没租连接 → 本请求尚未开始事务。
        return false;
    }
    return self.fallback.inTransaction();
}

const lease_router_vtable = zent.sql_driver.Driver.VTable{
    .exec = leaseRouterExec,
    .query = leaseRouterQuery,
    .prepareCheck = leaseRouterPrepareCheck,
    .beginTx = leaseRouterBeginTx,
    .beginTxCtx = leaseRouterBeginTxCtx,
    .beginSavepoint = leaseRouterBeginSavepoint,
    .close = leaseRouterClose,
    .dialect = leaseRouterDialect,
    .ping = leaseRouterPing,
    .inTransaction = leaseRouterInTransaction,
};
