//! DTOs for the catalog slice, in side.py's dto_* field order.

pub const Category = struct {
    id: i64,
    account_id: i64,
    name: []const u8,
    parent_id: i64,
    sort: i64,
};

pub const Product = struct {
    id: i64,
    account_id: i64,
    category_id: i64,
    name: []const u8,
    image: []const u8,
    images: []const u8,
    content: []const u8,
    price: i64,
    original_price: i64,
    stock: i64,
    sales: i64,
    status: i64,
    created_at: i64,
};

pub const Sku = struct {
    id: i64,
    product_id: i64,
    spec_json: []const u8,
    image: []const u8,
    price: i64,
    stock: i64,
};

pub const ProductDetail = struct {
    product: Product,
    skus: []const Sku,
};

/// One entry of ProductReq.skus (old host service.SkuInput).
pub const SkuInput = struct {
    spec_json: []const u8,
    image: []const u8,
    price: i64,
    stock: i64,
};

/// Create/update product payload (old host service.ProductInput).
pub const ProductInput = struct {
    category_id: i64 = 0,
    name: []const u8,
    image: []const u8 = "",
    images: []const u8 = "[]",
    content: []const u8 = "",
    price: i64,
    original_price: i64 = 0,
    stock: i64,
    status: i64 = 1,
    skus: []const SkuInput = &.{},
};
