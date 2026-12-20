//! 商城支付：余额套餐 / C-token / 支付参数 / mock 支付回执（自 shop_ops_test.zig 拆分，测试正文逐字搬运）。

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

test "shop: balance plan recharge (Bonus) lifecycle" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = shop.persistence.ShopStore.init(allocator, env.client);
    var svc = shop.service.ShopService.init(allocator, std.testing.io, &store);
    var pay_store = payment.persistence.PaymentStore.init(allocator, env.client);
    var pay_svc = payment.service.PaymentService.init(allocator, std.testing.io, &pay_store);
    var fan_store = member.persistence.FanStore.init(allocator, env.client);
    svc.payment_svc = &pay_svc;
    svc.fan_store = &fan_store;

    // 粉丝 + 套餐（充 100 送 20）。
    const now_ts = zigmodu.time.wallClockSeconds(std.testing.io);
    const fan_id = try fan_store.upsert(1, 9, "o_plan", "", "储值用户", "", true, now_ts, now_ts);
    const plan_id = try svc.createBalancePlan(1, 9, "充100送20", 10000, 2000);

    // 列表（仅上架）。
    const plans = try svc.listBalancePlans(1, 9);
    defer {
        for (plans) |p| p.free(allocator);
        if (plans.len > 0) allocator.free(plans);
    }
    try std.testing.expectEqual(@as(usize, 1), plans.len);

    // 充值：钱包 0 → 12000（amount + bonus）。
    try svc.rechargePlan(1, 9, "o_plan", plan_id);
    const wallet = (try pay_svc.walletBalance(1, 9, fan_id)).?;
    defer wallet.free(allocator);
    try std.testing.expectEqualStrings("12000", wallet.balance);

    // 充值后可余额支付下单（闭环）。
    const pid = try svc.createProduct(1, 9, .{
        .category_id = 0,
        .name = "储值消费",
        .image = "",
        .images = "[]",
        .content = "",
        .price = 10000,
        .original_price = 15000,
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
        .openid = "o_plan",
        .name = "P",
        .mobile = "13800000000",
        .region = "SZ",
        .detail = "1",
        .is_default = 1,
    });
    const order_id = try svc.createOrder(1, 9, "o_plan", addr_id, &.{
        .{ .product_id = pid, .sku_id = skus[0].id, .quantity = 1 },
    }, "", "", "balance", 0, "");
    const wallet2 = (try pay_svc.walletBalance(1, 9, fan_id)).?;
    defer wallet2.free(allocator);
    try std.testing.expectEqualStrings("2000", wallet2.balance);
    var o = (try svc.getOrder(order_id)).?;
    defer o.free(allocator);
    try std.testing.expectEqual(@as(i64, 1), o.status); // 已支付

    try svc.deleteBalancePlan(plan_id);
}

test "shop: C-token issue + order uses token openid (anti-forgery)" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = shop.persistence.ShopStore.init(allocator, env.client);
    var svc = shop.service.ShopService.init(allocator, std.testing.io, &store);
    var fan_store = member.persistence.FanStore.init(allocator, env.client);
    var user_store = user.persistence.UserStore.init(allocator, env.client);
    var sec = zigmodu.security.AppSecurity.init(allocator, std.testing.io, .{ .jwt_secret = "test-c-jwt-secret", .token_expiry_seconds = 3600 });
    var user_svc = user.service.UserService.init(&user_store, &sec, std.testing.io, 3600, 3600);
    var registry = zigmodu.RateLimiterRegistry.init(allocator, 30, 1);
    _ = &registry;
    _ = &user_svc;
    _ = &fan_store;

    // 粉丝 + 商品。
    const now_ts = zigmodu.time.wallClockSeconds(std.testing.io);
    _ = try fan_store.upsert(1, 9, "o_jwt", "", "JWT用户", "", true, now_ts, now_ts);
    const pid = try svc.createProduct(1, 9, .{
        .category_id = 0,
        .name = "JWT商品",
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

    // 签发 C-token（粉丝 openid）。
    const c_token = try sec.module.generateTokenWithTenant("o_jwt", &.{"fan"}, "0");
    defer allocator.free(c_token);

    // 校验 token 解析出 openid（sub）。
    const payload = try sec.module.verifyToken(c_token);
    defer {
        allocator.free(payload.sub);
        allocator.free(payload.iss);
        allocator.free(payload.aud);
        for (payload.roles) |r| allocator.free(r);
        allocator.free(payload.roles);
    }
    try std.testing.expectEqualStrings("o_jwt", payload.sub);
    var is_fan = false;
    for (payload.roles) |r| {
        if (std.mem.eql(u8, r, "fan")) is_fan = true;
    }
    try std.testing.expect(is_fan);

    // 非粉丝 openid 无法签发（fan_store 校验逻辑在 cLogin handler，service 层验证 fan 存在）。
    // 这里验证 token 机制本身：管理端 token（无 fan role）不可作 C-token。
    const admin_token = try sec.module.generateTokenWithTenant("admin_x", &.{"admin"}, "1");
    defer allocator.free(admin_token);
    const admin_payload = try sec.module.verifyToken(admin_token);
    defer {
        allocator.free(admin_payload.sub);
        allocator.free(admin_payload.iss);
        allocator.free(admin_payload.aud);
        for (admin_payload.roles) |r| allocator.free(r);
        allocator.free(admin_payload.roles);
    }
    var admin_is_fan = false;
    for (admin_payload.roles) |r| {
        if (std.mem.eql(u8, r, "fan")) admin_is_fan = true;
    }
    try std.testing.expect(!admin_is_fan);
}

test "shop: order pay-params mock mode (no v3 config)" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = shop.persistence.ShopStore.init(allocator, env.client);
    var svc = shop.service.ShopService.init(allocator, std.testing.io, &store);
    var fan_store = member.persistence.FanStore.init(allocator, env.client);
    var user_store = user.persistence.UserStore.init(allocator, env.client);
    var sec = zigmodu.security.AppSecurity.init(allocator, std.testing.io, .{ .jwt_secret = "pay-params-secret", .token_expiry_seconds = 3600 });
    var user_svc = user.service.UserService.init(&user_store, &sec, std.testing.io, 3600, 3600);
    var setting_store = setting.persistence.SettingStore.init(allocator, env.client);
    var audit_store = audit.persistence.AuditStore.init(allocator, env.client);
    var audit_svc = audit.service.AuditService.init(allocator, std.testing.io, &audit_store);
    var registry = zigmodu.RateLimiterRegistry.init(allocator, 30, 1);
    defer registry.deinit();
    var shop_limiter = mw_rate.PerIpLimiter{
        .backend = .{ .registry = &registry },
        .max = 30,
        .window_seconds = 60,
        .refill_rate = 1,
    };
    var shop_api = shop.api.ShopApi(@TypeOf(svc), @TypeOf(user_svc)).init(&svc, &user_svc, &audit_svc, 1, &shop_limiter, &fan_store, &setting_store, 1800);

    // 商品 + 待支付订单。
    const pid = try svc.createProduct(1, 9, .{
        .category_id = 0,
        .name = "支付参数商品",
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
        .openid = "o_pay",
        .name = "P",
        .mobile = "13800000000",
        .region = "SZ",
        .detail = "1",
        .is_default = 1,
    });
    const oid = try svc.createOrder(1, 9, "o_pay", addr_id, &.{
        .{ .product_id = pid, .sku_id = skus[0].id, .quantity = 1 },
    }, "", "", "", 0, "");

    // 走 HTTP：GET pay-params（无 v3 配置 → mock 模式）。
    var server = zigmodu.http.Server.init(std.testing.io, allocator, 0);
    defer server.deinit();
    var app_state: void = {};
    var router = zigmodu.http.Router(void).init(std.testing.io, allocator, &server, &app_state);
    defer router.deinit();
    var v1 = router.scope("/api/v1");
    var limited = try v1.use(mw_rate.perIpRateLimit(&shop_limiter));
    try limited.mount(@TypeOf(shop_api), &shop_api);
    const pay_url = try std.fmt.allocPrint(allocator, "/api/v1/shop/orders/{d}/pay-params", .{oid});
    defer allocator.free(pay_url);
    var res = try zigmodu.http.Testkit.dispatchOpts(&server, .GET, pay_url, .{});
    defer res.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 200), res.status_code);
    try std.testing.expect(std.mem.indexOf(u8, res.body, "\"mode\":\"mock\"") != null);
}

test "shop: mock pay-complete with C-token ownership" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = shop.persistence.ShopStore.init(allocator, env.client);
    var svc = shop.service.ShopService.init(allocator, std.testing.io, &store);
    var fan_store = member.persistence.FanStore.init(allocator, env.client);
    var user_store = user.persistence.UserStore.init(allocator, env.client);
    var sec = zigmodu.security.AppSecurity.init(allocator, std.testing.io, .{ .jwt_secret = "pay-complete-secret", .token_expiry_seconds = 3600 });
    var user_svc = user.service.UserService.init(&user_store, &sec, std.testing.io, 3600, 3600);
    var setting_store = setting.persistence.SettingStore.init(allocator, env.client);
    var audit_store = audit.persistence.AuditStore.init(allocator, env.client);
    var audit_svc = audit.service.AuditService.init(allocator, std.testing.io, &audit_store);
    var registry = zigmodu.RateLimiterRegistry.init(allocator, 30, 1);
    defer registry.deinit();
    var shop_limiter = mw_rate.PerIpLimiter{
        .backend = .{ .registry = &registry },
        .max = 30,
        .window_seconds = 60,
        .refill_rate = 1,
    };
    var shop_api = shop.api.ShopApi(@TypeOf(svc), @TypeOf(user_svc)).init(&svc, &user_svc, &audit_svc, 1, &shop_limiter, &fan_store, &setting_store, 1800);

    // 粉丝 + 商品 + 待支付订单。
    const now_ts = zigmodu.time.wallClockSeconds(std.testing.io);
    _ = try fan_store.upsert(1, 9, "o_pc", "", "支付用户", "", true, now_ts, now_ts);
    const pid = try svc.createProduct(1, 9, .{
        .category_id = 0,
        .name = "支付完成商品",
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
        .openid = "o_pc",
        .name = "P",
        .mobile = "13800000000",
        .region = "SZ",
        .detail = "1",
        .is_default = 1,
    });
    const oid = try svc.createOrder(1, 9, "o_pc", addr_id, &.{
        .{ .product_id = pid, .sku_id = skus[0].id, .quantity = 1 },
    }, "", "", "", 0, "");

    // 无 C-token → 401。
    var server = zigmodu.http.Server.init(std.testing.io, allocator, 0);
    defer server.deinit();
    var app_state: void = {};
    var router = zigmodu.http.Router(void).init(std.testing.io, allocator, &server, &app_state);
    defer router.deinit();
    var v1 = router.scope("/api/v1");
    var limited = try v1.use(mw_rate.perIpRateLimit(&shop_limiter));
    try limited.mount(@TypeOf(shop_api), &shop_api);
    const url1 = try std.fmt.allocPrint(allocator, "/api/v1/shop/orders/{d}/pay-complete", .{oid});
    defer allocator.free(url1);
    var res1 = try zigmodu.http.Testkit.dispatchOpts(&server, .POST, url1, .{});
    defer res1.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 401), res1.status_code);

    // 带 C-token（买家本人）→ 200 支付成功。
    const c_token = try sec.module.generateTokenWithTenant("o_pc", &.{"fan"}, "0");
    defer allocator.free(c_token);
    const auth_header = try std.fmt.allocPrint(allocator, "Bearer {s}", .{c_token});
    defer allocator.free(auth_header);
    var res2 = try zigmodu.http.Testkit.dispatchOpts(&server, .POST, url1, .{ .headers = &.{.{ "authorization", auth_header }} });
    defer res2.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 200), res2.status_code);
    var o2 = (try svc.getOrder(oid)).?;
    defer o2.free(allocator);
    try std.testing.expectEqual(@as(i64, 1), o2.status); // 已支付
}
