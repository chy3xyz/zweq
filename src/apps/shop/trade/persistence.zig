//! 交易域存储：购物车 / 地址 / 订单及明细 / 收藏 / 退款 / 评论，含订单取消的库存回滚编排。拆分自原 ShopStore。
const std = @import("std");
const zent = @import("zent");
const crud = zent.crud_helpers;
const persist = @import("../persistence.zig");
const db_mod = @import("../../core.zig").db;
const Client = persist.Client;

// 行类型经 ../persistence.zig 聚合出口引用（沿用原名，正文逐字搬运）。
const rows_mod = @import("../persistence.zig");
const infos = persist.infos;
const ShopCategoryInfo = persist.ShopCategoryInfo;
const ShopProductInfo = persist.ShopProductInfo;
const ShopProductSkuInfo = persist.ShopProductSkuInfo;
const ShopCartInfo = persist.ShopCartInfo;
const ShopAddressInfo = persist.ShopAddressInfo;
const ShopOrderInfo = persist.ShopOrderInfo;
const ShopOrderProductInfo = persist.ShopOrderProductInfo;
const ShopRefundInfo = persist.ShopRefundInfo;
const ShopCommentInfo = persist.ShopCommentInfo;
const ShopFavoriteInfo = persist.ShopFavoriteInfo;
const ShopOutletInfo = persist.ShopOutletInfo;
const ShopBalancePlanInfo = persist.ShopBalancePlanInfo;
const ShopGrouponInfo = persist.ShopGrouponInfo;
const ShopGrouponTeamInfo = persist.ShopGrouponTeamInfo;
const ShopInviteGiftInfo = persist.ShopInviteGiftInfo;
const ShopInviteRecordInfo = persist.ShopInviteRecordInfo;
const ShopArticleInfo = persist.ShopArticleInfo;
const ShopWebhookInfo = persist.ShopWebhookInfo;
const ShopCategoryRow = rows_mod.ShopCategoryRow;
const ShopProductRow = rows_mod.ShopProductRow;
const ShopSkuRow = rows_mod.ShopSkuRow;
const CategoryListResult = rows_mod.CategoryListResult;
const ProductListResult = rows_mod.ProductListResult;
const ShopCartRow = rows_mod.ShopCartRow;
const ShopAddressRow = rows_mod.ShopAddressRow;
const ShopOrderRow = rows_mod.ShopOrderRow;
const ShopOrderProductRow = rows_mod.ShopOrderProductRow;
const OrderListResult = rows_mod.OrderListResult;
const ShopRefundRow = rows_mod.ShopRefundRow;
const ShopCommentRow = rows_mod.ShopCommentRow;
const RefundListResult = rows_mod.RefundListResult;
const ShopFavoriteRow = rows_mod.ShopFavoriteRow;
const ShopOutletRow = rows_mod.ShopOutletRow;
const ShopBalancePlanRow = rows_mod.ShopBalancePlanRow;
const ShopGrouponRow = rows_mod.ShopGrouponRow;
const ShopGrouponTeamRow = rows_mod.ShopGrouponTeamRow;
const ShopInviteGiftRow = rows_mod.ShopInviteGiftRow;
const ShopInviteRecordRow = rows_mod.ShopInviteRecordRow;
const ShopArticleRow = rows_mod.ShopArticleRow;
const ArticleListResult = rows_mod.ArticleListResult;
const ShopWebhookRow = rows_mod.ShopWebhookRow;

/// TradeStore 持有独立的 allocator/client 拷贝（Client 内部 driver 为共享句柄，
/// 多份值拷贝指向同一连接与 PreparedCache，与拆分前行为一致）。
pub const TradeStore = struct {
    allocator: std.mem.Allocator,
    client: Client,

    /// 已存在则数量累加；不存在则插入。
    /// 保留 query-then-update/insert 而不用 zent SaveOrUpdate，原因：
    /// 1) shop_cart 无 (tenant_id, openid, sku_id) 唯一索引，SaveOrUpdateOn 没有
    ///    冲突目标（SQLite 侧无唯一键匹配会直接报错），SaveOrUpdate 退化为按主键
    ///    冲突，新行未带主键时仍是裸 INSERT，并发重复行依旧；
    /// 2) zent 单行 SaveOrUpdate 在 SQLite 是 INSERT OR REPLACE（整行删除重插），
    ///    会换新行 id，且无法表达 "quantity = 旧值 + n" 的累加语义。
    /// 遗留竞态：两个并发请求同时查不到行时仍会产生重复购物车行（丢更新不至于，
    /// 已有行的累加是单行原子 UPDATE）；彻底修法是给表加唯一索引后改走
    /// SaveOrUpdateOnWith + "{t:quantity} + {x:quantity}"（需动 model/迁移）。
    pub fn upsertCart(self: *TradeStore, tenant_id: i64, account_id: i64, openid: []const u8, product_id: i64, sku_id: i64, quantity: i64, now: i64) !i64 {
        var q = self.client.shop_cart.Query();
        defer q.deinit();
        const preds = self.client.shop_cart.predicates;
        _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
        _ = try q.Where(.{preds.openidEQ(.{ .string = openid })});
        _ = try q.Where(.{preds.sku_idEQ(.{ .int = sku_id })});
        const entity_opt = try q.First();
        if (entity_opt) |e_opt| {
            var e = e_opt;
            defer self.client.shop_cart.deinitRow(&e);
            var upd = self.client.shop_cart.Update();
            defer upd.deinit();
            _ = try upd.set("quantity", .{ .int = e.quantity + quantity });
            _ = try upd.Where(.{preds.idEQ(.{ .int = e.id })});
            _ = try upd.Save();
            return e.id;
        }
        var row = try crud.create(self.client.shop_cart, .{
            .tenant_id = tenant_id,
            .account_id = account_id,
            .openid = openid,
            .product_id = product_id,
            .sku_id = sku_id,
            .quantity = quantity,
            .created_at = now,
            .updated_at = now,
        });
        defer self.client.shop_cart.deinitRow(&row);
        return row.id;
    }

    pub fn listCarts(self: *TradeStore, tenant_id: i64, openid: []const u8) ![]ShopCartRow {
        var q = self.client.shop_cart.Query();
        defer q.deinit();
        const preds = self.client.shop_cart.predicates;
        _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
        _ = try q.Where(.{preds.openidEQ(.{ .string = openid })});
        var rows = try q.All();
        defer self.client.shop_cart.deinitRows(&rows);
        var out = try self.allocator.alloc(ShopCartRow, rows.items.len);
        errdefer self.allocator.free(out);
        var n: usize = 0;
        errdefer for (out[0..n]) |r| r.free(self.allocator);
        for (rows.items) |e| {
            const openid_dup = try self.allocator.dupe(u8, e.openid);
            out[n] = .{ .id = e.id, .account_id = e.account_id, .openid = openid_dup, .product_id = e.product_id, .sku_id = e.sku_id, .quantity = e.quantity, .created_at = e.created_at orelse 0 };
            n += 1;
        }
        return out;
    }

    /// 数量更新带归属条件（tenant_id + openid），affected==0 即越权/不存在。
    pub fn updateCartQuantity(self: *TradeStore, tenant_id: i64, openid: []const u8, id: i64, quantity: i64) !bool {
        const preds = self.client.shop_cart.predicates;
        var upd = self.client.shop_cart.Update();
        defer upd.deinit();
        _ = try upd.set("quantity", .{ .int = quantity });
        _ = try upd.Where(.{ preds.idEQ(.{ .int = id }), preds.tenant_idEQ(.{ .int = tenant_id }), preds.openidEQ(.{ .string = openid }) });
        return (try upd.Save()) > 0;
    }

    /// 删除带归属条件（tenant_id + openid），affected==0 即越权/不存在。
    pub fn deleteCart(self: *TradeStore, tenant_id: i64, openid: []const u8, id: i64) !bool {
        const preds = self.client.shop_cart.predicates;
        var d = self.client.shop_cart.Delete();
        defer d.deinit();
        _ = try d.Where(.{ preds.idEQ(.{ .int = id }), preds.tenant_idEQ(.{ .int = tenant_id }), preds.openidEQ(.{ .string = openid }) });
        return (try d.Exec()) > 0;
    }

    // ── 地址 ──────────────────────────────────────────────────

    pub fn createAddress(self: *TradeStore, tenant_id: i64, account_id: i64, a: anytype, now: i64) !i64 {
        var row = try crud.create(self.client.shop_address, .{
            .tenant_id = tenant_id,
            .account_id = account_id,
            .openid = a.openid,
            .name = a.name,
            .mobile = a.mobile,
            .region = a.region,
            .detail = a.detail,
            .is_default = a.is_default,
            .created_at = now,
            .updated_at = now,
        });
        defer self.client.shop_address.deinitRow(&row);
        if (a.is_default == 1) {
            // 新行已落库成功：清旧默认失败只破坏 "唯一默认" 这一派生不变量（用户重新置默认
            // 即可修复），不能因此连累已成功的创建，故保留 best-effort 语义，仅留痕。
            self.clearDefaultAddress(tenant_id, a.openid, row.id) catch |err| {
                std.log.err("[shop] createAddress 清除旧默认地址失败 openid={s} except_id={d}: {s}", .{ a.openid, row.id, @errorName(err) });
            };
        }
        return row.id;
    }

    fn clearDefaultAddress(self: *TradeStore, tenant_id: i64, openid: []const u8, except_id: i64) !void {
        const preds = self.client.shop_address.predicates;
        var upd = self.client.shop_address.Update();
        defer upd.deinit();
        _ = try upd.set("is_default", .{ .int = 0 });
        _ = try upd.Where(.{ preds.tenant_idEQ(.{ .int = tenant_id }), preds.openidEQ(.{ .string = openid }), preds.is_defaultEQ(.{ .int = 1 }), preds.idNE(.{ .int = except_id }) });
        _ = try upd.Save();
    }

    pub fn listAddresses(self: *TradeStore, tenant_id: i64, openid: []const u8) ![]ShopAddressRow {
        var q = self.client.shop_address.Query();
        defer q.deinit();
        const preds = self.client.shop_address.predicates;
        _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
        _ = try q.Where(.{preds.openidEQ(.{ .string = openid })});
        _ = try q.OrderBy(&[_]zent.sql.Order{ zent.sql.OrderDesc("is_default"), zent.sql.OrderDesc("created_at") });
        var rows = try q.All();
        defer self.client.shop_address.deinitRows(&rows);
        var out = try self.allocator.alloc(ShopAddressRow, rows.items.len);
        errdefer self.allocator.free(out);
        var n: usize = 0;
        errdefer for (out[0..n]) |r| r.free(self.allocator);
        for (rows.items) |e| {
            const openid_dup = try self.allocator.dupe(u8, e.openid);
            errdefer self.allocator.free(openid_dup);
            const name = try self.allocator.dupe(u8, e.name);
            errdefer self.allocator.free(name);
            const mobile = try self.allocator.dupe(u8, e.mobile);
            errdefer self.allocator.free(mobile);
            const region = try self.allocator.dupe(u8, e.region);
            errdefer self.allocator.free(region);
            const detail = try self.allocator.dupe(u8, e.detail);
            out[n] = .{ .id = e.id, .account_id = e.account_id, .openid = openid_dup, .name = name, .mobile = mobile, .region = region, .detail = detail, .is_default = e.is_default, .created_at = e.created_at orelse 0 };
            n += 1;
        }
        return out;
    }

    /// 按 id 读地址，带 tenant_id 归属条件：防跨租户把他人收货地址
    /// （PII）快照写进本租户订单。
    pub fn getAddress(self: *TradeStore, tenant_id: i64, id: i64) !?ShopAddressRow {
        const preds = self.client.shop_address.predicates;
        var entity = (try crud.first(self.client.shop_address, .{ preds.idEQ(.{ .int = id }), preds.tenant_idEQ(.{ .int = tenant_id }) })) orelse return null;
        defer self.client.shop_address.deinitRow(&entity);
        const openid_dup = try self.allocator.dupe(u8, entity.openid);
        const name = try self.allocator.dupe(u8, entity.name);
        const mobile = try self.allocator.dupe(u8, entity.mobile);
        const region = try self.allocator.dupe(u8, entity.region);
        const detail = try self.allocator.dupe(u8, entity.detail);
        return .{ .id = entity.id, .account_id = entity.account_id, .openid = openid_dup, .name = name, .mobile = mobile, .region = region, .detail = detail, .is_default = entity.is_default, .created_at = entity.created_at orelse 0 };
    }

    /// 删除带归属条件（tenant_id + openid），affected==0 即越权/不存在。
    pub fn deleteAddress(self: *TradeStore, tenant_id: i64, openid: []const u8, id: i64) !bool {
        const preds = self.client.shop_address.predicates;
        var d = self.client.shop_address.Delete();
        defer d.deinit();
        _ = try d.Where(.{ preds.idEQ(.{ .int = id }), preds.tenant_idEQ(.{ .int = tenant_id }), preds.openidEQ(.{ .string = openid }) });
        return (try d.Exec()) > 0;
    }

    /// 置默认地址：单语句原子翻转——CASE 把本用户地址的 is_default 一次写成
    /// "目标是 1、其余是 0"，消除原"先置 1 再清其他"两写之间的多默认/零默认窗口
    /// （原顺序并发下可能出现双默认，反向顺序则可能把默认全清掉）。
    /// 归属校验仍依赖前置 getAddress（tenant + openid），WHERE 也带 tenant+openid，
    /// 目标行必然落在本用户地址集内。
    pub fn setDefaultAddress(self: *TradeStore, tenant_id: i64, openid: []const u8, id: i64, now: i64) !void {
        const row_opt = try self.getAddress(tenant_id, id);
        const row = row_opt orelse return error.AddressNotFound;
        defer row.free(self.allocator);
        if (!std.mem.eql(u8, row.openid, openid)) return error.InvalidInput;

        const preds = self.client.shop_address.predicates;
        var upd = self.client.shop_address.Update();
        defer upd.deinit();
        _ = try upd.setExprArgs("is_default", "CASE WHEN id = ? THEN 1 ELSE 0 END", &.{.{ .int = id }});
        // updated_at 只对目标行刷新，保持与原两写版本逐字段等价。
        _ = try upd.setExprArgs("updated_at", "CASE WHEN id = ? THEN ? ELSE updated_at END", &.{ .{ .int = id }, .{ .int = now } });
        _ = try upd.Where(.{ preds.tenant_idEQ(.{ .int = tenant_id }), preds.openidEQ(.{ .string = openid }) });
        _ = try upd.Save();
    }

    pub fn updateAddress(self: *TradeStore, tenant_id: i64, openid: []const u8, id: i64, a: anytype, now: i64) !void {
        const row_opt = try self.getAddress(tenant_id, id);
        const row = row_opt orelse return error.AddressNotFound;
        defer row.free(self.allocator);
        if (!std.mem.eql(u8, row.openid, openid)) return error.InvalidInput;

        const preds = self.client.shop_address.predicates;
        var upd = self.client.shop_address.Update();
        defer upd.deinit();
        _ = try upd.set("name", .{ .string = a.name });
        _ = try upd.set("mobile", .{ .string = a.mobile });
        _ = try upd.set("region", .{ .string = a.region });
        _ = try upd.set("detail", .{ .string = a.detail });
        _ = try upd.set("updated_at", .{ .int = now });
        if (a.is_default == 1) {
            _ = try upd.set("is_default", .{ .int = 1 });
        }
        _ = try upd.Where(.{preds.idEQ(.{ .int = id })});
        _ = try upd.Save();
        if (a.is_default == 1) {
            try self.clearDefaultAddress(tenant_id, openid, id);
        }
    }

    // ── 订单 ──────────────────────────────────────────────────

    pub fn createOrder(self: *TradeStore, tenant_id: i64, account_id: i64, order_no: []const u8, client_trade_no: []const u8, openid: []const u8, total_amount: i64, pay_amount: i64, address_json: []const u8, pickup_type: []const u8, pickup_code: []const u8, store_id: i64, groupon_team_id: i64, now: i64) !i64 {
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

    pub fn createOrderProduct(self: *TradeStore, tenant_id: i64, account_id: i64, order_id: i64, o: anytype, now: i64) !i64 {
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

    pub fn getByClientTradeNo(self: *TradeStore, tenant_id: i64, client_trade_no: []const u8) !?ShopOrderRow {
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

    pub fn getOrder(self: *TradeStore, id: i64) !?ShopOrderRow {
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

    pub fn listOrders(self: *TradeStore, page: usize, page_size: usize, tenant_id: i64, account_id: i64, openid: []const u8, status: i64, pickup_type: []const u8) !OrderListResult {
        return self.listOrdersBudget(page, page_size, tenant_id, account_id, openid, status, pickup_type, null);
    }

    /// listOrders 的请求预算版（budget_ms = ctx.deadline_ms，null = 无界）：
    /// deadline 盖进 zent builder，由驱动在池等待/语句执行两侧强制执行。
    pub fn listOrdersBudget(self: *TradeStore, page: usize, page_size: usize, tenant_id: i64, account_id: i64, openid: []const u8, status: i64, pickup_type: []const u8, budget_ms: ?i64) !OrderListResult {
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
    pub fn listOrderProductsOn(self: *TradeStore, client: anytype, order_id: i64) ![]ShopOrderProductRow {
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

    pub fn listOrderProducts(self: *TradeStore, order_id: i64) ![]ShopOrderProductRow {
        return self.listOrderProductsOn(self.client, order_id);
    }

    /// 批量读取多个订单的明细：一条 `order_id IN (...)` 查询代替逐单查询
    /// （C 端 summaries 等批量场景的 N+1 修法）。返回平铺列表，caller 按
    /// order_id 分组（同 permission persistence 的 idValues/In 写法）。
    pub fn listOrderProductsByIds(self: *TradeStore, order_ids: []const i64) ![]ShopOrderProductRow {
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

    pub fn getOrderProduct(self: *TradeStore, id: i64) !?ShopOrderProductRow {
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

    /// 事务感知状态更新：随下单/退款事务提交或回滚（事务内读写必须走 tx.client）。
    pub fn updateOrderStatusOn(_: *TradeStore, client: anytype, id: i64, status: i64, now: i64) !bool {
        const preds = client.shop_order.predicates;
        var upd = client.shop_order.Update();
        defer upd.deinit();
        _ = try upd.set("status", .{ .int = status });
        _ = try upd.setFieldValue("updated_at", now);
        if (status == 1) _ = try upd.setFieldValue("paid_at", now);
        _ = try upd.Where(.{preds.idEQ(.{ .int = id })});
        return (try upd.Save()) > 0;
    }

    pub fn updateOrderStatus(self: *TradeStore, id: i64, status: i64, now: i64) !bool {
        return self.updateOrderStatusOn(self.client, id, status, now);
    }

    /// 原子支付翻转：仅 待支付(0)→已支付(1) 且本租户 才命中一次。
    /// 重复/并发支付回调 affected=0 → 调用方读回状态做幂等区分，绝不重复发奖。
    pub fn markPaidOn(self: *TradeStore, tenant_id: i64, order_id: i64, now: i64) !bool {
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
    pub fn cancelOrderOn(self: *TradeStore, tenant_id: i64, openid: []const u8, order_id: i64, now: i64) !bool {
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
    pub fn pickupOrderOn(self: *TradeStore, tenant_id: i64, order_id: i64, code: []const u8, now: i64) !bool {
        const preds = self.client.shop_order.predicates;
        var upd = self.client.shop_order.Update();
        defer upd.deinit();
        _ = try upd.set("status", .{ .int = 3 });
        _ = try upd.setFieldValue("updated_at", now);
        _ = try upd.Where(.{ preds.idEQ(.{ .int = order_id }), preds.tenant_idEQ(.{ .int = tenant_id }), preds.statusEQ(.{ .int = 1 }), preds.pickup_typeEQ(.{ .string = "self" }), preds.pickup_codeEQ(.{ .string = code }) });
        return (try upd.Save()) > 0;
    }

    pub fn updateOrderExpress(self: *TradeStore, id: i64, company: []const u8, no: []const u8, now: i64) !bool {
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
    pub fn listExpiredPending(self: *TradeStore, tenant_id: i64, account_id: i64, before_ts: i64) ![]ShopOrderRow {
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
    pub fn restoreOrderStockOn(self: *TradeStore, client: anytype, order_id: i64) !void {
        const ops = try self.listOrderProductsOn(client, order_id);
        defer {
            for (ops) |op| op.free(self.allocator);
            if (ops.len > 0) self.allocator.free(ops);
        }
        for (ops) |op| {
            // 回滚链路 best-effort：单项返还未命中/失败不阻断其余明细，整体仍由调用方事务提交；
            // 失败明细已由内层原语（restoreSkuStockOn / subtractProductSalesOn）各自 log.err 留痕，此处不重复记录。
            self.restoreSkuStockOn(client, op.sku_id, op.quantity) catch {};
            self.subtractProductSalesOn(client, op.product_id, op.quantity) catch {};
        }
    }

    /// 按订单明细回滚库存与销量。
    pub fn restoreOrderStock(self: *TradeStore, order_id: i64) !void {
        return self.restoreOrderStockOn(self.client, order_id);
    }

    // ── 收藏 ──────────────────────────────────────────────

    pub fn favorite(self: *TradeStore, tenant_id: i64, account_id: i64, openid: []const u8, product_id: i64, now: i64) !void {
        if (self.isFavorite(tenant_id, openid, product_id) catch false) return;
        var row = try crud.create(self.client.shop_favorite, .{
            .tenant_id = tenant_id,
            .account_id = account_id,
            .openid = openid,
            .product_id = product_id,
            .created_at = now,
            .updated_at = now,
        });
        defer self.client.shop_favorite.deinitRow(&row);
    }

    pub fn isFavorite(self: *TradeStore, tenant_id: i64, openid: []const u8, product_id: i64) !bool {
        var q = self.client.shop_favorite.Query();
        defer q.deinit();
        const preds = self.client.shop_favorite.predicates;
        _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
        _ = try q.Where(.{preds.openidEQ(.{ .string = openid })});
        _ = try q.Where(.{preds.product_idEQ(.{ .int = product_id })});
        _ = q.Limit(1);
        return (try q.Count()) > 0;
    }

    pub fn unfavorite(self: *TradeStore, id: i64) !bool {
        const preds = self.client.shop_favorite.predicates;
        var d = self.client.shop_favorite.Delete();
        defer d.deinit();
        _ = try d.Where(.{preds.idEQ(.{ .int = id })});
        return (try d.Exec()) > 0;
    }

    pub fn listFavorites(self: *TradeStore, tenant_id: i64, openid: []const u8) ![]ShopFavoriteRow {
        var q = self.client.shop_favorite.Query();
        defer q.deinit();
        const preds = self.client.shop_favorite.predicates;
        _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
        _ = try q.Where(.{preds.openidEQ(.{ .string = openid })});
        _ = try q.OrderBy(&[_]zent.sql.Order{zent.sql.OrderDesc("created_at")});
        var rows = try q.All();
        defer self.client.shop_favorite.deinitRows(&rows);
        var out = try self.allocator.alloc(ShopFavoriteRow, rows.items.len);
        errdefer self.allocator.free(out);
        var n: usize = 0;
        errdefer for (out[0..n]) |r| r.free(self.allocator);
        for (rows.items) |e| {
            out[n] = .{
                .id = e.id,
                .account_id = e.account_id,
                .openid = try self.allocator.dupe(u8, e.openid),
                .product_id = e.product_id,
                .created_at = e.created_at orelse 0,
            };
            n += 1;
        }
        return out;
    }

    // ── 订单统计（管理端仪表盘） ─────────────────────────

    pub fn countOrdersByStatus(self: *TradeStore, tenant_id: i64, account_id: i64, status: i64) !i64 {
        var q = self.client.shop_order.Query();
        defer q.deinit();
        const preds = self.client.shop_order.predicates;
        _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
        if (account_id > 0) _ = try q.Where(.{preds.account_idEQ(.{ .int = account_id })});
        _ = try q.Where(.{preds.statusEQ(.{ .int = status })});
        return q.Count();
    }

    pub fn countOrdersByStatusOpenid(self: *TradeStore, tenant_id: i64, account_id: i64, openid: []const u8, status: i64) !i64 {
        var q = self.client.shop_order.Query();
        defer q.deinit();
        const preds = self.client.shop_order.predicates;
        _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
        if (account_id > 0) _ = try q.Where(.{preds.account_idEQ(.{ .int = account_id })});
        if (openid.len > 0) _ = try q.Where(.{preds.openidEQ(.{ .string = openid })});
        _ = try q.Where(.{preds.statusEQ(.{ .int = status })});
        return q.Count();
    }

    // ── 储值卡套餐 ───────────────────────────────────────

    pub fn sumPaidAmount(self: *TradeStore, tenant_id: i64, account_id: i64) !i64 {
        var q = self.client.shop_order.Query();
        defer q.deinit();
        const preds = self.client.shop_order.predicates;
        _ = try q.Where(.{preds.tenant_idEQ(.{ .int = tenant_id })});
        if (account_id > 0) _ = try q.Where(.{preds.account_idEQ(.{ .int = account_id })});
        // 过滤下推 SQL：只统计 已支付/已发货/已完成（>0）且跳过已取消（!=4），
        // 不再整表扫回 Zig 过滤。status>0 已排除待支付（0），无需再挡。
        _ = try q.Where(.{preds.statusGT(.{ .int = 0 })});
        _ = try q.Where(.{preds.statusNE(.{ .int = 4 })});
        // pay_amount 是 TEXT 存数字，求和需 CAST；用 AggregateText 取精确文本
        // 再 parseInt（SumOrZero 走 f64，金钱累加有精度风险，不适用）。
        // 注：CAST 对非数字文本得 0，与原 parseInt catch 0 的兜底语义一致
        // （极端形如 "12x" 时 SQL 取 12、原 Zig 取 0，实际写入均为纯数字，不影响）。
        const sum_text = (try q.AggregateText("SUM(CAST(pay_amount AS INTEGER))")) orelse return 0;
        defer self.allocator.free(sum_text);
        return std.fmt.parseInt(i64, sum_text, 10) catch 0;
    }

    // ── 退款 ──────────────────────────────────────────────

    pub fn createRefund(self: *TradeStore, tenant_id: i64, account_id: i64, order_id: i64, openid: []const u8, reason: []const u8, amount: i64, now: i64) !i64 {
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

    pub fn getRefundByOrder(self: *TradeStore, tenant_id: i64, order_id: i64) !?ShopRefundRow {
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

    pub fn listRefunds(self: *TradeStore, page: usize, page_size: usize, tenant_id: i64, account_id: i64, status: i64) !RefundListResult {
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

    pub fn listRefundsByOpenid(self: *TradeStore, page: usize, page_size: usize, tenant_id: i64, account_id: i64, openid: []const u8) !RefundListResult {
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
    pub fn auditRefundOn(_: *TradeStore, client: anytype, id: i64, status: i64, now: i64) !bool {
        const preds = client.shop_refund.predicates;
        var upd = client.shop_refund.Update();
        defer upd.deinit();
        _ = try upd.set("status", .{ .int = status });
        _ = try upd.setFieldValue("updated_at", now);
        _ = try upd.Where(.{ preds.idEQ(.{ .int = id }), preds.statusEQ(.{ .int = 0 }) });
        return (try upd.Save()) > 0;
    }

    pub fn auditRefund(self: *TradeStore, id: i64, status: i64, now: i64) !bool {
        return self.auditRefundOn(self.client, id, status, now);
    }

    /// 事务感知读取：按 id 读退款单（审核幂等判定用）。
    pub fn getRefundByIdOn(self: *TradeStore, client: anytype, id: i64) !?ShopRefundRow {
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

    // ── 评价 ──────────────────────────────────────────────

    pub fn getCommentByOrderProduct(self: *TradeStore, order_product_id: i64) !?ShopCommentRow {
        var q = self.client.shop_comment.Query();
        defer q.deinit();
        const preds = self.client.shop_comment.predicates;
        _ = try q.Where(.{preds.order_product_idEQ(.{ .int = order_product_id })});
        _ = q.Limit(1);
        var rows = try q.All();
        defer self.client.shop_comment.deinitRows(&rows);
        if (rows.items.len == 0) return null;
        const e = rows.items[0];
        return .{
            .id = e.id,
            .account_id = e.account_id,
            .order_product_id = e.order_product_id,
            .product_id = e.product_id,
            .openid = try self.allocator.dupe(u8, e.openid),
            .star = e.star,
            .content = try self.allocator.dupe(u8, e.content),
            .created_at = e.created_at orelse 0,
        };
    }

    pub fn createComment(self: *TradeStore, tenant_id: i64, account_id: i64, c: anytype, now: i64) !i64 {
        var row = try crud.create(self.client.shop_comment, .{
            .tenant_id = tenant_id,
            .account_id = account_id,
            .order_product_id = c.order_product_id,
            .product_id = c.product_id,
            .openid = c.openid,
            .star = c.star,
            .content = c.content,
            .created_at = now,
            .updated_at = now,
        });
        defer self.client.shop_comment.deinitRow(&row);
        return row.id;
    }

    pub fn listCommentsByProduct(self: *TradeStore, product_id: i64) ![]ShopCommentRow {
        var q = self.client.shop_comment.Query();
        defer q.deinit();
        const preds = self.client.shop_comment.predicates;
        _ = try q.Where(.{preds.product_idEQ(.{ .int = product_id })});
        _ = try q.OrderBy(&[_]zent.sql.Order{zent.sql.OrderDesc("created_at")});
        var rows = try q.All();
        defer self.client.shop_comment.deinitRows(&rows);
        var out = try self.allocator.alloc(ShopCommentRow, rows.items.len);
        errdefer self.allocator.free(out);
        var n: usize = 0;
        errdefer for (out[0..n]) |r| r.free(self.allocator);
        for (rows.items) |e| {
            out[n] = .{
                .id = e.id,
                .account_id = e.account_id,
                .order_product_id = e.order_product_id,
                .product_id = e.product_id,
                .openid = try self.allocator.dupe(u8, e.openid),
                .star = e.star,
                .content = try self.allocator.dupe(u8, e.content),
                .created_at = e.created_at orelse 0,
            };
            n += 1;
        }
        return out;
    }

    // ── 商品域库存原语的交易侧内联副本 ────────────────────
    // 取消/失败链路需直接增补 SKU 库存、扣减销量；实现与 CatalogStore 同款
    // crud.increment 单行语句。表归属商品域，但为避免子域之间互相持引用而内联。
    pub fn restoreSkuStockOn(_: *TradeStore, client: anytype, sku_id: i64, n: i64) !void {
        const sp = client.shop_product_sku.predicates;
        _ = crud.increment(client.shop_product_sku, "stock", n, &.{sp.idEQ(.{ .int = sku_id })}) catch |err| {
            std.log.err("[shop] 返还 SKU 库存失败 sku_id={d} n={d}: {s}", .{ sku_id, n, @errorName(err) });
        };
    }

    pub fn restoreSkuStock(self: *TradeStore, sku_id: i64, n: i64) !void {
        return self.restoreSkuStockOn(self.client, sku_id, n);
    }

    pub fn subtractProductSalesOn(_: *TradeStore, client: anytype, product_id: i64, n: i64) !void {
        const p = client.shop_product.predicates;
        _ = crud.increment(client.shop_product, "sales", -n, &.{p.idEQ(.{ .int = product_id })}) catch |err| {
            std.log.err("[shop] 回退商品销量失败 product_id={d} n={d}: {s}", .{ product_id, n, @errorName(err) });
        };
    }

    pub fn subtractProductSales(self: *TradeStore, product_id: i64, n: i64) !void {
        return self.subtractProductSalesOn(self.client, product_id, n);
    }

    // ── 自提核销防暴力（跨实例，落库）─────────────────────────────
    // 语义与原进程内 PickupGuard 相同（连错 max_fails 次 → 冷却 lockout_secs 秒，
    // 核销成功清零），但计数在库里：多实例共享、进程重启不清零。
    // 并发：先 UPDATE 原子自增，未命中再 INSERT（UNIQUE(order_id) 兜底，
    // 并发首插撞唯一索引时吞掉再自增一次）。

    /// 冷却窗口未过 → true（拒绝核销）。
    pub fn pickupLocked(self: *TradeStore, order_id: i64, now: i64) !bool {
        const t = self.client.shop_pickup_guard;
        var q = t.Query();
        defer q.deinit();
        _ = try q.Where(.{t.predicates.order_idEQ(.{ .int = order_id })});
        const e_opt = try q.First();
        if (e_opt) |e| {
            var row = e;
            defer t.deinitRow(&row);
            return row.locked_until > now;
        }
        return false;
    }

    /// 记一次「码不匹配」；累计到 max_fails 进冷却并清零计数。
    pub fn pickupFail(self: *TradeStore, tenant_id: i64, order_id: i64, now: i64, max_fails: i64, lockout_secs: i64) !void {
        const t = self.client.shop_pickup_guard;
        const preds = t.predicates;
        var affected = crud.increment(t, "fails", 1, &.{preds.order_idEQ(.{ .int = order_id })}) catch 0;
        if (affected == 0) {
            if (crud.create(t, .{
                .tenant_id = tenant_id,
                .order_id = order_id,
                .fails = 1,
                .locked_until = 0,
                .created_at = now,
                .updated_at = now,
            })) |row| {
                var r = row;
                t.deinitRow(&r);
                return; // 首次失败：计数 1，不足以锁定
            } else |_| {
                // 并发首插撞 UNIQUE(order_id)：对方已插入，自增一次即可。
                affected = crud.increment(t, "fails", 1, &.{preds.order_idEQ(.{ .int = order_id })}) catch 0;
            }
        }
        if (affected == 0) return; // 仍无行（极端竞态）：放弃本次计数，不影响核销主流程
        var q = t.Query();
        defer q.deinit();
        _ = try q.Where(.{preds.order_idEQ(.{ .int = order_id })});
        const e_opt = try q.First();
        if (e_opt) |e| {
            var row = e;
            defer t.deinitRow(&row);
            if (row.fails >= max_fails) {
                var upd = t.Update();
                defer upd.deinit();
                _ = try upd.set("locked_until", .{ .int = now + lockout_secs });
                _ = try upd.set("fails", .{ .int = 0 });
                _ = try upd.Where(.{preds.order_idEQ(.{ .int = order_id })});
                _ = try upd.Save();
            }
        }
    }

    /// 核销成功：清掉该订单的失败记录（顺带让表不膨胀）。
    pub fn pickupReset(self: *TradeStore, order_id: i64) !void {
        const t = self.client.shop_pickup_guard;
        var d = t.Delete();
        defer d.deinit();
        _ = try d.Where(.{t.predicates.order_idEQ(.{ .int = order_id })});
        _ = try d.Exec();
    }
};
