//! 交易域 · 购物车子域服务：加购 / 列表 / 改数量 / 删除。

const db_mod = @import("../../../../apps_core.zig").db;
const host = @import("../../../../shop_service.zig");
const ShopService = host.ShopService;
const ShopError = host.ShopError;
const ShopCartRow = host.ShopCartRow;

pub fn addCart(self: *ShopService, tenant_id: i64, account_id: i64, openid: []const u8, product_id: i64, sku_id: i64, quantity: i64) ShopError!i64 {
    if (quantity <= 0) return error.InvalidInput;
    const sku_opt = self.store.catalog.getSku(sku_id) catch |db_err| return db_mod.toServiceError(db_err);
    const sku = sku_opt orelse return error.NotFound;
    sku.free(self.allocator);
    return self.store.trade.upsertCart(tenant_id, account_id, openid, product_id, sku_id, quantity, self.now()) catch |db_err| return db_mod.toServiceError(db_err);
}

pub fn listCarts(self: *ShopService, tenant_id: i64, openid: []const u8) ShopError![]ShopCartRow {
    return self.store.trade.listCarts(tenant_id, openid) catch |db_err| return db_mod.toServiceError(db_err);
}

pub fn updateCart(self: *ShopService, tenant_id: i64, openid: []const u8, id: i64, quantity: i64) ShopError!void {
    if (quantity <= 0) return error.InvalidInput;
    if (!(self.store.trade.updateCartQuantity(tenant_id, openid, id, quantity) catch |db_err| return db_mod.toServiceError(db_err))) return error.NotFound;
}

pub fn deleteCart(self: *ShopService, tenant_id: i64, openid: []const u8, id: i64) ShopError!void {
    if (!(self.store.trade.deleteCart(tenant_id, openid, id) catch |db_err| return db_mod.toServiceError(db_err))) return error.NotFound;
}
