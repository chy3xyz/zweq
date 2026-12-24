//! 微信出站与数据统计的服务层单测：`sendTemplate` / `sendBroadcastText` /
//! `getDatacube`。用 zwechat 的 `MockTransport` 接管**默认 HTTP 客户端**
//! （三条链路都走 `util.http.getDefaultClient`），零网络、零真实凭据。
//!
//! 覆盖：成功路径（返回值 + 实际发出的请求体）、微信 errcode → WechatApiError、
//! datacube 白名单 / 日期校验（这两条在网络之前就拒）、access_token 走缓存只取一次。

const std = @import("common.zig").std;
const zwechat = @import("common.zig").zwechat;
const account = @import("common.zig").account;
const rule = @import("common.zig").rule;
const member = @import("common.zig").member;
const setting = @import("common.zig").setting;
const message = @import("common.zig").message;
const openMemory = @import("common.zig").openMemory;
const wechat_log = @import("../services_wechat_log.zig");

const APPID = "wx1";
const SECRET = "s";
const TOKEN_URL = "https://api.weixin.qq.com/cgi-bin/token?grant_type=client_credential&appid=" ++ APPID ++ "&secret=" ++ SECRET;
const TEMPLATE_URL = "https://api.weixin.qq.com/cgi-bin/message/template/send?access_token=TEST_TOKEN";
const BROADCAST_URL = "https://api.weixin.qq.com/cgi-bin/message/mass/sendall?access_token=TEST_TOKEN";
const DATACUBE_URL = "https://api.weixin.qq.com/datacube/getusersummary?access_token=TEST_TOKEN";

const TOKEN_BODY = "{\"access_token\":\"TEST_TOKEN\",\"expires_in\":7200}";

/// 被测服务 + 账号（带微信配置）+ token 缓存。
const Fixture = struct {
    env: @import("common.zig").db_mod.StoreEnv(@import("common.zig").schema.infos, @import("common.zig").all_infos),
    account_store: account.persistence.AccountStore,
    account_svc: account.service.AccountService,
    rule_store: rule.persistence.RuleStore,
    rule_svc: rule.service.RuleService,
    fan_store: member.persistence.FanStore,
    member_svc: member.service.MemberService,
    setting_store: setting.persistence.SettingStore,
    message_store: message.persistence.MessageStore,
    token_cache: *zwechat.cache.Memory,
    svc: message.service.WechatService,
    account_id: i64,

    fn deinit(self: *Fixture, allocator: std.mem.Allocator) void {
        self.token_cache.deinit();
        allocator.destroy(self.token_cache);
        self.env.deinit();
    }
};

fn setup(allocator: std.mem.Allocator) !Fixture {
    var env = try openMemory(allocator);
    errdefer env.deinit();
    var account_store = account.persistence.AccountStore.init(allocator, env.client);
    var account_svc = account.service.AccountService.init(allocator, std.testing.io, &account_store);
    var rule_store = rule.persistence.RuleStore.init(allocator, env.client);
    var rule_svc = rule.service.RuleService.init(allocator, std.testing.io, &rule_store);
    var fan_store = member.persistence.FanStore.init(allocator, env.client);
    var member_svc = member.service.MemberService.init(allocator, std.testing.io, &fan_store);
    var setting_store = setting.persistence.SettingStore.init(allocator, env.client);
    var message_store = message.persistence.MessageStore.init(allocator, env.client);
    const token_cache = try zwechat.cache.Memory.create(allocator);
    errdefer {
        token_cache.deinit();
        allocator.destroy(token_cache);
    }
    var svc = message.service.WechatService.init(allocator, std.testing.io, &account_svc, &rule_svc, &member_svc, &setting_store, &message_store);
    svc.token_cache = token_cache;
    const account_id = try account_svc.create(1, "测试公众号", "wechat");
    _ = try account_svc.upsertWechat(1, account_id, .{
        .appid = APPID,
        .secret = SECRET,
        .token = "tok",
        .encoding_aes_key = "",
        .verified = false,
    });
    return .{
        .env = env,
        .account_store = account_store,
        .account_svc = account_svc,
        .rule_store = rule_store,
        .rule_svc = rule_svc,
        .fan_store = fan_store,
        .member_svc = member_svc,
        .setting_store = setting_store,
        .message_store = message_store,
        .token_cache = token_cache,
        .svc = svc,
        .account_id = account_id,
    };
}

fn countUri(mt: *const zwechat.util.http.MockTransport, uri: []const u8) usize {
    var n: usize = 0;
    for (mt.history.items) |h| {
        if (std.mem.eql(u8, h, uri)) n += 1;
    }
    return n;
}

test "message: sendTemplate 成功返回 msgid，请求体带 template_id/data，token 只取一次" {
    const allocator = std.testing.allocator;
    var fx = try setup(allocator);
    defer fx.deinit(allocator);

    var mt = zwechat.util.http.MockTransport.init(allocator);
    defer mt.deinit();
    try mt.addRoute(TOKEN_URL, .{ .body = TOKEN_BODY });
    try mt.addRoute(TEMPLATE_URL, .{ .body = "{\"errcode\":0,\"errmsg\":\"ok\",\"msgid\":123}" });
    const client = zwechat.util.http.getDefaultClient(allocator);
    client.setTransport(zwechat.util.http.MockTransport.dispatch, &mt);
    defer client.setTransport(null, null);

    const data = [_]message.service.TemplateDataItem{
        .{ .key = "first", .value = "你好", .color = "#173177" },
        .{ .key = "keyword1", .value = "订单 42", .color = "" },
    };
    const msgid = try fx.svc.sendTemplate(fx.account_id, "o_openid_1", "TPL_ID_1", &data);
    try std.testing.expectEqual(@as(i64, 123), msgid);

    // 实际发出的请求体：touser / template_id / data 都要在。
    const idx = mt.history.items.len - 1;
    try std.testing.expectEqualStrings(TEMPLATE_URL, mt.history.items[idx]);
    const payload = mt.payloadAt(idx);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"touser\":\"o_openid_1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"template_id\":\"TPL_ID_1\"") != null);
    // data 是按 key 聚合的对象（不是数组）：keyword1 → {value,color}。
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"keyword1\":{\"value\":\"订单 42\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"first\":{\"value\":\"你好\",\"color\":\"#173177\"}") != null);

    // 第二次发送复用缓存里的 access_token，不再打 token 接口。
    _ = try fx.svc.sendTemplate(fx.account_id, "o_openid_2", "TPL_ID_1", &data);
    try std.testing.expectEqual(@as(usize, 1), countUri(&mt, TOKEN_URL));
}

test "message: sendTemplate 微信 errcode → WechatApiError" {
    const allocator = std.testing.allocator;
    var fx = try setup(allocator);
    defer fx.deinit(allocator);

    var mt = zwechat.util.http.MockTransport.init(allocator);
    defer mt.deinit();
    try mt.addRoute(TOKEN_URL, .{ .body = TOKEN_BODY });
    // 40003 = invalid openid：非 token 失效类，callApi 不重试，直接 ApiError。
    try mt.addRoute(TEMPLATE_URL, .{ .body = "{\"errcode\":40003,\"errmsg\":\"invalid openid\"}" });
    const client = zwechat.util.http.getDefaultClient(allocator);
    client.setTransport(zwechat.util.http.MockTransport.dispatch, &mt);
    defer client.setTransport(null, null);

    const data = [_]message.service.TemplateDataItem{.{ .key = "first", .value = "x", .color = "" }};
    try std.testing.expectError(error.WechatApiError, fx.svc.sendTemplate(fx.account_id, "bad_openid", "TPL_ID_1", &data));
}

test "message: sendBroadcastText 成功返回 msg_id，请求体 is_to_all + JSON 转义" {
    const allocator = std.testing.allocator;
    var fx = try setup(allocator);
    defer fx.deinit(allocator);

    var mt = zwechat.util.http.MockTransport.init(allocator);
    defer mt.deinit();
    try mt.addRoute(TOKEN_URL, .{ .body = TOKEN_BODY });
    try mt.addRoute(BROADCAST_URL, .{ .body = "{\"errcode\":0,\"errmsg\":\"ok\",\"msg_id\":456}" });
    const client = zwechat.util.http.getDefaultClient(allocator);
    client.setTransport(zwechat.util.http.MockTransport.dispatch, &mt);
    defer client.setTransport(null, null);

    // tag_id <= 0 = 全部粉丝；内容含引号必须被 JSON 转义（这正是自实现群发的理由）。
    const msg_id = try fx.svc.sendBroadcastText(fx.account_id, 0, "含\"引号\"的内容");
    try std.testing.expectEqual(@as(i64, 456), msg_id);

    const payload = mt.payloadAt(mt.history.items.len - 1);
    // is_to_all 必须是 JSON 布尔（微信文档口径），不能是 1/0。
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"is_to_all\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"tag_id\":0") != null);
    // 内容含引号必须被转义（自实现群发的理由）。
    try std.testing.expect(std.mem.indexOf(u8, payload, "含\\\"引号\\\"的内容") != null);
}

test "message: sendBroadcastText 微信 errcode → WechatApiError" {
    const allocator = std.testing.allocator;
    var fx = try setup(allocator);
    defer fx.deinit(allocator);

    var mt = zwechat.util.http.MockTransport.init(allocator);
    defer mt.deinit();
    try mt.addRoute(TOKEN_URL, .{ .body = TOKEN_BODY });
    try mt.addRoute(BROADCAST_URL, .{ .body = "{\"errcode\":45009,\"errmsg\":\"api freq out of limit\"}" });
    const client = zwechat.util.http.getDefaultClient(allocator);
    client.setTransport(zwechat.util.http.MockTransport.dispatch, &mt);
    defer client.setTransport(null, null);

    try std.testing.expectError(error.WechatApiError, fx.svc.sendBroadcastText(fx.account_id, 7, "x"));
}

test "message: getDatacube 白名单/日期校验在前，成功时透传原始 JSON" {
    const allocator = std.testing.allocator;
    var fx = try setup(allocator);
    defer fx.deinit(allocator);

    var mt = zwechat.util.http.MockTransport.init(allocator);
    defer mt.deinit();
    try mt.addRoute(TOKEN_URL, .{ .body = TOKEN_BODY });
    try mt.addRoute(DATACUBE_URL, .{ .body = "{\"list\":[{\"ref_date\":\"2026-12-01\",\"new_user\":3}]}" });
    const client = zwechat.util.http.getDefaultClient(allocator);
    client.setTransport(zwechat.util.http.MockTransport.dispatch, &mt);
    defer client.setTransport(null, null);

    // 白名单外 / 空日期：在任何网络调用之前就拒（history 应为空）。
    try std.testing.expectError(error.InvalidDatacubeApi, fx.svc.getDatacube(fx.account_id, "getusersummaryX", "2026-12-01", "2026-12-07"));
    try std.testing.expectError(error.InvalidDate, fx.svc.getDatacube(fx.account_id, "getusersummary", "", "2026-12-07"));
    try std.testing.expectEqual(@as(usize, 0), mt.history.items.len);

    const body = try fx.svc.getDatacube(fx.account_id, "getusersummary", "2026-12-01", "2026-12-07");
    defer allocator.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"new_user\":3") != null);
    try std.testing.expectEqual(@as(usize, 1), countUri(&mt, DATACUBE_URL));
}

test "wechat_log: classify → FailureClass 与 HTTP 状态映射（transport→503，其余→502）" {
    try std.testing.expectEqual(wechat_log.FailureClass.transport, wechat_log.classify(error.ConnectTimeout, false));
    try std.testing.expectEqual(wechat_log.FailureClass.transport, wechat_log.classify(error.ReadTimeout, false));
    try std.testing.expectEqual(wechat_log.FailureClass.transport, wechat_log.classify(error.ConnectionRefused, false));
    try std.testing.expectEqual(wechat_log.FailureClass.http_status, wechat_log.classify(error.HttpStatusNotOk, false));
    try std.testing.expectEqual(wechat_log.FailureClass.decode, wechat_log.classify(error.UnexpectedToken, false));
    try std.testing.expectEqual(wechat_log.FailureClass.decode, wechat_log.classify(error.MissingField, false));
    try std.testing.expectEqual(wechat_log.FailureClass.other, wechat_log.classify(error.OutOfMemory, false));
    try std.testing.expectEqual(wechat_log.FailureClass.api, wechat_log.classify(error.HttpStatusNotOk, true));

    try std.testing.expectEqual(@as(u16, 503), wechat_log.failureStatus(.transport));
    try std.testing.expectEqual(@as(u16, 502), wechat_log.failureStatus(.api));
    try std.testing.expectEqual(@as(u16, 502), wechat_log.failureStatus(.http_status));
    try std.testing.expectEqual(@as(u16, 502), wechat_log.failureStatus(.decode));

    // 计数器按 class 累加；lastFailureClass 反映本线程最近一次失败。
    const before = wechat_log.failure_totals[wechat_log.classIndex(.transport)].load(.monotonic);
    wechat_log.logFailure("test.transport", error.ConnectTimeout);
    try std.testing.expectEqual(wechat_log.FailureClass.transport, wechat_log.lastFailureClass());
    try std.testing.expectEqual(before + 1, wechat_log.failure_totals[wechat_log.classIndex(.transport)].load(.monotonic));
    try std.testing.expectEqual(@as(u16, 503), wechat_log.statusForLastFailure());

    const api_before = wechat_log.failure_totals[wechat_log.classIndex(.api)].load(.monotonic);
    wechat_log.logErrcode("test.api", 45009, "api freq out of limit");
    try std.testing.expectEqual(wechat_log.FailureClass.api, wechat_log.lastFailureClass());
    try std.testing.expectEqual(api_before + 1, wechat_log.failure_totals[wechat_log.classIndex(.api)].load(.monotonic));
    try std.testing.expectEqual(@as(u16, 502), wechat_log.statusForLastFailure());
}

test "wechat_log: installUriModifier 把 api.weixin.qq.com 重写到测试 base（其他域名不动）" {
    defer wechat_log.installUriModifier("https://api.weixin.qq.com");
    wechat_log.installUriModifier("http://127.0.0.1:9/");
    const mod = zwechat.util.http.uri_modifier orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("http://127.0.0.1:9/cgi-bin/token?x=1", mod("https://api.weixin.qq.com/cgi-bin/token?x=1"));
    try std.testing.expectEqualStrings("https://example.com/path", mod("https://example.com/path"));
    wechat_log.installUriModifier("https://api.weixin.qq.com");
    try std.testing.expect(zwechat.util.http.uri_modifier == null);
}

test "message: 传输层失败（ConnectTimeout）→ classify transport → statusForLastFailure 503" {
    const allocator = std.testing.allocator;
    var fx = try setup(allocator);
    defer fx.deinit(allocator);

    const FailTransport = struct {
        fn dispatch(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: std.http.Method, _: []const u8, _: ?[]const u8) anyerror![]u8 {
            return error.ConnectTimeout;
        }
    };
    const client = zwechat.util.http.getDefaultClient(allocator);
    var dummy: u8 = 0;
    client.setTransport(FailTransport.dispatch, &dummy);
    defer client.setTransport(null, null);

    const data = [_]message.service.TemplateDataItem{.{ .key = "first", .value = "x", .color = "" }};
    try std.testing.expectError(error.WechatApiError, fx.svc.sendTemplate(fx.account_id, "o_openid_1", "TPL_ID_1", &data));
    try std.testing.expectEqual(wechat_log.FailureClass.transport, wechat_log.lastFailureClass());
    try std.testing.expectEqual(@as(u16, 503), wechat_log.statusForLastFailure());
}

test "message: 响应解码失败（非 JSON）→ classify decode → 502" {
    const allocator = std.testing.allocator;
    var fx = try setup(allocator);
    defer fx.deinit(allocator);

    var mt = zwechat.util.http.MockTransport.init(allocator);
    defer mt.deinit();
    try mt.addRoute(TOKEN_URL, .{ .body = TOKEN_BODY });
    try mt.addRoute(TEMPLATE_URL, .{ .body = "not-json-at-all" });
    const client = zwechat.util.http.getDefaultClient(allocator);
    client.setTransport(zwechat.util.http.MockTransport.dispatch, &mt);
    defer client.setTransport(null, null);

    const data = [_]message.service.TemplateDataItem{.{ .key = "first", .value = "x", .color = "" }};
    try std.testing.expectError(error.WechatApiError, fx.svc.sendTemplate(fx.account_id, "o_openid_1", "TPL_ID_1", &data));
    try std.testing.expectEqual(wechat_log.FailureClass.decode, wechat_log.lastFailureClass());
    try std.testing.expectEqual(@as(u16, 502), wechat_log.statusForLastFailure());
}
