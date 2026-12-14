//! 请求级追踪（middleware/tracing.zig）行为测试：关闭时零副作用、开启时
//! 建 span + 回 `x-trace-id`/`traceparent`、队列有界、flush 清空队列且导出失败不抛；
//! 0.43.17 起还覆盖入站 trace 续跑、根 span 采样、OTLP 属性。

const std = @import("common.zig").std;
const zigmodu = @import("common.zig").zigmodu;
const tracing = @import("../middleware/tracing.zig");
const http = zigmodu.http;

fn okNext(ctx: *http.Context) anyerror!void {
    try ctx.okValue(.{ .status = "UP" });
}

fn boomNext(ctx: *http.Context) anyerror!void {
    _ = ctx;
    return error.Boom;
}

fn initCtx(allocator: std.mem.Allocator) !http.Context {
    return http.Context.init(allocator, .GET, "/api/v1/tracing-probe");
}

fn opts(endpoint: []const u8, max_pending: usize) tracing.Tracing.Options {
    return .{ .endpoint = endpoint, .service_name = "zweq", .max_pending = max_pending };
}

/// 写入请求头（`Context.deinit` 会 free，所以必须 dupe）。
fn setReqHeader(ctx: *http.Context, key: []const u8, value: []const u8) !void {
    const k = try ctx.allocator.dupe(u8, key);
    errdefer ctx.allocator.free(k);
    const v = try ctx.allocator.dupe(u8, value);
    errdefer ctx.allocator.free(v);
    try ctx.headers.put(k, v);
}

fn spanAttr(span: tracing.Span, key: []const u8) ?[]const u8 {
    return span.attributes.get(key);
}

test "tracing: 未配 endpoint → 完全关闭（不建 span、不加响应头）" {
    const allocator = std.testing.allocator;
    var t = try tracing.Tracing.init(allocator, std.testing.io, opts("", 8));
    defer t.deinit();
    try std.testing.expect(!t.enabled());

    const mw = t.middleware();
    var ctx = try initCtx(allocator);
    defer ctx.deinit();
    try mw.func(&ctx, okNext, mw.user_data);
    try std.testing.expect(ctx.responded);
    try std.testing.expect(ctx.response_headers.get("x-trace-id") == null);
}

test "tracing: 开启后每个请求一个 span，响应带 x-trace-id 与 traceparent" {
    const allocator = std.testing.allocator;
    // 指向一个必然连不上的端口：验证「导出失败不抛、队列照样清空」。
    var t = try tracing.Tracing.init(allocator, std.testing.io, opts("http://127.0.0.1:1/v1/traces", 8));
    defer t.deinit();
    try std.testing.expect(t.enabled());

    const mw = t.middleware();
    var ctx = try initCtx(allocator);
    defer ctx.deinit();
    try mw.func(&ctx, okNext, mw.user_data);

    const trace_id = ctx.response_headers.get("x-trace-id") orelse return error.MissingTraceIdHeader;
    try std.testing.expectEqual(@as(usize, 32), trace_id.len);
    try std.testing.expectEqual(@as(usize, 1), t.pending.items.len);
    // span 名带方法与路径（低基数路由模板）。
    try std.testing.expectEqualStrings("GET /api/v1/tracing-probe", t.pending.items[0].name);
    try std.testing.expect(t.pending.items[0].end_time != null);

    // 0.43.17：kind=server + OTLP 语义属性。
    try std.testing.expectEqual(tracing.Tracer.Span.SpanKind.server, t.pending.items[0].kind);
    try std.testing.expectEqualStrings("GET", spanAttr(t.pending.items[0], "http.request.method").?);
    try std.testing.expectEqualStrings("/api/v1/tracing-probe", spanAttr(t.pending.items[0], "http.route").?);
    try std.testing.expectEqualStrings("200", spanAttr(t.pending.items[0], "http.response.status_code").?);

    // 响应 traceparent：`00-{32hex}-{16hex}-01`，trace id 与 x-trace-id 一致。
    const tp = ctx.response_headers.get("traceparent") orelse return error.MissingTraceparent;
    try std.testing.expectEqual(@as(usize, 55), tp.len);
    try std.testing.expectEqualStrings(trace_id, tp[3..35]);
    try std.testing.expectEqualStrings("01", tp[53..55]);

    t.flush();
    try std.testing.expectEqual(@as(usize, 0), t.pending.items.len);
}

test "tracing: 续跑入站 traceparent（共享 trace id、父 span、采样位）" {
    const allocator = std.testing.allocator;
    var t = try tracing.Tracing.init(allocator, std.testing.io, opts("http://127.0.0.1:1/v1/traces", 8));
    defer t.deinit();

    // 入站未采样（flags=00）：续跑后本跳也不采样，且 trace id 原样继承。
    const inbound = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-00";
    const mw = t.middleware();
    var ctx = try initCtx(allocator);
    defer ctx.deinit();
    try setReqHeader(&ctx, "traceparent", inbound);
    try mw.func(&ctx, okNext, mw.user_data);

    try std.testing.expectEqual(@as(usize, 1), t.pending.items.len);
    const span = &t.pending.items[0];
    try std.testing.expectEqualStrings("4bf92f3577b34da6a3ce929d0e0e4736", ctx.response_headers.get("x-trace-id").?);
    try std.testing.expectEqual(false, span.sampled);
    try std.testing.expect(span.parent_span_id != null);
    try std.testing.expectEqual(@as(u64, 0x00f067aa0ba902b7), span.parent_span_id.?.id);
    // 采样位回写：本跳 traceparent flags=00。
    const tp = ctx.response_headers.get("traceparent").?;
    try std.testing.expectEqualStrings("00", tp[53..55]);
}

test "tracing: 旧式 x-trace-id + x-span-id 也能续跑" {
    const allocator = std.testing.allocator;
    var t = try tracing.Tracing.init(allocator, std.testing.io, opts("http://127.0.0.1:1/v1/traces", 8));
    defer t.deinit();

    const mw = t.middleware();
    var ctx = try initCtx(allocator);
    defer ctx.deinit();
    try setReqHeader(&ctx, "x-trace-id", "0123456789abcdef0123456789abcdef");
    try setReqHeader(&ctx, "x-span-id", "00000000000000ff");
    try mw.func(&ctx, okNext, mw.user_data);

    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef", ctx.response_headers.get("x-trace-id").?);
    try std.testing.expectEqual(@as(u64, 0xff), t.pending.items[0].parent_span_id.?.id);
    try std.testing.expect(t.pending.items[0].sampled);
}

test "tracing: 根 span 采样率为 0 → 不采样（仍计时，flush 不导出）" {
    const allocator = std.testing.allocator;
    var o = opts("http://127.0.0.1:1/v1/traces", 8);
    o.sample_ratio = 0.0;
    var t = try tracing.Tracing.init(allocator, std.testing.io, o);
    defer t.deinit();

    const mw = t.middleware();
    var ctx = try initCtx(allocator);
    defer ctx.deinit();
    try mw.func(&ctx, okNext, mw.user_data);

    try std.testing.expectEqual(@as(usize, 1), t.pending.items.len);
    try std.testing.expect(!t.pending.items[0].sampled);
    // 采样位为 0 时 tp flags 也必须是 00。
    try std.testing.expectEqualStrings("00", ctx.response_headers.get("traceparent").?[53..55]);
    t.flush();
    try std.testing.expectEqual(@as(usize, 0), t.pending.items.len);
}

test "tracing: 采样率非法值收敛（NaN/越界不炸、不静默全丢）" {
    const allocator = std.testing.allocator;
    var o = opts("", 8);
    o.sample_ratio = std.math.nan(f64);
    var t = try tracing.Tracing.init(allocator, std.testing.io, o);
    defer t.deinit();
    try std.testing.expectEqual(@as(f64, 1.0), t.sample_ratio);

    var o2 = opts("", 8);
    o2.sample_ratio = 7.5;
    var t2 = try tracing.Tracing.init(allocator, std.testing.io, o2);
    defer t2.deinit();
    try std.testing.expectEqual(@as(f64, 1.0), t2.sample_ratio);
}

test "tracing: OTLP 鉴权头按 k=v,k2=v2 解析并进入导出器" {
    const allocator = std.testing.allocator;
    var o = opts("http://127.0.0.1:1/v1/traces", 8);
    o.headers_csv = "Authorization=Bearer tok, X-Scope=org1";
    o.service_version = "1.2.3";
    o.deployment_environment = "prod";
    var t = try tracing.Tracing.init(allocator, std.testing.io, o);
    defer t.deinit();

    try std.testing.expectEqual(@as(usize, 2), t.exporter.?.headers.len);
    try std.testing.expectEqualStrings("Authorization", t.exporter.?.headers[0].name);
    try std.testing.expectEqualStrings("Bearer tok", t.exporter.?.headers[0].value);
    try std.testing.expectEqualStrings("1.2.3", t.exporter.?.service_version);
    try std.testing.expectEqualStrings("prod", t.exporter.?.deployment_environment);
}

test "tracing: 下游抛错 → span 记 ERROR，仍不拦错误上抛" {
    const allocator = std.testing.allocator;
    var t = try tracing.Tracing.init(allocator, std.testing.io, opts("http://127.0.0.1:1/v1/traces", 8));
    defer t.deinit();

    const mw = t.middleware();
    var ctx = try initCtx(allocator);
    defer ctx.deinit();
    try std.testing.expectError(error.Boom, mw.func(&ctx, boomNext, mw.user_data));
    try std.testing.expectEqual(@as(usize, 1), t.pending.items.len);
    const span = &t.pending.items[0];
    try std.testing.expectEqual(tracing.Tracer.Span.SpanStatus.ERROR, span.status);
    try std.testing.expectEqualStrings("Boom", span.status_message.?);
}

test "tracing: 队列有界，满了丢新的并计数" {
    const allocator = std.testing.allocator;
    var t = try tracing.Tracing.init(allocator, std.testing.io, opts("http://127.0.0.1:1/v1/traces", 1));
    defer t.deinit();

    const mw = t.middleware();
    var ctx1 = try initCtx(allocator);
    defer ctx1.deinit();
    try mw.func(&ctx1, okNext, mw.user_data);
    var ctx2 = try initCtx(allocator);
    defer ctx2.deinit();
    try mw.func(&ctx2, okNext, mw.user_data);

    try std.testing.expectEqual(@as(usize, 1), t.pending.items.len);
    try std.testing.expectEqual(@as(u64, 1), t.dropped.load(.monotonic));
}
