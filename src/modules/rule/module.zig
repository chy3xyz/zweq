//! ZigModu module `rule` — keyword auto-reply engine.
const zigmodu = @import("zmodu");

pub const info = zigmodu.api.Module{
    .name = "rule",
    .description = "keyword auto-reply rules (rule/keyword/reply)",
    .dependencies = &.{ "audit", "user" },
    .allowed_dependencies = &.{ "audit", "user" },
    .is_internal = false,
};

pub fn init() !void {}
pub fn deinit() void {}
