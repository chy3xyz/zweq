//! App 持久层 · 租户级配置（manifest.settings 取值）+ App module 启停状态：AppsStore 的 Ops(Store) 方法组（方法体逐字搬运）。

const std = @import("std");
const zent = @import("zent");
const crud = zent.crud_helpers;
const rows = @import("persistence_rows.zig");
const AppConfigRow = rows.AppConfigRow;

pub fn Ops(comptime Store: type) type {
    return struct {
        // ── Config（manifest.settings 的租户级取值）───────────────

        pub fn listConfigs(self: *Store, tenant_id: i64, slug: []const u8) ![]AppConfigRow {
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
                out[n] = try dupConfig(self, e);
                n += 1;
            }
            return out;
        }

        fn dupConfig(self: *Store, e: anytype) !AppConfigRow {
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
        pub fn setConfig(self: *Store, tenant_id: i64, slug: []const u8, config_key: []const u8, value: []const u8, now: i64) !i64 {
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

        // ── App module 启停状态（manifest.modules[]）──────────────

        pub fn getModuleState(self: *Store, tenant_id: i64, slug: []const u8, module_name: []const u8) !?[]u8 {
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
        pub fn isModuleEnabled(self: *Store, tenant_id: i64, slug: []const u8, module_name: []const u8) !bool {
            const st = (try self.getModuleState(tenant_id, slug, module_name)) orelse return true;
            defer self.allocator.free(st);
            return std.mem.eql(u8, st, "active");
        }

        pub fn setModuleState(self: *Store, tenant_id: i64, slug: []const u8, module_name: []const u8, status: []const u8, now: i64) !void {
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

        pub fn deleteModuleStates(self: *Store, tenant_id: i64, slug: []const u8) !void {
            const preds = self.client.app_module_state.predicates;
            _ = try crud.delete(self.client.app_module_state, .{
                preds.tenant_idEQ(.{ .int = tenant_id }),
                preds.slugEQ(.{ .string = slug }),
            });
        }

        /// 该 App 所有 AppModuleState.module 名字（升级后清理已删 module 用）。
        pub fn listModuleStateNames(self: *Store, tenant_id: i64, slug: []const u8) ![][]u8 {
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

        pub fn deleteModuleState(self: *Store, tenant_id: i64, slug: []const u8, module_name: []const u8) !void {
            const preds = self.client.app_module_state.predicates;
            _ = try crud.delete(self.client.app_module_state, .{
                preds.tenant_idEQ(.{ .int = tenant_id }),
                preds.slugEQ(.{ .string = slug }),
                preds.moduleEQ(.{ .string = module_name }),
            });
        }
    };
}
