//! 商城订单运营：超时关单 / 支付事件 / 库存回滚 / webhook / 订单汇总（自 shop_ops_test.zig 拆分，测试正文逐字搬运）。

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

test "shop: auto-cancel expired pending orders (production ops)" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = shop.persistence.ShopStore.init(allocator, env.client);
    var svc = shop.service.ShopService.init(allocator, std.testing.io, &store);

    const pid = try svc.createProduct(1, 9, .{
        .category_id = 0,
        .name = "超时商品",
        .image = "",
        .images = "[]",
        .content = "",
        .price = 1000,
        .original_price = 2000,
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
        .openid = "o_t",
        .name = "T",
        .mobile = "13800000000",
        .region = "SZ",
        .detail = "1",
        .is_default = 1,
    });

    // 待支付订单（扣库存 3→2）。
    const order_id = try svc.createOrder(1, 9, "o_t", addr_id, &.{
        .{ .product_id = pid, .sku_id = skus[0].id, .quantity = 1 },
    }, "", "", "", 0, "");

    // 超时 0 秒 → 立即被清理（timeout_secs=0 表示所有待支付都过期）。
    const cancelled = try svc.autoCancelExpired(1, 9, 0);
    try std.testing.expectEqual(@as(usize, 1), cancelled);
    var o = (try svc.getOrder(order_id)).?;
    defer o.free(allocator);
    try std.testing.expectEqual(@as(i64, 4), o.status); // 已取消

    // 库存回滚：2→3。
    const sku_restored = (try svc.getSku(skus[0].id)).?;
    defer sku_restored.free(allocator);
    try std.testing.expectEqual(@as(i64, 3), sku_restored.stock);
}

test "shop: event-driven markPaid via OrderPaidBus" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = shop.persistence.ShopStore.init(allocator, env.client);
    var svc = shop.service.ShopService.init(allocator, std.testing.io, &store);
    var dist_store = distribution.persistence.DistributionStore.init(allocator, env.client);
    var dist_svc = distribution.service.DistributionService.init(allocator, std.testing.io, &dist_store);
    svc.dist_svc = &dist_svc;

    // 事件总线 + 消费者（分销分佣）。
    var bus = shop.service.OrderPaidBus.init(allocator);
    defer bus.deinit();
    const PaidCtx = struct {
        var dist_ref: *distribution.service.DistributionService = undefined;
        fn onPaid(e: shop.service.OrderPaidEvent) void {
            const d = dist_ref;
            _ = d.distribute(e.tenant_id, e.account_id, "o_buyer", e.order_id) catch {};
        }
    };
    // 用简单计数器验证事件被消费。
    const Counter = struct {
        var n: usize = 0;
        fn onPaid(e: shop.service.OrderPaidEvent) void {
            _ = e;
            n += 1;
        }
    };
    bus.subscribe(Counter.onPaid) catch {};
    svc.order_paid_bus = &bus;

    // 商品 + 下单 + 支付 → 事件被发布（计数器 +1）。
    const pid = try svc.createProduct(1, 9, .{
        .category_id = 0,
        .name = "事件商品",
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
        .openid = "o_ev",
        .name = "E",
        .mobile = "13800000000",
        .region = "SZ",
        .detail = "1",
        .is_default = 1,
    });
    const oid = try svc.createOrder(1, 9, "o_ev", addr_id, &.{
        .{ .product_id = pid, .sku_id = skus[0].id, .quantity = 1 },
    }, "", "", "", 0, "");
    try svc.markPaid(1, 9, oid);
    try std.testing.expectEqual(@as(usize, 1), Counter.n);
    _ = PaidCtx;
}

test "shop: stock rollback on order failure paths" {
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

    // 商品（库存 3）+ 粉丝（钱包 0）。
    const now_ts = zigmodu.time.wallClockSeconds(std.testing.io);
    _ = try fan_store.upsert(1, 9, "o_roll", "", "回滚用户", "", true, now_ts, now_ts);
    const pid = try svc.createProduct(1, 9, .{
        .category_id = 0,
        .name = "回滚商品",
        .image = "",
        .images = "[]",
        .content = "",
        .price = 1000,
        .original_price = 2000,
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
        .openid = "o_roll",
        .name = "R",
        .mobile = "13800000000",
        .region = "SZ",
        .detail = "1",
        .is_default = 1,
    });

    // 余额支付（钱包 0 不够）→ InsufficientBalance + 库存回滚（3 → 扣1 → 回滚 → 3）。
    try std.testing.expectError(error.InsufficientBalance, svc.createOrder(1, 9, "o_roll", addr_id, &.{
        .{ .product_id = pid, .sku_id = skus[0].id, .quantity = 1 },
    }, "", "", "balance", 0, ""));
    const sku_after = (try svc.getSku(skus[0].id)).?;
    defer sku_after.free(allocator);
    try std.testing.expectEqual(@as(i64, 3), sku_after.stock); // 已回滚
}

test "shop: webhook dispatch on order paid enqueues deliver task" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = shop.persistence.ShopStore.init(allocator, env.client);
    var svc = shop.service.ShopService.init(allocator, std.testing.io, &store);
    var task_store = task.persistence.TaskStore.init(allocator, env.client);
    var task_svc = task.service.TaskService.init(&task_store, std.testing.io, 3);
    svc.task_svc = &task_svc;

    // Webhook 配置。
    const wh_id = try svc.createWebhook(1, 9, "https://merchant.example.com/hook", "order.paid");

    // 商品 + 下单 + 支付 → webhook 投递任务入队（POST 由队列 worker 异步完成）。
    const pid = try svc.createProduct(1, 9, .{
        .category_id = 0,
        .name = "回调商品",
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
        .openid = "o_wh",
        .name = "W",
        .mobile = "13800000000",
        .region = "SZ",
        .detail = "1",
        .is_default = 1,
    });
    const oid = try svc.createOrder(1, 9, "o_wh", addr_id, &.{
        .{ .product_id = pid, .sku_id = skus[0].id, .quantity = 1 },
    }, "", "", "", 0, "");
    svc.dispatchWebhooks("order.paid", 1, 9, oid);

    // 队列里躺着 webhook.deliver：endpoint + 事件 JSON（order_id/account_id）。
    var result = try task_store.listTasks(1, 20, "pending");
    defer result.free(allocator);
    try std.testing.expectEqual(@as(usize, 1), result.items.len);
    try std.testing.expectEqualStrings("webhook.deliver", result.items[0].name);
    try std.testing.expect(std.mem.indexOf(u8, result.items[0].payload, "merchant.example.com") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.items[0].payload, "order.paid") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.items[0].payload, "order_id") != null);

    try svc.deleteWebhook(wh_id);
}

test "shop: orderSummaries 批量明细（一条 IN 查询，按 order_id 分组）" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = shop.persistence.ShopStore.init(allocator, env.client);
    var svc = shop.service.ShopService.init(allocator, std.testing.io, &store);

    const addr_id = try svc.createAddress(1, 9, .{
        .openid = "o_s",
        .name = "S",
        .mobile = "13800000000",
        .region = "SZ",
        .detail = "1",
        .is_default = 1,
    });
    const pid1 = try svc.createProduct(1, 9, .{
        .category_id = 0,
        .name = "苹果",
        .image = "img-a.png",
        .images = "[]",
        .content = "",
        .price = 100,
        .original_price = 200,
        .stock = 10,
        .status = 1,
        .skus = &.{},
    });
    const pid2 = try svc.createProduct(1, 9, .{
        .category_id = 0,
        .name = "香蕉",
        .image = "img-b.png",
        .images = "[]",
        .content = "",
        .price = 200,
        .original_price = 300,
        .stock = 10,
        .status = 1,
        .skus = &.{},
    });
    const skus1 = try svc.listSkus(pid1);
    defer {
        for (skus1) |s| s.free(allocator);
        if (skus1.len > 0) allocator.free(skus1);
    }
    const skus2 = try svc.listSkus(pid2);
    defer {
        for (skus2) |s| s.free(allocator);
        if (skus2.len > 0) allocator.free(skus2);
    }

    // 单明细订单 + 双明细订单。
    const oid1 = try svc.createOrder(1, 9, "o_s", addr_id, &.{
        .{ .product_id = pid1, .sku_id = skus1[0].id, .quantity = 1 },
    }, "", "", "", 0, "");
    const oid2 = try svc.createOrder(1, 9, "o_s", addr_id, &.{
        .{ .product_id = pid1, .sku_id = skus1[0].id, .quantity = 1 },
        .{ .product_id = pid2, .sku_id = skus2[0].id, .quantity = 2 },
    }, "", "", "", 0, "");

    const summaries = try svc.orderSummaries(&.{ oid1, oid2, 987654321 });
    defer {
        for (summaries) |s| s.free(allocator);
        allocator.free(summaries);
    }
    try std.testing.expectEqual(@as(usize, 3), summaries.len);

    // 单明细：封面/摘要取唯一明细，计数 1。
    try std.testing.expectEqual(oid1, summaries[0].order_id);
    try std.testing.expectEqual(@as(i64, 1), summaries[0].item_count);
    try std.testing.expectEqualStrings("img-a.png", summaries[0].cover_image);
    try std.testing.expectEqualStrings("苹果", summaries[0].summary);

    // 双明细：计数 2，摘要「首件 等2件」，封面为两件商品之一（行序不假设）。
    try std.testing.expectEqual(oid2, summaries[1].order_id);
    try std.testing.expectEqual(@as(i64, 2), summaries[1].item_count);
    try std.testing.expect(std.mem.endsWith(u8, summaries[1].summary, " 等2件"));
    const cover_ok = std.mem.eql(u8, summaries[1].cover_image, "img-a.png") or
        std.mem.eql(u8, summaries[1].cover_image, "img-b.png");
    try std.testing.expect(cover_ok);

    // 无明细订单（id 不存在）：空封面/空摘要/计数 0。
    try std.testing.expectEqual(@as(i64, 0), summaries[2].item_count);
    try std.testing.expectEqualStrings("", summaries[2].cover_image);
    try std.testing.expectEqualStrings("", summaries[2].summary);
}
