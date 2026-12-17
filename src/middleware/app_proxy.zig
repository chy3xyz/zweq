//! App 反向代理：/api/v1/apps/{slug}/x/{rest} → sidecar（App 自己的 HTTP 服务）。
//!
//! 这一层做四件事（都是宿主侧，App 不用重复做）：
//!   1. 解析 slug / 查 App 注册表（不存在 → 404，disabled → 404）；
//!   2. 订阅闸门：租户未订阅或已过期 → 402（提示先开通）；
//!   3. 权限：要求 apps:use（admin 角色在 seed 时已绑定 catalog 里的 apps:use）；
//!   4. 转发：带上身份头 + HMAC 签名（app.secret 非空时），透传 status/body/content-type。
//!
//! 这是全局中间件（不是路由 handler）：代理的目标路径是「一段任意尾巴」，
//! 编进 ComptimeRouter 不现实；未匹配路由也会跑全局中间件链，所以这里能兜住。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const apps = @import("../modules/apps/root.zig");
const auth_mw = @import("auth.zig");
const mw_rate = @import("rate_limit.zig");
const url_guard = @import("../http/url_guard.zig");

const PREFIX = "/api/v1/apps/";

/// /metrics 用的进程级计数器（与 rate_limit.rejections_total 同风格，只增）。
pub var proxy_requests_total = std.atomic.Value(u64).init(0);
pub var proxy_blocked_total = std.atomic.Value(u64).init(0);
pub var proxy_upstream_errors_total = std.atomic.Value(u64).init(0);

const State = struct {
    var svc: ?*apps.service.AppsService = null;
    var default_tenant_id: i64 = 1;
    var allow_private_base_url: bool = false;
    var limiter: ?*mw_rate.PerIpLimiter = null;
};

pub fn appProxy(
    svc: *apps.service.AppsService,
    default_tenant_id: i64,
    allow_private_base_url: bool,
    limiter: ?*mw_rate.PerIpLimiter,
) http.Middleware {
    State.svc = svc;
    State.default_tenant_id = default_tenant_id;
    State.allow_private_base_url = allow_private_base_url;
    State.limiter = limiter;
    return .{ .func = proxyFn, .user_data = null };
}

/// app proxy 的 per-IP 限流：与 mw_rate.perIpRateLimit 同语义（registry 令牌桶 /
/// redis 固定窗口），但只在命中 /api/v1/apps/{slug}/x/* 时计数——全局中间件不能
/// 直接挂 v1 scope 的 limiter（那条链只跑已匹配的路由）。内部错误 fail-open。
fn allowByRate(ctx: *http.Context, limiter: *mw_rate.PerIpLimiter) bool {
    const ip = zigmodu.http.RequestUtil.getRealIp(ctx);
    return switch (limiter.backend) {
        .registry => |r| blk: {
            const lim = r.getOrCreateForClient(ip, limiter.max, limiter.refill_rate) catch break :blk true;
            break :blk lim.tryAcquire();
        },
        .redis => |redis| blk: {
            var rl = zigmodu.data.redis_rate_limit.RateLimiter.init(redis);
            break :blk rl.allow(ip, limiter.max, limiter.window_seconds) catch true;
        },
    };
}

fn proxyFn(ctx: *http.Context, next: http.HandlerFn, _: ?*anyopaque) anyerror!void {
    const raw = ctx.raw_path;
    if (!std.mem.startsWith(u8, raw, PREFIX)) return next(ctx);
    const rest = raw[PREFIX.len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return next(ctx);
    const slug = rest[0..slash];
    const after = rest[slash..];
    if (after.len < 3 or !std.mem.startsWith(u8, after, "/x/")) return next(ctx);
    const tail = after[3..];

    const svc = State.svc orelse return next(ctx);
    const tid = auth_mw.authTenantId(ctx) orelse State.default_tenant_id;

    const app_opt = svc.get(tid, slug) catch |err| {
        std.log.warn("[app-proxy] 查 App 失败 slug={s} err={s}", .{ slug, @errorName(err) });
        return next(ctx);
    };
    const app = app_opt orelse {
        try ctx.sendErrorResponse(404, 404, "App 不存在");
        return;
    };
    defer app.free(svc.allocator);

    if (!std.mem.eql(u8, app.status, "active")) {
        try ctx.sendErrorResponse(404, 404, "App 已停用");
        return;
    }
    if (app.base_url.len == 0) {
        try ctx.sendErrorResponse(503, 503, "App 未配置 base_url");
        return;
    }

    // 订阅闸门：未开通 / 已过期 → 402。
    const active = svc.isActive(tid, slug) catch |err| {
        std.log.warn("[app-proxy] 查订阅失败 slug={s} err={s}", .{ slug, @errorName(err) });
        return next(ctx);
    };
    if (!active) {
        _ = proxy_blocked_total.fetchAdd(1, .monotonic);
        try ctx.sendErrorResponse(402, 402, "未订阅该 App 或订阅已过期，请先开通");
        return;
    }
    if (!ctx.permissionMatches("apps:use")) {
        _ = proxy_blocked_total.fetchAdd(1, .monotonic);
        try ctx.sendErrorResponse(403, 403, "无该 App 的调用权限（apps:use）");
        return;
    }

    // base_url 出站复核（注册时已校验，防存量数据绕过）。
    if (!State.allow_private_base_url and !url_guard.isAcceptableOutboundUrl(app.base_url)) {
        std.log.warn("[app-proxy] base_url 不在允许出站范围 slug={s}", .{slug});
        try ctx.sendErrorResponse(502, 502, "App base_url 不在允许的出站范围");
        return;
    }

    // 代理调用限流（per-IP）：proxy 是全局中间件、不走 v1 scope 的 limiter。
    if (State.limiter) |lim| {
        if (!allowByRate(ctx, lim)) {
            _ = proxy_blocked_total.fetchAdd(1, .monotonic);
            try ctx.sendErrorResponse(429, 429, "Too Many Requests");
            return;
        }
    }

    // 组装上游 URL：base_url + "/" + tail（tail 已含原查询串）。
    const base = std.mem.trimEnd(u8, app.base_url, "/");
    const url = std.fmt.allocPrint(ctx.allocator, "{s}/{s}", .{ base, tail }) catch {
        try ctx.sendErrorResponse(500, 500, "网关内部错误");
        return;
    };

    const ts_buf = std.fmt.allocPrint(ctx.allocator, "{d}", .{zigmodu.time.wallClockSeconds(svc.io)}) catch "";
    const user_id = ctx.userIdInt(i64) orelse 0;

    var client = zigmodu.http.HttpClient.init(svc.allocator, svc.io, 4, 10_000);
    defer client.deinit();
    var req = zigmodu.http.HttpClient.HttpRequest.init(ctx.allocator, ctx.method.toString(), url);
    defer req.deinit();

    // 身份头：App 可以信任宿主已经把 JWT 验过了。
    const hdr_tenant = std.fmt.allocPrint(ctx.allocator, "{d}", .{tid}) catch "";
    const hdr_user = std.fmt.allocPrint(ctx.allocator, "{d}", .{user_id}) catch "";
    req.setHeader("X-Zweq-Tenant", hdr_tenant) catch {};
    req.setHeader("X-Zweq-User", hdr_user) catch {};
    req.setHeader("X-Zweq-Slug", slug) catch {};
    req.setHeader("X-Zweq-Ts", ts_buf) catch {};

    if (app.secret.len > 0) {
        var mac: [32]u8 = undefined;
        const msg = std.fmt.allocPrint(ctx.allocator, "{s}\n{s}\n{s}\n{s}", .{ hdr_tenant, hdr_user, slug, ts_buf }) catch "";
        std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, msg, app.secret);
        const hex = std.fmt.bytesToHex(mac, .lower);
        req.setHeader("X-Zweq-Signature", &hex) catch {};
    }

    if (ctx.header("content-type")) |ct| req.setHeader("Content-Type", ct) catch {};
    if (ctx.body) |b| req.setBody(b) catch {};

    var resp = client.request(req) catch |err| {
        std.log.warn("[app-proxy] 上游不可达 slug={s} url={s} err={s}", .{ slug, url, @errorName(err) });
        _ = proxy_upstream_errors_total.fetchAdd(1, .monotonic);
        try ctx.sendErrorResponse(502, 502, "App 上游不可达");
        return;
    };
    defer resp.deinit();

    _ = proxy_requests_total.fetchAdd(1, .monotonic);
    try ctx.text(resp.status_code, resp.body);
    if (resp.headers.get("content-type")) |ct| {
        ctx.setHeader("Content-Type", ct) catch {};
    }
}
