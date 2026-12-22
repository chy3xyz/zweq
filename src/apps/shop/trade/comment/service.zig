//! 交易域 · 商品评价子域服务：评价 / 已评价明细 / 按商品列表。

const std = @import("std");
const db_mod = @import("../../../../apps_core.zig").db;
const host = @import("../../../../shop_service.zig");
const ShopService = host.ShopService;
const ShopError = host.ShopError;
const ShopCommentRow = host.ShopCommentRow;

// ── 评价 ──────────────────────────────────────────────

pub fn createComment(self: *ShopService, tenant_id: i64, account_id: i64, c: anytype) ShopError!i64 {
    if (c.star < 1 or c.star > 5) return error.InvalidInput;
    // 实名校验：评价人必须是该订单买家，且订单已完成（3）才可评。
    const op_opt = self.store.trade.getOrderProduct(c.order_product_id) catch |db_err| return db_mod.toServiceError(db_err);
    const op = op_opt orelse return error.NotFound;
    defer op.free(self.allocator);
    const o_opt = self.store.trade.getOrder(op.order_id) catch |db_err| return db_mod.toServiceError(db_err);
    const o = o_opt orelse return error.NotFound;
    defer o.free(self.allocator);
    if (!std.mem.eql(u8, o.openid, c.openid)) return error.InvalidInput;
    if (o.status != 3) return error.OrderStateConflict;
    if (self.store.trade.getCommentByOrderProduct(c.order_product_id) catch |db_err| return db_mod.toServiceError(db_err)) |existing| {
        existing.free(self.allocator);
        return error.Duplicate;
    }
    return self.store.trade.createComment(tenant_id, account_id, c, self.now()) catch |db_err| return db_mod.toServiceError(db_err);
}

pub fn listCommentedOrderProductIds(self: *ShopService, order_id: i64) ShopError![]i64 {
    const ops = self.store.trade.listOrderProducts(order_id) catch |db_err| return db_mod.toServiceError(db_err);
    defer {
        for (ops) |op| op.free(self.allocator);
        if (ops.len > 0) self.allocator.free(ops);
    }
    var ids = std.ArrayList(i64).empty;
    errdefer ids.deinit(self.allocator);
    for (ops) |op| {
        if (self.store.trade.getCommentByOrderProduct(op.id) catch |db_err| return db_mod.toServiceError(db_err)) |existing| {
            existing.free(self.allocator);
            ids.append(self.allocator, op.id) catch |db_err| return db_mod.toServiceError(db_err);
        }
    }
    return ids.toOwnedSlice(self.allocator) catch |db_err| return db_mod.toServiceError(db_err);
}

pub fn listComments(self: *ShopService, product_id: i64) ShopError![]ShopCommentRow {
    return self.store.trade.listCommentsByProduct(product_id) catch |db_err| return db_mod.toServiceError(db_err);
}
