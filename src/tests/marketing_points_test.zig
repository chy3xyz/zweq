//! 营销：积分 / 签到 / 抽奖（自 marketing_test.zig 拆分，测试正文逐字搬运）。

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

test "points: redeem deducts points + stock, rejects insufficient/out-of-stock" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var fan_store = member.persistence.FanStore.init(allocator, env.client);
    var points_store = points.persistence.PointsStore.init(allocator, env.client);
    var svc = points.service.PointsService.init(allocator, std.testing.io, &points_store, &fan_store);

    // 粉丝 + 发 100 积分。
    _ = try fan_store.upsert(1, 5, "o_p", "", "", "", true, 100, 100);
    const newp = try fan_store.adjustPoints(1, 5, "o_p", 100, 101);
    try std.testing.expectEqual(@as(i64, 100), newp);

    // 商品（100 积分，库存 5）。
    const pid = try svc.createProduct(1, 5, "马克杯", 100, 5, 1, "", "");

    // 兑换成功：积分 100→0，库存 5→4，订单 1 条。
    const order_id = try svc.redeem(1, 5, "o_p", pid);
    _ = order_id;
    const fan = (try fan_store.getByOpenid(1, 5, "o_p")).?;
    defer fan.free(allocator);
    try std.testing.expectEqual(@as(i64, 0), fan.points);
    const prod = (try svc.getProduct(1, pid)).?;
    defer prod.free(allocator);
    try std.testing.expectEqual(@as(i64, 4), prod.stock);
    const orders = try svc.listOrders(1, 5, null);
    defer {
        for (orders) |o| o.free(allocator);
        allocator.free(orders);
    }
    try std.testing.expectEqual(@as(usize, 1), orders.len);
    try std.testing.expectEqual(@as(i64, 100), orders[0].points_spent);

    // 积分不足 → 拒绝。
    try std.testing.expectError(error.InsufficientPoints, svc.redeem(1, 5, "o_p", pid));

    // 库存清空 → OutOfStock。
    _ = try svc.adjustPoints(1, 5, "o_p", 100);
    try svc.updateProduct(pid, "马克杯", 100, 0, 1, "", "");
    try std.testing.expectError(error.OutOfStock, svc.redeem(1, 5, "o_p", pid));

    // 粉丝不存在 → FanNotFound（用有库存的商品）。
    const pid2 = try svc.createProduct(1, 5, "新商品", 50, 1, 1, "", "");
    try std.testing.expectError(error.FanNotFound, svc.redeem(1, 5, "o_nobody", pid2));
}

test "checkin: module receiver handles 签到 + per-account config" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();

    var account_store = account.persistence.AccountStore.init(allocator, env.client);
    var account_svc = account.service.AccountService.init(allocator, std.testing.io, &account_store);
    var rule_store = rule.persistence.RuleStore.init(allocator, env.client);
    var rule_svc = rule.service.RuleService.init(allocator, std.testing.io, &rule_store);
    var fan_store = member.persistence.FanStore.init(allocator, env.client);
    var member_svc = member.service.MemberService.init(allocator, std.testing.io, &fan_store);
    var setting_store = setting.persistence.SettingStore.init(allocator, env.client);
    var message_store = message.persistence.MessageStore.init(allocator, env.client);
    var module_store = appmod.persistence.ModuleStore.init(allocator, env.client);
    var module_svc = appmod.service.ModuleService.init(allocator, std.testing.io, &module_store);
    var checkin_store = checkin.persistence.CheckinStore.init(allocator, env.client);
    var checkin_svc = checkin.service.CheckinService.init(allocator, std.testing.io, &checkin_store);

    var wechat_svc = message.service.WechatService.init(allocator, std.testing.io, &account_svc, &rule_svc, &member_svc, &setting_store, &message_store);
    wechat_svc.module_svc = &module_svc;
    var checkin_ctx = checkin.service.ReceiverCtx{ .module_svc = &module_svc, .checkin_svc = &checkin_svc, .io = std.testing.io };
    try wechat_svc.registerReceiver(.{ .module_name = "checkin", .ctx = &checkin_ctx, .handle = checkin.service.receiverHandle });

    const account_id = try account_svc.create(1, "测试公众号", "wechat");
    _ = try account_svc.upsertWechat(1, account_id, .{ .appid = "wx1", .secret = "s", .token = "tokc", .encoding_aes_key = "", .verified = false });

    // 绑定 checkin 模块 + 配置每次签到奖励 5 积分。
    _ = try module_svc.bind(1, account_id, "checkin", "active");
    _ = try module_svc.setConfig(1, account_id, "checkin", "5");

    const token = "tokc";
    var ts_buf: [16]u8 = undefined;
    const ts = try std.fmt.bufPrint(&ts_buf, "{d}", .{zigmodu.time.wallClockSeconds(std.testing.io)});
    const nonce = "n1";
    const sig = try zwechat.util.signature.signature(allocator, &[_][]const u8{ token, ts, nonce });
    defer allocator.free(sig);

    const text_xml = "<xml><ToUserName><![CDATA[gh]]></ToUserName><FromUserName><![CDATA[o_9]]></FromUserName><CreateTime>1700000000</CreateTime><MsgType><![CDATA[text]]></MsgType><Content><![CDATA[签到]]></Content></xml>";

    // 首次签到 → receiver 回复「签到成功」+ 积分。
    const r1 = try wechat_svc.handleCallback(allocator, token, .{ .signature = sig, .timestamp = ts, .nonce = nonce }, text_xml);
    defer allocator.free(r1);
    try std.testing.expect(std.mem.indexOf(u8, r1, "签到成功") != null);
    try std.testing.expect(std.mem.indexOf(u8, r1, "5 积分") != null);

    // 同一天重复签到 → 幂等回复「已经签到」。
    const r2 = try wechat_svc.handleCallback(allocator, token, .{ .signature = sig, .timestamp = ts, .nonce = nonce }, text_xml);
    defer allocator.free(r2);
    try std.testing.expect(std.mem.indexOf(u8, r2, "已经签到") != null);

    // 记录落库：仅一条，积分为 5。
    var list = try checkin_svc.list(1, 20, 1, account_id);
    defer list.free(allocator);
    try std.testing.expectEqual(@as(i64, 1), list.total);
    try std.testing.expectEqual(@as(i64, 5), list.items[0].points);

    // config 读写回环。
    const cfg = (try module_svc.getConfig(allocator, 1, account_id, "checkin")).?;
    defer allocator.free(cfg);
    try std.testing.expectEqualStrings("5", cfg);
}

test "lucky_draw: weighted pick + draw records + daily_limit" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = lucky_draw.persistence.DrawStore.init(allocator, env.client);
    var svc = lucky_draw.service.DrawService.init(allocator, std.testing.io, &store);

    // pickPrize：加权边界（roll 落在各区间的确定性结果）。
    const prizes = [_]lucky_draw.service.Prize{
        .{ .name = "A", .weight = 50, .points = 10 },
        .{ .name = "B", .weight = 30, .points = 20 },
        .{ .name = "C", .weight = 20, .points = 0 },
    };
    try std.testing.expectEqual(@as(usize, 0), lucky_draw.service.DrawService.pickPrize(&prizes, 0));
    try std.testing.expectEqual(@as(usize, 0), lucky_draw.service.DrawService.pickPrize(&prizes, 49));
    try std.testing.expectEqual(@as(usize, 1), lucky_draw.service.DrawService.pickPrize(&prizes, 50));
    try std.testing.expectEqual(@as(usize, 2), lucky_draw.service.DrawService.pickPrize(&prizes, 99));

    // parseConfig：合法 JSON + 缺 prizes 兜底。
    var cfg = svc.parseConfig(allocator, "{\"cost\":5,\"daily_limit\":3,\"prizes\":[{\"name\":\"10积分\",\"weight\":50,\"points\":10},{\"name\":\"谢谢参与\",\"weight\":50,\"points\":0}]}");
    defer cfg.free(allocator);
    try std.testing.expectEqual(@as(i64, 5), cfg.cost);
    try std.testing.expectEqual(@as(i64, 3), cfg.daily_limit);
    try std.testing.expectEqual(@as(usize, 2), cfg.prizes.len);

    // draw：落库 + 返回中奖。
    const result = try svc.draw(allocator, 1, 9, "o_luck", &cfg);
    defer allocator.free(result.prize_name);
    var list = try svc.list(1, 20, 1, 9);
    defer list.free(allocator);
    try std.testing.expectEqual(@as(i64, 1), list.total);
    try std.testing.expectEqualStrings("o_luck", list.items[0].openid);

    // daily_limit=1：第二次 draw → DailyLimit。
    var cfg1 = svc.parseConfig(allocator, "{\"daily_limit\":1,\"prizes\":[{\"name\":\"X\",\"weight\":1,\"points\":0}]}");
    defer cfg1.free(allocator);
    const r1 = try svc.draw(allocator, 1, 9, "o_lim", &cfg1);
    defer allocator.free(r1.prize_name);
    try std.testing.expectError(error.DailyLimit, svc.draw(allocator, 1, 9, "o_lim", &cfg1));
}

test "lucky_draw: module receiver handles 抽奖" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();

    var account_store = account.persistence.AccountStore.init(allocator, env.client);
    var account_svc = account.service.AccountService.init(allocator, std.testing.io, &account_store);
    var rule_store = rule.persistence.RuleStore.init(allocator, env.client);
    var rule_svc = rule.service.RuleService.init(allocator, std.testing.io, &rule_store);
    var fan_store = member.persistence.FanStore.init(allocator, env.client);
    var member_svc = member.service.MemberService.init(allocator, std.testing.io, &fan_store);
    var setting_store = setting.persistence.SettingStore.init(allocator, env.client);
    var message_store = message.persistence.MessageStore.init(allocator, env.client);
    var module_store = appmod.persistence.ModuleStore.init(allocator, env.client);
    var module_svc = appmod.service.ModuleService.init(allocator, std.testing.io, &module_store);
    var draw_store = lucky_draw.persistence.DrawStore.init(allocator, env.client);
    var draw_svc = lucky_draw.service.DrawService.init(allocator, std.testing.io, &draw_store);

    var wechat_svc = message.service.WechatService.init(allocator, std.testing.io, &account_svc, &rule_svc, &member_svc, &setting_store, &message_store);
    wechat_svc.module_svc = &module_svc;
    var draw_ctx = lucky_draw.service.ReceiverCtx{ .module_svc = &module_svc, .draw_svc = &draw_svc, .io = std.testing.io };
    try wechat_svc.registerReceiver(.{ .module_name = "lucky_draw", .ctx = &draw_ctx, .handle = lucky_draw.service.receiverHandle });

    const account_id = try account_svc.create(1, "抽奖测试号", "wechat");
    _ = try account_svc.upsertWechat(1, account_id, .{ .appid = "wx1", .secret = "s", .token = "tokl", .encoding_aes_key = "", .verified = false });
    _ = try module_svc.bind(1, account_id, "lucky_draw", "active");
    _ = try module_svc.setConfig(1, account_id, "lucky_draw", "{\"prizes\":[{\"name\":\"10积分\",\"weight\":1,\"points\":10}]}");

    const token = "tokl";
    var ts_buf: [16]u8 = undefined;
    const ts = try std.fmt.bufPrint(&ts_buf, "{d}", .{zigmodu.time.wallClockSeconds(std.testing.io)});
    const nonce = "n2";
    const sig = try zwechat.util.signature.signature(allocator, &[_][]const u8{ token, ts, nonce });
    defer allocator.free(sig);

    const text_xml = "<xml><ToUserName><![CDATA[gh]]></ToUserName><FromUserName><![CDATA[o_draw]]></FromUserName><CreateTime>1700000000</CreateTime><MsgType><![CDATA[text]]></MsgType><Content><![CDATA[抽奖]]></Content></xml>";
    const r = try wechat_svc.handleCallback(allocator, token, .{ .signature = sig, .timestamp = ts, .nonce = nonce }, text_xml);
    defer allocator.free(r);
    try std.testing.expect(std.mem.indexOf(u8, r, "抽中") != null);
    try std.testing.expect(std.mem.indexOf(u8, r, "10积分") != null);

    // 中奖记录落库。
    var list = try draw_svc.list(1, 20, 1, account_id);
    defer list.free(allocator);
    try std.testing.expectEqual(@as(i64, 1), list.total);
}

test "checkin: unbound module declines, falls through to default reply" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();

    var account_store = account.persistence.AccountStore.init(allocator, env.client);
    var account_svc = account.service.AccountService.init(allocator, std.testing.io, &account_store);
    var rule_store = rule.persistence.RuleStore.init(allocator, env.client);
    var rule_svc = rule.service.RuleService.init(allocator, std.testing.io, &rule_store);
    var fan_store = member.persistence.FanStore.init(allocator, env.client);
    var member_svc = member.service.MemberService.init(allocator, std.testing.io, &fan_store);
    var setting_store = setting.persistence.SettingStore.init(allocator, env.client);
    var message_store = message.persistence.MessageStore.init(allocator, env.client);
    var module_store = appmod.persistence.ModuleStore.init(allocator, env.client);
    var module_svc = appmod.service.ModuleService.init(allocator, std.testing.io, &module_store);
    var checkin_store = checkin.persistence.CheckinStore.init(allocator, env.client);
    var checkin_svc = checkin.service.CheckinService.init(allocator, std.testing.io, &checkin_store);

    var wechat_svc = message.service.WechatService.init(allocator, std.testing.io, &account_svc, &rule_svc, &member_svc, &setting_store, &message_store);
    wechat_svc.module_svc = &module_svc;
    var checkin_ctx = checkin.service.ReceiverCtx{ .module_svc = &module_svc, .checkin_svc = &checkin_svc, .io = std.testing.io };
    try wechat_svc.registerReceiver(.{ .module_name = "checkin", .ctx = &checkin_ctx, .handle = checkin.service.receiverHandle });

    const account_id = try account_svc.create(1, "测试公众号", "wechat");
    _ = try account_svc.upsertWechat(1, account_id, .{ .appid = "wx1", .secret = "s", .token = "tokd", .encoding_aes_key = "", .verified = false });
    // 注意：不绑定 checkin 模块 → receiver 不应被分发。
    _ = try setting_store.set(1, "wechat_default_reply", "默认回复", 100);

    const token = "tokd";
    var ts_buf: [16]u8 = undefined;
    const ts = try std.fmt.bufPrint(&ts_buf, "{d}", .{zigmodu.time.wallClockSeconds(std.testing.io)});
    const nonce = "n1";
    const sig = try zwechat.util.signature.signature(allocator, &[_][]const u8{ token, ts, nonce });
    defer allocator.free(sig);

    const text_xml = "<xml><ToUserName><![CDATA[gh]]></ToUserName><FromUserName><![CDATA[o_8]]></FromUserName><CreateTime>1700000000</CreateTime><MsgType><![CDATA[text]]></MsgType><Content><![CDATA[签到]]></Content></xml>";
    const reply = try wechat_svc.handleCallback(allocator, token, .{ .signature = sig, .timestamp = ts, .nonce = nonce }, text_xml);
    defer allocator.free(reply);
    try std.testing.expect(std.mem.indexOf(u8, reply, "默认回复") != null);
    // 未绑定 → 无签到记录落库。
    var list = try checkin_svc.list(1, 20, 1, account_id);
    defer list.free(allocator);
    try std.testing.expectEqual(@as(i64, 0), list.total);
}
