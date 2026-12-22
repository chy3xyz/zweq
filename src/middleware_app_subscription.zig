//! Caddy 式 builtin App 的订阅闸门：宿主路由目录的 `RouteMeta.module`
//! （如 shop.content / shop.catalog）反查 builtin 注册表；命中某 builtin
//! App → 懒 ensure App 行 + 默认 plan → 查 AppSubscription，未订阅 / 已过期 → 402。
//!
//! 顺序：挂在 JWT / permissionGate 之后、module_gate 之前（注册顺序 = 执行
//! 顺序）；订阅通过后才轮到 module gate 的 403（模块停用）。
//! 第三方 sidecar App 仍走 app_proxy 自己的订阅闸门（本中间件不命中）。
//! 读库失败 fail-open（与 module_gate 一致）：策略闸门不因查询抖动打光 API。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const apps = @import("modules/app_platform/root.zig");
const auth_mw = @import("middleware_auth.zig");

const State = struct {
    var slot: ?*zigmodu.http.CatalogSlot = null;
    var svc: ?*apps.service.AppsService = null;
    var default_tenant_id: i64 = 1;
};

pub fn builtinSubscriptionGate(
    slot: *zigmodu.http.CatalogSlot,
    svc: *apps.service.AppsService,
    default_tenant_id: i64,
) http.Middleware {
    State.slot = slot;
    State.svc = svc;
    State.default_tenant_id = default_tenant_id;
    return .{ .func = gateFn, .user_data = null };
}

fn gateFn(ctx: *http.Context, next: http.HandlerFn, _: ?*anyopaque) anyerror!void {
    const slot = State.slot orelse return next(ctx);
    const svc = State.svc orelse return next(ctx);
    const cat = slot.get() orelse return next(ctx);
    const mod = cat.moduleFor(ctx.path) orelse return next(ctx);
    const app = apps.builtin.byHostModule(mod) orelse return next(ctx);
    // app 身份进 request context：request_log 的 JSON 行会带上 app 字段（按 App 过滤日志）。
    try ctx.setAttr("app", app.slug);
    try ctx.setAttr("app_module", mod);

    const tid = auth_mw.authTenantId(ctx) orelse State.default_tenant_id;
    // 懒 ensure：App 行 + legacy 默认 plan（不自动订阅）。
    apps.service.ensureBuiltinApp(ctx.allocator, svc, tid, app.slug);

    const active = svc.isActive(tid, app.slug) catch |err| {
        std.log.warn("[app-subscription] 读订阅状态失败 tenant={d} slug={s} err={s}（fail-open）", .{ tid, app.slug, @errorName(err) });
        return next(ctx);
    };
    if (!active) {
        try ctx.sendErrorResponse(402, 402, "未订阅该 App 或订阅已过期，请先开通");
        return;
    }

    // 套餐按 module 授权（与 app_proxy 同语义）：plan.modules 逗号分隔，空 = 全部。
    if (svc.getSubscription(tid, app.slug) catch null) |sub| {
        defer sub.free(svc.allocator);
        if (svc.getPlan(tid, app.slug, sub.plan_code) catch null) |plan| {
            defer plan.free(svc.allocator);
            if (plan.modules.len > 0 and !csvHas(plan.modules, moduleNameFor(app, mod))) {
                try ctx.sendErrorResponse(403, 403, "当前套餐未包含该模块");
                return;
            }
        }
    }
    try next(ctx);
}

/// RouteMeta.module（如 shop.catalog）→ builtin module 名（如 catalog；plan.modules 用它）。
fn moduleNameFor(app: apps.builtin.BuiltinApp, host_module: []const u8) []const u8 {
    for (app.modules) |m| {
        if (std.mem.eql(u8, m.host_module, host_module)) return m.name;
    }
    return "";
}

fn csvHas(list: []const u8, name: []const u8) bool {
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |part| {
        const t = std.mem.trim(u8, part, " \t");
        if (std.mem.eql(u8, t, name)) return true;
    }
    return false;
}
