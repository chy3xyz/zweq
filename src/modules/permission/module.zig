//! ZigModu module `permission` — roles, permission grants, user-role binding.
const zigmodu = @import("zmodu");

pub const info = zigmodu.api.Module{
    .name = "permission",
    .description = "RBAC: roles, permission grants, user-role bindings",
    .dependencies = &.{ "audit", "user" },
    .is_internal = false,
    // 公开面：默认 3 个 + seed.zig（app_platform 装 App 时 ensureAppPermissions）。
    .public = &.{ "service.zig", "api.zig", "model.zig", "seed.zig" },
};

pub fn init() !void {}
pub fn deinit() void {}
