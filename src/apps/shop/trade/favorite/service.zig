//! 交易域 · 收藏子域服务：收藏 / 是否已收藏 / 取消 / 列表。

const db_mod = @import("../../../../apps_core.zig").db;
const host = @import("../../../../shop_service.zig");
const ShopService = host.ShopService;
const ShopError = host.ShopError;
const ShopFavoriteRow = host.ShopFavoriteRow;

// ── 收藏 ──────────────────────────────────────────────

pub fn favorite(self: *ShopService, tenant_id: i64, account_id: i64, openid: []const u8, product_id: i64) ShopError!void {
    const p_opt = self.store.catalog.getProduct(product_id) catch |db_err| return db_mod.toServiceError(db_err);
    const p = p_opt orelse return error.NotFound;
    p.free(self.allocator);
    self.store.trade.favorite(tenant_id, account_id, openid, product_id, self.now()) catch |db_err| return db_mod.toServiceError(db_err);
}

pub fn isFavorite(self: *ShopService, tenant_id: i64, openid: []const u8, product_id: i64) ShopError!bool {
    return self.store.trade.isFavorite(tenant_id, openid, product_id) catch |db_err| return db_mod.toServiceError(db_err); // audit: ignore b11 — 误报：db_err 已在同行 toServiceError(db_err) 使用，下方丢弃返回值行 `self.store.trade.unfavorite` 的同名捕获触发启发式
}

pub fn unfavorite(self: *ShopService, id: i64) ShopError!void {
    _ = self.store.trade.unfavorite(id) catch |db_err| return db_mod.toServiceError(db_err);
}

pub fn listFavorites(self: *ShopService, tenant_id: i64, openid: []const u8) ShopError![]ShopFavoriteRow {
    return self.store.trade.listFavorites(tenant_id, openid) catch |db_err| return db_mod.toServiceError(db_err);
}
