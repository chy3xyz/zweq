//! ZigModu module `distribution` — 分销。
const zigmodu = @import("zmodu");

pub const info = zigmodu.api.Module{
    .name = "distribution",
    .description = "分销（三级分佣体系）",
    .dependencies = &.{ "audit", "message", "user" },
    .allowed_dependencies = &.{ "audit", "message", "user" },
    .is_internal = false,
};

pub fn init() !void {}
pub fn deinit() void {}
