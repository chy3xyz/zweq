//! App 持久层 · Bridge Idempotency-Key 缓存（tenant × slug × capability × key）：AppsStore 的 Ops(Store) 方法组（方法体逐字搬运）。

const std = @import("std");
const zent = @import("zent");
const crud = zent.crud_helpers;
const rows = @import("persistence_rows.zig");
const IdempotencyRow = rows.IdempotencyRow;

pub fn Ops(comptime Store: type) type {
    return struct {
        // ── Bridge Idempotency-Key 缓存（tenant × slug × capability × key）──

        /// 命中已存的写能力响应 data JSON；没有 → null。
        pub fn getIdempotency(self: *Store, tenant_id: i64, slug: []const u8, capability: []const u8, key: []const u8) !?IdempotencyRow {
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
        pub fn putIdempotency(self: *Store, tenant_id: i64, slug: []const u8, capability: []const u8, key: []const u8, result_json: []const u8, now: i64) !i64 {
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
}
