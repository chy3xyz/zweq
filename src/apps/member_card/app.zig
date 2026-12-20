//! builtin App 描述符：member_card —— 只声明元数据（不放实现代码）。
//! app module 名 → 宿主路由目录 RouteMeta.module（host_module）。
const types = @import("../types.zig");

pub const app: types.BuiltinApp = .{
    .slug = "member_card",
    .name = "会员卡",
    .version = "1.0.0",
    .description = "会员卡（卡等级 + 积分账户）",
    .modules = &.{
        .{ .name = "member_card", .host_module = "member_card", .title = "会员卡" },
    },
};
