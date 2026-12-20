//! builtin App 描述符：vote —— 只声明元数据（不放实现代码）。
//! app module 名 → 宿主路由目录 RouteMeta.module（host_module）。
const types = @import("../types.zig");

pub const app: types.BuiltinApp = .{
    .slug = "vote",
    .name = "投票",
    .version = "1.0.0",
    .description = "投票",
    .modules = &.{
        .{ .name = "vote", .host_module = "vote", .title = "投票" },
    },
};
