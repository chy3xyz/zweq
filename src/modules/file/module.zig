//! ZigModu module `file` — uploads & static file serving.
const zigmodu = @import("zmodu");

pub const info = zigmodu.api.Module{
    .name = "file",
    .description = "file uploads with local-disk storage",
    .dependencies = &.{ "audit", "user" },
    .allowed_dependencies = &.{ "audit", "user" },
    .is_internal = false,
};

pub fn init() !void {}
pub fn deinit() void {}
