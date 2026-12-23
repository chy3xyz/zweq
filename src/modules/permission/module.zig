//! ZigModu module `permission` — roles, permission grants, user-role binding.
const zigmodu = @import("zmodu");

pub const info = zigmodu.api.Module{
    .name = "permission",
    .description = "RBAC: roles, permission grants, user-role bindings",
    .dependencies = &.{ "audit", "user" },
    .allowed_dependencies = &.{ "audit", "user" },
    .is_internal = false,
    // 公开面（module 级）：rbac 三件套 + seed（app_platform 装 App 时 ensureAppPermissions）。
    .public = &.{ "rbac/service.zig", "rbac/api.zig", "rbac/model.zig", "seed/service.zig" },
    // 子域（zmodu 0.43.21）：rbac（角色/权限/绑定 + schema）/ catalog（权限码目录）/ seed（默认种子）。
    // rbac → catalog（persistence 读 catalog）；seed → rbac + catalog；rbac 不回引 seed（无环）。
    .domains = &.{
        .{
            .name = "rbac",
            .path = "rbac",
            .public = &.{ "service.zig", "api.zig", "model.zig" },
            .allowed = &.{"catalog"},
            .owns = &.{ "Role", "Permission", "UserRole", "RolePermission" },
            // 命名接口：seed 只需要 rbac 的 RoleService（service.zig），不开放 api/model。
            .interfaces = &.{.{ .name = "rbac.service", .files = &.{"service.zig"} }},
        },
        .{
            .name = "catalog",
            .path = "catalog",
            .public = &.{"catalog.zig"},
        },
        .{
            .name = "seed",
            .path = "seed",
            .public = &.{"service.zig"},
            .allowed = &.{ "rbac.service", "catalog" },
        },
    },
};

pub fn init() !void {}
pub fn deinit() void {}
