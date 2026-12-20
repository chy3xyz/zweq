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

/// 平台内置 App 的完整清单（Caddy 式：10 个 App，编译进宿主）。
/// 每个 module 的 host_module 必须等于宿主路由目录的 RouteMeta.module
/// （单模块 App 就是它的 module_name；shop 用 shop.<domain> 子模块）。
pub const all = [_]BuiltinApp{
    .{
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
    },
    .{ .slug = "coupon", .name = "优惠券", .version = "1.0.0", .description = "优惠券（模板/领券/核销）", .modules = &.{.{ .name = "coupon", .host_module = "coupon", .title = "优惠券" }} },
    .{ .slug = "member_card", .name = "会员卡", .version = "1.0.0", .description = "会员卡（卡等级 + 积分账户）", .modules = &.{.{ .name = "member_card", .host_module = "member_card", .title = "会员卡" }} },
    .{ .slug = "seckill", .name = "秒杀", .version = "1.0.0", .description = "秒杀（限时低价 + 限量抢购）", .modules = &.{.{ .name = "seckill", .host_module = "seckill", .title = "秒杀" }} },
    .{ .slug = "lucky_draw", .name = "大转盘", .version = "1.0.0", .description = "大转盘抽奖", .modules = &.{.{ .name = "lucky_draw", .host_module = "lucky_draw", .title = "大转盘" }} },
    .{ .slug = "checkin", .name = "签到", .version = "1.0.0", .description = "签到", .modules = &.{.{ .name = "checkin", .host_module = "checkin", .title = "签到" }} },
    .{ .slug = "vote", .name = "投票", .version = "1.0.0", .description = "投票", .modules = &.{.{ .name = "vote", .host_module = "vote", .title = "投票" }} },
    .{ .slug = "points", .name = "积分商城", .version = "1.0.0", .description = "积分商城（商品 + 兑换 + 积分）", .modules = &.{.{ .name = "points", .host_module = "points", .title = "积分商城" }} },
    .{ .slug = "distribution", .name = "分销", .version = "1.0.0", .description = "分销（三级分佣体系）", .modules = &.{.{ .name = "distribution", .host_module = "distribution", .title = "分销" }} },
    .{ .slug = "material", .name = "素材库", .version = "1.0.0", .description = "素材库（图文/语音/视频）", .modules = &.{.{ .name = "material", .host_module = "material", .title = "素材库" }} },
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

test "builtin: 10 个 builtin App 注册表 + host_module 映射" {
    try std.testing.expectEqual(@as(usize, 10), all.len);
    for (all, 0..) |app, i| {
        try std.testing.expect(app.modules.len >= 1);
        for (all[0..i]) |prev| {
            try std.testing.expect(!std.mem.eql(u8, prev.slug, app.slug));
        }
    }
    const shop = bySlug("shop") orelse return error.TestExpectedBuiltinShop;
    try std.testing.expectEqualStrings("商城", shop.name);
    try std.testing.expectEqualStrings("1.0.0", shop.version);
    try std.testing.expectEqualStrings("legacy", shop.default_plan);
    try std.testing.expectEqual(@as(usize, 4), shop.modules.len);

    try std.testing.expectEqualStrings("shop", byHostModule("shop.content").?.slug);
    try std.testing.expectEqualStrings("shop", byHostModule("shop.catalog").?.slug);
    try std.testing.expectEqualStrings("shop", byHostModule("shop.trade").?.slug);
    try std.testing.expectEqualStrings("shop", byHostModule("shop.marketing").?.slug);

    try std.testing.expectEqualStrings("coupon", byHostModule("coupon").?.slug);
    try std.testing.expectEqualStrings("member_card", byHostModule("member_card").?.slug);
    try std.testing.expectEqualStrings("seckill", byHostModule("seckill").?.slug);
    try std.testing.expectEqualStrings("lucky_draw", byHostModule("lucky_draw").?.slug);
    try std.testing.expectEqualStrings("checkin", byHostModule("checkin").?.slug);
    try std.testing.expectEqualStrings("vote", byHostModule("vote").?.slug);
    try std.testing.expectEqualStrings("points", byHostModule("points").?.slug);
    try std.testing.expectEqualStrings("distribution", byHostModule("distribution").?.slug);
    try std.testing.expectEqualStrings("material", byHostModule("material").?.slug);

    try std.testing.expect(bySlug("no-such-app") == null);
    try std.testing.expect(byHostModule("") == null);
    try std.testing.expect(byHostModule("audit") == null);
}
