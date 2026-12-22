//! 租户级模块闸门：把 ModuleBinding 的「导航过滤」升级成真正的按租户启停。
//!
//! 判断依据是 AppModule.status（module 模块的注册表，按 tenant 存）：
//!   - 有该租户的 AppModule 行且 status == "disabled" → 403 模块未启用；
//!   - 没有任何行（未登记）→ 放行（向后兼容：老租户不会一夜之间全 403）；
//!   - active → 放行。
//!
//! 模块归属来自路由目录（RouteMeta.module / module_name）：router.finish() 后
//! 写入 CatalogSlot，本中间件挂在 JWT / 权限闸门之后按请求读。
//!
//! 读库失败 fail-open：模块闸门是「策略」不是「正确性」，不能因一次查询抖动
//! 把所有 API 打光；真正的 DB 错误会由后续 handler 按统一分类回 503。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const module_root = @import("modules/module/root.zig");
const auth_mw = @import("middleware_auth.zig");

const State = struct {
    var slot: ?*zigmodu.http.CatalogSlot = null;
    var svc: ?*module_root.service.ModuleService = null;
    var default_tenant_id: i64 = 1;
};

pub fn moduleGate(
    slot: *zigmodu.http.CatalogSlot,
    svc: *module_root.service.ModuleService,
    default_tenant_id: i64,
) http.Middleware {
    State.slot = slot;
    State.svc = svc;
    State.default_tenant_id = default_tenant_id;
    return .{ .func = gateFn, .user_data = null };
}

/// 给 app_proxy 的 legacy_prefix alias 用：某 path 在路由目录里的 module 归属
/// （§24 的 RouteMeta.module，如 "shop.catalog"）。没有匹配 → null。
pub fn catalogModuleFor(path: []const u8) ?[]const u8 {
    const slot = State.slot orelse return null;
    const cat = slot.get() orelse return null;
    return cat.moduleFor(path);
}

/// 旧路由的 auth 是否 public（legacy_prefix alias 时：旧路由 jwt 不验身份 → 按 public 处理）。
pub fn catalogAuthIsPublic(method: anytype, path: []const u8) bool {
    const slot = State.slot orelse return false;
    const cat = slot.get() orelse return false;
    return cat.isPublic(method, path);
}

fn gateFn(ctx: *http.Context, next: http.HandlerFn, _: ?*anyopaque) anyerror!void {
    const slot = State.slot orelse return next(ctx);
    const svc = State.svc orelse return next(ctx);
    const cat = slot.get() orelse return next(ctx);
    const mod = cat.moduleFor(ctx.path) orelse return next(ctx);

    const tid = auth_mw.authTenantId(ctx) orelse State.default_tenant_id;

    // 子模块（如 shop.catalog）→ 一级级往上查父模块（shop）：父级停用也 403。
    // 命名约定 "<module>.<sub>"（RouteMeta.module 指定）；无 '.' 时只查自身。
    var cur = mod;
    while (true) {
        const enabled = svc.isEnabled(tid, cur) catch |err| {
            std.log.warn("[module-gate] 读模块状态失败 tenant={d} module={s} err={s}（fail-open）", .{ tid, cur, @errorName(err) });
            return next(ctx);
        };
        if (!enabled) {
            try ctx.sendErrorResponse(403, 403, "模块未启用，请联系管理员");
            return;
        }
        const dot = std.mem.lastIndexOfScalar(u8, cur, '.') orelse break;
        cur = cur[0..dot];
    }
    try next(ctx);
}
