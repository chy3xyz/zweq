//! App 持久层 · App 注册表 / 安装状态 / 迁移 / 清理：AppsStore 的 Ops(Store) 方法组（方法体逐字搬运）。

const zent = @import("zent");
const crud = zent.crud_helpers;
const rows = @import("persistence_rows.zig");
const AppRow = rows.AppRow;
const AppPage = rows.AppPage;

pub fn Ops(comptime Store: type) type {
    return struct {
        // ── App registry ────────────────────────────────────────────

        pub fn getApp(self: *Store, tenant_id: i64, slug: []const u8) !?AppRow {
            return self.getAppOn(self.client, tenant_id, slug);
        }

        /// 事务内版本：读写都走传入的 client（zent Client 或 TxClient.client）。
        pub fn getAppOn(self: *Store, client: anytype, tenant_id: i64, slug: []const u8) !?AppRow {
            const preds = client.app.predicates;
            var e = (try crud.first(client.app, .{
                preds.tenant_idEQ(.{ .int = tenant_id }),
                preds.slugEQ(.{ .string = slug }),
            })) orelse return null;
            defer client.app.deinitRow(&e);
            return try dupApp(self, e);
        }

        fn dupApp(self: *Store, e: anytype) !AppRow {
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
            self: *Store,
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

        pub fn setAppStatus(self: *Store, tenant_id: i64, slug: []const u8, status: []const u8, now: i64) !usize {
            const preds = self.client.app.predicates;
            return crud.update(self.client.app, .{ .status = status, .updated_at = now }, .{
                preds.tenant_idEQ(.{ .int = tenant_id }),
                preds.slugEQ(.{ .string = slug }),
            });
        }

        /// 安装状态机：更新 install_state / install_error（同时可改 status）。
        pub fn setInstallState(self: *Store, tenant_id: i64, slug: []const u8, state: []const u8, err_msg: []const u8, now: i64) !usize {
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
        pub fn isMigrationApplied(self: *Store, tenant_id: i64, slug: []const u8, name: []const u8) !bool {
            const preds = self.client.app_migration.predicates;
            var e = (try crud.first(self.client.app_migration, .{
                preds.tenant_idEQ(.{ .int = tenant_id }),
                preds.slugEQ(.{ .string = slug }),
                preds.nameEQ(.{ .string = name }),
            })) orelse return false;
            self.client.app_migration.deinitRow(&e);
            return true;
        }

        pub fn recordMigration(self: *Store, tenant_id: i64, slug: []const u8, name: []const u8, module_name: []const u8, now: i64) !i64 {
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
        pub fn execRaw(self: *Store, sql_text: []const u8) !void {
            _ = try self.client.driver.exec(sql_text, &.{});
        }

        pub fn deleteApp(self: *Store, tenant_id: i64, slug: []const u8) !void {
            const preds = self.client.app.predicates;
            _ = try crud.delete(self.client.app, .{
                preds.tenant_idEQ(.{ .int = tenant_id }),
                preds.slugEQ(.{ .string = slug }),
            });
        }

        /// 删 App 时连带清除地从属数据（套餐/订阅/凭证/配置/订单）。租户维度。
        pub fn purgeAppData(self: *Store, tenant_id: i64, slug: []const u8) !void {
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

        pub fn listApps(self: *Store, tenant_id: i64) ![]AppRow {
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
                out[n] = try dupApp(self, e);
                n += 1;
            }
            return out;
        }

        /// 分页版 listApps（total = 满足条件的总数）。
        pub fn listAppsPaged(self: *Store, tenant_id: i64, page: usize, page_size: usize) !AppPage {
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
                out[n] = try dupApp(self, e);
                n += 1;
            }
            return .{ .items = out, .total = @intCast(paged.total) };
        }
    };
}
