//! ZigModu module `mail_template` — configurable email templates.
const zigmodu = @import("zmodu");

pub const info = zigmodu.api.Module{
    .name = "mail_template",
    .description = "configurable email templates (verify-email, reset-password)",
    .dependencies = &.{"user"},
    .allowed_dependencies = &.{"user"},
    // 共享基础设施（被大量模块依赖）→ 不是 internal（internal = 不允许其他模块依赖）。
    .is_internal = false,
};

pub fn init() !void {}
pub fn deinit() void {}
