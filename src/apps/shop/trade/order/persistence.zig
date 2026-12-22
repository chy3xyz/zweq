//! 交易域 · 订单子域持久层：订单 / 明细的建读查（含事务感知读与请求预算列表）。

const std = @import("std");
const zent = @import("zent");
const crud = zent.crud_helpers;
const db_mod = @import("../../../../apps_core.zig").db;
const model = @import("model.zig");
const ShopOrderRow = model.ShopOrderRow;
const ShopOrderProductRow = model.ShopOrderProductRow;
const OrderListResult = model.OrderListResult;

pub fn Ops(comptime Store: type) type {
    return struct {
        // ── 订单 ──────────────────────────────────────────────────

        pub fn createOrder(self: *Store, tenant_id: i64, account_id: i64, order_no: []const u8, client_trade_no: []const u8, openid: []const u8, total_amount: i64, pay_amount: i64, address_json: []const u8, pickup_type: []const u8, pickup_code: []const u8, store_id: i64, groupon_team_id: i64, now: i64) !i64 {
            const total_amount_str = try std.fmt.allocPrint(self.allocator, "{d}", .{total_amount});
            defer self.allocator.free(total_amount_str);
            const pay_amount_str = try std.fmt.allocPrint(self.allocator, "{d}", .{pay_amount});
            defer self.allocator.free(pay_amount_str);
            var row = try crud.create(self.client.shop_order, .{
                .tenant_id = tenant_id,
                .account_id = account_id,
                .order_no = order_no,
                .client_trade_no = client_trade_no,
                .openid = openid,
                .total_amount = total_amount_str,
                .pay_amount = pay_amount_str,
                .status = 0,
                .address_json = address_json,
                .express_company = "",
                .express_no = "",
                .paid_at = 0,
                .pickup_type = pickup_type,
                .pickup_code = pickup_code,
                .store_id = store_id,
                .groupon_team_id = groupon_team_id,
                .created_at = now,
                .updated_at = now,
            });
            defer self.client.shop_order.deinitRow(&row);
            return row.id;
        }

        pub fn createOrderProduct(self: *Store, tenant_id: i64, account_id: i64, order_id: i64, o: anytype, now: i64) !i64 {
            const price = try std.fmt.allocPrint(self.allocator, "{d}", .{o.price});
            defer self.allocator.free(price);
            var row = try crud.create(self.client.shop_order_product, .{
                .tenant_id = tenant_id,
                .account_id = account_id,
                .order_id = order_id,
                .product_id = o.product_id,
                .sku_id = o.sku_id,
                .name = o.name,
                .image = o.image,
                .spec_json = o.spec_json,
                .price = price,
                .quantity = o.quantity,
                .created_at = now,
                .updated_at = now,
            });
            defer self.client.shop_order_product.deinitRow(&row);
            return row.id;
        }

        pub fn getByClientTradeNo(self: *Store, tenant_id: i64, client_trade_no: []const u8) !?ShopOrderRow {
            if (client_trade_no.len == 0) return null;
            var q = self.client.shop_order.Query();
            defer q.deinit();
            const preds = self.client.shop_order.predicates;
            _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
            _ = try q.Where(.{preds.client_trade_noEQ(.{ .string = client_trade_no })});
            const entity_opt = try q.First();
            var entity = entity_opt orelse return null;
            defer self.client.shop_order.deinitRow(&entity);
            return .{
                .id = entity.id,
                .account_id = entity.account_id,
                .order_no = try self.allocator.dupe(u8, entity.order_no),
                .client_trade_no = try self.allocator.dupe(u8, entity.client_trade_no),
                .openid = try self.allocator.dupe(u8, entity.openid),
                .pickup_type = try self.allocator.dupe(u8, entity.pickup_type),
                .pickup_code = try self.allocator.dupe(u8, entity.pickup_code),
                .store_id = entity.store_id,
                .groupon_team_id = entity.groupon_team_id,
                .total_amount = try self.allocator.dupe(u8, entity.total_amount),
                .pay_amount = try self.allocator.dupe(u8, entity.pay_amount),
                .status = entity.status,
                .address_json = try self.allocator.dupe(u8, entity.address_json),
                .express_company = try self.allocator.dupe(u8, entity.express_company),
                .express_no = try self.allocator.dupe(u8, entity.express_no),
                .paid_at = entity.paid_at,
                .created_at = entity.created_at orelse 0,
            };
        }

        pub fn getOrder(self: *Store, id: i64) !?ShopOrderRow {
            const preds = self.client.shop_order.predicates;
            var entity = (try crud.first(self.client.shop_order, .{preds.idEQ(.{ .int = id })})) orelse return null;
            defer self.client.shop_order.deinitRow(&entity);
            return .{
                .id = entity.id,
                .account_id = entity.account_id,
                .order_no = try self.allocator.dupe(u8, entity.order_no),
                .client_trade_no = try self.allocator.dupe(u8, entity.client_trade_no),
                .openid = try self.allocator.dupe(u8, entity.openid),
                .pickup_type = try self.allocator.dupe(u8, entity.pickup_type),
                .pickup_code = try self.allocator.dupe(u8, entity.pickup_code),
                .store_id = entity.store_id,
                .groupon_team_id = entity.groupon_team_id,
                .total_amount = try self.allocator.dupe(u8, entity.total_amount),
                .pay_amount = try self.allocator.dupe(u8, entity.pay_amount),
                .status = entity.status,
                .address_json = try self.allocator.dupe(u8, entity.address_json),
                .express_company = try self.allocator.dupe(u8, entity.express_company),
                .express_no = try self.allocator.dupe(u8, entity.express_no),
                .paid_at = entity.paid_at,
                .created_at = entity.created_at orelse 0,
            };
        }

        pub fn listOrders(self: *Store, page: usize, page_size: usize, tenant_id: i64, account_id: i64, openid: []const u8, status: i64, pickup_type: []const u8) !OrderListResult {
            return self.listOrdersBudget(page, page_size, tenant_id, account_id, openid, status, pickup_type, null);
        }

        /// listOrders 的请求预算版（budget_ms = ctx.deadline_ms，null = 无界）：
        /// deadline 盖进 zent builder，由驱动在池等待/语句执行两侧强制执行。
        pub fn listOrdersBudget(self: *Store, page: usize, page_size: usize, tenant_id: i64, account_id: i64, openid: []const u8, status: i64, pickup_type: []const u8, budget_ms: ?i64) !OrderListResult {
            var q = self.client.shop_order.Query();
            defer q.deinit();
            db_mod.applyDeadline(&q, budget_ms);
            const preds = self.client.shop_order.predicates;
            _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
            if (account_id > 0) _ = try q.Where(.{preds.account_idEQ(.{ .int = account_id })});
            if (openid.len > 0) _ = try q.Where(.{preds.openidEQ(.{ .string = openid })});
            if (status >= 0) _ = try q.Where(.{preds.statusEQ(.{ .int = status })});
            if (pickup_type.len > 0) _ = try q.Where(.{preds.pickup_typeEQ(.{ .string = pickup_type })});
            _ = try q.OrderBy(&[_]zent.sql.Order{zent.sql.OrderDesc("created_at")});
            var paged = try q.paged(page, page_size);
            defer paged.deinit();
            var out = try self.allocator.alloc(ShopOrderRow, paged.items.items.len);
            var n: usize = 0;
            errdefer {
                for (out[0..n]) |r| r.free(self.allocator);
                self.allocator.free(out);
            }
            for (paged.items.items) |e| {
                out[n] = .{
                    .id = e.id,
                    .account_id = e.account_id,
                    .order_no = try self.allocator.dupe(u8, e.order_no),
                    .client_trade_no = try self.allocator.dupe(u8, e.client_trade_no),
                    .openid = try self.allocator.dupe(u8, e.openid),
                    .pickup_type = try self.allocator.dupe(u8, e.pickup_type),
                    .pickup_code = try self.allocator.dupe(u8, e.pickup_code),
                    .store_id = e.store_id,
                    .groupon_team_id = e.groupon_team_id,
                    .total_amount = try self.allocator.dupe(u8, e.total_amount),
                    .pay_amount = try self.allocator.dupe(u8, e.pay_amount),
                    .status = e.status,
                    .address_json = try self.allocator.dupe(u8, e.address_json),
                    .express_company = try self.allocator.dupe(u8, e.express_company),
                    .express_no = try self.allocator.dupe(u8, e.express_no),
                    .paid_at = e.paid_at,
                    .created_at = e.created_at orelse 0,
                };
                n += 1;
            }
            return .{ .items = out, .total = paged.total };
        }

        /// 事务感知读取：传入 tx.client 时读取发生在同一事务内。
        pub fn listOrderProductsOn(self: *Store, client: anytype, order_id: i64) ![]ShopOrderProductRow {
            var q = client.shop_order_product.Query();
            defer q.deinit();
            const preds = client.shop_order_product.predicates;
            _ = try q.Where(.{preds.order_idEQ(.{ .int = order_id })});
            var rows = try q.All();
            defer client.shop_order_product.deinitRows(&rows);
            var out = try self.allocator.alloc(ShopOrderProductRow, rows.items.len);
            errdefer self.allocator.free(out);
            var n: usize = 0;
            errdefer for (out[0..n]) |r| r.free(self.allocator);
            for (rows.items) |e| {
                out[n] = .{
                    .id = e.id,
                    .order_id = e.order_id,
                    .product_id = e.product_id,
                    .sku_id = e.sku_id,
                    .name = try self.allocator.dupe(u8, e.name),
                    .image = try self.allocator.dupe(u8, e.image),
                    .spec_json = try self.allocator.dupe(u8, e.spec_json),
                    .price = try self.allocator.dupe(u8, e.price),
                    .quantity = e.quantity,
                    .created_at = e.created_at orelse 0,
                };
                n += 1;
            }
            return out;
        }

        pub fn listOrderProducts(self: *Store, order_id: i64) ![]ShopOrderProductRow {
            return self.listOrderProductsOn(self.client, order_id);
        }

        /// 批量读取多个订单的明细：一条 `order_id IN (...)` 查询代替逐单查询
        /// （C 端 summaries 等批量场景的 N+1 修法）。返回平铺列表，caller 按
        /// order_id 分组（同 permission persistence 的 idValues/In 写法）。
        pub fn listOrderProductsByIds(self: *Store, order_ids: []const i64) ![]ShopOrderProductRow {
            if (order_ids.len == 0) return try self.allocator.alloc(ShopOrderProductRow, 0);
            const vals = try self.allocator.alloc(zent.sql.Value, order_ids.len);
            defer self.allocator.free(vals);
            for (order_ids, 0..) |id, i| vals[i] = .{ .int = id };

            var q = self.client.shop_order_product.Query();
            defer q.deinit();
            const preds = self.client.shop_order_product.predicates;
            _ = try q.Where(.{preds.order_idIn(vals)});
            var rows = try q.All();
            defer self.client.shop_order_product.deinitRows(&rows);
            var out = try self.allocator.alloc(ShopOrderProductRow, rows.items.len);
            errdefer self.allocator.free(out);
            var n: usize = 0;
            errdefer for (out[0..n]) |r| r.free(self.allocator);
            for (rows.items) |e| {
                out[n] = .{
                    .id = e.id,
                    .order_id = e.order_id,
                    .product_id = e.product_id,
                    .sku_id = e.sku_id,
                    .name = try self.allocator.dupe(u8, e.name),
                    .image = try self.allocator.dupe(u8, e.image),
                    .spec_json = try self.allocator.dupe(u8, e.spec_json),
                    .price = try self.allocator.dupe(u8, e.price),
                    .quantity = e.quantity,
                    .created_at = e.created_at orelse 0,
                };
                n += 1;
            }
            return out;
        }

        pub fn getOrderProduct(self: *Store, id: i64) !?ShopOrderProductRow {
            const preds = self.client.shop_order_product.predicates;
            var entity = (try crud.first(self.client.shop_order_product, .{preds.idEQ(.{ .int = id })})) orelse return null;
            defer self.client.shop_order_product.deinitRow(&entity);
            return .{
                .id = entity.id,
                .order_id = entity.order_id,
                .product_id = entity.product_id,
                .sku_id = entity.sku_id,
                .name = try self.allocator.dupe(u8, entity.name),
                .image = try self.allocator.dupe(u8, entity.image),
                .spec_json = try self.allocator.dupe(u8, entity.spec_json),
                .price = try self.allocator.dupe(u8, entity.price),
                .quantity = entity.quantity,
                .created_at = entity.created_at orelse 0,
            };
        }
    };
}
