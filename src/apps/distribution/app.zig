//! builtin App 描述符：distribution —— 只声明元数据（不放实现代码）。
//! app module 名 → 宿主路由目录 RouteMeta.module（host_module）。
const types = @import("../types.zig");

pub const app: types.BuiltinApp = .{
    .slug = "distribution",
    .name = "分销",
    .version = "1.0.0",
    .description = "分销（三级分佣体系）",
    .modules = &.{
        .{ .name = "distribution", .host_module = "distribution", .title = "分销" },
    },
};
