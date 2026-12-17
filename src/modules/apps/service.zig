//! App service — 注册表 + 套餐 + 订阅 + 凭证（记账）。

const std = @import("std");
const zigmodu = @import("zmodu");
const persist = @import("persistence.zig");
const manifest_mod = @import("manifest.zig");
const db_mod = @import("../../db.zig");

pub const AppRow = persist.AppRow;
pub const AppPlanRow = persist.AppPlanRow;
pub const AppSubscriptionRow = persist.AppSubscriptionRow;
pub const AppReceiptRow = persist.AppReceiptRow;
pub const AppConfigRow = persist.AppConfigRow;

pub const AppsError = error{
    InvalidSlug,
    InvalidName,
    InvalidPlan,
    InvalidManifest,
    InvalidSetting,
    NotFound,
    AlreadySubscribed,
    NoTrial,
    Unexpected,
    ServiceUnavailable,
    Conflict,
    InvalidRequest,
};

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

    pub fn init(allocator: std.mem.Allocator, io: std.Io, store: *persist.AppsStore) AppsService {
        return .{ .allocator = allocator, .io = io, .store = store };
    }

    fn now(self: *AppsService) i64 {
        return zigmodu.time.wallClockSeconds(self.io);
    }

    fn validSlug(slug: []const u8) bool {
        if (slug.len == 0 or slug.len > 64) return false;
        for (slug) |c| {
            const ok = (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '-' or c == '_';
            if (!ok) return false;
        }
        return true;
    }

    pub fn list(self: *AppsService, tenant_id: i64) ![]AppRow {
        return self.store.listApps(tenant_id) catch |e| db_mod.toServiceError(e);
    }

    pub fn get(self: *AppsService, tenant_id: i64, slug: []const u8) !?AppRow {
        return self.store.getApp(tenant_id, slug) catch |e| db_mod.toServiceError(e);
    }

    pub fn register(self: *AppsService, tenant_id: i64, in: RegisterInput) AppsError!i64 {
        if (!validSlug(in.slug)) return error.InvalidSlug;
        if (std.mem.trim(u8, in.name, " \t").len == 0) return error.InvalidName;
        // manifest 结构校验（类型化解析）：坏 manifest 在注册时就拒，别等到渲染菜单才炸。
        var parsed = manifest_mod.parse(self.allocator, in.manifest) catch |e| switch (e) {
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

    pub fn setStatus(self: *AppsService, tenant_id: i64, slug: []const u8, status: []const u8) AppsError!void {
        if (!std.mem.eql(u8, status, "active") and !std.mem.eql(u8, status, "disabled")) return error.InvalidPlan;
        const n = self.store.setAppStatus(tenant_id, slug, status, self.now()) catch |e| return toAppsError(e);
        if (n == 0) return error.NotFound;
    }

    pub fn remove(self: *AppsService, tenant_id: i64, slug: []const u8) AppsError!void {
        self.store.deleteApp(tenant_id, slug) catch |e| return toAppsError(e);
    }

    pub fn listPlans(self: *AppsService, tenant_id: i64, slug: []const u8) ![]AppPlanRow {
        return self.store.listPlans(tenant_id, slug) catch |e| db_mod.toServiceError(e);
    }

    pub fn upsertPlan(self: *AppsService, tenant_id: i64, slug: []const u8, code: []const u8, title: []const u8, price_cents: i64, days: i64) AppsError!i64 {
        if (std.mem.trim(u8, code, " \t").len == 0) return error.InvalidPlan;
        if (price_cents < 0 or days <= 0) return error.InvalidPlan;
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

    /// 开通 / 续费：按 plan.days 延长。已有有效订阅时从 expires_at 续；
    /// 否则从 now 开始。写一张 AppReceipt 作为记账凭证。
    pub fn subscribe(self: *AppsService, tenant_id: i64, slug: []const u8, plan_code: []const u8, note: []const u8) AppsError!SubscribeResult {
        const app_opt = self.store.getApp(tenant_id, slug) catch |e| return toAppsError(e);
        const app = app_opt orelse return error.NotFound;
        defer app.free(self.allocator);

        const plan_opt = self.store.getPlan(tenant_id, slug, plan_code) catch |e| return toAppsError(e);
        const plan = plan_opt orelse return error.InvalidPlan;
        defer plan.free(self.allocator);

        const now_ts = self.now();
        var base: i64 = now_ts;
        if (self.store.getSubscription(tenant_id, slug) catch |e| return toAppsError(e)) |old| {
            defer old.free(self.allocator);
            if (subscriptionValid(old, now_ts) and old.expires_at > base) base = old.expires_at;
        }
        const expires = base + plan.days * 24 * 3600;
        const sub_id = self.store.upsertSubscription(tenant_id, slug, plan_code, "active", now_ts, expires, false, now_ts) catch |e| return toAppsError(e);
        _ = self.store.insertReceipt(tenant_id, slug, plan_code, plan.price_cents, plan.days, note, now_ts) catch |e| return toAppsError(e);
        _ = sub_id;

        return self.loadSubscribeResult(tenant_id, slug) catch |e| return toAppsError(e);
    }

    /// 首次试用：仅当没有有效订阅且 app.trial_days > 0 时可用。
    pub fn startTrial(self: *AppsService, tenant_id: i64, slug: []const u8) AppsError!SubscribeResult {
        const app_opt = self.store.getApp(tenant_id, slug) catch |e| return toAppsError(e);
        const app = app_opt orelse return error.NotFound;
        defer app.free(self.allocator);
        if (app.trial_days <= 0) return error.NoTrial;

        const now_ts = self.now();
        if (self.store.getSubscription(tenant_id, slug) catch |e| return toAppsError(e)) |old| {
            defer old.free(self.allocator);
            if (subscriptionValid(old, now_ts)) return error.AlreadySubscribed;
        }
        const expires = now_ts + app.trial_days * 24 * 3600;
        _ = self.store.upsertSubscription(tenant_id, slug, "trial", "active", now_ts, expires, true, now_ts) catch |e| return toAppsError(e);
        _ = self.store.insertReceipt(tenant_id, slug, "trial", 0, app.trial_days, "trial", now_ts) catch |e| return toAppsError(e);
        return self.loadSubscribeResult(tenant_id, slug) catch |e| return toAppsError(e);
    }

    pub fn cancel(self: *AppsService, tenant_id: i64, slug: []const u8) AppsError!void {
        const sub_opt = self.store.getSubscription(tenant_id, slug) catch |e| return toAppsError(e);
        const sub = sub_opt orelse return error.NotFound;
        defer sub.free(self.allocator);
        _ = self.store.upsertSubscription(tenant_id, slug, sub.plan_code, "cancelled", sub.started_at, sub.expires_at, sub.trial, self.now()) catch |e| return toAppsError(e);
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

        var parsed = manifest_mod.parse(self.allocator, app.manifest) catch |e| switch (e) {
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
};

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
