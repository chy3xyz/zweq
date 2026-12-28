//! Admin-facing cloud API — licenses (授权码) + marketplace (应用市场).
//!
//! 聚合出口：路由表与共享鉴权辅助在此；处理函数按子域混入
//! （license/api.zig / market/api.zig，正文逐字搬运）。

const zigmodu = @import("zmodu");
const http = zigmodu.http;
const mw = @import("../../middleware_auth.zig");
const user_svc = @import("../user/service.zig");
const audit_svc = @import("../audit/service.zig");
const service = @import("../../cloud_service.zig");

pub fn CloudApi(comptime Service: type, comptime UserService: type) type {
    return struct {
        const Self = @This();
        svc: *Service,
        user_svc: *UserService,
        audit: *audit_svc.AuditService,
        default_tenant_id: i64,

        pub const module_name = "cloud";
        pub const nest: []const []const u8 = &.{};
        pub const State = Self;

        pub const routes: []const http.RouteSpec(Self) = &.{
            .{ .method = .POST, .path = "cloud/licenses", .handler = http.wrapHandler(Self, generateLicense), .meta = .{ .permission = "cloud:write" } },
            .{ .method = .GET, .path = "cloud/licenses", .handler = http.wrapHandler(Self, listLicenses), .meta = .{ .permission = "cloud:read" } },
            .{ .method = .POST, .path = "cloud/licenses/{id}/revoke", .handler = http.wrapHandler(Self, revokeLicense), .meta = .{ .permission = "cloud:write" } },
            .{ .method = .POST, .path = "cloud/licenses/verify", .handler = http.wrapHandler(Self, verifyLicense), .meta = .{ .permission = "cloud:write" } },
            .{ .method = .GET, .path = "cloud/market", .handler = http.wrapHandler(Self, listMarket), .meta = .{ .permission = "cloud:read" } },
            .{ .method = .POST, .path = "cloud/market", .handler = http.wrapHandler(Self, publishPackage), .meta = .{ .permission = "cloud:write" } },
            .{ .method = .POST, .path = "cloud/market/{name}/install", .handler = http.wrapHandler(Self, installPackage), .meta = .{ .permission = "cloud:write" } },
            .{ .method = .POST, .path = "cloud/remote/verify", .handler = http.wrapHandler(Self, remoteVerify), .meta = .{ .permission = "cloud:write" } },
            .{ .method = .POST, .path = "cloud/remote/sync-market", .handler = http.wrapHandler(Self, remoteSyncMarket), .meta = .{ .permission = "cloud:write" } },
            .{ .method = .GET, .path = "cloud/tables", .handler = http.wrapHandler(Self, listDynamicTables), .meta = .{ .permission = "cloud:read" } },
            .{ .method = .GET, .path = "cloud/tables/{table}/rows", .handler = http.wrapHandler(Self, queryDynamicTable), .meta = .{ .permission = "cloud:read" } },
        };

        pub fn init(svc: *Service, users: *UserService, audit: *audit_svc.AuditService, default_tenant_id: i64) Self {
            return .{ .svc = svc, .user_svc = users, .audit = audit, .default_tenant_id = default_tenant_id };
        }

        /// Sets the `audit_actor` context attribute from the authenticated user.
        pub fn setAuditActor(ctx: *http.Context, self: *Self) !void {
            if (ctx.getAttr("audit_actor")) |a| {
                if (a.len > 0) return; // tokenVersionGuard 已查到同一行
            }
            const uid = ctx.userIdInt(i64) orelse return;
            const row_opt = self.user_svc.getUserById(uid) catch return;
            const row = row_opt orelse return;
            defer row.free(self.user_svc.store.allocator);
            try ctx.setAttr("audit_actor", row.name);
        }

        pub fn tenantScope(ctx: *http.Context, self: *Self) i64 {
            return mw.authTenantIdOrDefault(ctx, self.default_tenant_id);
        }

        // ── 处理函数按子域混入（正文见 license|market/api.zig）──────────
        const h_license = @import("license/api.zig").Mixin(Self);
        const h_market = @import("market/api.zig").Mixin(Self);

        pub const generateLicense = h_license.generateLicense;
        pub const listLicenses = h_license.listLicenses;
        pub const revokeLicense = h_license.revokeLicense;
        pub const verifyLicense = h_license.verifyLicense;
        pub const remoteVerify = h_license.remoteVerify;
        pub const listMarket = h_market.listMarket;
        pub const publishPackage = h_market.publishPackage;
        pub const installPackage = h_market.installPackage;
        pub const remoteSyncMarket = h_market.remoteSyncMarket;
        pub const listDynamicTables = h_market.listDynamicTables;
        pub const queryDynamicTable = h_market.queryDynamicTable;
    };
}

pub const DefaultCloudApi = CloudApi(service.CloudService, user_svc.UserService);
