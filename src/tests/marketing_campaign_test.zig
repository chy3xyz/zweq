//! 营销：优惠券 / 投票 / 秒杀（自 marketing_test.zig 拆分，测试正文逐字搬运）。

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

test "coupon: create/claim/use lifecycle + stock/limit" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = coupon.persistence.CouponStore.init(allocator, env.client);
    var svc = coupon.service.CouponService.init(allocator, std.testing.io, &store);

    // 建券：总量 2，每人限领 1。
    const cid = try svc.createCoupon(1, 9, "满100减20", 2000, 10000, 2, 1, 0, 0, 1);
    const c = (try svc.getCoupon(cid)).?;
    defer c.free(allocator);
    try std.testing.expectEqualStrings("满100减20", c.title);
    try std.testing.expectEqualStrings("2000", c.amount);

    // 领券：券码 CP- 前缀。
    const code1 = try svc.claimCoupon(allocator, 1, 9, "o_a", cid);
    defer allocator.free(code1);
    try std.testing.expect(std.mem.startsWith(u8, code1, "CP-"));

    // 每人限领 1：同用户再领 → LimitReached。
    try std.testing.expectError(error.LimitReached, svc.claimCoupon(allocator, 1, 9, "o_a", cid));

    // 库存：总量 2，已发 1，再发 1 给另一用户 → 成功；第 3 个 → OutOfStock。
    const code2 = try svc.claimCoupon(allocator, 1, 9, "o_b", cid);
    defer allocator.free(code2);
    try std.testing.expectError(error.OutOfStock, svc.claimCoupon(allocator, 1, 9, "o_c", cid));

    // 核销：unused→used 幂等。
    try svc.useCoupon(code1);
    try std.testing.expectError(error.AlreadyUsed, svc.useCoupon(code1));

    // 领取记录落库。
    var list = try svc.listUserCoupons(1, 20, 1, 9, null, "", "");
    defer list.free(allocator);
    try std.testing.expectEqual(@as(i64, 2), list.total);

    // 过期券：end_at 已过 → Expired。
    const cid2 = try svc.createCoupon(1, 9, "过期券", 100, 0, 0, 1, 0, 1000, 1);
    try std.testing.expectError(error.Expired, svc.claimCoupon(allocator, 1, 9, "o_d", cid2));
}

test "coupon: module receiver handles 领券" {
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
    var coupon_store = coupon.persistence.CouponStore.init(allocator, env.client);
    var coupon_svc = coupon.service.CouponService.init(allocator, std.testing.io, &coupon_store);

    var wechat_svc = message.service.WechatService.init(allocator, std.testing.io, &account_svc, &rule_svc, &member_svc, &setting_store, &message_store);
    wechat_svc.module_svc = &module_svc;
    var coupon_ctx = coupon.service.ReceiverCtx{ .module_svc = &module_svc, .coupon_svc = &coupon_svc, .io = std.testing.io };
    try wechat_svc.registerReceiver(.{ .module_name = "coupon", .ctx = &coupon_ctx, .handle = coupon.service.receiverHandle });

    const account_id = try account_svc.create(1, "券测试号", "wechat");
    _ = try account_svc.upsertWechat(1, account_id, .{ .appid = "wx1", .secret = "s", .token = "tokcp", .encoding_aes_key = "", .verified = false });
    _ = try module_svc.bind(1, account_id, "coupon", "active");
    _ = try coupon_svc.createCoupon(1, account_id, "新人券", 500, 0, 10, 1, 0, 0, 1);

    const token = "tokcp";
    var ts_buf: [16]u8 = undefined;
    const ts = try std.fmt.bufPrint(&ts_buf, "{d}", .{zigmodu.time.wallClockSeconds(std.testing.io)});
    const nonce = "ncp";
    const sig = try zwechat.util.signature.signature(allocator, &[_][]const u8{ token, ts, nonce });
    defer allocator.free(sig);

    const text_xml = "<xml><ToUserName><![CDATA[gh]]></ToUserName><FromUserName><![CDATA[o_cp]]></FromUserName><CreateTime>1700000000</CreateTime><MsgType><![CDATA[text]]></MsgType><Content><![CDATA[领券]]></Content></xml>";
    const r = try wechat_svc.handleCallback(allocator, token, .{ .signature = sig, .timestamp = ts, .nonce = nonce }, text_xml);
    defer allocator.free(r);
    try std.testing.expect(std.mem.indexOf(u8, r, "领券成功") != null);
    try std.testing.expect(std.mem.indexOf(u8, r, "CP-") != null);

    // 已领满（每人限领 1）→ 回复「已领完」。
    const r2 = try wechat_svc.handleCallback(allocator, token, .{ .signature = sig, .timestamp = ts, .nonce = nonce }, text_xml);
    defer allocator.free(r2);
    try std.testing.expect(std.mem.indexOf(u8, r2, "已领完") != null);
}

test "vote: create/vote/tally lifecycle + dedup" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = vote.persistence.VoteStore.init(allocator, env.client);
    var svc = vote.service.VoteService.init(allocator, std.testing.io, &store);

    const vid = try svc.createVote(1, 9, "最喜欢的语言", "[\"Zig\",\"Rust\",\"Go\"]", 0);
    const v = (try svc.getVote(vid)).?;
    defer v.free(allocator);
    try std.testing.expectEqualStrings("最喜欢的语言", v.title);

    // 投票：o_a 投 0（Zig），o_b 投 1（Rust），o_c 投 0。
    try svc.vote(1, 9, "o_a", vid, 0);
    try svc.vote(1, 9, "o_b", vid, 1);
    try svc.vote(1, 9, "o_c", vid, 0);

    // 防重：o_a 再投 → AlreadyVoted。
    try std.testing.expectError(error.AlreadyVoted, svc.vote(1, 9, "o_a", vid, 1));

    // 计票：Zig=2, Rust=1, Go=0。
    const tally = try svc.tally(allocator, vid);
    defer allocator.free(tally);
    try std.testing.expectEqual(@as(i64, 2), tally[0]);
    try std.testing.expectEqual(@as(i64, 1), tally[1]);
    try std.testing.expectEqual(@as(i64, 0), tally[2]);

    // 非法选项 → InvalidOption。
    try std.testing.expectError(error.InvalidOption, svc.vote(1, 9, "o_d", vid, 99));
}

test "vote: module receiver handles 投票 + 投N" {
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
    var vote_store = vote.persistence.VoteStore.init(allocator, env.client);
    var vote_svc = vote.service.VoteService.init(allocator, std.testing.io, &vote_store);

    var wechat_svc = message.service.WechatService.init(allocator, std.testing.io, &account_svc, &rule_svc, &member_svc, &setting_store, &message_store);
    wechat_svc.module_svc = &module_svc;
    var vote_ctx = vote.service.ReceiverCtx{ .module_svc = &module_svc, .vote_svc = &vote_svc, .io = std.testing.io };
    try wechat_svc.registerReceiver(.{ .module_name = "vote", .ctx = &vote_ctx, .handle = vote.service.receiverHandle });

    const account_id = try account_svc.create(1, "投票测试号", "wechat");
    _ = try account_svc.upsertWechat(1, account_id, .{ .appid = "wx1", .secret = "s", .token = "tokv", .encoding_aes_key = "", .verified = false });
    _ = try module_svc.bind(1, account_id, "vote", "active");
    _ = try vote_svc.createVote(1, account_id, "今晚吃什么", "[\"火锅\",\"烧烤\"]", 0);

    const token = "tokv";
    var ts_buf: [16]u8 = undefined;
    const ts = try std.fmt.bufPrint(&ts_buf, "{d}", .{zigmodu.time.wallClockSeconds(std.testing.io)});
    const nonce = "nv";
    const sig = try zwechat.util.signature.signature(allocator, &[_][]const u8{ token, ts, nonce });
    defer allocator.free(sig);

    // 「投票」→ 列题目 + 选项。
    const q_xml = "<xml><ToUserName><![CDATA[gh]]></ToUserName><FromUserName><![CDATA[o_v]]></FromUserName><CreateTime>1700000000</CreateTime><MsgType><![CDATA[text]]></MsgType><Content><![CDATA[投票]]></Content></xml>";
    const r1 = try wechat_svc.handleCallback(allocator, token, .{ .signature = sig, .timestamp = ts, .nonce = nonce }, q_xml);
    defer allocator.free(r1);
    try std.testing.expect(std.mem.indexOf(u8, r1, "今晚吃什么") != null);
    try std.testing.expect(std.mem.indexOf(u8, r1, "火锅") != null);

    // 「投1」→ 投票成功。
    const v_xml = "<xml><ToUserName><![CDATA[gh]]></ToUserName><FromUserName><![CDATA[o_v]]></FromUserName><CreateTime>1700000000</CreateTime><MsgType><![CDATA[text]]></MsgType><Content><![CDATA[投1]]></Content></xml>";
    const r2 = try wechat_svc.handleCallback(allocator, token, .{ .signature = sig, .timestamp = ts, .nonce = nonce }, v_xml);
    defer allocator.free(r2);
    try std.testing.expect(std.mem.indexOf(u8, r2, "投票成功") != null);

    // 再「投2」→ 已投过。
    const v2_xml = "<xml><ToUserName><![CDATA[gh]]></ToUserName><FromUserName><![CDATA[o_v]]></FromUserName><CreateTime>1700000000</CreateTime><MsgType><![CDATA[text]]></MsgType><Content><![CDATA[投2]]></Content></xml>";
    const r3 = try wechat_svc.handleCallback(allocator, token, .{ .signature = sig, .timestamp = ts, .nonce = nonce }, v2_xml);
    defer allocator.free(r3);
    try std.testing.expect(std.mem.indexOf(u8, r3, "已经投过") != null);
}

test "seckill: rush lifecycle + atomic stock + dedup" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = seckill.persistence.SeckillStore.init(allocator, env.client);
    var svc = seckill.service.SeckillService.init(allocator, std.testing.io, &store);

    const aid = try svc.createActivity(1, 9, "限时特惠", 9900, 19900, 2, 1, 0, 0, 1);

    // 抢 1 件成功，sold=1。
    _ = try svc.rush(1, 9, "o_a", aid, 1);
    const a1 = (try svc.getActivity(1, aid)).?;
    defer a1.free(allocator);
    try std.testing.expectEqual(@as(i64, 1), a1.sold);

    // 另一用户抢 1 件，sold=2（库存耗尽）。
    _ = try svc.rush(1, 9, "o_b", aid, 1);
    const a2 = (try svc.getActivity(1, aid)).?;
    defer a2.free(allocator);
    try std.testing.expectEqual(@as(i64, 2), a2.sold);

    // 第 3 件 → OutOfStock（原子扣减失败）。
    try std.testing.expectError(error.OutOfStock, svc.rush(1, 9, "o_c", aid, 1));

    // 限购：o_a 已抢 1，per_user=1 → 再抢 LimitReached。
    try std.testing.expectError(error.LimitReached, svc.rush(1, 9, "o_a", aid, 1));

    // 不存在活动 → NotFound。
    try std.testing.expectError(error.NotFound, svc.rush(1, 9, "o_x", 9999, 1));
}

test "seckill: module receiver handles 秒杀 + 抢N" {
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
    var seckill_store = seckill.persistence.SeckillStore.init(allocator, env.client);
    var seckill_svc = seckill.service.SeckillService.init(allocator, std.testing.io, &seckill_store);

    var wechat_svc = message.service.WechatService.init(allocator, std.testing.io, &account_svc, &rule_svc, &member_svc, &setting_store, &message_store);
    wechat_svc.module_svc = &module_svc;
    var seckill_ctx = seckill.service.ReceiverCtx{ .io = std.testing.io, .seckill_svc = &seckill_svc };
    try wechat_svc.registerReceiver(.{ .module_name = "seckill", .ctx = &seckill_ctx, .handle = seckill.service.receiverHandle });

    const account_id = try account_svc.create(1, "秒杀测试号", "wechat");
    _ = try account_svc.upsertWechat(1, account_id, .{ .appid = "wx1", .secret = "s", .token = "toks", .encoding_aes_key = "", .verified = false });
    _ = try module_svc.bind(1, account_id, "seckill", "active");
    _ = try seckill_svc.createActivity(1, account_id, "周年庆秒杀", 100, 500, 10, 1, 0, 0, 1);

    const token = "toks";
    var ts_buf: [16]u8 = undefined;
    const ts = try std.fmt.bufPrint(&ts_buf, "{d}", .{zigmodu.time.wallClockSeconds(std.testing.io)});
    const nonce = "ns";
    const sig = try zwechat.util.signature.signature(allocator, &[_][]const u8{ token, ts, nonce });
    defer allocator.free(sig);

    // 「秒杀」→ 列活动 + 价格 + 剩余。
    const q_xml = "<xml><ToUserName><![CDATA[gh]]></ToUserName><FromUserName><![CDATA[o_s]]></FromUserName><CreateTime>1700000000</CreateTime><MsgType><![CDATA[text]]></MsgType><Content><![CDATA[秒杀]]></Content></xml>";
    const r1 = try wechat_svc.handleCallback(allocator, token, .{ .signature = sig, .timestamp = ts, .nonce = nonce }, q_xml);
    defer allocator.free(r1);
    try std.testing.expect(std.mem.indexOf(u8, r1, "周年庆秒杀") != null);
    try std.testing.expect(std.mem.indexOf(u8, r1, "1.00") != null);

    // 「抢1」→ 抢购成功。
    const rush_xml = "<xml><ToUserName><![CDATA[gh]]></ToUserName><FromUserName><![CDATA[o_s]]></FromUserName><CreateTime>1700000000</CreateTime><MsgType><![CDATA[text]]></MsgType><Content><![CDATA[抢1]]></Content></xml>";
    const r2 = try wechat_svc.handleCallback(allocator, token, .{ .signature = sig, .timestamp = ts, .nonce = nonce }, rush_xml);
    defer allocator.free(r2);
    try std.testing.expect(std.mem.indexOf(u8, r2, "抢购成功") != null);

    // 再抢 → 每人限购。
    const r3 = try wechat_svc.handleCallback(allocator, token, .{ .signature = sig, .timestamp = ts, .nonce = nonce }, rush_xml);
    defer allocator.free(r3);
    try std.testing.expect(std.mem.indexOf(u8, r3, "每人限购") != null);
}
