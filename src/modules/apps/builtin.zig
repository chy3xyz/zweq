//! Caddy 式 builtin App 注册表：平台内置、编译进宿主的 App 描述（不是 sidecar）。
//!
//! 一个 builtin App 把 manifest 里的 module 名映射到宿主路由目录的
//! `RouteMeta.module`（如 content → shop.content）。订阅闸门（middleware/
//! app_subscription.zig）按 RouteMeta.module 反查 App，再按 AppSubscription
//! 决定放行（402）。
//!
//! 与第三方 sidecar App 的区别：代码在宿主里（host handlers 已存在），
//! 没有 base_url/secret/进程；商业层（AppPlan / AppSubscription / AppReceipt）
//! 与 sidecar 共用。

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

/// 平台内置 App 的完整清单（试点：shop 只收 content + catalog）。
/// 其余模块（trade/marketing）暂不在注册表里 → 不走订阅 gate。
pub const all = [_]BuiltinApp{
    .{
        .slug = "shop",
        .name = "商城",
        .version = "1.0.0",
        .description = "商城：内容（content）+ 商品（catalog）",
        .modules = &.{
            .{ .name = "content", .host_module = "shop.content", .title = "内容" },
            .{ .name = "catalog", .host_module = "shop.catalog", .title = "商品" },
        },
    },
};

pub fn bySlug(slug: []const u8) ?BuiltinApp {
    for (all) |app| {
        if (std.mem.eql(u8, app.slug, slug)) return app;
    }
    return null;
}

/// RouteMeta.module（如 shop.catalog）→ 拥有它的 builtin App。
pub fn byHostModule(host_module: []const u8) ?BuiltinApp {
    for (all) |app| {
        for (app.modules) |m| {
            if (std.mem.eql(u8, m.host_module, host_module)) return app;
        }
    }
    return null;
}

test "builtin: bySlug / byHostModule 查 shop content+catalog" {
    const shop = bySlug("shop") orelse return error.TestExpectedBuiltinShop;
    try std.testing.expectEqualStrings("商城", shop.name);
    try std.testing.expectEqualStrings("1.0.0", shop.version);
    try std.testing.expectEqualStrings("legacy", shop.default_plan);
    try std.testing.expectEqual(@as(usize, 2), shop.modules.len);

    try std.testing.expectEqualStrings("shop", byHostModule("shop.content").?.slug);
    try std.testing.expectEqualStrings("shop", byHostModule("shop.catalog").?.slug);

    // trade/marketing 不在试点注册表 → 不拦截。
    try std.testing.expect(byHostModule("shop.trade") == null);
    try std.testing.expect(byHostModule("shop.marketing") == null);
    try std.testing.expect(bySlug("no-such-app") == null);
    try std.testing.expect(byHostModule("") == null);
}
