//! Business layer for the catalog slice.

const std = @import("std");
const db = @import("../../db.zig");
const persistence = @import("persistence.zig");
const model = @import("model.zig");

pub const ProductListQuery = persistence.ProductListQuery;
pub const ProductListResult = persistence.ProductListResult;

pub fn listCategories(
    allocator: std.mem.Allocator,
    driver: *db.Sqlite,
    tenant_id: i64,
    account_id: i64,
) ![]const model.Category {
    return persistence.listCategories(allocator, driver, tenant_id, account_id);
}

pub fn listProducts(
    allocator: std.mem.Allocator,
    driver: *db.Sqlite,
    q: ProductListQuery,
) !ProductListResult {
    return persistence.listProducts(allocator, driver, q);
}

pub fn getProductDetail(
    allocator: std.mem.Allocator,
    driver: *db.Sqlite,
    tenant_id: i64,
    id: i64,
) !?model.ProductDetail {
    return persistence.getProductDetail(allocator, driver, tenant_id, id);
}

// ── 管理端写操作（旧 host service/catalog.zig 的校验 + 编排） ───────────

pub const whitespace = " \t";

/// side.py / old host used trim(name, " \t") to decide "empty name".
pub fn validName(name: []const u8) bool {
    return std.mem.trim(u8, name, whitespace).len > 0;
}

/// old createProduct/updateProduct: name non-empty, price >= 0, stock >= 0.
pub fn validProduct(p: model.ProductInput) bool {
    return validName(p.name) and p.price >= 0 and p.stock >= 0;
}

pub fn createCategory(
    driver: *db.Sqlite,
    tenant_id: i64,
    account_id: i64,
    name: []const u8,
    parent_id: i64,
    sort: i64,
    now_sec: i64,
) !?i64 {
    if (!validName(name)) return null;
    return try persistence.createCategory(driver, tenant_id, account_id, name, parent_id, sort, now_sec);
}

pub fn deleteCategory(driver: *db.Sqlite, tenant_id: i64, id: i64) !void {
    return persistence.deleteCategory(driver, tenant_id, id);
}

/// 未传 skus 时按商品主数据建一行默认 SKU（spec_json="[]"）。
fn createSkusFor(
    driver: *db.Sqlite,
    tenant_id: i64,
    account_id: i64,
    product_id: i64,
    p: model.ProductInput,
    now_sec: i64,
) !void {
    if (p.skus.len == 0) {
        _ = try persistence.createSku(driver, tenant_id, account_id, product_id, "[]", p.image, p.price, p.stock, now_sec);
        return;
    }
    for (p.skus) |s| {
        _ = try persistence.createSku(driver, tenant_id, account_id, product_id, s.spec_json, s.image, s.price, s.stock, now_sec);
    }
}

pub fn createProduct(
    driver: *db.Sqlite,
    tenant_id: i64,
    account_id: i64,
    p: model.ProductInput,
    now_sec: i64,
) !?i64 {
    if (!validProduct(p)) return null;
    const id = try persistence.createProduct(driver, tenant_id, account_id, p, now_sec);
    // old host: SKU 写入失败时回滚删除已建商品行（清理失败只吞错）。
    errdefer _ = persistence.deleteProduct(driver, tenant_id, id) catch {};
    try createSkusFor(driver, tenant_id, account_id, id, p, now_sec);
    return id;
}

/// old host: 校验失败 → error.InvalidInput；id 不存在 → error.NotFound。
pub fn updateProduct(
    driver: *db.Sqlite,
    tenant_id: i64,
    account_id: i64,
    id: i64,
    p: model.ProductInput,
    now_sec: i64,
) !void {
    if (!validProduct(p)) return error.InvalidInput;
    const updated = try persistence.updateProduct(driver, tenant_id, id, p, now_sec);
    if (!updated) return error.NotFound;
    // 重建 SKU（幂等：删旧建新）。old host 把这几步的失败只记日志。
    persistence.deleteSkusByProduct(driver, tenant_id, id) catch |err| {
        std.log.err("[shop] 更新商品删除旧 SKU 失败 product_id={d} err={s}", .{ id, @errorName(err) });
    };
    createSkusFor(driver, tenant_id, account_id, id, p, now_sec) catch |err| {
        std.log.err("[shop] 更新商品写入 SKU 失败 product_id={d} err={s}", .{ id, @errorName(err) });
    };
}

pub fn deleteProduct(driver: *db.Sqlite, tenant_id: i64, id: i64) !void {
    try persistence.deleteProduct(driver, tenant_id, id);
    persistence.deleteSkusByProduct(driver, tenant_id, id) catch |err| {
        std.log.err("[shop] 删除商品后清理 SKU 失败 product_id={d} err={s}", .{ id, @errorName(err) });
    };
}
