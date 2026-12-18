//! Host event bus — typed events published on zmodu's EventRegistry.
//!
//! 业务代码 bus.publish(HostEvent)；apps 的 delivery listener 同步匹配
//! manifest.events → 入队 apps.event.deliver 任务；真正的 HTTP hook（HMAC）由
//! task dispatcher 的 worker 执行，bus 回调里不做网络 I/O。
//!
//! 边界（docs/APP_PLATFORM.md §27）：
//! - 进程内、同步、无持久化：publish 返回时 listener 已执行完，crash 会丢事件；
//! - durable outbox（zmodu.outbox，同事务写行 + poller 重试 / 多实例 lease）尚未接入；
//! - 事件名与 data_json 与重构前 AppsService.emitEvent 逐字节一致。

const std = @import("std");
const zigmodu = @import("zmodu");
const manifest_mod = @import("manifest.zig");
const persist = @import("persistence.zig");
const task_service = @import("../task/service.zig");

/// 宿主领域事件（typed 值类型，只带 id / 事实，不带数据库对象或指针）。
pub const HostEvent = union(enum) {
    subscription_changed: SubscriptionChanged,
    subscription_cancelled: SubscriptionCancelled,
    order_paid: OrderPaid,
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

/// 线上事件名（manifest.events 中的字符串 / /hooks/{event} 的 {event}）。
pub fn eventName(event: HostEvent) []const u8 {
    return switch (event) {
        .subscription_changed => "subscription.changed",
        .subscription_cancelled => "subscription.cancelled",
        .order_paid => "order.paid",
    };
}

pub fn tenantId(event: HostEvent) i64 {
    return switch (event) {
        .subscription_changed => |e| e.tenant_id,
        .subscription_cancelled => |e| e.tenant_id,
        .order_paid => |e| e.tenant_id,
    };
}

pub fn slug(event: HostEvent) []const u8 {
    return switch (event) {
        .subscription_changed => |e| e.slug,
        .subscription_cancelled => |e| e.slug,
        .order_paid => |e| e.slug,
    };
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
    };
}

/// 既有投递路径（从 AppsService.emitEvent 抽出）：只对 status=active、
/// base_url 非空、且 manifest.events 声明了该事件的 App 入队
/// apps.event.deliver，payload 与旧格式完全一致：
/// {"endpoint":...,"event":...,"secret":...,"payload":"<dataJson>"}。
/// 只做 manifest 匹配 + task enqueue，不做 HTTP。
pub fn deliver(
    allocator: std.mem.Allocator,
    store: *persist.AppsStore,
    task_svc: ?*task_service.TaskService,
    event: HostEvent,
) void {
    const ts = task_svc orelse return;
    const tenant_id = tenantId(event);
    const app_slug = slug(event);
    const name = eventName(event);
    const app_opt = store.getApp(tenant_id, app_slug) catch return;
    const app = app_opt orelse return;
    defer app.free(allocator);
    if (!std.mem.eql(u8, app.status, "active")) return;
    if (app.base_url.len == 0) return;
    var parsed = manifest_mod.parse(allocator, app.manifest, app_slug) catch return;
    defer parsed.deinit();
    var subscribed = false;
    for (parsed.value.events) |e| {
        if (std.mem.eql(u8, e, name)) {
            subscribed = true;
            break;
        }
    }
    if (!subscribed) return;

    const base = std.mem.trimEnd(u8, app.base_url, "/");
    const endpoint = std.fmt.allocPrint(allocator, "{s}/hooks/{s}", .{ base, name }) catch return;
    defer allocator.free(endpoint);
    const data = dataJson(allocator, event) catch return;
    defer allocator.free(data);
    const payload = std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(.{
        .endpoint = endpoint,
        .event = name,
        .secret = app.secret,
        .payload = data,
    }, .{})}) catch return;
    defer allocator.free(payload);
    _ = ts.enqueueNow("apps.event.deliver", payload, tenant_id) catch |err| {
        std.log.warn("[apps] event 投递任务入队失败 slug={s} event={s} err={s}", .{ app_slug, name, @errorName(err) });
    };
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
