//! ZigModu module `audit` — admin audit trail.
const zigmodu = @import("zmodu");

pub const info = zigmodu.api.Module{
    .name = "audit",
    .description = "admin audit trail: who did what, when, from where",
    .dependencies = &.{},
    // 共享基础设施（被大量模块依赖）→ 不是 internal（internal = 不允许其他模块依赖）。
    .is_internal = false,
};

pub fn init() !void {}
pub fn deinit() void {}
