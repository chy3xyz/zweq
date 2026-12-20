//! 交易域 · 退款子域持久层：创建 / 判定读 / 列表 / 审核翻转。

const std = @import("std");
const zent = @import("zent");
const crud = zent.crud_helpers;
const model = @import("model.zig");
const ShopRefundRow = model.ShopRefundRow;
const RefundListResult = model.RefundListResult;

pub fn Ops(comptime Store: type) type {
    return struct {
        // ── 退款 ──────────────────────────────────────────────

        pub fn createRefund(self: *Store, tenant_id: i64, account_id: i64, order_id: i64, openid: []const u8, reason: []const u8, amount: i64, now: i64) !i64 {
            const amount_str = try std.fmt.allocPrint(self.allocator, "{d}", .{amount});
            defer self.allocator.free(amount_str);
            var row = try crud.create(self.client.shop_refund, .{
                .tenant_id = tenant_id,
                .account_id = account_id,
                .order_id = order_id,
                .openid = openid,
                .reason = reason,
                .amount = amount_str,
                .status = 0,
                .created_at = now,
                .updated_at = now,
            });
            defer self.client.shop_refund.deinitRow(&row);
            return row.id;
        }

        pub fn getRefundByOrder(self: *Store, tenant_id: i64, order_id: i64) !?ShopRefundRow {
            var q = self.client.shop_refund.Query();
            defer q.deinit();
            const preds = self.client.shop_refund.predicates;
            _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
            _ = try q.Where(.{preds.order_idEQ(.{ .int = order_id })});
            const entity_opt = try q.First();
            var entity = entity_opt orelse return null;
            defer self.client.shop_refund.deinitRow(&entity);
            return .{
                .id = entity.id,
                .account_id = entity.account_id,
                .order_id = entity.order_id,
                .openid = try self.allocator.dupe(u8, entity.openid),
                .reason = try self.allocator.dupe(u8, entity.reason),
                .amount = try self.allocator.dupe(u8, entity.amount),
                .status = entity.status,
                .created_at = entity.created_at orelse 0,
            };
        }

        pub fn listRefunds(self: *Store, page: usize, page_size: usize, tenant_id: i64, account_id: i64, status: i64) !RefundListResult {
            var q = self.client.shop_refund.Query();
            defer q.deinit();
            const preds = self.client.shop_refund.predicates;
            _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
            if (account_id > 0) _ = try q.Where(.{preds.account_idEQ(.{ .int = account_id })});
            if (status >= 0) _ = try q.Where(.{preds.statusEQ(.{ .int = status })});
            _ = try q.OrderBy(&[_]zent.sql.Order{zent.sql.OrderDesc("created_at")});
            var paged = try q.paged(page, page_size);
            defer paged.deinit();
            var out = try self.allocator.alloc(ShopRefundRow, paged.items.items.len);
            var n: usize = 0;
            errdefer {
                for (out[0..n]) |r| r.free(self.allocator);
                self.allocator.free(out);
            }
            for (paged.items.items) |e| {
                out[n] = .{
                    .id = e.id,
                    .account_id = e.account_id,
                    .order_id = e.order_id,
                    .openid = try self.allocator.dupe(u8, e.openid),
                    .reason = try self.allocator.dupe(u8, e.reason),
                    .amount = try self.allocator.dupe(u8, e.amount),
                    .status = e.status,
                    .created_at = e.created_at orelse 0,
                };
                n += 1;
            }
            return .{ .items = out, .total = paged.total };
        }

        pub fn listRefundsByOpenid(self: *Store, page: usize, page_size: usize, tenant_id: i64, account_id: i64, openid: []const u8) !RefundListResult {
            var q = self.client.shop_refund.Query();
            defer q.deinit();
            const preds = self.client.shop_refund.predicates;
            _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
            if (account_id > 0) _ = try q.Where(.{preds.account_idEQ(.{ .int = account_id })});
            _ = try q.Where(.{preds.openidEQ(.{ .string = openid })});
            _ = try q.OrderBy(&[_]zent.sql.Order{zent.sql.OrderDesc("created_at")});
            var paged = try q.paged(page, page_size);
            defer paged.deinit();
            var out = try self.allocator.alloc(ShopRefundRow, paged.items.items.len);
            var n: usize = 0;
            errdefer {
                for (out[0..n]) |r| r.free(self.allocator);
                self.allocator.free(out);
            }
            for (paged.items.items) |e| {
                out[n] = .{
                    .id = e.id,
                    .account_id = e.account_id,
                    .order_id = e.order_id,
                    .openid = try self.allocator.dupe(u8, e.openid),
                    .reason = try self.allocator.dupe(u8, e.reason),
                    .amount = try self.allocator.dupe(u8, e.amount),
                    .status = e.status,
                    .created_at = e.created_at orelse 0,
                };
                n += 1;
            }
            return .{ .items = out, .total = paged.total };
        }

        /// 事务感知退款审核：仅 待审核(0)→终态(1/2) 命中一次；
        /// affected=0 即重复审核/并发审核 → 调用方幂等处理，绝不重复回滚库存。
        pub fn auditRefundOn(_: *Store, client: anytype, id: i64, status: i64, now: i64) !bool {
            const preds = client.shop_refund.predicates;
            var upd = client.shop_refund.Update();
            defer upd.deinit();
            _ = try upd.set("status", .{ .int = status });
            _ = try upd.setFieldValue("updated_at", now);
            _ = try upd.Where(.{ preds.idEQ(.{ .int = id }), preds.statusEQ(.{ .int = 0 }) });
            return (try upd.Save()) > 0;
        }

        pub fn auditRefund(self: *Store, id: i64, status: i64, now: i64) !bool {
            return self.auditRefundOn(self.client, id, status, now);
        }

        /// 事务感知读取：按 id 读退款单（审核幂等判定用）。
        pub fn getRefundByIdOn(self: *Store, client: anytype, id: i64) !?ShopRefundRow {
            const preds = client.shop_refund.predicates;
            var entity = (try crud.first(client.shop_refund, .{preds.idEQ(.{ .int = id })})) orelse return null;
            defer client.shop_refund.deinitRow(&entity);
            return .{
                .id = entity.id,
                .account_id = entity.account_id,
                .order_id = entity.order_id,
                .openid = try self.allocator.dupe(u8, entity.openid),
                .reason = try self.allocator.dupe(u8, entity.reason),
                .amount = try self.allocator.dupe(u8, entity.amount),
                .status = entity.status,
                .created_at = entity.created_at orelse 0,
            };
        }
    };
}
