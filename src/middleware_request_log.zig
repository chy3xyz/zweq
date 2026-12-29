//! Request ID + structured access log (one JSON line per request).
//!
//! Replaces zigmodu's `tracingMiddleware`: propagates an upstream
//! `X-Request-Id` (or mints one), exposes it as the `request_id` context
//! attribute for downstream logging, returns it in the response header, and
//! emits a structured log line on completion carrying the client IP and
//! tenant/user ids (populated by the JWT middleware).

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;

var rid_counter = std.atomic.Value(u64).init(0);

/// 每请求 JSON 访问行开关：默认关（热路径）；`ZWEQ_REQUEST_LOG=1/true` 开启。
/// 首次使用时读 env 并缓存（std.c.getenv 仅可能由 shell 启动设置，进程内稳定）。
var request_log_enabled_cache: ?bool = null;
fn requestLogEnabled() bool {
    if (request_log_enabled_cache) |v| return v;
    const raw = std.c.getenv("ZWEQ_REQUEST_LOG") orelse {
        request_log_enabled_cache = false;
        return false;
    };
    const v = std.mem.span(raw);
    const on = std.mem.eql(u8, v, "1") or std.mem.eql(u8, v, "true") or std.mem.eql(u8, v, "yes");
    request_log_enabled_cache = on;
    return on;
}

pub fn requestLog() http.Middleware {
    if (!requestLogEnabled()) {
        return .{ .func = mintOnly };
    }
    return .{
        .func = struct {
            fn handle(ctx: *http.Context, next: http.HandlerFn, _: ?*anyopaque) anyerror!void {
                var owned: ?[]u8 = null;
                defer if (owned) |o| ctx.allocator.free(o);
                const rid = ctx.header("X-Request-Id") orelse blk: {
                    const r = try mint(ctx.allocator);
                    owned = r;
                    break :blk r;
                };
                try ctx.setAttr("request_id", rid);
                try ctx.setHeader("X-Request-Id", rid);

                const start_ns = zigmodu.time.monotonicNow();
                const method = ctx.method.toString();
                const path = ctx.raw_path;

                try next(ctx);

                const elapsed_us = @divTrunc(zigmodu.time.monotonicNow() - start_ns, std.time.ns_per_us);
                const ip = zigmodu.http.RequestUtil.getRealIp(ctx);
                const tenant_id = ctx.getAttr("tenant_id") orelse "";
                const user_id = ctx.getAttr("user_id") orelse "";
                const app = ctx.getAttr("app") orelse "";
                // 每请求结构化 JSON 行是热路径成本（同步写 stdout + 格式化）：
                // 默认只在开启 ZWEQ_REQUEST_LOG=1 时输出（info 级）；否则降为 debug
                // （release 默认日志级别下零输出，仅留 request_id 响应头）。
                if (requestLogEnabled()) {
                    const ts = if (ctx.io) |io| zigmodu.time.wallClockSeconds(io) else zigmodu.time.monotonicNowSeconds();
                    std.log.info("{{\"ts\":{d},\"request_id\":\"{s}\",\"method\":\"{s}\",\"path\":\"{s}\",\"status\":{d},\"elapsed_us\":{d},\"ip\":\"{s}\",\"tenant_id\":\"{s}\",\"user_id\":\"{s}\",\"app\":\"{s}\"}}", .{ ts, rid, method, path, ctx.status_code, elapsed_us, ip, tenant_id, user_id, app }); // harden: ignore hot-path-log — 仅 ZWEQ_REQUEST_LOG=1 显式开启的访问行（默认关）
                }
            }
        }.handle,
    };
}

fn mintOnly(ctx: *http.Context, next: http.HandlerFn, _: ?*anyopaque) anyerror!void {
    // 轻量模式：只 mint request_id（栈缓冲零分配）并写响应头/属性；不拼 JSON、不写日志。
    var rid_buf: [40]u8 = undefined;
    const rid = ctx.header("X-Request-Id") orelse blk: {
        const counter = rid_counter.fetchAdd(1, .monotonic);
        const now = zigmodu.time.monotonicNow();
        break :blk std.fmt.bufPrint(&rid_buf, "{x:0>16}-{x:0>16}", .{ @as(u64, @bitCast(now)), counter }) catch "";
    };
    if (rid.len > 0) {
        try ctx.setAttr("request_id", rid);
        ctx.setHeader("X-Request-Id", rid) catch {}; // audit: ignore b10 — 响应头写入失败（OOM）不影响请求本身
    }
    try next(ctx);
}

fn mint(allocator: std.mem.Allocator) ![]u8 {
    const counter = rid_counter.fetchAdd(1, .monotonic);
    const now = zigmodu.time.monotonicNow();
    return std.fmt.allocPrint(allocator, "{x:0>16}-{x:0>16}", .{ @as(u64, @bitCast(now)), counter });
}
