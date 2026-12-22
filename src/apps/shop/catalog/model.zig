//! 商品目录域模型：分类 / 商品 / SKU 的 zent schema、持久层行类型与 API DTO。

const std = @import("std");
const zent = @import("zent");
const field = zent.core.field;
const index = zent.core.index;
const Schema = zent.core.schema.Schema;
const service = @import("../../../shop_service.zig");

// ── zent schema ─────────────────────────────────────────

/// 商品分类（支持二级：parent_id=0 为一级）。
pub const ShopCategory = Schema("ShopCategory", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.Int("account_id"),
        field.String("name"),
        field.Int("parent_id").Default(0),
        field.Int("sort").Default(0),
    },
    .indexes = &.{
        index.Named("idx_shop_category_tenant_account", &.{ "tenant_id", "account_id" }),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

/// 商品。价格单位「分」；status=1 上架 0 下架；stock 为总库存（默认 SKU 口径）。
pub const ShopProduct = Schema("ShopProduct", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.Int("account_id"),
        field.Int("category_id").Default(0),
        field.String("name"),
        field.String("image").Default(""),
        field.String("images").Default("[]"),
        field.String("content").Default(""),
        field.Decimal("price").Default("0"),
        field.Decimal("original_price").Default("0"),
        field.Int("stock").Default(0),
        field.Int("sales").Default(0),
        field.Int("status").Default(1),
    },
    .indexes = &.{
        index.Named("idx_shop_product_tenant_status_at", &.{ "tenant_id", "status", "created_at" }),
        index.Named("idx_shop_product_tenant_category", &.{ "tenant_id", "category_id" }),
        index.Named("idx_shop_product_tenant_account", &.{ "tenant_id", "account_id" }),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

/// 商品 SKU（单规格也建默认行；多规格 spec_json 存 `[{"k":"颜色","v":"红色"}]`）。
pub const ShopProductSku = Schema("ShopProductSku", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.Int("account_id"),
        field.Int("product_id"),
        field.String("spec_json").Default("[]"),
        field.String("image").Default(""),
        field.Decimal("price").Default("0"),
        field.Int("stock").Default(0),
    },
    .indexes = &.{
        index.Named("idx_shop_product_sku_product", &.{"product_id"}),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

// ── 持久层行类型（Row / ListResult）────────────────────

pub const ShopCategoryRow = struct {
    id: i64,
    account_id: i64,
    name: []const u8,
    parent_id: i64,
    sort: i64,
    created_at: i64,

    pub fn free(self: ShopCategoryRow, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
    }
};

pub const ShopProductRow = struct {
    id: i64,
    account_id: i64,
    category_id: i64,
    name: []const u8,
    image: []const u8,
    images: []const u8,
    content: []const u8,
    price: []const u8,
    original_price: []const u8,
    stock: i64,
    sales: i64,
    status: i64,
    created_at: i64,

    pub fn free(self: ShopProductRow, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.image);
        allocator.free(self.images);
        allocator.free(self.content);
        allocator.free(self.price);
        allocator.free(self.original_price);
    }
};

pub const ShopSkuRow = struct {
    id: i64,
    account_id: i64,
    product_id: i64,
    spec_json: []const u8,
    image: []const u8,
    price: []const u8,
    stock: i64,

    pub fn free(self: ShopSkuRow, allocator: std.mem.Allocator) void {
        allocator.free(self.spec_json);
        allocator.free(self.image);
        allocator.free(self.price);
    }
};

pub const CategoryListResult = struct {
    items: []ShopCategoryRow,
    total: i64,

    pub fn free(self: *CategoryListResult, allocator: std.mem.Allocator) void {
        for (self.items) |r| r.free(allocator);
        allocator.free(self.items);
    }
};

pub const ProductListResult = struct {
    items: []ShopProductRow,
    total: i64,

    pub fn free(self: *ProductListResult, allocator: std.mem.Allocator) void {
        for (self.items) |r| r.free(allocator);
        allocator.free(self.items);
    }
};

// ── API DTO 与行 → DTO 映射器 ─────────────────────────

pub const CategoryDto = struct {
    id: i64,
    account_id: i64,
    name: []const u8,
    parent_id: i64,
    sort: i64,
};

pub fn toCategoryDto(row: service.ShopCategoryRow) CategoryDto {
    return .{
        .id = row.id,
        .account_id = row.account_id,
        .name = row.name,
        .parent_id = row.parent_id,
        .sort = row.sort,
    };
}

pub const ProductDto = struct {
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

pub fn toProductDto(row: service.ShopProductRow) ProductDto {
    return .{
        .id = row.id,
        .account_id = row.account_id,
        .category_id = row.category_id,
        .name = row.name,
        .image = row.image,
        .images = row.images,
        .content = row.content,
        .price = std.fmt.parseInt(i64, row.price, 10) catch 0,
        .original_price = std.fmt.parseInt(i64, row.original_price, 10) catch 0,
        .stock = row.stock,
        .sales = row.sales,
        .status = row.status,
        .created_at = row.created_at,
    };
}

pub const SkuDto = struct {
    id: i64,
    product_id: i64,
    spec_json: []const u8,
    image: []const u8,
    price: i64,
    stock: i64,
};

pub fn toSkuDto(row: service.ShopSkuRow) SkuDto {
    return .{
        .id = row.id,
        .product_id = row.product_id,
        .spec_json = row.spec_json,
        .image = row.image,
        .price = std.fmt.parseInt(i64, row.price, 10) catch 0,
        .stock = row.stock,
    };
}

pub const CreateCategoryReq = struct {
    account_id: i64,
    name: []const u8,
    parent_id: i64 = 0,
    sort: i64 = 0,
};

pub const SkuReq = service.SkuInput;

pub const ProductReq = struct {
    account_id: i64,
    category_id: i64 = 0,
    name: []const u8,
    image: []const u8 = "",
    images: []const u8 = "[]",
    content: []const u8 = "",
    price: i64,
    original_price: i64 = 0,
    stock: i64,
    status: i64 = 1,
    skus: []const SkuReq = &.{},
};
