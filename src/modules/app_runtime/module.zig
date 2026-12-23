//! ZigModu module `app_runtime` — sidecar 运行时层：进程托管 + G2 bridge + HostEvent outbox + runtime API。
const zigmodu = @import("zmodu");

pub const info = zigmodu.api.Module{
    .name = "app_runtime",
    .description = "app sidecar runtime: supervisor + bridge gateway + event outbox + runtime API",
    .dependencies = &.{ "app_platform", "audit", "member", "payment", "permission", "setting", "task", "user" },
    .allowed_dependencies = &.{ "app_platform", "audit", "member", "payment", "permission", "setting", "task", "user" },
    .is_internal = false,
    // 子域（zmodu 0.43.21）：按已拆好的文件边界 == 能力边界。
    .domains = &.{
        .{
            .name = "bridge",
            .path = "bridge",
            .public = &.{"bridge.zig"},
        },
        .{
            .name = "supervisor",
            .path = "supervisor",
            .public = &.{"supervisor.zig"},
            .allowed = &.{"bridge"},
        },
        .{
            .name = "outbox",
            .path = "outbox",
            .public = &.{"outbox_api.zig"},
        },
        .{
            .name = "runtime",
            .path = "runtime",
            .public = &.{"api_runtime.zig"},
        },
    },
};

pub fn init() !void {}
pub fn deinit() void {}
