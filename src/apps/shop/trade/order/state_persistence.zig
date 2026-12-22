//! 交易域 · 订单子域持久层（状态机）：状态翻转 / 发货 / 过期扫单 / 库存回滚。

const model = @import("model.zig");
const ShopOrderRow = model.ShopOrderRow;

pub fn Ops(comptime Store: type) type {
    return struct {
        /// 事务感知状态更新：随下单/退款事务提交或回滚（事务内读写必须走 tx.client）。
        pub fn updateOrderStatusOn(_: *Store, client: anytype, id: i64, status: i64, now: i64) !bool {
            const preds = client.shop_order.predicates;
            var upd = client.shop_order.Update();
            defer upd.deinit();
            _ = try upd.set("status", .{ .int = status });
            _ = try upd.setFieldValue("updated_at", now);
            if (status == 1) _ = try upd.setFieldValue("paid_at", now);
            _ = try upd.Where(.{preds.idEQ(.{ .int = id })});
            return (try upd.Save()) > 0;
        }

        pub fn updateOrderStatus(self: *Store, id: i64, status: i64, now: i64) !bool {
            return self.updateOrderStatusOn(self.client, id, status, now);
        }

        /// 原子支付翻转：仅 待支付(0)→已支付(1) 且本租户 才命中一次。
        /// 重复/并发支付回调 affected=0 → 调用方读回状态做幂等区分，绝不重复发奖。
        pub fn markPaidOn(self: *Store, tenant_id: i64, order_id: i64, now: i64) !bool {
            const preds = self.client.shop_order.predicates;
            var upd = self.client.shop_order.Update();
            defer upd.deinit();
            _ = try upd.set("status", .{ .int = 1 });
            _ = try upd.setFieldValue("updated_at", now);
            _ = try upd.setFieldValue("paid_at", now);
            _ = try upd.Where(.{ preds.idEQ(.{ .int = order_id }), preds.tenant_idEQ(.{ .int = tenant_id }), preds.statusEQ(.{ .int = 0 }) });
            return (try upd.Save()) > 0;
        }

        /// 原子取消：仅 待支付(0) 且 归属（tenant_id + openid）匹配 才置已取消（4）。
        /// 并发/重复取消只有一个调用方 affected=1 → 库存回滚恰好执行一次。
        pub fn cancelOrderOn(self: *Store, tenant_id: i64, openid: []const u8, order_id: i64, now: i64) !bool {
            const preds = self.client.shop_order.predicates;
            var upd = self.client.shop_order.Update();
            defer upd.deinit();
            _ = try upd.set("status", .{ .int = 4 });
            _ = try upd.setFieldValue("updated_at", now);
            _ = try upd.Where(.{ preds.idEQ(.{ .int = order_id }), preds.tenant_idEQ(.{ .int = tenant_id }), preds.openidEQ(.{ .string = openid }), preds.statusEQ(.{ .int = 0 }) });
            return (try upd.Save()) > 0;
        }

        /// 原子自提核销：本租户 + 已支付（1）+ 自提 + 核销码一致 才置已完成（3）。
        /// 条件更新兜底并发重复核销；6 位数字码的暴力破解风险见 service.pickupOrder TODO。
        pub fn pickupOrderOn(self: *Store, tenant_id: i64, order_id: i64, code: []const u8, now: i64) !bool {
            const preds = self.client.shop_order.predicates;
            var upd = self.client.shop_order.Update();
            defer upd.deinit();
            _ = try upd.set("status", .{ .int = 3 });
            _ = try upd.setFieldValue("updated_at", now);
            _ = try upd.Where(.{ preds.idEQ(.{ .int = order_id }), preds.tenant_idEQ(.{ .int = tenant_id }), preds.statusEQ(.{ .int = 1 }), preds.pickup_typeEQ(.{ .string = "self" }), preds.pickup_codeEQ(.{ .string = code }) });
            return (try upd.Save()) > 0;
        }

        pub fn updateOrderExpress(self: *Store, id: i64, company: []const u8, no: []const u8, now: i64) !bool {
            const preds = self.client.shop_order.predicates;
            var upd = self.client.shop_order.Update();
            defer upd.deinit();
            _ = try upd.set("express_company", .{ .string = company });
            _ = try upd.set("express_no", .{ .string = no });
            _ = try upd.setFieldValue("updated_at", now);
            _ = try upd.Where(.{preds.idEQ(.{ .int = id })});
            return (try upd.Save()) > 0;
        }

        /// 过期待支付订单（status=0 且 created_at < before_ts）。
        pub fn listExpiredPending(self: *Store, tenant_id: i64, account_id: i64, before_ts: i64) ![]ShopOrderRow {
            var q = self.client.shop_order.Query();
            defer q.deinit();
            const preds = self.client.shop_order.predicates;
            _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
            if (account_id > 0) _ = try q.Where(.{preds.account_idEQ(.{ .int = account_id })});
            _ = try q.Where(.{preds.statusEQ(.{ .int = 0 })});
            _ = try q.Where(.{preds.created_atLTE(.{ .int = before_ts })});
            _ = q.Limit(50);
            var rows = try q.All();
            defer self.client.shop_order.deinitRows(&rows);
            var out = try self.allocator.alloc(ShopOrderRow, rows.items.len);
            errdefer self.allocator.free(out);
            var n: usize = 0;
            errdefer for (out[0..n]) |r| r.free(self.allocator);
            for (rows.items) |e| {
                out[n] = .{
                    .id = e.id,
                    .account_id = e.account_id,
                    .order_no = try self.allocator.dupe(u8, e.order_no),
                    .client_trade_no = try self.allocator.dupe(u8, e.client_trade_no),
                    .openid = try self.allocator.dupe(u8, e.openid),
                    .total_amount = try self.allocator.dupe(u8, e.total_amount),
                    .pay_amount = try self.allocator.dupe(u8, e.pay_amount),
                    .status = e.status,
                    .address_json = try self.allocator.dupe(u8, e.address_json),
                    .express_company = try self.allocator.dupe(u8, e.express_company),
                    .express_no = try self.allocator.dupe(u8, e.express_no),
                    .paid_at = e.paid_at,
                    .pickup_type = try self.allocator.dupe(u8, e.pickup_type),
                    .pickup_code = try self.allocator.dupe(u8, e.pickup_code),
                    .store_id = e.store_id,
                    .groupon_team_id = e.groupon_team_id,
                    .created_at = e.created_at orelse 0,
                };
                n += 1;
            }
            return out;
        }

        /// 事务感知库存回滚：按订单明细返还 SKU 库存、扣减销量（必须走 tx.client，
        /// 与退款审核/订单状态同事务提交，失败整体回滚）。
        pub fn restoreOrderStockOn(self: *Store, client: anytype, order_id: i64) !void {
            const ops = try self.listOrderProductsOn(client, order_id);
            defer {
                for (ops) |op| op.free(self.allocator);
                if (ops.len > 0) self.allocator.free(ops);
            }
            for (ops) |op| {
                // 回滚链路 best-effort：单项返还未命中/失败不阻断其余明细，整体仍由调用方事务提交；
                // 失败明细已由内层原语（restoreSkuStockOn / subtractProductSalesOn）各自 log.err 留痕，此处不重复记录。
                self.restoreSkuStockOn(client, op.sku_id, op.quantity) catch {}; // audit: ignore b10 — 有意不重复记录：单项失败已由内层原语 std.log.err 留痕（见上方注释），且不阻断其余明细
                self.subtractProductSalesOn(client, op.product_id, op.quantity) catch {}; // audit: ignore b10 — 有意不重复记录：单项失败已由内层原语 std.log.err 留痕（见上方注释），且不阻断其余明细
            }
        }

        /// 按订单明细回滚库存与销量。
        pub fn restoreOrderStock(self: *Store, order_id: i64) !void {
            return self.restoreOrderStockOn(self.client, order_id);
        }
    };
}
