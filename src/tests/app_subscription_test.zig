//! builtin App 订阅闸门（middleware/app_subscription.zig）行为测试：
//! 未订阅 → 402（并懒建 App 行 + legacy plan、不自动订阅）、subscribe → 放行、
//! cancel → 402；非 builtin module（audit）不拦；租户隔离。

const std = @import("common.zig").std;
const zigmodu = @import("common.zig").zigmodu;
const apps = @import("common.zig").apps;
const openMemory = @import("common.zig").openMemory;
const app_subscription = @import("../middleware/app_subscription.zig");

var reached = false;

fn nextFn(_: *zigmodu.http.Context) anyerror!void {
    reached = true;
}

fn catalogFor(allocator: std.mem.Allocator, mod: []const u8) !zigmodu.http.comptime_router.CatalogSlot {
    const cr = zigmodu.http.comptime_router;
    const entries = try allocator.alloc(cr.CatalogEntry, 1);
    entries[0] = .{
        .method = .GET,
        .path = try allocator.dupe(u8, "api/v1/shop/products"),
        .auth = .public,
        .module = mod,
    };
    var slot: cr.CatalogSlot = .{};
    slot.set(.{ .allocator = allocator, .entries = entries });
    return slot;
}

test "app_subscription: builtin shop 未订阅 402 → subscribe 放行 → cancel 402" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    var svc = apps.service.AppsService.init(allocator, std.testing.io, &store);

    var slot = try catalogFor(allocator, "shop.catalog");
    defer slot.deinit();
    const mw = app_subscription.builtinSubscriptionGate(&slot, &svc, 1);

    // 1) 未订阅 → 402，next 不被调用（同时懒 ensure App 行 + legacy plan）。
    reached = false;
    var c1 = try zigmodu.http.Context.init(allocator, .GET, "/api/v1/shop/products");
    defer c1.deinit();
    try mw.func(&c1, nextFn, mw.user_data);
    try std.testing.expect(!reached);
    try std.testing.expectEqual(@as(u16, 402), c1.status_code);

    const row = (try svc.get(1, "shop")) orelse return error.TestExpectedBuiltinAppRow;
    defer row.free(allocator);
    try std.testing.expectEqualStrings("商城", row.name);
    try std.testing.expectEqualStrings("active", row.status);
    try std.testing.expectEqualStrings("installed", row.install_state);
    try std.testing.expectEqualStrings("", row.base_url);
    try std.testing.expectEqualStrings("", row.secret);
    var parsed = try apps.manifest.parse(allocator, row.manifest, "shop");
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 4), parsed.value.modules.len);
    try std.testing.expectEqualStrings("legacy", parsed.value.default_plan);

    const pl = (try svc.getPlan(1, "shop", "legacy")) orelse return error.TestExpectedLegacyPlan;
    defer pl.free(allocator);
    try std.testing.expectEqual(@as(i64, 0), pl.price_cents);
    try std.testing.expectEqual(@as(i64, 0), pl.days);
    // 懒 ensure 不自动订阅。
    try std.testing.expect(!try svc.isActive(1, "shop"));

    // 2) subscribe legacy → 闸门放行。
    const res = try svc.subscribe(1, "shop", "legacy", "");
    defer {
        res.subscription.free(svc.allocator);
        res.receipt.free(svc.allocator);
    }
    reached = false;
    var c2 = try zigmodu.http.Context.init(allocator, .GET, "/api/v1/shop/products");
    defer c2.deinit();
    try mw.func(&c2, nextFn, mw.user_data);
    try std.testing.expect(reached);

    // 3) cancel → 402。
    try svc.cancel(1, "shop");
    reached = false;
    var c3 = try zigmodu.http.Context.init(allocator, .GET, "/api/v1/shop/products");
    defer c3.deinit();
    try mw.func(&c3, nextFn, mw.user_data);
    try std.testing.expect(!reached);
    try std.testing.expectEqual(@as(u16, 402), c3.status_code);

    // 4) 重新订阅 → 再次放行。
    const res2 = try svc.subscribe(1, "shop", "legacy", "");
    defer {
        res2.subscription.free(svc.allocator);
        res2.receipt.free(svc.allocator);
    }
    reached = false;
    var c4 = try zigmodu.http.Context.init(allocator, .GET, "/api/v1/shop/products");
    defer c4.deinit();
    try mw.func(&c4, nextFn, mw.user_data);
    try std.testing.expect(reached);
}

test "app_subscription: 非 builtin module（audit）不拦、不建 App 行" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    var svc = apps.service.AppsService.init(allocator, std.testing.io, &store);

    var slot = try catalogFor(allocator, "audit");
    defer slot.deinit();
    const mw = app_subscription.builtinSubscriptionGate(&slot, &svc, 1);

    reached = false;
    var c1 = try zigmodu.http.Context.init(allocator, .GET, "/api/v1/shop/products");
    defer c1.deinit();
    try mw.func(&c1, nextFn, mw.user_data);
    try std.testing.expect(reached);
    try std.testing.expect((try svc.get(1, "shop")) == null);
}

test "app_subscription: 按租户隔离（tenant 1 已订阅不替 tenant 2 放行）" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    var svc = apps.service.AppsService.init(allocator, std.testing.io, &store);

    var slot = try catalogFor(allocator, "shop.content");
    defer slot.deinit();
    const mw = app_subscription.builtinSubscriptionGate(&slot, &svc, 1);

    apps.service.ensureBuiltinApp(allocator, &svc, 1, "shop");
    const res = try svc.subscribe(1, "shop", "legacy", "");
    defer {
        res.subscription.free(svc.allocator);
        res.receipt.free(svc.allocator);
    }

    reached = false;
    var c1 = try zigmodu.http.Context.init(allocator, .GET, "/api/v1/shop/products");
    defer c1.deinit();
    try mw.func(&c1, nextFn, mw.user_data);
    try std.testing.expect(reached);

    reached = false;
    var c2 = try zigmodu.http.Context.init(allocator, .GET, "/api/v1/shop/products");
    defer c2.deinit();
    try c2.setAttr("tenant_id", "2");
    try mw.func(&c2, nextFn, mw.user_data);
    try std.testing.expect(!reached);
    try std.testing.expectEqual(@as(u16, 402), c2.status_code);
    // tenant 2 的请求懒 ensure 了它自己的 App 行 + plan（但没订阅）。
    const row2 = (try svc.get(2, "shop")) orelse return error.TestExpectedTenant2App;
    defer row2.free(allocator);
    try std.testing.expect(!try svc.isActive(2, "shop"));
}

test "app_subscription: builtin 套餐按 module 授权（plan.modules=content）" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    var svc = apps.service.AppsService.init(allocator, std.testing.io, &store);

    var slot = try catalogFor(allocator, "shop.catalog");
    defer slot.deinit();
    const mw = app_subscription.builtinSubscriptionGate(&slot, &svc, 1);

    apps.service.ensureBuiltinApp(allocator, &svc, 1, "shop");
    _ = try svc.upsertPlan(1, "shop", "content-only", "仅内容", 0, 30);
    try svc.setPlanModules(1, "shop", "content-only", "content");
    const res = try svc.subscribe(1, "shop", "content-only", "");
    defer {
        res.subscription.free(svc.allocator);
        res.receipt.free(svc.allocator);
    }

    // 请求的是 shop.catalog（manifest module 名 catalog）→ 套餐只含 content → 403。
    reached = false;
    var c1 = try zigmodu.http.Context.init(allocator, .GET, "/api/v1/shop/products");
    defer c1.deinit();
    try mw.func(&c1, nextFn, mw.user_data);
    try std.testing.expect(!reached);
    try std.testing.expectEqual(@as(u16, 403), c1.status_code);

    // plan.modules 空（legacy）→ 全部 module 放行。
    const res2 = try svc.subscribe(1, "shop", "legacy", "");
    defer {
        res2.subscription.free(svc.allocator);
        res2.receipt.free(svc.allocator);
    }
    reached = false;
    var c2 = try zigmodu.http.Context.init(allocator, .GET, "/api/v1/shop/products");
    defer c2.deinit();
    try mw.func(&c2, nextFn, mw.user_data);
    try std.testing.expect(reached);
}
