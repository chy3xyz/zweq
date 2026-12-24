//! Prometheus HTTP metrics — request counter, status buckets, latency
//! (avg/max gauge + duration histogram) and uptime, collected by our
//! middleware on top of zigmodu's HttpMetricsCollector, plus
//! dispatcher / rate-limit / DB-pool counters bound from main.

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const task_service = @import("modules/task/service.zig");
const db_mod = @import("db.zig");
const rate_limit = @import("middleware_rate_limit.zig");
const db_error = @import("middleware_db_error.zig");
const app_proxy = @import("middleware_app_proxy.zig");
const file_api = @import("modules/file/api.zig");
const wechat_log = @import("services_wechat_log.zig");
const builtin_apps = @import("modules/app_platform/kernel/builtin.zig");

/// builtin App 维度请求计数（Prometheus 标签 app）：订阅 gate 设 ctx.setAttr("app")，
/// metrics 中间件在请求结束时按 slug 累加。下标 = builtin.all 的顺序。
var builtin_app_requests: [builtin_apps.all.len]std.atomic.Value(u64) = @splat(std.atomic.Value(u64).init(0));

fn bumpBuiltinAppRequest(ctx: *http.Context) void {
    const app = ctx.getAttr("app") orelse return;
    for (builtin_apps.all, 0..) |a, i| {
        if (std.mem.eql(u8, a.slug, app)) {
            _ = builtin_app_requests[i].fetchAdd(1, .monotonic);
            return;
        }
    }
}

/// 请求耗时直方图桶边界（秒，Prometheus 惯例）。le 标签用 comptime 字符串
/// 常量导出，保证格式稳定（`0.1` 而非 `0.100000`）。
const duration_bucket_bounds = [_]f64{ 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10 };
const duration_bucket_labels = [_][]const u8{ "0.005", "0.01", "0.025", "0.05", "0.1", "0.25", "0.5", "1", "2.5", "5", "10" };

/// 仅含算术运算的微小临界区互斥锁（镜像 zigmodu core/SpinLock 的形制）：
/// 自旋短暂后让出时间片，不烧核。observe/snapshot 只累加计数，临界区
/// 不会阻塞，无需 futex 版的 std.Io.Mutex（其 lock/unlock 要传 Io，这里
/// 拿不到）。
const HistLock = struct {
    state: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn lock(self: *HistLock) void {
        var spins: u32 = 0;
        while (self.state.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            spins += 1;
            if (spins < 32) {
                std.atomic.spinLoopHint();
            } else {
                std.Thread.yield() catch {};
            }
        }
    }

    fn unlock(self: *HistLock) void {
        self.state.store(false, .release);
    }
};

/// 进程内请求耗时直方图。zigmodu 的 HttpMetricsCollector 只保留
/// total/min/max，拿不到分桶所需的历史样本，所以由我们自己的
/// middleware 同点双写（见 metricsMiddleware）；导出时照 Prometheus
/// 惯例输出 `_bucket{le=...}` / `_sum` / `_count`，与上方 avg/max
/// gauge 互补。
pub const DurationHistogram = struct {
    /// counts[i] = 耗时 <= duration_bucket_bounds[i] 的请求数（累积）。
    counts: [duration_bucket_bounds.len]u64 = @splat(0),
    sum_seconds: f64 = 0,
    count: u64 = 0,
    mutex: HistLock = .{},

    pub fn observe(self: *DurationHistogram, duration_seconds: f64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.count += 1;
        self.sum_seconds += duration_seconds;
        for (&self.counts, duration_bucket_bounds) |*c, bound| {
            if (duration_seconds <= bound) c.* += 1;
        }
    }

    pub const Snapshot = struct {
        counts: [duration_bucket_bounds.len]u64,
        sum_seconds: f64,
        count: u64,
    };

    pub fn snapshot(self: *DurationHistogram) Snapshot {
        self.mutex.lock();
        defer self.mutex.unlock();
        return .{ .counts = self.counts, .sum_seconds = self.sum_seconds, .count = self.count };
    }
};

/// 与 zigmodu httpMetricsMiddleware 同构，但耗时同时双写直方图。不用
/// zigmodu 版中间件的原因是它的 elapsed 是整秒截断的（i64 秒差），
/// 亚秒桶全挤进 le=0.005 一档；这里用 monotonicNow() 纳秒自己算，
/// begin/end 仍写 HttpMetricsCollector（avg/max gauge、状态分布不变）。
fn metricsMiddleware(ctx: *http.Context, next: http.HandlerFn, user_data: ?*anyopaque) anyerror!void {
    const self: *Metrics = @ptrCast(@alignCast(user_data orelse return error.InternalError));
    const start_ns = zigmodu.time.monotonicNow();
    self.collector.beginRequest();
    next(ctx) catch |err| {
        const elapsed = elapsedSeconds(start_ns);
        self.collector.endRequest(500, elapsed);
        self.hist.observe(elapsed);
        bumpBuiltinAppRequest(ctx);
        return err;
    };
    const status: u16 = if (ctx.responded) ctx.status_code else 200;
    const elapsed = elapsedSeconds(start_ns);
    self.collector.endRequest(status, elapsed);
    self.hist.observe(elapsed);
    bumpBuiltinAppRequest(ctx);
}

fn elapsedSeconds(start_ns: i64) f64 {
    return @as(f64, @floatFromInt(zigmodu.time.monotonicNow() - start_ns)) / std.time.ns_per_s;
}

pub const Metrics = struct {
    collector: http.HttpMetricsCollector,
    hist: DurationHistogram = .{},
    started_at: i64,
    /// Dispatcher 计数器来源(可选,main 里绑定);不持有所有权。
    dispatcher: ?*task_service.Dispatcher = null,
    /// 数据库连接池快照来源(可选,main 里绑定):每次导出时回调现取一次
    /// stats(),而非启动期一次性快照。StoreEnv 是泛型类型,metrics 不感知
    /// 其 comptime 参数,故以函数指针注入,只依赖 db.zig 的驱动无关快照
    /// 类型;不持有所有权。
    pool_stats_fn: ?*const fn () ?db_mod.PoolStats = null,
    /// zent 池指标桥渲染来源(可选,main 里绑定):把 `zent_pool_*` 文本
    /// (借出等待直方图 / 借出·归还·等待·错误计数)写进给定 writer。同样以
    /// 函数指针注入,本文件因此不必 import zent;不持有所有权。
    pool_prometheus_fn: ?*const fn (w: *std.Io.Writer) anyerror!void = null,

    pub fn init(io: std.Io) Metrics {
        return .{
            .collector = .init(),
            .started_at = zigmodu.time.wallClockSeconds(io),
        };
    }

    pub fn middleware(self: *Metrics) http.Middleware {
        return .{
            .func = metricsMiddleware,
            .user_data = self,
        };
    }

    /// Prometheus text exposition for the `/metrics` endpoint.
    pub fn renderPrometheus(self: *Metrics, allocator: std.mem.Allocator, now: i64) ![]const u8 {
        const c = &self.collector;
        const snap = c.snapshot();
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(allocator);

        try buf.print(allocator, "# HELP zweq_http_requests_total Total HTTP requests processed.\n", .{});
        try buf.print(allocator, "# TYPE zweq_http_requests_total counter\n", .{});
        try buf.print(allocator, "zweq_http_requests_total {d}\n", .{snap.request_count});
        try buf.print(allocator, "# HELP zweq_http_requests_in_flight Requests currently being processed.\n", .{});
        try buf.print(allocator, "# TYPE zweq_http_requests_in_flight gauge\n", .{});
        try buf.print(allocator, "zweq_http_requests_in_flight {d}\n", .{snap.in_flight});
        inline for (.{
            .{ "2xx", 1 },
            .{ "3xx", 2 },
            .{ "4xx", 3 },
            .{ "5xx", 4 },
        }) |pair| {
            try buf.print(allocator, "zweq_http_requests_{s}{{class=\"{s}\"}} {d}\n", .{ pair[0], pair[0], snap.status_counts[pair[1]] });
        }
        try buf.print(allocator, "# HELP zweq_http_request_duration_seconds Request latency summary.\n", .{});
        try buf.print(allocator, "# TYPE zweq_http_request_duration_seconds gauge\n", .{});
        try buf.print(allocator, "zweq_http_request_duration_seconds_avg {d:.6}\n", .{c.avgDuration()});
        try buf.print(allocator, "zweq_http_request_duration_seconds_max {d:.6}\n", .{if (snap.max_duration_seconds == std.math.floatMax(f64)) 0 else snap.max_duration_seconds});
        // 请求耗时直方图（counter 语义：进程内单调累积的样本计数）。
        const hs = self.hist.snapshot();
        try buf.print(allocator, "# HELP zweq_http_request_duration_seconds Request latency histogram.\n", .{});
        try buf.print(allocator, "# TYPE zweq_http_request_duration_seconds histogram\n", .{});
        inline for (duration_bucket_labels, 0..) |le, i| {
            try buf.print(allocator, "zweq_http_request_duration_seconds_bucket{{le=\"{s}\"}} {d}\n", .{ le, hs.counts[i] });
        }
        try buf.print(allocator, "zweq_http_request_duration_seconds_bucket{{le=\"+Inf\"}} {d}\n", .{hs.count});
        try buf.print(allocator, "zweq_http_request_duration_seconds_sum {d:.6}\n", .{hs.sum_seconds});
        try buf.print(allocator, "zweq_http_request_duration_seconds_count {d}\n", .{hs.count});
        // 上传落盘失败（磁盘满/只读）：容量类 503，不计入 DB bug；告警磁盘问题用。
        try buf.print(allocator, "# HELP zweq_storage_errors_total File storage write failures by operation (capacity-class -> 503).\n", .{});
        try buf.print(allocator, "# TYPE zweq_storage_errors_total counter\n", .{});
        try buf.print(allocator, "zweq_storage_errors_total{{op=\"upload\"}} {d}\n", .{file_api.upload_storage_errors_total.load(.monotonic)});
        // 微信外呼失败分类（上游超时/不可达/HTTP 状态/解码/errcode 业务错误）。
        try buf.print(allocator, "# HELP zweq_wechat_errors_total WeChat outbound API failures by classified kind.\n", .{});
        try buf.print(allocator, "# TYPE zweq_wechat_errors_total counter\n", .{});
        inline for (.{ .transport, .http_status, .decode, .api, .other }) |cls| {
            try buf.print(allocator, "zweq_wechat_errors_total{{class=\"{s}\"}} {d}\n", .{ wechat_log.classLabel(cls), wechat_log.failure_totals[wechat_log.classIndex(cls)].load(.monotonic) });
        }
        try buf.print(allocator, "# HELP zweq_uptime_seconds Process uptime.\n", .{});
        try buf.print(allocator, "# TYPE zweq_uptime_seconds gauge\n", .{});
        try buf.print(allocator, "zweq_uptime_seconds {d}\n", .{now - self.started_at});
        if (self.dispatcher) |d| {
            try buf.print(allocator, "# HELP zweq_tasks_processed_total Background tasks completed successfully.\n", .{});
            try buf.print(allocator, "# TYPE zweq_tasks_processed_total gauge\n", .{});
            try buf.print(allocator, "zweq_tasks_processed_total {d}\n", .{d.processed.load(.monotonic)});
            try buf.print(allocator, "# HELP zweq_tasks_failed_total Background tasks failed (retryable failures and permanent failures).\n", .{});
            try buf.print(allocator, "# TYPE zweq_tasks_failed_total gauge\n", .{});
            try buf.print(allocator, "zweq_tasks_failed_total {d}\n", .{d.failed.load(.monotonic)});
        }
        // 限流拒绝计数(counter):per-IP 超限、per-openid 超限/无身份拒绝、
        // 后端故障 fail-closed 三类 429 的进程级总和。计数器归
        // rate_limit.zig 所有,本文件只读导出(依赖方向 metrics →
        // rate_limit,不引入反向依赖)。
        try buf.print(allocator, "# HELP zweq_rate_limit_rejections_total Requests rejected with HTTP 429 by the rate limiters.\n", .{});
        try buf.print(allocator, "# TYPE zweq_rate_limit_rejections_total counter\n", .{});
        try buf.print(allocator, "zweq_rate_limit_rejections_total {d}\n", .{rate_limit.rejections_total.load(.monotonic)});
        // 限流后端错误按策略分桶（open=放行 / closed=拒绝 429）：Redis 挂掉且 fail-open 时
        // 没有 429，只有这个 counter 能反映「限流正在放行」（告警用）。
        try buf.print(allocator, "# HELP zweq_rate_limit_backend_errors_total Rate limiter backend errors by fail policy (open=request allowed, closed=429).\n", .{});
        try buf.print(allocator, "# TYPE zweq_rate_limit_backend_errors_total counter\n", .{});
        try buf.print(allocator, "zweq_rate_limit_backend_errors_total{{policy=\"open\"}} {d}\n", .{rate_limit.backend_errors_open_total.load(.monotonic)});
        try buf.print(allocator, "zweq_rate_limit_backend_errors_total{{policy=\"closed\"}} {d}\n", .{rate_limit.backend_errors_closed_total.load(.monotonic)});

        // App 反向代理计数（app_proxy.zig 累加）：转发成功 / 被闸门拦（402/403/429）/
        // 上游不可达（502）。
        try buf.print(allocator, "# HELP zweq_app_proxy_requests_total App proxy requests forwarded to a sidecar.\n", .{});
        try buf.print(allocator, "# TYPE zweq_app_proxy_requests_total counter\n", .{});
        try buf.print(allocator, "zweq_app_proxy_requests_total {d}\n", .{app_proxy.proxy_requests_total.load(.monotonic)});
        try buf.print(allocator, "# HELP zweq_app_proxy_blocked_total App proxy requests blocked by subscription/permission/rate gate.\n", .{});
        try buf.print(allocator, "# TYPE zweq_app_proxy_blocked_total counter\n", .{});
        try buf.print(allocator, "zweq_app_proxy_blocked_total {d}\n", .{app_proxy.proxy_blocked_total.load(.monotonic)});
        try buf.print(allocator, "# HELP zweq_app_proxy_upstream_errors_total App proxy requests whose sidecar was unreachable.\n", .{});
        try buf.print(allocator, "# TYPE zweq_app_proxy_upstream_errors_total counter\n", .{});
        try buf.print(allocator, "zweq_app_proxy_upstream_errors_total {d}\n", .{app_proxy.proxy_upstream_errors_total.load(.monotonic)});
        // builtin App 维度请求计数（app label）：gate 设 ctx attr "app" → 中间件累加。
        try buf.print(allocator, "# HELP zweq_builtin_app_requests_total Requests for a builtin App (app label).\n", .{});
        try buf.print(allocator, "# TYPE zweq_builtin_app_requests_total counter\n", .{});
        inline for (builtin_apps.all, 0..) |a, i| {
            try buf.print(allocator, "zweq_builtin_app_requests_total{{app=\"{s}\"}} {d}\n", .{ a.slug, builtin_app_requests[i].load(.monotonic) });
        }
        // 数据库连接池指标:sqlite / postgres 都经 zent ConnPool(见 db.zig,
        // sqlite 非 :memory: 时 max=8),故两种驱动都导出;未注入来源时整段跳过。
        if (self.pool_stats_fn) |poolStats| {
            if (poolStats()) |s| {
                try buf.print(allocator, "# HELP zweq_db_pool_total Connections the pool holds, idle or lent out.\n", .{});
                try buf.print(allocator, "# TYPE zweq_db_pool_total gauge\n", .{});
                try buf.print(allocator, "zweq_db_pool_total {d}\n", .{s.total});
                try buf.print(allocator, "# HELP zweq_db_pool_in_use Connections currently lent out.\n", .{});
                try buf.print(allocator, "# TYPE zweq_db_pool_in_use gauge\n", .{});
                try buf.print(allocator, "zweq_db_pool_in_use {d}\n", .{s.in_use});
                try buf.print(allocator, "# HELP zweq_db_pool_available Idle connections available to borrow.\n", .{});
                try buf.print(allocator, "# TYPE zweq_db_pool_available gauge\n", .{});
                try buf.print(allocator, "zweq_db_pool_available {d}\n", .{s.available});
                try buf.print(allocator, "# HELP zweq_db_pool_waiters Borrowers blocked waiting for a free connection.\n", .{});
                try buf.print(allocator, "# TYPE zweq_db_pool_waiters gauge\n", .{});
                try buf.print(allocator, "zweq_db_pool_waiters {d}\n", .{s.waiters});
                try buf.print(allocator, "# HELP zweq_db_pool_exhausted_total Borrows that gave up because the pool was exhausted.\n", .{});
                try buf.print(allocator, "# TYPE zweq_db_pool_exhausted_total counter\n", .{});
                try buf.print(allocator, "zweq_db_pool_exhausted_total {d}\n", .{s.exhausted_total});
            }
        }
        // DB 错误分类计数(counter):容量 / 瞬时 / 客户端 / 缺陷四类,由
        // db_error.zig 在两条路径上累加(handler 兜底 + 上抛闸门),本文件只读导出。
        try buf.print(allocator, "# HELP zweq_db_errors_total Database errors by zent class (capacity|transient|client|bug).\n", .{});
        try buf.print(allocator, "# TYPE zweq_db_errors_total counter\n", .{});
        inline for (db_error.class_names, 0..) |class_name, i| {
            try buf.print(allocator, "zweq_db_errors_total{{class=\"{s}\"}} {d}\n", .{ class_name, db_error.classTotal(i) });
        }
        // zent 池指标桥(zent 0.98+):补上上面 zweq_db_pool_* 快照拿不到的那
        // 一半——借出等待直方图、借出/归还/等待/错误计数与最久借出时长。
        // 上面的 zweq_db_pool_* 保留不动(既有看板继续可用)。
        if (self.pool_prometheus_fn) |writePool| {
            var aw: std.Io.Writer.Allocating = .init(allocator);
            defer aw.deinit();
            try writePool(&aw.writer);
            try buf.appendSlice(allocator, aw.writer.buffered());
        }
        return buf.toOwnedSlice(allocator);
    }
};

// ─────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────

test "DurationHistogram buckets are cumulative" {
    var h = DurationHistogram{};
    h.observe(0.003); // le=0.005
    h.observe(0.02); // le=0.025
    h.observe(0.4); // le=0.5
    h.observe(30); // 超出最大桶,只计入 +Inf(count)

    const snap = h.snapshot();
    try std.testing.expectEqual(@as(u64, 4), snap.count);
    try std.testing.expect(snap.sum_seconds > 30.4 and snap.sum_seconds < 30.5);
    try std.testing.expectEqual(@as(u64, 1), snap.counts[0]); // le=0.005
    try std.testing.expectEqual(@as(u64, 1), snap.counts[1]); // le=0.01
    try std.testing.expectEqual(@as(u64, 2), snap.counts[2]); // le=0.025
    try std.testing.expectEqual(@as(u64, 2), snap.counts[5]); // le=0.25
    try std.testing.expectEqual(@as(u64, 3), snap.counts[6]); // le=0.5
    try std.testing.expectEqual(@as(u64, 3), snap.counts[10]); // le=10
}
