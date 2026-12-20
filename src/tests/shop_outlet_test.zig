//! 商城自提：门店 CRUD 与核销码 / 暴力破解保护（自 shop_ops_test.zig 拆分，测试正文逐字搬运）。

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

test "shop: outlet CRUD + self-pickup verification code" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = shop.persistence.ShopStore.init(allocator, env.client);
    var svc = shop.service.ShopService.init(allocator, std.testing.io, &store);

    // 门店 CRUD。
    const outlet_id = try svc.createOutlet(1, 9, "南山店", "科技园 1 号", "0755-1234");
    const outlets = try svc.listOutlets(1, 9);
    defer {
        for (outlets) |o| o.free(allocator);
        if (outlets.len > 0) allocator.free(outlets);
    }
    try std.testing.expectEqual(@as(usize, 1), outlets.len);
    try std.testing.expectEqualStrings("南山店", outlets[0].name);

    // 商品 + 自提下单（pickup_store_id>0 → 自提码）。
    const pid = try svc.createProduct(1, 9, .{
        .category_id = 0,
        .name = "自提商品",
        .image = "",
        .images = "[]",
        .content = "",
        .price = 3000,
        .original_price = 4000,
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
        .openid = "o_p",
        .name = "P",
        .mobile = "13800000000",
        .region = "SZ",
        .detail = "1",
        .is_default = 1,
    });
    const order_id = try svc.createOrder(1, 9, "o_p", addr_id, &.{
        .{ .product_id = pid, .sku_id = skus[0].id, .quantity = 1 },
    }, "", "", "", outlet_id, "");
    var o = (try svc.getOrder(order_id)).?;
    defer o.free(allocator);
    try std.testing.expectEqualStrings("self", o.pickup_type);
    try std.testing.expect(o.pickup_code.len == 6);

    // 支付 → 核销：错误码拒绝，正确码成功（状态 3）。
    try svc.markPaid(1, 9, order_id);
    try std.testing.expectError(error.InvalidInput, svc.pickupOrder(1, order_id, "000000"));
    try svc.pickupOrder(1, order_id, o.pickup_code);
    var o2 = (try svc.getOrder(order_id)).?;
    defer o2.free(allocator);
    try std.testing.expectEqual(@as(i64, 3), o2.status);

    // 快递单（pickup_store_id=0）不可核销。
    const order_delivery = try svc.createOrder(1, 9, "o_p", addr_id, &.{
        .{ .product_id = pid, .sku_id = skus[0].id, .quantity = 1 },
    }, "", "", "", 0, "");
    try svc.markPaid(1, 9, order_delivery);
    try std.testing.expectError(error.OrderStateConflict, svc.pickupOrder(1, order_delivery, "123456"));

    try svc.deleteOutlet(outlet_id);
}

test "shop: pickup brute-force guard — 5 fails lock the order, success resets" {
    const allocator = std.testing.allocator;
    // ── 防暴力语义（现在是落库实现，跨实例共享）：合成时钟，不依赖墙钟 ──
    var env_g = try openMemory(allocator);
    defer env_g.deinit();
    var store_g = shop.persistence.ShopStore.init(allocator, env_g.client);
    const guard = &store_g.trade;
    const max_fails = shop.service.pickup_max_fails;
    const lockout = shop.service.pickup_lockout_secs;
    try std.testing.expect(!(try guard.pickupLocked(7, 1000)));
    var i: i64 = 0;
    while (i < max_fails) : (i += 1) try guard.pickupFail(1, 7, 1000, max_fails, lockout);
    // 冷却窗内锁定；窗口一过即放行，且计数已清零（再满 5 次才会再锁）。
    try std.testing.expect(try guard.pickupLocked(7, 1000 + lockout - 1));
    try std.testing.expect(!(try guard.pickupLocked(7, 1000 + lockout)));
    i = 0;
    while (i < max_fails - 1) : (i += 1) try guard.pickupFail(1, 7, 2000, max_fails, lockout);
    try std.testing.expect(!(try guard.pickupLocked(7, 2000)));
    try guard.pickupReset(7);
    try std.testing.expect(!(try guard.pickupLocked(7, 2000)));

    // ── 服务级集成：连错 5 次后，正确码同样被拒（PickupLocked）──
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = shop.persistence.ShopStore.init(allocator, env.client);
    var svc = shop.service.ShopService.init(allocator, std.testing.io, &store);

    const outlet_id = try svc.createOutlet(1, 9, "福田店", "深南大道 2 号", "0755-5678");
    const pid = try svc.createProduct(1, 9, .{
        .category_id = 0,
        .name = "防暴力商品",
        .image = "",
        .images = "[]",
        .content = "",
        .price = 1000,
        .original_price = 0,
        .stock = 3,
        .status = 1,
        .skus = &.{},
    });
    const skus = try svc.listSkus(pid);
    defer {
        for (skus) |s| s.free(allocator);
        if (skus.len > 0) allocator.free(skus);
    }
    const addr_id = try svc.createAddress(1, 9, .{
        .openid = "o_guard",
        .name = "G",
        .mobile = "13800000001",
        .region = "SZ",
        .detail = "2",
        .is_default = 1,
    });
    const order_id = try svc.createOrder(1, 9, "o_guard", addr_id, &.{
        .{ .product_id = pid, .sku_id = skus[0].id, .quantity = 1 },
    }, "", "", "", outlet_id, "");
    var o = (try svc.getOrder(order_id)).?;
    defer o.free(allocator);
    try svc.markPaid(1, 9, order_id);

    var n: u32 = 0;
    while (n < shop.service.pickup_max_fails) : (n += 1) {
        try std.testing.expectError(error.InvalidInput, svc.pickupOrder(1, order_id, "000000"));
    }
    // 阈值已达：连正确码也进冷却，且订单未被核销。
    try std.testing.expectError(error.PickupLocked, svc.pickupOrder(1, order_id, o.pickup_code));
    var o_locked = (try svc.getOrder(order_id)).?;
    defer o_locked.free(allocator);
    try std.testing.expectEqual(@as(i64, 1), o_locked.status);
}
