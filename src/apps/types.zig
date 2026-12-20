//! builtin App 描述符类型：App（商品/订阅单元）→ app module → host RouteMeta.module。
const std = @import("std");

pub const BuiltinModule = struct {
    /// manifest.modules[].name（如 content / catalog）
    name: []const u8,
    /// 宿主路由目录的 RouteMeta.module（如 shop.content）
    host_module: []const u8,
    /// manifest.modules[].title（manifest 校验要求非空）
    title: []const u8 = "",
};

pub const BuiltinApp = struct {
    slug: []const u8,
    name: []const u8,
    version: []const u8,
    description: []const u8,
    modules: []const BuiltinModule,
    default_plan: []const u8 = "legacy",
};
