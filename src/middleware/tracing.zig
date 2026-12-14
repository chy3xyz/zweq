//! 请求级分布式追踪（opt-in）：每个请求一个 span，`x-trace-id` 回响应头，
//! span 攒批后按 OTLP/HTTP JSON 推给 collector。
//!
//! 开关：`ZWEQ_OTLP_ENDPOINT` 为空即完全关闭（零开销、不建 span）。
//!
//! 四个刻意的取舍：
//!  1. **不用 zmodu 的 `DistributedTracer.startTrace`**：它把 span 挂进 tracer 的
//!     `active_spans` 列表，那是个**非线程安全**的 ArrayList；HTTP 是多线程的。
//!     这里直接 `Span.init` 自持 span，并用自己的 `std.Io.Mutex` 保护待导出队列。
//!  2. **导出走主循环定时 flush**，不在请求路径上发网络请求——追踪永远不能拖慢
//!     或阻塞业务请求；队列有界（默认 1024），满了丢新的并计数。
//!  3. **span 名 = `"{METHOD} {路由模板}"`**：用 `ctx.route_template`（如
//!     `/api/v1/shop/products/{id}`）而不是原始路径，避免 ID 造成 span 名高基数；
//!     0.43.17 起属性也带 `http.request.method` / `http.route` /
//!     `http.response.status_code`，span 名不再是唯一线索。
//!  4. **续跑入站 trace 上下文**：0.43.17 的 `parseTraceparent` / `x-trace-id`
//!     （+ `x-span-id`）能接远程父 span，采样位随入站 `flags` 继承；只有根 span
//!     才按 `ZWEQ_OTLP_SAMPLE_RATIO` 掷一次硬币。回写响应头时同时给
//!     `x-trace-id`（旧）与 `traceparent`（W3C）。
//!
//! 失败一律不拦请求：建 span / 写响应头 / 入队任一步失败都直接放行。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;

pub const Tracer = zigmodu.observability.DistributedTracer;
pub const Span = Tracer.Span;
const Exporter = zigmodu.observability.OtlpExporter;

pub const Tracing = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    /// null = 关闭（未配 endpoint）。
    exporter: ?Exporter = null,
    mutex: std.Io.Mutex = .init,
    pending: std.ArrayList(Span) = .empty,
    max_pending: usize = 1024,
    /// 队列满被丢弃的 span 数（只增不减，供 /metrics 或日志观察）。
    dropped: std.atomic.Value(u64) = .init(0),
    /// 根 span 采样率（0..1）。子 span / 续跑 span 继承入站 flags，不重复掷。
    sample_ratio: f64 = 1.0,

    pub const Options = struct {
        /// 空 = 关闭追踪（不建 span、不导出）。
        endpoint: []const u8 = "",
        service_name: []const u8 = "zweq",
        /// resource `service.version`（空 = 省略）。
        service_version: []const u8 = "",
        /// resource `deployment.environment`（空 = 省略）。
        deployment_environment: []const u8 = "",
        /// `k=v,k2=v2`：collector 鉴权头（Grafana Cloud / API key）。
        headers_csv: []const u8 = "",
        /// 根 span 采样率；1.0 = 全采样。
        sample_ratio: f64 = 1.0,
        max_pending: usize = 1024,
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io, opts: Options) !Tracing {
        var self: Tracing = .{
            .allocator = allocator,
            .io = io,
            .max_pending = @max(1, opts.max_pending),
            // NaN 会让后面的比较永远为 false（全丢），这里一并收敛到 1.0。
            .sample_ratio = if (std.math.isNan(opts.sample_ratio)) 1.0 else std.math.clamp(opts.sample_ratio, 0.0, 1.0),
        };
        if (opts.endpoint.len > 0) {
            var parsed_buf: [16]zigmodu.app_settings.OtlpHeader = undefined;
            const parsed = zigmodu.app_settings.parseOtlpHeadersCsv(opts.headers_csv, &parsed_buf);
            var headers: [16]zigmodu.observability.OtlpHeader = undefined;
            for (parsed, 0..) |h, i| headers[i] = .{ .name = h.name, .value = h.value };
            self.exporter = try Exporter.initWith(allocator, .{
                .service_name = opts.service_name,
                .endpoint_url = opts.endpoint,
                .headers = headers[0..parsed.len],
                .deployment_environment = opts.deployment_environment,
                .service_version = opts.service_version,
            });
        }
        return self;
    }

    pub fn deinit(self: *Tracing) void {
        self.drainFree();
        if (self.exporter) |*e| e.deinit();
        self.* = undefined;
    }

    pub fn enabled(self: *const Tracing) bool {
        return self.exporter != null;
    }

    /// 根 span 掷硬币。全采样 / 全不采样直接短路，不消耗 `io.random`；
    /// 子 span 与续跑 span 继承上游 flags，不经过这里。
    fn sampleRoot(self: *const Tracing) bool {
        if (self.sample_ratio >= 1.0) return true;
        if (self.sample_ratio <= 0.0) return false;
        var buf: [8]u8 = undefined;
        self.io.random(&buf);
        const v = std.mem.readInt(u64, &buf, .little);
        // 高 53 位 → [0,1)，正好是 f64 尾数精度。
        const unit = @as(f64, @floatFromInt(v >> 11)) / 9007199254740992.0;
        return unit < self.sample_ratio;
    }

    pub fn middleware(self: *Tracing) http.Middleware {
        return .{ .func = tracingMiddleware, .user_data = self };
    }

    /// 取走并释放当前队列（不导出）——deinit / 关闭时用。
    fn drainFree(self: *Tracing) void {
        var batch: std.ArrayList(Span) = .empty;
        {
            self.mutex.lockUncancelable(self.io);
            batch = self.pending;
            self.pending = .empty;
            self.mutex.unlock(self.io);
        }
        for (batch.items) |*s| s.deinit(self.allocator);
        batch.deinit(self.allocator);
    }

    /// 导出当前攒下的 span（主循环定时调）。导出失败只记 debug，不抛。
    pub fn flush(self: *Tracing) void {
        var batch: std.ArrayList(Span) = .empty;
        {
            self.mutex.lockUncancelable(self.io);
            batch = self.pending;
            self.pending = .empty;
            self.mutex.unlock(self.io);
        }
        defer {
            for (batch.items) |*s| s.deinit(self.allocator);
            batch.deinit(self.allocator);
        }
        if (batch.items.len == 0) return;
        if (self.exporter) |*exporter| {
            exporter.exportSpans(self.io, batch.items, .{}) catch |err| {
                std.log.debug("[trace] 导出 {d} 个 span 失败: {s}", .{ batch.items.len, @errorName(err) });
            };
        }
    }

    fn collect(self: *Tracing, span: Span) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.pending.items.len >= self.max_pending) {
            _ = self.dropped.fetchAdd(1, .monotonic);
            var s = span;
            s.deinit(self.allocator);
            return;
        }
        self.pending.append(self.allocator, span) catch {
            _ = self.dropped.fetchAdd(1, .monotonic);
            var s = span;
            s.deinit(self.allocator);
        };
    }
};

/// 续跑入站 trace 上下文：优先 W3C `traceparent`，其次旧式 `x-trace-id`
/// （可带 `x-span-id`）。都没有 → null（本跳铸新 trace）。
fn inboundContext(ctx: *http.Context) ?Tracer.PropagatedContext {
    const trim = std.mem.trim;
    if (ctx.header("traceparent")) |tp| {
        if (Tracer.parseTraceparent(trim(u8, tp, " \t"))) |c| return c;
    }
    const tid_s = ctx.header("x-trace-id") orelse return null;
    const trace_id = Tracer.TraceId.parseHex(trim(u8, tid_s, " \t")) orelse return null;
    const parent: ?Tracer.SpanId = if (ctx.header("x-span-id")) |sid|
        Tracer.SpanId.parseHex(trim(u8, sid, " \t"))
    else
        null;
    return .{ .trace_id = trace_id, .parent_span_id = parent, .sampled = true };
}

fn tracingMiddleware(ctx: *http.Context, next: http.HandlerFn, user_data: ?*anyopaque) anyerror!void {
    const self: *Tracing = @ptrCast(@alignCast(user_data orelse return error.InternalError));
    if (!self.enabled()) return next(ctx);

    // span 名优先用**路由模板**（低基数）；拿不到（未匹配路由 / 框架没填）才回退
    // 原始路径——否则 /api/v1/users/1、/api/v1/users/2 会各成一个 span 名。
    var name_buf: [192]u8 = undefined;
    const route = ctx.route_template orelse ctx.raw_path;
    const name = std.fmt.bufPrint(&name_buf, "{s} {s}", .{ ctx.method.toString(), route }) catch "HTTP";

    // 入站上下文存在 → 续跑（共享 trace_id、父 span_id、入站采样位）；
    // 不存在 → 本跳是根 span，才按 ratio 掷一次硬币。
    const inbound = inboundContext(ctx);
    const trace_id = if (inbound) |c| c.trace_id else Tracer.TraceId.generate();
    const sampled = if (inbound) |c| c.sampled else self.sampleRoot();

    var span = Span.init(
        self.allocator,
        self.io,
        trace_id,
        Tracer.SpanId.generate(),
        if (inbound) |c| c.parent_span_id else null,
        name,
        sampled,
    ) catch return next(ctx); // 追踪失败不拦请求
    span.setKind(.server);
    // 属性分配失败只丢属性，不影响请求（每条都是 dupe，交给 span.deinit 释放）。
    const method = ctx.method.toString();
    span.setAttribute(self.allocator, "http.request.method", method) catch {};
    span.setAttribute(self.allocator, "http.route", route) catch {};

    // 回写本跳 trace 上下文：旧 `x-trace-id` 兼容存量日志，`traceparent` 给 W3C 客户端。
    if (span.trace_id.toString(self.allocator)) |tid| {
        defer self.allocator.free(tid);
        ctx.setHeader("x-trace-id", tid) catch {};
        if (span.span_id.toString(self.allocator)) |sid| {
            defer self.allocator.free(sid);
            var tp_buf: [80]u8 = undefined;
            if (std.fmt.bufPrint(&tp_buf, "00-{s}-{s}-{s}", .{ tid, sid, if (span.sampled) "01" else "00" })) |tp| {
                ctx.setHeader("traceparent", tp) catch {};
            } else |_| {}
        } else |_| {}
    } else |_| {}

    next(ctx) catch |err| {
        // 处理器抛错（框架会转 5xx）：记 ERROR + 状态码，再原样上抛。
        span.setStatusMessage(self.allocator, .ERROR, @errorName(err)) catch span.setStatus(.ERROR);
        span.end();
        self.collect(span);
        return err;
    };

    var code_buf: [8]u8 = undefined;
    if (std.fmt.bufPrint(&code_buf, "{d}", .{ctx.status_code})) |code| {
        span.setAttribute(self.allocator, "http.response.status_code", code) catch {};
    } else |_| {}
    span.setStatus(if (ctx.status_code >= 500) .ERROR else .OK);
    span.end();
    self.collect(span);
}
