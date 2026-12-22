//! Admin-facing checkin API — 查看账号的签到记录。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const mw = @import("../../apps_core.zig").middleware.auth;
const user_svc = @import("../../apps_core.zig").user.service;
const audit_svc = @import("../../apps_core.zig").audit.service;

const service = @import("service.zig");
const db_error = @import("../../apps_core.zig").middleware.db_error;
const shared_api_auth = @import("../shared/api_auth.zig");

const RecordDto = struct {
    id: i64,
    account_id: i64,
    openid: []const u8,
    checkin_day: i64,
    points: i64,
    created_at: i64,
};

fn toDto(row: service.CheckinRecordRow) RecordDto {
    return .{
        .id = row.id,
        .account_id = row.account_id,
        .openid = row.openid,
        .checkin_day = row.checkin_day,
        .points = row.points,
        .created_at = row.created_at,
    };
}

pub fn CheckinApi(comptime Service: type, comptime UserService: type) type {
    return struct {
        const Self = @This();
        svc: *Service,
        user_svc: *UserService,
        audit: *audit_svc.AuditService,
        default_tenant_id: i64,

        pub const module_name = "checkin";
        pub const nest: []const []const u8 = &.{};
        pub const State = Self;

        pub const routes: []const http.RouteSpec(Self) = &.{
            .{ .method = .GET, .path = "checkin/records", .handler = http.wrapHandler(Self, list), .meta = .{ .permission = "checkin:read" } },
        };

        pub fn init(svc: *Service, users: *UserService, audit: *audit_svc.AuditService, default_tenant_id: i64) Self {
            return .{ .svc = svc, .user_svc = users, .audit = audit, .default_tenant_id = default_tenant_id };
        }

        /// Sets the `audit_actor` context attribute from the authenticated user.
        fn setAuditActor(ctx: *http.Context, self: *Self) !void {
            return shared_api_auth.setAuditActor(Self, ctx, self);
        }

        fn list(ctx: *http.Context) !void {
            const self: *Self = @ptrCast(@alignCast(ctx.user_data orelse return error.UnexpectedError));
            try setAuditActor(ctx, self);
            const tid = mw.authTenantIdOrDefault(ctx, self.default_tenant_id);

            const account_raw = ctx.queryParam("account_id") orelse {
                try ctx.sendErrorResponse(400, 400, "缺少 account_id");
                return;
            };
            const account_id = std.fmt.parseInt(i64, account_raw, 10) catch {
                try ctx.sendErrorResponse(400, 400, "无效的 account_id");
                return;
            };
            const params = zigmodu.http.PageParams.parse(ctx, .{ .max_page_size = 100 });
            var result = self.svc.list(params.page, params.page_size, tid, account_id) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            defer result.free(self.svc.allocator);

            const dtos = try zigmodu.http.Extract.toDtoList(ctx.allocator, result.items, RecordDto, toDto);
            try zigmodu.http.sendPaged(ctx, dtos, @intCast(result.total), params, .ruoyi);
        }
    };
}

pub const DefaultCheckinApi = CheckinApi(service.CheckinService, user_svc.UserService);
