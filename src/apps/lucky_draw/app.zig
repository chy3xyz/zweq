//! builtin App 描述符：lucky_draw —— 只声明元数据（不放实现代码）。
//! app module 名 → 宿主路由目录 RouteMeta.module（host_module）。
const types = @import("../types.zig");

pub const app: types.BuiltinApp = .{
    .slug = "lucky_draw",
    .name = "大转盘",
    .version = "1.0.0",
    .description = "大转盘抽奖",
    .modules = &.{
        .{ .name = "lucky_draw", .host_module = "lucky_draw", .title = "大转盘" },
    },
};
