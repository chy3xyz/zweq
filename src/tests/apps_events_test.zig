//! apps 测试：HostEvent / outbox / outbox admin / 生命周期事件（自 apps_test.zig 拆分，测试正文逐字搬运）。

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
