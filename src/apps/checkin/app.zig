//! builtin App 描述符：checkin —— 只声明元数据（不放实现代码）。
//! app module 名 → 宿主路由目录 RouteMeta.module（host_module）。
const types = @import("../types.zig");

pub const app: types.BuiltinApp = .{
    .slug = "checkin",
    .name = "签到",
    .version = "1.0.0",
    .description = "签到",
    .modules = &.{
        .{ .name = "checkin", .host_module = "checkin", .title = "签到" },
    },
};
