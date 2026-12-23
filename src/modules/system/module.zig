//! ZigModu module `system` — runtime introspection (admin diagnostics).
const zigmodu = @import("zmodu");

pub const info = zigmodu.api.Module{
    .name = "system",
    .description = "runtime introspection: uptime, db, mail, cache, tasks",
    .dependencies = &.{ "file", "notify", "task", "tenant", "user" },
    .allowed_dependencies = &.{ "file", "notify", "task", "tenant", "user" },
    .is_internal = true,
};

pub fn init() !void {}
pub fn deinit() void {}
