//! Host event bus — typed events published on zmodu's EventRegistry.
//!
//! 业务代码 bus.publish(HostEvent)；apps 的 delivery listener 匹配
//! manifest.events → 入队 apps.event.deliver 任务；真正的 HTTP hook（HMAC）由
//! task dispatcher 的 worker 执行，bus 回调里不做网络 I/O。
//!
//! 边界（docs/APP_PLATFORM.md §27）：
//! - durable outbox（AppEventOutbox）：emitHostEvent → 先写一行，再就地
//!   claim/投递；进程 crash 后由 dispatcher 上的定时 poller 续投。
//! - 认领用 claim_owner + claimed_until 的 CAS 租约（多实例安全）；
//!   失败按 attempts 指数退避，超过 max_attempts → failed。
//! - 每个 outbox 行的主键 id 就是稳定 event_id：写进 task payload 并作为
//!   X-Zweq-Event-Id / Idempotency-Key 发送，app 端据此做幂等去重。
//! - 事件名与 data_json 与重构前 AppsService.emitEvent 逐字节一致；
//!   task payload 只多了一个 event_id 字段（旧 handler 可忽略）。
//! - 同事务：AppsService 的 4 个事件流（subscribe / startTrial / cancel /
//!   completeOrder）用 zent TxClient 在一个事务里写业务行 + outbox 行
//!   （enqueueOutboxOn(client, ...)），commit 后再 pollOutbox 走快路；
//!   其余调用方仍可 emitHostEvent → bus → deliverHostEvent → deliver。

const std = @import("std");
const zigmodu = @import("zmodu");
const zent = @import("zent");
const manifest_mod = @import("manifest.zig");
const app_service = @import("service.zig");
const task_service = @import("../../task/service.zig");
const crud = zent.crud_helpers;

/// 宿主领域事件（typed 值类型，只带 id / 事实，不带数据库对象或指针）。
pub const HostEvent = union(enum) {
    subscription_changed: SubscriptionChanged,
    subscription_cancelled: SubscriptionCancelled,
    order_paid: OrderPaid,
    app_installed: AppLifecycle,
    app_upgraded: AppLifecycle,
    app_disabled: AppLifecycle,
    app_enabled: AppLifecycle,
};

pub const SubscriptionChanged = struct {
    tenant_id: i64,
    slug: []const u8,
    plan_code: []const u8,
    expires_at: i64,
};

pub const SubscriptionCancelled = struct {
    tenant_id: i64,
    slug: []const u8,
};

pub const OrderPaid = struct {
    tenant_id: i64,
    slug: []const u8,
    order_no: []const u8,
    amount_cents: i64,
    days: i64,
};

/// App 生命周期事件（app.installed / app.upgraded / app.disabled / app.enabled）。
/// 在状态迁移成功之后 emit；version 为空串表示取不到 App 行。
pub const AppLifecycle = struct {
    tenant_id: i64,
    slug: []const u8,
    version: []const u8 = "",
};

pub const AppLifecycleKind = enum { installed, upgraded, disabled, enabled };

/// service 侧按 kind 构造对应的 HostEvent union 值（统一 data_json 形状）。
pub fn lifecycleEvent(kind: AppLifecycleKind, tenant_id: i64, slug_value: []const u8, version: []const u8) HostEvent {
    const e: AppLifecycle = .{ .tenant_id = tenant_id, .slug = slug_value, .version = version };
    return switch (kind) {
        .installed => .{ .app_installed = e },
        .upgraded => .{ .app_upgraded = e },
        .disabled => .{ .app_disabled = e },
        .enabled => .{ .app_enabled = e },
    };
}

/// 线上事件名（manifest.events 中的字符串 / /hooks/{event} 的 {event}）。
pub fn eventName(event: HostEvent) []const u8 {
    return switch (event) {
        .subscription_changed => "subscription.changed",
        .subscription_cancelled => "subscription.cancelled",
        .order_paid => "order.paid",
        .app_installed => "app.installed",
        .app_upgraded => "app.upgraded",
        .app_disabled => "app.disabled",
        .app_enabled => "app.enabled",
    };
}

pub fn tenantId(event: HostEvent) i64 {
    return switch (event) {
        .subscription_changed => |e| e.tenant_id,
        .subscription_cancelled => |e| e.tenant_id,
        .order_paid => |e| e.tenant_id,
        .app_installed => |e| e.tenant_id,
        .app_upgraded => |e| e.tenant_id,
        .app_disabled => |e| e.tenant_id,
        .app_enabled => |e| e.tenant_id,
    };
}

pub fn slug(event: HostEvent) []const u8 {
    return switch (event) {
        .subscription_changed => |e| e.slug,
        .subscription_cancelled => |e| e.slug,
        .order_paid => |e| e.slug,
        .app_installed => |e| e.slug,
        .app_upgraded => |e| e.slug,
        .app_disabled => |e| e.slug,
        .app_enabled => |e| e.slug,
    };
}

fn lifecycleJson(allocator: std.mem.Allocator, e: AppLifecycle) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "{{\"slug\":\"{s}\",\"version\":\"{s}\"}}",
        .{ e.slug, e.version },
    );
}

/// 旧 emitEvent 的 data_json（逐字节一致；旧实现就是 fmt 拼接，这里原样保留，
/// 不做 JSON escape）。调用方负责 allocator.free。
pub fn dataJson(allocator: std.mem.Allocator, event: HostEvent) ![]u8 {
    return switch (event) {
        .subscription_changed => |e| std.fmt.allocPrint(
            allocator,
            "{{\"slug\":\"{s}\",\"plan_code\":\"{s}\",\"expires_at\":{d}}}",
            .{ e.slug, e.plan_code, e.expires_at },
        ),
        .subscription_cancelled => allocator.dupe(u8, "{}"),
        .order_paid => |e| std.fmt.allocPrint(
            allocator,
            "{{\"slug\":\"{s}\",\"order_no\":\"{s}\",\"amount_cents\":{d},\"days\":{d}}}",
            .{ e.slug, e.order_no, e.amount_cents, e.days },
        ),
        .app_installed => |e| lifecycleJson(allocator, e),
        .app_upgraded => |e| lifecycleJson(allocator, e),
        .app_disabled => |e| lifecycleJson(allocator, e),
        .app_enabled => |e| lifecycleJson(allocator, e),
    };
}

// ── Durable outbox（AppEventOutbox）────────────────────────────────────

pub const outbox_max_attempts: i64 = 8;
pub const outbox_claim_lease_seconds: i64 = 60;
const outbox_retry_base_seconds: i64 = 5;
const outbox_retry_max_seconds: i64 = 300;
const outbox_poll_batch: usize = 32;

/// 每个进程内的认领序号，和 store 地址一起拼 owner token（fencing token）。
var outbox_claim_seq = std.atomic.Value(u64).init(0);

/// 第 attempts 次失败后的重试间隔（指数退避，cap 300s）。
pub fn retryDelaySeconds(attempts: i64) i64 {
    const n: i64 = @min(@max(attempts, 1), 16);
    const shift: u6 = @intCast(n - 1);
    return @min(outbox_retry_base_seconds * (@as(i64, 1) << shift), outbox_retry_max_seconds);
}

pub const OutboxRow = struct {
    id: i64,
    status: []const u8,
    event: []const u8,
    tenant_id: i64,
    slug: []const u8,
    data_json: []const u8,
    attempts: i64,
    max_attempts: i64,
    available_at: i64,
    claim_owner: []const u8,
    claimed_until: i64,
    last_error: []const u8,
    task_id: i64,
    created_at: i64,
    updated_at: i64,

    pub fn free(self: OutboxRow, allocator: std.mem.Allocator) void {
        allocator.free(self.status);
        allocator.free(self.event);
        allocator.free(self.slug);
        allocator.free(self.data_json);
        allocator.free(self.claim_owner);
        allocator.free(self.last_error);
    }
};

fn dupOutbox(allocator: std.mem.Allocator, e: anytype) !OutboxRow {
    const status = try allocator.dupe(u8, e.status);
    errdefer allocator.free(status);
    const event = try allocator.dupe(u8, e.event);
    errdefer allocator.free(event);
    const slug_v = try allocator.dupe(u8, e.slug);
    errdefer allocator.free(slug_v);
    const data_json = try allocator.dupe(u8, e.data_json);
    errdefer allocator.free(data_json);
    const claim_owner = try allocator.dupe(u8, e.claim_owner);
    errdefer allocator.free(claim_owner);
    const last_error = try allocator.dupe(u8, e.last_error);
    errdefer allocator.free(last_error);
    return .{
        .id = e.id,
        .status = status,
        .event = event,
        .tenant_id = e.tenant_id,
        .slug = slug_v,
        .data_json = data_json,
        .attempts = e.attempts,
        .max_attempts = e.max_attempts,
        .available_at = e.available_at,
        .claim_owner = claim_owner,
        .claimed_until = e.claimed_until,
        .last_error = last_error,
        .task_id = e.task_id,
        .created_at = e.created_at orelse 0,
        .updated_at = e.updated_at orelse 0,
    };
}

/// 把事件写进 durable outbox（status=pending, available_at=now）。返回行 id。
/// 调用方随后可立即 pollOutbox（低延迟快路），crash 时由定时 poller 接管。
pub fn enqueueOutbox(
    allocator: std.mem.Allocator,
    store: *app_service.AppsStore,
    event: HostEvent,
    now: i64,
) !i64 {
    return enqueueOutboxOn(allocator, store.client, event, now);
}

/// tx 内版本：client 由调用方传入（zent Client 或 TxClient.client），
/// 让 outbox 行与业务写共用同一个事务（commit 一起成功 / rollback 一起消失）。
pub fn enqueueOutboxOn(
    allocator: std.mem.Allocator,
    client: anytype,
    event: HostEvent,
    now: i64,
) !i64 {
    const data = try dataJson(allocator, event);
    defer allocator.free(data);
    var row = try crud.create(client.app_event_outbox, .{
        .event = eventName(event),
        .tenant_id = tenantId(event),
        .slug = slug(event),
        .data_json = data,
        .status = "pending",
        .attempts = 0,
        .max_attempts = outbox_max_attempts,
        .available_at = now,
        .claim_owner = "",
        .claimed_until = 0,
        .last_error = "",
        .task_id = 0,
        .created_at = now,
        .updated_at = now,
    });
    defer client.app_event_outbox.deinitRow(&row);
    return row.id;
}

pub fn getOutboxById(
    allocator: std.mem.Allocator,
    store: *app_service.AppsStore,
    id: i64,
) !?OutboxRow {
    const preds = store.client.app_event_outbox.predicates;
    var e = (try crud.first(store.client.app_event_outbox, .{preds.idEQ(.{ .int = id })})) orelse return null;
    defer store.client.app_event_outbox.deinitRow(&e);
    return try dupOutbox(allocator, e);
}

/// outbox 状态集合（管理端 status 过滤白名单 / stats 的固定维度）。
pub const outbox_statuses = [_][]const u8{ "pending", "claimed", "dispatched", "skipped", "failed" };

pub fn isOutboxStatus(status: []const u8) bool {
    for (outbox_statuses) |st| {
        if (std.mem.eql(u8, st, status)) return true;
    }
    return false;
}

/// 管理端列表：tenant + slug 过滤，status=null 表示全部；id 倒序（最新在前）。
pub fn listOutbox(
    allocator: std.mem.Allocator,
    store: *app_service.AppsStore,
    tenant_id: i64,
    slug_value: []const u8,
    status: ?[]const u8,
    limit: usize,
    offset: usize,
) ![]OutboxRow {
    const client = store.client;
    const preds = client.app_event_outbox.predicates;
    var q = client.app_event_outbox.Query();
    defer q.deinit();
    _ = try q.Where(.{
        preds.tenant_idEQ(.{ .int = tenant_id }),
        preds.slugEQ(.{ .string = slug_value }),
    });
    if (status) |st| {
        _ = try q.Where(.{preds.statusEQ(.{ .string = st })});
    }
    _ = try q.OrderBy(&[_]zent.sql.Order{zent.sql.OrderDesc("id")});
    _ = q.Limit(limit);
    _ = q.Offset(offset);
    var found = try q.All();
    defer client.app_event_outbox.deinitRows(&found);
    var out = try allocator.alloc(OutboxRow, found.items.len);
    var n: usize = 0;
    errdefer {
        for (out[0..n]) |r| r.free(allocator);
        allocator.free(out);
    }
    for (found.items) |e| {
        out[n] = try dupOutbox(allocator, e);
        n += 1;
    }
    return out;
}

/// 列表 total（不随 limit/offset 变化）。
pub fn countOutbox(
    store: *app_service.AppsStore,
    tenant_id: i64,
    slug_value: []const u8,
    status: ?[]const u8,
) !i64 {
    const client = store.client;
    const preds = client.app_event_outbox.predicates;
    var q = client.app_event_outbox.Query();
    defer q.deinit();
    _ = try q.Where(.{
        preds.tenant_idEQ(.{ .int = tenant_id }),
        preds.slugEQ(.{ .string = slug_value }),
    });
    if (status) |st| {
        _ = try q.Where(.{preds.statusEQ(.{ .string = st })});
    }
    return try q.Count();
}

pub const OutboxStats = struct {
    pending: i64 = 0,
    claimed: i64 = 0,
    dispatched: i64 = 0,
    skipped: i64 = 0,
    failed: i64 = 0,
    total: i64 = 0,
};

/// 按状态聚合（tenant + slug 维度）；固定 5 个状态 + total。
pub fn outboxStats(store: *app_service.AppsStore, tenant_id: i64, slug_value: []const u8) !OutboxStats {
    const client = store.client;
    const preds = client.app_event_outbox.predicates;
    var out: OutboxStats = .{};
    inline for (outbox_statuses) |st| {
        var q = client.app_event_outbox.Query();
        defer q.deinit();
        _ = try q.Where(.{
            preds.tenant_idEQ(.{ .int = tenant_id }),
            preds.slugEQ(.{ .string = slug_value }),
            preds.statusEQ(.{ .string = st }),
        });
        const n = try q.Count();
        @field(out, st) = n;
        out.total += n;
    }
    return out;
}

pub const ReplayOutcome = enum { replayed, not_found, not_replayable };

/// 重放一条 failed / skipped 的 outbox 行：重置为 pending（attempts=0、available_at=now、
/// 清空 claim 租约与 last_error / task_id），之后由 pollOutbox 重新认领投递。
/// 行必须属于 tenant + slug，否则 not_found；其它状态 not_replayable。
pub fn replayOutbox(
    store: *app_service.AppsStore,
    tenant_id: i64,
    slug_value: []const u8,
    id: i64,
    now: i64,
) !ReplayOutcome {
    const client = store.client;
    const preds = client.app_event_outbox.predicates;
    var row = (try crud.first(client.app_event_outbox, .{preds.idEQ(.{ .int = id })})) orelse return .not_found;
    defer client.app_event_outbox.deinitRow(&row);
    if (row.tenant_id != tenant_id or !std.mem.eql(u8, row.slug, slug_value)) return .not_found;
    if (!std.mem.eql(u8, row.status, "failed") and !std.mem.eql(u8, row.status, "skipped")) return .not_replayable;
    var affected: usize = 0;
    inline for (.{ "failed", "skipped" }) |from_status| {
        var upd = client.app_event_outbox.Update();
        defer upd.deinit();
        _ = try upd.set("status", .{ .string = "pending" });
        _ = try upd.setFieldValue("attempts", 0);
        _ = try upd.setFieldValue("available_at", now);
        _ = try upd.set("claim_owner", .{ .string = "" });
        _ = try upd.setFieldValue("claimed_until", 0);
        _ = try upd.set("last_error", .{ .string = "" });
        _ = try upd.setFieldValue("task_id", 0);
        _ = try upd.setFieldValue("updated_at", now);
        _ = try upd.Where(.{
            preds.idEQ(.{ .int = id }),
            preds.tenant_idEQ(.{ .int = tenant_id }),
            preds.slugEQ(.{ .string = slug_value }),
            preds.statusEQ(.{ .string = from_status }),
        });
        affected += try upd.Save();
    }
    if (affected == 0) return .not_replayable;
    return .replayed;
}

/// 认领一条到期 pending 行（CAS：UPDATE ... WHERE status='pending' AND
/// available_at<=now；命中 0 行 = 别的实例先抢到）。attempts 在认领时 +1。
pub fn claimNextOutbox(
    allocator: std.mem.Allocator,
    store: *app_service.AppsStore,
    now: i64,
    owner: []const u8,
    lease_seconds: i64,
) !?OutboxRow {
    const client = store.client;
    const preds = client.app_event_outbox.predicates;
    var q = client.app_event_outbox.Query();
    defer q.deinit();
    _ = try q.Where(.{preds.statusEQ(.{ .string = "pending" })});
    _ = try q.Where(.{preds.available_atLTE(.{ .int = now })});
    _ = try q.OrderBy(&[_]zent.sql.Order{zent.sql.OrderAsc("id")});
    _ = q.Limit(1);
    var e = (try q.First()) orelse return null;
    const row_id = e.id;
    const next_attempts = e.attempts + 1;
    client.app_event_outbox.deinitRow(&e);

    var upd = client.app_event_outbox.Update();
    defer upd.deinit();
    _ = try upd.set("status", .{ .string = "claimed" });
    _ = try upd.setFieldValue("attempts", next_attempts);
    _ = try upd.setFieldValue("updated_at", now);
    _ = try upd.set("claim_owner", .{ .string = owner });
    _ = try upd.setFieldValue("claimed_until", now + lease_seconds);
    _ = try upd.Where(.{preds.idEQ(.{ .int = row_id })});
    _ = try upd.Where(.{preds.statusEQ(.{ .string = "pending" })});
    const affected = try upd.Save();
    if (affected == 0) return null;
    return try getOutboxById(allocator, store, row_id);
}

fn markDispatched(store: *app_service.AppsStore, row: OutboxRow, task_id: i64, now: i64) !bool {
    const preds = store.client.app_event_outbox.predicates;
    var upd = store.client.app_event_outbox.Update();
    defer upd.deinit();
    _ = try upd.set("status", .{ .string = "dispatched" });
    _ = try upd.setFieldValue("task_id", task_id);
    _ = try upd.set("claim_owner", .{ .string = "" });
    _ = try upd.setFieldValue("claimed_until", 0);
    _ = try upd.setFieldValue("updated_at", now);
    _ = try upd.Where(.{preds.idEQ(.{ .int = row.id })});
    _ = try upd.Where(.{preds.statusEQ(.{ .string = "claimed" })});
    _ = try upd.Where(.{preds.claim_ownerEQ(.{ .string = row.claim_owner })});
    return (try upd.Save()) > 0;
}

fn markSkipped(store: *app_service.AppsStore, row: OutboxRow, now: i64) !bool {
    const preds = store.client.app_event_outbox.predicates;
    var upd = store.client.app_event_outbox.Update();
    defer upd.deinit();
    _ = try upd.set("status", .{ .string = "skipped" });
    _ = try upd.set("claim_owner", .{ .string = "" });
    _ = try upd.setFieldValue("claimed_until", 0);
    _ = try upd.setFieldValue("updated_at", now);
    _ = try upd.Where(.{preds.idEQ(.{ .int = row.id })});
    _ = try upd.Where(.{preds.statusEQ(.{ .string = "claimed" })});
    _ = try upd.Where(.{preds.claim_ownerEQ(.{ .string = row.claim_owner })});
    return (try upd.Save()) > 0;
}

/// 可重试失败：未超预算 → 回 pending 并按 attempts 指数退避；超限 → failed。
fn markRetryOrFail(store: *app_service.AppsStore, row: OutboxRow, now: i64, err_msg: []const u8) !bool {
    const preds = store.client.app_event_outbox.predicates;
    var upd = store.client.app_event_outbox.Update();
    defer upd.deinit();
    if (row.attempts >= row.max_attempts) {
        _ = try upd.set("status", .{ .string = "failed" });
        _ = try upd.set("last_error", .{ .string = err_msg });
    } else {
        _ = try upd.set("status", .{ .string = "pending" });
        _ = try upd.setFieldValue("available_at", now + retryDelaySeconds(row.attempts));
        _ = try upd.set("last_error", .{ .string = err_msg });
    }
    _ = try upd.set("claim_owner", .{ .string = "" });
    _ = try upd.setFieldValue("claimed_until", 0);
    _ = try upd.setFieldValue("updated_at", now);
    _ = try upd.Where(.{preds.idEQ(.{ .int = row.id })});
    _ = try upd.Where(.{preds.statusEQ(.{ .string = "claimed" })});
    _ = try upd.Where(.{preds.claim_ownerEQ(.{ .string = row.claim_owner })});
    return (try upd.Save()) > 0;
}

/// 回收租约过期的 claimed 行（worker crash）：未超预算 → pending 退避；
/// 超限 → failed。谓词带 claim_owner + claimed_until，防并发回收双写。
pub fn requeueStaleOutbox(store: *app_service.AppsStore, now: i64) !usize {
    const client = store.client;
    const preds = client.app_event_outbox.predicates;
    var q = client.app_event_outbox.Query();
    defer q.deinit();
    _ = try q.Where(.{preds.statusEQ(.{ .string = "claimed" })});
    _ = try q.Where(.{preds.claimed_untilLT(.{ .int = now })});
    var found = try q.All();
    defer client.app_event_outbox.deinitRows(&found);

    var count: usize = 0;
    for (found.items) |e| {
        var upd = client.app_event_outbox.Update();
        defer upd.deinit();
        if (e.attempts >= e.max_attempts) {
            _ = try upd.set("status", .{ .string = "failed" });
            _ = try upd.set("last_error", .{ .string = "lease expired" });
        } else {
            _ = try upd.set("status", .{ .string = "pending" });
            _ = try upd.setFieldValue("available_at", now + retryDelaySeconds(e.attempts));
            _ = try upd.set("last_error", .{ .string = "lease expired" });
        }
        _ = try upd.set("claim_owner", .{ .string = "" });
        _ = try upd.setFieldValue("claimed_until", 0);
        _ = try upd.setFieldValue("updated_at", now);
        _ = try upd.Where(.{preds.idEQ(.{ .int = e.id })});
        _ = try upd.Where(.{preds.statusEQ(.{ .string = "claimed" })});
        _ = try upd.Where(.{preds.claim_ownerEQ(.{ .string = e.claim_owner })});
        _ = try upd.Where(.{preds.claimed_untilEQ(.{ .int = e.claimed_until })});
        if ((try upd.Save()) > 0) count += 1;
    }
    return count;
}

/// 按 manifest.events 匹配并构造 apps.event.deliver 的 payload。
/// 返回 null = 该事件不投递（App 不存在 / 非 active / base_url 空 / 未订阅）。
/// DB 读失败等错误向上抛（调用方据此退避重试）。
fn buildDeliveryPayload(
    allocator: std.mem.Allocator,
    store: *app_service.AppsStore,
    tenant_id: i64,
    app_slug: []const u8,
    event_name: []const u8,
    data_json: []const u8,
    event_id: ?[]const u8,
) !?[]u8 {
    const app_opt = try store.getApp(tenant_id, app_slug);
    const app = app_opt orelse return null;
    defer app.free(store.allocator);
    if (!std.mem.eql(u8, app.status, "active")) return null;
    if (app.base_url.len == 0) return null;
    var parsed = manifest_mod.parse(allocator, app.manifest, app_slug) catch return null;
    defer parsed.deinit();
    var subscribed = false;
    for (parsed.value.events) |e| {
        if (std.mem.eql(u8, e, event_name)) {
            subscribed = true;
            break;
        }
    }
    if (!subscribed) return null;

    const base = std.mem.trimEnd(u8, app.base_url, "/");
    const endpoint = try std.fmt.allocPrint(allocator, "{s}/hooks/{s}", .{ base, event_name });
    defer allocator.free(endpoint);
    if (event_id) |eid| {
        return try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(.{
            .endpoint = endpoint,
            .event = event_name,
            .secret = app.secret,
            .payload = data_json,
            .event_id = eid,
        }, .{})});
    }
    return try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(.{
        .endpoint = endpoint,
        .event = event_name,
        .secret = app.secret,
        .payload = data_json,
    }, .{})});
}

fn dispatchOutboxRow(
    allocator: std.mem.Allocator,
    store: *app_service.AppsStore,
    task_svc: *task_service.TaskService,
    row: OutboxRow,
    now: i64,
) void {
    var eid_buf: [32]u8 = undefined;
    const event_id = std.fmt.bufPrint(&eid_buf, "evt-{d}", .{row.id}) catch return;
    const payload_opt = buildDeliveryPayload(
        allocator,
        store,
        row.tenant_id,
        row.slug,
        row.event,
        row.data_json,
        event_id,
    ) catch |err| { // audit: ignore b11 — 误报：err 已用于 @errorName(err) 日志与 markRetryOrFail
        std.log.warn("[apps] outbox #{d} 读取投递目标失败: {s}", .{ row.id, @errorName(err) });
        _ = markRetryOrFail(store, row, now, @errorName(err)) catch {}; // audit: ignore b10 — 退避标记写入失败时该行留待租约过期后回收重试
        return;
    };
    const payload = payload_opt orelse {
        _ = markSkipped(store, row, now) catch |err| {
            std.log.warn("[apps] outbox #{d} markSkipped 失败: {s}", .{ row.id, @errorName(err) });
        };
        return;
    };
    defer allocator.free(payload);
    const task_id = task_svc.enqueueNow("apps.event.deliver", payload, row.tenant_id) catch |err| { // audit: ignore b11 — 误报：err 已用于 @errorName(err) 日志与 markRetryOrFail
        std.log.warn("[apps] outbox #{d} 入队失败，退避重试: {s}", .{ row.id, @errorName(err) });
        _ = markRetryOrFail(store, row, now, @errorName(err)) catch {}; // audit: ignore b10 — 退避标记写入失败时该行留待租约过期后回收重试
        return;
    };
    const ok = markDispatched(store, row, task_id, now) catch |err| {
        // task 已入队但 outbox 行未标 dispatched：租约到期后会再入队一次，
        // event_id 不变（app 端幂等去重）。
        std.log.warn("[apps] outbox #{d} markDispatched 失败(task={d}): {s}", .{ row.id, task_id, @errorName(err) });
        return;
    };
    if (!ok) {
        std.log.warn("[apps] outbox #{d} claim 过期被接管，task={d} 可能重复(同 event_id)", .{ row.id, task_id });
    }
}

/// 处理到期的 outbox 行：先回收过期租约，再 claim 循环（最多 32 条）。
/// 幂等：已 dispatched/skipped/failed 的行不会再被认领。多实例并发安全：
/// 每行靠 CAS 认领 + 租约，只有一个实例拿得到。
pub fn pollOutbox(
    allocator: std.mem.Allocator,
    store: *app_service.AppsStore,
    task_svc: *task_service.TaskService,
    now: i64,
) usize {
    _ = requeueStaleOutbox(store, now) catch |err| blk: {
        std.log.warn("[apps] outbox 回收过期租约失败: {s}", .{@errorName(err)});
        break :blk @as(usize, 0);
    };
    var processed: usize = 0;
    while (processed < outbox_poll_batch) {
        var owner_buf: [96]u8 = undefined;
        const seq = outbox_claim_seq.fetchAdd(1, .monotonic);
        const owner = std.fmt.bufPrint(&owner_buf, "outbox-{x}-{x}-{d}", .{
            @intFromPtr(store), @intFromPtr(&outbox_claim_seq), seq,
        }) catch "outbox";
        const row = (claimNextOutbox(allocator, store, now, owner, outbox_claim_lease_seconds) catch |err| {
            std.log.warn("[apps] outbox claim 失败: {s}", .{@errorName(err)});
            break;
        }) orelse break;
        defer row.free(allocator);
        dispatchOutboxRow(allocator, store, task_svc, row, now);
        processed += 1;
    }
    return processed;
}

/// 删除已终结（dispatched/skipped/failed）且早于 before（updated_at）的行。
/// 保留期由调用方决定（main 的清理 job 每小时删 7 天前）。
pub fn purgeTerminalOutbox(store: *app_service.AppsStore, before: i64) !usize {
    const preds = store.client.app_event_outbox.predicates;
    var total: usize = 0;
    inline for (.{ "dispatched", "skipped", "failed" }) |status| {
        total += try crud.delete(store.client.app_event_outbox, .{
            preds.statusEQ(.{ .string = status }),
            preds.updated_atLT(.{ .int = before }),
        });
    }
    return total;
}

/// 旧同步投递路径（outbox 写入失败时的降级）：只做 manifest 匹配 + task
/// enqueue，payload 与旧版逐字节一致（无 event_id）。最好努力，不保证持久。
fn deliverLegacy(
    allocator: std.mem.Allocator,
    store: *app_service.AppsStore,
    task_svc: *task_service.TaskService,
    event: HostEvent,
) void {
    const data = dataJson(allocator, event) catch return;
    defer allocator.free(data);
    const payload_opt = buildDeliveryPayload(
        allocator,
        store,
        tenantId(event),
        slug(event),
        eventName(event),
        data,
        null,
    ) catch return;
    const payload = payload_opt orelse return;
    defer allocator.free(payload);
    _ = task_svc.enqueueNow("apps.event.deliver", payload, tenantId(event)) catch |err| {
        std.log.warn("[apps] event 投递任务入队失败 slug={s} event={s} err={s}", .{ slug(event), eventName(event), @errorName(err) });
    };
}

/// 既有投递入口（从 AppsService.emitEvent 抽出）：先写 durable outbox 行，
/// 再立即 poll（低延迟快路，保持既有「subscribe 后 task 立刻可查」的语义）。
pub fn deliver(
    allocator: std.mem.Allocator,
    store: *app_service.AppsStore,
    task_svc: ?*task_service.TaskService,
    event: HostEvent,
    now: i64,
) void {
    const ts = task_svc orelse return;
    _ = enqueueOutbox(allocator, store, event, now) catch |err| {
        std.log.warn("[apps] outbox 写入失败，降级为旧同步投递 slug={s} event={s} err={s}", .{
            slug(event), eventName(event), @errorName(err),
        });
        deliverLegacy(allocator, store, ts, event);
        return;
    };
    _ = pollOutbox(allocator, store, ts, now);
}

/// zmodu ThreadSafeEventBus(HostEvent) 的订阅者。listener 签名是
/// fn(HostEvent) void（没有 context 参数），所以按 Service 类型存一个静态槽，
/// 与 main.zig 的 OrderPaidCtx 同款写法；宿主进程只有一个 AppsService。
pub fn DeliveryListener(comptime Service: type) type {
    return struct {
        var service: ?*Service = null;

        pub fn bind(svc: *Service) void {
            service = svc;
        }

        pub fn unbind() void {
            service = null;
        }

        pub fn onEvent(event: HostEvent) void {
            const svc = service orelse return;
            svc.deliverHostEvent(event);
        }
    };
}

/// 取得 zmodu 的 HostEvent typed bus（`app.eventBus(HostEvent)`）。
/// 放在模块内（而非 main.zig）：zmodu verify 的事件声明检查按「含 `eventBus(...)` 的文件 →
/// 所属模块」归属 publishes/listens，这样 `app_platform` 的 `.publishes` / `.listens` 契约
/// 才真正被扫描（此前站点在 composition root，声明无法被校验）。
pub fn acquireBus(app: anytype) !*zigmodu.ThreadSafeEventBus(HostEvent) {
    // 传 `&app`（Application 需可变指针：eventBus 会登记/返回 registry 里的 bus）。
    return app.eventBus(HostEvent);
}

/// 在 app.start() 之后调用：绑定 Service 并订阅共享的 HostEvent bus。
pub fn attach(comptime Service: type, bus: *zigmodu.ThreadSafeEventBus(HostEvent), service: *Service) !void {
    const Listener = DeliveryListener(Service);
    Listener.bind(service);
    try bus.subscribe(Listener.onEvent);
}

/// 停机时调用：清掉绑定，避免 bus 销毁后再被回调。
pub fn detach(comptime Service: type) void {
    DeliveryListener(Service).unbind();
}
