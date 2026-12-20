//! 商城互动运营：拼团 / 邀请有礼 / 文章 / AI 助手（自 shop_ops_test.zig 拆分，测试正文逐字搬运）。

const std = @import("common.zig").std;
const zigmodu = @import("common.zig").zigmodu;
const zent = @import("common.zig").zent;
const zwechat = @import("common.zig").zwechat;
const db_mod = @import("common.zig").db_mod;
const schema = @import("common.zig").schema;
const user = @import("common.zig").user;
const auth = @import("common.zig").auth;
const task = @import("common.zig").task;
const file = @import("common.zig").file;
const notify = @import("common.zig").notify;
const tenant = @import("common.zig").tenant;
const audit = @import("common.zig").audit;
const mail_template = @import("common.zig").mail_template;
const ai = @import("common.zig").ai;
const account = @import("common.zig").account;
const permission = @import("common.zig").permission;
const setting = @import("common.zig").setting;
const rule = @import("common.zig").rule;
const member = @import("common.zig").member;
const message = @import("common.zig").message;
const appmod = @import("common.zig").appmod;
const payment = @import("common.zig").payment;
const cloud = @import("common.zig").cloud;
const material = @import("common.zig").material;
const checkin = @import("common.zig").checkin;
const lucky_draw = @import("common.zig").lucky_draw;
const coupon = @import("common.zig").coupon;
const vote = @import("common.zig").vote;
const seckill = @import("common.zig").seckill;
const member_card = @import("common.zig").member_card;
const distribution = @import("common.zig").distribution;
const shop = @import("common.zig").shop;
const menu = @import("common.zig").menu;
const points = @import("common.zig").points;
const cache_svc = @import("common.zig").cache_svc;
const mail = @import("common.zig").mail;
const mw_rate = @import("common.zig").mw_rate;
const all_infos = @import("common.zig").all_infos;
const openMemory = @import("common.zig").openMemory;
const openPostgres = @import("common.zig").openPostgres;

test "shop: groupon open/join/success lifecycle" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = shop.persistence.ShopStore.init(allocator, env.client);
    var svc = shop.service.ShopService.init(allocator, std.testing.io, &store);

    // 商品（售价 100，团价 80，2 人成团）。
    const pid = try svc.createProduct(1, 9, .{
        .category_id = 0,
        .name = "拼团商品",
        .image = "",
        .images = "[]",
        .content = "",
        .price = 10000,
        .original_price = 12000,
        .stock = 10,
        .status = 1,
        .skus = &.{},
    });
    const skus = try svc.listSkus(pid);
    defer {
        for (skus) |s| s.free(allocator);
        if (skus.len > 0) allocator.free(skus);
    }
    const gid = try svc.createGroupon(1, 9, pid, 8000, 2, 0, 0);
    const addr_id = try svc.createAddress(1, 9, .{
        .openid = "o_g1",
        .name = "G1",
        .mobile = "13800000000",
        .region = "SZ",
        .detail = "1",
        .is_default = 1,
    });

    // 开团：leader o_g1，团价 8000 下单。
    const team_id = try svc.openGroupon(1, 9, "o_g1", addr_id, gid, skus[0].id);
    var team = (try store.marketing.getTeam(1, team_id)).?;
    defer team.free(allocator);
    try std.testing.expectEqual(@as(i64, 1), team.current);
    try std.testing.expectEqual(@as(i64, 0), team.status); // 拼团中

    // 参团：o_g2 → current=2 → 成团。
    const addr2 = try svc.createAddress(1, 9, .{
        .openid = "o_g2",
        .name = "G2",
        .mobile = "13800000000",
        .region = "SZ",
        .detail = "2",
        .is_default = 1,
    });
    _ = try svc.joinGroupon(1, 9, "o_g2", addr2, team_id, skus[0].id);
    var team2 = (try store.marketing.getTeam(1, team_id)).?;
    defer team2.free(allocator);
    try std.testing.expectEqual(@as(i64, 2), team2.current);
    try std.testing.expectEqual(@as(i64, 1), team2.status); // 成团

    // 成团后：团内订单全部已支付（mock）。
    const orders = try store.marketing.listOrdersByTeam(team_id);
    defer {
        for (orders) |o| o.free(allocator);
        if (orders.len > 0) allocator.free(orders);
    }
    try std.testing.expectEqual(@as(usize, 2), orders.len);
    try std.testing.expectEqual(@as(i64, 1), orders[0].status);
    try std.testing.expectEqualStrings("8000", orders[0].pay_amount);

    // 已结束团不可再参。
    try std.testing.expectError(error.InvalidInput, svc.joinGroupon(1, 9, "o_g3", addr2, team_id, skus[0].id));
}

test "shop: invite gift bind/reward lifecycle" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = shop.persistence.ShopStore.init(allocator, env.client);
    var svc = shop.service.ShopService.init(allocator, std.testing.io, &store);
    var mc_store = member_card.persistence.MemberCardStore.init(allocator, env.client);
    var mc_svc = member_card.service.MemberCardService.init(allocator, std.testing.io, &mc_store);
    svc.member_svc = &mc_svc;

    // 会员卡（积分奖励前提）+ 奖励配置（邀请 2 人 → 100 积分）。
    _ = try mc_svc.createLevel(1, 9, "普通会员", 1, 1000, 100, 0, 1);
    try mc_svc.openCard(1, 9, "o_inviter");
    _ = try svc.createInviteGift(1, 9, 2, "points", 100);

    // 邀请 2 人 → 邀请人得 100 积分。
    try svc.bindInvite(1, 9, "o_inviter", "o_f1");
    var v1 = (try mc_svc.view(1, 9, "o_inviter")).?;
    defer v1.free(allocator);
    try std.testing.expectEqual(@as(i64, 0), v1.points); // 未达标

    try svc.bindInvite(1, 9, "o_inviter", "o_f2");
    var v2 = (try mc_svc.view(1, 9, "o_inviter")).?;
    defer v2.free(allocator);
    try std.testing.expectEqual(@as(i64, 100), v2.points); // 达标发奖

    // 幂等：同 invitee 不重复绑定。
    try svc.bindInvite(1, 9, "o_inviter", "o_f2");
    var v3 = (try mc_svc.view(1, 9, "o_inviter")).?;
    defer v3.free(allocator);
    try std.testing.expectEqual(@as(i64, 100), v3.points); // 不重复发奖

    // 自邀请拒绝。
    try std.testing.expectError(error.InvalidInput, svc.bindInvite(1, 9, "o_inviter", "o_inviter"));

    // 邀请数查询。
    try std.testing.expectEqual(@as(i64, 2), try svc.store.marketing.countInvites(1, "o_inviter"));
}

test "shop: article CRUD + publish filter" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = shop.persistence.ShopStore.init(allocator, env.client);
    var svc = shop.service.ShopService.init(allocator, std.testing.io, &store);

    const aid = try svc.createArticle(1, 9, "新品发布", "内容：商城上线拼团与邀请有礼！");
    const a = (try svc.getArticle(aid)).?;
    defer a.free(allocator);
    try std.testing.expectEqualStrings("新品发布", a.title);

    // C 端列表（仅发布）含文章。
    var list = try svc.listArticles(1, 20, 1, 9, true);
    defer list.free(allocator);
    try std.testing.expectEqual(@as(i64, 1), list.total);
    try std.testing.expectEqualStrings("新品发布", list.items[0].title);

    // 删除后列表为空。
    try svc.deleteArticle(aid);
    var list2 = try svc.listArticles(1, 20, 1, 9, true);
    defer list2.free(allocator);
    try std.testing.expectEqual(@as(i64, 0), list2.total);
}

test "shop: AI assistant order-context replies" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = shop.persistence.ShopStore.init(allocator, env.client);
    var svc = shop.service.ShopService.init(allocator, std.testing.io, &store);

    // 商品 + 下单（已支付）+ 收藏。
    const pid = try svc.createProduct(1, 9, .{
        .category_id = 0,
        .name = "助手商品",
        .image = "",
        .images = "[]",
        .content = "",
        .price = 1000,
        .original_price = 2000,
        .stock = 5,
        .status = 1,
        .skus = &.{},
    });
    const skus = try svc.listSkus(pid);
    defer {
        for (skus) |s| s.free(allocator);
        if (skus.len > 0) allocator.free(skus);
    }
    const addr_id = try svc.createAddress(1, 9, .{
        .openid = "o_ai",
        .name = "AI",
        .mobile = "13800000000",
        .region = "SZ",
        .detail = "1",
        .is_default = 1,
    });
    const oid = try svc.createOrder(1, 9, "o_ai", addr_id, &.{
        .{ .product_id = pid, .sku_id = skus[0].id, .quantity = 1 },
    }, "", "", "", 0, "");
    try svc.markPaid(1, 9, oid);
    try svc.favorite(1, 9, "o_ai", pid);

    // 问订单 → 返回最近订单（含状态与金额）。
    const r1 = try svc.assistant(allocator, 1, 9, "o_ai", "我的订单");
    defer allocator.free(r1);
    try std.testing.expect(std.mem.indexOf(u8, r1, "SO") != null);
    try std.testing.expect(std.mem.indexOf(u8, r1, "已支付") != null);

    // 问支付 → 待支付/已支付统计。
    const r2 = try svc.assistant(allocator, 1, 9, "o_ai", "支付情况");
    defer allocator.free(r2);
    try std.testing.expect(std.mem.indexOf(u8, r2, "已支付 1 单") != null);

    // 问收藏。
    const r3 = try svc.assistant(allocator, 1, 9, "o_ai", "我的收藏");
    defer allocator.free(r3);
    try std.testing.expect(std.mem.indexOf(u8, r3, "收藏了 1 件") != null);

    // 问物流（无已发货订单）→ 引导。
    const r4 = try svc.assistant(allocator, 1, 9, "o_ai", "物流到哪了");
    defer allocator.free(r4);
    try std.testing.expect(std.mem.indexOf(u8, r4, "没有已发货") != null);

    // 未知问题 → 能力引导。
    const r5 = try svc.assistant(allocator, 1, 9, "o_ai", "今天天气");
    defer allocator.free(r5);
    try std.testing.expect(std.mem.indexOf(u8, r5, "我可以帮您") != null);
}
