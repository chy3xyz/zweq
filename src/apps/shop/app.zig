//! builtin App 描述符：shop —— 只声明元数据（不放实现代码）。
//! app module 名 → 宿主路由目录 RouteMeta.module（host_module）。
const types = @import("../types.zig");

pub const app: types.BuiltinApp = .{
    .slug = "shop",
    .name = "商城",
    .version = "1.0.0",
    .description = "商城：内容 + 商品 + 交易 + 营销",
    .modules = &.{
        .{ .name = "content", .host_module = "shop.content", .title = "内容" },
        .{ .name = "catalog", .host_module = "shop.catalog", .title = "商品" },
        .{ .name = "trade", .host_module = "shop.trade", .title = "交易" },
        .{ .name = "marketing", .host_module = "shop.marketing", .title = "营销" },
    },
};
