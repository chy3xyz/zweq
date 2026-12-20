//! App 持久层 · App 订阅订单（在线支付 v3 的 pending → paid / closed 状态迁移与查询）：AppsStore 的 Ops(Store) 方法组（方法体逐字搬运）。

const zent = @import("zent");
const crud = zent.crud_helpers;
const rows = @import("persistence_rows.zig");
const AppOrderRow = rows.AppOrderRow;

pub fn Ops(comptime Store: type) type {
    return struct {
        // ── AppOrder（在线订阅订单）─────────────────────────────

        fn dupOrder(self: *Store, e: anytype) !AppOrderRow {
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

        pub fn createAppOrder(self: *Store, tenant_id: i64, slug: []const u8, plan_code: []const u8, order_no: []const u8, amount_cents: i64, days: i64, openid: []const u8, expires_at: i64, now: i64) !i64 {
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
        pub fn getAppOrderByNoAny(self: *Store, order_no: []const u8) !?AppOrderRow {
            const preds = self.client.app_order.predicates;
            var e = (try crud.first(self.client.app_order, .{preds.order_noEQ(.{ .string = order_no })})) orelse return null;
            defer self.client.app_order.deinitRow(&e);
            return try dupOrder(self, e);
        }

        pub fn getAppOrderByNo(self: *Store, tenant_id: i64, order_no: []const u8) !?AppOrderRow {
            return self.getAppOrderByNoOn(self.client, tenant_id, order_no);
        }

        pub fn getAppOrderByNoOn(self: *Store, client: anytype, tenant_id: i64, order_no: []const u8) !?AppOrderRow {
            const preds = client.app_order.predicates;
            var e = (try crud.first(client.app_order, .{
                preds.tenant_idEQ(.{ .int = tenant_id }),
                preds.order_noEQ(.{ .string = order_no }),
            })) orelse return null;
            defer client.app_order.deinitRow(&e);
            return try dupOrder(self, e);
        }

        /// pending → paid 的 CAS；返回 true 表示本次真正完成了状态迁移（幂等）。
        pub fn markAppOrderPaid(self: *Store, tenant_id: i64, order_no: []const u8, now: i64) !bool {
            return self.markAppOrderPaidOn(self.client, tenant_id, order_no, now);
        }

        pub fn markAppOrderPaidOn(_: *Store, client: anytype, tenant_id: i64, order_no: []const u8, now: i64) !bool {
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
        pub fn closeAppOrder(self: *Store, tenant_id: i64, order_no: []const u8, now: i64) !bool {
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

        pub fn listAppOrders(self: *Store, tenant_id: i64, slug: []const u8) ![]AppOrderRow {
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
                out[n] = try dupOrder(self, e);
                n += 1;
            }
            return out;
        }
    };
}
