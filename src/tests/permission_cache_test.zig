//! 权限码缓存（src/middleware/permission_cache.zig）：命中 / RBAC 写操作失效。

const std = @import("common.zig").std;
const permission = @import("common.zig").permission;
const openMemory = @import("common.zig").openMemory;
const catalog_permissions = @import("../middleware/catalog_permissions.zig");
const permission_cache = @import("../middleware/permission_cache.zig");

test "permission cache: hit per user, invalidated on role change" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var r_store = permission.persistence.RoleStore.init(allocator, env.client);
    var r_svc = permission.service.RoleService.init(allocator, std.testing.io, &r_store);
    catalog_permissions.init(&r_store);
    permission_cache.enable(std.testing.io);
    defer permission_cache.disable();

    const role_id = try r_svc.create(1, "运营", "operator", "");
    const perm_id = try r_svc.grant(1, 0, "shop", "read");
    _ = try r_svc.bindPermission(1, role_id, perm_id);
    _ = try r_svc.assignRole(1, 42, role_id);

    const before = try catalog_permissions.listCodes(allocator, 42);
    defer {
        for (before) |c| allocator.free(c);
        allocator.free(before);
    }
    var saw_read = false;
    for (before) |c| {
        if (std.mem.eql(u8, c, "shop:read")) saw_read = true;
    }
    try std.testing.expect(saw_read);

    // Second call should hit cache and return the same codes.
    const cached = try catalog_permissions.listCodes(allocator, 42);
    defer {
        for (cached) |c| allocator.free(c);
        allocator.free(cached);
    }
    try std.testing.expectEqual(before.len, cached.len);

    // Granting a new permission via the service invalidates the cache → visible immediately.
    const perm2 = try r_svc.grant(1, 0, "shop", "write");
    _ = try r_svc.bindPermission(1, role_id, perm2);
    const after = try catalog_permissions.listCodes(allocator, 42);
    defer {
        for (after) |c| allocator.free(c);
        allocator.free(after);
    }
    var saw_write = false;
    for (after) |c| {
        if (std.mem.eql(u8, c, "shop:write")) saw_write = true;
    }
    try std.testing.expect(saw_write);
}
