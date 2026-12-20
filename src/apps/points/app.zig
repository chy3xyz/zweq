//! builtin App 描述符：points —— 只声明元数据（不放实现代码）。
//! app module 名 → 宿主路由目录 RouteMeta.module（host_module）。
const types = @import("../types.zig");

pub const app: types.BuiltinApp = .{
    .slug = "points",
    .name = "积分商城",
    .version = "1.0.0",
    .description = "积分商城（商品 + 兑换 + 积分）",
    .modules = &.{
        .{ .name = "points", .host_module = "points", .title = "积分商城" },
    },
};
