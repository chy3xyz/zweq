//! Admin sidebar nav builder — filters compile-time catalog by RBAC + account bindings.

const std = @import("std");
const zigmodu = @import("zmodu");
const http = zigmodu.http;
const catalog = @import("nav_catalog.zig");
const catalog_permissions = @import("middleware_catalog_permissions.zig");
const mw = @import("middleware_auth.zig");
const module_svc = @import("modules/module/service.zig");
const user_svc = @import("modules/user/service.zig");
const apps_service = @import("modules/app_platform/kernel/service.zig");
const apps_manifest = @import("modules/app_platform/kernel/manifest.zig");
const apps_builtin = @import("modules/app_platform/kernel/builtin.zig");
const db_error = @import("middleware_db_error.zig");

const NavItemDto = struct {
    module: []const u8,
    group: []const u8,
    subgroup: []const u8,
    href: []const u8,
    label: []const u8,
    permission: []const u8,
    order: u16,
};

fn hasCode(codes: []const []const u8, want: []const u8) bool {
    for (codes) |c| {
        if (std.mem.eql(u8, c, want) or std.mem.eql(u8, c, "admin")) return true;
    }
    return false;
}

fn moduleActive(
    module_name: []const u8,
    bindings: []const module_svc.ModuleBindingRow,
    has_bindings: bool,
) bool {
    if (!has_bindings) return true;
    for (bindings) |b| {
        if (std.mem.eql(u8, b.module, module_name) and std.mem.eql(u8, b.status, "active")) return true;
    }
    return false;
}

pub fn buildAdminNav(
    allocator: std.mem.Allocator,
    user_id: i64,
    is_admin: bool,
    tenant_id: i64,
    account_id: ?i64,
    mod_svc: *module_svc.ModuleService,
    apps_svc: ?*apps_service.AppsService,
) ![]NavItemDto {
    const perms = try catalog_permissions.listCodes(allocator, user_id);
    defer {
        for (perms) |p| allocator.free(p);
        allocator.free(perms);
    }

    var bindings: []module_svc.ModuleBindingRow = &.{};
    var owns_bindings = false;
    defer {
        if (owns_bindings) {
            for (bindings) |b| b.free(mod_svc.allocator);
            mod_svc.allocator.free(bindings);
        }
    }
    var has_bindings = false;
    if (account_id) |aid| {
        bindings = mod_svc.accountModules(tenant_id, aid) catch &.{};
        owns_bindings = bindings.len > 0;
        has_bindings = bindings.len > 0;
    }

    var out = std.ArrayList(NavItemDto).empty;
    errdefer out.deinit(allocator);

    for (catalog.items) |item| {
        if (!is_admin and !hasCode(perms, item.permission)) continue;
        // builtin App 的静态菜单按订阅过滤：未订阅 / 已过期 → 不显示（点进去也是 402）。
        // item.module 就是 app slug（shop / coupon / …）；非 builtin → bySlug null → 原样。
        if (apps_svc) |asvc| {
            if (apps_builtin.bySlug(item.module) != null) {
                const active = asvc.isActive(tenant_id, item.module) catch true;
                if (!active) continue;
            }
        }
        if (item.account_scoped and account_id != null) {
            if (!moduleActive(item.module, bindings, has_bindings)) continue;
        }
        try out.append(allocator, .{
            .module = item.module,
            .group = item.group,
            .subgroup = item.subgroup,
            .href = item.href,
            .label = item.label,
            .permission = item.permission,
            .order = item.order,
        });
    }

    if (apps_svc) |asvc| {
        try appendAppMenus(&out, allocator, perms, is_admin, tenant_id, asvc);
    }

    return try out.toOwnedSlice(allocator);
}

/// 热插拔 App 的菜单（manifest.menus）：只列「租户有有效订阅」的 App；
/// 菜单带 permission 时要求用户有该权限码（admin 超级用户放行）。
fn appendAppMenus(
    out: *std.ArrayList(NavItemDto),
    allocator: std.mem.Allocator,
    perms: []const []const u8,
    is_admin: bool,
    tenant_id: i64,
    apps_svc: *apps_service.AppsService,
) !void {
    const rows = apps_svc.list(tenant_id) catch return;
    defer {
        for (rows) |r| r.free(apps_svc.allocator);
        apps_svc.allocator.free(rows);
    }
    for (rows) |row| {
        if (!std.mem.eql(u8, row.status, "active")) continue;
        const active = apps_svc.isActive(tenant_id, row.slug) catch false;
        if (!active) continue;
        const parsed = apps_manifest.parse(allocator, row.manifest, row.slug) catch continue;
        defer parsed.deinit();
        for (parsed.value.menus) |menu| {
            if (!is_admin and menu.permission.len > 0 and !hasCode(perms, menu.permission)) continue;
            // parsed 在循环末 deinit：DTO 里的字符串必须自己 dupe（arena 存活到响应写完）。
            try out.append(allocator, .{
                .module = "apps",
                .group = try allocator.dupe(u8, menu.group),
                .subgroup = try allocator.dupe(u8, menu.subgroup),
                .href = try allocator.dupe(u8, menu.href),
                .label = try allocator.dupe(u8, menu.label),
                .permission = try allocator.dupe(u8, menu.permission),
                .order = menu.order,
            });
        }
    }
}

pub fn handleAdminNav(
    ctx: *http.Context,
    mod_svc: *module_svc.ModuleService,
    default_tenant_id: i64,
    users: *user_svc.UserService,
    apps_svc: ?*apps_service.AppsService,
) !void {
    const uid = ctx.userIdInt(i64) orelse {
        try ctx.sendErrorResponse(401, 401, "未登录");
        return;
    };
    const tid = mw.authTenantIdOrDefault(ctx, default_tenant_id);

    const row_opt = users.getUserById(uid) catch |db_err| {
        try db_error.sendDbError(ctx, db_err);
        return;
    };
    const row = row_opt orelse {
        try ctx.sendErrorResponse(401, 401, "用户不存在");
        return;
    };
    defer row.free(users.store.allocator);

    const account_id: ?i64 = if (ctx.queryParam("account_id")) |raw|
        std.fmt.parseInt(i64, raw, 10) catch null
    else
        null;

    const items = try buildAdminNav(ctx.allocator, uid, row.admin, tid, account_id, mod_svc, apps_svc);
    try ctx.okValue(.{ .items = items });
}
