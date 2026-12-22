//! 交易域 · 购物车子域模型：ShopCart schema / ShopCartRow / CartAddReq / CartDto。

const std = @import("std");
const zent = @import("zent");
const field = zent.core.field;
const index = zent.core.index;
const Schema = zent.core.schema.Schema;
const service = @import("../../../../shop_service.zig");

/// 购物车（openid + sku 唯一，数量累加）。
pub const ShopCart = Schema("ShopCart", .{
    .fields = &.{
        field.Int("tenant_id").Default(1),
        field.Int("account_id"),
        field.String("openid"),
        field.Int("product_id"),
        field.Int("sku_id"),
        field.Int("quantity").Default(1),
    },
    .indexes = &.{
        index.Named("idx_shop_cart_tenant_openid", &.{ "tenant_id", "openid" }),
        index.Named("idx_shop_cart_tenant_account", &.{ "tenant_id", "account_id" }),
    },
    .mixins = &.{zent.core.mixin.TimeMixin},
});

pub const ShopCartRow = struct {
    id: i64,
    account_id: i64,
    openid: []const u8,
    product_id: i64,
    sku_id: i64,
    quantity: i64,
    created_at: i64,

    pub fn free(self: ShopCartRow, allocator: std.mem.Allocator) void {
        allocator.free(self.openid);
    }
};

pub const CartAddReq = struct {
    openid: []const u8,
    product_id: i64,
    sku_id: i64,
    quantity: i64 = 1,
};

pub const CartDto = struct {
    id: i64,
    openid: []const u8,
    product_id: i64,
    sku_id: i64,
    quantity: i64,
    created_at: i64,
};

pub fn toCartDto(row: service.ShopCartRow) CartDto {
    return .{ .id = row.id, .openid = row.openid, .product_id = row.product_id, .sku_id = row.sku_id, .quantity = row.quantity, .created_at = row.created_at };
}
