//! license 子域 API：授权码签发 / 列表 / 撤销 / 校验 + 远端校验路由处理器
//! （拆分自原 CloudApi 单体，处理函数正文逐字搬运；共享辅助经 ApiT 调用）。

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const db_error = @import("../../../middleware_db_error.zig");
const host = @import("../../../cloud_service.zig");

const LicenseRow = host.LicenseRow;

const LicenseDto = struct {
    id: i64,
    license_key: []const u8,
    status: []const u8,
    expires_at: i64,
    created_at: i64,
};

fn toLicenseDto(row: LicenseRow) LicenseDto {
    return .{
        .id = row.id,
        .license_key = row.license_key,
        .status = row.status,
        .expires_at = row.expires_at,
        .created_at = row.created_at,
    };
}

const GenerateLicenseReq = struct {
    days: i64,
};

const VerifyLicenseReq = struct {
    key: []const u8,
};

const RemoteVerifyReq = struct {
    key: []const u8,
};

/// 混入宿主：对宿主成员（setAuditActor / tenantScope）的跨文件调用改写为 ApiT.xxx 形式。
pub fn Mixin(comptime ApiT: type) type {
    return struct {
        const Self = ApiT;

        pub fn generateLicense(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            try ApiT.setAuditActor(ctx, self);
            const admin_id = ctx.userIdInt(i64) orelse return;
            const tid = ApiT.tenantScope(ctx, self);

            const req = ctx.bindJson(GenerateLicenseReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            const row = self.svc.generateLicense(ctx.allocator, tid, req.days) catch |err| {
                const msg = switch (err) {
                    error.InvalidDays => "授权天数必须大于 0",
                    else => "操作失败",
                };
                try ctx.sendErrorResponse(400, 400, msg);
                return;
            };
            defer row.free(self.svc.allocator);
            var d1: [160]u8 = undefined;
            const det1 = try std.fmt.bufPrint(&d1, "生成授权码 {s} ({d}天)", .{ row.license_key, req.days });
            self.audit.log(admin_id, ctx.getAttr("audit_actor") orelse "", "cloud.license.issue", "cloud", row.id, det1, zigmodu.http.RequestUtil.getRealIp(ctx), true, tid);
            try ctx.okValue(toLicenseDto(row));
        }

        pub fn listLicenses(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            try ApiT.setAuditActor(ctx, self);
            const tid = ApiT.tenantScope(ctx, self);

            const params = zigmodu.http.PageParams.parse(ctx, .{ .max_page_size = 100 });
            var result = self.svc.listLicenses(params.page, params.page_size, tid) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            defer result.free(self.svc.allocator);
            const dtos = try zigmodu.http.Extract.toDtoList(ctx.allocator, result.items, LicenseDto, toLicenseDto);
            try zigmodu.http.sendPaged(ctx, dtos, @intCast(result.total), params, .ruoyi);
        }

        pub fn revokeLicense(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            try ApiT.setAuditActor(ctx, self);
            const admin_id = ctx.userIdInt(i64) orelse return;

            const id = ctx.paramInt(i64, "id") catch {
                try ctx.sendErrorResponse(400, 400, "无效的授权码 ID");
                return;
            };
            self.svc.revokeLicense(id) catch |db_err| {
                try db_error.sendDbError(ctx, db_err);
                return;
            };
            self.audit.log(admin_id, ctx.getAttr("audit_actor") orelse "", "cloud.license.revoke", "cloud", id, "撤销授权码", zigmodu.http.RequestUtil.getRealIp(ctx), true, ApiT.tenantScope(ctx, self));
            try ctx.ok("null");
        }

        pub fn verifyLicense(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            try ApiT.setAuditActor(ctx, self);
            const tid = ApiT.tenantScope(ctx, self);

            const req = ctx.bindJson(VerifyLicenseReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer ctx.allocator.free(req.key);
            const valid = self.svc.verifyLicense(tid, req.key) catch |err| {
                const reason = switch (err) {
                    error.InvalidLicense => "invalid",
                    error.LicenseExpired => "expired",
                    else => "error",
                };
                try ctx.okValue(.{ .valid = false, .reason = reason });
                return;
            };
            try ctx.okValue(.{ .valid = valid, .reason = "ok" });
        }

        pub fn remoteVerify(ctx: *http.Context) !void {
            const self = try ctx.state(Self);
            try ApiT.setAuditActor(ctx, self);
            const admin_id = ctx.userIdInt(i64) orelse return;

            const req = ctx.bindJson(RemoteVerifyReq) catch {
                try ctx.sendErrorResponse(400, 400, "请求体格式错误");
                return;
            };
            defer ctx.allocator.free(req.key);
            if (!self.svc.isRemote()) {
                try ctx.sendErrorResponse(400, 400, "未配置远端云服务（ZWEQ_CLOUD_REMOTE_URL）");
                return;
            }
            const valid = self.svc.verifyLicenseRemote(ctx.allocator, req.key) catch |err| {
                const reason = switch (err) {
                    error.InvalidLicense => "invalid",
                    error.LicenseExpired => "expired",
                    error.RemoteUnavailable => "remote_unavailable",
                    else => "error",
                };
                try ctx.okValue(.{ .valid = false, .reason = reason });
                return;
            };
            self.audit.log(admin_id, ctx.getAttr("audit_actor") orelse "", "cloud.remote.verify", "cloud", 0, "远端校验授权码", zigmodu.http.RequestUtil.getRealIp(ctx), true, ApiT.tenantScope(ctx, self));
            try ctx.okValue(.{ .valid = valid, .reason = "ok" });
        }
    };
}
