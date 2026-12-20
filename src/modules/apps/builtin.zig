//! Caddy 式 builtin App 注册表（聚合）：平台内置、编译进宿主的 App 描述（不是 sidecar）。
//!
//! 一个 builtin App 把 manifest 里的 module 名映射到宿主路由目录的
//! `RouteMeta.module`（如 content → shop.content）。订阅闸门（middleware/
//! app_subscription.zig）按 RouteMeta.module 反查 App，再按 AppSubscription
//! 决定放行（402）。
//!
//! **一个 App 一个描述符文件**：`builtin/<slug>.zig`（只放数据）。
//! 加新 App = 新建 `builtin/<slug>.zig` + 在这里加入 `all`。
//! 合法性由 `test` 与 `scripts/check_builtin_apps.py`（route catalog ↔ registry）守住。

const std = @import("std");
const types = @import("builtin/types.zig");
const shop = @import("builtin/shop.zig");
const coupon = @import("builtin/coupon.zig");
const member_card = @import("builtin/member_card.zig");
const seckill = @import("builtin/seckill.zig");
const lucky_draw = @import("builtin/lucky_draw.zig");
const checkin = @import("builtin/checkin.zig");
const vote = @import("builtin/vote.zig");
const points = @import("builtin/points.zig");
const distribution = @import("builtin/distribution.zig");
const material = @import("builtin/material.zig");

pub const BuiltinApp = types.BuiltinApp;
pub const BuiltinModule = types.BuiltinModule;

/// 平台内置 App 的完整清单（Caddy 式：10 个 App，编译进宿主）。
/// 每个 module 的 host_module 必须等于宿主路由目录的 RouteMeta.module
/// （单模块 App 就是它的 module_name；shop 用 shop.<domain> 子模块）。
pub const all = [_]BuiltinApp{
    shop.app,
    coupon.app,
    member_card.app,
    seckill.app,
    lucky_draw.app,
    checkin.app,
    vote.app,
    points.app,
    distribution.app,
    material.app,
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

test "builtin: 10 个 builtin App 注册表 + host_module 映射 + 不变量" {
    try std.testing.expectEqual(@as(usize, 10), all.len);
    for (all, 0..) |app, i| {
        try std.testing.expect(app.modules.len >= 1);
        try std.testing.expect(app.name.len > 0 and app.version.len > 0);
        for (all[0..i]) |prev| {
            try std.testing.expect(!std.mem.eql(u8, prev.slug, app.slug));
        }
        for (app.modules, 0..) |m, mi| {
            try std.testing.expect(m.name.len > 0 and m.title.len > 0);
            try std.testing.expect(m.host_module.len > 0);
            for (app.modules[0..mi]) |pm| {
                try std.testing.expect(!std.mem.eql(u8, pm.host_module, m.host_module));
            }
            for (all) |other| {
                if (std.mem.eql(u8, other.slug, app.slug)) continue;
                for (other.modules) |om| {
                    if (std.mem.eql(u8, om.host_module, m.host_module)) return error.TestDuplicateHostModule;
                }
            }
        }
    }
    const shop_app = bySlug("shop") orelse return error.TestExpectedBuiltinShop;
    try std.testing.expectEqualStrings("商城", shop_app.name);
    try std.testing.expectEqualStrings("1.0.0", shop_app.version);
    try std.testing.expectEqualStrings("legacy", shop_app.default_plan);
    try std.testing.expectEqual(@as(usize, 4), shop_app.modules.len);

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
