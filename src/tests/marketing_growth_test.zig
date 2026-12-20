//! 营销：会员卡 / 分销（自 marketing_test.zig 拆分，测试正文逐字搬运）。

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

test "member_card: open/view/adjust lifecycle + auto level-up" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = member_card.persistence.MemberCardStore.init(allocator, env.client);
    var svc = member_card.service.MemberCardService.init(allocator, std.testing.io, &store);

    // 建两个等级：普通（0 积分 9.5 折）+ 黄金（1000 积分 9 折）。
    const normal_id = try svc.createLevel(1, 9, "普通会员", 1, 950, 100, 0, 1);
    const gold_id = try svc.createLevel(1, 9, "黄金会员", 2, 900, 200, 1000, 1);

    // 开卡 → 默认普通等级。
    try svc.openCard(1, 9, "o_m");
    var v1 = (try svc.view(1, 9, "o_m")).?;
    defer v1.free(allocator);
    try std.testing.expectEqualStrings("普通会员", v1.level_name);
    try std.testing.expectEqual(@as(i64, 0), v1.points);
    try std.testing.expectEqual(@as(i64, 950), v1.discount);

    // 重复开卡 → AlreadyOpened。
    try std.testing.expectError(error.AlreadyOpened, svc.openCard(1, 9, "o_m"));

    // 加积分 1200 → 余额 1200 + 自动升级黄金。
    try svc.adjust(1, 9, "o_m", 1200);
    var v2 = (try svc.view(1, 9, "o_m")).?;
    defer v2.free(allocator);
    try std.testing.expectEqualStrings("黄金会员", v2.level_name);
    try std.testing.expectEqual(@as(i64, 1200), v2.points);
    try std.testing.expectEqual(@as(i64, 900), v2.discount);

    // 消耗 1300 → 积分不足拒绝。
    try std.testing.expectError(error.InsufficientPoints, svc.adjust(1, 9, "o_m", -1300));

    // 消耗 500 → 余额 700，等级仍黄金（累计 1200 >= 1000）。
    try svc.adjust(1, 9, "o_m", -500);
    var v3 = (try svc.view(1, 9, "o_m")).?;
    defer v3.free(allocator);
    try std.testing.expectEqual(@as(i64, 700), v3.points);
    try std.testing.expectEqualStrings("黄金会员", v3.level_name);

    // 未办卡 → NotFound。
    try std.testing.expectError(error.NotFound, svc.adjust(1, 9, "o_nobody", 100));
    _ = normal_id;
    _ = gold_id;
}

test "member_card: module receiver handles 办卡 + 查卡" {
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
    var mc_store = member_card.persistence.MemberCardStore.init(allocator, env.client);
    var mc_svc = member_card.service.MemberCardService.init(allocator, std.testing.io, &mc_store);

    var wechat_svc = message.service.WechatService.init(allocator, std.testing.io, &account_svc, &rule_svc, &member_svc, &setting_store, &message_store);
    wechat_svc.module_svc = &module_svc;
    var mc_ctx = member_card.service.ReceiverCtx{ .io = std.testing.io, .member_svc = &mc_svc };
    try wechat_svc.registerReceiver(.{ .module_name = "member_card", .ctx = &mc_ctx, .handle = member_card.service.receiverHandle });

    const account_id = try account_svc.create(1, "会员卡测试号", "wechat");
    _ = try account_svc.upsertWechat(1, account_id, .{ .appid = "wx1", .secret = "s", .token = "tokm", .encoding_aes_key = "", .verified = false });
    _ = try module_svc.bind(1, account_id, "member_card", "active");
    _ = try mc_svc.createLevel(1, account_id, "普通会员", 1, 950, 100, 0, 1);

    const token = "tokm";
    var ts_buf: [16]u8 = undefined;
    const ts = try std.fmt.bufPrint(&ts_buf, "{d}", .{zigmodu.time.wallClockSeconds(std.testing.io)});
    const nonce = "nm";
    const sig = try zwechat.util.signature.signature(allocator, &[_][]const u8{ token, ts, nonce });
    defer allocator.free(sig);

    // 「办卡」→ 成功。
    const open_xml = "<xml><ToUserName><![CDATA[gh]]></ToUserName><FromUserName><![CDATA[o_mc]]></FromUserName><CreateTime>1700000000</CreateTime><MsgType><![CDATA[text]]></MsgType><Content><![CDATA[办卡]]></Content></xml>";
    const r1 = try wechat_svc.handleCallback(allocator, token, .{ .signature = sig, .timestamp = ts, .nonce = nonce }, open_xml);
    defer allocator.free(r1);
    try std.testing.expect(std.mem.indexOf(u8, r1, "办卡成功") != null);

    // 「查卡」→ 等级 + 积分 + 折扣。
    const view_xml = "<xml><ToUserName><![CDATA[gh]]></ToUserName><FromUserName><![CDATA[o_mc]]></FromUserName><CreateTime>1700000000</CreateTime><MsgType><![CDATA[text]]></MsgType><Content><![CDATA[查卡]]></Content></xml>";
    const r2 = try wechat_svc.handleCallback(allocator, token, .{ .signature = sig, .timestamp = ts, .nonce = nonce }, view_xml);
    defer allocator.free(r2);
    try std.testing.expect(std.mem.indexOf(u8, r2, "普通会员") != null);
    try std.testing.expect(std.mem.indexOf(u8, r2, "积分") != null);
    try std.testing.expect(std.mem.indexOf(u8, r2, "9.50 折") != null);

    // 再「办卡」→ 已办过。
    const r3 = try wechat_svc.handleCallback(allocator, token, .{ .signature = sig, .timestamp = ts, .nonce = nonce }, open_xml);
    defer allocator.free(r3);
    try std.testing.expect(std.mem.indexOf(u8, r3, "已经办过") != null);
}

test "distribution: join/3-level commission/withdraw lifecycle" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = distribution.persistence.DistributionStore.init(allocator, env.client);
    var svc = distribution.service.DistributionService.init(allocator, std.testing.io, &store);

    // 三级链：A(顶) ← B(中) ← C(买家分销员)。
    try svc.becomeDistributor(1, 9, "o_A", "");
    try svc.becomeDistributor(1, 9, "o_B", "o_A");
    try svc.becomeDistributor(1, 9, "o_C", "o_B");

    // 重复加盟 → AlreadyDistributor。
    try std.testing.expectError(error.AlreadyDistributor, svc.becomeDistributor(1, 9, "o_B", ""));
    // 上级无效 → InvalidParent（自己不能做自己上级）。
    try std.testing.expectError(error.InvalidParent, svc.becomeDistributor(1, 9, "o_X", "o_X"));
    try std.testing.expectError(error.InvalidParent, svc.becomeDistributor(1, 9, "o_X", "o_NotFound"));

    // C 消费 10000 分 → 一级上级 B 得 10%（1000）、二级上级 A 得 5%（500）。
    const count = try svc.distribute(1, 9, "o_C", 10000);
    try std.testing.expectEqual(@as(usize, 2), count);

    const a = (try svc.getDistributor(1, 9, "o_A")).?;
    defer a.free(allocator);
    const b = (try svc.getDistributor(1, 9, "o_B")).?;
    defer b.free(allocator);
    const c = (try svc.getDistributor(1, 9, "o_C")).?;
    defer c.free(allocator);
    try std.testing.expectEqualStrings("500", a.commission_balance);
    try std.testing.expectEqualStrings("1000", b.commission_balance);
    try std.testing.expectEqualStrings("0", c.commission_balance);

    // B 提现 700 → 余额 300；超额提现拒绝。
    try svc.withdraw(1, 9, "o_B", 700);
    const b2 = (try svc.getDistributor(1, 9, "o_B")).?;
    defer b2.free(allocator);
    try std.testing.expectEqualStrings("300", b2.commission_balance);
    try std.testing.expectError(error.InsufficientBalance, svc.withdraw(1, 9, "o_B", 400));
}

test "distribution: module receiver handles 加盟 + 分销" {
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
    var dist_store = distribution.persistence.DistributionStore.init(allocator, env.client);
    var dist_svc = distribution.service.DistributionService.init(allocator, std.testing.io, &dist_store);

    var wechat_svc = message.service.WechatService.init(allocator, std.testing.io, &account_svc, &rule_svc, &member_svc, &setting_store, &message_store);
    wechat_svc.module_svc = &module_svc;
    var dist_ctx = distribution.service.ReceiverCtx{ .io = std.testing.io, .dist_svc = &dist_svc };
    try wechat_svc.registerReceiver(.{ .module_name = "distribution", .ctx = &dist_ctx, .handle = distribution.service.receiverHandle });

    const account_id = try account_svc.create(1, "分销测试号", "wechat");
    _ = try account_svc.upsertWechat(1, account_id, .{ .appid = "wx1", .secret = "s", .token = "tokd", .encoding_aes_key = "", .verified = false });
    _ = try module_svc.bind(1, account_id, "distribution", "active");

    const token = "tokd";
    var ts_buf: [16]u8 = undefined;
    const ts = try std.fmt.bufPrint(&ts_buf, "{d}", .{zigmodu.time.wallClockSeconds(std.testing.io)});
    const nonce = "nd";
    const sig = try zwechat.util.signature.signature(allocator, &[_][]const u8{ token, ts, nonce });
    defer allocator.free(sig);

    // 「加盟」→ 成功。
    const join_xml = "<xml><ToUserName><![CDATA[gh]]></ToUserName><FromUserName><![CDATA[o_d]]></FromUserName><CreateTime>1700000000</CreateTime><MsgType><![CDATA[text]]></MsgType><Content><![CDATA[加盟]]></Content></xml>";
    const r1 = try wechat_svc.handleCallback(allocator, token, .{ .signature = sig, .timestamp = ts, .nonce = nonce }, join_xml);
    defer allocator.free(r1);
    try std.testing.expect(std.mem.indexOf(u8, r1, "加盟成功") != null);

    // 「分销」→ 佣金余额 0.00 元。
    const view_xml = "<xml><ToUserName><![CDATA[gh]]></ToUserName><FromUserName><![CDATA[o_d]]></FromUserName><CreateTime>1700000000</CreateTime><MsgType><![CDATA[text]]></MsgType><Content><![CDATA[分销]]></Content></xml>";
    const r2 = try wechat_svc.handleCallback(allocator, token, .{ .signature = sig, .timestamp = ts, .nonce = nonce }, view_xml);
    defer allocator.free(r2);
    try std.testing.expect(std.mem.indexOf(u8, r2, "佣金余额") != null);
    try std.testing.expect(std.mem.indexOf(u8, r2, "0.00 元") != null);

    // 再「加盟」→ 已是分销员。
    const r3 = try wechat_svc.handleCallback(allocator, token, .{ .signature = sig, .timestamp = ts, .nonce = nonce }, join_xml);
    defer allocator.free(r3);
    try std.testing.expect(std.mem.indexOf(u8, r3, "已经是分销员") != null);
}
