//! ZigModu module `notify` — per-user notifications.
const zigmodu = @import("zmodu");

pub const info = zigmodu.api.Module{
    .name = "notify",
    .description = "per-user notifications (flash messages, task events)",
    .dependencies = &.{"user"},
    .allowed_dependencies = &.{"user"},
    .is_internal = false,
};

pub fn init() !void {}
pub fn deinit() void {}
