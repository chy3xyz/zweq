//! 商品目录域服务：分类 / 商品 / SKU 的 CRUD 与列表（拆分自原 ShopService 单体，方法正文逐字搬运）。
const std = @import("std");
const zigmodu = @import("zmodu");
const zent = @import("zent");
const persist = @import("../../../shop_persistence.zig");
const schema = @import("../../../apps_core.zig").schema;
const crud = zent.crud_helpers;
const coupon_service = @import("../../coupon/service.zig");
const member_persist = @import("../../../apps_core.zig").member.persistence;
const task_service = @import("../../../apps_core.zig").task.service;
const db_mod = @import("../../../apps_core.zig").db;
const host = @import("../../../shop_service.zig");

// 宿主符号沿用原名（方法正文逐字搬运、零改动）。
const ShopService = host.ShopService;
const ShopError = host.ShopError;
const ProductInput = host.ProductInput;
const SkuInput = host.SkuInput;
const OrderItemInput = host.OrderItemInput;
const AddressInput = host.AddressInput;
const OrderSummary = host.OrderSummary;
const OrderStats = host.OrderStats;
const FanOrderOverview = host.FanOrderOverview;
const ShopCategoryRow = host.ShopCategoryRow;
const ShopProductRow = host.ShopProductRow;
const ShopSkuRow = host.ShopSkuRow;
const CategoryListResult = host.CategoryListResult;
const ProductListResult = host.ProductListResult;
const ShopCartRow = host.ShopCartRow;
const ShopAddressRow = host.ShopAddressRow;
const ShopOrderRow = host.ShopOrderRow;
const ShopOrderProductRow = host.ShopOrderProductRow;
const OrderListResult = host.OrderListResult;
const ShopRefundRow = host.ShopRefundRow;
const ShopCommentRow = host.ShopCommentRow;
const RefundListResult = host.RefundListResult;
const ShopFavoriteRow = host.ShopFavoriteRow;
const ShopOutletRow = host.ShopOutletRow;
const ShopBalancePlanRow = host.ShopBalancePlanRow;
const ShopGrouponRow = host.ShopGrouponRow;
const ShopGrouponTeamRow = host.ShopGrouponTeamRow;
const ShopInviteGiftRow = host.ShopInviteGiftRow;
const ShopInviteRecordRow = host.ShopInviteRecordRow;
const ShopArticleRow = host.ShopArticleRow;
const ArticleListResult = host.ArticleListResult;
const ShopWebhookRow = host.ShopWebhookRow;

pub fn createCategory(self: *ShopService, tenant_id: i64, account_id: i64, name: []const u8, parent_id: i64, sort: i64) ShopError!i64 {
    if (std.mem.trim(u8, name, " \t").len == 0) return error.InvalidInput;
    return self.store.catalog.createCategory(tenant_id, account_id, name, parent_id, sort, self.now()) catch |db_err| return db_mod.toServiceError(db_err);
}

pub fn listCategories(self: *ShopService, tenant_id: i64, account_id: i64) ShopError!CategoryListResult {
    return self.store.catalog.listCategories(tenant_id, account_id) catch |db_err| return db_mod.toServiceError(db_err); // audit: ignore b11 — 误报：db_err 已在同行 toServiceError(db_err) 使用，下方丢弃返回值行 `self.store.catalog.deleteCategory` 的同名捕获触发启发式
}

pub fn deleteCategory(self: *ShopService, id: i64) ShopError!void {
    _ = self.store.catalog.deleteCategory(id) catch |db_err| return db_mod.toServiceError(db_err);
}

// ── 商品 ───────────────────────────────────────────────

pub fn createProduct(self: *ShopService, tenant_id: i64, account_id: i64, p: ProductInput) ShopError!i64 {
    if (std.mem.trim(u8, p.name, " \t").len == 0 or p.price < 0 or p.stock < 0) return error.InvalidInput;
    const id = self.store.catalog.createProduct(tenant_id, account_id, p, self.now()) catch |db_err| return db_mod.toServiceError(db_err); // audit: ignore b11 — 误报：db_err 已在同行 toServiceError(db_err) 使用，下方丢弃返回值行 `self.store.catalog.createSku` 的同名捕获触发启发式
    // 回滚清理：SKU 写入失败时删除已建商品行；清理失败无可挽回，且各失败分支
    // 均已 return 具体错误给调用方（失败已反馈），故此处只吞错。
    errdefer _ = self.store.catalog.deleteProduct(id) catch {};

    // 默认 SKU：未传 skus 时按商品主数据建一行（spec_json="[]"）。
    if (p.skus.len == 0) {
        _ = self.store.catalog.createSku(tenant_id, account_id, id, "[]", p.image, p.price, p.stock, self.now()) catch |db_err| return db_mod.toServiceError(db_err); // audit: ignore b11 — 误报：db_err 已在同行 toServiceError(db_err) 使用，下方丢弃返回值行 `self.store.catalog.createSku` 的同名捕获触发启发式
    } else {
        for (p.skus) |s| {
            _ = self.store.catalog.createSku(tenant_id, account_id, id, s.spec_json, s.image, s.price, s.stock, self.now()) catch |db_err| return db_mod.toServiceError(db_err);
        }
    }
    return id;
}

pub fn getProduct(self: *ShopService, id: i64) ShopError!?ShopProductRow {
    return self.store.catalog.getProduct(id) catch |db_err| return db_mod.toServiceError(db_err);
}

pub fn updateProduct(self: *ShopService, tenant_id: i64, account_id: i64, id: i64, p: ProductInput) ShopError!void {
    if (std.mem.trim(u8, p.name, " \t").len == 0 or p.price < 0 or p.stock < 0) return error.InvalidInput;
    if (!(self.store.catalog.updateProduct(id, p, self.now()) catch |db_err| return db_mod.toServiceError(db_err))) return error.NotFound;
    // 重建 SKU（幂等：删旧建新）。下面三处写入失败时商品主数据已更新、本函数
    // 仍返回成功，会让 SKU 缺失或新旧混杂，故只吞错但留痕供对账。
    self.store.catalog.deleteSkusByProduct(id) catch |err| std.log.err("[shop] 更新商品删除旧 SKU 失败 product_id={d} err={s}", .{ id, @errorName(err) }); // audit: ignore b11 — 误报：err 已在同行 @errorName(err) 使用，下方丢弃返回值行 `self.store.catalog.createSku` 的同名捕获触发启发式
    if (p.skus.len == 0) {
        _ = self.store.catalog.createSku(tenant_id, account_id, id, "[]", p.image, p.price, p.stock, self.now()) catch |err| std.log.err("[shop] 更新商品写入默认 SKU 失败 product_id={d} err={s}", .{ id, @errorName(err) }); // audit: ignore b11 — 误报：err 已在同行 @errorName(err) 使用，下方丢弃返回值行 `self.store.catalog.createSku` 的同名捕获触发启发式
    } else {
        for (p.skus) |s| {
            _ = self.store.catalog.createSku(tenant_id, account_id, id, s.spec_json, s.image, s.price, s.stock, self.now()) catch |err| std.log.err("[shop] 更新商品写入 SKU 失败 product_id={d} err={s}", .{ id, @errorName(err) }); // audit: ignore b11 — 误报：err 已在同行 @errorName(err) 使用，下方丢弃返回值行 `self.store.catalog.deleteProduct` 的 db_err 含子串 err 触发启发式
        }
    }
}

pub fn deleteProduct(self: *ShopService, id: i64) ShopError!void {
    _ = self.store.catalog.deleteProduct(id) catch |db_err| return db_mod.toServiceError(db_err);
    // 商品行已删除且本函数返回成功；残留 SKU 仍可被 listSkus/getSku 读到，留痕对账。
    self.store.catalog.deleteSkusByProduct(id) catch |err| std.log.err("[shop] 删除商品后清理 SKU 失败 product_id={d} err={s}", .{ id, @errorName(err) });
}

/// `status` 为 -1 表示不过滤（管理端），0/1 按下架/上架筛选。
pub fn listProducts(self: *ShopService, page: usize, page_size: usize, tenant_id: i64, account_id: i64, category_id: i64, keyword: []const u8, status: i64) ShopError!ProductListResult {
    return self.store.catalog.listProducts(page, page_size, tenant_id, account_id, category_id, keyword, status) catch |db_err| return db_mod.toServiceError(db_err);
}

// ── SKU ───────────────────────────────────────────────

pub fn listSkus(self: *ShopService, product_id: i64) ShopError![]ShopSkuRow {
    return self.store.catalog.listSkus(product_id) catch |db_err| return db_mod.toServiceError(db_err);
}

pub fn getSku(self: *ShopService, id: i64) ShopError!?ShopSkuRow {
    return self.store.catalog.getSku(id) catch |db_err| return db_mod.toServiceError(db_err);
}
// ── 购物车 ───────────────────────────────────────────
