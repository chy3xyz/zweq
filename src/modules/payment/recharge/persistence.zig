//! recharge 子域存储：充值订单建读查 / 状态翻转 / 分页列表（PaymentStore 的 Ops 方法组，方法体逐字搬运）。

const std = @import("std");
const zent = @import("zent");
const persist = @import("../../../payment_persistence.zig");
const db_mod = @import("../../../db.zig");
const RechargeOrderRow = persist.RechargeOrderRow;
const RechargeOrderListResult = persist.RechargeOrderListResult;

pub fn Ops(comptime Store: type) type {
    return struct {
        fn dupOrder(self: *Store, e: anytype) !RechargeOrderRow {
            const order_no = try self.allocator.dupe(u8, e.order_no);
            errdefer self.allocator.free(order_no);
            const amount = try self.allocator.dupe(u8, e.amount);
            errdefer self.allocator.free(amount);
            const channel = try self.allocator.dupe(u8, e.channel);
            errdefer self.allocator.free(channel);
            const status = try self.allocator.dupe(u8, e.status);
            errdefer self.allocator.free(status);
            return .{
                .id = e.id,
                .tenant_id = e.tenant_id,
                .account_id = e.account_id,
                .order_no = order_no,
                .fan_id = e.fan_id,
                .amount = amount,
                .channel = channel,
                .status = status,
                .paid_at = e.paid_at,
                .created_at = e.created_at orelse 0,
            };
        }

        // ── RechargeOrder ─────────────────────────────────────────────

        pub fn createOrder(self: *Store, tenant_id: i64, account_id: i64, order_no: []const u8, fan_id: i64, amount: i64, channel: []const u8, now: i64) !i64 {
            const amount_str = try std.fmt.allocPrint(self.allocator, "{d}", .{amount});
            defer self.allocator.free(amount_str);
            var b = try self.client.recharge_order.Create();
            defer b.deinit();
            _ = try b.setFieldValue("tenant_id", tenant_id);
            _ = try b.setFieldValue("account_id", account_id);
            _ = try b.setFieldValue("order_no", order_no);
            _ = try b.setFieldValue("fan_id", fan_id);
            _ = try b.setFieldValue("amount", amount_str);
            _ = try b.setFieldValue("channel", channel);
            _ = try b.setFieldValue("status", "pending");
            _ = try b.setFieldValue("paid_at", @as(i64, 0));
            _ = try b.setFieldValue("created_at", now);
            _ = try b.setFieldValue("updated_at", now);
            var row = try b.Save();
            defer self.client.recharge_order.deinitRow(&row);
            return row.id;
        }

        /// Look up an order by order_no without a tenant filter — used by the
        /// WeChat Pay notify (the notify body carries no tenant id).
        pub fn getOrderByNoAny(self: *Store, order_no: []const u8) !?RechargeOrderRow {
            var q = self.client.recharge_order.Query();
            defer q.deinit();
            const preds = self.client.recharge_order.predicates;
            _ = try q.Where(.{preds.order_noEQ(.{ .string = order_no })});
            _ = q.Limit(1);
            const entity_opt = try q.First();
            var entity = entity_opt orelse return null;
            defer self.client.recharge_order.deinitRow(&entity);
            return try dupOrder(self, entity);
        }

        pub fn getOrderByNo(self: *Store, tenant_id: i64, order_no: []const u8) !?RechargeOrderRow {
            return self.getOrderByNoOn(self.client, tenant_id, order_no);
        }

        /// 事务感知读取，见 `getOrderByNo`。
        pub fn getOrderByNoOn(self: *Store, client: anytype, tenant_id: i64, order_no: []const u8) !?RechargeOrderRow {
            var q = client.recharge_order.Query();
            defer q.deinit();
            const preds = client.recharge_order.predicates;
            _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
            _ = try q.Where(.{preds.order_noEQ(.{ .string = order_no })});
            _ = q.Limit(1);
            const entity_opt = try q.First();
            var entity = entity_opt orelse return null;
            defer client.recharge_order.deinitRow(&entity);
            return try dupOrder(self, entity);
        }

        /// Atomically flip a pending order to paid. Returns false when the order
        /// was not pending (idempotency guard for duplicate payment notifies).
        pub fn markOrderPaid(self: *Store, tenant_id: i64, order_no: []const u8, now: i64) !bool {
            return self.markOrderPaidOn(self.client, tenant_id, order_no, now);
        }

        /// 事务感知版本，见 `markOrderPaid`。状态守卫放进 WHERE（条件更新
        /// status='pending'），由数据库保证并发回调只有一个能翻转成功；
        /// affected 为 0 表示订单不存在或非 pending（重复回调），由调用方按幂等成功处理。
        pub fn markOrderPaidOn(_: *Store, client: anytype, tenant_id: i64, order_no: []const u8, now: i64) !bool {
            const preds = client.recharge_order.predicates;
            var upd = client.recharge_order.Update();
            defer upd.deinit();
            _ = try upd.set("status", .{ .string = "paid" });
            _ = try upd.setFieldValue("paid_at", now);
            _ = try upd.setFieldValue("updated_at", now);
            _ = try upd.Where(.{
                preds.tenant_idEQ(.{ .int = tenant_id }),
                preds.order_noEQ(.{ .string = order_no }),
                preds.statusEQ(.{ .string = "pending" }),
            });
            const affected = try upd.Save();
            return affected > 0;
        }

        /// 充值订单分页列表。带请求预算的版本见 listOrdersBudget。
        pub fn listOrders(self: *Store, page: usize, page_size: usize, tenant_id: i64, account_id: i64) !RechargeOrderListResult {
            return self.listOrdersBudget(page, page_size, tenant_id, account_id, null);
        }

        /// listOrders 的请求预算版：budget_ms 为 ctx.deadline_ms（null = 无界）。
        /// deadline 盖进 builder 后由 zent 驱动在池等待/语句执行两侧强制执行
        /// （sqlite busy_timeout+progress handler / postgres statement_timeout），
        /// 超预算报 zent 的 PoolWaitTimeout/QueryTimeout。
        pub fn listOrdersBudget(self: *Store, page: usize, page_size: usize, tenant_id: i64, account_id: i64, budget_ms: ?i64) !RechargeOrderListResult {
            var q = self.client.recharge_order.Query();
            defer q.deinit();
            db_mod.applyDeadline(&q, budget_ms);
            const preds = self.client.recharge_order.predicates;
            _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
            _ = try q.Where(.{preds.account_idEQ(.{ .int = account_id })});
            _ = try q.OrderBy(&[_]zent.sql.Order{zent.sql.OrderDesc("id")});

            var paged = try q.paged(page, page_size);
            defer paged.deinit();

            var out = try self.allocator.alloc(RechargeOrderRow, paged.items.items.len);
            var n: usize = 0;
            errdefer {
                for (out[0..n]) |r| r.free(self.allocator);
                self.allocator.free(out);
            }
            for (paged.items.items) |e| {
                out[n] = try dupOrder(self, e);
                n += 1;
            }
            return .{ .items = out, .total = paged.total };
        }
    };
}
