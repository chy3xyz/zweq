//! App API — 共享辅助：auditDo / tenantScope / slugOf / sendErr（按资源组拆分自 api.zig 单体；处理函数正文逐字搬运）。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const mw = @import("../../middleware/auth.zig");
const audit_svc = @import("../audit/service.zig");
const manifest_mod = @import("manifest.zig");
const url_guard = @import("../../http/url_guard.zig");
const payment_service = @import("../payment/service.zig");
const setting_store_mod = @import("../setting/persistence.zig");
const permission_seed = @import("../permission/seed.zig");
const permission_persist = @import("../permission/persistence.zig");
const service = @import("service.zig");
const market_dto = @import("market_dto.zig");
const api_dto = @import("api_dto.zig");

pub fn Mixin(comptime ApiT: type) type {
    return struct {
        const Self = ApiT;

        pub fn auditDo(self: *Self, ctx: *http.Context, action: []const u8, det: []const u8) void {
            const a = self.audit orelse return;
            const uid = ctx.userIdInt(i64) orelse 0;
            a.log(uid, ctx.getAttr("audit_actor") orelse "", action, "app", 0, det, zigmodu.http.RequestUtil.getRealIp(ctx), true, tenantScope(ctx, self));
        }

        pub fn tenantScope(ctx: *http.Context, self: *Self) i64 {
            return mw.authTenantIdOrDefault(ctx, self.default_tenant_id);
        }

        pub fn slugOf(ctx: *http.Context) ?[]const u8 {
            return ctx.paramStr("slug") catch null;
        }

        pub fn sendErr(ctx: *http.Context, err: anyerror) !void {
            switch (err) {
                error.InvalidSlug => try ctx.sendErrorResponse(400, 400, "slug 只能包含小写字母、数字、-、_"),
                error.InvalidName => try ctx.sendErrorResponse(400, 400, "name 不能为空"),
                error.InvalidPlan => try ctx.sendErrorResponse(400, 400, "套餐不合法或不存在"),
                error.InvalidManifest => try ctx.sendErrorResponse(400, 400, "manifest 不合法（menus.label/href、permissions 的 module:action 等）"),
                error.NotFound => try ctx.sendErrorResponse(404, 404, "App 不存在"),
                error.AlreadySubscribed => try ctx.sendErrorResponse(409, 409, "已有有效订阅"),
                error.NoTrial => try ctx.sendErrorResponse(400, 400, "该 App 未提供试用"),
                else => {
                    const db_error = @import("../../middleware/db_error.zig");
                    try db_error.sendDbError(ctx, err);
                },
            }
        }
    };
}
