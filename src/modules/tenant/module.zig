//! ZigModu module `tenant` — tenant management.
const zigmodu = @import("zmodu");

pub const info = zigmodu.api.Module{
    .name = "tenant",
    .description = "tenant management (multi-tenant isolation)",
    .dependencies = &.{ "audit", "user" },
    .allowed_dependencies = &.{ "audit", "user" },
    .is_internal = false,
};

pub fn init() !void {}
pub fn deinit() void {}
