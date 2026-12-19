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
