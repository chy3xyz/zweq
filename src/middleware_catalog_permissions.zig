//! Catalog-based RBAC permission loader.
//!
//! Bridges `role` / `user_role` / `role_permission` tables to zigmodu's
//! `jwtAuthFromCatalogWithPermissions` + `permissionGateWith(.rbac)`.
//! Effective codes: user.admin → "admin"; role codes; bound module:action.

const std = @import("std");
const zigmodu = @import("zmodu");
const permission = @import("modules/permission/root.zig");
const db_mod = @import("db.zig");
const permission_cache = @import("middleware_permission_cache.zig");

var g_store: ?*permission.persistence.RoleStore = null;

/// Initialize the loader with the shared role store. Call once at startup
/// after the store is fully initialized.
pub fn init(store: *permission.persistence.RoleStore) void {
    g_store = store;
}

fn storeRef() ?*permission.persistence.RoleStore {
    return g_store;
}

/// Split a CSV permission string into an owned slice of code strings.
pub fn splitCodes(allocator: std.mem.Allocator, csv: []const u8) ![][]const u8 {
    if (csv.len == 0) return try allocator.alloc([]const u8, 0);
    var parts = std.ArrayList([]const u8).empty;
    defer parts.deinit(allocator);
    var it = std.mem.splitScalar(u8, csv, ',');
    while (it.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t");
        if (trimmed.len == 0) continue;
        try parts.append(allocator, try allocator.dupe(u8, trimmed));
    }
    return try parts.toOwnedSlice(allocator);
}

/// Effective permission codes for a user id (owned slice of owned strings).
pub fn listCodes(allocator: std.mem.Allocator, user_id: i64) ![][]const u8 {
    const csv = try collectCodesCached(allocator, user_id);
    defer allocator.free(csv);
    return try splitCodes(allocator, csv);
}

/// 先查进程内权限缓存（permission_cache，仅 wiring 启用时非空），miss 再查库并回填。
fn collectCodesCached(allocator: std.mem.Allocator, user_id: i64) ![]u8 {
    if (permission_cache.get(allocator, user_id)) |cached| return cached;
    const store = storeRef() orelse return error.CatalogPermissionsNotInitialized;
    const fresh = try store.collectPermissionCodes(allocator, user_id);
    permission_cache.put(user_id, fresh);
    return fresh;
}

/// ZigModu `CatalogPermissionLoader` signature.
pub fn load(allocator: std.mem.Allocator, input: zigmodu.http.CatalogPermLoadInput) anyerror![]u8 {
    if (storeRef() == null) return error.CatalogPermissionsNotInitialized;
    const user_id = std.fmt.parseInt(i64, input.sub, 10) catch {
        return try allocator.dupe(u8, "");
    };
    // 容量类失败要留痕：上游框架会把 loader 的任何失败固定回 500（见 db.zig 的
    // noteCapacityFailure 注释），dbErrorGate 靠这个标记把 500 纠正成 503。
    return collectCodesCached(allocator, user_id) catch |err| {
        if (db_mod.isCapacityError(err)) db_mod.noteCapacityFailure();
        return err;
    };
}
