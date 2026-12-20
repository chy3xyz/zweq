//! builtin App 描述符：material —— 只声明元数据（不放实现代码）。
//! app module 名 → 宿主路由目录 RouteMeta.module（host_module）。
const types = @import("../types.zig");

pub const app: types.BuiltinApp = .{
    .slug = "material",
    .name = "素材库",
    .version = "1.0.0",
    .description = "素材库（图文/语音/视频）",
    .modules = &.{
        .{ .name = "material", .host_module = "material", .title = "素材库" },
    },
};
