//! wiring/scheduled.zig — 后台 housekeeping 定时任务的装配。
//!
//! `main.zig` 原先内联的 6 个 scheduled job（context 结构、回调、`scheduled_jobs`
//! 数组、init 顺序）原样搬到这里。job 的 ctx 指向 `State` 内的字段，因此 `State`
//! 必须留在 `main()` 的栈帧里（不要按值拷贝 / 移动）——与拆分前完全一致。
//!
//! job 名称、间隔、`lock_ttl_seconds`、数组顺序均与拆分前逐字一致。

const std = @import("std");
const zigmodu = @import("zmodu");
const scheduled = @import("../scheduled.zig");
const user = @import("../modules/user/root.zig");
const notify = @import("../modules/notify/root.zig");
const audit = @import("../modules/audit/root.zig");
const app_platform = @import("../modules/app_platform/root.zig");
const app_runtime = @import("../modules/app_runtime/root.zig");

/// Shared state for scheduled housekeeping jobs (single background thread —
/// zent's SQLite driver is a single connection).
pub const CleanupCtx = struct {
    io: std.Io,
    user_store: *user.persistence.UserStore,
    notify_store: *notify.persistence.NotificationStore,
    audit_store: *audit.persistence.AuditStore,
    password_token_max_age: i64,
    verification_token_max_age: i64,
    notification_max_age: i64,
    audit_retention_seconds: i64,
};

/// App sidecar 托管的领导选举：cron_locks 租约 `apps.supervisor` 只让一个实例跑
/// supervisor 自动拉起（多实例部署时避免同一 sidecar 被起两次）。
pub const AppsSupervisorCtx = struct {
    svc: *app_platform.service.AppsService,
    sup: *app_runtime.supervisor.Supervisor,
    tenant_id: i64,
};

/// App 宿主事件 durable outbox 的 poller（dispatcher 的 scheduled job）。
/// 多实例安全：outbox 行的 claim 是 CAS 租约（claim_owner + claimed_until），
/// 定时 job 本身还有 cron_locks 领导锁（短 TTL 30s，crash 后快速易主）。
pub const EventOutboxCtx = struct { svc: *app_platform.service.AppsService };

fn jobAppsEventOutbox(ctx: ?*anyopaque) void {
    const c: *EventOutboxCtx = @ptrCast(@alignCast(ctx orelse return));
    c.svc.pollEventOutbox();
}

fn jobAppsEventOutboxPrune(ctx: ?*anyopaque) void {
    const c: *EventOutboxCtx = @ptrCast(@alignCast(ctx orelse return));
    const now = zigmodu.time.wallClockSeconds(c.svc.io);
    _ = c.svc.purgeEventOutbox(now - 7 * 24 * 3600);
}

fn jobAppsSupervisor(ctx: ?*anyopaque) void {
    const c: *AppsSupervisorCtx = @ptrCast(@alignCast(ctx orelse return));
    const rows = c.svc.list(c.tenant_id) catch |err| {
        std.log.warn("[apps] supervisor tick: 列 App 失败 {s}", .{@errorName(err)});
        return;
    };
    defer {
        for (rows) |r| r.free(c.svc.allocator);
        c.svc.allocator.free(rows);
    }
    for (rows) |r| {
        if (!std.mem.eql(u8, r.status, "active")) continue;
        c.sup.autoStart(r.slug, r.manifest, r.base_url, r.tenant_id, r.secret) catch |err| switch (err) {
            error.NoServerCmd => {},
            error.InvalidManifest => {},
            error.ShuttingDown => {},
            else => std.log.warn("[apps] sidecar 自动拉起失败 slug={s} err={s}", .{ r.slug, @errorName(err) }),
        };
    }
}

fn jobTokensCleanup(ctx: ?*anyopaque) void {
    const c: *CleanupCtx = @ptrCast(@alignCast(ctx orelse return));
    const now = zigmodu.time.wallClockSeconds(c.io);
    _ = c.user_store.purgeExpiredPasswordTokens(now, c.password_token_max_age) catch |err| {
        std.log.err("[cleanup] tokens.cleanup 清理过期密码重置令牌失败: {s}", .{@errorName(err)});
    };
    _ = c.user_store.purgeExpiredEmailVerifications(now, c.verification_token_max_age) catch |err| {
        std.log.err("[cleanup] tokens.cleanup 清理过期邮箱验证令牌失败: {s}", .{@errorName(err)});
    };
}

fn jobNotifyPrune(ctx: ?*anyopaque) void {
    const c: *CleanupCtx = @ptrCast(@alignCast(ctx orelse return));
    const now = zigmodu.time.wallClockSeconds(c.io);
    _ = c.notify_store.purgeOlderThan(now, c.notification_max_age) catch |err| {
        std.log.err("[cleanup] notify.prune 清理过期通知失败: {s}", .{@errorName(err)});
    };
}

fn jobAuditPrune(ctx: ?*anyopaque) void {
    const c: *CleanupCtx = @ptrCast(@alignCast(ctx orelse return));
    const now = zigmodu.time.wallClockSeconds(c.io);
    _ = c.audit_store.purgeOlderThan(now, c.audit_retention_seconds) catch |err| {
        std.log.err("[cleanup] audit.prune 清理过期审计日志失败: {s}", .{@errorName(err)});
    };
}

pub const Args = struct {
    io: std.Io,
    tenant_id: i64,
    user_store: *user.persistence.UserStore,
    notify_store: *notify.persistence.NotificationStore,
    audit_store: *audit.persistence.AuditStore,
    password_token_max_age: i64,
    verification_token_max_age: i64,
    audit_retention_days: i64,
    apps_svc: *app_platform.service.AppsService,
    apps_supervisor: *app_runtime.supervisor.Supervisor,
};

/// `State` lives in `main()`'s frame; `init` fills the ctx structs first and then
/// points each `scheduled_jobs` entry at them (same order as the old inline array).
pub const State = struct {
    cleanup: CleanupCtx = undefined,
    apps_supervisor: AppsSupervisorCtx = undefined,
    event_outbox: EventOutboxCtx = undefined,
    jobs: [6]scheduled.ScheduledJob = undefined,

    pub fn init(self: *State, args: Args) void {
        self.cleanup = .{
            .io = args.io,
            .user_store = args.user_store,
            .notify_store = args.notify_store,
            .audit_store = args.audit_store,
            .password_token_max_age = args.password_token_max_age,
            .verification_token_max_age = args.verification_token_max_age,
            .notification_max_age = 30 * 24 * 3600,
            .audit_retention_seconds = args.audit_retention_days * 24 * 3600,
        };
        self.apps_supervisor = .{
            .svc = args.apps_svc,
            .sup = args.apps_supervisor,
            .tenant_id = args.tenant_id,
        };
        self.event_outbox = .{ .svc = args.apps_svc };
        self.jobs = .{
            .{
                .name = "tokens.cleanup",
                .interval_seconds = 3600,
                .run = jobTokensCleanup,
                .ctx = &self.cleanup,
            },
            .{
                .name = "notify.prune",
                .interval_seconds = 24 * 3600,
                .run = jobNotifyPrune,
                .ctx = &self.cleanup,
            },
            .{
                .name = "audit.prune",
                .interval_seconds = 24 * 3600,
                .run = jobAuditPrune,
                .ctx = &self.cleanup,
            },
            .{
                // 多实例领导选举：cron_locks 租约只让一个实例跑这个 job（见 jobAppsSupervisor）。
                .name = "apps.supervisor",
                .interval_seconds = 30,
                .run = jobAppsSupervisor,
                .ctx = &self.apps_supervisor,
            },
            .{
                // durable outbox poller：每秒认领到期行 → 匹配 manifest → 入队
                // apps.event.deliver。行级 CAS lease 保证多实例只投一次。
                .name = "apps.event_outbox",
                .interval_seconds = 1,
                .lock_ttl_seconds = 30,
                .run = jobAppsEventOutbox,
                .ctx = &self.event_outbox,
            },
            .{
                // 已终结（dispatched/skipped/failed）的 outbox 行保留 7 天。
                .name = "apps.event_outbox_prune",
                .interval_seconds = 3600,
                .run = jobAppsEventOutboxPrune,
                .ctx = &self.event_outbox,
            },
        };
    }
};
