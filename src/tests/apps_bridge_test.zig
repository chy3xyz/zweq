//! apps 测试：bridge 声明 / 签名 / token / 契约 / 幂等（自 apps_test.zig 拆分，测试正文逐字搬运）。

const std = @import("common.zig").std;
const zigmodu = @import("common.zig").zigmodu;
const apps = @import("common.zig").apps;
const app_runtime = @import("common.zig").app_runtime;
const openMemory = @import("common.zig").openMemory;
const task = @import("common.zig").task;
const permission = @import("common.zig").permission;
const event_hub = apps.event_hub;
const zent = @import("common.zig").zent;

test "apps: manifest.bridge 能力声明（合法 / 非法 / 重复 / 数量上限）" {
    const allocator = std.testing.allocator;
    var p = try apps.manifest.parse(allocator, "{\"bridge\":[\"audit.log\",\"setting.get\"]}", "x");
    defer p.deinit();
    try std.testing.expectEqual(@as(usize, 2), p.value.bridge.len);
    try std.testing.expectEqualStrings("audit.log", p.value.bridge[0]);

    // 顶层 bridge 与 modules 可以共存（不属于互斥的扁平字段）。
    var pm = try apps.manifest.parse(allocator, "{\"modules\":[{\"name\":\"a\",\"title\":\"A\"}],\"bridge\":[\"audit.log\"]}", "x");
    defer pm.deinit();
    try std.testing.expectEqual(@as(usize, 1), pm.value.bridge.len);

    try std.testing.expectError(error.InvalidManifest, apps.manifest.parse(allocator, "{\"bridge\":[\"audit.log\",\"audit.log\"]}", "x"));
    try std.testing.expectError(error.InvalidManifest, apps.manifest.parse(allocator, "{\"bridge\":[\"Audit.log\"]}", "x"));
    try std.testing.expectError(error.InvalidManifest, apps.manifest.parse(allocator, "{\"bridge\":[\"1bad\"]}", "x"));
    try std.testing.expectError(error.InvalidManifest, apps.manifest.parse(allocator, "{\"bridge\":[\"bad cap\"]}", "x"));
    try std.testing.expectError(error.InvalidManifest, apps.manifest.parse(allocator, "{\"bridge\":[\"bad/cap\"]}", "x"));

    var long_buf: [65]u8 = undefined;
    @memset(&long_buf, 'a');
    const long_json = try std.fmt.allocPrint(allocator, "{{\"bridge\":[\"{s}\"]}}", .{long_buf[0..]});
    defer allocator.free(long_json);
    try std.testing.expectError(error.InvalidManifest, apps.manifest.parse(allocator, long_json, "x"));

    var j32 = std.ArrayList(u8).empty;
    defer j32.deinit(allocator);
    try j32.appendSlice(allocator, "{\"bridge\":[");
    for (0..32) |i| {
        if (i > 0) try j32.append(allocator, ',');
        try j32.print(allocator, "\"cap{d}\"", .{i});
    }
    try j32.appendSlice(allocator, "]}");
    var p32 = try apps.manifest.parse(allocator, j32.items, "x");
    p32.deinit();

    var j33 = std.ArrayList(u8).empty;
    defer j33.deinit(allocator);
    try j33.appendSlice(allocator, "{\"bridge\":[");
    for (0..33) |i| {
        if (i > 0) try j33.append(allocator, ',');
        try j33.print(allocator, "\"cap{d}\"", .{i});
    }
    try j33.appendSlice(allocator, "]}");
    try std.testing.expectError(error.InvalidManifest, apps.manifest.parse(allocator, j33.items, "x"));
}

test "apps: bridge HMAC 签名向量 / 篡改失败 / 时间窗" {
    const path = "/api/v1/apps/x/bridge/audit.log";
    const sig = app_runtime.bridge.signHex("s3cret", "POST", path, "1700000000", "1");
    try std.testing.expectEqualStrings("34eca279d62a578177b103972f7affa338c64fa16a937b9771b199ca6ae4ae52", &sig);
    try std.testing.expect(app_runtime.bridge.verifySignature("s3cret", "POST", path, "1700000000", "1", &sig));
    try std.testing.expect(!app_runtime.bridge.verifySignature("wrong", "POST", path, "1700000000", "1", &sig));
    try std.testing.expect(!app_runtime.bridge.verifySignature("s3cret", "GET", path, "1700000000", "1", &sig));
    try std.testing.expect(!app_runtime.bridge.verifySignature("s3cret", "POST", "/api/v1/apps/x/bridge/setting.get", "1700000000", "1", &sig));
    try std.testing.expect(!app_runtime.bridge.verifySignature("s3cret", "POST", path, "1700000001", "1", &sig));
    try std.testing.expect(!app_runtime.bridge.verifySignature("s3cret", "POST", path, "1700000000", "2", &sig));
    try std.testing.expect(!app_runtime.bridge.verifySignature("", "POST", path, "1700000000", "1", &sig));
    try std.testing.expect(!app_runtime.bridge.verifySignature("s3cret", "POST", path, "1700000000", "1", "deadbeef"));

    try std.testing.expect(app_runtime.bridge.timestampFresh(1700000000, "1700000000"));
    try std.testing.expect(app_runtime.bridge.timestampFresh(1700000300, "1700000000"));
    try std.testing.expect(app_runtime.bridge.timestampFresh(1699999700, "1700000000"));
    try std.testing.expect(!app_runtime.bridge.timestampFresh(1700000301, "1700000000"));
    try std.testing.expect(!app_runtime.bridge.timestampFresh(1699999699, "1700000000"));
    try std.testing.expect(!app_runtime.bridge.timestampFresh(1700000000, "abc"));
    try std.testing.expect(!app_runtime.bridge.timestampFresh(1700000000, ""));
}

test "apps: bridge install token（zqt.* 解析 / 验签 / 篡改 / 错 slug）" {
    const allocator = std.testing.allocator;
    const tok = try app_runtime.bridge.buildInstallToken(allocator, "s3cret", 1, "x");
    defer allocator.free(tok);
    try std.testing.expectEqualStrings("zqt.1.x.1ac556220a4e63a00d38b8322548d5f561f5ffde1eddec2321c2da7ef786a59d", tok);

    const parsed = app_runtime.bridge.parseInstallToken(tok).?;
    try std.testing.expectEqual(@as(i64, 1), parsed.tenant_id);
    try std.testing.expectEqualStrings("x", parsed.slug);

    try std.testing.expect(app_runtime.bridge.verifyInstallToken("s3cret", tok, "x"));
    try std.testing.expect(!app_runtime.bridge.verifyInstallToken("wrong", tok, "x"));
    try std.testing.expect(!app_runtime.bridge.verifyInstallToken("s3cret", tok, "y"));
    try std.testing.expect(!app_runtime.bridge.verifyInstallToken("", tok, "x"));

    const tampered = try allocator.dupe(u8, tok);
    defer allocator.free(tampered);
    tampered[tampered.len - 1] = if (tampered[tampered.len - 1] == '0') '1' else '0';
    try std.testing.expect(!app_runtime.bridge.verifyInstallToken("s3cret", tampered, "x"));

    // 非规范 / 畸形 → 解析失败。
    try std.testing.expect(app_runtime.bridge.parseInstallToken("") == null);
    try std.testing.expect(app_runtime.bridge.parseInstallToken("zqt.1.x") == null);
    try std.testing.expect(app_runtime.bridge.parseInstallToken("zqt.01.x.0000000000000000000000000000000000000000000000000000000000000000") == null);
    try std.testing.expect(app_runtime.bridge.parseInstallToken("zqt.1.x.zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz0") == null);

    // 换 tenant 即不同（tenant 在签名原文里）；同 secret/tenant/slug 的 token 是确定性的。
    const tok2 = try app_runtime.bridge.buildInstallToken(allocator, "s3cret", 2, "x");
    defer allocator.free(tok2);
    try std.testing.expect(app_runtime.bridge.verifyInstallToken("s3cret", tok2, "x"));
    try std.testing.expect(!std.mem.eql(u8, tok, tok2));

    // Authorization：只认 Bearer zqt.*（scheme 大小写不敏感）；管理端 JWT 等不是安装 token。
    const hdr = try std.fmt.allocPrint(allocator, "Bearer {s}", .{tok});
    defer allocator.free(hdr);
    try std.testing.expectEqualStrings(tok, app_runtime.bridge.bearerInstallToken(hdr).?);
    const hdr_lower = try std.fmt.allocPrint(allocator, "bearer {s}", .{tok});
    defer allocator.free(hdr_lower);
    try std.testing.expectEqualStrings(tok, app_runtime.bridge.bearerInstallToken(hdr_lower).?);
    try std.testing.expect(app_runtime.bridge.bearerInstallToken("Bearer eyJhbGciOiJIUzI1NiJ9.e30.x") == null);
    try std.testing.expect(app_runtime.bridge.bearerInstallToken("Basic zqt.1.x.abc") == null);
    try std.testing.expect(app_runtime.bridge.bearerInstallToken("Bearer ") == null);
}

test "apps: bridge capability + secret setting key 判定" {
    const caps = [_][]const u8{ "audit.log", "setting.get" };
    try std.testing.expect(app_runtime.bridge.hasCapability(&caps, "audit.log"));
    try std.testing.expect(!app_runtime.bridge.hasCapability(&caps, "setting.set"));
    const none = [_][]const u8{};
    try std.testing.expect(!app_runtime.bridge.hasCapability(&none, "x"));
    try std.testing.expect(app_runtime.bridge.isSecretSettingKey("wechat_pay_private_key"));
    try std.testing.expect(app_runtime.bridge.isSecretSettingKey("api_key"));
    try std.testing.expect(app_runtime.bridge.isSecretSettingKey("my_SECRET_x"));
    try std.testing.expect(!app_runtime.bridge.isSecretSettingKey("site_name"));
    try std.testing.expect(!app_runtime.bridge.isSecretSettingKey("wechat_default_reply"));
}

test "apps: bridge task.enqueue 仅允许 app.<slug>.* 命名空间" {
    try std.testing.expect(app_runtime.bridge.isAllowedTaskName("app.bridgegate.probe", "bridgegate"));
    try std.testing.expect(app_runtime.bridge.isAllowedTaskName("app.bridgegate.sub.action_1", "bridgegate"));
    try std.testing.expect(!app_runtime.bridge.isAllowedTaskName("apps.event.deliver", "bridgegate"));
    try std.testing.expect(!app_runtime.bridge.isAllowedTaskName("mail.send", "bridgegate"));
    try std.testing.expect(!app_runtime.bridge.isAllowedTaskName("app.bridgegate", "bridgegate"));
    try std.testing.expect(!app_runtime.bridge.isAllowedTaskName("app.bridgegate.", "bridgegate"));
    try std.testing.expect(!app_runtime.bridge.isAllowedTaskName("app.other.probe", "bridgegate"));
    try std.testing.expect(!app_runtime.bridge.isAllowedTaskName("app.bridgegate.probe x", "bridgegate"));
    try std.testing.expect(!app_runtime.bridge.isAllowedTaskName("", "bridgegate"));
    try std.testing.expect(!app_runtime.bridge.isAllowedTaskName("app.bridgegate.probe", ""));
    var long_name: [200]u8 = undefined;
    const prefix = "app.bridgegate.";
    @memcpy(long_name[0..prefix.len], prefix);
    @memset(long_name[prefix.len..], 'a');
    try std.testing.expect(!app_runtime.bridge.isAllowedTaskName(&long_name, "bridgegate"));
}

test "apps: bridge v3 query helper（page / page_size / id / openid）" {
    const pq = app_runtime.bridge.parsePageQuery(null, null).?;
    try std.testing.expectEqual(@as(usize, 1), pq.page);
    try std.testing.expectEqual(@as(usize, 20), pq.page_size);
    const pq2 = app_runtime.bridge.parsePageQuery("3", "100").?;
    try std.testing.expectEqual(@as(usize, 3), pq2.page);
    try std.testing.expectEqual(@as(usize, 100), pq2.page_size);
    try std.testing.expectEqual(@as(usize, 1), app_runtime.bridge.parsePageQuery(null, "10").?.page);
    try std.testing.expectEqual(@as(usize, 20), app_runtime.bridge.parsePageQuery("2", null).?.page_size);
    try std.testing.expect(app_runtime.bridge.parsePageQuery("0", "10") == null);
    try std.testing.expect(app_runtime.bridge.parsePageQuery("1", "0") == null);
    try std.testing.expect(app_runtime.bridge.parsePageQuery("1", "101") == null);
    try std.testing.expect(app_runtime.bridge.parsePageQuery("x", "10") == null);
    try std.testing.expect(app_runtime.bridge.parsePageQuery("1", "") == null);
    try std.testing.expect(app_runtime.bridge.parsePageQuery("-1", "10") == null);

    try std.testing.expectEqual(@as(i64, 0), app_runtime.bridge.parseNonNegativeId("0").?);
    try std.testing.expectEqual(@as(i64, 42), app_runtime.bridge.parseNonNegativeId("42").?);
    try std.testing.expect(app_runtime.bridge.parseNonNegativeId("-1") == null);
    try std.testing.expect(app_runtime.bridge.parseNonNegativeId("abc") == null);
    try std.testing.expect(app_runtime.bridge.parseNonNegativeId("") == null);

    try std.testing.expect(app_runtime.bridge.isValidOpenid("abc"));
    try std.testing.expect(!app_runtime.bridge.isValidOpenid(""));
    var long_openid: [129]u8 = undefined;
    @memset(&long_openid, 'a');
    try std.testing.expect(!app_runtime.bridge.isValidOpenid(&long_openid));
    try std.testing.expect(app_runtime.bridge.isValidOpenid(long_openid[0..128]));
}

test "apps: bridge v3 只读能力 manifest 声明" {
    const allocator = std.testing.allocator;
    var p = try apps.manifest.parse(allocator, "{\"bridge\":[\"payment.wallet\",\"coupon.userlist\",\"member_card.view\",\"distribution.get\"]}", "x");
    defer p.deinit();
    try std.testing.expectEqual(@as(usize, 4), p.value.bridge.len);
    try std.testing.expect(app_runtime.bridge.hasCapability(p.value.bridge, "payment.wallet"));
    try std.testing.expect(app_runtime.bridge.hasCapability(p.value.bridge, "coupon.userlist"));
    try std.testing.expect(app_runtime.bridge.hasCapability(p.value.bridge, "member_card.view"));
    try std.testing.expect(app_runtime.bridge.hasCapability(p.value.bridge, "distribution.get"));
}

test "apps: bridge contract 单一契约源（name 唯一 / find / index）" {
    const c = app_runtime.bridge_contract;
    try std.testing.expectEqual(@as(usize, 11), c.all.len);
    for (c.all, 0..) |cap, i| {
        try std.testing.expectEqual(i, c.indexOf(cap.name).?);
        try std.testing.expect(cap.version >= 1);
        for (c.all[0..i]) |prev| {
            try std.testing.expect(!std.mem.eql(u8, prev.name, cap.name));
        }
    }
    try std.testing.expect(c.find("audit.log") != null);
    try std.testing.expect(c.find("nope") == null);
    // bridge.batch 追加在末尾（index 9，dispatch switch 新 case）且是写型 POST。
    const batch = c.find("bridge.batch").?;
    try std.testing.expectEqual(@as(usize, 9), c.indexOf("bridge.batch").?);
    try std.testing.expect(batch.method == .POST);
    try std.testing.expect(!batch.idempotent);
    // member.fan.login 追加在末尾（index 10）且是写型 POST。
    const fan_login = c.find("member.fan.login").?;
    try std.testing.expectEqual(@as(usize, 10), c.indexOf("member.fan.login").?);
    try std.testing.expect(fan_login.method == .POST);
    try std.testing.expect(!fan_login.idempotent);
}

test "apps: bridge Idempotency-Key 解析 + 幂等缓存读写（维度隔离）" {
    try std.testing.expectEqualStrings("k1", app_runtime.bridge.parseIdempotencyKey(" k1 ").?);
    try std.testing.expect(app_runtime.bridge.parseIdempotencyKey("") == null);
    try std.testing.expect(app_runtime.bridge.parseIdempotencyKey("   ") == null);
    var keybuf: [app_runtime.bridge.MAX_IDEMPOTENCY_KEY_BYTES + 1]u8 = undefined;
    @memset(keybuf[0..], 'x');
    try std.testing.expect(app_runtime.bridge.parseIdempotencyKey(&keybuf) == null);
    try std.testing.expect(app_runtime.bridge.parseIdempotencyKey(keybuf[0 .. keybuf.len - 1]) != null);

    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    try std.testing.expect((try store.getIdempotency(1, "x", "audit.log", "k1")) == null);
    _ = try store.putIdempotency(1, "x", "audit.log", "k1", "{\"logged\":true}", 1000);
    const hit = (try store.getIdempotency(1, "x", "audit.log", "k1")).?;
    defer hit.free(allocator);
    try std.testing.expectEqualStrings("{\"logged\":true}", hit.result_json);
    // tenant / slug / capability / key 任一不同都查不到。
    try std.testing.expect((try store.getIdempotency(2, "x", "audit.log", "k1")) == null);
    try std.testing.expect((try store.getIdempotency(1, "y", "audit.log", "k1")) == null);
    try std.testing.expect((try store.getIdempotency(1, "x", "task.enqueue", "k1")) == null);
    try std.testing.expect((try store.getIdempotency(1, "x", "audit.log", "k2")) == null);
}

test "apps: bridge coupon.userlist cursor helper（p<page> 往返 / 非法拒绝）" {
    try std.testing.expectEqual(@as(?usize, 2), app_runtime.bridge.parseCouponCursor("p2"));
    try std.testing.expect(app_runtime.bridge.parseCouponCursor("p0") == null);
    try std.testing.expect(app_runtime.bridge.parseCouponCursor("p") == null);
    try std.testing.expect(app_runtime.bridge.parseCouponCursor("px") == null);
    try std.testing.expect(app_runtime.bridge.parseCouponCursor("2") == null);
    try std.testing.expect(app_runtime.bridge.parseCouponCursor("") == null);
    const s = try app_runtime.bridge.encodeCouponCursor(std.testing.allocator, 3);
    defer std.testing.allocator.free(s);
    try std.testing.expectEqualStrings("p3", s);
    try std.testing.expectEqual(@as(?usize, 3), app_runtime.bridge.parseCouponCursor(s));
}
