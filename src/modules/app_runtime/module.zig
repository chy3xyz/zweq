//! ZigModu module `app_runtime` — sidecar 运行时层：进程托管 + G2 bridge + HostEvent outbox + runtime API。
const zigmodu = @import("zmodu");

pub const info = zigmodu.api.Module{
    .name = "app_runtime",
    .description = "app sidecar runtime: supervisor + bridge gateway + event outbox + runtime API",
    .dependencies = &.{ "app_platform", "audit", "member", "payment", "permission", "setting", "task", "user" },
    .is_internal = false,
};

pub fn init() !void {}
pub fn deinit() void {}
