//! App service — 注册表 + 套餐 + 订阅 + 凭证（记账）。

const std = @import("std");
const zigmodu = @import("zmodu");
const zent = @import("zent");
const persist = @import("persistence.zig");
const manifest_mod = @import("manifest.zig");
const builtin = @import("builtin.zig");
const db_mod = @import("../../../db.zig");
const schema = @import("../../../schema.zig");
const task_service = @import("../../task/service.zig");
const installer = @import("installer.zig");
const event_hub = @import("event_hub.zig");

pub const AppsStore = persist.AppsStore; // 公开类型别名：同模块 event_hub/installer 以它作 store 参数（不再直接 import persistence.zig）
pub const AppRow = persist.AppRow;
pub const AppPlanRow = persist.AppPlanRow;
pub const AppSubscriptionRow = persist.AppSubscriptionRow;
pub const AppReceiptRow = persist.AppReceiptRow;
pub const AppConfigRow = persist.AppConfigRow;
pub const AppOrderRow = persist.AppOrderRow;
pub const HostEvent = event_hub.HostEvent;
pub const HostEventBus = zigmodu.ThreadSafeEventBus(HostEvent);

// 跨模块公开面（Module.public → kernel/service.zig）：app_runtime 经本文件使用
// manifest 解析与 outbox，不再直接 import kernel/manifest.zig / kernel/event_hub.zig。
pub const Manifest = manifest_mod.Manifest;
pub const ManifestError = manifest_mod.ManifestError;
pub const Setting = manifest_mod.Setting;
pub const parse = manifest_mod.parse;
pub const validate = manifest_mod.validate;
pub const OutboxRow = event_hub.OutboxRow;
pub const OutboxStats = event_hub.OutboxStats;
pub const ReplayOutcome = event_hub.ReplayOutcome;
pub const isOutboxStatus = event_hub.isOutboxStatus;
pub const listOutbox = event_hub.listOutbox;
pub const countOutbox = event_hub.countOutbox;
pub const outboxStats = event_hub.outboxStats;
pub const replayOutbox = event_hub.replayOutbox;

pub const AppsError = error{
    InvalidSlug,
    InvalidName,
    InvalidPlan,
    InvalidManifest,
    InvalidSetting,
    OrderExpired,
    NotFound,
    AlreadySubscribed,
    NoTrial,
    Unexpected,
    ServiceUnavailable,
    Conflict,
    InvalidRequest,
};

/// builtin App 的 module 启停统一到 module 服务的 module 表（key = host_module）。
/// zmodu 依赖图里 module → apps 已有边，apps 不能静态 import module service（会成环），
/// 故用函数表注入（同 bridge 的 anytype setter 思路）。
pub const ModuleStateOps = struct {
    ctx: *anyopaque,
    isEnabledFn: *const fn (ctx: *anyopaque, tenant_id: i64, module: []const u8) anyerror!bool,
    setEnabledFn: *const fn (ctx: *anyopaque, tenant_id: i64, module: []const u8, enabled: bool) anyerror!void,
};

var g_module_state_ops: ?ModuleStateOps = null;

pub fn setModuleStateOps(ops: ModuleStateOps) void {
    g_module_state_ops = ops;
}

/// manifest module 名（content）→ 宿主 RouteMeta.module（shop.content）。
fn hostModuleForBuiltin(app: builtin.BuiltinApp, manifest_module: []const u8) ?[]const u8 {
    for (app.modules) |m| {
        if (std.mem.eql(u8, m.name, manifest_module)) return m.host_module;
    }
    return null;
}

pub const RegisterInput = struct {
    slug: []const u8,
    name: []const u8,
    version: []const u8 = "1.0.0",
    description: []const u8 = "",
    base_url: []const u8 = "",
    secret: []const u8 = "",
    trial_days: i64 = 0,
    manifest: []const u8 = "{}",
};

pub const SubscribeResult = struct {
    subscription: AppSubscriptionRow,
    receipt: AppReceiptRow,
};

/// 订阅是否仍在有效期（status == active 且 (永久 或 未过期)）。
pub fn subscriptionValid(sub: AppSubscriptionRow, now: i64) bool {
    if (!std.mem.eql(u8, sub.status, "active")) return false;
    return sub.expires_at == 0 or sub.expires_at > now;
}

pub const AppsService = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    store: *persist.AppsStore,
    /// 任务队列（可选）：manifest.events 声明的宿主事件经它异步投递（apps.event.deliver）。
    task_svc: ?*task_service.TaskService = null,
    /// 宿主事件 bus（zmodu.EventRegistry 的 ThreadSafeEventBus(HostEvent)）。
    /// null（单测 / 未接线）时 emitHostEvent 仍直走同一投递路径，保持旧行为。
    event_bus: ?*HostEventBus = null,
    /// 包安装根目录（zip 解压到 <install_dir>/<slug>/，默认 data/apps）。
    install_dir: []const u8 = "data/apps",
    /// App 私有 SQLite 数据目录（<data_dir>/<slug>.db；默认 <install_dir>/.data）。
    data_dir: []const u8 = "",

    pub fn init(allocator: std.mem.Allocator, io: std.Io, store: *persist.AppsStore) AppsService {
        return .{ .allocator = allocator, .io = io, .store = store };
    }

    fn now(self: *AppsService) i64 {
        return zigmodu.time.wallClockSeconds(self.io);
    }

    fn validSlug(slug: []const u8) bool {
        return @import("package.zig").isValidSlug(slug);
    }

    pub fn list(self: *AppsService, tenant_id: i64) ![]AppRow {
        return self.store.listApps(tenant_id) catch |e| db_mod.toServiceError(e);
    }

    pub fn listPaged(self: *AppsService, tenant_id: i64, page: usize, page_size: usize) !persist.AppsStore.AppPage {
        return self.store.listAppsPaged(tenant_id, page, page_size) catch |e| db_mod.toServiceError(e);
    }

    pub fn get(self: *AppsService, tenant_id: i64, slug: []const u8) !?AppRow {
        return self.store.getApp(tenant_id, slug) catch |e| db_mod.toServiceError(e);
    }

    pub fn register(self: *AppsService, tenant_id: i64, in: RegisterInput) AppsError!i64 {
        if (!validSlug(in.slug)) return error.InvalidSlug;
        if (std.mem.trim(u8, in.name, " \t").len == 0) return error.InvalidName;
        // manifest 结构校验（类型化解析）：坏 manifest 在注册时就拒，别等到渲染菜单才炸。
        var parsed = manifest_mod.parse(self.allocator, in.manifest, in.slug) catch |e| switch (e) {
            error.InvalidManifest => return error.InvalidManifest,
            error.OutOfMemory => return error.Unexpected,
        };
        defer parsed.deinit();
        return self.store.upsertApp(
            tenant_id,
            in.slug,
            in.name,
            in.version,
            in.description,
            in.base_url,
            in.secret,
            in.trial_days,
            in.manifest,
            self.now(),
        ) catch |e| toAppsError(e);
    }

    /// 升级已安装的 App（新 zip → 目录切换 → 只跑新增迁移 → 更新 App 行）。
    pub fn upgradePackage(self: *AppsService, tenant_id: i64, slug: []const u8, zip_bytes: []const u8, force: bool) !installer.Outcome {
        const out = try installer.upgrade(self.allocator, self.io, self.store, tenant_id, self.install_dir, self.data_dir, slug, zip_bytes, self.now(), force);
        self.emitAppLifecycle(tenant_id, out.slug, .upgraded);
        return out;
    }

    /// 从 zip 包安装 App（解压 → 迁移 → install_state 状态机）。
    pub fn installPackage(self: *AppsService, tenant_id: i64, zip_bytes: []const u8) !installer.Outcome {
        const out = try installer.install(self.allocator, self.io, self.store, tenant_id, self.install_dir, self.data_dir, zip_bytes, self.now());
        self.emitAppLifecycle(tenant_id, out.slug, .installed);
        return out;
    }

    pub fn setStatus(self: *AppsService, tenant_id: i64, slug: []const u8, status: []const u8) AppsError!void {
        if (!std.mem.eql(u8, status, "active") and !std.mem.eql(u8, status, "disabled")) return error.InvalidPlan;
        const n = self.store.setAppStatus(tenant_id, slug, status, self.now()) catch |e| return toAppsError(e);
        if (n == 0) return error.NotFound;
        self.emitAppLifecycle(tenant_id, slug, if (std.mem.eql(u8, status, "active")) .enabled else .disabled);
    }

    pub fn remove(self: *AppsService, tenant_id: i64, slug: []const u8) AppsError!void {
        self.store.deleteApp(tenant_id, slug) catch |e| return toAppsError(e);
        // 连带清除从属数据（避免删 App 后订阅/凭证/配置/订单成孤儿）。
        self.store.purgeAppData(tenant_id, slug) catch |e| return toAppsError(e);
        // 同时删掉包安装目录 <install_dir>/<slug>/（仅合法 slug，防路径穿越）。
        if (self.install_dir.len > 0 and @import("package.zig").isValidSlug(slug)) {
            const dir = std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ self.install_dir, slug }) catch return;
            defer self.allocator.free(dir);
            std.Io.Dir.cwd().deleteTree(self.io, dir) catch |err| {
                std.log.warn("[apps] 删除安装目录失败 slug={s} err={s}", .{ slug, @errorName(err) });
            };
        }
        // 删 App 同时删它的私有数据面（<data_dir>/<slug>.db + WAL 附属文件）。
        if (self.data_dir.len > 0 and @import("package.zig").isValidSlug(slug)) {
            const db_path = std.fmt.allocPrint(self.allocator, "{s}/{s}.db", .{ self.data_dir, slug }) catch return;
            defer self.allocator.free(db_path);
            std.Io.Dir.cwd().deleteFile(self.io, db_path) catch {}; // audit: ignore b10 — 删除 App 时清理私有数据文件是 best-effort（文件可能不存在）
            const wal_path = std.fmt.allocPrint(self.allocator, "{s}-wal", .{db_path}) catch null;
            if (wal_path) |wp| {
                defer self.allocator.free(wp);
                std.Io.Dir.cwd().deleteFile(self.io, wp) catch {}; // audit: ignore b10 — 删除 App 时清理 WAL 附属文件是 best-effort（文件可能不存在）
            }
            const shm_path = std.fmt.allocPrint(self.allocator, "{s}-shm", .{db_path}) catch null;
            if (shm_path) |sp| {
                defer self.allocator.free(sp);
                std.Io.Dir.cwd().deleteFile(self.io, sp) catch {}; // audit: ignore b10 — 删除 App 时清理 SHM 附属文件是 best-effort（文件可能不存在）
            }
        }
    }

    pub fn getPlan(self: *AppsService, tenant_id: i64, slug: []const u8, code: []const u8) !?AppPlanRow {
        return self.store.getPlan(tenant_id, slug, code) catch |e| db_mod.toServiceError(e);
    }

    /// 设置套餐包含的 module（逗号分隔；"" = 全部）。
    pub fn setPlanModules(self: *AppsService, tenant_id: i64, slug: []const u8, code: []const u8, modules: []const u8) !void {
        return self.store.setPlanModules(tenant_id, slug, code, modules, self.now()) catch |e| toAppsError(e);
    }

    pub fn listPlans(self: *AppsService, tenant_id: i64, slug: []const u8) ![]AppPlanRow {
        return self.store.listPlans(tenant_id, slug) catch |e| db_mod.toServiceError(e);
    }

    pub fn upsertPlan(self: *AppsService, tenant_id: i64, slug: []const u8, code: []const u8, title: []const u8, price_cents: i64, days: i64) AppsError!i64 {
        if (std.mem.trim(u8, code, " \t").len == 0) return error.InvalidPlan;
        if (price_cents < 0 or days < 0) return error.InvalidPlan; // days == 0 → 永久（免费默认 plan）
        return self.store.upsertPlan(tenant_id, slug, code, title, price_cents, days, self.now()) catch |e| toAppsError(e);
    }

    pub fn getSubscription(self: *AppsService, tenant_id: i64, slug: []const u8) !?AppSubscriptionRow {
        return self.store.getSubscription(tenant_id, slug) catch |e| db_mod.toServiceError(e);
    }

    pub fn isActive(self: *AppsService, tenant_id: i64, slug: []const u8) !bool {
        const sub_opt = try self.getSubscription(tenant_id, slug);
        const sub = sub_opt orelse return false;
        defer sub.free(self.allocator);
        return subscriptionValid(sub, self.now());
    }

    /// 宿主事件（typed）发布入口：接上 zmodu bus 时走 bus.publish（listener 同步
    /// 匹配 manifest.events → 入队 apps.event.deliver）；未接线时直接走同一条
    /// 投递路径（单测 / 独立调用保持旧行为）。入队失败只记日志，不影响主流程。
    /// 4 个事务事件流（subscribe / startTrial / cancel / completeOrder）不经这里：
    /// 它们在业务 tx 内直接写 outbox 行，避免 listener 再写一条重复的。
    pub fn emitHostEvent(self: *AppsService, event: HostEvent) void {
        if (self.event_bus) |bus| {
            bus.publish(event);
        } else {
            self.deliverHostEvent(event);
        }
    }

    /// 生命周期事件（app.installed / app.upgraded / app.disabled / app.enabled）：
    /// 在状态迁移成功后调用，读 App 行拿 version（读不到用空串）→ emitHostEvent →
    /// bus → outbox。manifest.events 未声明该事件时 outbox 行会落在 skipped（可见）。
    /// 注意：app.disabled 的行在 status=disabled 之后 emit，delivery 的 active 闸门
    /// 会把它标成 skipped（sidecar 已被停用，不投递；仍可在 outbox 管理列表看到）。
    fn emitAppLifecycle(self: *AppsService, tenant_id: i64, slug_value: []const u8, kind: event_hub.AppLifecycleKind) void {
        if (self.store.getApp(tenant_id, slug_value) catch null) |row| {
            defer row.free(self.allocator);
            self.emitHostEvent(event_hub.lifecycleEvent(kind, tenant_id, slug_value, row.version));
            return;
        }
        self.emitHostEvent(event_hub.lifecycleEvent(kind, tenant_id, slug_value, ""));
    }

    /// bus 订阅者回调入口：写 durable outbox（同一次调用内立即 poll 投递），
    /// 只做 manifest 匹配 + task 入队，不做 blocking HTTP。
    pub fn deliverHostEvent(self: *AppsService, event: HostEvent) void {
        event_hub.deliver(self.allocator, self.store, self.task_svc, event, self.now());
    }

    /// 定时 poller 入口（main 的 dispatcher scheduled job 每秒调用）：回收过期
    /// 租约 → claim → manifest 匹配 → 入队 apps.event.deliver。多实例安全：
    /// outbox 行 claim 是 CAS 租约，任一实例都可调用。
    pub fn pollEventOutbox(self: *AppsService) void {
        const ts = self.task_svc orelse return;
        _ = event_hub.pollOutbox(self.allocator, self.store, ts, self.now());
    }

    /// 清掉已终结（dispatched/skipped/failed）且早于 before 的 outbox 行。
    pub fn purgeEventOutbox(self: *AppsService, before: i64) usize {
        return event_hub.purgeTerminalOutbox(self.store, before) catch |err| {
            std.log.warn("[apps] outbox 清理失败: {s}", .{@errorName(err)});
            return 0;
        };
    }

    /// 注入 zmodu 的共享 HostEvent bus（main 在 app.start() 后接线）。
    pub fn withEventBus(self: *AppsService, bus: *HostEventBus) void {
        self.event_bus = bus;
    }

    /// 事务内订阅写入：读旧订阅（续期基准）→ upsert 订阅 → 写凭证 →
    /// 写 subscription_changed outbox 行。调用方负责 beginTx/commit/rollback；
    /// 全部读写只走传入的 client（TxClient.client）。
    fn activateSubscriptionTx(
        self: *AppsService,
        client: anytype,
        tenant_id: i64,
        slug: []const u8,
        plan_code: []const u8,
        days: i64,
        amount_cents: i64,
        note: []const u8,
        trial: bool,
        now_ts: i64,
    ) !void {
        var base: i64 = now_ts;
        if (try self.store.getSubscriptionOn(client, tenant_id, slug)) |old| {
            defer old.free(self.allocator);
            if (subscriptionValid(old, now_ts) and old.expires_at > base) base = old.expires_at;
        }
        // days == 0 → 永久（expires_at = 0；与 subscriptionValid 的约定一致）。
        const expires = if (days == 0) 0 else base + days * 24 * 3600;
        _ = try self.store.upsertSubscriptionOn(client, tenant_id, slug, plan_code, "active", now_ts, expires, trial, now_ts);
        _ = try self.store.insertReceiptOn(client, tenant_id, slug, plan_code, amount_cents, days, note, now_ts);
        _ = try event_hub.enqueueOutboxOn(self.allocator, client, .{ .subscription_changed = .{
            .tenant_id = tenant_id,
            .slug = slug,
            .plan_code = plan_code,
            .expires_at = expires,
        } }, now_ts);
    }

    /// 提交后的快路：立即 pollOutbox，保持「subscribe 后 task 立刻可查」。
    /// 未注入 task_svc（单测）时只留 outbox 行，等定时 poller。
    fn pollOutboxAfterCommit(self: *AppsService, now_ts: i64) void {
        const ts = self.task_svc orelse return;
        _ = event_hub.pollOutbox(self.allocator, self.store, ts, now_ts);
    }

    /// 开通 / 续费：按 plan.days 延长。已有有效订阅时从 expires_at 续；
    /// 否则从 now 开始。写一张 AppReceipt 作为记账凭证。
    /// 业务写（订阅 + 凭证）与 subscription_changed outbox 行进同一个 tx。
    pub fn subscribe(self: *AppsService, tenant_id: i64, slug: []const u8, plan_code: []const u8, note: []const u8) AppsError!SubscribeResult {
        // builtin App：没有先经过门禁（未 ensure）也可以直接订阅 → 先懒建 App 行 + 默认 plan。
        if (builtin.bySlug(slug) != null) ensureBuiltinApp(self.allocator, self, tenant_id, slug);
        // SQLite（WAL）下：deferred tx 先读后写时若别的连接提交过 → SQLITE_BUSY_SNAPSHOT，
        // 映射成 Unexpected 冒出（闸门里曾随机 500）。tx 已 rollback，可安全整套重试。
        var attempt: usize = 0;
        while (attempt < 3) : (attempt += 1) {
            if (self.subscribeOnce(tenant_id, slug, plan_code, note)) |res| {
                return res;
            } else |err| {
                if (attempt == 2) return err;
                if (err != error.Unexpected and err != error.Conflict and err != error.ServiceUnavailable) return err;
            }
        }
        return error.Unexpected;
    }

    fn subscribeOnce(self: *AppsService, tenant_id: i64, slug: []const u8, plan_code: []const u8, note: []const u8) AppsError!SubscribeResult {
        const now_ts = self.now();
        var tx = zent.codegen.beginTxCtx(schema.infos, self.store.client, null) catch |e| return toAppsError(e);
        var tx_closed = false;
        defer if (!tx_closed) {
            tx.rollback() catch {};
            tx.deinit();
        };

        const app_opt = self.store.getAppOn(tx.client, tenant_id, slug) catch |e| return toAppsError(e);
        const app = app_opt orelse return error.NotFound;
        defer app.free(self.allocator);

        const plan_opt = self.store.getPlanOn(tx.client, tenant_id, slug, plan_code) catch |e| return toAppsError(e);
        const plan = plan_opt orelse return error.InvalidPlan;
        defer plan.free(self.allocator);

        self.activateSubscriptionTx(tx.client, tenant_id, slug, plan_code, plan.days, plan.price_cents, note, false, now_ts) catch |e| return toAppsError(e);

        tx.commit() catch |e| return toAppsError(e);
        tx.deinit();
        tx_closed = true;

        self.pollOutboxAfterCommit(now_ts);
        return self.loadSubscribeResult(tenant_id, slug) catch |e| return toAppsError(e);
    }

    /// manifest.default_plan：安装后若没有有效订阅 → 自动按此 plan 开通。
    /// plan 不存在时建 0 元 / days=0 的免费永久 plan（days==0 → expires_at=0 永久）。
    pub fn autoSubscribeDefault(self: *AppsService, tenant_id: i64, slug: []const u8) void {
        const app_opt = self.store.getApp(tenant_id, slug) catch return;
        const app = app_opt orelse return;
        defer app.free(self.allocator);
        var parsed = manifest_mod.parse(self.allocator, app.manifest, slug) catch return;
        defer parsed.deinit();
        const code = parsed.value.default_plan;
        if (code.len == 0) return;
        if (self.isActive(tenant_id, slug) catch false) return;
        const plan_opt = self.store.getPlan(tenant_id, slug, code) catch null;
        if (plan_opt) |pl| {
            pl.free(self.allocator);
        } else {
            _ = self.upsertPlan(tenant_id, slug, code, "默认（自动开通）", 0, 0) catch return;
        }
        if (self.subscribe(tenant_id, slug, code, "default_plan")) |res| {
            res.subscription.free(self.allocator);
            res.receipt.free(self.allocator);
        } else |err| {
            std.log.warn("[apps] default_plan 自动订阅失败 slug={s} plan={s} err={s}", .{ slug, code, @errorName(err) });
        }
    }

    /// 首次试用：仅当没有有效订阅且 app.trial_days > 0 时可用。
    pub fn startTrial(self: *AppsService, tenant_id: i64, slug: []const u8) AppsError!SubscribeResult {
        const now_ts = self.now();
        var tx = zent.codegen.beginTxCtx(schema.infos, self.store.client, null) catch |e| return toAppsError(e);
        var tx_closed = false;
        defer if (!tx_closed) {
            tx.rollback() catch {};
            tx.deinit();
        };

        const app_opt = self.store.getAppOn(tx.client, tenant_id, slug) catch |e| return toAppsError(e);
        const app = app_opt orelse return error.NotFound;
        defer app.free(self.allocator);
        if (app.trial_days <= 0) return error.NoTrial;

        if (self.store.getSubscriptionOn(tx.client, tenant_id, slug) catch |e| return toAppsError(e)) |old| {
            defer old.free(self.allocator);
            if (subscriptionValid(old, now_ts)) return error.AlreadySubscribed;
        }
        self.activateSubscriptionTx(tx.client, tenant_id, slug, "trial", app.trial_days, 0, "trial", true, now_ts) catch |e| return toAppsError(e);

        tx.commit() catch |e| return toAppsError(e);
        tx.deinit();
        tx_closed = true;

        self.pollOutboxAfterCommit(now_ts);
        return self.loadSubscribeResult(tenant_id, slug) catch |e| return toAppsError(e);
    }

    pub fn cancel(self: *AppsService, tenant_id: i64, slug: []const u8) AppsError!void {
        const now_ts = self.now();
        var tx = zent.codegen.beginTxCtx(schema.infos, self.store.client, null) catch |e| return toAppsError(e);
        var tx_closed = false;
        defer if (!tx_closed) {
            tx.rollback() catch {};
            tx.deinit();
        };

        const sub_opt = self.store.getSubscriptionOn(tx.client, tenant_id, slug) catch |e| return toAppsError(e); // audit: ignore b11 — 误报：e 已用于 toAppsError(e)
        const sub = sub_opt orelse return error.NotFound;
        defer sub.free(self.allocator);
        _ = self.store.upsertSubscriptionOn(tx.client, tenant_id, slug, sub.plan_code, "cancelled", sub.started_at, sub.expires_at, sub.trial, now_ts) catch |e| return toAppsError(e); // audit: ignore b11 — 误报：e 已用于 toAppsError(e)
        _ = event_hub.enqueueOutboxOn(self.allocator, tx.client, .{ .subscription_cancelled = .{ .tenant_id = tenant_id, .slug = slug } }, now_ts) catch |e| return toAppsError(e);

        tx.commit() catch |e| return toAppsError(e);
        tx.deinit();
        tx_closed = true;

        self.pollOutboxAfterCommit(now_ts);
    }

    pub fn receipts(self: *AppsService, tenant_id: i64, slug: []const u8) ![]AppReceiptRow {
        return self.store.listReceipts(tenant_id, slug) catch |e| db_mod.toServiceError(e);
    }

    fn loadSubscribeResult(self: *AppsService, tenant_id: i64, slug: []const u8) !SubscribeResult {
        const sub = (try self.getSubscription(tenant_id, slug)) orelse return error.Unexpected;
        const rs = try self.receipts(tenant_id, slug);
        defer {
            for (rs) |r| r.free(self.allocator);
            self.allocator.free(rs);
        }
        const receipt = if (rs.len > 0) blk: {
            const dup = try self.dupReceipt(rs[0]);
            break :blk dup;
        } else return error.Unexpected;
        return .{ .subscription = sub, .receipt = receipt };
    }

    fn dupReceipt(self: *AppsService, r: AppReceiptRow) !AppReceiptRow {
        const slug = try self.allocator.dupe(u8, r.slug);
        errdefer self.allocator.free(slug);
        const plan_code = try self.allocator.dupe(u8, r.plan_code);
        errdefer self.allocator.free(plan_code);
        const note = try self.allocator.dupe(u8, r.note);
        errdefer self.allocator.free(note);
        return .{
            .id = r.id,
            .tenant_id = r.tenant_id,
            .slug = slug,
            .plan_code = plan_code,
            .amount_cents = r.amount_cents,
            .days = r.days,
            .note = note,
            .created_at = r.created_at,
        };
    }

    // ── Config（manifest.settings 的租户级取值）───────────────

    pub fn configs(self: *AppsService, tenant_id: i64, slug: []const u8) ![]AppConfigRow {
        return self.store.listConfigs(tenant_id, slug) catch |e| db_mod.toServiceError(e);
    }

    /// 写一个配置项。若 manifest 声明了 settings，则 key 必须在其白名单内。
    pub fn setConfig(self: *AppsService, tenant_id: i64, slug: []const u8, key: []const u8, value: []const u8) AppsError!void {
        if (std.mem.trim(u8, key, " \t").len == 0) return error.InvalidSetting;
        const app_opt = self.store.getApp(tenant_id, slug) catch |e| return toAppsError(e);
        const app = app_opt orelse return error.NotFound;
        defer app.free(self.allocator);

        var parsed = manifest_mod.parse(self.allocator, app.manifest, slug) catch |e| switch (e) { // audit: ignore b11 — 误报：e 已用于 switch (e) 分支
            error.InvalidManifest => return error.InvalidManifest,
            error.OutOfMemory => return error.Unexpected,
        };
        defer parsed.deinit();
        if (parsed.value.settings.len > 0) {
            var ok = false;
            for (parsed.value.settings) |st| {
                if (std.mem.eql(u8, st.key, key)) {
                    ok = true;
                    break;
                }
            }
            if (!ok) return error.InvalidSetting;
        }
        _ = self.store.setConfig(tenant_id, slug, key, value, self.now()) catch |e| return toAppsError(e);
    }
    // ── AppOrder（在线订阅订单）─────────────────────────────

    fn genOrderNo(self: *AppsService, allocator: std.mem.Allocator) ![]const u8 {
        var b: [4]u8 = undefined;
        self.io.random(&b);
        return std.fmt.allocPrint(allocator, "A{d}_{x:0>2}{x:0>2}{x:0>2}{x:0>2}", .{ self.now(), b[0], b[1], b[2], b[3] });
    }

    /// 创建一张待支付的订阅订单（status=pending）。价格取 plan.price_cents。
    pub fn createOrder(self: *AppsService, tenant_id: i64, slug: []const u8, plan_code: []const u8, openid: []const u8) AppsError!AppOrderRow {
        const app_opt = self.store.getApp(tenant_id, slug) catch |e| return toAppsError(e);
        const app = app_opt orelse return error.NotFound;
        defer app.free(self.allocator);
        const plan_opt = self.store.getPlan(tenant_id, slug, plan_code) catch |e| return toAppsError(e); // audit: ignore b11 — 误报：e 已用于 toAppsError(e)
        const plan = plan_opt orelse return error.InvalidPlan;
        defer plan.free(self.allocator);
        if (plan.price_cents <= 0) return error.InvalidPlan;

        const order_no = self.genOrderNo(self.allocator) catch return error.Unexpected;
        defer self.allocator.free(order_no);
        const now_ts = self.now();
        // 2h 有效期（与微信 JSAPI 订单默认有效期一致）。
        _ = self.store.createAppOrder(tenant_id, slug, plan_code, order_no, plan.price_cents, plan.days, openid, now_ts + 7200, now_ts) catch |e| return toAppsError(e);
        const row_opt = self.store.getAppOrderByNo(tenant_id, order_no) catch |e| return toAppsError(e);
        return row_opt orelse error.Unexpected;
    }

    pub fn listOrders(self: *AppsService, tenant_id: i64, slug: []const u8) ![]AppOrderRow {
        return self.store.listAppOrders(tenant_id, slug) catch |e| db_mod.toServiceError(e);
    }

    /// 支付成功：pending → paid（CAS，幂等）→ 激活订阅 + 写凭证。
    /// 已处理过 / 非 pending → 返回 false（回调幂等）。
    /// order paid CAS + 订阅 upsert + receipt + subscription_changed / order_paid
    /// 两条 outbox 行都在同一个 tx 里（不再内部调 subscribe，也不走 bus）。
    pub fn completeOrder(self: *AppsService, tenant_id: i64, order_no: []const u8) AppsError!bool {
        const now_ts = self.now();
        var tx = zent.codegen.beginTxCtx(schema.infos, self.store.client, null) catch |e| return toAppsError(e);
        var tx_closed = false;
        defer if (!tx_closed) {
            tx.rollback() catch {};
            tx.deinit();
        };

        const row_opt = self.store.getAppOrderByNoOn(tx.client, tenant_id, order_no) catch |e| return toAppsError(e);
        const row = row_opt orelse return error.NotFound;
        defer row.free(self.allocator);
        if (!std.mem.eql(u8, row.status, "pending")) return false;
        if (row.expires_at > 0 and now_ts > row.expires_at) return error.OrderExpired;

        const paid = self.store.markAppOrderPaidOn(tx.client, tenant_id, order_no, now_ts) catch |e| return toAppsError(e);
        if (!paid) return false;

        const app_opt = self.store.getAppOn(tx.client, tenant_id, row.slug) catch |e| return toAppsError(e);
        const app = app_opt orelse return error.NotFound;
        defer app.free(self.allocator);
        const plan_opt = self.store.getPlanOn(tx.client, tenant_id, row.slug, row.plan_code) catch |e| return toAppsError(e);
        const plan = plan_opt orelse return error.InvalidPlan;
        defer plan.free(self.allocator);

        const note = std.fmt.allocPrint(self.allocator, "online:{s}", .{order_no}) catch return error.Unexpected;
        defer self.allocator.free(note);
        self.activateSubscriptionTx(tx.client, tenant_id, row.slug, row.plan_code, plan.days, plan.price_cents, note, false, now_ts) catch |e| return toAppsError(e);
        _ = event_hub.enqueueOutboxOn(self.allocator, tx.client, .{ .order_paid = .{
            .tenant_id = tenant_id,
            .slug = row.slug,
            .order_no = order_no,
            .amount_cents = row.amount_cents,
            .days = row.days,
        } }, now_ts) catch |e| return toAppsError(e);

        tx.commit() catch |e| return toAppsError(e);
        tx.deinit();
        tx_closed = true;

        self.pollOutboxAfterCommit(now_ts);
        return true;
    }

    /// 取消一张 pending 订单（pending → closed）。已 paid/closed → false。
    pub fn cancelOrder(self: *AppsService, tenant_id: i64, order_no: []const u8) AppsError!bool {
        return self.store.closeAppOrder(tenant_id, order_no, self.now()) catch |e| return toAppsError(e);
    }

    /// 微信 v3 回调明文 → 如果是 App 订阅订单则完成它。非 App 订单返回 false。
    pub fn completeOrderFromNotify(self: *AppsService, allocator: std.mem.Allocator, plain: []const u8) bool {
        var parsed = std.json.parseFromSlice(std.json.Value, allocator, plain, .{}) catch return false;
        defer parsed.deinit();
        if (parsed.value != .object) return false;
        const ts = parsed.value.object.get("trade_state") orelse return false;
        if (ts != .string or !std.mem.eql(u8, ts.string, "SUCCESS")) return false;
        const no = parsed.value.object.get("out_trade_no") orelse return false;
        if (no != .string) return false;
        const row_opt = self.store.getAppOrderByNoAny(no.string) catch return false;
        const row = row_opt orelse return false;
        defer row.free(self.allocator);
        return self.completeOrder(row.tenant_id, no.string) catch false;
    }

    // ── App 市场（列表 / 搜索 / 安装量 / 评分）──────────────────

    pub const MarketQuery = struct {
        q: []const u8 = "",
        category: []const u8 = "",
        sort: []const u8 = "installs",
        page: usize = 1,
        page_size: usize = 20,
        /// 管理员视角：含未上架（published=false）的条目。
        include_unpublished: bool = false,
    };

    pub const MarketPage = struct {
        items: []persist.MarketItemRow,
        total: usize,
    };

    fn marketMatches(row: persist.MarketItemRow, q: []const u8, category: []const u8, include_unpublished: bool) bool {
        if (!row.published and !include_unpublished) return false;
        if (category.len > 0 and !std.mem.eql(u8, row.category, category)) return false;
        if (q.len > 0) {
            return containsIgnoreCase(row.name, q) or containsIgnoreCase(row.summary, q) or
                containsIgnoreCase(row.description, q) or containsIgnoreCase(row.slug, q);
        }
        return true;
    }

    /// 市场列表：q（name/summary/description/slug 子串，忽略大小写）、category、sort
    /// （installs | rating | newest | name）、page/page_size；只在 in-memory 排（市场条目小）。
    pub fn listMarket(self: *AppsService, query: MarketQuery) !MarketPage {
        const all = self.store.listMarketItems() catch |e| return db_mod.toServiceError(e);
        defer self.allocator.free(all);

        var filtered = std.ArrayList(persist.MarketItemRow).empty;
        defer filtered.deinit(self.allocator);
        for (all) |row| {
            if (marketMatches(row, query.q, query.category, query.include_unpublished)) {
                try filtered.append(self.allocator, row);
            } else {
                row.free(self.allocator);
            }
        }

        const SortCtx = struct { sort: []const u8 };
        const sort_name = query.sort;
        std.mem.sort(persist.MarketItemRow, filtered.items, SortCtx{ .sort = sort_name }, struct {
            fn lessThan(ctx: SortCtx, a: persist.MarketItemRow, b: persist.MarketItemRow) bool {
                if (std.mem.eql(u8, ctx.sort, "rating")) {
                    const left = @as(i64, a.rating_sum) * @as(i64, b.rating_count);
                    const right = @as(i64, b.rating_sum) * @as(i64, a.rating_count);
                    if (left != right) return left > right;
                    return a.installs > b.installs;
                }
                if (std.mem.eql(u8, ctx.sort, "newest")) return a.created_at > b.created_at;
                if (std.mem.eql(u8, ctx.sort, "name")) return std.mem.lessThan(u8, a.name, b.name);
                return a.installs > b.installs;
            }
        }.lessThan);

        const page_size = if (query.page_size == 0) 20 else @min(query.page_size, 100);
        const page = if (query.page == 0) 1 else query.page;
        const start = (page - 1) * page_size;
        if (start >= filtered.items.len) {
            for (filtered.items) |r| r.free(self.allocator);
            return .{ .items = try self.allocator.alloc(persist.MarketItemRow, 0), .total = filtered.items.len };
        }
        const end = @min(start + page_size, filtered.items.len);
        var out = try self.allocator.alloc(persist.MarketItemRow, end - start);
        for (filtered.items, 0..) |row, i| {
            if (i >= start and i < end) {
                out[i - start] = row;
            } else {
                row.free(self.allocator);
            }
        }
        return .{ .items = out, .total = filtered.items.len };
    }

    pub fn getMarketItem(self: *AppsService, slug: []const u8) !?persist.MarketItemRow {
        return self.store.getMarketItem(slug) catch |e| db_mod.toServiceError(e);
    }

    /// 上架 / 改条目（按 slug upsert；installs/rating 不受影响）。
    pub fn publishMarketItem(self: *AppsService, in: persist.MarketItemInput) !i64 {
        if (!@import("package.zig").isValidSlug(in.slug)) return error.InvalidSlug;
        if (std.mem.trim(u8, in.name, " \t").len == 0) return error.InvalidName;
        return self.store.upsertMarketItem(in, self.now()) catch |e| toAppsError(e);
    }

    /// 评分：1–5 星，一租户一 App 一条（可改）→ 维护条目上的 rating_sum / rating_count。
    pub fn rateMarket(self: *AppsService, tenant_id: i64, slug: []const u8, stars: i64, comment: []const u8) !void {
        if (stars < 1 or stars > 5) return error.InvalidRating;
        const item_opt = self.store.getMarketItem(slug) catch |e| return db_mod.toServiceError(e);
        const item = item_opt orelse return error.NotFound;
        item.free(self.allocator);
        const existing = self.store.getMarketRating(tenant_id, slug) catch |e| return db_mod.toServiceError(e);
        const now_ts = self.now();
        if (existing) |ex| {
            defer ex.free(self.allocator);
            self.store.updateMarketRating(ex.id, stars, comment, now_ts) catch |e| return db_mod.toServiceError(e);
            self.store.addMarketRatingSum(slug, stars - ex.stars, 0, now_ts) catch |e| return db_mod.toServiceError(e); // audit: ignore b11 — 误报：e 已用于 db_mod.toServiceError(e)
        } else {
            _ = self.store.insertMarketRating(tenant_id, slug, stars, comment, now_ts) catch |e| return db_mod.toServiceError(e);
            self.store.addMarketRatingSum(slug, stars, 1, now_ts) catch |e| return db_mod.toServiceError(e);
        }
    }

    pub fn marketRatings(self: *AppsService, slug: []const u8, limit: usize) ![]persist.MarketRatingRow {
        return self.store.listMarketRatings(slug, limit) catch |e| db_mod.toServiceError(e);
    }

    pub fn myMarketRating(self: *AppsService, tenant_id: i64, slug: []const u8) !?persist.MarketRatingRow {
        return self.store.getMarketRating(tenant_id, slug) catch |e| db_mod.toServiceError(e);
    }

    /// 市场上架者上传安装包（存 <install_dir>/.market/<slug>.zip）。
    pub fn saveMarketPackage(self: *AppsService, slug: []const u8, zip_bytes: []const u8) !void {
        const opt = self.store.getMarketItem(slug) catch |e| return db_mod.toServiceError(e);
        const item = opt orelse return error.NotFound;
        item.free(self.allocator);
        return installer.saveMarketPackage(self.allocator, self.io, self.install_dir, slug, zip_bytes);
    }

    /// 从市场安装：读 .market/<slug>.zip → 走 install 流程 → installs +1。
    pub fn installFromMarket(self: *AppsService, tenant_id: i64, slug: []const u8) !installer.Outcome {
        const opt = self.store.getMarketItem(slug) catch |e| return db_mod.toServiceError(e);
        const item = opt orelse return error.NotFound;
        item.free(self.allocator);
        const bytes = try installer.loadMarketPackage(self.allocator, self.io, self.install_dir, slug);
        defer self.allocator.free(bytes);
        const out = try installer.install(self.allocator, self.io, self.store, tenant_id, self.install_dir, self.data_dir, bytes, self.now());
        self.bumpMarketInstall(slug);
        self.emitAppLifecycle(tenant_id, out.slug, .installed);
        return out;
    }

    /// 上架 / 下架（published）。
    pub fn setMarketPublished(self: *AppsService, slug: []const u8, published: bool) !void {
        const n = self.store.setMarketPublished(slug, published, self.now()) catch |e| return db_mod.toServiceError(e);
        if (n == 0) return error.NotFound;
    }

    /// 删除「我的评分」：删行并把条目的 rating_sum/rating_count 减掉（hidden 的不算）。
    pub fn deleteMyMarketRating(self: *AppsService, tenant_id: i64, slug: []const u8) !bool {
        const ex_opt = self.store.getMarketRating(tenant_id, slug) catch |e| return db_mod.toServiceError(e);
        const ex = ex_opt orelse return false;
        defer ex.free(self.allocator);
        self.store.deleteMarketRating(ex.id) catch |e| return db_mod.toServiceError(e);
        if (!ex.hidden) {
            self.store.addMarketRatingSum(slug, -ex.stars, -1, self.now()) catch |e| return db_mod.toServiceError(e);
        }
        return true;
    }

    /// 审核 / 回复：reply 改回复文本；hidden 切换屏蔽（同步调整 rating_sum / rating_count）。
    pub fn moderateMarketRating(self: *AppsService, slug: []const u8, rating_id: i64, reply: ?[]const u8, hidden: ?bool) !void {
        const ex_opt = self.store.getMarketRatingById(rating_id) catch |e| return db_mod.toServiceError(e);
        const ex = ex_opt orelse return error.NotFound;
        defer ex.free(self.allocator);
        if (!std.mem.eql(u8, ex.slug, slug)) return error.NotFound;
        if (reply) |r| {
            self.store.setMarketRatingReply(rating_id, r, self.now()) catch |e| return db_mod.toServiceError(e);
        }
        if (hidden) |h| {
            if (h != ex.hidden) {
                self.store.setMarketRatingHidden(rating_id, h, self.now()) catch |e| return db_mod.toServiceError(e);
                self.store.addMarketRatingSum(slug, if (h) -ex.stars else ex.stars, if (h) -1 else 1, self.now()) catch |e| return db_mod.toServiceError(e);
            }
        }
    }

    // ── App module 启停（manifest.modules[]）──────────────

    pub fn isModuleEnabled(self: *AppsService, tenant_id: i64, slug: []const u8, module_name: []const u8) !bool {
        // builtin App：module 启停的唯一事实来源 = module 服务的 module 表（host_module key）。
        if (builtin.bySlug(slug)) |bapp| {
            if (g_module_state_ops) |ops| {
                if (hostModuleForBuiltin(bapp, module_name)) |hm| {
                    return ops.isEnabledFn(ops.ctx, tenant_id, hm) catch |e| db_mod.toServiceError(e);
                }
            }
        }
        return self.store.isModuleEnabled(tenant_id, slug, module_name) catch |e| db_mod.toServiceError(e);
    }

    /// 启停一个 app module。必须在 manifest.modules 里声明过（legacy manifest 没有 modules → NoModules）。
    pub fn setModuleEnabled(self: *AppsService, tenant_id: i64, slug: []const u8, module_name: []const u8, enabled: bool) !void {
        const app_opt = self.store.getApp(tenant_id, slug) catch |e| return toAppsError(e);
        const app = app_opt orelse return error.NotFound;
        defer app.free(self.allocator);
        var parsed = manifest_mod.parse(self.allocator, app.manifest, slug) catch return error.InvalidManifest;
        defer parsed.deinit();
        if (parsed.value.modules.len == 0) return error.NoModules;
        var found = false;
        for (parsed.value.modules) |m| {
            if (std.mem.eql(u8, m.name, module_name)) {
                found = true;
                break;
            }
        }
        if (!found) return error.ModuleNotFound;
        // builtin App：改 module 服务表（host_module key），module gate 读同一张表 → 统一。
        if (builtin.bySlug(slug)) |bapp| {
            if (g_module_state_ops) |ops| {
                const hm = hostModuleForBuiltin(bapp, module_name) orelse return error.ModuleNotFound;
                ops.setEnabledFn(ops.ctx, tenant_id, hm, enabled) catch |e| return toAppsError(e);
                return;
            }
        }
        self.store.setModuleState(tenant_id, slug, module_name, if (enabled) "active" else "disabled", self.now()) catch |e| return toAppsError(e);
    }

    /// 安装成功后安装量 +1（市场里有该 slug 才计）；失败只 log。
    pub fn bumpMarketInstall(self: *AppsService, slug: []const u8) void {
        self.store.bumpMarketInstalls(slug, self.now()) catch |err| {
            std.log.warn("[apps] bumpMarketInstalls 失败 slug={s} err={s}", .{ slug, @errorName(err) });
        };
    }
};

/// builtin 注册表 → 合成 manifest JSON（结构必须通过 manifest_mod.parse：
/// description / default_plan / modules[].name + 非空 title）。
fn builtinManifest(allocator: std.mem.Allocator, app: builtin.BuiltinApp) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var s: std.json.Stringify = .{ .writer = &out.writer };
    try s.beginObject();
    try s.objectField("description");
    try s.write(app.description);
    try s.objectField("default_plan");
    try s.write(app.default_plan);
    try s.objectField("modules");
    try s.beginArray();
    for (app.modules) |m| {
        try s.beginObject();
        try s.objectField("name");
        try s.write(m.name);
        try s.objectField("title");
        try s.write(m.title);
        try s.endObject();
    }
    try s.endArray();
    try s.endObject();
    return out.toOwnedSlice();
}

/// Caddy 式 builtin App 的懒初始化：没有 App 行 → 建一行（status=active、
/// install_state=installed、base_url/secret 空），没有默认 plan → 建
/// 0 元 / days=0 的永久 plan。**不自动订阅**（租户要显式 subscribe，
/// 未订阅的请求由订阅闸门 402）。best-effort：失败只 warn，不阻塞请求。
pub fn ensureBuiltinApp(allocator: std.mem.Allocator, svc: *AppsService, tenant_id: i64, slug: []const u8) void {
    const app = builtin.bySlug(slug) orelse return;
    const now_ts = zigmodu.time.wallClockSeconds(svc.io);

    const existing = svc.store.getApp(tenant_id, slug) catch |err| {
        std.log.warn("[builtin-app] 读 App 失败 tenant={d} slug={s} err={s}", .{ tenant_id, slug, @errorName(err) });
        return;
    };
    if (existing) |row| {
        row.free(svc.allocator);
    } else {
        const manifest = builtinManifest(allocator, app) catch |err| {
            std.log.warn("[builtin-app] 合成 manifest 失败 slug={s} err={s}", .{ slug, @errorName(err) });
            return;
        };
        defer allocator.free(manifest);
        // upsertApp 新建行：status="active"；install_state 取 schema 默认 "installed"。
        _ = svc.store.upsertApp(tenant_id, slug, app.name, app.version, app.description, "", "", 0, manifest, now_ts) catch |err| {
            std.log.warn("[builtin-app] 建 App 行失败 tenant={d} slug={s} err={s}", .{ tenant_id, slug, @errorName(err) });
            return;
        };
        _ = svc.store.setInstallState(tenant_id, slug, "installed", "", now_ts) catch |err| {
            std.log.warn("[builtin-app] 设 install_state 失败 slug={s} err={s}", .{ slug, @errorName(err) });
        };
    }

    const plan_opt = svc.store.getPlan(tenant_id, slug, app.default_plan) catch |err| {
        std.log.warn("[builtin-app] 读默认 plan 失败 tenant={d} slug={s} err={s}", .{ tenant_id, slug, @errorName(err) });
        return;
    };
    if (plan_opt) |pl| {
        pl.free(svc.allocator);
        return;
    }
    _ = svc.store.upsertPlan(tenant_id, slug, app.default_plan, "默认（内置）", 0, 0, now_ts) catch |err| {
        std.log.warn("[builtin-app] 建默认 plan 失败 tenant={d} slug={s} err={s}", .{ tenant_id, slug, @errorName(err) });
    };
}

fn containsIgnoreCase(hay: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > hay.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn toAppsError(e: anyerror) AppsError {
    return switch (e) {
        error.InvalidSlug => error.InvalidSlug,
        error.InvalidName => error.InvalidName,
        error.InvalidPlan => error.InvalidPlan,
        error.NotFound => error.NotFound,
        error.AlreadySubscribed => error.AlreadySubscribed,
        error.NoTrial => error.NoTrial,
        error.ServiceUnavailable => error.ServiceUnavailable,
        error.Conflict => error.Conflict,
        error.InvalidRequest => error.InvalidRequest,
        else => error.Unexpected,
    };
}
