//! apps 测试：订阅 / 订单 / 配置 / 移除 / 权限迁移（自 apps_test.zig 拆分，测试正文逐字搬运）。

const std = @import("common.zig").std;
const zigmodu = @import("common.zig").zigmodu;
const apps = @import("common.zig").apps;
const openMemory = @import("common.zig").openMemory;
const task = @import("common.zig").task;
const permission = @import("common.zig").permission;
const event_hub = apps.event_hub;
const zent = @import("common.zig").zent;

test "apps: 注册 → 套餐 → 订阅 → 续期累加到期时间 → 凭证两张" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    var svc = apps.service.AppsService.init(allocator, std.testing.io, &store);

    const id = try svc.register(1, .{ .slug = "sanyuan-healing", .name = "三源疗愈", .trial_days = 7 });
    try std.testing.expect(id > 0);

    const plan_id = try svc.upsertPlan(1, "sanyuan-healing", "month", "月付", 9900, 30);
    try std.testing.expect(plan_id > 0);

    try std.testing.expect(!try svc.isActive(1, "sanyuan-healing"));

    const first = try svc.subscribe(1, "sanyuan-healing", "month", "first");
    defer {
        first.subscription.free(svc.allocator);
        first.receipt.free(svc.allocator);
    }
    try std.testing.expectEqual(@as(i64, 9900), first.receipt.amount_cents);
    try std.testing.expectEqual(@as(i64, 30), first.receipt.days);
    try std.testing.expect(try svc.isActive(1, "sanyuan-healing"));
    const first_expires = first.subscription.expires_at;

    const second = try svc.subscribe(1, "sanyuan-healing", "month", "renew");
    defer {
        second.subscription.free(svc.allocator);
        second.receipt.free(svc.allocator);
    }
    // 续期从旧 expires_at 累加：+30 天。
    try std.testing.expectEqual(first_expires + 30 * 24 * 3600, second.subscription.expires_at);

    const receipts = try svc.receipts(1, "sanyuan-healing");
    defer {
        for (receipts) |r| r.free(allocator);
        allocator.free(receipts);
    }
    try std.testing.expectEqual(@as(usize, 2), receipts.len);
}

test "apps: 试用 7 天 / 不可重复试用 / 取消后失效" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    var svc = apps.service.AppsService.init(allocator, std.testing.io, &store);

    _ = try svc.register(1, .{ .slug = "sanyuan-healing", .name = "三源疗愈", .trial_days = 7 });
    const res = try svc.startTrial(1, "sanyuan-healing");
    defer {
        res.subscription.free(svc.allocator);
        res.receipt.free(svc.allocator);
    }
    try std.testing.expect(res.subscription.trial);
    try std.testing.expectEqualStrings("trial", res.subscription.plan_code);
    try std.testing.expect(try svc.isActive(1, "sanyuan-healing"));

    try std.testing.expectError(error.AlreadySubscribed, svc.startTrial(1, "sanyuan-healing"));

    try svc.cancel(1, "sanyuan-healing");
    try std.testing.expect(!try svc.isActive(1, "sanyuan-healing"));
}

test "apps: 无试用天数的 App 不能试用；非法 slug / 未知套餐被拒" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    var svc = apps.service.AppsService.init(allocator, std.testing.io, &store);

    try std.testing.expectError(error.InvalidSlug, svc.register(1, .{ .slug = "Bad Slug!", .name = "x" }));
    _ = try svc.register(1, .{ .slug = "no-trial", .name = "无试用" });
    try std.testing.expectError(error.NoTrial, svc.startTrial(1, "no-trial"));
    try std.testing.expectError(error.InvalidPlan, svc.subscribe(1, "no-trial", "nope", ""));
    try std.testing.expectError(error.NotFound, svc.subscribe(1, "ghost", "month", ""));
}

test "apps: 订阅按租户隔离" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    var svc = apps.service.AppsService.init(allocator, std.testing.io, &store);

    _ = try svc.register(1, .{ .slug = "sanyuan-healing", .name = "三源疗愈" });
    _ = try svc.upsertPlan(1, "sanyuan-healing", "month", "月付", 9900, 30);
    const res = try svc.subscribe(1, "sanyuan-healing", "month", "");
    defer {
        res.subscription.free(svc.allocator);
        res.receipt.free(svc.allocator);
    }
    try std.testing.expect(try svc.isActive(1, "sanyuan-healing"));
    // 租户 2 没订阅，也看不到租户 1 的注册表。
    try std.testing.expect(!try svc.isActive(2, "sanyuan-healing"));
    try std.testing.expect((try svc.get(2, "sanyuan-healing")) == null);
}

test "apps: subscriptionValid —— 过期 / 取消 / 永久（expires_at=0）" {
    const allocator = std.testing.allocator;
    const base = apps.service.AppSubscriptionRow{
        .id = 1,
        .tenant_id = 1,
        .slug = "a",
        .plan_code = "m",
        .status = "active",
        .started_at = 0,
        .expires_at = 100,
        .trial = false,
        .created_at = 0,
        .updated_at = 0,
    };
    try std.testing.expect(apps.service.subscriptionValid(base, 99));
    try std.testing.expect(!apps.service.subscriptionValid(base, 100));
    var cancelled = base;
    cancelled.status = "cancelled";
    try std.testing.expect(!apps.service.subscriptionValid(cancelled, 1));
    var forever = base;
    forever.expires_at = 0;
    try std.testing.expect(apps.service.subscriptionValid(forever, 999999999));
    _ = allocator;
}

test "apps: config —— manifest.settings 白名单 + upsert" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    var svc = apps.service.AppsService.init(allocator, std.testing.io, &store);

    _ = try svc.register(1, .{ .slug = "cfg", .name = "cfg", .manifest = "{\"settings\":[{\"key\":\"api_key\"}]}" });
    try svc.setConfig(1, "cfg", "api_key", "sk-1");
    try svc.setConfig(1, "cfg", "api_key", "sk-2");

    const rows = try svc.configs(1, "cfg");
    defer {
        for (rows) |r| r.free(allocator);
        allocator.free(rows);
    }
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqualStrings("api_key", rows[0].config_key);
    try std.testing.expectEqualStrings("sk-2", rows[0].config_value);

    try std.testing.expectError(error.InvalidSetting, svc.setConfig(1, "cfg", "nope", "x"));
}

test "apps: AppOrder —— createOrder → completeOrder 幂等 → 订阅激活 + 凭证" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    var svc = apps.service.AppsService.init(allocator, std.testing.io, &store);

    _ = try svc.register(1, .{ .slug = "ord", .name = "ord" });
    _ = try svc.upsertPlan(1, "ord", "month", "月付", 9900, 30);
    const order = try svc.createOrder(1, "ord", "month", "o_1");
    defer order.free(allocator);
    try std.testing.expectEqualStrings("pending", order.status);
    try std.testing.expectEqual(@as(i64, 9900), order.amount_cents);
    try std.testing.expect(!try svc.isActive(1, "ord"));

    try std.testing.expect(try svc.completeOrder(1, order.order_no));
    try std.testing.expect(!try svc.completeOrder(1, order.order_no)); // 幂等
    try std.testing.expect(try svc.isActive(1, "ord"));

    const orders = try svc.listOrders(1, "ord");
    defer {
        for (orders) |r| r.free(allocator);
        allocator.free(orders);
    }
    try std.testing.expectEqual(@as(usize, 1), orders.len);
    try std.testing.expectEqualStrings("paid", orders[0].status);

    const receipts = try svc.receipts(1, "ord");
    defer {
        for (receipts) |r| r.free(allocator);
        allocator.free(receipts);
    }
    try std.testing.expectEqual(@as(usize, 1), receipts.len);
    try std.testing.expect(std.mem.startsWith(u8, receipts[0].note, "online:"));
}

test "apps: AppOrder —— 微信 v3 回调明文按 out_trade_no 完成订单" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    var svc = apps.service.AppsService.init(allocator, std.testing.io, &store);

    _ = try svc.register(1, .{ .slug = "ord2", .name = "ord2" });
    _ = try svc.upsertPlan(1, "ord2", "year", "年付", 99000, 365);
    const order = try svc.createOrder(1, "ord2", "year", "o_2");
    defer order.free(allocator);

    const plain = try std.fmt.allocPrint(allocator, "{{\"trade_state\":\"SUCCESS\",\"out_trade_no\":\"{s}\"}}", .{order.order_no});
    defer allocator.free(plain);
    try std.testing.expect(svc.completeOrderFromNotify(allocator, plain));
    try std.testing.expect(try svc.isActive(1, "ord2"));
    // 再投一次 → false（幂等），订阅不重复延长。
    const sub1 = (try svc.getSubscription(1, "ord2")).?;
    defer sub1.free(allocator);
    try std.testing.expect(!svc.completeOrderFromNotify(allocator, plain));
    const sub2 = (try svc.getSubscription(1, "ord2")).?;
    defer sub2.free(allocator);
    try std.testing.expectEqual(sub1.expires_at, sub2.expires_at);
}

test "apps: AppOrder 取消与过期" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    var svc = apps.service.AppsService.init(allocator, std.testing.io, &store);

    _ = try svc.register(1, .{ .slug = "oc", .name = "oc" });
    _ = try svc.upsertPlan(1, "oc", "month", "月付", 9900, 30);
    const order = try svc.createOrder(1, "oc", "month", "");
    defer order.free(allocator);
    try std.testing.expect(order.expires_at > 0);
    try std.testing.expect(try svc.cancelOrder(1, order.order_no));
    try std.testing.expect(!try svc.cancelOrder(1, order.order_no));
    try std.testing.expect(!try svc.completeOrder(1, order.order_no));

    // 过期订单：expires_at 在过去 → completeOrder 返回 OrderExpired。
    _ = try store.createAppOrder(1, "oc", "month", "A_expired", 9900, 30, "", 1, 1);
    try std.testing.expectError(error.OrderExpired, svc.completeOrder(1, "A_expired"));
}

test "apps: remove 连带清除从属数据（订阅/凭证/配置/订单/套餐）" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    var svc = apps.service.AppsService.init(allocator, std.testing.io, &store);

    _ = try svc.register(1, .{
        .slug = "rm",
        .name = "rm",
        .manifest = "{\"settings\":[{\"key\":\"k\",\"label\":\"K\",\"type\":\"text\"}]}",
    });
    _ = try svc.upsertPlan(1, "rm", "month", "月付", 9900, 30);
    const res = try svc.subscribe(1, "rm", "month", "");
    res.subscription.free(allocator);
    res.receipt.free(allocator);
    try svc.setConfig(1, "rm", "k", "v");
    const ord = try svc.createOrder(1, "rm", "month", "");
    ord.free(allocator);

    try svc.remove(1, "rm");
    try std.testing.expect((try svc.get(1, "rm")) == null);

    const rs = try svc.receipts(1, "rm");
    defer allocator.free(rs);
    try std.testing.expectEqual(@as(usize, 0), rs.len);

    try std.testing.expect((try svc.getSubscription(1, "rm")) == null);

    const pl = try svc.listPlans(1, "rm");
    defer allocator.free(pl);
    try std.testing.expectEqual(@as(usize, 0), pl.len);

    const os = try svc.listOrders(1, "rm");
    defer allocator.free(os);
    try std.testing.expectEqual(@as(usize, 0), os.len);

    const cfg = try svc.configs(1, "rm");
    defer allocator.free(cfg);
    try std.testing.expectEqual(@as(usize, 0), cfg.len);
}

test "permission: ensureAppPermissions 迁移旧权限码授权（shop:read → shop:catalog:read）" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var r_store = permission.persistence.RoleStore.init(allocator, env.client);
    var r_svc = permission.service.RoleService.init(allocator, std.testing.io, &r_store);

    const role_id = try r_svc.create(1, "运营", "operator", "");
    const old_pid = try r_svc.grant(1, 0, "shop", "read");
    _ = try r_svc.bindPermission(1, role_id, old_pid);

    _ = try permission.seed.ensureAppPermissions(allocator, std.testing.io, &r_store, 1, &.{ "shop:catalog:read", "shop:catalog:write" });

    const perms = try r_store.listPermissionsForRole(role_id);
    defer {
        for (perms) |pp| pp.free(allocator);
        allocator.free(perms);
    }
    var has_new = false;
    for (perms) |pp| {
        if (std.mem.eql(u8, pp.module, "shop") and std.mem.eql(u8, pp.action, "catalog:read")) has_new = true;
    }
    try std.testing.expect(has_new);
}
