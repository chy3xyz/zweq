//! Idempotent seed: default roles + catalog permissions + admin role bindings.

const std = @import("std");
const catalog = @import("catalog.zig");
const permission = @import("root.zig");

pub fn seedDefaults(allocator: std.mem.Allocator, io: std.Io, store: *permission.persistence.RoleStore, tenant_id: i64) !void {
    const now = @import("zmodu").time.wallClockSeconds(io);
    var svc = permission.service.RoleService.init(allocator, io, store);

    // ── Permissions (module:action) ───────────────────────────────
    var perm_ids = std.ArrayList(i64).empty;
    defer perm_ids.deinit(allocator);
    for (catalog.entries) |entry| {
        const existing = try findPermission(store, tenant_id, entry.module, entry.action);
        if (existing) |id| {
            try perm_ids.append(allocator, id);
        } else {
            const id = try svc.grant(tenant_id, 0, entry.module, entry.action);
            try perm_ids.append(allocator, id);
        }
    }

    // ── Built-in roles ────────────────────────────────────────────
    const founder_id = try ensureRole(&svc, allocator, tenant_id, "创始人", "founder", "站点创始人，拥有全部权限");
    const admin_id = try ensureRole(&svc, allocator, tenant_id, "管理员", "admin", "管理员，拥有全部权限");
    const operator_id = try ensureRole(&svc, allocator, tenant_id, "操作员", "operator", "日常运营，按绑定权限访问");

    // founder/admin → all catalog permissions
    for (perm_ids.items) |pid| {
        _ = try store.bindPermission(tenant_id, founder_id, pid, now);
        _ = try store.bindPermission(tenant_id, admin_id, pid, now);
    }

    // operator → read-only defaults (write 需手动绑定)
    for (catalog.entries) |entry| {
        if (!std.mem.eql(u8, entry.action, "read")) continue;
        if (try findPermission(store, tenant_id, entry.module, entry.action)) |pid| {
            _ = try store.bindPermission(tenant_id, operator_id, pid, now);
        }
    }

    std.log.info("[permission] catalog seeded ({d} permissions, roles founder/admin/operator)", .{perm_ids.items.len});
    @import("../../middleware/permission_cache.zig").invalidate();
}

fn findPermission(store: *permission.persistence.RoleStore, tenant_id: i64, module: []const u8, action: []const u8) !?i64 {
    var list = try store.listPermissions(1, 500, tenant_id, null);
    defer list.free(store.allocator);
    for (list.items) |p| {
        if (std.mem.eql(u8, p.module, module) and std.mem.eql(u8, p.action, action)) {
            return p.id;
        }
    }
    return null;
}

fn ensureRole(
    svc: *permission.service.RoleService,
    allocator: std.mem.Allocator,
    tenant_id: i64,
    name: []const u8,
    code: []const u8,
    description: []const u8,
) !i64 {
    var list = try svc.list(1, 100, tenant_id);
    defer list.free(allocator);
    for (list.items) |r| {
        if (std.mem.eql(u8, r.code, code)) return r.id;
    }
    return svc.create(tenant_id, name, code, description) catch |err| switch (err) {
        error.InvalidCode, error.InvalidName => {
            // Role may exist under different casing — lookup again.
            var again = try svc.list(1, 100, tenant_id);
            defer again.free(allocator);
            for (again.items) |r| {
                if (std.mem.eql(u8, r.code, code)) return r.id;
            }
            return error.Unexpected;
        },
        else => return err,
    };
}

/// App manifest 声明的权限码补种（幂等）：确保 permission 行存在并绑给
/// founder/admin（操作员等可在角色权限页手动绑定）。返回本次新增的权限数。
/// 权限码形如 `module:action`（`sanyuan:session:read` → module=sanyuan, action=session:read）。
pub fn ensureAppPermissions(
    allocator: std.mem.Allocator,
    io: std.Io,
    store: *permission.persistence.RoleStore,
    tenant_id: i64,
    codes: []const []const u8,
) !usize {
    const now = @import("zmodu").time.wallClockSeconds(io);
    var svc = permission.service.RoleService.init(allocator, io, store);
    const founder_id = try ensureRole(&svc, allocator, tenant_id, "创始人", "founder", "站点创始人，拥有全部权限");
    const admin_id = try ensureRole(&svc, allocator, tenant_id, "管理员", "admin", "管理员，拥有全部权限");
    var added: usize = 0;
    for (codes) |code| {
        const colon = std.mem.indexOfScalar(u8, code, ':') orelse continue;
        const module = code[0..colon];
        const action = code[colon + 1 ..];
        if (module.len == 0 or action.len == 0) continue;
        const pid = if (try findPermission(store, tenant_id, module, action)) |id| id else blk: {
            added += 1;
            break :blk try svc.grant(tenant_id, 0, module, action);
        };
        _ = try store.bindPermission(tenant_id, founder_id, pid, now);
        _ = try store.bindPermission(tenant_id, admin_id, pid, now);
    }

    // ── G4b 旧权限码授权迁移 ─────────────────────────────────────────
    // 约定：旧码 = "{slug}:{action}"（如 shop:read），新码 = "{slug}:{module}:{action}"
    // （如 shop:catalog:read）。二者 module 段相同（= slug），新码 action 的尾段 = 旧码 action。
    // 旧权限存在 → 把「有旧权限的角色」也绑到新权限（幂等、只加不减）。
    for (codes) |code| {
        const first = std.mem.indexOfScalar(u8, code, ':') orelse continue;
        const module = code[0..first];
        const rest = code[first + 1 ..];
        const last = std.mem.lastIndexOfScalar(u8, rest, ':') orelse continue;
        if (last == 0 or last + 1 >= rest.len) continue;
        const tail = rest[last + 1 ..];
        const old_pid = (try findPermission(store, tenant_id, module, tail)) orelse continue;
        const new_pid = (try findPermission(store, tenant_id, module, rest)) orelse continue;
        if (old_pid == new_pid) continue;
        try copyLegacyGrants(store, tenant_id, old_pid, new_pid, now);
    }
    @import("../../middleware/permission_cache.zig").invalidate();
    return added;
}

/// 把「有 old_pid 角色」的授权复制到 new_pid（幂等）。
fn copyLegacyGrants(store: *permission.persistence.RoleStore, tenant_id: i64, old_pid: i64, new_pid: i64, now: i64) !void {
    var page: usize = 1;
    while (true) : (page += 1) {
        var roles = try store.listRoles(page, 200, tenant_id);
        defer roles.free(store.allocator);
        for (roles.items) |role| {
            const perms = store.listPermissionsForRole(role.id) catch continue;
            defer {
                for (perms) |pp| pp.free(store.allocator);
                store.allocator.free(perms);
            }
            var has_old = false;
            for (perms) |pp| {
                if (pp.id == old_pid) {
                    has_old = true;
                    break;
                }
            }
            if (has_old) _ = try store.bindPermission(tenant_id, role.id, new_pid, now);
        }
        if (roles.items.len < 200) break;
    }
    @import("../../middleware/permission_cache.zig").invalidate();
}
