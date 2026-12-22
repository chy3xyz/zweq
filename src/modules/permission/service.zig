//! Permission service — role CRUD, permission grants, user-role binding.
//! No HTTP/SQL leakage.

const std = @import("std");
const zigmodu = @import("zmodu");
const persist = @import("persistence.zig");

/// 跨模块公开面（zmodu Module.public）：其他模块只借用 Store 的**类型**（DI 字段），
/// 不直接调 persistence；查询/写仍走本模块的 service 方法。
pub const RoleStore = persist.RoleStore;

/// 公开面：app manifest 权限码补种（原 seed.zig 仅供模块内部与 app_platform 调用；
/// 经 service.zig 统一暴露，外部模块不直接 import seed.zig）。
pub const ensureAppPermissions = @import("seed.zig").ensureAppPermissions;
const db_mod = @import("../../db.zig");
const permission_cache = @import("../../middleware_permission_cache.zig");

pub const RoleRow = persist.RoleRow;
pub const PermissionRow = persist.PermissionRow;
pub const RoleListResult = persist.RoleListResult;
pub const PermissionListResult = persist.PermissionListResult;

pub const PermissionError = error{
    InvalidName,
    InvalidCode,
    NotFound,
    Unexpected,
    ServiceUnavailable,
    Conflict,
    InvalidRequest,
};

/// WeEngine role codes.
pub fn validCode(code: []const u8) bool {
    return std.mem.eql(u8, code, "founder") or
        std.mem.eql(u8, code, "admin") or
        std.mem.eql(u8, code, "operator");
}

pub const RoleService = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    store: *persist.RoleStore,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, store: *persist.RoleStore) RoleService {
        return .{ .allocator = allocator, .io = io, .store = store };
    }

    fn now(self: *RoleService) i64 {
        return zigmodu.time.wallClockSeconds(self.io);
    }

    pub fn create(self: *RoleService, tenant_id: i64, name: []const u8, code: []const u8, description: []const u8) PermissionError!i64 {
        if (std.mem.trim(u8, name, " \t").len == 0) return error.InvalidName;
        if (!validCode(code)) return error.InvalidCode;
        const id = self.store.createRole(tenant_id, name, code, description, self.now()) catch |db_err| return db_mod.toServiceError(db_err);
        permission_cache.invalidate();
        return id;
    }

    pub fn get(self: *RoleService, id: i64) PermissionError!?RoleRow {
        return self.store.getRoleById(id) catch |db_err| return db_mod.toServiceError(db_err);
    }

    pub fn list(self: *RoleService, page: usize, page_size: usize, tenant_id: ?i64) PermissionError!RoleListResult {
        return self.store.listRoles(page, page_size, tenant_id) catch |db_err| return db_mod.toServiceError(db_err);
    }

    pub fn update(self: *RoleService, id: i64, name: []const u8, code: []const u8, description: []const u8) PermissionError!bool {
        if (std.mem.trim(u8, name, " \t").len == 0) return error.InvalidName;
        if (!validCode(code)) return error.InvalidCode;
        const ok = self.store.updateRole(id, name, code, description, self.now()) catch |db_err| return db_mod.toServiceError(db_err);
        permission_cache.invalidate();
        return ok;
    }

    pub fn delete(self: *RoleService, id: i64) PermissionError!void {
        self.store.deleteRole(id) catch |db_err| return db_mod.toServiceError(db_err);
        permission_cache.invalidate();
    }

    pub fn grant(self: *RoleService, tenant_id: i64, account_id: i64, module: []const u8, action: []const u8) PermissionError!i64 {
        if (std.mem.trim(u8, module, " \t").len == 0 or std.mem.trim(u8, action, " \t").len == 0) return error.InvalidName;
        const id = self.store.createPermission(tenant_id, account_id, module, action, self.now()) catch |db_err| return db_mod.toServiceError(db_err);
        permission_cache.invalidate();
        return id;
    }

    pub fn listPermissions(self: *RoleService, page: usize, page_size: usize, tenant_id: ?i64, account_id: ?i64) PermissionError!PermissionListResult {
        return self.store.listPermissions(page, page_size, tenant_id, account_id) catch |db_err| return db_mod.toServiceError(db_err);
    }

    pub fn revoke(self: *RoleService, id: i64) PermissionError!void {
        self.store.deletePermission(id) catch |db_err| return db_mod.toServiceError(db_err);
        permission_cache.invalidate();
    }

    pub fn assignRole(self: *RoleService, tenant_id: i64, user_id: i64, role_id: i64) PermissionError!i64 {
        const id = self.store.assignRole(tenant_id, user_id, role_id, self.now()) catch |db_err| return db_mod.toServiceError(db_err);
        permission_cache.invalidate();
        return id;
    }

    pub fn listRolesForUser(self: *RoleService, user_id: i64) PermissionError![]persist.UserRoleRow {
        return self.store.listRolesForUser(user_id) catch |db_err| return db_mod.toServiceError(db_err);
    }

    pub fn bindPermission(self: *RoleService, tenant_id: i64, role_id: i64, permission_id: i64) PermissionError!i64 {
        const id = self.store.bindPermission(tenant_id, role_id, permission_id, self.now()) catch |db_err| return db_mod.toServiceError(db_err);
        permission_cache.invalidate();
        return id;
    }

    pub fn unbindPermission(self: *RoleService, role_id: i64, permission_id: i64) PermissionError!void {
        self.store.unbindPermission(role_id, permission_id) catch |db_err| return db_mod.toServiceError(db_err);
        permission_cache.invalidate();
    }

    pub fn listPermissionsForRole(self: *RoleService, role_id: i64) PermissionError![]persist.PermissionRow {
        return self.store.listPermissionsForRole(role_id) catch |db_err| return db_mod.toServiceError(db_err);
    }

    pub fn collectPermissionCodes(self: *RoleService, allocator: std.mem.Allocator, user_id: i64) PermissionError![]u8 {
        return self.store.collectPermissionCodes(allocator, user_id) catch |db_err| return db_mod.toServiceError(db_err);
    }
};
