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
const apps = @import("modules/app_platform/root.zig");
const auth_mw = @import("middleware_auth.zig");
const mw_rate = @import("middleware_rate_limit.zig");
const url_guard = @import("http/url_guard.zig");

const PREFIX = "/api/v1/apps/";

/// app 查找的 TTL 缓存（5s）：proxy 每请求要查 App 行 + 订阅（2 次 DB 查询）。
/// 只缓存 App 行（状态/base_url/secret 等，5s 内变更生效）；订阅有效期不缓存
/// （取消/过期必须立刻生效）。
const CACHE_SLOTS = 32;
const CACHE_TTL_MS: i64 = 5_000;

const AppCacheSlot = struct {
    row: apps.service.AppRow,
    expires_ms: i64,
};

var app_cache: [CACHE_SLOTS]?AppCacheSlot = @splat(null);
var app_cache_mutex: std.Io.Mutex = .init;

// ── legacy_prefix alias（过渡期旧路径 → app 的 /x/<module>/...）─────────────
const LegacyAliasEnt = struct { prefix: []u8, slug: []u8 };
var legacy_cache: std.ArrayList(LegacyAliasEnt) = .empty;
var legacy_cache_tenant: i64 = -1;
var legacy_cache_ms: i64 = -1;
var legacy_cache_mutex: std.Io.Mutex = .init;

fn clearLegacyCache(allocator: std.mem.Allocator) void {
    for (legacy_cache.items) |e| {
        allocator.free(e.prefix);
        allocator.free(e.slug);
    }
    legacy_cache.clearRetainingCapacity();
    legacy_cache_tenant = -1;
    legacy_cache_ms = -1;
}

const LegacyHit = struct { slug: []const u8, tail: []const u8 };

/// 旧路径（如 /api/v1/shop/products）→ 装了 legacy_prefix 的 app 的 (slug, tail)。
/// 每 5s 按租户重建一次别名表；module 名取旧路由目录的 RouteMeta.module（shop.catalog → catalog）。
fn legacyAliasLookup(allocator: std.mem.Allocator, svc: *apps.service.AppsService, tid: i64, path: []const u8) ?LegacyHit {
    const now = zigmodu.time.monotonicNowMilliseconds();
    legacy_cache_mutex.lockUncancelable(svc.io);
    defer legacy_cache_mutex.unlock(svc.io);

    if (legacy_cache_tenant != tid or legacy_cache_ms < 0 or now - legacy_cache_ms > 5000) {
        clearLegacyCache(svc.allocator);
        legacy_cache_tenant = tid;
        legacy_cache_ms = now;
        const rows = svc.list(tid) catch return null;
        defer {
            for (rows) |r| r.free(svc.allocator);
            svc.allocator.free(rows);
        }
        for (rows) |row| {
            if (!std.mem.eql(u8, row.status, "active")) continue;
            var parsed = apps.manifest.parse(svc.allocator, row.manifest, row.slug) catch continue;
            defer parsed.deinit();
            if (parsed.value.legacy_prefix.len == 0) continue;
            const pfx = svc.allocator.dupe(u8, parsed.value.legacy_prefix) catch continue;
            const sl = svc.allocator.dupe(u8, row.slug) catch {
                svc.allocator.free(pfx);
                continue;
            };
            legacy_cache.append(svc.allocator, .{ .prefix = pfx, .slug = sl }) catch {
                svc.allocator.free(pfx);
                svc.allocator.free(sl);
                continue;
            };
        }
    }

    for (legacy_cache.items) |e| {
        if (!std.mem.startsWith(u8, path, e.prefix)) continue;
        if (path.len == e.prefix.len or path[e.prefix.len] != '/') continue;
        const old_mod = @import("middleware_module_gate.zig").catalogModuleFor(path) orelse {
            continue;
        };
        const dot = std.mem.lastIndexOfScalar(u8, old_mod, '.') orelse continue;
        const mod = old_mod[dot + 1 ..];
        // 只有该 app manifest 声明了这个 module 才走 alias；否则交回旧路由。
        const app_opt = svc.get(tid, e.slug) catch null;
        const app_row = app_opt orelse {
            continue;
        };
        defer app_row.free(svc.allocator);
        var pp = apps.manifest.parse(allocator, app_row.manifest, e.slug) catch continue;
        defer pp.deinit();
        var declared = false;
        for (pp.value.modules) |m| {
            if (std.mem.eql(u8, m.name, mod)) {
                declared = true;
                break;
            }
        }
        if (!declared) {
            continue;
        }
        const rest = path[e.prefix.len + 1 ..];
        const tail = std.fmt.allocPrint(allocator, "{s}/{s}", .{ mod, rest }) catch return null;
        const slug = allocator.dupe(u8, e.slug) catch {
            allocator.free(tail);
            return null;
        };
        return .{ .slug = slug, .tail = tail };
    }
    return null;
}

fn cloneAppRow(allocator: std.mem.Allocator, r: apps.service.AppRow) !apps.service.AppRow {
    const slug = try allocator.dupe(u8, r.slug);
    errdefer allocator.free(slug);
    const name = try allocator.dupe(u8, r.name);
    errdefer allocator.free(name);
    const version = try allocator.dupe(u8, r.version);
    errdefer allocator.free(version);
    const description = try allocator.dupe(u8, r.description);
    errdefer allocator.free(description);
    const base_url = try allocator.dupe(u8, r.base_url);
    errdefer allocator.free(base_url);
    const secret = try allocator.dupe(u8, r.secret);
    errdefer allocator.free(secret);
    const status = try allocator.dupe(u8, r.status);
    errdefer allocator.free(status);
    const manifest = try allocator.dupe(u8, r.manifest);
    errdefer allocator.free(manifest);
    const install_state = try allocator.dupe(u8, r.install_state);
    errdefer allocator.free(install_state);
    const install_error = try allocator.dupe(u8, r.install_error);
    errdefer allocator.free(install_error);
    return .{
        .id = r.id,
        .tenant_id = r.tenant_id,
        .slug = slug,
        .name = name,
        .version = version,
        .description = description,
        .base_url = base_url,
        .secret = secret,
        .status = status,
        .trial_days = r.trial_days,
        .manifest = manifest,
        .install_state = install_state,
        .install_error = install_error,
        .created_at = r.created_at,
        .updated_at = r.updated_at,
    };
}

/// 释放 app 行缓存（停机时由 main 调用，避免 SafeAllocator 报泄漏）。
pub fn deinitCache(allocator: std.mem.Allocator) void {
    for (app_cache, 0..) |slot_opt, i| {
        if (slot_opt) |slot| slot.row.free(allocator);
        app_cache[i] = null;
    }
    clearLegacyCache(allocator);
    legacy_cache.deinit(allocator);
}

fn cacheLookupApp(allocator: std.mem.Allocator, io: std.Io, tid: i64, slug: []const u8, now_ms: i64) ?apps.service.AppRow {
    app_cache_mutex.lockUncancelable(io);
    defer app_cache_mutex.unlock(io);
    for (app_cache) |slot_opt| {
        if (slot_opt) |slot| {
            if (slot.row.tenant_id == tid and std.mem.eql(u8, slot.row.slug, slug) and slot.expires_ms > now_ms) {
                return cloneAppRow(allocator, slot.row) catch null;
            }
        }
    }
    return null;
}

fn cacheStoreApp(allocator: std.mem.Allocator, io: std.Io, row: apps.service.AppRow, now_ms: i64) void {
    app_cache_mutex.lockUncancelable(io);
    defer app_cache_mutex.unlock(io);
    var hit: ?usize = null;
    var free_idx: ?usize = null;
    for (app_cache, 0..) |slot_opt, i| {
        if (slot_opt) |slot| {
            if (slot.row.tenant_id == row.tenant_id and std.mem.eql(u8, slot.row.slug, row.slug)) {
                hit = i;
                break;
            }
        } else if (free_idx == null) {
            free_idx = i;
        }
    }
    const target = hit orelse free_idx orelse 0;
    const clone = cloneAppRow(allocator, row) catch return;
    if (app_cache[target]) |old| old.row.free(allocator);
    app_cache[target] = .{ .row = clone, .expires_ms = now_ms + CACHE_TTL_MS };
}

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
            const lim = r.getOrCreateForClient(ip, limiter.max, limiter.refill_rate) catch {
                // 与 middleware_rate_limit 同体例：fail-open 不能静默放行 —— warn + 后端错误计数（/metrics 可见）。
                _ = mw_rate.backend_errors_open_total.fetchAdd(1, .monotonic);
                std.log.warn("[rate_limit] registry 错误，按 fail-open 策略放行: rule=app-proxy", .{});
                break :blk true;
            };
            break :blk lim.tryAcquire();
        },
        .redis => |redis| blk: {
            var rl = zigmodu.data.redis_rate_limit.RateLimiter.init(redis);
            break :blk rl.allow(ip, limiter.max, limiter.window_seconds) catch {
                _ = mw_rate.backend_errors_open_total.fetchAdd(1, .monotonic);
                std.log.warn("[rate_limit] redis 错误，按 fail-open 策略放行: rule=app-proxy", .{});
                break :blk true;
            };
        },
    };
}

/// 把 jwt 中间件包一层：app 的 public module 路径
/// （/api/v1/apps/{slug}/x/{module}/... 且 manifest.modules[].access == "public"）
/// 跳过 JWT；其余仍走原 jwt 中间件（租户 JWT + apps:use）。
pub fn appPublicJwtBypass(jwt: http.Middleware, svc: *apps.service.AppsService, default_tenant_id: i64) http.Middleware {
    const St = struct { jwt: http.Middleware, svc: *apps.service.AppsService, default_tenant_id: i64 };
    const st = std.heap.page_allocator.create(St) catch return jwt;
    st.* = .{ .jwt = jwt, .svc = svc, .default_tenant_id = default_tenant_id };
    return .{ .func = publicJwtFn, .user_data = st };
}

fn publicJwtFn(ctx: *http.Context, next: http.HandlerFn, ud: ?*anyopaque) anyerror!void {
    const St = struct { jwt: http.Middleware, svc: *apps.service.AppsService, default_tenant_id: i64 };
    const st: *St = @ptrCast(@alignCast(ud orelse return next(ctx)));
    const raw = ctx.raw_path;
    if (std.mem.startsWith(u8, raw, PREFIX)) {
        const rest = raw[PREFIX.len..];
        if (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
            const slug = rest[0..slash];
            const after = rest[slash..];
            if (std.mem.startsWith(u8, after, "/x/")) {
                const tail = after[3..];
                const seg_end = std.mem.indexOfAny(u8, tail, "/?") orelse tail.len;
                const mod_name = tail[0..seg_end];
                if (st.svc.get(st.default_tenant_id, slug) catch null) |app| {
                    defer app.free(st.svc.allocator);
                    if (apps.manifest.parse(ctx.allocator, app.manifest, slug)) |parsed| {
                        defer parsed.deinit();
                        for (parsed.value.modules) |mod| {
                            if (std.mem.eql(u8, mod.name, mod_name) and std.mem.eql(u8, mod.access, "public")) {
                                return next(ctx);
                            }
                        }
                    } else |_| {}
                }
            }
        }
    }
    return st.jwt.func(ctx, next, st.jwt.user_data);
}

fn proxyFn(ctx: *http.Context, next: http.HandlerFn, _: ?*anyopaque) anyerror!void {
    const raw = ctx.raw_path;
    const svc = State.svc orelse return next(ctx);
    const tid = auth_mw.authTenantId(ctx) orelse State.default_tenant_id;

    var slug: []const u8 = "";
    var tail: []const u8 = "";
    var legacy_public = false;
    if (std.mem.startsWith(u8, raw, PREFIX)) {
        const rest = raw[PREFIX.len..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return next(ctx);
        slug = rest[0..slash];
        const after = rest[slash..];
        if (after.len < 3 or !std.mem.startsWith(u8, after, "/x/")) return next(ctx);
        tail = after[3..];
    } else {
        // legacy_prefix alias：旧路径（/api/v1/shop/...）→ 该 app 的 /x/<module>/...
        const hit = legacyAliasLookup(ctx.allocator, svc, tid, ctx.path) orelse return next(ctx);
        slug = hit.slug;
        tail = hit.tail;
        // 旧路由若 .auth = .public 则 jwt 中间件没验身份（ctx 无权限）→ 按 public 处理。
        if (@import("middleware_module_gate.zig").catalogAuthIsPublic(ctx.method, ctx.path)) legacy_public = true;
    }

    const now_ms = zigmodu.time.monotonicNowMilliseconds();
    var app_opt = cacheLookupApp(svc.allocator, svc.io, tid, slug, now_ms);
    if (app_opt == null) {
        app_opt = svc.get(tid, slug) catch |err| {
            std.log.warn("[app-proxy] 查 App 失败 slug={s} err={s}", .{ slug, @errorName(err) });
            return next(ctx);
        };
        if (app_opt) |row| cacheStoreApp(svc.allocator, svc.io, row, now_ms);
    }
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

    // module gate：manifest 声明了 modules 时，代理尾部第一段 = module 名；
    // 必须是已声明且已启用的 module（legacy manifest 无 modules → 跳过）。
    var app_access: []const u8 = "tenant";
    if (apps.manifest.parse(ctx.allocator, app.manifest, slug)) |parsed| {
        defer parsed.deinit();
        if (parsed.value.modules.len > 0) {
            const seg_end = std.mem.indexOfAny(u8, tail, "/?") orelse tail.len;
            const mod_name = tail[0..seg_end];
            var declared = false;
            for (parsed.value.modules) |mod| {
                if (std.mem.eql(u8, mod.name, mod_name)) {
                    declared = true;
                    app_access = mod.access;
                    break;
                }
            }
            if (!declared) {
                _ = proxy_blocked_total.fetchAdd(1, .monotonic);
                try ctx.sendErrorResponse(404, 404, "未知模块");
                return;
            }
            const enabled = svc.isModuleEnabled(tid, slug, mod_name) catch true; // fail-open（同 module_gate）
            if (!enabled) {
                _ = proxy_blocked_total.fetchAdd(1, .monotonic);
                try ctx.sendErrorResponse(403, 403, "模块未启用");
                return;
            }

            // depends_on：依赖的 module 也必须启用（只查直接依赖；manifest 已校验无环）。
            for (parsed.value.modules) |mm| {
                if (std.mem.eql(u8, mm.name, mod_name)) {
                    for (mm.depends_on) |dep| {
                        const dep_enabled = svc.isModuleEnabled(tid, slug, dep) catch true;
                        if (!dep_enabled) {
                            _ = proxy_blocked_total.fetchAdd(1, .monotonic);
                            try ctx.sendErrorResponse(403, 403, "依赖的模块未启用");
                            return;
                        }
                    }
                    break;
                }
            }

            // 套餐是否包含该 module：plan.modules 逗号分隔，空 = 全部；找不到 plan（如 trial）→ 放行。
            if (svc.getSubscription(tid, slug) catch null) |sub| {
                defer sub.free(svc.allocator);
                if (svc.getPlan(tid, slug, sub.plan_code) catch null) |plan| {
                    defer plan.free(svc.allocator);
                    if (plan.modules.len > 0 and !csvHas(plan.modules, mod_name)) {
                        _ = proxy_blocked_total.fetchAdd(1, .monotonic);
                        try ctx.sendErrorResponse(403, 403, "当前套餐未包含该模块");
                        return;
                    }
                }
            }
        }
    } else |_| {}

    // 访问模型（原 apps:use 权限闸按 module.access 分流）：
    //  tenant → 租户 JWT + apps:use；user → 登录即可；public → 匿名可访问（订阅闸门已在上面过）。
    if (std.mem.eql(u8, app_access, "public") or legacy_public) {
        // 匿名入口
    } else if (std.mem.eql(u8, app_access, "user")) {
        if (ctx.userIdInt(i64) == null) {
            _ = proxy_blocked_total.fetchAdd(1, .monotonic);
            try ctx.sendErrorResponse(401, 401, "需要登录");
            return;
        }
    } else if (!ctx.permissionMatches("apps:use")) {
        _ = proxy_blocked_total.fetchAdd(1, .monotonic);
        try ctx.sendErrorResponse(403, 403, "无该 App 的调用权限（apps:use）");
        return;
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
    // sidecar 调宿主 bridge 的回调地址提示（ZWEQ_APP_HOST_BASE 优先；此头兜底）。
    if (ctx.header("host")) |host_hdr| req.setHeader("X-Zweq-Host", host_hdr) catch {};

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

fn csvHas(list: []const u8, name: []const u8) bool {
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |part| {
        const t = std.mem.trim(u8, part, " \t");
        if (std.mem.eql(u8, t, name)) return true;
    }
    return false;
}
