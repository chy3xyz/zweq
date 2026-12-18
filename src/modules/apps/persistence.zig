//! Persistence over the zent Client — App 注册表 + 订阅 + 凭证。

const std = @import("std");
const zent = @import("zent");
const crud = zent.crud_helpers;
const model = @import("model.zig");
const schema = @import("../../schema.zig");

const graph = zent.codegen.graph.buildGraph(&.{ model.App, model.AppPlan, model.AppSubscription, model.AppReceipt, model.AppConfig, model.AppOrder, model.AppMigration, model.AppMarketItem, model.AppMarketRating, model.AppModuleState, model.AppEventOutbox, model.AppBridgeIdempotency });
pub const infos = graph.types;
pub const Client = schema.Client;

pub const AppRow = struct {
    id: i64,
    tenant_id: i64,
    slug: []const u8,
    name: []const u8,
    version: []const u8,
    description: []const u8,
    base_url: []const u8,
    secret: []const u8,
    status: []const u8,
    trial_days: i64,
    manifest: []const u8,
    install_state: []const u8,
    install_error: []const u8,
    created_at: i64,
    updated_at: i64,

    pub fn free(self: AppRow, allocator: std.mem.Allocator) void {
        allocator.free(self.slug);
        allocator.free(self.name);
        allocator.free(self.version);
        allocator.free(self.description);
        allocator.free(self.base_url);
        allocator.free(self.secret);
        allocator.free(self.status);
        allocator.free(self.manifest);
        allocator.free(self.install_state);
        allocator.free(self.install_error);
    }
};

pub const AppPlanRow = struct {
    id: i64,
    tenant_id: i64,
    slug: []const u8,
    code: []const u8,
    title: []const u8,
    price_cents: i64,
    days: i64,
    modules: []const u8,
    created_at: i64,
    updated_at: i64,

    pub fn free(self: AppPlanRow, allocator: std.mem.Allocator) void {
        allocator.free(self.slug);
        allocator.free(self.code);
        allocator.free(self.title);
        allocator.free(self.modules);
    }
};

pub const AppSubscriptionRow = struct {
    id: i64,
    tenant_id: i64,
    slug: []const u8,
    plan_code: []const u8,
    status: []const u8,
    started_at: i64,
    expires_at: i64,
    trial: bool,
    created_at: i64,
    updated_at: i64,

    pub fn free(self: AppSubscriptionRow, allocator: std.mem.Allocator) void {
        allocator.free(self.slug);
        allocator.free(self.plan_code);
        allocator.free(self.status);
    }
};

pub const AppReceiptRow = struct {
    id: i64,
    tenant_id: i64,
    slug: []const u8,
    plan_code: []const u8,
    amount_cents: i64,
    days: i64,
    note: []const u8,
    created_at: i64,

    pub fn free(self: AppReceiptRow, allocator: std.mem.Allocator) void {
        allocator.free(self.slug);
        allocator.free(self.plan_code);
        allocator.free(self.note);
    }
};

pub const AppConfigRow = struct {
    id: i64,
    tenant_id: i64,
    slug: []const u8,
    config_key: []const u8,
    config_value: []const u8,
    updated_at: i64,

    pub fn free(self: AppConfigRow, allocator: std.mem.Allocator) void {
        allocator.free(self.slug);
        allocator.free(self.config_key);
        allocator.free(self.config_value);
    }
};

pub const AppOrderRow = struct {
    id: i64,
    tenant_id: i64,
    slug: []const u8,
    plan_code: []const u8,
    order_no: []const u8,
    amount_cents: i64,
    days: i64,
    status: []const u8,
    openid: []const u8,
    paid_at: i64,
    expires_at: i64,
    created_at: i64,
    updated_at: i64,

    pub fn free(self: AppOrderRow, allocator: std.mem.Allocator) void {
        allocator.free(self.slug);
        allocator.free(self.plan_code);
        allocator.free(self.order_no);
        allocator.free(self.status);
        allocator.free(self.openid);
    }
};

pub const MarketItemRow = struct {
    id: i64,
    slug: []const u8,
    name: []const u8,
    summary: []const u8,
    description: []const u8,
    category: []const u8,
    author: []const u8,
    version: []const u8,
    icon: []const u8,
    homepage: []const u8,
    price_cents: i64,
    installs: i64,
    rating_sum: i64,
    rating_count: i64,
    published: bool,
    created_at: i64,
    updated_at: i64,

    pub fn free(self: MarketItemRow, allocator: std.mem.Allocator) void {
        allocator.free(self.slug);
        allocator.free(self.name);
        allocator.free(self.summary);
        allocator.free(self.description);
        allocator.free(self.category);
        allocator.free(self.author);
        allocator.free(self.version);
        allocator.free(self.icon);
        allocator.free(self.homepage);
    }
};

pub const MarketRatingRow = struct {
    id: i64,
    tenant_id: i64,
    slug: []const u8,
    stars: i64,
    comment: []const u8,
    reply: []const u8,
    reply_at: i64,
    hidden: bool,
    created_at: i64,
    updated_at: i64,

    pub fn free(self: MarketRatingRow, allocator: std.mem.Allocator) void {
        allocator.free(self.slug);
        allocator.free(self.comment);
        allocator.free(self.reply);
    }
};

pub const MarketItemInput = struct {
    slug: []const u8,
    name: []const u8,
    summary: []const u8 = "",
    description: []const u8 = "",
    category: []const u8 = "general",
    author: []const u8 = "",
    version: []const u8 = "1.0.0",
    icon: []const u8 = "",
    homepage: []const u8 = "",
    price_cents: i64 = 0,
    published: bool = true,
};

pub const AppsStore = struct {
    allocator: std.mem.Allocator,
    client: Client,

    pub fn init(allocator: std.mem.Allocator, client: Client) AppsStore {
        return .{ .allocator = allocator, .client = client };
    }

    // ── App registry ────────────────────────────────────────────

    pub fn getApp(self: *AppsStore, tenant_id: i64, slug: []const u8) !?AppRow {
        return self.getAppOn(self.client, tenant_id, slug);
    }

    /// 事务内版本：读写都走传入的 client（zent Client 或 TxClient.client）。
    pub fn getAppOn(self: *AppsStore, client: anytype, tenant_id: i64, slug: []const u8) !?AppRow {
        const preds = client.app.predicates;
        var e = (try crud.first(client.app, .{
            preds.tenant_idEQ(.{ .int = tenant_id }),
            preds.slugEQ(.{ .string = slug }),
        })) orelse return null;
        defer client.app.deinitRow(&e);
        return try self.dupApp(e);
    }

    fn dupApp(self: *AppsStore, e: anytype) !AppRow {
        const slug = try self.allocator.dupe(u8, e.slug);
        errdefer self.allocator.free(slug);
        const name = try self.allocator.dupe(u8, e.name);
        errdefer self.allocator.free(name);
        const version = try self.allocator.dupe(u8, e.version);
        errdefer self.allocator.free(version);
        const description = try self.allocator.dupe(u8, e.description);
        errdefer self.allocator.free(description);
        const base_url = try self.allocator.dupe(u8, e.base_url);
        errdefer self.allocator.free(base_url);
        const secret = try self.allocator.dupe(u8, e.secret);
        errdefer self.allocator.free(secret);
        const status = try self.allocator.dupe(u8, e.status);
        errdefer self.allocator.free(status);
        const manifest = try self.allocator.dupe(u8, e.manifest);
        errdefer self.allocator.free(manifest);
        const install_state = try self.allocator.dupe(u8, e.install_state);
        errdefer self.allocator.free(install_state);
        const install_error = try self.allocator.dupe(u8, e.install_error);
        errdefer self.allocator.free(install_error);
        return .{
            .id = e.id,
            .tenant_id = e.tenant_id,
            .slug = slug,
            .name = name,
            .version = version,
            .description = description,
            .base_url = base_url,
            .secret = secret,
            .status = status,
            .trial_days = e.trial_days,
            .manifest = manifest,
            .install_state = install_state,
            .install_error = install_error,
            .created_at = e.created_at orelse 0,
            .updated_at = e.updated_at orelse 0,
        };
    }

    /// Upsert by (tenant_id, slug). Returns the row id.
    pub fn upsertApp(
        self: *AppsStore,
        tenant_id: i64,
        slug: []const u8,
        name: []const u8,
        version: []const u8,
        description: []const u8,
        base_url: []const u8,
        secret: []const u8,
        trial_days: i64,
        manifest: []const u8,
        now: i64,
    ) !i64 {
        if (try self.getApp(tenant_id, slug)) |row| {
            defer row.free(self.allocator);
            const preds = self.client.app.predicates;
            _ = try crud.update(self.client.app, .{
                .name = name,
                .version = version,
                .description = description,
                .base_url = base_url,
                .secret = secret,
                .trial_days = trial_days,
                .manifest = manifest,
                .updated_at = now,
            }, .{preds.idEQ(.{ .int = row.id })});
            return row.id;
        }
        var row = try crud.create(self.client.app, .{
            .tenant_id = tenant_id,
            .slug = slug,
            .name = name,
            .version = version,
            .description = description,
            .base_url = base_url,
            .secret = secret,
            .status = "active",
            .trial_days = trial_days,
            .manifest = manifest,
            .created_at = now,
            .updated_at = now,
        });
        defer self.client.app.deinitRow(&row);
        return row.id;
    }

    pub fn setAppStatus(self: *AppsStore, tenant_id: i64, slug: []const u8, status: []const u8, now: i64) !usize {
        const preds = self.client.app.predicates;
        return crud.update(self.client.app, .{ .status = status, .updated_at = now }, .{
            preds.tenant_idEQ(.{ .int = tenant_id }),
            preds.slugEQ(.{ .string = slug }),
        });
    }

    /// 安装状态机：更新 install_state / install_error（同时可改 status）。
    pub fn setInstallState(self: *AppsStore, tenant_id: i64, slug: []const u8, state: []const u8, err_msg: []const u8, now: i64) !usize {
        const preds = self.client.app.predicates;
        return crud.update(self.client.app, .{
            .install_state = state,
            .install_error = err_msg,
            .updated_at = now,
        }, .{
            preds.tenant_idEQ(.{ .int = tenant_id }),
            preds.slugEQ(.{ .string = slug }),
        });
    }

    /// 该 App 的迁移文件名是否已执行过。
    pub fn isMigrationApplied(self: *AppsStore, tenant_id: i64, slug: []const u8, name: []const u8) !bool {
        const preds = self.client.app_migration.predicates;
        var e = (try crud.first(self.client.app_migration, .{
            preds.tenant_idEQ(.{ .int = tenant_id }),
            preds.slugEQ(.{ .string = slug }),
            preds.nameEQ(.{ .string = name }),
        })) orelse return false;
        self.client.app_migration.deinitRow(&e);
        return true;
    }

    pub fn recordMigration(self: *AppsStore, tenant_id: i64, slug: []const u8, name: []const u8, module_name: []const u8, now: i64) !i64 {
        var row = try crud.create(self.client.app_migration, .{
            .tenant_id = tenant_id,
            .slug = slug,
            .name = name,
            .module = module_name,
            .applied_at = now,
            .created_at = now,
            .updated_at = now,
        });
        defer self.client.app_migration.deinitRow(&row);
        return row.id;
    }

    /// 直接执行一条 SQL（App 迁移脚本用；调用方负责拆分语句）。
    pub fn execRaw(self: *AppsStore, sql_text: []const u8) !void {
        _ = try self.client.driver.exec(sql_text, &.{});
    }

    pub fn deleteApp(self: *AppsStore, tenant_id: i64, slug: []const u8) !void {
        const preds = self.client.app.predicates;
        _ = try crud.delete(self.client.app, .{
            preds.tenant_idEQ(.{ .int = tenant_id }),
            preds.slugEQ(.{ .string = slug }),
        });
    }

    /// 删 App 时连带清除地从属数据（套餐/订阅/凭证/配置/订单）。租户维度。
    pub fn purgeAppData(self: *AppsStore, tenant_id: i64, slug: []const u8) !void {
        {
            const preds = self.client.app_plan.predicates;
            _ = try crud.delete(self.client.app_plan, .{ preds.tenant_idEQ(.{ .int = tenant_id }), preds.slugEQ(.{ .string = slug }) });
        }
        {
            const preds = self.client.app_subscription.predicates;
            _ = try crud.delete(self.client.app_subscription, .{ preds.tenant_idEQ(.{ .int = tenant_id }), preds.slugEQ(.{ .string = slug }) });
        }
        {
            const preds = self.client.app_receipt.predicates;
            _ = try crud.delete(self.client.app_receipt, .{ preds.tenant_idEQ(.{ .int = tenant_id }), preds.slugEQ(.{ .string = slug }) });
        }
        {
            const preds = self.client.app_config.predicates;
            _ = try crud.delete(self.client.app_config, .{ preds.tenant_idEQ(.{ .int = tenant_id }), preds.slugEQ(.{ .string = slug }) });
        }
        {
            const preds = self.client.app_order.predicates;
            _ = try crud.delete(self.client.app_order, .{ preds.tenant_idEQ(.{ .int = tenant_id }), preds.slugEQ(.{ .string = slug }) });
        }
        {
            const preds = self.client.app_migration.predicates;
            _ = try crud.delete(self.client.app_migration, .{ preds.tenant_idEQ(.{ .int = tenant_id }), preds.slugEQ(.{ .string = slug }) });
        }
        {
            const preds = self.client.app_module_state.predicates;
            _ = try crud.delete(self.client.app_module_state, .{ preds.tenant_idEQ(.{ .int = tenant_id }), preds.slugEQ(.{ .string = slug }) });
        }
        {
            const preds = self.client.app_event_outbox.predicates;
            _ = try crud.delete(self.client.app_event_outbox, .{ preds.tenant_idEQ(.{ .int = tenant_id }), preds.slugEQ(.{ .string = slug }) });
        }
        {
            const preds = self.client.app_bridge_idempotency.predicates;
            _ = try crud.delete(self.client.app_bridge_idempotency, .{ preds.tenant_idEQ(.{ .int = tenant_id }), preds.slugEQ(.{ .string = slug }) });
        }
    }

    pub fn listApps(self: *AppsStore, tenant_id: i64) ![]AppRow {
        var q = self.client.app.Query();
        defer q.deinit();
        const preds = self.client.app.predicates;
        _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
        _ = try q.OrderBy(&[_]zent.sql.Order{zent.sql.OrderAsc("slug")});
        var paged = try q.paged(1, 200);
        defer paged.deinit();
        var out = try self.allocator.alloc(AppRow, paged.items.items.len);
        var n: usize = 0;
        errdefer {
            for (out[0..n]) |r| r.free(self.allocator);
            self.allocator.free(out);
        }
        for (paged.items.items) |e| {
            out[n] = try self.dupApp(e);
            n += 1;
        }
        return out;
    }

    pub const AppPage = struct {
        items: []AppRow,
        total: usize,
    };

    /// 分页版 listApps（total = 满足条件的总数）。
    pub fn listAppsPaged(self: *AppsStore, tenant_id: i64, page: usize, page_size: usize) !AppPage {
        var q = self.client.app.Query();
        defer q.deinit();
        const preds = self.client.app.predicates;
        _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
        _ = try q.OrderBy(&[_]zent.sql.Order{zent.sql.OrderAsc("slug")});
        var paged = try q.paged(page, page_size);
        defer paged.deinit();
        var out = try self.allocator.alloc(AppRow, paged.items.items.len);
        var n: usize = 0;
        errdefer {
            for (out[0..n]) |r| r.free(self.allocator);
            self.allocator.free(out);
        }
        for (paged.items.items) |e| {
            out[n] = try self.dupApp(e);
            n += 1;
        }
        return .{ .items = out, .total = @intCast(paged.total) };
    }

    // ── Plans ───────────────────────────────────────────────────

    pub fn getPlan(self: *AppsStore, tenant_id: i64, slug: []const u8, code: []const u8) !?AppPlanRow {
        return self.getPlanOn(self.client, tenant_id, slug, code);
    }

    pub fn getPlanOn(self: *AppsStore, client: anytype, tenant_id: i64, slug: []const u8, code: []const u8) !?AppPlanRow {
        const preds = client.app_plan.predicates;
        var e = (try crud.first(client.app_plan, .{
            preds.tenant_idEQ(.{ .int = tenant_id }),
            preds.slugEQ(.{ .string = slug }),
            preds.codeEQ(.{ .string = code }),
        })) orelse return null;
        defer client.app_plan.deinitRow(&e);
        return try self.dupPlan(e);
    }

    fn dupPlan(self: *AppsStore, e: anytype) !AppPlanRow {
        const slug = try self.allocator.dupe(u8, e.slug);
        errdefer self.allocator.free(slug);
        const code = try self.allocator.dupe(u8, e.code);
        errdefer self.allocator.free(code);
        const title = try self.allocator.dupe(u8, e.title);
        errdefer self.allocator.free(title);
        const modules = try self.allocator.dupe(u8, e.modules);
        errdefer self.allocator.free(modules);
        return .{
            .id = e.id,
            .tenant_id = e.tenant_id,
            .slug = slug,
            .code = code,
            .title = title,
            .price_cents = e.price_cents,
            .days = e.days,
            .modules = modules,
            .created_at = e.created_at orelse 0,
            .updated_at = e.updated_at orelse 0,
        };
    }

    pub fn upsertPlan(self: *AppsStore, tenant_id: i64, slug: []const u8, code: []const u8, title: []const u8, price_cents: i64, days: i64, now: i64) !i64 {
        if (try self.getPlan(tenant_id, slug, code)) |row| {
            defer row.free(self.allocator);
            const preds = self.client.app_plan.predicates;
            _ = try crud.update(self.client.app_plan, .{
                .title = title,
                .price_cents = price_cents,
                .days = days,
                .updated_at = now,
            }, .{preds.idEQ(.{ .int = row.id })});
            return row.id;
        }
        var row = try crud.create(self.client.app_plan, .{
            .tenant_id = tenant_id,
            .slug = slug,
            .code = code,
            .title = title,
            .price_cents = price_cents,
            .days = days,
            .modules = "",
            .created_at = now,
            .updated_at = now,
        });
        defer self.client.app_plan.deinitRow(&row);
        return row.id;
    }

    pub fn setPlanModules(self: *AppsStore, tenant_id: i64, slug: []const u8, code: []const u8, modules: []const u8, now: i64) !void {
        const preds = self.client.app_plan.predicates;
        _ = try crud.update(self.client.app_plan, .{
            .modules = modules,
            .updated_at = now,
        }, .{
            preds.tenant_idEQ(.{ .int = tenant_id }),
            preds.slugEQ(.{ .string = slug }),
            preds.codeEQ(.{ .string = code }),
        });
    }

    pub fn listPlans(self: *AppsStore, tenant_id: i64, slug: []const u8) ![]AppPlanRow {
        var q = self.client.app_plan.Query();
        defer q.deinit();
        const preds = self.client.app_plan.predicates;
        _ = try q.Where(.{
            preds.tenant_idEQ(.{ .int = tenant_id }),
            preds.slugEQ(.{ .string = slug }),
        });
        _ = try q.OrderBy(&[_]zent.sql.Order{zent.sql.OrderAsc("price_cents")});
        var paged = try q.paged(1, 100);
        defer paged.deinit();
        var out = try self.allocator.alloc(AppPlanRow, paged.items.items.len);
        var n: usize = 0;
        errdefer {
            for (out[0..n]) |r| r.free(self.allocator);
            self.allocator.free(out);
        }
        for (paged.items.items) |e| {
            out[n] = try self.dupPlan(e);
            n += 1;
        }
        return out;
    }

    // ── Subscription ────────────────────────────────────────────

    pub fn getSubscription(self: *AppsStore, tenant_id: i64, slug: []const u8) !?AppSubscriptionRow {
        return self.getSubscriptionOn(self.client, tenant_id, slug);
    }

    pub fn getSubscriptionOn(self: *AppsStore, client: anytype, tenant_id: i64, slug: []const u8) !?AppSubscriptionRow {
        const preds = client.app_subscription.predicates;
        var e = (try crud.first(client.app_subscription, .{
            preds.tenant_idEQ(.{ .int = tenant_id }),
            preds.slugEQ(.{ .string = slug }),
        })) orelse return null;
        defer client.app_subscription.deinitRow(&e);
        return try self.dupSubscription(e);
    }

    fn dupSubscription(self: *AppsStore, e: anytype) !AppSubscriptionRow {
        const slug = try self.allocator.dupe(u8, e.slug);
        errdefer self.allocator.free(slug);
        const plan_code = try self.allocator.dupe(u8, e.plan_code);
        errdefer self.allocator.free(plan_code);
        const status = try self.allocator.dupe(u8, e.status);
        errdefer self.allocator.free(status);
        return .{
            .id = e.id,
            .tenant_id = e.tenant_id,
            .slug = slug,
            .plan_code = plan_code,
            .status = status,
            .started_at = e.started_at,
            .expires_at = e.expires_at,
            .trial = e.trial,
            .created_at = e.created_at orelse 0,
            .updated_at = e.updated_at orelse 0,
        };
    }

    pub fn upsertSubscription(
        self: *AppsStore,
        tenant_id: i64,
        slug: []const u8,
        plan_code: []const u8,
        status: []const u8,
        started_at: i64,
        expires_at: i64,
        trial: bool,
        now: i64,
    ) !i64 {
        return self.upsertSubscriptionOn(self.client, tenant_id, slug, plan_code, status, started_at, expires_at, trial, now);
    }

    /// 事务内版本：读旧行 + update/create 都走同一个 client。
    pub fn upsertSubscriptionOn(
        self: *AppsStore,
        client: anytype,
        tenant_id: i64,
        slug: []const u8,
        plan_code: []const u8,
        status: []const u8,
        started_at: i64,
        expires_at: i64,
        trial: bool,
        now: i64,
    ) !i64 {
        if (try self.getSubscriptionOn(client, tenant_id, slug)) |row| {
            defer row.free(self.allocator);
            const preds = client.app_subscription.predicates;
            _ = try crud.update(client.app_subscription, .{
                .plan_code = plan_code,
                .status = status,
                .started_at = started_at,
                .expires_at = expires_at,
                .trial = trial,
                .updated_at = now,
            }, .{preds.idEQ(.{ .int = row.id })});
            return row.id;
        }
        var row = try crud.create(client.app_subscription, .{
            .tenant_id = tenant_id,
            .slug = slug,
            .plan_code = plan_code,
            .status = status,
            .started_at = started_at,
            .expires_at = expires_at,
            .trial = trial,
            .created_at = now,
            .updated_at = now,
        });
        defer client.app_subscription.deinitRow(&row);
        return row.id;
    }

    // ── Receipts ────────────────────────────────────────────────

    pub fn insertReceipt(self: *AppsStore, tenant_id: i64, slug: []const u8, plan_code: []const u8, amount_cents: i64, days: i64, note: []const u8, now: i64) !i64 {
        return self.insertReceiptOn(self.client, tenant_id, slug, plan_code, amount_cents, days, note, now);
    }

    pub fn insertReceiptOn(_: *AppsStore, client: anytype, tenant_id: i64, slug: []const u8, plan_code: []const u8, amount_cents: i64, days: i64, note: []const u8, now: i64) !i64 {
        var row = try crud.create(client.app_receipt, .{
            .tenant_id = tenant_id,
            .slug = slug,
            .plan_code = plan_code,
            .amount_cents = amount_cents,
            .days = days,
            .note = note,
            .created_at = now,
        });
        defer client.app_receipt.deinitRow(&row);
        return row.id;
    }

    pub fn listReceipts(self: *AppsStore, tenant_id: i64, slug: []const u8) ![]AppReceiptRow {
        var q = self.client.app_receipt.Query();
        defer q.deinit();
        const preds = self.client.app_receipt.predicates;
        _ = try q.Where(.{
            preds.tenant_idEQ(.{ .int = tenant_id }),
            preds.slugEQ(.{ .string = slug }),
        });
        _ = try q.OrderBy(&[_]zent.sql.Order{zent.sql.OrderDesc("id")});
        var paged = try q.paged(1, 100);
        defer paged.deinit();
        var out = try self.allocator.alloc(AppReceiptRow, paged.items.items.len);
        var n: usize = 0;
        errdefer {
            for (out[0..n]) |r| r.free(self.allocator);
            self.allocator.free(out);
        }
        for (paged.items.items) |e| {
            out[n] = try self.dupReceipt(e);
            n += 1;
        }
        return out;
    }

    fn dupReceipt(self: *AppsStore, e: anytype) !AppReceiptRow {
        const slug = try self.allocator.dupe(u8, e.slug);
        errdefer self.allocator.free(slug);
        const plan_code = try self.allocator.dupe(u8, e.plan_code);
        errdefer self.allocator.free(plan_code);
        const note = try self.allocator.dupe(u8, e.note);
        errdefer self.allocator.free(note);
        return .{
            .id = e.id,
            .tenant_id = e.tenant_id,
            .slug = slug,
            .plan_code = plan_code,
            .amount_cents = e.amount_cents,
            .days = e.days,
            .note = note,
            .created_at = e.created_at orelse 0,
        };
    }

    // ── Config（manifest.settings 的租户级取值）───────────────

    pub fn listConfigs(self: *AppsStore, tenant_id: i64, slug: []const u8) ![]AppConfigRow {
        var q = self.client.app_config.Query();
        defer q.deinit();
        const preds = self.client.app_config.predicates;
        _ = try q.Where(.{
            preds.tenant_idEQ(.{ .int = tenant_id }),
            preds.slugEQ(.{ .string = slug }),
        });
        _ = try q.OrderBy(&[_]zent.sql.Order{zent.sql.OrderAsc("config_key")});
        var paged = try q.paged(1, 200);
        defer paged.deinit();
        var out = try self.allocator.alloc(AppConfigRow, paged.items.items.len);
        var n: usize = 0;
        errdefer {
            for (out[0..n]) |r| r.free(self.allocator);
            self.allocator.free(out);
        }
        for (paged.items.items) |e| {
            out[n] = try self.dupConfig(e);
            n += 1;
        }
        return out;
    }

    fn dupConfig(self: *AppsStore, e: anytype) !AppConfigRow {
        const slug = try self.allocator.dupe(u8, e.slug);
        errdefer self.allocator.free(slug);
        const k = try self.allocator.dupe(u8, e.config_key);
        errdefer self.allocator.free(k);
        const v = try self.allocator.dupe(u8, e.config_value);
        errdefer self.allocator.free(v);
        return .{
            .id = e.id,
            .tenant_id = e.tenant_id,
            .slug = slug,
            .config_key = k,
            .config_value = v,
            .updated_at = e.updated_at orelse 0,
        };
    }

    /// Upsert by (tenant_id, slug, config_key). Returns the row id.
    pub fn setConfig(self: *AppsStore, tenant_id: i64, slug: []const u8, config_key: []const u8, value: []const u8, now: i64) !i64 {
        const preds = self.client.app_config.predicates;
        if (try crud.first(self.client.app_config, .{
            preds.tenant_idEQ(.{ .int = tenant_id }),
            preds.slugEQ(.{ .string = slug }),
            preds.config_keyEQ(.{ .string = config_key }),
        })) |found| {
            var e = found;
            defer self.client.app_config.deinitRow(&e);
            _ = try crud.update(self.client.app_config, .{
                .config_value = value,
                .updated_at = now,
            }, .{preds.idEQ(.{ .int = e.id })});
            return e.id;
        }
        var row = try crud.create(self.client.app_config, .{
            .tenant_id = tenant_id,
            .slug = slug,
            .config_key = config_key,
            .config_value = value,
            .created_at = now,
            .updated_at = now,
        });
        defer self.client.app_config.deinitRow(&row);
        return row.id;
    }

    // ── AppOrder（在线订阅订单）─────────────────────────────

    fn dupOrder(self: *AppsStore, e: anytype) !AppOrderRow {
        const slug = try self.allocator.dupe(u8, e.slug);
        errdefer self.allocator.free(slug);
        const plan_code = try self.allocator.dupe(u8, e.plan_code);
        errdefer self.allocator.free(plan_code);
        const order_no = try self.allocator.dupe(u8, e.order_no);
        errdefer self.allocator.free(order_no);
        const status = try self.allocator.dupe(u8, e.status);
        errdefer self.allocator.free(status);
        const openid = try self.allocator.dupe(u8, e.openid);
        errdefer self.allocator.free(openid);
        return .{
            .id = e.id,
            .tenant_id = e.tenant_id,
            .slug = slug,
            .plan_code = plan_code,
            .order_no = order_no,
            .amount_cents = e.amount_cents,
            .days = e.days,
            .status = status,
            .openid = openid,
            .paid_at = e.paid_at,
            .expires_at = e.expires_at,
            .created_at = e.created_at orelse 0,
            .updated_at = e.updated_at orelse 0,
        };
    }

    pub fn createAppOrder(self: *AppsStore, tenant_id: i64, slug: []const u8, plan_code: []const u8, order_no: []const u8, amount_cents: i64, days: i64, openid: []const u8, expires_at: i64, now: i64) !i64 {
        var row = try crud.create(self.client.app_order, .{
            .tenant_id = tenant_id,
            .slug = slug,
            .plan_code = plan_code,
            .order_no = order_no,
            .amount_cents = amount_cents,
            .days = days,
            .status = "pending",
            .openid = openid,
            .paid_at = 0,
            .expires_at = expires_at,
            .created_at = now,
            .updated_at = now,
        });
        defer self.client.app_order.deinitRow(&row);
        return row.id;
    }

    /// 按订单号查（跨租户）：微信回调里没有 tenant，先按单号定位。
    pub fn getAppOrderByNoAny(self: *AppsStore, order_no: []const u8) !?AppOrderRow {
        const preds = self.client.app_order.predicates;
        var e = (try crud.first(self.client.app_order, .{preds.order_noEQ(.{ .string = order_no })})) orelse return null;
        defer self.client.app_order.deinitRow(&e);
        return try self.dupOrder(e);
    }

    pub fn getAppOrderByNo(self: *AppsStore, tenant_id: i64, order_no: []const u8) !?AppOrderRow {
        return self.getAppOrderByNoOn(self.client, tenant_id, order_no);
    }

    pub fn getAppOrderByNoOn(self: *AppsStore, client: anytype, tenant_id: i64, order_no: []const u8) !?AppOrderRow {
        const preds = client.app_order.predicates;
        var e = (try crud.first(client.app_order, .{
            preds.tenant_idEQ(.{ .int = tenant_id }),
            preds.order_noEQ(.{ .string = order_no }),
        })) orelse return null;
        defer client.app_order.deinitRow(&e);
        return try self.dupOrder(e);
    }

    /// pending → paid 的 CAS；返回 true 表示本次真正完成了状态迁移（幂等）。
    pub fn markAppOrderPaid(self: *AppsStore, tenant_id: i64, order_no: []const u8, now: i64) !bool {
        return self.markAppOrderPaidOn(self.client, tenant_id, order_no, now);
    }

    pub fn markAppOrderPaidOn(_: *AppsStore, client: anytype, tenant_id: i64, order_no: []const u8, now: i64) !bool {
        const preds = client.app_order.predicates;
        const n = try crud.update(client.app_order, .{
            .status = "paid",
            .paid_at = now,
            .updated_at = now,
        }, .{
            preds.tenant_idEQ(.{ .int = tenant_id }),
            preds.order_noEQ(.{ .string = order_no }),
            preds.statusEQ(.{ .string = "pending" }),
        });
        return n > 0;
    }

    /// pending → closed 的 CAS（用户取消 / 过期清理）。返回 true 表示本次真正关闭。
    pub fn closeAppOrder(self: *AppsStore, tenant_id: i64, order_no: []const u8, now: i64) !bool {
        const preds = self.client.app_order.predicates;
        const n = try crud.update(self.client.app_order, .{
            .status = "closed",
            .updated_at = now,
        }, .{
            preds.tenant_idEQ(.{ .int = tenant_id }),
            preds.order_noEQ(.{ .string = order_no }),
            preds.statusEQ(.{ .string = "pending" }),
        });
        return n > 0;
    }

    pub fn listAppOrders(self: *AppsStore, tenant_id: i64, slug: []const u8) ![]AppOrderRow {
        var q = self.client.app_order.Query();
        defer q.deinit();
        const preds = self.client.app_order.predicates;
        _ = try q.Where(.{
            preds.tenant_idEQ(.{ .int = tenant_id }),
            preds.slugEQ(.{ .string = slug }),
        });
        _ = try q.OrderBy(&[_]zent.sql.Order{zent.sql.OrderDesc("id")});
        var paged = try q.paged(1, 100);
        defer paged.deinit();
        var out = try self.allocator.alloc(AppOrderRow, paged.items.items.len);
        var n: usize = 0;
        errdefer {
            for (out[0..n]) |r| r.free(self.allocator);
            self.allocator.free(out);
        }
        for (paged.items.items) |e| {
            out[n] = try self.dupOrder(e);
            n += 1;
        }
        return out;
    }

    // ── App 市场（平台级目录 + 租户评分）──────────────────────

    fn dupMarketItem(self: *AppsStore, e: anytype) !MarketItemRow {
        const slug = try self.allocator.dupe(u8, e.slug);
        errdefer self.allocator.free(slug);
        const name = try self.allocator.dupe(u8, e.name);
        errdefer self.allocator.free(name);
        const summary = try self.allocator.dupe(u8, e.summary);
        errdefer self.allocator.free(summary);
        const description = try self.allocator.dupe(u8, e.description);
        errdefer self.allocator.free(description);
        const category = try self.allocator.dupe(u8, e.category);
        errdefer self.allocator.free(category);
        const author = try self.allocator.dupe(u8, e.author);
        errdefer self.allocator.free(author);
        const version = try self.allocator.dupe(u8, e.version);
        errdefer self.allocator.free(version);
        const icon = try self.allocator.dupe(u8, e.icon);
        errdefer self.allocator.free(icon);
        const homepage = try self.allocator.dupe(u8, e.homepage);
        errdefer self.allocator.free(homepage);
        return .{
            .id = e.id,
            .slug = slug,
            .name = name,
            .summary = summary,
            .description = description,
            .category = category,
            .author = author,
            .version = version,
            .icon = icon,
            .homepage = homepage,
            .price_cents = e.price_cents,
            .installs = e.installs,
            .rating_sum = e.rating_sum,
            .rating_count = e.rating_count,
            .published = e.published,
            .created_at = e.created_at orelse 0,
            .updated_at = e.updated_at orelse 0,
        };
    }

    pub fn listMarketItems(self: *AppsStore) ![]MarketItemRow {
        var q = self.client.app_market_item.Query();
        defer q.deinit();
        _ = try q.OrderBy(&[_]zent.sql.Order{zent.sql.OrderDesc("installs")});
        var paged = try q.paged(1, 500);
        defer paged.deinit();
        var out = try self.allocator.alloc(MarketItemRow, paged.items.items.len);
        var n: usize = 0;
        errdefer {
            for (out[0..n]) |r| r.free(self.allocator);
            self.allocator.free(out);
        }
        for (paged.items.items) |e| {
            out[n] = try self.dupMarketItem(e);
            n += 1;
        }
        return out;
    }

    pub fn getMarketItem(self: *AppsStore, slug: []const u8) !?MarketItemRow {
        const preds = self.client.app_market_item.predicates;
        var e = (try crud.first(self.client.app_market_item, .{preds.slugEQ(.{ .string = slug })})) orelse return null;
        defer self.client.app_market_item.deinitRow(&e);
        return try self.dupMarketItem(e);
    }

    pub fn upsertMarketItem(self: *AppsStore, in: MarketItemInput, now: i64) !i64 {
        if (try self.getMarketItem(in.slug)) |row| {
            defer row.free(self.allocator);
            const preds = self.client.app_market_item.predicates;
            _ = try crud.update(self.client.app_market_item, .{
                .name = in.name,
                .summary = in.summary,
                .description = in.description,
                .category = in.category,
                .author = in.author,
                .version = in.version,
                .icon = in.icon,
                .homepage = in.homepage,
                .price_cents = in.price_cents,
                .published = in.published,
                .updated_at = now,
            }, .{preds.idEQ(.{ .int = row.id })});
            return row.id;
        }
        var row = try crud.create(self.client.app_market_item, .{
            .tenant_id = 0,
            .slug = in.slug,
            .name = in.name,
            .summary = in.summary,
            .description = in.description,
            .category = in.category,
            .author = in.author,
            .version = in.version,
            .icon = in.icon,
            .homepage = in.homepage,
            .price_cents = in.price_cents,
            .installs = 0,
            .rating_sum = 0,
            .rating_count = 0,
            .published = in.published,
            .created_at = now,
            .updated_at = now,
        });
        defer self.client.app_market_item.deinitRow(&row);
        return row.id;
    }

    /// 安装量 +1（市场里有该 slug 才计）。
    pub fn bumpMarketInstalls(self: *AppsStore, slug: []const u8, now: i64) !void {
        if (try self.getMarketItem(slug)) |row| {
            defer row.free(self.allocator);
            const preds = self.client.app_market_item.predicates;
            _ = try crud.update(self.client.app_market_item, .{
                .installs = row.installs + 1,
                .updated_at = now,
            }, .{preds.idEQ(.{ .int = row.id })});
        }
    }

    pub fn addMarketRatingSum(self: *AppsStore, slug: []const u8, sum_delta: i64, count_delta: i64, now: i64) !void {
        if (try self.getMarketItem(slug)) |row| {
            defer row.free(self.allocator);
            const preds = self.client.app_market_item.predicates;
            const new_sum: i64 = if (row.rating_sum + sum_delta < 0) 0 else row.rating_sum + sum_delta;
            const new_count: i64 = if (row.rating_count + count_delta < 0) 0 else row.rating_count + count_delta;
            _ = try crud.update(self.client.app_market_item, .{
                .rating_sum = new_sum,
                .rating_count = new_count,
                .updated_at = now,
            }, .{preds.idEQ(.{ .int = row.id })});
        }
    }

    pub fn getMarketRating(self: *AppsStore, tenant_id: i64, slug: []const u8) !?MarketRatingRow {
        const preds = self.client.app_market_rating.predicates;
        var e = (try crud.first(self.client.app_market_rating, .{
            preds.tenant_idEQ(.{ .int = tenant_id }),
            preds.slugEQ(.{ .string = slug }),
        })) orelse return null;
        defer self.client.app_market_rating.deinitRow(&e);
        return .{
            .id = e.id,
            .tenant_id = e.tenant_id,
            .slug = try self.allocator.dupe(u8, e.slug),
            .stars = e.stars,
            .comment = try self.allocator.dupe(u8, e.comment),
            .reply = try self.allocator.dupe(u8, e.reply),
            .reply_at = e.reply_at,
            .hidden = e.hidden,
            .created_at = e.created_at orelse 0,
            .updated_at = e.updated_at orelse 0,
        };
    }

    pub fn insertMarketRating(self: *AppsStore, tenant_id: i64, slug: []const u8, stars: i64, comment: []const u8, now: i64) !i64 {
        var row = try crud.create(self.client.app_market_rating, .{
            .tenant_id = tenant_id,
            .slug = slug,
            .stars = stars,
            .comment = comment,
            .created_at = now,
            .updated_at = now,
        });
        defer self.client.app_market_rating.deinitRow(&row);
        return row.id;
    }

    pub fn updateMarketRating(self: *AppsStore, id: i64, stars: i64, comment: []const u8, now: i64) !void {
        const preds = self.client.app_market_rating.predicates;
        _ = try crud.update(self.client.app_market_rating, .{
            .stars = stars,
            .comment = comment,
            .updated_at = now,
        }, .{preds.idEQ(.{ .int = id })});
    }

    pub fn listMarketRatings(self: *AppsStore, slug: []const u8, limit: usize) ![]MarketRatingRow {
        var q = self.client.app_market_rating.Query();
        defer q.deinit();
        const preds = self.client.app_market_rating.predicates;
        _ = try q.Where(.{preds.slugEQ(.{ .string = slug })});
        _ = try q.OrderBy(&[_]zent.sql.Order{zent.sql.OrderDesc("id")});
        var paged = try q.paged(1, limit);
        defer paged.deinit();
        var out = try self.allocator.alloc(MarketRatingRow, paged.items.items.len);
        var n: usize = 0;
        errdefer {
            for (out[0..n]) |r| r.free(self.allocator);
            self.allocator.free(out);
        }
        for (paged.items.items) |e| {
            out[n] = .{
                .id = e.id,
                .tenant_id = e.tenant_id,
                .slug = try self.allocator.dupe(u8, e.slug),
                .stars = e.stars,
                .comment = try self.allocator.dupe(u8, e.comment),
                .reply = try self.allocator.dupe(u8, e.reply),
                .reply_at = e.reply_at,
                .hidden = e.hidden,
                .created_at = e.created_at orelse 0,
                .updated_at = e.updated_at orelse 0,
            };
            n += 1;
        }
        return out;
    }

    pub fn setMarketPublished(self: *AppsStore, slug: []const u8, published: bool, now: i64) !usize {
        const preds = self.client.app_market_item.predicates;
        return crud.update(self.client.app_market_item, .{
            .published = published,
            .updated_at = now,
        }, .{preds.slugEQ(.{ .string = slug })});
    }

    pub fn getMarketRatingById(self: *AppsStore, id: i64) !?MarketRatingRow {
        const preds = self.client.app_market_rating.predicates;
        var e = (try crud.first(self.client.app_market_rating, .{preds.idEQ(.{ .int = id })})) orelse return null;
        defer self.client.app_market_rating.deinitRow(&e);
        return .{
            .id = e.id,
            .tenant_id = e.tenant_id,
            .slug = try self.allocator.dupe(u8, e.slug),
            .stars = e.stars,
            .comment = try self.allocator.dupe(u8, e.comment),
            .reply = try self.allocator.dupe(u8, e.reply),
            .reply_at = e.reply_at,
            .hidden = e.hidden,
            .created_at = e.created_at orelse 0,
            .updated_at = e.updated_at orelse 0,
        };
    }

    pub fn setMarketRatingReply(self: *AppsStore, id: i64, reply: []const u8, now: i64) !void {
        const preds = self.client.app_market_rating.predicates;
        _ = try crud.update(self.client.app_market_rating, .{
            .reply = reply,
            .reply_at = now,
            .updated_at = now,
        }, .{preds.idEQ(.{ .int = id })});
    }

    pub fn setMarketRatingHidden(self: *AppsStore, id: i64, hidden: bool, now: i64) !void {
        const preds = self.client.app_market_rating.predicates;
        _ = try crud.update(self.client.app_market_rating, .{
            .hidden = hidden,
            .updated_at = now,
        }, .{preds.idEQ(.{ .int = id })});
    }

    pub fn deleteMarketRating(self: *AppsStore, id: i64) !void {
        const preds = self.client.app_market_rating.predicates;
        _ = try crud.delete(self.client.app_market_rating, .{preds.idEQ(.{ .int = id })});
    }

    // ── App module 启停状态（manifest.modules[]）──────────────

    pub fn getModuleState(self: *AppsStore, tenant_id: i64, slug: []const u8, module_name: []const u8) !?[]u8 {
        const preds = self.client.app_module_state.predicates;
        var e = (try crud.first(self.client.app_module_state, .{
            preds.tenant_idEQ(.{ .int = tenant_id }),
            preds.slugEQ(.{ .string = slug }),
            preds.moduleEQ(.{ .string = module_name }),
        })) orelse return null;
        defer self.client.app_module_state.deinitRow(&e);
        return try self.allocator.dupe(u8, e.status);
    }

    /// 无状态行 = 默认启用。
    pub fn isModuleEnabled(self: *AppsStore, tenant_id: i64, slug: []const u8, module_name: []const u8) !bool {
        const st = (try self.getModuleState(tenant_id, slug, module_name)) orelse return true;
        defer self.allocator.free(st);
        return std.mem.eql(u8, st, "active");
    }

    pub fn setModuleState(self: *AppsStore, tenant_id: i64, slug: []const u8, module_name: []const u8, status: []const u8, now: i64) !void {
        const cur = try self.getModuleState(tenant_id, slug, module_name);
        if (cur) |st| {
            self.allocator.free(st);
            const preds = self.client.app_module_state.predicates;
            _ = try crud.update(self.client.app_module_state, .{
                .status = status,
                .updated_at = now,
            }, .{
                preds.tenant_idEQ(.{ .int = tenant_id }),
                preds.slugEQ(.{ .string = slug }),
                preds.moduleEQ(.{ .string = module_name }),
            });
            return;
        }
        var row = try crud.create(self.client.app_module_state, .{
            .tenant_id = tenant_id,
            .slug = slug,
            .module = module_name,
            .status = status,
            .created_at = now,
            .updated_at = now,
        });
        self.client.app_module_state.deinitRow(&row);
    }

    pub fn deleteModuleStates(self: *AppsStore, tenant_id: i64, slug: []const u8) !void {
        const preds = self.client.app_module_state.predicates;
        _ = try crud.delete(self.client.app_module_state, .{
            preds.tenant_idEQ(.{ .int = tenant_id }),
            preds.slugEQ(.{ .string = slug }),
        });
    }

    /// 该 App 所有 AppModuleState.module 名字（升级后清理已删 module 用）。
    pub fn listModuleStateNames(self: *AppsStore, tenant_id: i64, slug: []const u8) ![][]u8 {
        var q = self.client.app_module_state.Query();
        defer q.deinit();
        const preds = self.client.app_module_state.predicates;
        _ = try q.Where(.{
            preds.tenant_idEQ(.{ .int = tenant_id }),
            preds.slugEQ(.{ .string = slug }),
        });
        var paged = try q.paged(1, 200);
        defer paged.deinit();
        var out = try self.allocator.alloc([]u8, paged.items.items.len);
        var n: usize = 0;
        errdefer {
            for (out[0..n]) |x| self.allocator.free(x);
            self.allocator.free(out);
        }
        for (paged.items.items) |e| {
            out[n] = try self.allocator.dupe(u8, e.module);
            n += 1;
        }
        return out;
    }

    pub fn deleteModuleState(self: *AppsStore, tenant_id: i64, slug: []const u8, module_name: []const u8) !void {
        const preds = self.client.app_module_state.predicates;
        _ = try crud.delete(self.client.app_module_state, .{
            preds.tenant_idEQ(.{ .int = tenant_id }),
            preds.slugEQ(.{ .string = slug }),
            preds.moduleEQ(.{ .string = module_name }),
        });
    }

    // ── Bridge Idempotency-Key 缓存（tenant × slug × capability × key）──

    pub const IdempotencyRow = struct {
        id: i64,
        result_json: []const u8,
        created_at: i64,

        pub fn free(self: IdempotencyRow, allocator: std.mem.Allocator) void {
            allocator.free(self.result_json);
        }
    };

    /// 命中已存的写能力响应 data JSON；没有 → null。
    pub fn getIdempotency(self: *AppsStore, tenant_id: i64, slug: []const u8, capability: []const u8, key: []const u8) !?IdempotencyRow {
        const preds = self.client.app_bridge_idempotency.predicates;
        var e = (try crud.first(self.client.app_bridge_idempotency, .{
            preds.tenant_idEQ(.{ .int = tenant_id }),
            preds.slugEQ(.{ .string = slug }),
            preds.capabilityEQ(.{ .string = capability }),
            preds.keyEQ(.{ .string = key }),
        })) orelse return null;
        defer self.client.app_bridge_idempotency.deinitRow(&e);
        return .{
            .id = e.id,
            .result_json = try self.allocator.dupe(u8, e.result_json),
            .created_at = e.created_at orelse 0,
        };
    }

    /// 记下写能力第一次成功执行的响应 data JSON。
    pub fn putIdempotency(self: *AppsStore, tenant_id: i64, slug: []const u8, capability: []const u8, key: []const u8, result_json: []const u8, now: i64) !i64 {
        var row = try crud.create(self.client.app_bridge_idempotency, .{
            .tenant_id = tenant_id,
            .slug = slug,
            .capability = capability,
            .key = key,
            .result_json = result_json,
            .created_at = now,
            .updated_at = now,
        });
        defer self.client.app_bridge_idempotency.deinitRow(&row);
        return row.id;
    }
};
