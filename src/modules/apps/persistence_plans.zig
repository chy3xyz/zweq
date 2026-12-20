//! App 持久层 · 套餐 / 订阅 / 凭证：AppsStore 的 Ops(Store) 方法组（方法体逐字搬运）。

const zent = @import("zent");
const crud = zent.crud_helpers;
const rows = @import("persistence_rows.zig");
const AppPlanRow = rows.AppPlanRow;
const AppSubscriptionRow = rows.AppSubscriptionRow;
const AppReceiptRow = rows.AppReceiptRow;

pub fn Ops(comptime Store: type) type {
    return struct {
        // ── Plans ───────────────────────────────────────────────────

        pub fn getPlan(self: *Store, tenant_id: i64, slug: []const u8, code: []const u8) !?AppPlanRow {
            return self.getPlanOn(self.client, tenant_id, slug, code);
        }

        pub fn getPlanOn(self: *Store, client: anytype, tenant_id: i64, slug: []const u8, code: []const u8) !?AppPlanRow {
            const preds = client.app_plan.predicates;
            var e = (try crud.first(client.app_plan, .{
                preds.tenant_idEQ(.{ .int = tenant_id }),
                preds.slugEQ(.{ .string = slug }),
                preds.codeEQ(.{ .string = code }),
            })) orelse return null;
            defer client.app_plan.deinitRow(&e);
            return try dupPlan(self, e);
        }

        fn dupPlan(self: *Store, e: anytype) !AppPlanRow {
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

        pub fn upsertPlan(self: *Store, tenant_id: i64, slug: []const u8, code: []const u8, title: []const u8, price_cents: i64, days: i64, now: i64) !i64 {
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

        pub fn setPlanModules(self: *Store, tenant_id: i64, slug: []const u8, code: []const u8, modules: []const u8, now: i64) !void {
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

        pub fn listPlans(self: *Store, tenant_id: i64, slug: []const u8) ![]AppPlanRow {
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
                out[n] = try dupPlan(self, e);
                n += 1;
            }
            return out;
        }

        // ── Subscription ────────────────────────────────────────────

        pub fn getSubscription(self: *Store, tenant_id: i64, slug: []const u8) !?AppSubscriptionRow {
            return self.getSubscriptionOn(self.client, tenant_id, slug);
        }

        pub fn getSubscriptionOn(self: *Store, client: anytype, tenant_id: i64, slug: []const u8) !?AppSubscriptionRow {
            const preds = client.app_subscription.predicates;
            var e = (try crud.first(client.app_subscription, .{
                preds.tenant_idEQ(.{ .int = tenant_id }),
                preds.slugEQ(.{ .string = slug }),
            })) orelse return null;
            defer client.app_subscription.deinitRow(&e);
            return try dupSubscription(self, e);
        }

        fn dupSubscription(self: *Store, e: anytype) !AppSubscriptionRow {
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
            self: *Store,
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
            self: *Store,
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

        pub fn insertReceipt(self: *Store, tenant_id: i64, slug: []const u8, plan_code: []const u8, amount_cents: i64, days: i64, note: []const u8, now: i64) !i64 {
            return self.insertReceiptOn(self.client, tenant_id, slug, plan_code, amount_cents, days, note, now);
        }

        pub fn insertReceiptOn(_: *Store, client: anytype, tenant_id: i64, slug: []const u8, plan_code: []const u8, amount_cents: i64, days: i64, note: []const u8, now: i64) !i64 {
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

        pub fn listReceipts(self: *Store, tenant_id: i64, slug: []const u8) ![]AppReceiptRow {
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
                out[n] = try dupReceipt(self, e);
                n += 1;
            }
            return out;
        }

        fn dupReceipt(self: *Store, e: anytype) !AppReceiptRow {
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
    };
}
