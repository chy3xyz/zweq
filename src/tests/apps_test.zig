//! apps 模块服务层：注册 / 套餐 / 订阅续期 / 试用 / 取消 / 租户隔离。

const std = @import("common.zig").std;
const zigmodu = @import("common.zig").zigmodu;
const apps = @import("common.zig").apps;
const openMemory = @import("common.zig").openMemory;
const task = @import("common.zig").task;
const permission = @import("common.zig").permission;
const event_hub = apps.event_hub;
const zent = @import("common.zig").zent;

/// 测试用：按 tenant 列出 outbox 行（含 dup 过的字符串，调用方 free）。
fn listOutboxForTenant(allocator: std.mem.Allocator, client: anytype, tenant_id: i64) ![]event_hub.OutboxRow {
    var q = client.app_event_outbox.Query();
    defer q.deinit();
    const preds = client.app_event_outbox.predicates;
    _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
    _ = try q.OrderBy(&[_]zent.sql.Order{zent.sql.OrderAsc("id")});
    var found = try q.All();
    defer client.app_event_outbox.deinitRows(&found);
    var out = try allocator.alloc(event_hub.OutboxRow, found.items.len);
    var n: usize = 0;
    errdefer {
        for (out[0..n]) |r| r.free(allocator);
        allocator.free(out);
    }
    for (found.items) |e| {
        out[n] = .{
            .id = e.id,
            .status = try allocator.dupe(u8, e.status),
            .event = try allocator.dupe(u8, e.event),
            .tenant_id = e.tenant_id,
            .slug = try allocator.dupe(u8, e.slug),
            .data_json = try allocator.dupe(u8, e.data_json),
            .attempts = e.attempts,
            .max_attempts = e.max_attempts,
            .available_at = e.available_at,
            .claim_owner = try allocator.dupe(u8, e.claim_owner),
            .claimed_until = e.claimed_until,
            .last_error = try allocator.dupe(u8, e.last_error),
            .task_id = e.task_id,
            .created_at = e.created_at orelse 0,
            .updated_at = e.updated_at orelse 0,
        };
        n += 1;
    }
    return out;
}

fn freeOutboxRows(allocator: std.mem.Allocator, rows: []event_hub.OutboxRow) void {
    for (rows) |r| r.free(allocator);
    allocator.free(rows);
}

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

test "apps: manifest 解析 + 校验（合法/坏 menus/坏 permission/坏 JSON）" {
    const allocator = std.testing.allocator;
    var p = try apps.manifest.parse(allocator, "{\"permissions\":[\"sanyuan:session:read\"],\"menus\":[{\"label\":\"三源疗愈\",\"href\":\"/apps/sanyuan-healing\",\"permission\":\"sanyuan:session:read\"}],\"server\":{\"cmd\":\"bin/x\",\"health\":\"/healthz\"}}", "sanyuan-healing");
    defer p.deinit();
    try std.testing.expectEqual(@as(usize, 1), p.value.menus.len);
    try std.testing.expectEqualStrings("/apps/sanyuan-healing", p.value.menus[0].href);
    try std.testing.expect(p.value.server != null);

    try std.testing.expectError(error.InvalidManifest, apps.manifest.parse(allocator, "{\"menus\":[{\"label\":\"x\",\"href\":\"nope\"}]}", "sanyuan-healing"));
    try std.testing.expectError(error.InvalidManifest, apps.manifest.parse(allocator, "{\"permissions\":[\"bad\"]}", "sanyuan-healing"));
    try std.testing.expectError(error.InvalidManifest, apps.manifest.parse(allocator, "not json", "sanyuan-healing"));

    var p2 = try apps.manifest.parse(allocator, "", "sanyuan-healing");
    defer p2.deinit();
    try std.testing.expectEqual(@as(usize, 0), p2.value.menus.len);
}

test "apps: register 校验 manifest（坏 manifest → InvalidManifest）" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    var svc = apps.service.AppsService.init(allocator, std.testing.io, &store);

    try std.testing.expectError(error.InvalidManifest, svc.register(1, .{
        .slug = "bad",
        .name = "x",
        .manifest = "{\"menus\":[{\"label\":\"x\",\"href\":\"nope\"}]}",
    }));
    const id = try svc.register(1, .{ .slug = "ok", .name = "ok", .manifest = "{\"menus\":[{\"label\":\"ok\",\"href\":\"/apps/ok\"}]}" });
    try std.testing.expect(id > 0);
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

test "apps: manifest.events → subscribe 入队 apps.event.deliver（含 endpoint/secret/payload）" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    var svc = apps.service.AppsService.init(allocator, std.testing.io, &store);
    var task_store = task.persistence.TaskStore.init(allocator, env.client);
    var task_svc = task.service.TaskService.init(&task_store, std.testing.io, 3);
    svc.task_svc = &task_svc;

    _ = try svc.register(1, .{
        .slug = "ev",
        .name = "ev",
        .base_url = "http://127.0.0.1:9100",
        .secret = "s3",
        .manifest = "{\"events\":[\"subscription.changed\"]}",
    });
    _ = try svc.upsertPlan(1, "ev", "month", "月付", 9900, 30);
    const res = try svc.subscribe(1, "ev", "month", "");
    defer {
        res.subscription.free(allocator);
        res.receipt.free(allocator);
    }

    var result = try task_store.listTasks(1, 20, "pending");
    defer result.free(allocator);
    try std.testing.expectEqual(@as(usize, 1), result.items.len);
    try std.testing.expectEqualStrings("apps.event.deliver", result.items[0].name);
    try std.testing.expect(std.mem.indexOf(u8, result.items[0].payload, "/hooks/subscription.changed") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.items[0].payload, "s3") != null);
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

test "apps: package 条目名安全校验 + SQL 迁移拆分" {
    const pkg = @import("../modules/apps/package.zig");
    try std.testing.expect(pkg.isSafeEntryName("manifest.json"));
    try std.testing.expect(pkg.isSafeEntryName("migrations/001_init.sql"));
    try std.testing.expect(!pkg.isSafeEntryName("../evil.txt"));
    try std.testing.expect(!pkg.isSafeEntryName("a/../../evil"));
    try std.testing.expect(!pkg.isSafeEntryName("/etc/passwd"));
    try std.testing.expect(!pkg.isSafeEntryName("a\\b"));
    try std.testing.expect(!pkg.isSafeEntryName(""));

    const stmts = try pkg.splitStatements(std.testing.allocator, "CREATE TABLE t (a TEXT); INSERT INTO t VALUES ('x;y'); -- c;\nUPDATE t SET a = 'z';\n");
    defer std.testing.allocator.free(stmts);
    try std.testing.expectEqual(@as(usize, 3), stmts.len);
    try std.testing.expectEqualStrings("CREATE TABLE t (a TEXT)", stmts[0]);
    try std.testing.expect(std.mem.indexOf(u8, stmts[1], "'x;y'") != null);
    try std.testing.expect(std.mem.indexOf(u8, stmts[2], "UPDATE t SET a = 'z'") != null);
}

test "apps: package.compareVersions" {
    const pkg = @import("../modules/apps/package.zig");
    try std.testing.expectEqual(@as(i32, 0), pkg.compareVersions("1.0.0", "1.0"));
    try std.testing.expectEqual(@as(i32, -1), pkg.compareVersions("1.0.0", "1.2.0"));
    try std.testing.expectEqual(@as(i32, 1), pkg.compareVersions("2.0.0", "1.9.9"));
    try std.testing.expectEqual(@as(i32, -1), pkg.compareVersions("1.0.0", "v1.0.1"));
    try std.testing.expectEqual(@as(i32, 1), pkg.compareVersions("1.10", "1.9"));
}

test "apps: 市场 列表/搜索/排序/评分/安装量" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    var svc = apps.service.AppsService.init(allocator, std.testing.io, &store);

    _ = try svc.publishMarketItem(.{ .slug = "healing", .name = "三源疗愈", .summary = "健康理疗", .category = "健康" });
    _ = try svc.publishMarketItem(.{ .slug = "chatbot", .name = "聊天机器人", .summary = "AI 回复", .category = "AI" });

    const p1 = try svc.listMarket(.{ .q = "疗愈" });
    defer {
        for (p1.items) |r| r.free(allocator);
        allocator.free(p1.items);
    }
    try std.testing.expectEqual(@as(usize, 1), p1.total);
    try std.testing.expectEqualStrings("healing", p1.items[0].slug);

    const p2 = try svc.listMarket(.{ .category = "AI" });
    defer {
        for (p2.items) |r| r.free(allocator);
        allocator.free(p2.items);
    }
    try std.testing.expectEqual(@as(usize, 1), p2.total);
    try std.testing.expectEqualStrings("chatbot", p2.items[0].slug);

    try svc.rateMarket(1, "healing", 5, "好");
    try svc.rateMarket(1, "healing", 3, "改");
    try std.testing.expectError(error.InvalidRating, svc.rateMarket(1, "healing", 6, ""));
    try std.testing.expectError(error.NotFound, svc.rateMarket(1, "nope", 5, ""));

    const item = (try svc.getMarketItem("healing")).?;
    defer item.free(allocator);
    try std.testing.expectEqual(@as(i64, 1), item.rating_count);
    try std.testing.expectEqual(@as(i64, 3), item.rating_sum);

    svc.bumpMarketInstall("healing");
    svc.bumpMarketInstall("healing");
    const item2 = (try svc.getMarketItem("healing")).?;
    defer item2.free(allocator);
    try std.testing.expectEqual(@as(i64, 2), item2.installs);

    const p3 = try svc.listMarket(.{ .sort = "rating" });
    defer {
        for (p3.items) |r| r.free(allocator);
        allocator.free(p3.items);
    }
    try std.testing.expectEqualStrings("healing", p3.items[0].slug);
}

test "apps: manifest.modules 归一化 + 校验" {
    const allocator = std.testing.allocator;
    const j =
        \\{
        \\  "modules": [
        \\    {"name": "session", "title": "疗程",
        \\     "menus": [{"label": "疗程管理", "href": "/apps/x/session", "permission": "read"}],
        \\     "permissions": ["read", "write"],
        \\     "settings": [{"key": "api_key"}],
        \\     "events": ["session.created"]},
        \\    {"name": "course", "title": "课程"}
        \\  ],
        \\  "server": {"cmd": "bin/x"}
        \\}
    ;
    var p = try apps.manifest.parse(allocator, j, "sanyuan-healing");
    defer p.deinit();
    try std.testing.expectEqual(@as(usize, 2), p.value.modules.len);
    try std.testing.expectEqual(@as(usize, 1), p.value.menus.len);
    try std.testing.expectEqualStrings("session", p.value.menus[0].module);
    try std.testing.expectEqualStrings("sanyuan-healing:session:read", p.value.menus[0].permission);
    try std.testing.expectEqual(@as(usize, 2), p.value.permissions.len);
    try std.testing.expectEqualStrings("sanyuan-healing:session:write", p.value.permissions[1]);
    try std.testing.expectEqual(@as(usize, 1), p.value.settings.len);
    try std.testing.expectEqual(@as(usize, 1), p.value.events.len);

    // 重复 module 名、顶层混写、非法名、空 title、带 ':' 的 action → InvalidManifest
    try std.testing.expectError(error.InvalidManifest, apps.manifest.parse(allocator, "{\"modules\":[{\"name\":\"a\",\"title\":\"A\"},{\"name\":\"a\",\"title\":\"B\"}]}", "x"));
    try std.testing.expectError(error.InvalidManifest, apps.manifest.parse(allocator, "{\"menus\":[{\"label\":\"m\",\"href\":\"/x\"}],\"modules\":[{\"name\":\"a\",\"title\":\"A\"}]}", "x"));
    try std.testing.expectError(error.InvalidManifest, apps.manifest.parse(allocator, "{\"modules\":[{\"name\":\"Bad Name\",\"title\":\"A\"}]}", "x"));
    try std.testing.expectError(error.InvalidManifest, apps.manifest.parse(allocator, "{\"modules\":[{\"name\":\"a\",\"title\":\"\"}]}", "x"));
    try std.testing.expectError(error.InvalidManifest, apps.manifest.parse(allocator, "{\"modules\":[{\"name\":\"a\",\"title\":\"A\",\"permissions\":[\"has:colon\"]}]}", "x"));
}

test "apps: module 启停状态（AppModuleState）" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    var svc = apps.service.AppsService.init(allocator, std.testing.io, &store);

    _ = try svc.register(1, .{
        .slug = "modx",
        .name = "ModX",
        .manifest = "{\"modules\":[{\"name\":\"alpha\",\"title\":\"Alpha\",\"permissions\":[\"read\"]},{\"name\":\"beta\",\"title\":\"Beta\"}]}",
    });
    try std.testing.expect(try svc.isModuleEnabled(1, "modx", "alpha"));
    try svc.setModuleEnabled(1, "modx", "alpha", false);
    try std.testing.expect(!try svc.isModuleEnabled(1, "modx", "alpha"));
    try std.testing.expect(try svc.isModuleEnabled(1, "modx", "beta"));
    try svc.setModuleEnabled(1, "modx", "alpha", true);
    try std.testing.expect(try svc.isModuleEnabled(1, "modx", "alpha"));
    try std.testing.expectError(error.ModuleNotFound, svc.setModuleEnabled(1, "modx", "nope", false));
}

test "apps: plan.modules 写入 / listPlans 返回" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    var svc = apps.service.AppsService.init(allocator, std.testing.io, &store);

    _ = try svc.register(1, .{ .slug = "pm", .name = "PM" });
    _ = try svc.upsertPlan(1, "pm", "basic", "基础", 0, 30);
    try svc.setPlanModules(1, "pm", "basic", "alpha,beta");
    const plans = try svc.listPlans(1, "pm");
    defer {
        for (plans) |pl| pl.free(allocator);
        allocator.free(plans);
    }
    try std.testing.expectEqual(@as(usize, 1), plans.len);
    try std.testing.expectEqualStrings("alpha,beta", plans[0].modules);
}

test "apps: manifest.modules depends_on 校验" {
    const allocator = std.testing.allocator;
    const j =
        \\{"modules": [
        \\  {"name": "a", "title": "A"},
        \\  {"name": "b", "title": "B", "depends_on": ["a"]}
        \\]}
    ;
    var p = try apps.manifest.parse(allocator, j, "depapp");
    defer p.deinit();
    try std.testing.expectEqual(@as(usize, 1), p.value.modules[1].depends_on.len);

    try std.testing.expectError(error.InvalidManifest, apps.manifest.parse(allocator, "{\"modules\":[{\"name\":\"a\",\"title\":\"A\",\"depends_on\":[\"nope\"]}]}", "x"));
    try std.testing.expectError(error.InvalidManifest, apps.manifest.parse(allocator, "{\"modules\":[{\"name\":\"a\",\"title\":\"A\",\"depends_on\":[\"a\"]}]}", "x"));
    try std.testing.expectError(error.InvalidManifest, apps.manifest.parse(allocator, "{\"modules\":[{\"name\":\"a\",\"title\":\"A\",\"depends_on\":[\"b\"]},{\"name\":\"b\",\"title\":\"B\",\"depends_on\":[\"a\"]}]}", "x"));
}

test "apps: manifest.modules webview_url 归一化（顶层回退第一个 module）" {
    const allocator = std.testing.allocator;
    const j =
        \\{"modules": [
        \\  {"name": "alpha", "title": "Alpha", "webview_url": "https://h5.example/a"},
        \\  {"name": "beta", "title": "Beta", "webview_url": "https://h5.example/b"}
        \\]}
    ;
    var p = try apps.manifest.parse(allocator, j, "wv");
    defer p.deinit();
    try std.testing.expectEqualStrings("https://h5.example/a", p.value.webview_url);
    try std.testing.expectEqualStrings("https://h5.example/a", p.value.modules[0].webview_url);
}

test "apps: manifest.modules access 校验（tenant|user|public）" {
    const allocator = std.testing.allocator;
    var p = try apps.manifest.parse(allocator, "{\"modules\":[{\"name\":\"a\",\"title\":\"A\",\"access\":\"public\"}]}", "x");
    defer p.deinit();
    try std.testing.expectEqualStrings("public", p.value.modules[0].access);
    var p2 = try apps.manifest.parse(allocator, "{\"modules\":[{\"name\":\"a\",\"title\":\"A\"}]}", "x");
    defer p2.deinit();
    try std.testing.expectEqualStrings("tenant", p2.value.modules[0].access);
    try std.testing.expectError(error.InvalidManifest, apps.manifest.parse(allocator, "{\"modules\":[{\"name\":\"a\",\"title\":\"A\",\"access\":\"root\"}]}", "x"));
}

test "apps: zmodu EventRegistry 发布 HostEvent → 订阅者收到（typed union）" {
    const allocator = std.testing.allocator;
    var registry = zigmodu.EventRegistry.init(allocator, std.testing.io);
    defer registry.deinit();

    const Ctx = struct {
        var captured: ?event_hub.HostEvent = null;
        fn onEvent(event: event_hub.HostEvent) void {
            captured = event;
        }
    };
    Ctx.captured = null;

    const bus = try registry.bus(event_hub.HostEvent);
    try bus.subscribe(Ctx.onEvent);

    bus.publish(.{ .order_paid = .{
        .tenant_id = 1,
        .slug = "ev",
        .order_no = "A1",
        .amount_cents = 9900,
        .days = 30,
    } });

    const got = Ctx.captured orelse return error.TestExpectedEvent;
    try std.testing.expectEqualStrings("order.paid", event_hub.eventName(got));
    try std.testing.expectEqual(@as(i64, 1), event_hub.tenantId(got));
    try std.testing.expectEqualStrings("ev", event_hub.slug(got));
    const data = try event_hub.dataJson(allocator, got);
    defer allocator.free(data);
    try std.testing.expectEqualStrings("{\"slug\":\"ev\",\"order_no\":\"A1\",\"amount_cents\":9900,\"days\":30}", data);

    bus.publish(.{ .subscription_changed = .{
        .tenant_id = 2,
        .slug = "ev2",
        .plan_code = "month",
        .expires_at = 123,
    } });
    const got2 = Ctx.captured.?;
    try std.testing.expectEqualStrings("subscription.changed", event_hub.eventName(got2));
    const data2 = try event_hub.dataJson(allocator, got2);
    defer allocator.free(data2);
    try std.testing.expectEqualStrings("{\"slug\":\"ev2\",\"plan_code\":\"month\",\"expires_at\":123}", data2);

    bus.publish(.{ .subscription_cancelled = .{ .tenant_id = 2, .slug = "ev2" } });
    const got3 = Ctx.captured.?;
    try std.testing.expectEqualStrings("subscription.cancelled", event_hub.eventName(got3));
    const data3 = try event_hub.dataJson(allocator, got3);
    defer allocator.free(data3);
    try std.testing.expectEqualStrings("{}", data3);
}

test "apps: HostEvent bus → delivery listener 入队 apps.event.deliver（payload 不变）" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    var svc = apps.service.AppsService.init(allocator, std.testing.io, &store);
    var task_store = task.persistence.TaskStore.init(allocator, env.client);
    var task_svc = task.service.TaskService.init(&task_store, std.testing.io, 3);
    svc.task_svc = &task_svc;

    var registry = zigmodu.EventRegistry.init(allocator, std.testing.io);
    defer registry.deinit();
    const bus = try registry.bus(event_hub.HostEvent);
    try event_hub.attach(apps.service.AppsService, bus, &svc);
    defer event_hub.detach(apps.service.AppsService);
    svc.withEventBus(bus);

    _ = try svc.register(1, .{
        .slug = "evbus",
        .name = "evbus",
        .base_url = "http://127.0.0.1:9100/",
        .secret = "s3",
        .manifest = "{\"events\":[\"subscription.changed\"]}",
    });
    _ = try svc.upsertPlan(1, "evbus", "month", "月付", 9900, 30);
    const res = try svc.subscribe(1, "evbus", "month", "");
    defer {
        res.subscription.free(allocator);
        res.receipt.free(allocator);
    }

    var result = try task_store.listTasks(1, 20, "pending");
    defer result.free(allocator);
    try std.testing.expectEqual(@as(usize, 1), result.items.len);
    try std.testing.expectEqualStrings("apps.event.deliver", result.items[0].name);
    try std.testing.expect(std.mem.indexOf(u8, result.items[0].payload, "\"event\":\"subscription.changed\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.items[0].payload, "/hooks/subscription.changed") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.items[0].payload, "s3") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.items[0].payload, "\\\"plan_code\\\":\\\"month\\\"") != null);

    // 未订阅的 event 不入队（manifest.events 只声明了 subscription.changed）。
    svc.emitHostEvent(.{ .order_paid = .{
        .tenant_id = 1,
        .slug = "evbus",
        .order_no = "A2",
        .amount_cents = 100,
        .days = 1,
    } });
    {
        var after1 = try task_store.listTasks(1, 20, "pending");
        defer after1.free(allocator);
        try std.testing.expectEqual(@as(usize, 1), after1.items.len);
    }

    // 非 active 的 App 不入队。
    try svc.setStatus(1, "evbus", "disabled");
    svc.emitHostEvent(.{ .subscription_changed = .{
        .tenant_id = 1,
        .slug = "evbus",
        .plan_code = "month",
        .expires_at = 0,
    } });
    {
        var after2 = try task_store.listTasks(1, 20, "pending");
        defer after2.free(allocator);
        try std.testing.expectEqual(@as(usize, 1), after2.items.len);
    }
}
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
    const sig = apps.bridge.signHex("s3cret", "POST", path, "1700000000", "1");
    try std.testing.expectEqualStrings("34eca279d62a578177b103972f7affa338c64fa16a937b9771b199ca6ae4ae52", &sig);
    try std.testing.expect(apps.bridge.verifySignature("s3cret", "POST", path, "1700000000", "1", &sig));
    try std.testing.expect(!apps.bridge.verifySignature("wrong", "POST", path, "1700000000", "1", &sig));
    try std.testing.expect(!apps.bridge.verifySignature("s3cret", "GET", path, "1700000000", "1", &sig));
    try std.testing.expect(!apps.bridge.verifySignature("s3cret", "POST", "/api/v1/apps/x/bridge/setting.get", "1700000000", "1", &sig));
    try std.testing.expect(!apps.bridge.verifySignature("s3cret", "POST", path, "1700000001", "1", &sig));
    try std.testing.expect(!apps.bridge.verifySignature("s3cret", "POST", path, "1700000000", "2", &sig));
    try std.testing.expect(!apps.bridge.verifySignature("", "POST", path, "1700000000", "1", &sig));
    try std.testing.expect(!apps.bridge.verifySignature("s3cret", "POST", path, "1700000000", "1", "deadbeef"));

    try std.testing.expect(apps.bridge.timestampFresh(1700000000, "1700000000"));
    try std.testing.expect(apps.bridge.timestampFresh(1700000300, "1700000000"));
    try std.testing.expect(apps.bridge.timestampFresh(1699999700, "1700000000"));
    try std.testing.expect(!apps.bridge.timestampFresh(1700000301, "1700000000"));
    try std.testing.expect(!apps.bridge.timestampFresh(1699999699, "1700000000"));
    try std.testing.expect(!apps.bridge.timestampFresh(1700000000, "abc"));
    try std.testing.expect(!apps.bridge.timestampFresh(1700000000, ""));
}

test "apps: bridge install token（zqt.* 解析 / 验签 / 篡改 / 错 slug）" {
    const allocator = std.testing.allocator;
    const tok = try apps.bridge.buildInstallToken(allocator, "s3cret", 1, "x");
    defer allocator.free(tok);
    try std.testing.expectEqualStrings("zqt.1.x.1ac556220a4e63a00d38b8322548d5f561f5ffde1eddec2321c2da7ef786a59d", tok);

    const parsed = apps.bridge.parseInstallToken(tok).?;
    try std.testing.expectEqual(@as(i64, 1), parsed.tenant_id);
    try std.testing.expectEqualStrings("x", parsed.slug);

    try std.testing.expect(apps.bridge.verifyInstallToken("s3cret", tok, "x"));
    try std.testing.expect(!apps.bridge.verifyInstallToken("wrong", tok, "x"));
    try std.testing.expect(!apps.bridge.verifyInstallToken("s3cret", tok, "y"));
    try std.testing.expect(!apps.bridge.verifyInstallToken("", tok, "x"));

    const tampered = try allocator.dupe(u8, tok);
    defer allocator.free(tampered);
    tampered[tampered.len - 1] = if (tampered[tampered.len - 1] == '0') '1' else '0';
    try std.testing.expect(!apps.bridge.verifyInstallToken("s3cret", tampered, "x"));

    // 非规范 / 畸形 → 解析失败。
    try std.testing.expect(apps.bridge.parseInstallToken("") == null);
    try std.testing.expect(apps.bridge.parseInstallToken("zqt.1.x") == null);
    try std.testing.expect(apps.bridge.parseInstallToken("zqt.01.x.0000000000000000000000000000000000000000000000000000000000000000") == null);
    try std.testing.expect(apps.bridge.parseInstallToken("zqt.1.x.zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz0") == null);

    // 换 tenant 即不同（tenant 在签名原文里）；同 secret/tenant/slug 的 token 是确定性的。
    const tok2 = try apps.bridge.buildInstallToken(allocator, "s3cret", 2, "x");
    defer allocator.free(tok2);
    try std.testing.expect(apps.bridge.verifyInstallToken("s3cret", tok2, "x"));
    try std.testing.expect(!std.mem.eql(u8, tok, tok2));

    // Authorization：只认 Bearer zqt.*（scheme 大小写不敏感）；管理端 JWT 等不是安装 token。
    const hdr = try std.fmt.allocPrint(allocator, "Bearer {s}", .{tok});
    defer allocator.free(hdr);
    try std.testing.expectEqualStrings(tok, apps.bridge.bearerInstallToken(hdr).?);
    const hdr_lower = try std.fmt.allocPrint(allocator, "bearer {s}", .{tok});
    defer allocator.free(hdr_lower);
    try std.testing.expectEqualStrings(tok, apps.bridge.bearerInstallToken(hdr_lower).?);
    try std.testing.expect(apps.bridge.bearerInstallToken("Bearer eyJhbGciOiJIUzI1NiJ9.e30.x") == null);
    try std.testing.expect(apps.bridge.bearerInstallToken("Basic zqt.1.x.abc") == null);
    try std.testing.expect(apps.bridge.bearerInstallToken("Bearer ") == null);
}

test "apps: bridge capability + secret setting key 判定" {
    const caps = [_][]const u8{ "audit.log", "setting.get" };
    try std.testing.expect(apps.bridge.hasCapability(&caps, "audit.log"));
    try std.testing.expect(!apps.bridge.hasCapability(&caps, "setting.set"));
    const none = [_][]const u8{};
    try std.testing.expect(!apps.bridge.hasCapability(&none, "x"));
    try std.testing.expect(apps.bridge.isSecretSettingKey("wechat_pay_private_key"));
    try std.testing.expect(apps.bridge.isSecretSettingKey("api_key"));
    try std.testing.expect(apps.bridge.isSecretSettingKey("my_SECRET_x"));
    try std.testing.expect(!apps.bridge.isSecretSettingKey("site_name"));
    try std.testing.expect(!apps.bridge.isSecretSettingKey("wechat_default_reply"));
}

test "apps: bridge task.enqueue 仅允许 app.<slug>.* 命名空间" {
    try std.testing.expect(apps.bridge.isAllowedTaskName("app.bridgegate.probe", "bridgegate"));
    try std.testing.expect(apps.bridge.isAllowedTaskName("app.bridgegate.sub.action_1", "bridgegate"));
    try std.testing.expect(!apps.bridge.isAllowedTaskName("apps.event.deliver", "bridgegate"));
    try std.testing.expect(!apps.bridge.isAllowedTaskName("mail.send", "bridgegate"));
    try std.testing.expect(!apps.bridge.isAllowedTaskName("app.bridgegate", "bridgegate"));
    try std.testing.expect(!apps.bridge.isAllowedTaskName("app.bridgegate.", "bridgegate"));
    try std.testing.expect(!apps.bridge.isAllowedTaskName("app.other.probe", "bridgegate"));
    try std.testing.expect(!apps.bridge.isAllowedTaskName("app.bridgegate.probe x", "bridgegate"));
    try std.testing.expect(!apps.bridge.isAllowedTaskName("", "bridgegate"));
    try std.testing.expect(!apps.bridge.isAllowedTaskName("app.bridgegate.probe", ""));
    var long_name: [200]u8 = undefined;
    const prefix = "app.bridgegate.";
    @memcpy(long_name[0..prefix.len], prefix);
    @memset(long_name[prefix.len..], 'a');
    try std.testing.expect(!apps.bridge.isAllowedTaskName(&long_name, "bridgegate"));
}

test "apps: bridge v3 query helper（page / page_size / id / openid）" {
    const pq = apps.bridge.parsePageQuery(null, null).?;
    try std.testing.expectEqual(@as(usize, 1), pq.page);
    try std.testing.expectEqual(@as(usize, 20), pq.page_size);
    const pq2 = apps.bridge.parsePageQuery("3", "100").?;
    try std.testing.expectEqual(@as(usize, 3), pq2.page);
    try std.testing.expectEqual(@as(usize, 100), pq2.page_size);
    try std.testing.expectEqual(@as(usize, 1), apps.bridge.parsePageQuery(null, "10").?.page);
    try std.testing.expectEqual(@as(usize, 20), apps.bridge.parsePageQuery("2", null).?.page_size);
    try std.testing.expect(apps.bridge.parsePageQuery("0", "10") == null);
    try std.testing.expect(apps.bridge.parsePageQuery("1", "0") == null);
    try std.testing.expect(apps.bridge.parsePageQuery("1", "101") == null);
    try std.testing.expect(apps.bridge.parsePageQuery("x", "10") == null);
    try std.testing.expect(apps.bridge.parsePageQuery("1", "") == null);
    try std.testing.expect(apps.bridge.parsePageQuery("-1", "10") == null);

    try std.testing.expectEqual(@as(i64, 0), apps.bridge.parseNonNegativeId("0").?);
    try std.testing.expectEqual(@as(i64, 42), apps.bridge.parseNonNegativeId("42").?);
    try std.testing.expect(apps.bridge.parseNonNegativeId("-1") == null);
    try std.testing.expect(apps.bridge.parseNonNegativeId("abc") == null);
    try std.testing.expect(apps.bridge.parseNonNegativeId("") == null);

    try std.testing.expect(apps.bridge.isValidOpenid("abc"));
    try std.testing.expect(!apps.bridge.isValidOpenid(""));
    var long_openid: [129]u8 = undefined;
    @memset(&long_openid, 'a');
    try std.testing.expect(!apps.bridge.isValidOpenid(&long_openid));
    try std.testing.expect(apps.bridge.isValidOpenid(long_openid[0..128]));
}

test "apps: bridge v3 只读能力 manifest 声明" {
    const allocator = std.testing.allocator;
    var p = try apps.manifest.parse(allocator, "{\"bridge\":[\"payment.wallet\",\"coupon.userlist\",\"member_card.view\",\"distribution.get\"]}", "x");
    defer p.deinit();
    try std.testing.expectEqual(@as(usize, 4), p.value.bridge.len);
    try std.testing.expect(apps.bridge.hasCapability(p.value.bridge, "payment.wallet"));
    try std.testing.expect(apps.bridge.hasCapability(p.value.bridge, "coupon.userlist"));
    try std.testing.expect(apps.bridge.hasCapability(p.value.bridge, "member_card.view"));
    try std.testing.expect(apps.bridge.hasCapability(p.value.bridge, "distribution.get"));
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

test "apps: event outbox — 先持久化，crash 后 poller 恢复投递（event_id 幂等键）" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    var svc = apps.service.AppsService.init(allocator, std.testing.io, &store);
    var task_store = task.persistence.TaskStore.init(allocator, env.client);
    var task_svc = task.service.TaskService.init(&task_store, std.testing.io, 3);
    svc.task_svc = &task_svc;

    _ = try svc.register(1, .{
        .slug = "outbox",
        .name = "Outbox",
        .base_url = "http://127.0.0.1:9100",
        .secret = "s3",
        .manifest = "{\"events\":[\"subscription.changed\"]}",
    });
    _ = try svc.upsertPlan(1, "outbox", "month", "月付", 9900, 30);

    // crash 点：事件已写入 outbox（持久化），但同步快路还没投递就挂了。
    const ev = event_hub.HostEvent{ .subscription_changed = .{
        .tenant_id = 1,
        .slug = "outbox",
        .plan_code = "month",
        .expires_at = 123,
    } };
    const oid = try event_hub.enqueueOutbox(allocator, &store, ev, 1000);
    {
        var before = try task_store.listTasks(1, 20, "pending");
        defer before.free(allocator);
        try std.testing.expectEqual(@as(usize, 0), before.items.len);
    }

    // dispatcher 的 poller 接管：claim → manifest 匹配 → 入队。
    try std.testing.expectEqual(@as(usize, 1), event_hub.pollOutbox(allocator, &store, &task_svc, 1000));
    var after = try task_store.listTasks(1, 20, "pending");
    defer after.free(allocator);
    try std.testing.expectEqual(@as(usize, 1), after.items.len);
    try std.testing.expectEqualStrings("apps.event.deliver", after.items[0].name);
    const expect_eid = try std.fmt.allocPrint(allocator, "\"event_id\":\"evt-{d}\"", .{oid});
    defer allocator.free(expect_eid);
    try std.testing.expect(std.mem.indexOf(u8, after.items[0].payload, expect_eid) != null);
    try std.testing.expect(std.mem.indexOf(u8, after.items[0].payload, "/hooks/subscription.changed") != null);

    // 再 poll 不会重复入队（dispatched 行不再是 pending）。
    try std.testing.expectEqual(@as(usize, 0), event_hub.pollOutbox(allocator, &store, &task_svc, 1000));
    var after2 = try task_store.listTasks(1, 20, "pending");
    defer after2.free(allocator);
    try std.testing.expectEqual(@as(usize, 1), after2.items.len);

    const row = (try event_hub.getOutboxById(allocator, &store, oid)) orelse return error.TestUnexpectedResult;
    defer row.free(allocator);
    try std.testing.expectEqualStrings("dispatched", row.status);
    try std.testing.expectEqual(@as(i64, 1), row.attempts);
    try std.testing.expectEqual(after.items[0].id, row.task_id);
}

test "apps: event outbox — lease CAS 多实例互斥；过期回收 → 退避重试，event_id 不变" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    var svc = apps.service.AppsService.init(allocator, std.testing.io, &store);
    var task_store = task.persistence.TaskStore.init(allocator, env.client);
    var task_svc = task.service.TaskService.init(&task_store, std.testing.io, 3);
    svc.task_svc = &task_svc;

    _ = try svc.register(1, .{
        .slug = "outbox2",
        .name = "Outbox2",
        .base_url = "http://127.0.0.1:9100",
        .secret = "s3",
        .manifest = "{\"events\":[\"subscription.changed\"]}",
    });

    const oid = try event_hub.enqueueOutbox(allocator, &store, .{ .subscription_changed = .{
        .tenant_id = 1,
        .slug = "outbox2",
        .plan_code = "month",
        .expires_at = 999,
    } }, 1000);

    // 实例 A 认领，租约 60s。
    const claimed = (try event_hub.claimNextOutbox(allocator, &store, 1000, "worker-a", 60)) orelse
        return error.TestUnexpectedResult;
    defer claimed.free(allocator);
    try std.testing.expectEqual(oid, claimed.id);
    try std.testing.expectEqualStrings("claimed", claimed.status);
    try std.testing.expectEqual(@as(i64, 1), claimed.attempts);

    // 租约未过期：实例 B 认领不到（不会重复投递）。
    try std.testing.expect((try event_hub.claimNextOutbox(allocator, &store, 1030, "worker-b", 60)) == null);

    // 模拟 A crash：过期租约被回收 → pending + 指数退避（attempts=1 → 5s）。
    try std.testing.expectEqual(@as(usize, 0), event_hub.pollOutbox(allocator, &store, &task_svc, 1061));
    {
        const row = (try event_hub.getOutboxById(allocator, &store, oid)) orelse return error.TestUnexpectedResult;
        defer row.free(allocator);
        try std.testing.expectEqualStrings("pending", row.status);
        try std.testing.expectEqual(@as(i64, 1066), row.available_at);
        try std.testing.expectEqual(@as(i64, 1), row.attempts);
    }

    // 退避到点后由 poller 再次认领并投递（attempts=2），event_id 仍由同一行 id 派生。
    try std.testing.expectEqual(@as(usize, 1), event_hub.pollOutbox(allocator, &store, &task_svc, 1066));
    var tasks = try task_store.listTasks(1, 20, "pending");
    defer tasks.free(allocator);
    try std.testing.expectEqual(@as(usize, 1), tasks.items.len);
    const expect_eid = try std.fmt.allocPrint(allocator, "\"event_id\":\"evt-{d}\"", .{oid});
    defer allocator.free(expect_eid);
    try std.testing.expect(std.mem.indexOf(u8, tasks.items[0].payload, expect_eid) != null);
    {
        const row = (try event_hub.getOutboxById(allocator, &store, oid)) orelse return error.TestUnexpectedResult;
        defer row.free(allocator);
        try std.testing.expectEqualStrings("dispatched", row.status);
        try std.testing.expectEqual(@as(i64, 2), row.attempts);
    }
}

test "apps: event outbox — 指数退避；attempts 超限 → failed（不再投递）" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    var svc = apps.service.AppsService.init(allocator, std.testing.io, &store);
    var task_store = task.persistence.TaskStore.init(allocator, env.client);
    var task_svc = task.service.TaskService.init(&task_store, std.testing.io, 3);
    svc.task_svc = &task_svc;

    _ = try svc.register(1, .{
        .slug = "outbox3",
        .name = "Outbox3",
        .base_url = "http://127.0.0.1:9100",
        .secret = "s3",
        .manifest = "{\"events\":[\"subscription.changed\"]}",
    });

    try std.testing.expectEqual(@as(i64, 5), event_hub.retryDelaySeconds(1));
    try std.testing.expectEqual(@as(i64, 10), event_hub.retryDelaySeconds(2));
    try std.testing.expectEqual(@as(i64, 300), event_hub.retryDelaySeconds(100));

    const oid = try event_hub.enqueueOutbox(allocator, &store, .{ .subscription_changed = .{
        .tenant_id = 1,
        .slug = "outbox3",
        .plan_code = "month",
        .expires_at = 1,
    } }, 1000);

    // 反复「认领后 worker 死掉」直到 attempts 用完。
    var now: i64 = 1000;
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        const row = (try event_hub.claimNextOutbox(allocator, &store, now, "dead", 60)) orelse
            return error.TestUnexpectedResult;
        const attempts = row.attempts;
        const until = row.claimed_until;
        row.free(allocator);
        try std.testing.expectEqual(@as(i64, @intCast(i + 1)), attempts);

        try std.testing.expectEqual(@as(usize, 1), try event_hub.requeueStaleOutbox(&store, until + 1));
        const after = (try event_hub.getOutboxById(allocator, &store, oid)) orelse
            return error.TestUnexpectedResult;
        defer after.free(allocator);
        if (i < 7) {
            try std.testing.expectEqualStrings("pending", after.status);
            now = after.available_at;
        } else {
            try std.testing.expectEqualStrings("failed", after.status);
        }
    }

    // failed 行永不再被认领 / 投递。
    try std.testing.expectEqual(@as(usize, 0), event_hub.pollOutbox(allocator, &store, &task_svc, now + 10000));
    var tasks = try task_store.listTasks(1, 20, "pending");
    defer tasks.free(allocator);
    try std.testing.expectEqual(@as(usize, 0), tasks.items.len);
}

test "apps: tx outbox —— subscribe / cancel 同事务写 outbox，提交后快路入队（不重复）" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    var svc = apps.service.AppsService.init(allocator, std.testing.io, &store);
    var task_store = task.persistence.TaskStore.init(allocator, env.client);
    var task_svc = task.service.TaskService.init(&task_store, std.testing.io, 3);
    svc.task_svc = &task_svc;

    _ = try svc.register(1, .{
        .slug = "txsub",
        .name = "TxSub",
        .base_url = "http://127.0.0.1:9100",
        .secret = "s3",
        .manifest = "{\"events\":[\"subscription.changed\",\"subscription.cancelled\"]}",
    });
    _ = try svc.upsertPlan(1, "txsub", "month", "月付", 9900, 30);

    const res = try svc.subscribe(1, "txsub", "month", "tx");
    defer {
        res.subscription.free(allocator);
        res.receipt.free(allocator);
    }

    const rows = try listOutboxForTenant(allocator, env.client, 1);
    defer freeOutboxRows(allocator, rows);
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqualStrings("subscription.changed", rows[0].event);
    try std.testing.expectEqualStrings("dispatched", rows[0].status);
    try std.testing.expect(std.mem.indexOf(u8, rows[0].data_json, "\"plan_code\":\"month\"") != null);

    var tasks = try task_store.listTasks(1, 20, "pending");
    defer tasks.free(allocator);
    try std.testing.expectEqual(@as(usize, 1), tasks.items.len);
    try std.testing.expectEqual(rows[0].task_id, tasks.items[0].id);

    // cancel：tx 内改订阅状态 + 写 subscription.cancelled outbox → 提交后快路再入队 1 条。
    try svc.cancel(1, "txsub");
    const rows2 = try listOutboxForTenant(allocator, env.client, 1);
    defer freeOutboxRows(allocator, rows2);
    try std.testing.expectEqual(@as(usize, 2), rows2.len);
    try std.testing.expectEqualStrings("subscription.cancelled", rows2[1].event);
    try std.testing.expectEqualStrings("dispatched", rows2[1].status);

    var tasks2 = try task_store.listTasks(1, 20, "pending");
    defer tasks2.free(allocator);
    try std.testing.expectEqual(@as(usize, 2), tasks2.items.len);
}

test "apps: tx outbox —— startTrial 同事务写 subscription_changed outbox" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    var svc = apps.service.AppsService.init(allocator, std.testing.io, &store);
    var task_store = task.persistence.TaskStore.init(allocator, env.client);
    var task_svc = task.service.TaskService.init(&task_store, std.testing.io, 3);
    svc.task_svc = &task_svc;

    _ = try svc.register(1, .{
        .slug = "txtrial",
        .name = "TxTrial",
        .base_url = "http://127.0.0.1:9100",
        .secret = "s3",
        .trial_days = 7,
        .manifest = "{\"events\":[\"subscription.changed\"]}",
    });
    const res = try svc.startTrial(1, "txtrial");
    defer {
        res.subscription.free(allocator);
        res.receipt.free(allocator);
    }

    const rows = try listOutboxForTenant(allocator, env.client, 1);
    defer freeOutboxRows(allocator, rows);
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqualStrings("subscription.changed", rows[0].event);
    try std.testing.expectEqualStrings("dispatched", rows[0].status);
    try std.testing.expect(std.mem.indexOf(u8, rows[0].data_json, "\"plan_code\":\"trial\"") != null);

    var tasks = try task_store.listTasks(1, 20, "pending");
    defer tasks.free(allocator);
    try std.testing.expectEqual(@as(usize, 1), tasks.items.len);
}

test "apps: tx outbox —— completeOrder 一个事务写 subscription_changed + order_paid 两条 outbox 行" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    var svc = apps.service.AppsService.init(allocator, std.testing.io, &store);
    var task_store = task.persistence.TaskStore.init(allocator, env.client);
    var task_svc = task.service.TaskService.init(&task_store, std.testing.io, 3);
    svc.task_svc = &task_svc;

    _ = try svc.register(1, .{
        .slug = "txord",
        .name = "TxOrd",
        .base_url = "http://127.0.0.1:9100",
        .secret = "s3",
        .manifest = "{\"events\":[\"subscription.changed\",\"order.paid\"]}",
    });
    _ = try svc.upsertPlan(1, "txord", "month", "月付", 9900, 30);
    const order = try svc.createOrder(1, "txord", "month", "o_tx");
    defer order.free(allocator);

    try std.testing.expect(try svc.completeOrder(1, order.order_no));

    const rows = try listOutboxForTenant(allocator, env.client, 1);
    defer freeOutboxRows(allocator, rows);
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqualStrings("subscription.changed", rows[0].event);
    try std.testing.expectEqualStrings("order.paid", rows[1].event);
    try std.testing.expectEqualStrings("dispatched", rows[0].status);
    try std.testing.expectEqualStrings("dispatched", rows[1].status);
    try std.testing.expect(std.mem.indexOf(u8, rows[1].data_json, order.order_no) != null);

    var tasks = try task_store.listTasks(1, 20, "pending");
    defer tasks.free(allocator);
    try std.testing.expectEqual(@as(usize, 2), tasks.items.len);

    // 幂等：第二次 completeOrder → false，不再多写 outbox / task。
    try std.testing.expect(!try svc.completeOrder(1, order.order_no));
    const rows2 = try listOutboxForTenant(allocator, env.client, 1);
    defer freeOutboxRows(allocator, rows2);
    try std.testing.expectEqual(@as(usize, 2), rows2.len);

    const sub = (try svc.getSubscription(1, "txord")).?;
    defer sub.free(allocator);
    try std.testing.expectEqualStrings("active", sub.status);
}

test "apps: tx outbox —— outbox insert 失败 → 订阅 / 凭证 / outbox 一起回滚" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    var svc = apps.service.AppsService.init(allocator, std.testing.io, &store);

    _ = try svc.register(1, .{ .slug = "txroll", .name = "TxRoll", .trial_days = 3 });
    _ = try svc.upsertPlan(1, "txroll", "month", "月付", 9900, 30);

    // 用 SQLite trigger 让 outbox insert 失败 → 整个事务必须回滚。
    try store.execRaw("CREATE TRIGGER fail_outbox BEFORE INSERT ON app_event_outbox BEGIN SELECT RAISE(ABORT, 'fail_outbox'); END;");
    try std.testing.expectError(error.Unexpected, svc.subscribe(1, "txroll", "month", "rollback"));
    try std.testing.expect((try store.getSubscription(1, "txroll")) == null);
    const rs = try svc.receipts(1, "txroll");
    defer {
        for (rs) |r| r.free(allocator);
        allocator.free(rs);
    }
    try std.testing.expectEqual(@as(usize, 0), rs.len);
    const rows = try listOutboxForTenant(allocator, env.client, 1);
    defer freeOutboxRows(allocator, rows);
    try std.testing.expectEqual(@as(usize, 0), rows.len);

    // 去掉 trigger 后同一连接可正常再开事务并成功（task_svc 未注入 → 只留 pending 行）。
    try store.execRaw("DROP TRIGGER fail_outbox;");
    const res = try svc.subscribe(1, "txroll", "month", "ok");
    defer {
        res.subscription.free(allocator);
        res.receipt.free(allocator);
    }
    try std.testing.expect(try svc.isActive(1, "txroll"));
    const rows2 = try listOutboxForTenant(allocator, env.client, 1);
    defer freeOutboxRows(allocator, rows2);
    try std.testing.expectEqual(@as(usize, 1), rows2.len);
    try std.testing.expectEqualStrings("pending", rows2[0].status);
}

test "apps: tx outbox —— completeOrder 缺套餐 → order paid CAS 一起回滚（仍 pending，无 outbox）" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    var svc = apps.service.AppsService.init(allocator, std.testing.io, &store);

    _ = try svc.register(1, .{ .slug = "txrollord", .name = "TxRollOrd" });
    _ = try store.createAppOrder(1, "txrollord", "missing-plan", "A_rollback_ord", 100, 30, "", 0, 1);
    try std.testing.expectError(error.InvalidPlan, svc.completeOrder(1, "A_rollback_ord"));

    const order = (try store.getAppOrderByNo(1, "A_rollback_ord")).?;
    defer order.free(allocator);
    try std.testing.expectEqualStrings("pending", order.status);
    try std.testing.expectEqual(@as(i64, 0), order.paid_at);
    try std.testing.expect((try store.getSubscription(1, "txrollord")) == null);
    const rs = try svc.receipts(1, "txrollord");
    defer {
        for (rs) |r| r.free(allocator);
        allocator.free(rs);
    }
    try std.testing.expectEqual(@as(usize, 0), rs.len);
    const rows = try listOutboxForTenant(allocator, env.client, 1);
    defer freeOutboxRows(allocator, rows);
    try std.testing.expectEqual(@as(usize, 0), rows.len);
}

test "apps: bridge contract 单一契约源（name 唯一 / find / index）" {
    const c = apps.bridge_contract;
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
    try std.testing.expectEqualStrings("k1", apps.bridge.parseIdempotencyKey(" k1 ").?);
    try std.testing.expect(apps.bridge.parseIdempotencyKey("") == null);
    try std.testing.expect(apps.bridge.parseIdempotencyKey("   ") == null);
    var keybuf: [apps.bridge.MAX_IDEMPOTENCY_KEY_BYTES + 1]u8 = undefined;
    @memset(keybuf[0..], 'x');
    try std.testing.expect(apps.bridge.parseIdempotencyKey(&keybuf) == null);
    try std.testing.expect(apps.bridge.parseIdempotencyKey(keybuf[0 .. keybuf.len - 1]) != null);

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
    try std.testing.expectEqual(@as(?usize, 2), apps.bridge.parseCouponCursor("p2"));
    try std.testing.expect(apps.bridge.parseCouponCursor("p0") == null);
    try std.testing.expect(apps.bridge.parseCouponCursor("p") == null);
    try std.testing.expect(apps.bridge.parseCouponCursor("px") == null);
    try std.testing.expect(apps.bridge.parseCouponCursor("2") == null);
    try std.testing.expect(apps.bridge.parseCouponCursor("") == null);
    const s = try apps.bridge.encodeCouponCursor(std.testing.allocator, 3);
    defer std.testing.allocator.free(s);
    try std.testing.expectEqualStrings("p3", s);
    try std.testing.expectEqual(@as(?usize, 3), apps.bridge.parseCouponCursor(s));
}

test "apps: 生命周期 HostEvent —— installed/upgraded/disabled/enabled 名称 + data_json" {
    const allocator = std.testing.allocator;
    const kinds = [_]event_hub.AppLifecycleKind{ .installed, .upgraded, .disabled, .enabled };
    const names = [_][]const u8{ "app.installed", "app.upgraded", "app.disabled", "app.enabled" };
    for (kinds, names) |kind, name| {
        const ev = event_hub.lifecycleEvent(kind, 7, "life", "2.0.0");
        try std.testing.expectEqualStrings(name, event_hub.eventName(ev));
        try std.testing.expectEqual(@as(i64, 7), event_hub.tenantId(ev));
        try std.testing.expectEqualStrings("life", event_hub.slug(ev));
        const data = try event_hub.dataJson(allocator, ev);
        defer allocator.free(data);
        try std.testing.expectEqualStrings("{\"slug\":\"life\",\"version\":\"2.0.0\"}", data);
    }
}

test "apps: outbox admin —— tenant/slug/status 过滤 + stats + replay 重置并重新投递" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    var svc = apps.service.AppsService.init(allocator, std.testing.io, &store);
    var task_store = task.persistence.TaskStore.init(allocator, env.client);
    var task_svc = task.service.TaskService.init(&task_store, std.testing.io, 3);
    svc.task_svc = &task_svc;

    _ = try svc.register(1, .{
        .slug = "replayapp",
        .name = "Replay Admin",
        .version = "1.2.3",
        .base_url = "http://127.0.0.1:9100",
        .secret = "s3",
        .manifest = "{\"events\":[\"order.paid\"]}",
    });

    // 造一条 failed：enqueue → claim → 租约过期回收；重复 8 次到 attempts 上限。
    const oid = try event_hub.enqueueOutbox(allocator, &store, .{ .order_paid = .{
        .tenant_id = 1,
        .slug = "replayapp",
        .order_no = "A1",
        .amount_cents = 1,
        .days = 1,
    } }, 1000);
    var now: i64 = 1000;
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        const claimed = (try event_hub.claimNextOutbox(allocator, &store, now, "dead", 60)) orelse
            return error.TestUnexpectedResult;
        const until = claimed.claimed_until;
        const attempts = claimed.attempts;
        claimed.free(allocator);
        try std.testing.expectEqual(@as(usize, 1), try event_hub.requeueStaleOutbox(&store, until + 1));
        if (i < 7) now = until + 1 + event_hub.retryDelaySeconds(attempts);
    }
    {
        const row = (try event_hub.getOutboxById(allocator, &store, oid)) orelse return error.TestUnexpectedResult;
        defer row.free(allocator);
        try std.testing.expectEqualStrings("failed", row.status);
        try std.testing.expectEqual(@as(i64, 8), row.attempts);
        try std.testing.expect(row.last_error.len > 0);
    }

    const failed = try event_hub.listOutbox(allocator, &store, 1, "replayapp", "failed", 50, 0);
    defer freeOutboxRows(allocator, failed);
    try std.testing.expectEqual(@as(usize, 1), failed.len);
    try std.testing.expectEqual(oid, failed[0].id);
    try std.testing.expectEqualStrings("order.paid", failed[0].event);
    try std.testing.expectEqualStrings("failed", failed[0].status);
    try std.testing.expectEqual(@as(i64, 8), failed[0].max_attempts);
    try std.testing.expectEqual(@as(i64, 1), failed[0].tenant_id);

    // tenant / slug 隔离。
    const other_tenant = try event_hub.listOutbox(allocator, &store, 2, "replayapp", "failed", 50, 0);
    defer freeOutboxRows(allocator, other_tenant);
    try std.testing.expectEqual(@as(usize, 0), other_tenant.len);
    const other_slug = try event_hub.listOutbox(allocator, &store, 1, "otherslug", null, 50, 0);
    defer freeOutboxRows(allocator, other_slug);
    try std.testing.expectEqual(@as(usize, 0), other_slug.len);

    const stats_failed = try event_hub.outboxStats(&store, 1, "replayapp");
    try std.testing.expectEqual(@as(i64, 1), stats_failed.failed);
    try std.testing.expectEqual(@as(i64, 1), stats_failed.total);
    try std.testing.expectEqual(@as(i64, 0), stats_failed.pending);

    try std.testing.expectEqual(event_hub.ReplayOutcome.not_found, try event_hub.replayOutbox(&store, 2, "replayapp", oid, 5000));
    try std.testing.expectEqual(event_hub.ReplayOutcome.not_found, try event_hub.replayOutbox(&store, 1, "otherslug", oid, 5000));
    try std.testing.expectEqual(event_hub.ReplayOutcome.replayed, try event_hub.replayOutbox(&store, 1, "replayapp", oid, 5000));
    {
        const row = (try event_hub.getOutboxById(allocator, &store, oid)) orelse return error.TestUnexpectedResult;
        defer row.free(allocator);
        try std.testing.expectEqualStrings("pending", row.status);
        try std.testing.expectEqual(@as(i64, 0), row.attempts);
        try std.testing.expectEqual(@as(i64, 5000), row.available_at);
        try std.testing.expectEqualStrings("", row.claim_owner);
        try std.testing.expectEqual(@as(i64, 0), row.claimed_until);
        try std.testing.expectEqualStrings("", row.last_error);
        try std.testing.expectEqual(@as(i64, 0), row.task_id);
    }
    try std.testing.expectEqual(@as(usize, 1), event_hub.pollOutbox(allocator, &store, &task_svc, 5000));
    {
        const row = (try event_hub.getOutboxById(allocator, &store, oid)) orelse return error.TestUnexpectedResult;
        defer row.free(allocator);
        try std.testing.expectEqualStrings("dispatched", row.status);
        try std.testing.expectEqual(@as(i64, 1), row.attempts);
        try std.testing.expect(row.task_id > 0);
    }
    // dispatched 不能 replay。
    try std.testing.expectEqual(event_hub.ReplayOutcome.not_replayable, try event_hub.replayOutbox(&store, 1, "replayapp", oid, 5000));

    // skipped 也可 replay：subscription.changed 未在 manifest.events 中 → 认领后 skipped。
    const sid = try event_hub.enqueueOutbox(allocator, &store, .{ .subscription_changed = .{
        .tenant_id = 1,
        .slug = "replayapp",
        .plan_code = "month",
        .expires_at = 0,
    } }, 6000);
    try std.testing.expectEqual(@as(usize, 1), event_hub.pollOutbox(allocator, &store, &task_svc, 6000));
    {
        const row = (try event_hub.getOutboxById(allocator, &store, sid)) orelse return error.TestUnexpectedResult;
        defer row.free(allocator);
        try std.testing.expectEqualStrings("skipped", row.status);
    }
    try std.testing.expectEqual(event_hub.ReplayOutcome.replayed, try event_hub.replayOutbox(&store, 1, "replayapp", sid, 6001));
    const stats_pending = try event_hub.outboxStats(&store, 1, "replayapp");
    try std.testing.expectEqual(@as(i64, 1), stats_pending.pending);
    try std.testing.expectEqual(@as(i64, 1), stats_pending.dispatched);
    try std.testing.expectEqual(@as(i64, 2), stats_pending.total);
    try std.testing.expect(event_hub.isOutboxStatus("skipped"));
    try std.testing.expect(!event_hub.isOutboxStatus("bogus"));

    // 最新在前；limit / offset 生效。
    const all = try event_hub.listOutbox(allocator, &store, 1, "replayapp", null, 50, 0);
    defer freeOutboxRows(allocator, all);
    try std.testing.expectEqual(@as(usize, 2), all.len);
    try std.testing.expectEqual(sid, all[0].id);
    try std.testing.expectEqual(oid, all[1].id);
    const limited = try event_hub.listOutbox(allocator, &store, 1, "replayapp", null, 1, 0);
    defer freeOutboxRows(allocator, limited);
    try std.testing.expectEqual(@as(usize, 1), limited.len);
    try std.testing.expectEqual(sid, limited[0].id);
    const offsetted = try event_hub.listOutbox(allocator, &store, 1, "replayapp", null, 1, 1);
    defer freeOutboxRows(allocator, offsetted);
    try std.testing.expectEqual(@as(usize, 1), offsetted.len);
    try std.testing.expectEqual(oid, offsetted[0].id);
}

test "apps: 生命周期事件 —— setStatus 成功后 emit：disabled 落 skipped，enabled 投递" {
    const allocator = std.testing.allocator;
    var env = try openMemory(allocator);
    defer env.deinit();
    var store = apps.persistence.AppsStore.init(allocator, env.client);
    var svc = apps.service.AppsService.init(allocator, std.testing.io, &store);
    var task_store = task.persistence.TaskStore.init(allocator, env.client);
    var task_svc = task.service.TaskService.init(&task_store, std.testing.io, 3);
    svc.task_svc = &task_svc;

    _ = try svc.register(1, .{
        .slug = "lifecycle",
        .name = "Lifecycle",
        .version = "3.1.4",
        .base_url = "http://127.0.0.1:9100",
        .secret = "s3",
        .manifest = "{\"events\":[\"app.enabled\",\"app.disabled\"]}",
    });

    try svc.setStatus(1, "lifecycle", "disabled");
    {
        const rows = try event_hub.listOutbox(allocator, &store, 1, "lifecycle", null, 20, 0);
        defer freeOutboxRows(allocator, rows);
        try std.testing.expectEqual(@as(usize, 1), rows.len);
        try std.testing.expectEqualStrings("app.disabled", rows[0].event);
        // 状态迁移后 app.status=disabled → delivery 的 active 闸门 → skipped（按设计）。
        try std.testing.expectEqualStrings("skipped", rows[0].status);
        try std.testing.expectEqualStrings("{\"slug\":\"lifecycle\",\"version\":\"3.1.4\"}", rows[0].data_json);
    }
    {
        var tasks = try task_store.listTasks(1, 20, "pending");
        defer tasks.free(allocator);
        try std.testing.expectEqual(@as(usize, 0), tasks.items.len);
    }

    try svc.setStatus(1, "lifecycle", "active");
    {
        const rows = try event_hub.listOutbox(allocator, &store, 1, "lifecycle", null, 20, 0);
        defer freeOutboxRows(allocator, rows);
        try std.testing.expectEqual(@as(usize, 2), rows.len);
        try std.testing.expectEqualStrings("app.enabled", rows[0].event);
        try std.testing.expectEqualStrings("dispatched", rows[0].status);
        try std.testing.expectEqual(@as(i64, 1), rows[0].attempts);
        try std.testing.expect(rows[0].task_id > 0);
        try std.testing.expectEqualStrings("app.disabled", rows[1].event);
        try std.testing.expectEqualStrings("skipped", rows[1].status);
    }
    {
        var tasks = try task_store.listTasks(1, 20, "pending");
        defer tasks.free(allocator);
        try std.testing.expectEqual(@as(usize, 1), tasks.items.len);
        try std.testing.expectEqualStrings("apps.event.deliver", tasks.items[0].name);
        try std.testing.expect(std.mem.indexOf(u8, tasks.items[0].payload, "\"event\":\"app.enabled\"") != null);
    }

    // manifest.events 未声明 → 生命周期事件只记 outbox 行，不投递。
    _ = try svc.register(1, .{
        .slug = "nocycle",
        .name = "NoCycle",
        .version = "1.0.0",
        .base_url = "http://127.0.0.1:9100",
        .secret = "s3",
        .manifest = "{}",
    });
    svc.emitHostEvent(event_hub.lifecycleEvent(.enabled, 1, "nocycle", "1.0.0"));
    {
        const rows = try event_hub.listOutbox(allocator, &store, 1, "nocycle", null, 20, 0);
        defer freeOutboxRows(allocator, rows);
        try std.testing.expectEqual(@as(usize, 1), rows.len);
        try std.testing.expectEqualStrings("app.enabled", rows[0].event);
        try std.testing.expectEqualStrings("skipped", rows[0].status);
    }
}
